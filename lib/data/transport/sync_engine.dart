import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart' show Sha256;

import '../api_client.dart';
import '../device_first.dart';
import '../database.dart';
import '../identity_service.dart';
import '../models.dart';
import '../media_store.dart';
import '../notification_service.dart';
import '../p6_settings.dart';
import '../crypto/signal_crypto.dart';
import '../group_meta.dart';
import '../group_roles.dart';
import '../group_service.dart';
import '../hardening.dart';
import '../privacy/privacy_database.dart';
import '../privacy/privacy_models.dart';
import 'blossom_client.dart';
import 'chunked_media.dart';
import 'envelope.dart';
import 'media_crypto.dart';
import 'mqtt_transport.dart';
import 'nostr_transport.dart';
import 'nostr_event.dart';

/// Transport + sync engine: makes native messages actually deliver
/// to/from the PWA.
///
/// Legs (same race as the PWA, first confirmation wins):
///  1. Server publish/pull — durable store-and-forward on the
///     existing Hostinger backend, cursor per room in settings.
///  2. MQTT wss QoS 1 on `<room>/messages` — instant leg.
///  3. Nostr relays — signed kind-1 events, per-relay subs,
///     transports.json list + scoring (slice 8). Key exchange,
///     meta/joinreq/deletes/presence/profile/side-events ride
///     MQTT + relays; either confirming counts.
/// Inbound from any leg dedupes by message id in SQLite.
///
/// E2EE: every send (group + DM) is a Signal Sender-Keys v2
/// envelope, PWA-compatible (see crypto/). If encryption is
/// unavailable the send stays in the outbox — never plaintext.
/// Inbound v2 decrypts to the real message; failure files a
/// pending placeholder (ciphertext kept, shown only as
/// "Receiving message…", never counted unread) and auto-heals:
/// bundle re-announce + DM hello + keyreq on a bounded backoff
/// until the sender key lands and the row unlocks in place.
/// Key exchange rides MQTT + relay keybundle/keydist/keyreq;
/// the server leg stores only c=messages envelopes.
class SyncEngine {
  SyncEngine({
    required this.db,
    required this.api,
    required this.identity,
    required this.notifications,
    required this.profile,
    this.mqtt,
    this.nostr,
    this.onChanged,
    this.openChatId,
    this.showPreview = true,
    MediaStore? mediaStore,
    BlossomClient? blossom,
    this.autoDownloadMedia = true,
    this.mentionsOnlyLargeGroups = true,
    this.deviceFirst = DeviceFirstSettings.defaults,
    this.networkKind = NetworkKind.unknown,
    CryptoService? crypto,
    GroupService? groupService,
    this.privacyGate,
    this.p6 = P6Settings.defaults,
  }) : mediaStore = mediaStore ?? MediaStore(),
       blossom = blossom ?? BlossomClient(),
       crypto = crypto ?? SignalCrypto(db: db, identity: identity) {
    final c = this.crypto;
    if (c is SignalCrypto) {
      c.publishChannel = (room, channel, object) =>
          publishChannelBoth(room, channel, object);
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
    groups.publishChannel = (room, channel, object) =>
        publishChannelBoth(room, channel, object);
    groups.onMemberRemoved = (room, memberId, pubkey) =>
        this.crypto.purgeRoomMember(room, pubkey: pubkey, deviceId: memberId);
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
  final NostrTransport? nostr;
  final void Function()? onChanged;

  /// Ghost mode: publish no presence/profile/typing at all.
  final String? Function()? openChatId;
  bool showPreview;
  bool autoDownloadMedia;

  /// Low-RAM mode: smaller pages, fewer parallel rooms, slower
  /// background timers (Settings toggle / memory heuristic).
  LowRamPolicy lowRam = const LowRamPolicy(enabled: false);

  /// Transfer progress for UI (chunked upload/download).
  void Function(MediaTransfer transfer)? onTransfer;

  /// Download failure for UI banners (was swallowed silently).
  void Function(Message message, String reason)? onDownloadFailed;

  /// Notification digest: batch bursts per chat into one
  /// summary (flush at 5 messages or 60s quiet). Off = one
  /// notification per message (previous behaviour).
  bool digestNotifications = false;
  final Map<String, List<(String, String)>> _digestLines = {};
  final Map<String, String> _digestTitles = {};
  final Map<String, Timer> _digestTimers = {};

  Future<void> _notifyMessage(
    String room,
    Chat chat,
    Message message, {
    bool viewOnce = false,
  }) async {
    if (_signedOut) return;
    final title = chat.kind == ChatKind.dm
        ? message.sender
        : '${chat.title} · ${message.sender}';
    final body = notificationBody(message, viewOnce: viewOnce);
    if (!digestNotifications) {
      await notifications.showMessageOnce(
        alertId: message.id,
        chatId: room,
        title: title,
        body: body,
        // Pending body is the neutral "Receiving message…":
        // safe to preview, leaks nothing, upgrades in place
        // when the key lands. Badge counts readable only
        // (totalUnread excludes pending rows by construction).
        showPreview: showPreview && !viewOnce && message.expiresAt == null,
        badgeCount: await db.totalUnread(),
        whenMs: message.createdAt,
        chatUnread: chat.unread,
        // Pending/generic alerts get no shade actions: Reply
        // must not bypass a locked chat, and a generic alert
        // must not mark-read what the user cannot see yet.
        actions:
            !chat.lockedChat &&
            !message.locked &&
            !viewOnce &&
            message.expiresAt == null,
      );
      return;
    }
    final line = (showPreview && !viewOnce && message.expiresAt == null)
        ? '${message.sender}: $body'
        : '${message.sender}: New message';
    (_digestLines[room] ??= []).add((
      message.id,
      line.length > 120 ? line.substring(0, 120) : line,
    ));
    _digestTitles[room] = chat.kind == ChatKind.dm
        ? message.sender
        : chat.title;
    _digestTimers[room]?.cancel();
    if (_digestLines[room]!.length >= 5) {
      await flushDigest(room);
    } else {
      _digestTimers[room] = Timer(
        const Duration(seconds: 60),
        () => unawaited(flushDigest(room)),
      );
    }
  }

  Future<void> flushDigest(String room) async {
    if (await _isSignedOut()) {
      cancelDigest(room);
      return;
    }
    _digestTimers.remove(room)?.cancel();
    final lines = _digestLines.remove(room);
    if (lines == null || lines.isEmpty) return;
    if (lines.length == 1) {
      await notifications.showMessageOnce(
        alertId: lines.single.$1,
        chatId: room,
        title: _digestTitles[room] ?? 'X Group',
        body: lines.single.$2,
        showPreview: true,
        badgeCount: await db.totalUnread(),
        actions: false,
      );
      return;
    }
    await notifications.showDigestOnce(
      alertIds: [for (final l in lines) l.$1],
      chatId: room,
      title: _digestTitles[room] ?? 'X Group',
      lines: [for (final l in lines) l.$2],
      badgeCount: await db.totalUnread(),
      // Digest = summary of several messages: shade Reply /
      // Mark-read would act on the whole burst unseen.
      actions: false,
    );
  }

  void cancelDigest(String room) {
    _digestTimers.remove(room)?.cancel();
    _digestLines.remove(room);
  }

  final Set<String> _pausedTransfers = {};
  final Set<String> _transfersInFlight = {};

  bool isTransferPaused(String messageId) =>
      _pausedTransfers.contains(messageId);

  Future<void> pauseTransfer(String messageId) async {
    _pausedTransfers.add(messageId);
    final t = await db.transfer(messageId);
    if (t != null) {
      final paused = MediaTransfer(
        messageId: t.messageId,
        chatId: t.chatId,
        kind: t.kind,
        state: 'paused',
        totalChunks: t.totalChunks,
        doneChunks: t.doneChunks,
        manifest: t.manifest,
      );
      await db.saveTransfer(paused);
      onTransfer?.call(paused);
    }
  }

  /// Resume: upload re-enters the outbox (finished chunks are
  /// skipped from the persisted manifest); download re-enters
  /// the chunk loop appending to the .part file.
  Future<void> resumeTransfer(Message message) async {
    if (await _isSignedOut()) return;
    _pausedTransfers.remove(message.id);
    final t = await db.transfer(message.id);
    if (t?.kind == 'download') {
      await downloadMedia(message);
    } else {
      await db.retryOutbox(message.id);
      await flushOutbox();
    }
  }

  /// Smart notifications: in groups over 500 members, only
  /// mentions notify (user option, default on). Unread/badge
  /// still count every message.
  bool mentionsOnlyLargeGroups = true;

  /// Ghost mode / hide-online / receipts toggles, read live from
  /// AppState on every publish so a toggle takes effect at once.
  final PrivacyGate Function()? privacyGate;
  PrivacyGate get gate => privacyGate?.call() ?? PrivacyGate.open;

  bool _audienceAllowsRoom(
    PrivacyAudience audience,
    String settingId,
    Chat? chat,
    String room,
  ) => audience.allowsRoom(
    isDm: chat?.kind == ChatKind.dm || Rooms.isDm(room),
    peerPubkey: chat?.peerPubkey,
    excepted: p6.exceptedFor(settingId),
  );

  /// Auto-download decision: per-chat override wins, then the
  /// global toggle + per-network/type rule + per-network size
  /// cap (phase-6). View-once always downloads (private store).
  bool _autoDownloadAllowed(Chat? chat, Message message) {
    if (message.viewOnce) return true;
    return switch (chat?.autoDownload) {
      'always' => true,
      'never' => false,
      _ =>
        autoDownloadMedia &&
            deviceFirst.shouldAutoDownload(
              mediaKindOf(
                mimeType: message.mediaType,
                fileName: message.mediaName,
              ),
              networkKind,
            ) &&
            p6.autoDownloadSizeAllowed(message.mediaSize, networkKind.name),
    };
  }

  Future<void> _recordUsage({
    int sent = 0,
    int received = 0,
    int sentMedia = 0,
    int receivedMedia = 0,
  }) async {
    try {
      final usage = NetworkUsage.decode(
        await db.setting(NetworkUsage.storageKey),
      );
      await db.setSetting(
        NetworkUsage.storageKey,
        usage
            .add(
              sent: sent,
              received: received,
              sentMedia: sentMedia,
              receivedMedia: receivedMedia,
            )
            .encode(),
      );
    } catch (_) {
      // Counters are informational; never break sync for them.
    }
  }

  /// Device-first: per-network/type auto-download, gallery
  /// save, and ACK-purge of the server relay copy once the
  /// message/media is stored on this phone.
  DeviceFirstSettings deviceFirst;
  NetworkKind networkKind;

  /// Phase-6 settings, kept current by AppState (UI isolate)
  /// and loaded from the settings row in the wake isolate.
  /// Enforced here: audiences, keep-archived, group-add,
  /// media-visibility default, auto-download size caps,
  /// reaction/status alerts, network-usage counters.
  P6Settings p6;
  AdaptiveQuality get adaptiveQuality =>
      AdaptiveQuality.forNetwork(networkKind);

  /// Ephemeral awareness (slice 6): typing/presence/profile are
  /// public metadata like the PWA — never message content.
  void Function(String room, String id, String name)? onTyping;
  void Function(String room, String id, String name)? onPresence;
  final MediaStore mediaStore;
  final BlossomClient blossom;
  final CryptoService crypto;

  /// Group meta/members/join-approval (slice 5).
  late final GroupService groups;

  Timer? _timer;
  Timer? _bundleTimer;
  bool _busy = false;
  bool _started = false;

  /// Explicit Logout gate. In-memory for the live process
  /// (set by [stopForSignOut] before any await can race a
  /// timer/wake), and read from the DB settings for fresh
  /// isolates (closed-app wake / shade reply construct a new
  /// engine): signed_out + signed_out_explicit, the same pair
  /// AppState requires before showing Welcome. While gated,
  /// nothing pulls, publishes, files, decrypts or notifies —
  /// chats stay on the phone, sync resumes on re-login.
  bool _signedOut = false;
  bool get signedOutGate => _signedOut;

  Future<bool> _isSignedOut() async {
    if (_signedOut) return true;
    try {
      if ((await db.setting('signed_out_explicit')) == '1' &&
          (await db.setting('signed_out')) == '1') {
        _signedOut = true;
        return true;
      }
    } catch (_) {
      // A settings read failure must not silently stop sync
      // for a signed-in user; the in-memory gate still holds
      // for an explicit logout in this process.
    }
    return false;
  }

  /// Logout: stop timers/heal/digest and drop inbound at the
  /// gate. Transports are not disposed (their inbound streams
  /// close for good); gated ingest/publish makes the live
  /// sockets inert until [resumeAfterSignIn] re-subscribes.
  Future<void> stopForSignOut() async {
    _signedOut = true;
    _started = false;
    _timer?.cancel();
    _timer = null;
    _bundleTimer?.cancel();
    _bundleTimer = null;
    for (final t in _healTimers.values) {
      t.cancel();
    }
    _healTimers.clear();
    for (final t in _digestTimers.values) {
      t.cancel();
    }
    _digestTimers.clear();
    _digestLines.clear();
    _pendingNotifs.clear();
    await _mqttSub?.cancel();
    await _nostrSub?.cancel();
    _mqttSub = null;
    _nostrSub = null;
  }

  /// Re-login (Google/email): lift the gate and start again.
  /// AppState clears the DB flags first; start() re-checks.
  Future<void> resumeAfterSignIn() async {
    _signedOut = false;
    await start();
  }

  /// Safe wire-string read: poison payloads carry numbers /
  /// maps where strings belong; degrade to null, never throw.
  static String? _str(Object? v) => v is String && v.isNotEmpty ? v : null;

  /// Pending-decrypt auto-heal: one coalesced timer per room,
  /// bounded backoff, stops as soon as the room has no pending
  /// rows. No busy loop: each pass is subscribe + bundle +
  /// hello (DM) + one deduped keyreq per sender/dist.
  final Map<String, Timer> _healTimers = {};
  final Map<String, int> _healAttempts = {};
  static const healMaxAttempts = 12;

  /// 2s, 5s, 15s, 30s, then 60s cap (unit-tested).
  static int healBackoffMs(int attempt) => switch (attempt) {
    <= 0 => 2000,
    1 => 5000,
    2 => 15000,
    3 => 30000,
    _ => 60000,
  };

  /// Inbox subscription follows the CURRENT identity: Google
  /// restore can replace the pubkey after start() subscribed
  /// the boot identity's inbox, and hellos for the restored
  /// identity then never arrive (first-contact DM stranded).
  String _inboxPub24 = '';
  Future<void> _ensureInboxSubscription() async {
    if (_pubkey.length < 24) return;
    final trunc = _pubkey.substring(0, 24);
    if (trunc == _inboxPub24) return;
    _inboxPub24 = trunc;
    await mqtt?.subscribeInbox(trunc);
    // Nostr transport re-REQs when its inbox trunc changed.
    await nostr?.subscribeRooms(await _syncRooms());
  }

  StreamSubscription<(String, String, Map<String, dynamic>)>? _mqttSub;
  StreamSubscription<(String, String, Map<String, dynamic>, String)>? _nostrSub;

  /// Publish one channel object on MQTT + relays; either leg
  /// confirming counts (both keep running — dedupe downstream).
  Future<bool> publishChannelBoth(
    String room,
    String channel,
    Map<String, dynamic> object,
  ) async {
    if (await _isSignedOut()) return false;
    // Race, don't wait for both: key exchange runs inside the
    // crypto queue, so waiting on a slow relay (8s timeout) blocks
    // decrypting the very keydist this publish is trying to heal.
    // Both legs keep running; first confirmation wins.
    final legs = <Future<bool>>[
      mqtt?.publishChannel(room, channel, object) ?? Future.value(false),
      nostr?.publishChannel(room, channel, object) ?? Future.value(false),
    ];
    final completer = Completer<bool>();
    var remaining = legs.length;
    for (final leg in legs) {
      unawaited(
        leg.then(
          (ok) {
            if (ok && !completer.isCompleted) completer.complete(true);
            if (--remaining == 0 && !completer.isCompleted) {
              completer.complete(false);
            }
          },
          onError: (_) {
            if (--remaining == 0 && !completer.isCompleted) {
              completer.complete(false);
            }
          },
        ),
      );
    }
    return completer.future;
  }

  String get _pubkey => identity.publicKeyHex ?? '';
  String get _deviceId => identity.deviceId ?? '';

  Future<void> start() async {
    if (_started) return;
    if (await _isSignedOut()) return;
    _started = true;
    await crypto.init();
    final rooms = await _syncRooms();
    final transport = mqtt;
    if (transport != null) {
      _mqttSub = transport.inbound.listen((event) async {
        await ingestChannel(event.$1, event.$2, event.$3);
      });
      // Transport-ready: boot bundle publish races connect and
      // silently fails; republish + re-ask locked on every connect.
      transport.onConnected = () {
        unawaited(() async {
          if (await _isSignedOut()) return;
          await runBatched(
            await _syncRooms(),
            lowRam.roomConcurrency,
            crypto.publishBundle,
          );
          await retryLocked(requestKeys: true);
        }());
      };
      await _ensureInboxSubscription();
      unawaited(transport.connect(rooms));
    }
    final relay = nostr;
    if (relay != null) {
      _nostrSub = relay.inbound.listen((event) async {
        await ingestChannel(
          event.$1,
          event.$2,
          event.$3,
          authorPubkey: event.$4,
        );
      });
      unawaited(relay.connect(rooms));
    }
    unawaited(runBatched(rooms, lowRam.roomConcurrency, crypto.publishBundle));
    await retryLocked(requestKeys: true);
    // Pending rows that survived the boot ask keep healing on
    // the bounded backoff, not only on the 60s bundle timer:
    // reopening the app is exactly when a stuck DM must retry.
    await _scheduleHealForLockedRooms();
    await syncNow();
    _timer = Timer.periodic(lowRam.syncInterval, (_) => unawaited(syncNow()));
    // Bundle republish (PWA: every 60s) — a peer who was offline
    // learns our bundle, and their bundle/keydist heals us.
    _bundleTimer = Timer.periodic(lowRam.bundleInterval, (_) async {
      if (await _isSignedOut()) return;
      await runBatched(
        await _syncRooms(),
        lowRam.roomConcurrency,
        crypto.publishBundle,
      );
      // A locked message must keep asking (debounced per dist in
      // crypto) until its sender answers — boot-only keyreq left
      // live DMs locked forever when the sender was offline or in
      // another room at first ask (live 20 Dec 2026).
      await retryLocked(requestKeys: true);
    });
  }

  Future<void> dispose() async {
    _timer?.cancel();
    _bundleTimer?.cancel();
    for (final t in _healTimers.values) {
      t.cancel();
    }
    _healTimers.clear();
    for (final t in _digestTimers.values) {
      t.cancel();
    }
    final c = crypto;
    if (c is SignalCrypto) c.dispose();
    await _mqttSub?.cancel();
    await _nostrSub?.cancel();
    await mqtt?.dispose();
    await nostr?.dispose();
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
    if (await _isSignedOut()) return;
    if (_busy) return;
    _busy = true;
    try {
      await sweepExpired();
      await flushOutbox();
      final rooms = await _syncRooms();
      final transport = mqtt;
      if (transport != null && !transport.connected) {
        unawaited(transport.connect(rooms));
      }
      await mqtt?.subscribeRooms(rooms);
      await nostr?.subscribeRooms(rooms);
      await _ensureInboxSubscription();
      await flushSideEvents();
      // Bounded fanout (was fully serial: 100 rooms = 100 round
      // trips before any pull; unbounded would storm sockets).
      final chatsByRoom = {for (final c in await db.chats()) c.id: c};
      final joinByRoom = {
        for (final e in chatsByRoom.entries) e.key: e.value.joinState,
      };
      await runBatched(rooms, lowRam.roomConcurrency, (room) async {
        // Waiting/banned/removed: no presence/profile/bundle.
        if (Rooms.isGroup(room) && joinByRoom[room] != 'joined') return;
        // Ghost/hide-online/last-seen audience: presence only
        // where the audience allows (contacts = DM rooms only;
        // a group broadcast cannot exclude non-contacts).
        if (!gate.hidePresence &&
            _audienceAllowsRoom(
              p6.lastSeen,
              'lastSeen',
              chatsByRoom[room],
              room,
            )) {
          await groups.publishPresence(room);
        }
        await publishProfile(room, chat: chatsByRoom[room]);
      });
      await _republishOwnStatus();
      final chatById = {for (final c in await db.chats()) c.id: c};
      await runBatched(
        rooms.where(Rooms.isGroup).toList(),
        lowRam.roomConcurrency,
        (room) async {
          if (chatById[room]?.joinState == 'waiting') {
            await groups.publishJoinRequest(room);
          }
        },
      );
      final pulls = await runBatched(rooms, lowRam.roomConcurrency, pullRoom);
      var changed = pulls.any((c) => c);
      await retryLocked();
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
    paths.addAll(await db.deleteExpiredStatus());
    for (final path in paths) {
      try {
        await File(path).delete();
      } catch (_) {
        // Already gone; row deletion is what matters.
      }
    }
    if (paths.isNotEmpty) onChanged?.call();
  }

  Future<void>? _flushOutboxInFlight;
  bool _flushOutboxAgain = false;

  /// Publish every due outbox row, encrypted v2 (group + DM).
  /// Rows stay held while crypto is not ready — never plaintext.
  /// Saved messages never enter the outbox.
  ///
  /// Single-flight: send paths, the sync timer, wake replies
  /// and resume all call this, often concurrently. Without the
  /// guard two flushes snapshot the same rows and publish the
  /// same message twice (and double-count backoff on failure).
  /// A call during a flush joins it and queues one more pass,
  /// so a message enqueued mid-flush still goes out promptly
  /// and its caller waits for that pass.
  Future<void> flushOutbox() {
    final inFlight = _flushOutboxInFlight;
    if (inFlight != null) {
      _flushOutboxAgain = true;
      return inFlight;
    }
    // Completer first: the body may complete synchronously
    // (nothing due), and the in-flight slot must already hold
    // this future before it runs — a late-final self-reference
    // throws in that case and a stale completed future would
    // swallow every later flush.
    final completer = Completer<void>();
    _flushOutboxInFlight = completer.future;
    () async {
      try {
        do {
          _flushOutboxAgain = false;
          await _flushOutboxOnce();
        } while (_flushOutboxAgain);
        completer.complete();
      } catch (e, st) {
        completer.completeError(e, st);
      } finally {
        if (identical(_flushOutboxInFlight, completer.future)) {
          _flushOutboxInFlight = null;
        }
        _flushOutboxAgain = false;
      }
    }();
    return completer.future;
  }

  Future<void> _flushOutboxOnce() async {
    if (await _isSignedOut()) return;
    if (!crypto.isReady) await crypto.init();
    final now = DateTime.now().millisecondsSinceEpoch;
    final rows = await db.pendingOutbox(
      dueBeforeMs: now,
      limit: lowRam.outboxBatch,
    );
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
      // Paused chunked upload stays queued without burning
      // backoff attempts or flipping to the failed tick.
      if (_pausedTransfers.contains(messageId)) continue;
      if (!crypto.isReady) continue; // held, never plaintext
      final chat = await db.chat(message.chatId);
      if (chat == null || chat.left || chat.joinState != 'joined') {
        continue; // left / awaiting approval: never send
      }
      await db.setMessageStatus(messageId, MessageStatus.sending);
      final ok = await _publish(message);
      if (ok) {
        await _recordUsage(
          sent: message.body.length + message.mediaSize,
          sentMedia: message.mediaSize,
        );
        await db.completeOutbox(messageId);
        if (message.viewOnce) {
          // Sender copy burns once delivered (WhatsApp parity):
          // placeholder + opened state remain, media is gone.
          final path = await db.scrubViewOnce(messageId, markOpened: false);
          if (path != null) {
            try {
              await File(path).delete();
            } catch (_) {}
          }
        }
        changed = true;
      } else {
        await db.failOutbox(messageId, now);
        // Backoff ladder exhausted (attempts>=7 in failOutbox):
        // surface failed tick with tap-to-retry; row stays queued.
        final rows = await db.pendingOutbox();
        final row = rows.where((r) => r['message_id'] == messageId).firstOrNull;
        final attempts = (row?['attempts'] as int?) ?? 0;
        await db.setMessageStatus(
          messageId,
          attempts >= 7 ? MessageStatus.failed : MessageStatus.pending,
        );
        changed = true;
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
      EncryptedMedia? enc;
      Map<String, dynamic>? chunksJson;
      if (ChunkedMedia.shouldChunk(message.mediaSize)) {
        // Large file: per-chunk AES-GCM ciphertext uploads with
        // persisted manifest (pause/kill/restart resumes).
        final manifest = await _uploadChunked(message, file);
        if (manifest == null) return false;
        chunksJson = manifest.toJson();
      } else if (message.mediaSize <=
          (AdaptiveQuality.forNetwork(networkKind).maxBytes <
                  Envelope.inlineMediaMaxBytes
              ? AdaptiveQuality.forNetwork(networkKind).maxBytes
              : Envelope.inlineMediaMaxBytes)) {
        // Inline cap aligned with web (~180KB); on slow links
        // the adaptive cap routes to hosted instead.
        // Inline: bytes ride inside the Signal envelope itself.
        final bytes = await file.readAsBytes();
        dataUrl =
            'data:${message.mediaType ?? 'application/octet-stream'};base64,${base64Encode(bytes)}';
      } else {
        // Hosted: AES-256-GCM BEFORE upload (PWA protocol). Key
        // inside the E2EE envelope; Blossom sees ciphertext only.
        // Encryption failure = stay in outbox, never plaintext.
        try {
          enc = await MediaCrypto.encrypt(await file.readAsBytes());
        } catch (_) {
          return false;
        }
        url = await blossom.uploadBytes(
          bytes: enc.bytes,
          secret: identity.secret,
          contentType: 'application/octet-stream',
        );
        if (url == null) return false;
      }
      object = Envelope.plainMedia(
        message: message,
        fromId: _deviceId,
        name: p.displayName,
        code: p.code,
        dataUrl: dataUrl,
        url: url,
        mediaKey: enc?.keyB64,
        mediaIv: enc?.ivB64,
        mediaTag: enc?.tagB64,
        mediaHash: enc?.hashHex,
        chunks: chunksJson,
        username: p.username,
      );
    } else if (message.isContact) {
      object = Envelope.plainContact(
        message: message,
        fromId: _deviceId,
        name: p.displayName,
        code: p.code,
        username: p.username,
      );
    } else if (message.isEvent) {
      object = Envelope.plainEvent(
        message: message,
        fromId: _deviceId,
        name: p.displayName,
        code: p.code,
        username: p.username,
      );
    } else if (message.isPoll) {
      object = Envelope.plainPoll(
        message: message,
        fromId: _deviceId,
        name: p.displayName,
        code: p.code,
        username: p.username,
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
    final signed = await Envelope.signedEvent(
      secret: identity.secret,
      room: message.chatId,
      object: object,
    );
    // Server leg is REQUIRED for 'sent': it stores the envelope
    // and fires the FCM wake. First-ack-wins (MQTT/Nostr) could
    // complete the outbox before the server leg landed, so a
    // closed phone was never woken (23 Dec). Other legs are
    // supplementary and keep running in background.
    final serverLeg = () async {
      try {
        final event = signed;
        await api.publishMessage(
          room: message.chatId,
          event: event.toJson(),
          deviceId: _deviceId,
          // Kind ONLY: no plaintext text/name/filename to server.
          pushPreview: {
            'kind': message.isPoll
                ? 'poll'
                : message.isSticker
                ? 'sticker'
                : message.isContact
                ? 'contact'
                : message.isEvent
                ? 'event'
                : message.hasMedia
                ? (message.isVoice
                      ? 'voice'
                      : message.isImage
                      ? 'photo'
                      : 'file')
                : 'text',
          },
        );
        return true;
      } catch (_) {
        return false;
      }
    }();
    final legs = <Future<bool>>[serverLeg];
    final transport = mqtt;
    if (transport != null) {
      legs.add(transport.publish(message.chatId, object));
    }
    final relay = nostr;
    if (relay != null) {
      // Same signed event the server leg stores.
      legs.add(relay.publishEvent(signed));
    }
    for (final leg in legs.skip(1)) {
      unawaited(leg.catchError((_) => false));
    }
    return serverLeg.timeout(
      const Duration(seconds: 20),
      onTimeout: () => false,
    );
  }

  /// Pull new envelopes for one room from the stored cursor.
  /// Cursor advances only after ingest, never backwards.
  /// [notify] false = silent backfill. History from before
  /// this phone joined the chat never alerts (see _file);
  /// a push wake passes [notify] true explicitly.
  Future<bool> pullRoom(String room, {bool? notify}) async {
    if (!Rooms.isValid(room)) return false;
    if (await _isSignedOut()) {
      // Not a pull failure: a wake that races logout must not
      // fall back to a generic alert (wake_service keys that
      // off lastPullOk).
      lastPullOk = true;
      return false;
    }
    if (!crypto.isReady) await crypto.init();
    final chat = await db.chat(room);
    if (chat != null &&
        (chat.left ||
            chat.joinState == 'waiting' ||
            chat.joinState == 'declined' ||
            chat.joinState == 'banned' ||
            chat.joinState == 'removed' ||
            chat.joinState == 'full')) {
      return false; // approval/full/banned gate: meta only
    }
    var cursor = int.tryParse(await db.setting('sync_cursor:$room') ?? '') ?? 0;
    final alert = notify ?? true;
    var changed = false;
    // Refcounted deferral: syncNow pulls rooms concurrently, so
    // a plain bool let the first finisher flush (and un-defer)
    // while other rooms were still filing — per-envelope buzz
    // for those, then the last finisher restored defer=true
    // forever and every later alert was silently swallowed.
    // Only the pull that brings the count back to zero flushes.
    _deferNotifDepth++;
    try {
      for (var page = 0; page < 10; page++) {
        final List<Map<String, dynamic>> events;
        final int next;
        try {
          (events, next) = await api.pullMessages(
            room: room,
            since: cursor,
            limit: lowRam.pullPageSize,
            pubkey: _pubkey.isEmpty ? null : _pubkey,
          );
        } catch (_) {
          lastPullOk = false;
          return changed;
        }
        for (final raw in events) {
          // Per-event isolation: one poison event (hostile
          // shapes, a decrypt/store throw) must never abort
          // the page, block the cursor, or starve every later
          // message in the room behind it on every pull.
          try {
            final inbound = await _ingestEvent(raw, room);
            if (inbound != null) {
              changed = await _file(room, inbound, notify: alert) || changed;
            }
          } catch (_) {
            // Skip this event; the cursor still advances past
            // the page below, so it cannot wedge the room.
          }
        }
        final advanced = advanceCursor(cursor, next);
        if (advanced > cursor) {
          cursor = advanced;
          await db.setSetting('sync_cursor:$room', '$cursor');
          unawaited(api.ackMessages(room, cursor));
        }
        if (events.length < lowRam.pullPageSize) break;
      }
      lastPullOk = true;
      return changed;
    } finally {
      // Decrement on EVERY exit (success, pull failure, throw):
      // a stuck depth would suppress all future alerts.
      if (--_deferNotifDepth <= 0) {
        _deferNotifDepth = 0;
        await _flushPendingNotifs();
      }
    }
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
    Map<String, dynamic> object, {
    String? authorPubkey,
  }) async {
    if (await _isSignedOut()) return;
    if (channel == 'hello' || channel == 'dmhello') {
      try {
        await _ingestDmHello(object, authorPubkey: authorPubkey);
      } catch (_) {}
      return;
    }
    if (!Rooms.isValid(room)) return;
    try {
      await _ingestChannel(room, channel, object, authorPubkey: authorPubkey);
    } catch (_) {
      // Junk/hostile payloads and transient store errors must
      // never take down the sync loop; keyreq/bundle republish
      // heals a dropped key exchange.
    }
  }

  Future<void> _ingestChannel(
    String room,
    String channel,
    Map<String, dynamic> object, {
    String? authorPubkey,
  }) async {
    if (!crypto.isReady) await crypto.init();
    // While waiting/banned/removed/full/left only meta (to learn
    // approval) and joinreq traffic apply; everything else drops.
    if (channel != 'meta' && channel != 'joinreq') {
      final chat = await db.chat(room);
      if (chat != null &&
          (chat.left ||
              const {
                'waiting',
                'declined',
                'banned',
                'removed',
                'full',
              }.contains(chat.joinState))) {
        return;
      }
    }
    switch (channel) {
      case 'meta':
        if (Rooms.isGroup(room)) await groups.applyMeta(room, object);
      case 'joinreq':
        if (Rooms.isGroup(room)) await groups.ingestJoinRequest(room, object);
      case 'deletes':
        // DM deletes route too (author-only, E2EE envelope).
        await _ingestDelete(room, object, authorPubkey: authorPubkey);
      case 'presence':
        if (await db.isBlocked(
          pubkey: _str(object['pub']),
          deviceId: _str(object['id']),
        )) {
          return;
        }
        await groups.ingestPresence(room, object);
        final pid = object['id'];
        if (pid is String && pid != _deviceId) {
          onPresence?.call(room, pid, _str(object['name']) ?? '');
        }
      case 'typing':
        if (await db.isBlocked(deviceId: _str(object['id']))) return;
        final tid = object['id'];
        if (tid is String && tid.isNotEmpty && tid != _deviceId) {
          onTyping?.call(room, tid, _str(object['name']) ?? 'Someone');
        }
      case 'profile':
        await _ingestProfile(room, object);
      case 'reactions':
      case 'edits':
      case 'pins':
      case 'votes':
      case 'checklists':
      case 'receipts':
      case 'rsvps':
      case 'status':
      case 'privacy':
      case 'reports':
        await _ingestSideEvent(
          room,
          channel,
          object,
          authorPubkey: authorPubkey,
        );
      case 'messages':
        final chat = await db.chat(room);
        if (chat != null &&
            (chat.left ||
                chat.joinState == 'waiting' ||
                chat.joinState == 'declined' ||
                chat.joinState == 'banned' ||
                chat.joinState == 'removed' ||
                chat.joinState == 'full')) {
          return;
        }
        await _ingestMessageObject(room, object, authorPubkey: authorPubkey);
      case 'keybundle':
        await crypto.ingestBundle(room, object);
        await retryLocked(room: room);
        // Bundle may have drained a queued keydist or may be
        // the peer answering our keyreq: if rows are still
        // pending, keep healing instead of waiting 60s.
        scheduleLockedHeal(room);
      case 'keydist':
        final status = await crypto.ingestKeyDist(
          room,
          object,
          authorPubkey: authorPubkey,
        );
        lastKeyDistStatus = status;
        if (status == 'ok') {
          await retryLocked(room: room);
          // A sender key is keyed by sender+dist, not by the
          // room it arrived in: the same key can unlock pending
          // rows from this sender in another room (DM + group,
          // or the corrected DM after an identity change).
          // Retrying only this room stranded those rows until
          // the 60s bundle timer happened to ask again.
          final from = object['from'];
          if (from is String) await _retryLockedForSender(from, room);
          scheduleLockedHeal(room);
        } else if (status == 'decrypt-failed' || status == 'no-bundle') {
          // Broken pairwise session / missing bundle: ask the
          // sender to re-answer as a prekey message (their keyreq
          // handler resets the session) and re-publish my bundle.
          final from = object['from'];
          if (from is String) {
            unawaited(
              crypto.requestKeys(room, from, dist: _str(object['dist'])),
            );
          }
          scheduleLockedHeal(room);
        }
      case 'keyreq':
        await crypto.ingestKeyReq(room, object);
    }
  }

  /// Delete side event: v2 envelope (E2EE rooms / native) is
  /// decrypted first, inner id must match the envelope, and the
  /// signed proof inside must belong to the envelope sender.
  /// Plaintext is accepted only for non-E2EE rooms (PWA legacy);
  /// GroupService re-checks author/admin + proof binding.
  Future<void> _ingestDelete(
    String room,
    Map<String, dynamic> object, {
    String? authorPubkey,
  }) async {
    if (object['v'] == 2 && object['enc'] == 1) {
      final inner = await crypto.decryptEnvelope(room, object);
      if (inner == null) {
        final from = object['from'];
        if (from is String) {
          unawaited(crypto.requestKeys(room, from, dist: _str(object['dist'])));
        }
        return;
      }
      if (inner['id'] != object['id']) return;
      final proof = inner['proof'];
      if (proof is Map && proof['pubkey'] != object['from']) return;
      await groups.ingestDelete(
        room,
        inner,
        decrypted: true,
        envelopeAuthorPub: _str(object['from']),
      );
      return;
    }
    // Plaintext delete: never in DM / E2EE rooms.
    if (Rooms.isDm(room)) return;
    final meta = await db.groupMetaJson(room);
    if (meta?['e2ee'] == true) return;
    await groups.ingestDelete(room, object);
  }

  /// Ingest one MQTT messages object (v1 plain or v2 envelope).
  Future<void> _ingestMessageObject(
    String room,
    Map<String, dynamic> object, {
    String? authorPubkey,
  }) async {
    if (!Rooms.isValid(room)) return;
    final inbound = await _inboundFromObject(
      room,
      object,
      authorPubkey: authorPubkey,
    );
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
        final inbound = Envelope.parseObject(
          inner,
          room: room,
          myPubkey: _pubkey,
          myDeviceId: _deviceId,
          authorPubkey: from is String ? from : null,
        );
        if (inbound == null) return null;
        if (!await _fromIdBound(
          room,
          inbound.message,
          from is String ? from : null,
        )) {
          return null;
        }
        return inbound;
      }
      // Pending: file placeholder with ciphertext, ask for keys.
      final locked = Envelope.parseObject(
        object,
        room: room,
        myPubkey: _pubkey,
        myDeviceId: _deviceId,
        authorPubkey: authorPubkey,
      );
      if (locked != null && from is String) {
        if (_dmAddressedToOldIdentity(room)) {
          // This DM room was derived from a previous identity
          // (directory/restore race): bundle/keyreq in it are
          // rejected by the sender as third-party, so asking
          // here can never heal. Announce the current identity
          // with a hello instead — the sender's client creates
          // the correct DM, exchanges bundles there and
          // re-sends; the readable copy then replaces this
          // placeholder (same message id, see _file).
          unawaited(sendDmHello(from));
        } else {
          // Seed the alternation: this first ask already named
          // the exact dist, so the first heal retry must ask
          // for the current distribution instead of repeating
          // the exact-dist ask into the crypto debounce (which
          // silently sent nothing and wasted the 2s heal pass).
          _lastAskWithDist['$room|$from|${object['dist']}'] = true;
          unawaited(crypto.requestKeys(room, from, dist: _str(object['dist'])));
        }
        scheduleLockedHeal(room);
      }
      return locked;
    }
    // v1 plaintext: rejected in DMs (always E2EE) and in
    // E2EE-flagged groups. Legacy open groups only.
    if (Rooms.isDm(room)) return null;
    final meta = await db.groupMetaJson(room);
    if (meta?['e2ee'] == true) return null;
    final inbound = Envelope.parseObject(
      object,
      room: room,
      myPubkey: _pubkey,
      myDeviceId: _deviceId,
      authorPubkey: authorPubkey,
    );
    if (inbound == null) return null;
    if (!await _fromIdBound(room, inbound.message, authorPubkey)) {
      return null;
    }
    return inbound;
  }

  /// Message fromId must match the pinned device for the author
  /// key (and vice versa) when a pin exists.
  Future<bool> _fromIdBound(
    String room,
    Message message,
    String? authorPub,
  ) async {
    final fromId = message.senderId;
    if (authorPub == null || fromId == null || fromId.isEmpty) return true;
    final boundDevice = await db.boundDeviceId(room, authorPub);
    if (boundDevice != null && boundDevice != fromId) return false;
    final boundPub = await db.boundPubkey(room, fromId);
    if (boundPub != null && boundPub != authorPub) return false;
    return true;
  }

  /// Signed server event -> Inbound (decrypting v2).
  Future<Inbound?> _ingestEvent(Map<String, dynamic> raw, String room) async {
    final event = NostrEvent.tryParse(raw);
    if (event == null || event.kind != 1) return null;
    if (event.tag('g') != room) return null;
    final chan = event.tag('c');
    if (chan == 'keybundle' || chan == 'keydist' || chan == 'keyreq') {
      // Durable server/relay pull carries key exchange too:
      // a first-contact keydist missed live must still heal.
      Object? decoded;
      try {
        decoded = jsonDecode(event.content);
      } catch (_) {
        return null;
      }
      if (decoded is Map<String, dynamic>) {
        await ingestChannel(room, chan!, decoded, authorPubkey: event.pubkey);
        await retryLocked(room: room);
      }
      return null;
    }
    if (chan != 'messages') return null;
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
  final Map<String, int> _lastHelloAt = {};

  /// Announce a DM to the peer's inbox (PWA publishDmHello): the
  /// peer may not know this room exists, so without a hello our
  /// bundle/keydist publish to topics they never subscribed to.
  /// Rate-limited 60s per peer (hello reply ping-pong guard).
  Future<void> sendDmHello(String peerPub) async {
    if (await _isSignedOut()) return;
    if (_pubkey.isEmpty || peerPub.length != 64 || peerPub == _pubkey) return;
    final room = Rooms.dmRoomId(_pubkey, peerPub);
    if (room == null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - (_lastHelloAt[peerPub] ?? 0) < 60000) return;
    _lastHelloAt[peerPub] = now;
    final p = profile();
    final hello = <String, dynamic>{
      'v': 1,
      'from': _pubkey,
      'fromId': _deviceId,
      'name': p.displayName,
      'username': p.username ?? '',
      'code': p.code ?? '',
      'prov': false,
      'country': '',
      'room': room,
      'ts': now,
    };
    final trunc = peerPub.substring(0, 24);
    final helloLeg = mqtt?.publishTopic('dm-inbox/$trunc/hello', hello);
    if (helloLeg != null) unawaited(helloLeg);
    final relay = nostr;
    if (relay != null) {
      try {
        final event = await NostrEvent.sign(
          secret: identity.secret,
          kind: 1,
          tags: [
            ['g', 'dm-inbox-$trunc'],
            ['c', 'dmhello'],
          ],
          content: jsonEncode(hello),
        );
        unawaited(relay.publishEvent(event));
      } catch (_) {}
    }
  }

  /// First-contact hello received: create/subscribe the DM room,
  /// announce my bundle, heal pending keys, reply hello (rate
  /// limited). Room must derive from the two keys; stale (>24h)
  /// backfill hellos never resurrect a deleted DM, but a stale
  /// hello for a DM that already exists still heals it (phone
  /// was off when the peer started the chat).
  Future<void> _ingestDmHello(
    Map<String, dynamic> hello, {
    String? authorPubkey,
  }) async {
    final from = hello['from'];
    final room = hello['room'];
    final ts = hello['ts'];
    if (from is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(from)) return;
    if (authorPubkey != null && authorPubkey != from) return;
    if (room is! String || Rooms.dmRoomId(_pubkey, from) != room) return;
    if (ts is! num) return;
    final age = DateTime.now().millisecondsSinceEpoch - ts.toInt();
    if (age < -3600000) return;
    if (await db.isBlocked(pubkey: from, deviceId: _str(hello['fromId']))) {
      return; // blocked: no room, no hello reply, nothing
    }
    final existing = await db.chat(room);
    if (age >= 86400000 && existing == null) return; // stale: no resurrect
    final name = _str(hello['name'])?.trim();
    final uname = _str(hello['username'])?.trim();
    if (existing == null) {
      await db.insertChatIfAbsent(
        Chat(
          id: room,
          kind: ChatKind.dm,
          title: (name == null || name.isEmpty)
              ? (uname == null || uname.isEmpty ? 'Someone' : uname)
              : name,
          username: (uname == null || uname.isEmpty) ? null : uname,
          code: _str(hello['code']),
          peerPubkey: from,
          lastAt: ts.toInt(),
        ),
      );
      onChanged?.call();
    } else if (existing.username == null ||
        existing.title == 'X Group user' ||
        existing.title == 'Someone') {
      await db.upsertChat(
        existing.copyWith(
          title: (name != null && name.isNotEmpty) ? name : existing.title,
          username: (uname == null || uname.isEmpty)
              ? existing.username
              : uname,
          code: _str(hello['code']) ?? existing.code,
          peerPubkey: from,
        ),
      );
      onChanged?.call();
    }
    await healRoom(room);
    unawaited(sendDmHello(from));
  }

  String? lastKeyDistStatus;
  int lastLockedCount = 0;

  /// Newly filed push-worthy messages since [resetWakeCounter]
  /// (background/foreground wake result for diagnostics).
  int wakeFiledCount = 0;
  int wakeAlertCount = 0;

  /// Last pullRoom reached the server (wake fallback signal).
  bool lastPullOk = true;
  void resetWakeCounter() {
    wakeFiledCount = 0;
    wakeAlertCount = 0;
    // A stale success must never suppress the wake generic
    // alert: only a pull in THIS wake may set it true.
    lastPullOk = false;
  }

  /// Pull coalescing: during a room pull, alerts defer to one
  /// per room (latest message) instead of buzzing per envelope.
  /// Refcounted because pulls run concurrently (syncNow's
  /// batched fan-out, wake vs timer): deferral ends only when
  /// the LAST in-flight pull finishes.
  int _deferNotifDepth = 0;
  bool get _deferNotifs => _deferNotifDepth > 0;
  final Map<String, Future<void> Function()> _pendingNotifs = {};

  Future<void>? _notifFlushInFlight;
  bool _notifFlushAgain = false;

  /// Single-flight flush: a pull finishing while a flush is
  /// already showing alerts queues one more pass instead of
  /// racing it (interleaved shows / out-of-order alerts), and
  /// its caller still waits for that pass.
  Future<void> _flushPendingNotifs() {
    final inFlight = _notifFlushInFlight;
    if (inFlight != null) {
      _notifFlushAgain = true;
      return inFlight;
    }
    // Completer first (see flushOutbox): with nothing pending
    // this body completes synchronously.
    final completer = Completer<void>();
    _notifFlushInFlight = completer.future;
    () async {
      try {
        do {
          _notifFlushAgain = false;
          if (_signedOut) {
            _pendingNotifs.clear();
            break;
          }
          final pending = _pendingNotifs.values.toList();
          _pendingNotifs.clear();
          for (final show in pending) {
            try {
              await show();
            } catch (_) {
              // One failed alert must not block the rest or
              // fail the pull that filed the messages.
            }
          }
        } while (_notifFlushAgain);
        completer.complete();
      } catch (e, st) {
        completer.completeError(e, st);
      } finally {
        if (identical(_notifFlushInFlight, completer.future)) {
          _notifFlushInFlight = null;
        }
        _notifFlushAgain = false;
      }
    }();
    return completer.future;
  }

  /// Lock-screen body for a filed message. Media/poll/voice get
  /// a label (never an empty alert); locked, view-once and
  /// disappearing messages are label-only by design.
  /// Large-group smart alerts: in a group with this many
  /// members, only mentions / @all / admin messages alert;
  /// the rest file unread silently (badge still counts).
  /// Unknown member count fails OPEN (alert) — a missing meta
  /// must never swallow a real message alert.
  static const largeGroupMembers = 500;

  /// Hard ceiling for a single-blob hosted download (the whole
  /// ciphertext + plaintext are buffered in RAM). Anything
  /// larger must arrive chunked, which streams to disk.
  static const hostedMaxBytes = 25 * 1024 * 1024;

  /// Download cap for a hosted blob given the sender-declared
  /// size. The declared size is untrusted: a huge declaration
  /// must not raise the cap (that was a sender-controlled
  /// multi-GB RAM allocation), and a missing/zero declaration
  /// must not fall back to an unbounded download either.
  /// Ciphertext is plaintext + 16-byte GCM tag; 1 MB slack
  /// covers interop padding on small files.
  static int hostedDownloadCap(int declaredSize) {
    const hard = hostedMaxBytes + 16;
    if (declaredSize <= 0) return hard;
    final declared = declaredSize + 1024 * 1024;
    return declared < hard ? declared : hard;
  }

  static bool isMention({
    required String body,
    String? username,
    String? displayName,
    String? replyToSender,
  }) {
    final text = body.toLowerCase();
    // Word-boundary mentions: '@allow' is not @all and
    // '@sahil2' does not mention @sahil. The @ must not be
    // glued to a word character before it (emails), and the
    // name must not continue into [a-z0-9_] after it.
    bool mentions(String name) {
      if (name.isEmpty) return false;
      return RegExp(
        '(?<![a-z0-9_])@${RegExp.escape(name.toLowerCase())}'
        '(?![a-z0-9_])',
      ).hasMatch(text);
    }

    if (mentions('all') || mentions('everyone')) return true;
    if (username != null && mentions(username)) return true;
    if (displayName != null && mentions(displayName)) return true;
    // A reply to my message is a mention in effect.
    if (replyToSender != null &&
        displayName != null &&
        replyToSender == displayName) {
      return true;
    }
    return false;
  }

  /// Pure policy (unit-tested): alert or file silently?
  static bool smartAlert({
    required bool isGroup,
    required int memberCount,
    required bool mentioned,
    required bool fromAdmin,
  }) {
    if (!isGroup) return true;
    if (memberCount < largeGroupMembers) return true;
    return mentioned || fromAdmin;
  }

  Future<bool> _smartAlertFor(String room, Message message) async {
    if (!Rooms.isGroup(room)) return true;
    if (!mentionsOnlyLargeGroups) return true;
    try {
      if ((await db.setting('smart_large_groups')) == '0') return true;
      final meta = await db.groupMetaJson(room);
      var count = meta?['memberCount'] is num
          ? (meta!['memberCount'] as num).toInt()
          : 0;
      if (count <= 0) count = (await db.membersSeen(room)).length;
      if (count < largeGroupMembers) return true;
      final admins = meta?['admins'];
      final fromAdmin =
          admins is List &&
          admins.any(
            (a) =>
                a is Map &&
                (a['id'] == message.senderId ||
                    (message.senderId == null && a['name'] == message.sender)),
          );
      final p = profile();
      return smartAlert(
        isGroup: true,
        memberCount: count,
        mentioned: isMention(
          body: message.body,
          username: p.username,
          displayName: p.displayName,
          replyToSender: message.replyToSender,
        ),
        fromAdmin: fromAdmin,
      );
    } catch (_) {
      return true; // fail open
    }
  }

  static String notificationBody(Message m, {bool viewOnce = false}) {
    if (m.locked) return 'New message';
    if (viewOnce) {
      return m.isImage ? '📷 View-once photo' : '🎬 View-once video';
    }
    if (m.expiresAt != null) return 'New message';
    if (m.deleted) return 'This message was deleted';
    if (m.body.isNotEmpty) return spoilerSafeText(m.body);
    if (m.isPoll) return '📊 Poll';
    if (m.isVoice) return '🎤 Voice note';
    if (m.hasMedia) {
      return m.isImage
          ? '📷 Photo'
          : (m.mediaType?.startsWith('video/') ?? false)
          ? '🎬 Video'
          : '📎 ${m.mediaName ?? 'File'}';
    }
    return 'New message';
  }

  /// DM room derived from a previous identity of mine: I am
  /// not a party, so the sender rejects my bundle/keyreq in
  /// that room as third-party key material. Only a hello from
  /// the current identity (correct DM room) can heal it.
  bool _dmAddressedToOldIdentity(String room) =>
      Rooms.isDm(room) && _pubkey.length >= 24 && !Rooms.dmParty(room, _pubkey);

  /// Schedule silent background healing for pending rows in
  /// [room]: coalesced per room, bounded backoff, no-op when
  /// the room has nothing pending. Safe to call on every
  /// trigger (filed pending, bundle/keydist arrival, hello,
  /// chat open) — it never creates a second timer.
  /// Schedule heal for every room that still holds pending
  /// rows (boot / app resume). Bounded per room as usual.
  Future<void> _scheduleHealForLockedRooms() async {
    if (await _isSignedOut()) return;
    final rooms = await db.lockedRooms();
    for (final room in rooms) {
      scheduleLockedHeal(room);
    }
  }

  /// Public resume hook: ask again + re-arm heal timers for
  /// pending rows. Timers do not run while the app is
  /// backgrounded/killed, so reopening must restart the ask
  /// instead of waiting for the next 60s bundle cycle.
  Future<void> resumeHeal() async {
    if (await _isSignedOut()) return;
    await retryLocked(requestKeys: true);
    await _scheduleHealForLockedRooms();
  }

  /// Retry pending rows from [senderPub] in rooms other than
  /// [exceptRoom] (a key that just landed may unlock them).
  Future<void> _retryLockedForSender(
    String senderPub,
    String exceptRoom,
  ) async {
    final rooms = (await db.lockedRooms(
      senderPubkey: senderPub,
    )).where((r) => r != exceptRoom);
    for (final room in rooms) {
      await retryLocked(room: room);
      scheduleLockedHeal(room);
    }
  }

  /// Test visibility into the heal budget (no behaviour).
  int healAttemptsFor(String room) => _healAttempts[room] ?? 0;

  /// Test-only: simulate an exhausted heal episode without
  /// waiting out the real backoff timers.
  void debugSetHealAttempts(String room, int attempts) {
    _healAttempts[room] = attempts;
  }

  void scheduleLockedHeal(String room) {
    if (_signedOut) return;
    if (!Rooms.isValid(room) || _healTimers.containsKey(room)) return;
    final attempt = _healAttempts[room] ?? 0;
    if (attempt >= healMaxAttempts) return;
    _healTimers[room] = Timer(
      Duration(milliseconds: healBackoffMs(attempt)),
      () {
        _healTimers.remove(room);
        unawaited(_healPass(room));
      },
    );
  }

  Future<void> _healPass(String room) async {
    if (await _isSignedOut()) return;
    try {
      if ((await db.lockedMessages(chatId: room)).isEmpty) {
        _healAttempts.remove(room);
        return;
      }
      _healAttempts[room] = (_healAttempts[room] ?? 0) + 1;
      await _ensureInboxSubscription();
      await mqtt?.subscribeRooms([room]);
      await nostr?.subscribeRooms([room]);
      if (!_dmAddressedToOldIdentity(room)) {
        unawaited(crypto.publishBundle(room));
      }
      final chat = await db.chat(room);
      var peer = chat?.peerPubkey;
      if (peer == null && Rooms.isDm(room)) {
        peer = (await db.lockedMessages(
          chatId: room,
        )).firstOrNull?.senderPubkey;
      }
      if (Rooms.isDm(room) && peer != null) {
        unawaited(sendDmHello(peer));
      }
      await retryLocked(requestKeys: true, room: room);
      if ((await db.lockedMessages(chatId: room)).isEmpty) {
        _healAttempts.remove(room);
        return;
      }
      scheduleLockedHeal(room);
    } catch (_) {
      // Heal is best-effort background work; the 60s bundle
      // timer remains the long-stop re-ask.
    }
  }

  /// Heal one room now (chat opened / DM created / push wake):
  /// subscribe, announce my bundle, re-ask for pending keys, pull.
  /// Without this a DM created after boot got no bundle until the
  /// 60s timer and pending messages were never re-asked.
  Future<void> healRoom(String room, {bool? notify}) async {
    if (!Rooms.isValid(room)) return;
    if (await _isSignedOut()) return;
    await _ensureInboxSubscription();
    await mqtt?.subscribeRooms([room]);
    await nostr?.subscribeRooms([room]);
    if (!_dmAddressedToOldIdentity(room)) {
      unawaited(crypto.publishBundle(room));
    }
    final chat = await db.chat(room);
    var peer = chat?.peerPubkey;
    if (peer == null && Rooms.isDm(room)) {
      // First-contact DM filed from server pull has no peer yet:
      // the locked envelope's sender is the peer.
      final locked = await db.lockedMessages(chatId: room);
      peer = locked.firstOrNull?.senderPubkey;
    }
    if (Rooms.isDm(room) && peer != null) unawaited(sendDmHello(peer));
    await retryLocked(requestKeys: true, room: room);
    await pullRoom(room, notify: notify);
    await retryLocked(room: room);
    // First-contact race: hello/keybundle/keydist may land just
    // after the pull. One delayed re-ask + retry unlocks the
    // existing pending placeholder without reopening the chat;
    // the bounded heal scheduler keeps asking after that.
    if ((await db.lockedMessages(chatId: room)).isNotEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      await retryLocked(requestKeys: true, room: room);
      await pullRoom(room, notify: notify);
      await retryLocked(room: room);
      scheduleLockedHeal(room);
    }
  }

  /// One push wake (foreground FCM or background isolate):
  /// connect live legs best-effort so bundle/keydist/hello can
  /// heal a locked first-contact DM, pull + decrypt + alert via
  /// the normal filing path, then leave transports as found.
  /// Returns newly filed push-worthy count for diagnostics.
  /// Bounded by the caller (background isolate budget).
  Future<void> _wakeChain = Future.value();
  Future<int> wakeRoom(String room) {
    // Serialize wakes: two FCM deliveries for one room must not
    // pull/decrypt concurrently (cursor + notification races).
    final run = _wakeChain.then((_) => _wakeRoomNow(room));
    _wakeChain = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<int> _wakeRoomNow(String room) async {
    resetWakeCounter();
    if (await _isSignedOut()) {
      // Logout wins over a racing/queued wake: no pull, no
      // decrypt, no alert. lastPullOk=true so the wake
      // isolate does not post its pull-failed generic.
      lastPullOk = true;
      return 0;
    }
    // Banned/removed/waiting/full/left: a push wake must not
    // pull, decrypt or notify. (FCM layer should also drop the
    // wake before starting the isolate — noted for notif owner.)
    final wakeChat = await db.chat(room);
    if (wakeChat != null &&
        (wakeChat.left ||
            wakeChat.blocked ||
            const {
              'waiting',
              'declined',
              'banned',
              'removed',
              'full',
            }.contains(wakeChat.joinState))) {
      return 0;
    }
    if (!crypto.isReady) await crypto.init();
    final wasStarted = _started;
    if (!wasStarted) {
      // Wire inbound without the periodic timers/start() sync.
      final transport = mqtt;
      if (transport != null) {
        _mqttSub = transport.inbound.listen((event) async {
          await ingestChannel(event.$1, event.$2, event.$3);
        });
        await _ensureInboxSubscription();
        unawaited(transport.connect([room]));
      }
      final relay = nostr;
      if (relay != null) {
        _nostrSub = relay.inbound.listen((event) async {
          await ingestChannel(
            event.$1,
            event.$2,
            event.$3,
            authorPubkey: event.$4,
          );
        });
        unawaited(relay.connect([room]));
      }
    }
    try {
      await healRoom(room, notify: true);
      // Give keydist/hello a brief window to land and unlock.
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      await retryLocked(requestKeys: true, room: room);
    } finally {
      if (!wasStarted) {
        await _mqttSub?.cancel();
        await _nostrSub?.cancel();
        _mqttSub = null;
        _nostrSub = null;
      }
    }
    return wakeFiledCount;
  }

  String get cryptoDiagnostics {
    final c = crypto;
    final extra = c is SignalCrypto
        ? c.diagnostics
        : 'crypto: ready=${c.isReady}';
    return 'Decrypting in background: $lastLockedCount'
        '${lastKeyDistStatus != null ? ', last keydist: $lastKeyDistStatus' : ''}\n'
        '$extra';
  }

  Future<void> _retryChain = Future.value();

  /// Alternate keyreq shape per sender/dist: asking with the
  /// exact dist heals archived keys, but a sender whose
  /// archive no longer holds that dist answers nothing
  /// (web unknown-dist) — alternating with a no-dist ask
  /// (current distribution) covers both, forever, silently.
  final Map<String, bool> _lastAskWithDist = {};

  /// Retry pending placeholders. Serialized: heal timer,
  /// bundle timer, keydist arrival and chat-open can all fire
  /// together and must not decrypt/ask in parallel (jank +
  /// duplicate keyreq churn).
  Future<void> retryLocked({bool requestKeys = false, String? room}) {
    final run = _retryChain.then(
      (_) => _retryLockedNow(requestKeys: requestKeys, room: room),
    );
    _retryChain = run.then((_) {}, onError: (_) {});
    return run;
  }

  /// Pending-page size / per-pass cap: a backlog over one
  /// page must still heal (the oldest 100 undecryptable rows
  /// used to starve every newer pending message forever),
  /// without one pass decrypt-attempting an unbounded backlog.
  static const lockedPageSize = 100;
  static const lockedMaxPerPass = 500;

  /// Rotation cursor per scope ('' = all rooms): where the
  /// next pass resumes when a pass hit [lockedMaxPerPass].
  final Map<String, int> _lockedOffset = {};

  Future<void> _retryLockedNow({bool requestKeys = false, String? room}) async {
    if (await _isSignedOut()) return;
    if (!crypto.isReady) await crypto.init();
    if (!crypto.isReady) {
      if (room != null) scheduleLockedHeal(room);
      return;
    }
    var changed = false;
    if (room == null) lastLockedCount = await db.lockedCount();
    final asked = <String>{};
    final touchedRooms = <String>{?room};
    final offsetKey = room ?? '';
    final startOffset = _lockedOffset[offsetKey] ?? 0;
    var offset = startOffset;
    var processed = 0;
    var wrapped = false;
    var completedCycle = false;
    while (processed < lockedMaxPerPass) {
      if (_signedOut) break; // logout mid-pass stops the pass
      final page = await db.lockedMessages(
        chatId: room,
        limit: lockedPageSize,
        offset: offset,
      );
      if (page.isEmpty) {
        if (offset > 0 && !wrapped) {
          offset = 0;
          wrapped = true;
          continue;
        }
        completedCycle = true;
        break;
      }
      var resolved = 0;
      for (final message in page) {
        touchedRooms.add(message.chatId);
        // Per-message isolation: one poison placeholder
        // (decrypt/store throw) never aborts the pass.
        try {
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
              final key = '${message.chatId}|$from|${message.envelopeDist}';
              if (asked.add(key)) {
                if (_dmAddressedToOldIdentity(message.chatId)) {
                  unawaited(sendDmHello(from));
                } else {
                  final withDist = !(_lastAskWithDist[key] ?? false);
                  // Await the ask and only flip the alternation when
                  // it actually left the phone. Flipping on a
                  // debounced/failed publish consumed the shape
                  // that would have been answered and sent nothing:
                  // the sender saw no key request at all that pass.
                  final sent = await crypto.requestKeys(
                    message.chatId,
                    from,
                    dist: withDist ? message.envelopeDist : null,
                  );
                  if (sent) _lastAskWithDist[key] = withDist;
                }
              }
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
          if (!await _fromIdBound(message.chatId, inbound.message, from)) {
            continue;
          }
          // Re-evaluate membership/moderation at unlock time: a
          // sender banned/unapproved since filing must not surface.
          if (Rooms.isGroup(message.chatId)) {
            final verdict = await groups.evaluateInbound(
              message.chatId,
              inbound.message,
            );
            if (verdict.verdict == AutomodVerdict.block) {
              await db.deleteMessageLocal(message.id);
              changed = true;
              resolved++;
              continue;
            }
            if (verdict.verdict == AutomodVerdict.hold) {
              await db.holdMessage(inbound.message, verdict.reason);
              await db.deleteMessageLocal(message.id);
              changed = true;
              resolved++;
              continue;
            }
          }
          if (await db.isBlocked(
            pubkey: from,
            deviceId: inbound.message.senderId,
          )) {
            await db.deleteMessageLocal(message.id);
            changed = true;
            resolved++;
            continue;
          }
          // Readable at last: counts unread/badge now (pending
          // rows never counted), unless the chat is open on screen
          // or this is pre-join backfill history.
          final chatBefore = await db.chat(message.chatId);
          final preJoin =
              chatBefore != null &&
              chatBefore.createdAt > 0 &&
              message.createdAt < chatBefore.createdAt - 60000;
          final countUnread = openChatId?.call() != message.chatId && !preJoin;
          await db.unlockMessage(
            Message(
              id: message.id,
              chatId: message.chatId,
              sender: inbound.message.sender,
              senderId: inbound.message.senderId,
              senderUsername:
                  inbound.message.senderUsername ?? message.senderUsername,
              body: inbound.message.body,
              createdAt: message.createdAt,
              mine: false,
              status: MessageStatus.sent,
              senderPubkey: from,
              expiresAt: inbound.message.expiresAt,
              mediaChunks: inbound.message.mediaChunks,
              mediaName: inbound.message.mediaName,
              mediaType: inbound.message.mediaType,
              mediaSize: inbound.message.mediaSize,
              mediaUrl: inbound.message.mediaUrl,
              mediaData: inbound.message.mediaData,
              mediaKey: inbound.message.mediaKey,
              mediaIv: inbound.message.mediaIv,
              mediaTag: inbound.message.mediaTag,
              mediaHash: inbound.message.mediaHash,
              durationMs: inbound.message.durationMs,
              peaks: inbound.message.peaks,
              replyToId: inbound.message.replyToId,
              replyToSender: inbound.message.replyToSender,
              replyToSnippet: inbound.message.replyToSnippet,
              poll: inbound.message.poll,
              isSticker: inbound.message.isSticker,
              contact: inbound.message.contact,
              event: inbound.message.event,
              viewOnce: inbound.message.viewOnce,
            ),
            countUnread: countUnread,
          );
          changed = true;
          resolved++;
          final unlockedMsg = await db.messageById(message.id);
          if (unlockedMsg != null && unlockedMsg.hasMedia) {
            final c = await db.chat(message.chatId);
            final auto = _autoDownloadAllowed(c, unlockedMsg);
            if (auto || unlockedMsg.viewOnce) {
              unawaited(_saveInboundMedia(unlockedMsg));
            }
          } else if (unlockedMsg != null) {
            unawaited(_ackStored(unlockedMsg));
          }
          // The neutral "Receiving message…" alert upgrades in
          // place to the real preview once the key lands (same
          // stable notification id), if unmuted and not open.
          // Unread was just counted above, so badge is truthful.
          final chat = await db.chat(message.chatId);
          if (!_signedOut &&
              chat != null &&
              countUnread &&
              !await _isMutedNow(chat) &&
              chat.unread > 0 &&
              openChatId?.call() != message.chatId) {
            final unlocked = await db.messageById(message.id);
            if (unlocked != null) {
              await notifications.showMessageOnce(
                alertId: message.id,
                chatId: message.chatId,
                title: chat.lockedChat
                    ? 'X Group'
                    : chat.kind == ChatKind.dm
                    ? unlocked.sender
                    : '${chat.title} · ${unlocked.sender}',
                body: chat.lockedChat
                    ? 'New message'
                    : notificationBody(unlocked, viewOnce: unlocked.viewOnce),
                showPreview:
                    showPreview &&
                    !chat.lockedChat &&
                    !unlocked.viewOnce &&
                    unlocked.expiresAt == null,
                badgeCount: await db.totalUnread(),
                whenMs: unlocked.createdAt,
                actions:
                    !chat.lockedChat &&
                    !unlocked.viewOnce &&
                    unlocked.expiresAt == null,
              );
            }
          }
          unawaited(sendReceipt(message.chatId, message.id, 'delivered'));
          if (openChatId?.call() == message.chatId) {
            unawaited(sendReceipt(message.chatId, message.id, 'read'));
          }
        } catch (_) {
          // Poison placeholder: skip it, keep healing the rest.
        }
      }
      processed += page.length;
      // Resolved rows left the locked set, shifting later
      // rows down into this offset; still-locked rows are
      // stepped over so the next page is genuinely new rows.
      offset += page.length - resolved;
      if (page.length < lockedPageSize) {
        if (!wrapped && startOffset > 0) {
          offset = 0;
          wrapped = true;
          continue;
        }
        completedCycle = true;
        break;
      }
    }
    _lockedOffset[offsetKey] = completedCycle ? 0 : offset;
    // A room whose pending rows all unlocked starts its heal
    // budget fresh next time. This must also run for the
    // global (room == null) retry — the 60s bundle timer —
    // or a room that healed that way kept its exhausted
    // attempt count and the NEXT new pending message in it
    // got no heal timer at all for the rest of the session.
    for (final touched in touchedRooms) {
      if ((await db.lockedCount(chatId: touched)) == 0) {
        _healAttempts.remove(touched);
      }
    }
    if (room == null) {
      lastLockedCount = await db.lockedCount();
    }
    if (changed) onChanged?.call();
  }

  /// Timed mute (`mute_until:` + chatId, set by shade actions):
  /// expired timed mutes heal here in the filing path too —
  /// foreground sync previously kept an expired 1h mute
  /// silencing alerts forever until a wake healed it.
  Future<bool> _isMutedNow(Chat chat) async {
    if (!chat.muted) return false;
    final until = int.tryParse(await db.setting('mute_until:${chat.id}') ?? '');
    if (until == null) return true;
    if (DateTime.now().millisecondsSinceEpoch < until) return true;
    await db.setSetting('mute_until:${chat.id}', null);
    await db.upsertChat(chat.copyWith(muted: false));
    return false;
  }

  Future<bool> _file(String room, Inbound inbound, {bool notify = true}) async {
    if (_signedOut) return false;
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
    final knownChat = await db.chat(room);
    if (knownChat != null && knownChat.left) return false;
    if (knownChat != null &&
        const {
          'waiting',
          'declined',
          'banned',
          'removed',
          'full',
        }.contains(knownChat.joinState)) {
      return false;
    }
    // Blocked sender: drop silently, create nothing.
    if (!message.mine &&
        await db.isBlocked(
          pubkey: message.senderPubkey,
          deviceId: message.senderId,
        )) {
      return false;
    }
    // Who can add me to groups (Privacy): a group I have no
    // chat row for is one I was added to without joining here
    // (invite-link joins create the row first). If the adder
    // is outside the audience, the message is dropped and no
    // chat is created — I am not silently added. Contacts =
    // people I already have a 1-to-1 chat with.
    if (knownChat == null &&
        Rooms.isGroup(room) &&
        p6.groups != PrivacyAudience.everyone &&
        !message.mine) {
      final adder = message.senderPubkey;
      final isContact =
          adder != null &&
          (await db.chats()).any(
            (c) => c.kind == ChatKind.dm && c.peerPubkey == adder,
          );
      final allowed = p6.groups.allows(
        isContact: isContact,
        isExcepted: adder != null && p6.exceptedFor('groups').contains(adder),
      );
      if (!allowed) return false;
    }
    // Receiver membership/moderation (locked placeholders too:
    // banned/unapproved/spoofed senders are not even filed).
    if (Rooms.isGroup(room)) {
      final verdict = await groups.evaluateInbound(room, message);
      if (verdict.verdict == AutomodVerdict.block) return false;
      if (verdict.verdict == AutomodVerdict.hold) {
        await db.insertChatIfAbsent(
          Chat(
            id: room,
            kind: ChatKind.group,
            title: 'Group',
            lastAt: message.createdAt,
          ),
        );
        await db.holdMessage(message, verdict.reason);
        return true;
      }
    }
    await db.insertChatIfAbsent(
      Chat(
        id: room,
        kind: Rooms.isDm(room) ? ChatKind.dm : ChatKind.group,
        title: Rooms.isDm(room) ? message.sender : 'Group',
        peerPubkey: Rooms.isDm(room) ? message.senderPubkey : null,
        lastAt: message.createdAt,
      ),
    );
    if (knownChat == null && Rooms.isValid(room)) {
      unawaited(mqtt?.subscribeRooms([room]) ?? Future.value());
      unawaited(nostr?.subscribeRooms([room]) ?? Future.value());
      if (!_dmAddressedToOldIdentity(room)) {
        unawaited(crypto.publishBundle(room));
      }
    }
    // DM identity: never leave 'X Group user' when the envelope
    // carries name/@username/code (locked placeholders included
    // via hello; decrypted inners carry all three).
    if (Rooms.isDm(room) && !message.mine) {
      final chatNow = await db.chat(room);
      if (chatNow != null &&
          (chatNow.username == null ||
              chatNow.title == 'X Group user' ||
              chatNow.title == 'Someone')) {
        await db.upsertChat(
          chatNow.copyWith(
            title: message.sender != 'X Group user'
                ? message.sender
                : chatNow.title,
            username: inbound.senderUsername ?? chatNow.username,
            code: inbound.senderCode ?? chatNow.code,
            peerPubkey: message.senderPubkey ?? chatNow.peerPubkey,
          ),
        );
      }
    }
    // Orphan DM peer backfill: first-contact chat created
    // without a peer learns it from the envelope author.
    if (Rooms.isDm(room) && message.senderPubkey != null) {
      final chatNow = await db.chat(room);
      if (chatNow != null && chatNow.peerPubkey == null) {
        await db.upsertChat(
          Chat(
            id: chatNow.id,
            kind: chatNow.kind,
            title: chatNow.title == 'Someone' || chatNow.title == 'Group'
                ? message.sender
                : chatNow.title,
            username: chatNow.username,
            code: chatNow.code,
            peerPubkey: message.senderPubkey,
            lastMessage: chatNow.lastMessage,
            lastAt: chatNow.lastAt,
            unread: chatNow.unread,
            muted: chatNow.muted,
            createdAt: chatNow.createdAt,
            disappearMs: chatNow.disappearMs,
            favorite: chatNow.favorite,
            mediaVisibility: chatNow.mediaVisibility,
            autoDownload: chatNow.autoDownload,
            left: chatNow.left,
            joinState: chatNow.joinState,
            lockedChat: chatNow.lockedChat,
            blocked: chatNow.blocked,
          ),
        );
        unawaited(sendDmHello(message.senderPubkey!));
      }
    }
    // Readable copy of a pending placeholder (sender
    // re-encrypted after key/identity change, maybe into the
    // corrected DM room): replace the placeholder instead of
    // letting id dedupe strand it and drop the readable copy.
    if (!message.locked) {
      final existing = await db.messageById(message.id);
      if (existing != null &&
          existing.locked &&
          (existing.senderPubkey == null ||
              message.senderPubkey == null ||
              existing.senderPubkey == message.senderPubkey)) {
        await db.removeLockedPlaceholder(message.id);
        _healAttempts.remove(existing.chatId);
      }
    }
    final isOpen = openChatId?.call() == room;
    final inserted = await db.insertIncoming(
      message,
      countUnread: !isOpen && inbound.pushWorthy,
    );
    if (!inserted) {
      if (message.locked) scheduleLockedHeal(room);
      return false;
    }
    if (message.locked) {
      // A genuinely new pending message is a new heal episode:
      // re-arm the bounded backoff even if an earlier episode
      // in this room exhausted it (older messages readable,
      // this one stuck is exactly that shape). Duplicate
      // deliveries above do not re-arm, so backfill replays
      // cannot keep the fast heal loop alive forever.
      if ((_healAttempts[room] ?? 0) >= healMaxAttempts) {
        _healAttempts.remove(room);
      }
      scheduleLockedHeal(room);
    }
    await _recordUsage(
      received: message.body.length + message.mediaSize,
      receivedMedia: message.mediaSize,
    );
    // Keep archived chats archived (Chats setting): off means
    // a genuinely new message brings the chat back to the main
    // list. Pre-join history never unarchives (checked below
    // via createdAt vs chat creation, same rule as alerts).
    if (!p6.keepArchived && inbound.pushWorthy) {
      final filed = await db.chat(room);
      if (filed != null &&
          filed.archived &&
          !(filed.createdAt > 0 &&
              message.createdAt < filed.createdAt - 60000)) {
        await db.updateChatOrganization(room, archived: false);
      }
    }
    if (!message.mine && !message.locked) {
      // Delivered tick for the sender; read too when open.
      unawaited(sendReceipt(room, message.id, 'delivered'));
      if (isOpen) unawaited(sendReceipt(room, message.id, 'read'));
    }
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
        // Envelope/signed author key is a trusted pin source.
        pubkeyTrusted: message.senderPubkey != null,
      );
    }
    await groups.applyPendingDelete(room, message.id);
    final chat = await db.chat(room);
    // Per-chat override beats global; device-first per-network/
    // per-type rules apply when neither says always/never.
    final autoDownload = _autoDownloadAllowed(chat, message);
    if (message.hasMedia && (autoDownload || message.viewOnce)) {
      // View-once always downloads to app-private storage so it
      // can be opened once; scrubbed right after viewing.
      unawaited(_saveInboundMedia(message));
    } else if (!message.hasMedia && !message.locked) {
      // Decrypted text is in SQLite on this phone: ACK so the
      // server relay copy is purged (TTL is only a backstop).
      // A LOCKED placeholder must never ACK — its ciphertext
      // may still be needed for key heal/retry.
      unawaited(_ackStored(message));
    }
    if (inbound.pushWorthy) wakeFiledCount++;
    // Pre-join history (backfill on join/restore) files unread
    // but never alerts; only messages from after this phone
    // joined/created the chat are news.
    final preJoinHistory =
        chat != null &&
        chat.createdAt > 0 &&
        message.createdAt < chat.createdAt - 60000;
    if (notify &&
        !preJoinHistory &&
        inbound.pushWorthy &&
        !isOpen &&
        chat != null &&
        !await _isMutedNow(chat) &&
        !chat.left) {
      Future<void> show() async {
        // Re-check at show time: a coalesced pull may have been
        // read/muted/opened since filing.
        final fresh = await db.chat(room);
        // Pending rows count no unread yet: their neutral
        // alert must not be suppressed by the unread check.
        if (fresh == null ||
            (fresh.unread == 0 && !message.locked) ||
            await _isMutedNow(fresh) ||
            fresh.left) {
          return;
        }
        if (openChatId?.call() == room) return;
        if (!await _smartAlertFor(room, message)) {
          // Large group, not a mention/admin: unread + badge
          // only, no sound/vibrate/alert.
          await notifications.setBadge(await db.totalUnread());
          return;
        }
        // Locked chats never preview content or sender.
        final generic = fresh.lockedChat;
        if (digestNotifications && !generic) {
          await _notifyMessage(
            room,
            fresh,
            message,
            viewOnce: inbound.viewOnce,
          );
          wakeAlertCount++;
          return;
        }
        final shown = await notifications.showMessageOnce(
          alertId: message.id,
          chatId: room,
          title: generic
              ? 'X Group'
              : fresh.kind == ChatKind.dm
              ? message.sender
              : '${fresh.title} · ${message.sender}',
          body: generic
              ? 'New message'
              : notificationBody(message, viewOnce: inbound.viewOnce),
          // Pending preview is only "Receiving message…".
          showPreview:
              showPreview &&
              !generic &&
              !inbound.viewOnce &&
              message.expiresAt == null,
          badgeCount: await db.totalUnread(),
          whenMs: message.createdAt,
          chatUnread: fresh.unread,
          actions:
              !generic &&
              !message.locked &&
              !inbound.viewOnce &&
              message.expiresAt == null,
        );
        if (shown) wakeAlertCount++;
      }

      if (_deferNotifs) {
        _pendingNotifs[room] = show;
      } else {
        await show();
      }
    }
    return true;
  }

  // ---- slice 6: reactions / edits / pins / typing / profile ----

  int _lastTypingAt = 0;
  int _lastProfileAt = 0;

  /// Typing indicator (PWA {id,name,ts}, throttled 2s, QoS0).
  Future<void> publishTyping(String room) async {
    if (_signedOut || gate.hideTyping) return; // logout / ghost
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastTypingAt < 2000) return;
    _lastTypingAt = now;
    await mqtt?.publish(room, {
      'id': _deviceId,
      'name': profile().displayName,
      'ts': now,
    }, channel: 'typing');
  }

  /// Profile sync (PWA profile channel: public metadata only).
  /// DP and About are audience-gated per room (phase-6): a
  /// contacts-only DP never rides a group broadcast, and
  /// Nobody means the field is simply absent. Name/@username/
  /// code are identity, not profile decoration, and stay.
  Future<void> publishProfile(String room, {Chat? chat}) async {
    if (await _isSignedOut()) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastProfileAt < 60000) return;
    _lastProfileAt = now;
    final p = profile();
    final photo = p.photo;
    final showPhoto = _audienceAllowsRoom(
      p6.profilePhoto,
      'profilePhoto',
      chat,
      room,
    );
    final showAbout = _audienceAllowsRoom(p6.about, 'about', chat, room);
    await publishChannelBoth(room, 'profile', {
      'id': _deviceId,
      'name': p.displayName,
      'code': p.code ?? '',
      if (p.username != null) 'username': p.username,
      if (_pubkey.isNotEmpty) 'pub': _pubkey,
      if (showAbout && p.bio != null && p.bio!.isNotEmpty)
        'bio': p.bio!.length > 160 ? p.bio!.substring(0, 160) : p.bio,
      // Profile photo capped at the web 30k-char shape.
      if (showPhoto &&
          photo != null &&
          photo.length <= 30000 &&
          RegExp(
            r'^data:image/(jpeg|png|gif|webp);base64,[A-Za-z0-9+/=]+$',
          ).hasMatch(photo))
        'photo': photo,
      'ts': now,
    });
  }

  Future<void> _ingestProfile(String room, Map<String, dynamic> o) async {
    final id = o['id'];
    if (id is! String || id.isEmpty || id == _deviceId || id.length > 128) {
      return;
    }
    // Unsigned profile: claimed pubkey/photo never pinned or
    // trusted; oversized photo dropped entirely.
    final photo = o['photo'];
    if (photo is String && photo.length > 30000) return;
    await db.noteMemberSeen(
      room,
      memberId: id,
      name: (_str(o['name']) ?? '').trim(),
      username: _str(o['username']),
      code: _str(o['code']),
    );
    onChanged?.call();
  }

  /// Send a side event (reaction/edit/pin): apply locally first,
  /// queue durably, publish Signal-encrypted like the PWA
  /// publishEvent path. Offline rows flush on reconnect.
  Future<void> sendSideEvent(
    String room,
    String channel,
    Map<String, dynamic> event,
  ) async {
    if (await _isSignedOut()) return;
    await _applySideEvent(room, channel, event, mine: true);
    // Queue key includes the room: one event fanned out to
    // several rooms (status audiences) must queue per room,
    // while the payload id stays identical for receiver dedupe.
    await db.queueSideEvent(
      '${event['id']}|$room|$channel',
      room,
      channel,
      event,
    );
    await flushSideEvents();
    onChanged?.call();
  }

  Future<void> flushSideEvents() async {
    // Best-effort: rows are durable and the next flush
    // retries. A throw here (dispose / DB-close race from an
    // unawaited receipt) must never surface unhandled.
    try {
      await _flushSideEventsNow();
    } catch (_) {}
  }

  Future<void> _flushSideEventsNow() async {
    if (await _isSignedOut()) return;
    final transport = mqtt;
    final anyLeg =
        (transport != null && transport.connected) ||
        (nostr != null && nostr!.connectedRelays > 0);
    if (!anyLeg) return;
    if (!crypto.isReady) await crypto.init();
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final row in await db.pendingSideEvents(
      dueBeforeMs: now,
      limit: lowRam.outboxBatch,
    )) {
      if (((row['next_retry'] as int?) ?? 0) > now) continue;
      final room = row['chat_id'] as String;
      final channel = row['channel'] as String;
      Map<String, dynamic> event;
      try {
        event = jsonDecode(row['payload'] as String) as Map<String, dynamic>;
      } catch (_) {
        await db.completeSideEvent(row['id'] as String);
        continue;
      }
      // Encrypted whenever possible; in an E2EE room never fall
      // back to plaintext (PWA rejects it there anyway).
      Map<String, dynamic> wire = event;
      final envelope = crypto.isReady
          ? await crypto.encryptObject(room, event)
          : null;
      if (envelope != null) {
        wire = envelope;
      } else {
        final meta = await db.groupMetaJson(room);
        if (meta?['e2ee'] == true || Rooms.isDm(room)) {
          await db.failSideEvent(row['id'] as String, now);
          continue;
        }
      }
      final ok = await publishChannelBoth(room, channel, wire);
      if (ok) {
        await db.completeSideEvent(row['id'] as String);
      } else {
        await db.failSideEvent(row['id'] as String, now);
      }
    }
  }

  Future<void> _ingestSideEvent(
    String room,
    String channel,
    Map<String, dynamic> object, {
    String? authorPubkey,
  }) async {
    var inner = object;
    String? envelopeFrom;
    if (object['v'] == 2 && object['enc'] == 1) {
      envelopeFrom = _str(object['from']);
      if (authorPubkey != null && envelopeFrom != authorPubkey) return;
      final decrypted = await crypto.decryptEnvelope(room, object);
      if (decrypted == null) {
        final from = object['from'];
        if (from is String) {
          unawaited(crypto.requestKeys(room, from, dist: _str(object['dist'])));
        }
        return;
      }
      if (decrypted['id'] != object['id']) return;
      inner = decrypted;
    } else {
      // Privacy/Status side events are E2EE-only, always: a
      // plaintext receipt/status/report is never accepted.
      if (const {
        'receipts',
        'status',
        'privacy',
        'reports',
      }.contains(channel)) {
        return;
      }
      // Plaintext side event: only in non-E2EE groups (legacy
      // PWA). DMs are always E2EE — no plaintext fallback.
      if (Rooms.isDm(room)) return;
      final meta = await db.groupMetaJson(room);
      if (meta?['e2ee'] == true) return;
    }
    await _applySideEvent(
      room,
      channel,
      inner,
      mine: false,
      authorPub: envelopeFrom,
    );
    onChanged?.call();
  }

  /// Actor binding: envelope author -> byId must match the pin.
  /// First sighting TOFU-pins only for non-privileged actors;
  /// claiming a privileged/admin byId requires an existing pin.
  Future<bool> _actorBound(
    String room,
    String byId,
    String? authorPub, {
    String? targetSenderId,
  }) async {
    if (authorPub == null) return true; // legacy plaintext group
    if (authorPub == _pubkey) return byId == _deviceId;
    final boundDevice = await db.boundDeviceId(room, authorPub);
    if (boundDevice != null) return boundDevice == byId;
    final boundPub = await db.boundPubkey(room, byId);
    if (boundPub != null) return boundPub == authorPub;
    if (targetSenderId != null && targetSenderId == byId) {
      // Author acting on own message: pin it.
      if (Rooms.isGroup(room)) {
        await db.noteMemberSeen(
          room,
          memberId: byId,
          pubkey: authorPub,
          pubkeyTrusted: true,
        );
      }
      return true;
    }
    if (Rooms.isGroup(room)) {
      final meta = await db.groupMetaJson(room);
      if (meta != null && GroupRoles.roleOf(meta, byId).isPrivileged) {
        return false; // privileged claim needs a prior pin
      }
      final safety = GroupSafety.fromMeta(meta?['safety']);
      if (safety.bannedAt(byId) > 0 || safety.removedAt(byId) > 0) {
        return false;
      }
      await db.noteMemberSeen(
        room,
        memberId: byId,
        pubkey: authorPub,
        pubkeyTrusted: true,
      );
    }
    return true;
  }

  Future<void> _applySideEvent(
    String room,
    String channel,
    Map<String, dynamic> e, {
    required bool mine,
    String? authorPub,
  }) async {
    final byIdRaw = e['byId'];
    if (!mine && byIdRaw is String && byIdRaw.isNotEmpty) {
      final targetIdRaw = e['targetId'] ?? e['pollId'] ?? e['eventId'];
      final target = targetIdRaw is String
          ? await db.messageById(targetIdRaw)
          : null;
      if (!await _actorBound(
        room,
        byIdRaw,
        authorPub,
        targetSenderId: target?.senderId,
      )) {
        return;
      }
      // Banned/removed actors' side events never apply.
      if (Rooms.isGroup(room)) {
        final meta = await db.groupMetaJson(room);
        final safety = GroupSafety.fromMeta(meta?['safety']);
        if (safety.bannedAt(byIdRaw) > 0 || safety.removedAt(byIdRaw) > 0) {
          return;
        }
      }
    }
    if (channel == 'votes') {
      await _applyVote(room, e, mine: mine, authorPub: authorPub);
      return;
    }
    if (channel == 'receipts') {
      await _applyReceipt(room, e, mine: mine);
      return;
    }
    if (channel == 'rsvps') {
      await _applyRsvp(room, e, mine: mine);
      return;
    }
    if (const {'status', 'privacy', 'reports'}.contains(channel)) {
      await _applyPrivacyEvent(
        room,
        channel,
        e,
        mine: mine,
        authorPub: authorPub,
      );
      return;
    }
    final targetId = e['targetId'];
    final byId = e['byId'];
    if (targetId is! String || targetId.isEmpty || targetId.length > 128) {
      return;
    }
    if (byId is! String || byId.isEmpty || byId.length > 128) return;
    final ts = e['ts'] is num
        ? (e['ts'] as num).toInt()
        : DateTime.now().millisecondsSinceEpoch;
    final target = await db.messageById(targetId);
    switch (channel) {
      case 'reactions':
        if (target?.deleted ?? false) return;
        if (Rooms.isGroup(room) && !mine) {
          final meta = await db.groupMetaJson(room);
          final safety = GroupSafety.fromMeta(meta?['safety']);
          if (safety.raw['reactionsOff'] == true &&
              !GroupRoles.roleOf(meta ?? {}, byId).isPrivileged) {
            return;
          }
        }
        final emoji = e['emoji'];
        // Reaction notifications (Notifications setting): only
        // for reactions to MY messages, chat not open/muted,
        // preview toggle honoured, locked chats generic.
        if (!mine &&
            p6.reactionNotifications &&
            emoji is String &&
            emoji.isNotEmpty &&
            (target?.mine ?? false) &&
            openChatId?.call() != room) {
          final chat = await db.chat(room);
          final reactionAlertId = 'reaction:$targetId:$byId:$ts';
          final reactionNew =
              await notifications.claimAlert?.call(reactionAlertId, room) ??
              true;
          if (reactionNew &&
              chat != null &&
              !await _isMutedNow(chat) &&
              !chat.left) {
            final who = (_str(e['byName']) ?? 'Someone');
            await notifications.showReactionAlert(
              chatId: room,
              title: chat.lockedChat ? 'X Group' : chat.title,
              body: chat.lockedChat
                  ? 'New reaction'
                  : '$who reacted $emoji to your message',
              showPreview: showPreview && !chat.lockedChat,
              badgeCount: await db.totalUnread(),
            );
          }
        }
        await db.applyReaction(
          emoji is String && emoji.isNotEmpty
              ? Reaction(
                  chatId: room,
                  targetId: targetId,
                  byId: byId,
                  byName: (_str(e['byName']) ?? 'Someone'),
                  emoji: emoji.length > 8 ? emoji.substring(0, 8) : emoji,
                  ts: ts,
                )
              : null,
          chatId: room,
          targetId: targetId,
          byId: byId,
        );
      case 'edits':
        // Author-only, text-only, 15-minute window (PWA rules).
        if (target == null ||
            target.deleted ||
            target.hasMedia ||
            target.isContact) {
          return;
        }
        if (target.senderId != null && target.senderId != byId) return;
        if (!mine && target.mine && byId != _deviceId) return;
        if (target.editedTs != null && ts <= target.editedTs!) return;
        // Event edits are creator-only but NOT 15-minute limited
        // (web applyEdit); text/poll edits are.
        if (!target.isEvent && ts - target.createdAt > 15 * 60 * 1000) {
          return;
        }
        if (target.isEvent) {
          // Creator event edit rides the edit channel (web shape).
          if (target.event!.cancelled) return;
          final edited = EventData.fromWire(e);
          if (edited == null) return;
          await db.updateEvent(
            targetId,
            editedTs: ts,
            target.event!.copyWith(
              title: edited.title,
              when: edited.when,
              location: edited.location,
              description: edited.description,
            ),
          );
          return;
        }
        if (target.isPoll) {
          final q = e['question'];
          if (q is! String || q.trim().isEmpty || q.length > 255) return;
          if (target.poll!.endedAtTime(ts)) return;
          await db.updatePoll(
            targetId,
            target.poll!.copyWith(question: q.trim()),
          );
          return;
        }
        final text = e['text'];
        if (text is! String || text.trim().isEmpty || text.length > 10000) {
          return;
        }
        await db.applyEdit(targetId, text, ts);
      case 'pins':
        final kind = e['kind'];
        if (kind != 'pin' && kind != 'unpin') return;
        if (target == null || target.deleted || target.viewOnce) return;
        if (Rooms.isGroup(room) && !mine) {
          final meta = await db.groupMetaJson(room);
          if (meta != null &&
              !GroupRoles.can(meta, byId, GroupPerm.pinMessages)) {
            return;
          }
        }
        await db.applyPin(targetId, kind == 'pin', ts);
      case 'checklists':
        // Any member may tick a task; body must stay a checklist
        // and the toggle must be a single-item flip of the
        // current body (no arbitrary body rewrite via this path).
        if (target == null || target.deleted || target.hasMedia) return;
        final idx = e['index'];
        if (idx is! num) return;
        final next = toggleChecklistItem(target.body, idx.toInt());
        if (next == null) return;
        if (e['body'] != null && e['body'] != next) return;
        await db.applyChecklistBody(targetId, next, ts);
    }
  }

  // ---- receipts: delivered / read / played ticks ----

  /// Send one receipt (encrypted side event, durable queue).
  /// Never for my own messages or the saved chat.
  Future<void> sendReceipt(String room, String messageId, String kind) async {
    if (_signedOut || !Rooms.isValid(room)) return;
    if (!const {'delivered', 'read', 'played'}.contains(kind)) return;
    // Ghost mode / receipts off: delivered still flows (WhatsApp
    // behaviour), read/played never leave the phone.
    if (kind == 'delivered' && !gate.sendDeliveredReceipts) return;
    if (kind != 'delivered' && !gate.sendReadReceipts) return;
    final event = {
      // Dual shape: media receivers read 'receipt', privacy-era
      // receivers read 'kind'. One wire, both understood.
      'kind': kind,
      'v': 1,
      'id': 'rc_${messageId}_$kind',
      'targetId': messageId,
      'receipt': kind,
      'byId': _deviceId,
      'byName': profile().displayName,
      'ts': DateTime.now().millisecondsSinceEpoch,
    };
    try {
      await db.queueSideEvent(event['id'] as String, room, 'receipts', event);
    } catch (_) {
      return; // receipt is best-effort; never break the caller
    }
    await flushSideEvents();
  }

  /// Read receipts for everything inbound in [room] since the
  /// per-chat cursor; cursor advances only after queueing.
  Future<void> markChatReadReceipts(String room) async {
    if (_signedOut || !gate.sendReadReceipts || !Rooms.isValid(room)) return;
    final chat = await db.chat(room);
    if (chat == null || chat.blocked) return;
    final cursor =
        int.tryParse(await db.setting('read_cursor:$room') ?? '') ?? 0;
    final inbound = await db.inboundSince(room, cursor);
    if (inbound.isEmpty) return;
    var maxTs = cursor;
    for (final m in inbound) {
      if (m.createdAt > maxTs) maxTs = m.createdAt;
      await sendReceipt(room, m.id, 'read');
    }
    await db.setSetting('read_cursor:$room', '$maxTs');
  }

  Future<void> _applyReceipt(
    String room,
    Map<String, dynamic> e, {
    required bool mine,
  }) async {
    if (mine) return; // my receipt about their message
    final targetId = e['targetId'];
    final byId = e['byId'];
    final kind = e['receipt'] ?? e['kind'];
    if (targetId is! String || targetId.isEmpty || targetId.length > 128) {
      return;
    }
    if (byId is! String || byId.isEmpty || byId.length > 128) return;
    if (byId == _deviceId) return;
    if (kind == 'viewonce-opened') {
      final target = await db.messageById(targetId);
      if (target != null && target.mine && target.viewOnce) {
        await db.markViewOnceOpened(targetId);
      }
      return;
    }
    if (kind is! String ||
        !const {'delivered', 'read', 'played'}.contains(kind)) {
      return;
    }
    final ts = e['ts'] is num
        ? (e['ts'] as num).toInt()
        : DateTime.now().millisecondsSinceEpoch;
    // Hostile clock guard: receipts from the far future/past
    // still count for ticks but store a clamped ts.
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.applyReceipt(
      Receipt(
        chatId: room,
        messageId: targetId,
        byId: byId,
        kind: kind,
        ts: ts.clamp(now - 30 * 24 * 3600 * 1000, now + 3600 * 1000),
      ),
    );
  }

  /// Event RSVP / cancel (web applyRsvp/applyEventCancel on the
  /// rsvps channel). RSVPs for a not-yet-loaded event are stored
  /// and tally when it arrives (same as poll votes); the RSVP's
  /// own ts decides validity against cancel/start. Cancel is
  /// creator-only and needs the event row to verify that.
  Future<void> _applyRsvp(
    String room,
    Map<String, dynamic> e, {
    required bool mine,
  }) async {
    final eventId = e['eventId'];
    final byId = e['byId'];
    if (eventId is! String || eventId.isEmpty || eventId.length > 128) return;
    if (byId is! String || byId.isEmpty || byId.length > 128) return;
    final ts = e['ts'] is num
        ? (e['ts'] as num).toInt()
        : DateTime.now().millisecondsSinceEpoch;
    final target = await db.messageById(eventId);
    if (e['kind'] == 'event-cancel') {
      if (target == null || !target.isEvent || target.deleted) return;
      if (target.senderId != null && target.senderId != byId) return;
      if (!mine && target.mine && byId != _deviceId) return;
      if (target.event!.cancelled) return;
      await db.updateEvent(
        eventId,
        target.event!.copyWith(cancelled: true, cancelledTs: ts),
      );
      return;
    }
    if (e['kind'] != 'rsvp') return;
    final response = e['response'];
    if (e['remove'] != true && !EventRsvp.choices.contains(response)) return;
    if (target != null) {
      if (!target.isEvent || target.deleted) return;
      final ev = target.event!;
      if (ev.cancelled && ts > ev.cancelledTs) return;
      if (ev.when > 0 && ts > ev.when) return;
    }
    // A stale RSVP arriving late must not overwrite a newer one.
    final existing = await db.eventRsvp(room, eventId, byId);
    if (existing != null && ts < existing.ts) return;
    if (e['remove'] == true) {
      await db.deleteEventRsvp(room, eventId, byId);
      return;
    }
    final byName = _str(e['byName'])?.trim();
    await db.saveEventRsvp(
      EventRsvp(
        chatId: room,
        eventId: eventId,
        byId: byId,
        byName: (byName == null || byName.isEmpty)
            ? 'Someone'
            : byName.length > 60
            ? byName.substring(0, 60)
            : byName,
        response: response as String,
        ts: ts,
      ),
    );
  }

  // ---- privacy/status side events (worker6) ----
  // Wire shapes (all inside the Signal envelope):
  //  receipts: {kind:delivered|read|viewonce-opened, targetId,
  //             byId, byName, ts}
  //  status:   {kind:status, statusId, statusKind:text|image,
  //             text, bg, data?(dataUrl), authorPub, byId,
  //             byName, ts, expiresAt}
  //           {kind:status-view, statusId, byId, byName,
  //             viewerPub, ts}
  //  privacy:  {kind:disappear, ms, byId, ts}
  //  reports:  {kind:report, reportId, targetPub, targetName,
  //             messageId?, snippet, reason, details, byId, ts}

  Future<void> sendViewOnceOpened(String room, String targetId) async {
    if (!Rooms.isValid(room)) return;
    await sendSideEvent(room, 'receipts', {
      'kind': 'viewonce-opened',
      'receipt': 'viewonce-opened',
      'v': 1,
      'id': 'rc_${targetId}_viewonce-opened',
      'targetId': targetId,
      'byId': _deviceId,
      'byName': profile().displayName,
      'ts': DateTime.now().millisecondsSinceEpoch,
    });
  }

  int _lastStatusRepublishAt = 0;

  /// Own unexpired status is re-sent to its audience rooms every
  /// ~10 min while syncing: side events have no server store, so
  /// a contact who was offline at post time still receives it
  /// within its 24h life. Receivers dedupe by status id.
  Future<void> _republishOwnStatus() async {
    // Status audience Nobody: do not keep re-publishing.
    if (!p6.statusSharing) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastStatusRepublishAt < 10 * 60 * 1000) return;
    final own = (await db.activeStatus(
      nowMs: now,
    )).where((s) => s.mine).toList();
    if (own.isEmpty) return;
    _lastStatusRepublishAt = now;
    for (final status in own) {
      for (final room in status.audience.roomIds) {
        if (!Rooms.isValid(room)) continue;
        final chat = await db.chat(room);
        if (chat == null || chat.left || chat.blocked) continue;
        await sendSideEvent(room, 'status', statusEventFor(status, room));
      }
    }
  }

  /// Wire object for one status update into one room. The event
  /// id is per-room (side_outbox PK) while statusId dedupes.
  Map<String, dynamic> statusEventFor(StatusUpdate status, String room) => {
    'kind': 'status',
    'v': 1,
    'id': 'st_${status.id}_$room',
    'statusId': status.id,
    'statusKind': status.kind,
    'text': status.body,
    'bg': status.bgColor,
    'theme': status.theme,
    if (status.mediaData != null) 'data': status.mediaData,
    if (status.mediaUrl != null) 'url': status.mediaUrl,
    if (status.mediaKey != null) 'mediaKey': status.mediaKey,
    if (status.mediaIv != null) 'mediaIv': status.mediaIv,
    if (status.mediaTag != null) 'mediaTag': status.mediaTag,
    if (status.mediaHash != null) 'mediaHash': status.mediaHash,
    if (status.durationMs > 0) 'durationMs': status.durationMs,
    'authorPub': _pubkey,
    'byId': _deviceId,
    'byName': profile().displayName,
    'ts': status.createdAt,
    'expiresAt': status.expiresAt,
  };

  Future<void> _applyPrivacyEvent(
    String room,
    String channel,
    Map<String, dynamic> e, {
    required bool mine,
    String? authorPub,
  }) async {
    final byId = e['byId'];
    if (byId is! String || byId.isEmpty || byId.length > 128) return;
    final ts = e['ts'] is num
        ? (e['ts'] as num).toInt()
        : DateTime.now().millisecondsSinceEpoch;
    final now = DateTime.now().millisecondsSinceEpoch;
    // Hostile clock guard for every privacy event.
    if (ts > now + 3600000 || ts < now - 8 * 24 * 3600000) return;
    switch (channel) {
      case 'receipts':
        if (mine) return;
        final targetId = e['targetId'];
        if (targetId is! String || targetId.length > 128) return;
        switch (e['kind']) {
          case 'delivered':
          case 'read':
            await _applyReceipt(room, e, mine: mine);
          case 'viewonce-opened':
            final target = await db.messageById(targetId);
            if (target != null && target.mine && target.viewOnce) {
              await db.markViewOnceOpened(targetId);
            }
        }
      case 'status':
        if (e['kind'] == 'status-view') {
          if (mine) return;
          final statusId = e['statusId'];
          final viewerPub = e['viewerPub'];
          if (statusId is! String || viewerPub is! String) return;
          if (authorPub != null && viewerPub != authorPub) return;
          final own = await db.statusById(statusId);
          if (own == null || !own.mine) return;
          await db.recordStatusView(
            StatusView(
              statusId: statusId,
              viewerPubkey: viewerPub,
              viewerName: (_str(e['byName']) ?? 'Someone'),
              viewedAt: ts,
            ),
          );
          return;
        }
        if (mine || e['kind'] != 'status') return;
        final statusId = e['statusId'];
        final statusAuthorPub = e['authorPub'] ?? e['statusAuthorPub'];
        if (statusId is! String || statusId.isEmpty || statusId.length > 128) {
          return;
        }
        if (statusAuthorPub is! String ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(statusAuthorPub) ||
            statusAuthorPub == _pubkey) {
          return;
        }
        // Envelope author must be the claimed status author.
        if (!mine && statusAuthorPub != authorPub) {
          return;
        }
        final expiresAt = e['expiresAt'] is num
            ? (e['expiresAt'] as num).toInt()
            : ts + StatusUpdate.lifetimeMs;
        // 24h life, enforced on receipt whatever the sender claims.
        if (expiresAt <= now ||
            expiresAt > ts + StatusUpdate.lifetimeMs + 3600000) {
          return;
        }
        if (await db.isBlocked(pubkey: statusAuthorPub, deviceId: byId)) return;
        if (await db.statusById(statusId) != null) return; // dedupe
        final kind = const {'image', 'video', 'audio'}.contains(e['statusKind'])
            ? e['statusKind'] as String
            : 'text';
        var text = _str(e['text']) ?? '';
        if (text.length > 700) text = text.substring(0, 700);
        if (kind == 'text' && text.trim().isEmpty) return;
        final data = e['data'];
        String? mediaData;
        String? mediaUrl;
        if (kind == 'image' || kind == 'audio') {
          // Inline photo/voice inside the E2EE envelope, capped.
          final prefix = kind == 'image' ? 'data:image/' : 'data:audio/';
          if (data is! String ||
              !data.startsWith(prefix) ||
              data.length > 900000) {
            return;
          }
          mediaData = data;
        } else if (kind == 'video') {
          // Hosted ciphertext (Blossom) + key inside envelope.
          final url = e['url'];
          if (url is! String ||
              !url.startsWith('https://') ||
              url.length > 500 ||
              e['mediaKey'] is! String) {
            return;
          }
          mediaUrl = url;
        }
        var status = StatusUpdate(
          id: statusId,
          authorPubkey: statusAuthorPub,
          authorId: byId,
          authorName: (_str(e['byName']) ?? 'X Group user'),
          kind: kind,
          body: text,
          bgColor: e['bg'] is num ? (e['bg'] as num).toInt() : 0xFF075E54,
          theme: e['theme'] is num
              ? (e['theme'] as num).toInt().clamp(0, 7)
              : 0,
          mediaData: mediaData,
          mediaUrl: mediaUrl,
          mediaKey: _str(e['mediaKey']),
          mediaIv: _str(e['mediaIv']),
          mediaTag: _str(e['mediaTag']),
          mediaHash: _str(e['mediaHash']),
          durationMs: e['durationMs'] is num
              ? (e['durationMs'] as num).toInt().clamp(0, 3600000)
              : 0,
          createdAt: ts,
          expiresAt: expiresAt,
          roomId: room,
        );
        await db.saveStatus(status);
        // Status notifications (off by default): one alert per
        // new status (dedupe above), status tone, preview
        // toggle honoured, muted/blocked already filtered.
        if (p6.statusNotifications &&
            (await notifications.claimAlert?.call('status:$statusId', room) ??
                true)) {
          final chat = await db.chat(room);
          if (chat == null || (!await _isMutedNow(chat) && !chat.left)) {
            await notifications.showStatusAlert(
              chatId: room,
              title: status.authorName,
              body: kind == 'text' ? text : 'New $kind status',
              showPreview: showPreview,
              badgeCount: await db.totalUnread(),
            );
          }
        }
        try {
          File? saved;
          if (mediaData != null) {
            saved = await mediaStore.saveDataUrl(
              chatId: 'status',
              messageId: statusId,
              fileName: kind == 'audio' ? 'status.m4a' : 'status.jpg',
              dataUrl: mediaData,
            );
          } else if (mediaUrl != null) {
            // Receiver-side hard cap: the sender's 25 MB limit
            // is not trusted — a hostile status must not buffer
            // hundreds of MB on every viewer's phone. Ciphertext
            // is plaintext + 16-byte GCM tag.
            var bytes = await blossom.download(
              mediaUrl,
              maxBytes: StatusUpdate.maxVideoBytes + 16,
            );
            if (bytes != null && status.mediaKey != null) {
              bytes = await MediaCrypto.decrypt(
                bytes,
                keyB64: status.mediaKey!,
                ivB64: status.mediaIv ?? '',
                hashHex: status.mediaHash,
              );
            }
            if (bytes != null && bytes.length > StatusUpdate.maxVideoBytes) {
              bytes = null; // over-cap plaintext: never saved
            }
            if (bytes != null) {
              saved = await mediaStore.saveBytes(
                chatId: 'status',
                messageId: statusId,
                fileName: 'status.mp4',
                bytes: bytes,
              );
            }
          }
          if (saved != null) {
            status = status.copyWith(
              mediaPath: saved.path,
              clearMediaData: true,
            );
            await db.updateStatusMedia(status);
          }
        } catch (_) {
          // Delivery copy kept; viewer offers retry via re-open.
        }
      case 'privacy':
        if (mine || e['kind'] != 'disappear') return;
        final ms = e['ms'] is num ? (e['ms'] as num).toInt() : -1;
        if (!const {0, 86400000, 604800000, 7776000000}.contains(ms)) return;
        final lastTs =
            int.tryParse(await db.setting('disappear_ts:$room') ?? '') ?? 0;
        if (ts <= lastTs) return;
        final chat = await db.chat(room);
        if (chat == null || chat.kind != ChatKind.dm) return;
        if (authorPub != null &&
            chat.peerPubkey != null &&
            authorPub != chat.peerPubkey) {
          return;
        }
        await db.setSetting('disappear_ts:$room', '$ts');
        await db.upsertChat(chat.copyWith(disappearMs: ms));
      case 'reports':
        if (mine || e['kind'] != 'report') return;
        final reportId = e['reportId'];
        if (reportId is! String || reportId.length > 128) return;
        String clean(Object? v, int max) {
          final t = _str(v) ?? '';
          return t.length > max ? t.substring(0, max) : t;
        }

        await db.saveReport(
          ReportRecord(
            id: reportId,
            chatId: room,
            targetPubkey: clean(e['targetPub'], 64).isEmpty
                ? null
                : clean(e['targetPub'], 64),
            targetName: clean(e['targetName'], 60),
            messageId: clean(e['messageId'], 128).isEmpty
                ? null
                : clean(e['messageId'], 128),
            snippet: clean(e['snippet'], 240),
            reason: ReportRecord.reasons.contains(e['reason'])
                ? e['reason'] as String
                : 'Other',
            details: clean(e['details'], 500),
            createdAt: ts,
            incoming: true,
          ),
        );
    }
  }

  /// Poll vote / poll-end (PWA applyVote/applyPollEnd). Votes for
  /// a not-yet-loaded poll are stored anyway and tally when the
  /// poll arrives. One ballot per voter key; anonymous polls use
  /// a per-poll token; a stored voterPub binding stops another
  /// key moving/removing the ballot.
  Future<void> _applyVote(
    String room,
    Map<String, dynamic> e, {
    required bool mine,
    String? authorPub,
  }) async {
    final pollId = e['pollId'];
    final byId = e['byId'];
    if (pollId is! String || pollId.isEmpty || pollId.length > 128) return;
    if (byId is! String || byId.isEmpty || byId.length > 128) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    // Receipt-time clamp: future/backdated vote stamps cannot
    // beat a poll end or overwrite a newer ballot.
    final ts = (e['ts'] is num ? (e['ts'] as num).toInt() : nowMs).clamp(
      nowMs - 30 * 24 * 3600 * 1000,
      nowMs + 5 * 60 * 1000,
    );
    final target = await db.messageById(pollId);
    if (e['kind'] == 'poll-end') {
      if (target == null || !target.isPoll || target.deleted) return;
      if (target.senderId != null && target.senderId != byId) return;
      if (target.poll!.ended) return;
      await db.updatePoll(
        pollId,
        target.poll!.copyWith(ended: true, endedTs: ts),
      );
      return;
    }
    if (e['kind'] != 'vote') return;
    final optionIdx = e['optionIdx'];
    if (optionIdx is! num) return;
    final idx = optionIdx.toInt();
    if (idx < 0 || idx >= 12) return;
    if (target != null) {
      if (!target.isPoll || target.deleted) return;
      if (idx >= target.poll!.options.length) return;
      // Late vote rejected by its own ts; cast-in-time counts.
      if (target.poll!.ended &&
          target.poll!.endedTs > 0 &&
          ts > target.poll!.endedTs) {
        return;
      }
      if (target.poll!.endAt > 0 && ts > target.poll!.endAt) return;
    }
    // Voter pubkey comes from the envelope author, never a
    // self-claimed inner field.
    final voterPub = authorPub ?? (mine ? _pubkey : null);
    final existing = await db.pollVote(room, pollId, byId);
    if (existing != null && ts < existing.ts) return; // stale ballot
    if (existing?.voterPub != null &&
        voterPub != null &&
        existing!.voterPub != voterPub) {
      return;
    }
    if (e['remove'] == true) {
      if (existing == null) return;
      final options = existing.options.where((o) => o != idx).toList();
      await db.savePollVote(
        PollVote(
          chatId: room,
          pollId: pollId,
          byId: byId,
          byName: existing.byName,
          options: options,
          ts: ts,
          voterPub: existing.voterPub ?? voterPub,
        ),
      );
      return;
    }
    if (voterPub != null) {
      await db.deletePollVotesByPub(room, pollId, voterPub, byId);
    }
    final allowMultiple = target?.poll?.allowMultiple ?? true;
    final options = allowMultiple
        ? ({...?existing?.options, idx}.toList()..sort())
        : [idx];
    final anonymous = target?.poll?.anonymous ?? e['anonToken'] == true;
    await db.savePollVote(
      PollVote(
        chatId: room,
        pollId: pollId,
        byId: byId,
        byName: anonymous
            ? 'Anonymous'
            : (_str(e['byName']) ?? existing?.byName ?? 'Someone'),
        options: options,
        ts: ts,
        voterPub: voterPub ?? existing?.voterPub,
      ),
    );
  }
}

extension SyncMedia on SyncEngine {
  void _emitTransfer(MediaTransfer t) => onTransfer?.call(t);

  /// Chunked encrypted upload. Reads one 4MB chunk at a time
  /// (never whole file in RAM), AES-GCM encrypts it, uploads
  /// ciphertext, persists the manifest after EVERY chunk.
  /// Pause/kill/restart: finished chunks are skipped. Returns
  /// the complete manifest, or null to stay in the outbox.
  Future<ChunkManifest?> _uploadChunked(Message message, File file) async {
    final size = await file.length();
    if (size > ChunkedMedia.maxFileBytes) return null;
    var manifest = ChunkManifest.plan(size);
    final prior = await db.transfer(message.id);
    final priorManifest = ChunkManifest.decode(prior?.manifest);
    if (priorManifest != null && priorManifest.fileSize == size) {
      manifest = priorManifest;
    }
    Future<void> persist(String state) async {
      final t = MediaTransfer(
        messageId: message.id,
        chatId: message.chatId,
        kind: 'upload',
        state: state,
        totalChunks: manifest.chunks.length,
        doneChunks: manifest.uploadedCount,
        manifest: manifest.encode(),
      );
      await db.saveTransfer(t);
      _emitTransfer(t);
    }

    await persist(_pausedTransfers.contains(message.id) ? 'paused' : 'active');
    final raf = await file.open();
    try {
      for (final chunk in manifest.chunks) {
        if (chunk.uploaded) continue;
        if (_pausedTransfers.contains(message.id)) {
          await persist('paused');
          return null;
        }
        await raf.setPosition(chunk.index * ChunkedMedia.chunkSize);
        final plain = await raf.read(chunk.size);
        if (plain.length != chunk.size) {
          await persist('failed');
          return null;
        }
        final EncryptedMedia enc;
        try {
          enc = await MediaCrypto.encrypt(plain);
        } catch (_) {
          await persist('failed');
          return null; // never plaintext
        }
        final url = await blossom.uploadBytes(
          bytes: enc.bytes,
          secret: identity.secret,
          contentType: 'application/octet-stream',
        );
        if (url == null) {
          await persist('failed');
          return null;
        }
        manifest = manifest.withChunk(
          chunk.copyWith(
            url: url,
            keyB64: enc.keyB64,
            ivB64: enc.ivB64,
            tagB64: enc.tagB64,
            hashHex: enc.hashHex,
          ),
        );
        await persist('active');
      }
    } finally {
      await raf.close();
    }
    if (!manifest.complete) return null;
    await persist('done');
    return manifest;
  }

  /// Chunked download: verify+decrypt each chunk, append
  /// plaintext to .part, rename when complete. Pause/resume
  /// and restart continue from the persisted done count; a
  /// corrupt chunk stops the transfer and keeps .part intact
  /// (retry re-fetches only from the bad chunk onward — done
  /// count is only advanced after a verified append).
  Future<bool> _downloadChunked(Message message) async {
    final manifest = ChunkManifest.decode(message.mediaChunks);
    if (manifest == null || !manifest.complete) return false;
    final part = await mediaStore.partFile(
      chatId: message.chatId,
      messageId: message.id,
      fileName: message.mediaName ?? 'file',
    );
    final prior = await db.transfer(message.id);
    var done = (prior?.kind == 'download') ? prior!.doneChunks : 0;
    // Trust the .part length over the row if they disagree
    // (kill between append and row write): recompute done as
    // whole verified chunks present.
    if (await part.exists()) {
      final len = await part.length();
      var acc = 0;
      var whole = 0;
      for (final c in manifest.chunks) {
        if (acc + c.size <= len) {
          acc += c.size;
          whole++;
        } else {
          break;
        }
      }
      if (acc != len) {
        // Trailing partial chunk: truncate it away.
        final raf = await part.open(mode: FileMode.append);
        await raf.truncate(acc);
        await raf.close();
      }
      done = whole;
    } else {
      done = 0;
    }
    Future<void> persist(String state, int doneChunks) async {
      final t = MediaTransfer(
        messageId: message.id,
        chatId: message.chatId,
        kind: 'download',
        state: state,
        totalChunks: manifest.chunks.length,
        doneChunks: doneChunks,
        manifest: manifest.encode(),
      );
      await db.saveTransfer(t);
      _emitTransfer(t);
    }

    await persist(
      _pausedTransfers.contains(message.id) ? 'paused' : 'active',
      done,
    );
    final sink = part.openWrite(mode: FileMode.append);
    try {
      for (var i = done; i < manifest.chunks.length; i++) {
        if (_pausedTransfers.contains(message.id)) {
          await sink.flush();
          await persist('paused', i);
          return false;
        }
        final chunk = manifest.chunks[i];
        final cipher = await blossom.download(
          chunk.url!,
          maxBytes: chunk.size + 1024,
        );
        if (cipher == null) {
          await persist('failed', i);
          return false;
        }
        final List<int> plain;
        try {
          plain = await MediaCrypto.decrypt(
            cipher,
            keyB64: chunk.keyB64!,
            ivB64: chunk.ivB64!,
            hashHex: chunk.hashHex,
          );
        } catch (_) {
          await persist('failed', i);
          return false; // tamper/wrong key: keep .part, retry later
        }
        if (plain.length != chunk.size) {
          await persist('failed', i);
          return false;
        }
        sink.add(plain);
        await sink.flush();
        await persist('active', i + 1);
      }
    } finally {
      await sink.close();
    }
    final dest = await mediaStore.finalFile(
      chatId: message.chatId,
      messageId: message.id,
      fileName: message.mediaName ?? 'file',
    );
    if (await part.length() != manifest.fileSize) {
      await persist('failed', done);
      return false;
    }
    await part.rename(dest.path);
    await persist('done', manifest.chunks.length);
    await db.updateMessageMedia(
      message.copyWith(mediaPath: dest.path, clearDelivery: true),
    );
    await _makeThumbnail(message.copyWith(mediaPath: dest.path));
    onChanged?.call();
    return true;
  }

  Future<void> _makeThumbnail(Message message) async {
    if (!message.isImage || message.mediaPath == null) return;
    // No thumbnail for view-once / disappearing / GIF / quarantine.
    if (message.viewOnce || message.expiresAt != null || message.isGif) {
      return;
    }
    if ((message.mediaName ?? '').endsWith('.quarantine')) return;
    final thumb = await mediaStore.thumbnailFor(
      chatId: message.chatId,
      messageId: message.id,
      sourcePath: message.mediaPath!,
    );
    if (thumb != null) await db.setThumbPath(message.id, thumb.path);
  }

  /// Gallery eligibility: view-once, disappearing, locked-chat
  /// and quarantined media NEVER reach the gallery.
  Future<bool> _galleryAllowed(
    Message message, {
    bool quarantine = false,
  }) async {
    if (message.viewOnce || message.expiresAt != null || quarantine) {
      return false;
    }
    final chat = await db.chat(message.chatId);
    if (chat?.lockedChat ?? false) return false;
    return switch (chat?.mediaVisibility) {
      'hide' => false,
      'show' => true,
      // Chats > Media visibility default, then the older
      // Save-to-Gallery toggle as the tie-breaker only when
      // the default is 'show' (hide always wins).
      _ => p6.mediaVisibilityDefault != 'hide' && deviceFirst.saveToGallery,
    };
  }

  /// Received media lands on THIS phone's storage via ONE save
  /// path; the delivery copy is then cleared and the server
  /// relay copy ACK-purged ONLY after the file is stored.
  /// Failure/reject never ACKs.
  Future<void> _saveInboundMedia(Message message) async {
    if (!_transfersInFlight.add(message.id)) return; // in-flight lock
    try {
      if (message.mediaChunks != null) {
        final ok = await _downloadChunked(message);
        if (!ok) {
          if (!_pausedTransfers.contains(message.id)) {
            onDownloadFailed?.call(
              message,
              'Download paused or failed — tap Retry to resume.',
            );
          }
          return; // no ACK on failure
        }
        final stored = await db.messageById(message.id);
        if (stored?.mediaPath == null) return;
        // Chunked verdict + gallery + ACK tail.
        final file = File(stored!.mediaPath!);
        final head = await file
            .openRead(0, 16)
            .fold<List<int>>([], (a, b) => [...a, ...b]);
        final verdict = mediaVerdict(
          head: head,
          declaredMime: stored.mediaType,
          sizeBytes: await file.length(),
        );
        if (verdict.verdict == MediaVerdict.reject) {
          await AppDatabase.purgeFiles([stored.mediaPath, stored.thumbPath]);
          await db.updateMessageMedia(
            stored.copyWith(mediaPath: null, thumbPath: null),
          );
          onDownloadFailed?.call(message, 'That file was rejected.');
          return; // no ACK
        }
        final quarantine = verdict.verdict == MediaVerdict.quarantine;
        var finalMsg = stored;
        if (quarantine) {
          final renamed = await file.rename('${file.path}.quarantine');
          finalMsg = stored.copyWith(mediaPath: renamed.path);
          await db.updateMessageMedia(finalMsg);
        }
        if (await _galleryAllowed(finalMsg, quarantine: quarantine)) {
          try {
            // Gallery mirror only — the private copy is already
            // complete on disk. Never read the whole chunked
            // file (potentially GBs) into RAM for this, and
            // never re-save it over itself: files over the
            // gallery byte-copy ceiling stay private-only.
            await mediaStore.saveExistingToGallery(
              file: File(finalMsg.mediaPath!),
              fileName: finalMsg.mediaName ?? 'file',
              mimeType: finalMsg.mediaType,
            );
          } catch (_) {}
        }
        await _makeThumbnail(finalMsg);
        onChanged?.call();
        await _ackStored(finalMsg); // stored: purge relay copy
        return;
      }
      File? saved;
      var rejected = false;
      List<int>? plainBytes;
      if (message.mediaData != null) {
        final comma = message.mediaData!.indexOf(',');
        if (comma > 0 && message.mediaData!.length < 2 * 1024 * 1024) {
          plainBytes = base64Decode(message.mediaData!.substring(comma + 1));
        }
      } else if (message.mediaUrl != null) {
        var bytes = await blossom.download(
          message.mediaUrl!,
          maxBytes: SyncEngine.hostedDownloadCap(message.mediaSize),
        );
        if (bytes != null && message.mediaKey != null) {
          bytes = await MediaCrypto.decrypt(
            bytes,
            keyB64: message.mediaKey!,
            ivB64: message.mediaIv ?? '',
            hashHex: message.mediaHash,
          );
        }
        // Declared-size sanity on the plaintext too: over the
        // hosted ceiling it should have been chunked — refuse
        // (no save, no ACK) rather than store an unbounded blob.
        plainBytes = (bytes != null && bytes.length > SyncEngine.hostedMaxBytes)
            ? null
            : bytes;
      }
      if (plainBytes != null) {
        final verdict = mediaVerdict(
          head: plainBytes.take(16).toList(),
          declaredMime: message.mediaType,
          sizeBytes: plainBytes.length,
        );
        if (verdict.verdict == MediaVerdict.reject) {
          rejected = true;
        } else {
          saved = await _saveReceivedBytes(
            message,
            plainBytes,
            quarantine: verdict.verdict == MediaVerdict.quarantine,
          );
        }
      }
      if (saved != null) {
        await db.updateMessageMedia(
          message.copyWith(mediaPath: saved.path, clearDelivery: true),
        );
        await _makeThumbnail(message.copyWith(mediaPath: saved.path));
        onChanged?.call();
        await _ackStored(message); // only after stored
      } else if (message.hasMedia) {
        onDownloadFailed?.call(
          message,
          rejected
              ? 'That file was rejected.'
              : 'Could not download ${message.mediaName ?? 'media'}. '
                    'Check connection and retry.',
        );
        // NEVER ack a failure/reject: relay copy is the retry.
      }
    } catch (_) {
      onDownloadFailed?.call(
        message,
        'Could not download ${message.mediaName ?? 'media'}. '
        'Check connection and retry.',
      );
    } finally {
      _transfersInFlight.remove(message.id);
    }
  }

  /// The single received-bytes save path: private storage
  /// always, gallery only when [_galleryAllowed].
  Future<File> _saveReceivedBytes(
    Message message,
    List<int> bytes, {
    bool quarantine = false,
  }) async {
    final gallery = await _galleryAllowed(message, quarantine: quarantine);
    final result = await mediaStore.saveReceived(
      chatId: message.chatId,
      messageId: message.id,
      fileName:
          '${message.mediaName ?? 'file'}${quarantine ? '.quarantine' : ''}',
      bytes: bytes,
      mimeType: message.mediaType,
      saveToGallery: gallery,
    );
    return result.file;
  }

  Future<void> _ackStored(Message message) async {
    // Signed proof the staged server requires (qa-interop
    // README section 7): kind-1 event, tags g=room +
    // c=relayack, content binds room/pub/deviceId and
    // idsHash = sha256hex(JSON of sorted unique ids).
    // Unsigned ACKs get 403 there (copies live until TTL).
    Map<String, dynamic>? proof;
    try {
      final ids = [message.id]..sort();
      final hash = await Sha256().hash(utf8.encode(jsonEncode(ids)));
      final idsHash = hash.bytes
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      final event = await NostrEvent.sign(
        secret: identity.secret,
        kind: 1,
        tags: [
          ['g', message.chatId],
          ['c', 'relayack'],
        ],
        content: jsonEncode({
          'type': 'relay-ack',
          'room': message.chatId,
          'pub': identity.publicKeyHex,
          'deviceId': identity.deviceId ?? 'device',
          'idsHash': idsHash,
          'ids': ids,
        }),
        createdAtSeconds: api.serverNowMs() ~/ 1000,
      );
      proof = event.toJson();
    } catch (_) {
      proof = null; // best-effort: TTL still purges
    }
    await api.ackStored(
      room: message.chatId,
      messageIds: [message.id],
      deviceId: identity.deviceId ?? 'device',
      pubkey: identity.publicKeyHex,
      proof: proof,
    );
  }

  /// Manual download (auto-download off): same on-device save.
  Future<bool> downloadMedia(Message message) async {
    if (await _isSignedOut()) return false;
    await _saveInboundMedia(message);
    final updated = await db.messageById(message.id);
    return updated?.mediaOnDevice ?? false;
  }
}
