import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../api_client.dart';
import '../database.dart';
import '../identity_service.dart';
import '../models.dart';
import '../media_store.dart';
import '../notification_service.dart';
import '../crypto/signal_crypto.dart';
import '../group_service.dart';
import 'blossom_client.dart';
import 'envelope.dart';
import 'mqtt_transport.dart';
import 'nostr_event.dart';

/// Transport + sync engine: makes native messages actually deliver
/// to/from the PWA.
///
/// Legs (same race as the PWA, first confirmation wins):
///  1. Server publish/pull — durable store-and-forward on the
///     existing Hostinger backend, cursor per room in settings.
///  2. MQTT wss QoS 1 on `<room>/messages` — instant leg.
/// Inbound from either leg dedupes by message id in SQLite.
///
/// E2EE: every send (group + DM) is a Signal Sender-Keys v2
/// envelope, PWA-compatible (see crypto/). If encryption is
/// unavailable the send stays in the outbox — never plaintext.
/// Inbound v2 decrypts to the real message; failure files a
/// locked placeholder (ciphertext kept) and sends a keyreq.
/// Key exchange rides MQTT keybundle/keydist/keyreq; the server
/// leg stores only c=messages envelopes.
class SyncEngine {
  SyncEngine({
    required this.db,
    required this.api,
    required this.identity,
    required this.notifications,
    required this.profile,
    this.mqtt,
    this.onChanged,
    this.openChatId,
    this.showPreview = true,
    MediaStore? mediaStore,
    BlossomClient? blossom,
    this.autoDownloadMedia = true,
    CryptoService? crypto,
    GroupService? groupService,
  }) : mediaStore = mediaStore ?? MediaStore(),
       blossom = blossom ?? BlossomClient(),
       crypto = crypto ?? SignalCrypto(db: db, identity: identity) {
    final c = this.crypto;
    if (c is SignalCrypto) {
      c.publishChannel = (room, channel, object) async =>
          await mqtt?.publishChannel(room, channel, object) ?? false;
    }
    groups =
        groupService ??
        GroupService(
          db: db,
          api: api,
          identity: identity,
          profile: profile,
          mqtt: () => mqtt,
          onChanged: onChanged,
        );
    groups.encryptSideEvent = (room, object) async {
      if (!this.crypto.isReady) await this.crypto.init();
      return this.crypto.encryptObject(room, object);
    };
  }

  final AppDatabase db;
  final ApiClient api;
  final IdentityService identity;
  final NotificationService notifications;
  final Profile Function() profile;
  final MqttTransport? mqtt;
  final void Function()? onChanged;
  final String? Function()? openChatId;
  bool showPreview;
  bool autoDownloadMedia;
  final MediaStore mediaStore;
  final BlossomClient blossom;
  final CryptoService crypto;

  /// Group meta/members/join-approval (slice 5).
  late final GroupService groups;

  Timer? _timer;
  Timer? _bundleTimer;
  bool _busy = false;
  bool _started = false;
  StreamSubscription<(String, String, Map<String, dynamic>)>? _mqttSub;

  String get _pubkey => identity.publicKeyHex ?? '';
  String get _deviceId => identity.deviceId ?? '';

  Future<void> start() async {
    if (_started) return;
    _started = true;
    await crypto.init();
    final rooms = await _syncRooms();
    final transport = mqtt;
    if (transport != null) {
      _mqttSub = transport.inbound.listen((event) async {
        await ingestChannel(event.$1, event.$2, event.$3);
      });
      unawaited(transport.connect(rooms));
    }
    for (final room in rooms) {
      unawaited(crypto.publishBundle(room));
    }
    await retryLocked(requestKeys: true);
    await syncNow();
    _timer = Timer.periodic(
      const Duration(seconds: 15),
      (_) => unawaited(syncNow()),
    );
    // Bundle republish (PWA: every 60s) — a peer who was offline
    // learns our bundle, and their bundle/keydist heals us.
    _bundleTimer = Timer.periodic(const Duration(seconds: 60), (_) async {
      for (final room in await _syncRooms()) {
        await crypto.publishBundle(room);
      }
    });
  }

  Future<void> dispose() async {
    _timer?.cancel();
    _bundleTimer?.cancel();
    final c = crypto;
    if (c is SignalCrypto) c.dispose();
    await _mqttSub?.cancel();
    await mqtt?.dispose();
  }

  Future<List<String>> _syncRooms() async {
    final chats = await db.chats();
    return chats
        .where((c) => !c.left)
        .map((c) => c.id)
        .where(Rooms.isValid)
        .toList(growable: false);
  }

  /// One full round: flush outbox, pull every room, refresh MQTT
  /// subscriptions. Safe to call concurrently (coalesced).
  Future<void> syncNow() async {
    if (_busy) return;
    _busy = true;
    try {
      await sweepExpired();
      await flushOutbox();
      final rooms = await _syncRooms();
      await mqtt?.subscribeRooms(rooms);
      for (final room in rooms.where(Rooms.isGroup)) {
        await groups.publishPresence(room);
        final chat = await db.chat(room);
        if (chat?.joinState == 'waiting') {
          await groups.publishJoinRequest(room);
        }
      }
      var changed = false;
      for (final room in rooms) {
        changed = await pullRoom(room) || changed;
      }
      if (changed) onChanged?.call();
    } finally {
      _busy = false;
    }
  }

  /// Disappearing-messages enforcement on this phone: expired
  /// rows + their media files are deleted (timer set at send
  /// time by the sender; pre-timer messages never expire).
  Future<void> sweepExpired() async {
    final paths = await db.deleteExpired();
    for (final path in paths) {
      try {
        await File(path).delete();
      } catch (_) {
        // Already gone; row deletion is what matters.
      }
    }
    if (paths.isNotEmpty) onChanged?.call();
  }

  /// Publish every due outbox row, encrypted v2 (group + DM).
  /// Rows stay held while crypto is not ready — never plaintext.
  /// Saved messages never enter the outbox.
  Future<void> flushOutbox() async {
    if (!crypto.isReady) await crypto.init();
    final now = DateTime.now().millisecondsSinceEpoch;
    final rows = await db.pendingOutbox();
    var changed = false;
    for (final row in rows) {
      final nextRetry = (row['next_retry'] as int?) ?? 0;
      if (nextRetry > now) continue;
      final messageId = row['message_id'] as String;
      final message = await db.messageById(messageId);
      if (message == null) {
        await db.completeOutbox(messageId);
        continue;
      }
      if (!Rooms.isValid(message.chatId)) continue;
      if (!crypto.isReady) continue; // held, never plaintext
      final chat = await db.chat(message.chatId);
      if (chat == null || chat.left || chat.joinState != 'joined') {
        continue; // left / awaiting approval: never send
      }
      final ok = await _publish(message);
      if (ok) {
        await db.completeOutbox(messageId);
        changed = true;
      } else {
        await db.failOutbox(messageId, now);
      }
    }
    if (changed) onChanged?.call();
  }

  Future<bool> _publish(Message message) async {
    final p = profile();
    Map<String, dynamic> object;
    if (message.hasMedia && message.mediaPath != null) {
      final file = File(message.mediaPath!);
      if (!await file.exists()) return false;
      String? dataUrl;
      String? url;
      if (message.mediaSize <= 512 * 1024) {
        final bytes = await file.readAsBytes();
        dataUrl =
            'data:${message.mediaType ?? 'application/octet-stream'};base64,${base64Encode(bytes)}';
      } else {
        url = await blossom.upload(
          file: file,
          secret: identity.secret,
          contentType: message.mediaType ?? 'application/octet-stream',
        );
        if (url == null) return false; // stays in outbox, retries
      }
      object = Envelope.plainMedia(
        message: message,
        fromId: _deviceId,
        name: p.displayName,
        code: p.code,
        dataUrl: dataUrl,
        url: url,
      );
    } else {
      object = Envelope.plainText(
        message: message,
        fromId: _deviceId,
        name: p.displayName,
        code: p.code,
        username: p.username,
      );
    }
    // Encrypt: inner object -> v2 Sender-Keys envelope. Null =
    // crypto unavailable; hold in outbox, never send plaintext.
    // Announce our bundle first so a peer who missed it can open
    // the distribution that encryptObject fans out.
    unawaited(crypto.publishBundle(message.chatId));
    final envelope = await crypto.encryptObject(message.chatId, object);
    if (envelope == null) return false;
    object = envelope;
    final legs = <Future<bool>>[];
    legs.add(() async {
      try {
        final event = await Envelope.signedEvent(
          secret: identity.secret,
          room: message.chatId,
          object: object,
        );
        await api.publishMessage(
          room: message.chatId,
          event: event.toJson(),
          deviceId: _deviceId,
          pushPreview: {
            'from': p.displayName,
            'group': '',
            'kind': message.hasMedia
                ? (message.isImage ? 'photo' : 'file')
                : 'text',
            'text': message.hasMedia
                ? (message.mediaName ?? 'File')
                : (message.body.length > 120
                      ? message.body.substring(0, 120)
                      : message.body),
          },
        );
        return true;
      } catch (_) {
        return false;
      }
    }());
    final transport = mqtt;
    if (transport != null) {
      legs.add(transport.publish(message.chatId, object));
    }
    // First true wins; both legs keep running in background so the
    // durable server copy lands even if MQTT acked first.
    final completer = Completer<bool>();
    var remaining = legs.length;
    for (final leg in legs) {
      unawaited(
        leg.then((ok) {
          if (ok && !completer.isCompleted) completer.complete(true);
          if (--remaining == 0 && !completer.isCompleted) {
            completer.complete(false);
          }
        }),
      );
    }
    return completer.future.timeout(
      const Duration(seconds: 12),
      onTimeout: () => false,
    );
  }

  /// Pull new envelopes for one room from the stored cursor.
  /// Cursor advances only after ingest, never backwards.
  Future<bool> pullRoom(String room) async {
    if (!Rooms.isValid(room)) return false;
    if (!crypto.isReady) await crypto.init();
    final chat = await db.chat(room);
    if (chat != null &&
        (chat.left ||
            chat.joinState == 'waiting' ||
            chat.joinState == 'declined')) {
      return false; // approval gate: meta/joinreq only, no messages
    }
    var cursor = int.tryParse(await db.setting('sync_cursor:$room') ?? '') ?? 0;
    var changed = false;
    for (var page = 0; page < 10; page++) {
      final List<Map<String, dynamic>> events;
      final int next;
      try {
        (events, next) = await api.pullMessages(
          room: room,
          since: cursor,
          limit: 100,
          pubkey: _pubkey.isEmpty ? null : _pubkey,
        );
      } catch (_) {
        return changed;
      }
      for (final raw in events) {
        final inbound = await _ingestEvent(raw, room);
        if (inbound != null) {
          changed = await _file(room, inbound) || changed;
        }
      }
      if (next > cursor) {
        cursor = next;
        await db.setSetting('sync_cursor:$room', '$cursor');
      }
      if (events.length < 100) break;
    }
    return changed;
  }

  /// Ingest one MQTT inner object on the messages channel.
  Future<void> ingestObject(String room, Map<String, dynamic> object) =>
      ingestChannel(room, 'messages', object);

  /// Dispatch one MQTT payload by channel (PWA topics): messages,
  /// meta/joinreq/deletes/presence (group), keybundle/keydist/
  /// keyreq (E2EE).
  Future<void> ingestChannel(
    String room,
    String channel,
    Map<String, dynamic> object,
  ) async {
    if (!Rooms.isValid(room)) return;
    try {
      await _ingestChannel(room, channel, object);
    } catch (_) {
      // Junk/hostile payloads and transient store errors must
      // never take down the sync loop; keyreq/bundle republish
      // heals a dropped key exchange.
    }
  }

  Future<void> _ingestChannel(
    String room,
    String channel,
    Map<String, dynamic> object,
  ) async {
    if (!crypto.isReady) await crypto.init();
    switch (channel) {
      case 'meta':
        if (Rooms.isGroup(room)) await groups.applyMeta(room, object);
      case 'joinreq':
        if (Rooms.isGroup(room)) await groups.ingestJoinRequest(room, object);
      case 'deletes':
        if (Rooms.isGroup(room)) await _ingestDelete(room, object);
      case 'presence':
        if (Rooms.isGroup(room)) await groups.ingestPresence(room, object);
      case 'messages':
        final chat = await db.chat(room);
        if (chat != null &&
            (chat.left ||
                chat.joinState == 'waiting' ||
                chat.joinState == 'declined')) {
          return;
        }
        await _ingestMessageObject(room, object);
      case 'keybundle':
        await crypto.ingestBundle(room, object);
        await retryLocked();
      case 'keydist':
        final status = await crypto.ingestKeyDist(room, object);
        if (status == 'ok') await retryLocked();
      case 'keyreq':
        await crypto.ingestKeyReq(room, object);
    }
  }

  /// Delete side event: v2 envelope (E2EE rooms / native) is
  /// decrypted first, inner id must match the envelope, and the
  /// signed proof inside must belong to the envelope sender.
  /// Plaintext is accepted only for non-E2EE rooms (PWA legacy);
  /// GroupService re-checks author/admin + proof binding.
  Future<void> _ingestDelete(String room, Map<String, dynamic> object) async {
    if (object['v'] == 2 && object['enc'] == 1) {
      final inner = await crypto.decryptEnvelope(room, object);
      if (inner == null) {
        final from = object['from'];
        if (from is String) {
          unawaited(
            crypto.requestKeys(room, from, dist: object['dist'] as String?),
          );
        }
        return;
      }
      if (inner['id'] != object['id']) return;
      final proof = inner['proof'];
      if (proof is Map && proof['pubkey'] != object['from']) return;
      await groups.ingestDelete(room, inner, decrypted: true);
      return;
    }
    await groups.ingestDelete(room, object);
  }

  /// Ingest one MQTT messages object (v1 plain or v2 envelope).
  Future<void> _ingestMessageObject(
    String room,
    Map<String, dynamic> object,
  ) async {
    if (!Rooms.isValid(room)) return;
    final inbound = await _inboundFromObject(room, object);
    if (inbound == null) return;
    if (await _file(room, inbound)) onChanged?.call();
  }

  /// v2 envelope -> decrypted inner -> Inbound; failure -> locked
  /// placeholder + keyreq. v1 -> plain parse (legacy readable).
  Future<Inbound?> _inboundFromObject(
    String room,
    Map<String, dynamic> object, {
    String? authorPubkey,
  }) async {
    if (object['v'] == 2 && object['enc'] == 1) {
      final from = object['from'];
      if (from is String && authorPubkey != null && authorPubkey != from) {
        return null; // signer binding
      }
      if (from == _pubkey) {
        // Own envelope echo: confirm outbox, never file twice.
        return Envelope.parseObject(
          object,
          room: room,
          myPubkey: _pubkey,
          myDeviceId: _deviceId,
          authorPubkey: authorPubkey,
        );
      }
      final inner = await crypto.decryptEnvelope(room, object);
      if (inner != null) {
        // Inner id must match envelope id (PWA encryptObject).
        if (inner['id'] != object['id']) return null;
        return Envelope.parseObject(
          inner,
          room: room,
          myPubkey: _pubkey,
          myDeviceId: _deviceId,
          authorPubkey: from as String?,
        );
      }
      // Locked: file placeholder with ciphertext, ask for keys.
      final locked = Envelope.parseObject(
        object,
        room: room,
        myPubkey: _pubkey,
        myDeviceId: _deviceId,
        authorPubkey: authorPubkey,
      );
      if (locked != null && from is String) {
        unawaited(
          crypto.requestKeys(room, from, dist: object['dist'] as String?),
        );
      }
      return locked;
    }
    return Envelope.parseObject(
      object,
      room: room,
      myPubkey: _pubkey,
      myDeviceId: _deviceId,
      authorPubkey: authorPubkey,
    );
  }

  /// Signed server event -> Inbound (decrypting v2).
  Future<Inbound?> _ingestEvent(Map<String, dynamic> raw, String room) async {
    final event = NostrEvent.tryParse(raw);
    if (event == null || event.kind != 1) return null;
    if (event.tag('c') != 'messages' || event.tag('g') != room) return null;
    if (!await event.verify()) return null;
    Object? content;
    try {
      content = jsonDecode(event.content);
    } catch (_) {
      return null;
    }
    if (content is! Map<String, dynamic>) return null;
    return _inboundFromObject(room, content, authorPubkey: event.pubkey);
  }

  /// Retry locked placeholders whose sender key may have arrived.
  /// Optionally re-ask senders for keys (boot / bundle refresh).
  Future<void> retryLocked({bool requestKeys = false}) async {
    if (!crypto.isReady) return;
    var changed = false;
    for (final message in await db.lockedMessages()) {
      final from = message.senderPubkey;
      if (from == null || message.envelopeSkm == null) continue;
      final inner = await crypto.decryptEnvelope(message.chatId, {
        'v': 2,
        'enc': 1,
        'id': message.id,
        'from': from,
        'dist': message.envelopeDist,
        'room': message.chatId,
        'skm': message.envelopeSkm,
        'ts': message.createdAt,
        'push': 1,
      });
      if (inner == null) {
        if (requestKeys) {
          unawaited(
            crypto.requestKeys(
              message.chatId,
              from,
              dist: message.envelopeDist,
            ),
          );
        }
        continue;
      }
      final inbound = Envelope.parseObject(
        inner,
        room: message.chatId,
        myPubkey: _pubkey,
        myDeviceId: _deviceId,
        authorPubkey: from,
      );
      if (inbound == null) continue;
      await db.unlockMessage(
        Message(
          id: message.id,
          chatId: message.chatId,
          sender: inbound.message.sender,
          body: inbound.message.body,
          createdAt: message.createdAt,
          mine: false,
          status: MessageStatus.sent,
          senderPubkey: from,
          mediaName: inbound.message.mediaName,
          mediaType: inbound.message.mediaType,
          mediaSize: inbound.message.mediaSize,
          mediaUrl: inbound.message.mediaUrl,
          mediaData: inbound.message.mediaData,
        ),
      );
      changed = true;
    }
    if (changed) onChanged?.call();
  }

  Future<bool> _file(String room, Inbound inbound) async {
    final message = inbound.message;
    if (inbound.ownEcho) {
      // Confirm my pending copy; never unread/notify for myself.
      final existing = await db.messageById(message.id);
      if (existing != null && existing.status != MessageStatus.sent) {
        await db.completeOutbox(message.id);
        return true;
      }
      return false;
    }
    await db.insertChatIfAbsent(
      Chat(
        id: room,
        kind: Rooms.isDm(room) ? ChatKind.dm : ChatKind.group,
        title: Rooms.isDm(room) ? message.sender : 'Group',
        lastAt: message.createdAt,
      ),
    );
    final existingChat = await db.chat(room);
    if (existingChat != null && existingChat.left) return false;
    final isOpen = openChatId?.call() == room;
    final inserted = await db.insertIncoming(message, countUnread: !isOpen);
    if (!inserted) return false;
    if (Rooms.isGroup(room) && message.senderId != null) {
      await db.noteMemberSeen(
        room,
        memberId: message.senderId!,
        name: message.sender,
        username: inbound.senderUsername,
        code: inbound.senderCode,
        country: inbound.senderCountry,
        pubkey: message.senderPubkey,
        atMs: message.createdAt,
      );
    }
    await groups.applyPendingDelete(room, message.id);
    if (message.hasMedia && autoDownloadMedia) {
      unawaited(_saveInboundMedia(message));
    }
    final chat = await db.chat(room);
    if (!isOpen && chat != null && !chat.muted) {
      await notifications.showMessage(
        chatId: room,
        title: chat.kind == ChatKind.dm
            ? message.sender
            : '${chat.title} · ${message.sender}',
        body: message.locked ? 'New message' : message.body,
        showPreview: showPreview && !message.locked,
        badgeCount: await db.totalUnread(),
      );
    }
    return true;
  }
}

extension SyncMedia on SyncEngine {
  /// Received media lands on THIS phone's storage; the delivery
  /// copy (inline data / hosted URL) is then cleared from SQLite.
  Future<void> _saveInboundMedia(Message message) async {
    try {
      File? saved;
      if (message.mediaData != null) {
        saved = await mediaStore.saveDataUrl(
          chatId: message.chatId,
          messageId: message.id,
          fileName: message.mediaName ?? 'file',
          dataUrl: message.mediaData!,
        );
      } else if (message.mediaUrl != null) {
        final bytes = await blossom.download(message.mediaUrl!);
        if (bytes != null) {
          saved = await mediaStore.saveBytes(
            chatId: message.chatId,
            messageId: message.id,
            fileName: message.mediaName ?? 'file',
            bytes: bytes,
          );
        }
      }
      if (saved != null) {
        await db.updateMessageMedia(
          message.copyWith(mediaPath: saved.path, clearDelivery: true),
        );
        onChanged?.call();
      }
    } catch (_) {}
  }

  /// Manual download (auto-download off): same on-device save.
  Future<bool> downloadMedia(Message message) async {
    await _saveInboundMedia(message);
    final updated = await db.messageById(message.id);
    return updated?.mediaOnDevice ?? false;
  }
}
