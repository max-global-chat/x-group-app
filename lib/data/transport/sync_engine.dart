import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../api_client.dart';
import '../database.dart';
import '../identity_service.dart';
import '../models.dart';
import '../media_store.dart';
import '../notification_service.dart';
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
/// E2EE honesty: group sends are v1 plaintext (PWA renders them
/// marked plain in an encrypted room); DM sends are HELD in the
/// outbox — DMs promise Signal encryption and this build cannot
/// do it yet, so it never downgrades a DM to plaintext. Inbound
/// v2 envelopes file as locked placeholders.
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
    GroupService? groupService,
  }) : mediaStore = mediaStore ?? MediaStore(),
       blossom = blossom ?? BlossomClient() {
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

  /// Group meta/members/join-approval (slice 5).
  late final GroupService groups;

  Timer? _timer;
  bool _busy = false;
  bool _started = false;
  StreamSubscription<(String, String, Map<String, dynamic>)>? _mqttSub;

  String get _pubkey => identity.publicKeyHex ?? '';
  String get _deviceId => identity.deviceId ?? '';

  Future<void> start() async {
    if (_started) return;
    _started = true;
    final rooms = await _syncRooms();
    final transport = mqtt;
    if (transport != null) {
      _mqttSub = transport.inbound.listen((event) async {
        await ingestChannel(event.$1, event.$2, event.$3);
      });
      unawaited(transport.connect(rooms));
    }
    await syncNow();
    _timer = Timer.periodic(
      const Duration(seconds: 15),
      (_) => unawaited(syncNow()),
    );
  }

  Future<void> dispose() async {
    _timer?.cancel();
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

  /// Publish every due outbox row. DM rows are held (see class
  /// doc); saved messages never enter the outbox.
  Future<void> flushOutbox() async {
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
      if (Rooms.isDm(message.chatId)) continue; // held for E2EE
      if (!Rooms.isValid(message.chatId)) continue;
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
        final inbound = await Envelope.parseEvent(
          raw,
          room: room,
          myPubkey: _pubkey,
          myDeviceId: _deviceId,
        );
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

  /// Dispatch one MQTT object by channel (PWA topics).
  Future<void> ingestChannel(
    String room,
    String channel,
    Map<String, dynamic> object,
  ) async {
    if (!Rooms.isValid(room)) return;
    switch (channel) {
      case 'meta':
        if (Rooms.isGroup(room)) await groups.applyMeta(room, object);
      case 'joinreq':
        if (Rooms.isGroup(room)) await groups.ingestJoinRequest(room, object);
      case 'deletes':
        if (Rooms.isGroup(room)) await groups.ingestDelete(room, object);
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
        final inbound = Envelope.parseObject(
          object,
          room: room,
          myPubkey: _pubkey,
          myDeviceId: _deviceId,
        );
        if (inbound == null) return;
        if (await _file(room, inbound)) onChanged?.call();
    }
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
