import 'dart:async';
import 'dart:ui' show DartPluginRegistrant;

import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart'
    hide Message;

import '../core/ids.dart';

import 'api_client.dart';
import 'database.dart';
import 'identity_service.dart';
import 'models.dart';
import 'notification_service.dart';
import 'p6_settings.dart';
import 'privacy/privacy_models.dart';
import 'transport/mqtt_transport.dart';
import 'transport/nostr_event.dart';
import 'transport/nostr_transport.dart';
import 'transport/sync_engine.dart';

/// Result of one push wake, persisted for diagnostics so the
/// user can see the last closed-app wake and what it did —
/// instead of guessing which link in the chain failed.
class WakeResult {
  const WakeResult({
    required this.room,
    required this.outcome,
    required this.filed,
    required this.atMs,
  });

  /// notified | already-read | muted | pull-failed-generic |
  /// budget-generic | filed-silent | invalid-room |
  /// permission-denied | signed-out | error
  final String outcome;
  final String? room;
  final int filed;
  final int atMs;

  String describe() {
    final when = DateTime.fromMillisecondsSinceEpoch(atMs).toLocal();
    final hh = when.hour.toString().padLeft(2, '0');
    final mm = when.minute.toString().padLeft(2, '0');
    // No room id: this string is persisted and shown in
    // Settings diagnostics, which must not leak chat ids.
    return '$hh:$mm $outcome'
        '${filed > 0 ? ', $filed new' : ''}';
  }
}

/// Persist grouped notification lines in DB settings so they
/// survive isolate death (each closed-app wake is a fresh
/// isolate). Foreground wiring is AppState's job (same call).
void wireLineStore(AppDatabase db, NotificationService notifications) {
  notifications.loadLines = (chatId) async =>
      NotificationService.decodeLines(await db.setting('notif_lines:$chatId'));
  notifications.saveLines = (chatId, lines) => db.setSetting(
    'notif_lines:$chatId',
    lines.isEmpty ? null : NotificationService.encodeLines(lines),
  );
  notifications.claimAlert = db.claimNotification;
  notifications.releaseAlert = db.releaseNotificationClaim;
  notifications.loadBadgeCount = () async =>
      int.tryParse(await db.setting('badge_summary_count') ?? '');
  notifications.saveBadgeCount = (count) =>
      db.setSetting('badge_summary_count', '$count');
}

String muteUntilKey(String chatId) => 'mute_until:$chatId';

/// Explicit-Logout gate for background isolates: the same
/// signed_out + signed_out_explicit pair SyncEngine/AppState
/// check. A legacy signed_out flag alone never gates.
Future<bool> isExplicitlySignedOut(AppDatabase db) async =>
    (await db.setting('signed_out')) == '1' &&
    (await db.setting('signed_out_explicit')) == '1';

/// Timed mute (1h/8h from the shade): chat.muted + a
/// mute_until setting. Expired timed mutes heal here — the
/// wake/action path is the first code to run after expiry
/// with the app closed. No setting = muted always.
Future<bool> isMutedNow(AppDatabase db, Chat chat) async {
  if (!chat.muted) return false;
  final until = int.tryParse(await db.setting(muteUntilKey(chat.id)) ?? '');
  if (until == null) return true;
  if (DateTime.now().millisecondsSinceEpoch < until) return true;
  await db.setSetting(muteUntilKey(chat.id), null);
  await db.upsertChat(chat.copyWith(muted: false));
  return false;
}

/// The closed-app wake, shared by the FCM background isolate
/// and unit tests (simulated wake). Pulls ciphertext for the
/// woken room, decrypts on-device (SyncEngine), and alerts
/// through the same filing path as live sync — preview toggle,
/// mute, badge and stable per-chat notification id included.
///
/// Fallbacks, in order:
/// - muted / left chat: no alert (server also excludes muted,
///   this is the on-device belt to that braces).
/// - pull succeeds, nothing new filed (already read in the
///   foreground, duplicate wake): no alert — dedupe.
/// - pull fails (offline/server down): one generic alert so
///   the user still knows; tapping opens the exact chat and
///   foreground sync heals. Never shows payload content.
/// - invalid/absent room: generic alert to Home (payload
///   'saved'), never a phantom chat.
Future<WakeResult> handlePushWake({
  required AppDatabase db,
  required ApiClient api,
  required IdentityService identity,
  required NotificationService notifications,
  required String? room,
  String? messageId,
  bool floorShown = false,
  SyncEngine? syncOverride,
  Duration budget = const Duration(seconds: 25),
}) async {
  final atMs = DateTime.now().millisecondsSinceEpoch;
  // FCM floor already displayed+buzzed by Android for this
  // mid: claim it before pulling so filing cannot post a
  // second local alert for the same message. Tap opens the
  // chat readable; read clears floor+local (cancelForChat).
  if (floorShown &&
      messageId != null &&
      messageId.isNotEmpty &&
      room != null &&
      Rooms.isValid(room)) {
    try {
      await db.claimNotification(messageId, room);
    } catch (_) {}
  }
  // Signed out: no pull, no filing, no alert — a queued FCM
  // wake landing after Logout must stay silent (logout already
  // cancelled the shade alerts and unregistered push).
  if (await isExplicitlySignedOut(db)) {
    final result = WakeResult(
      room: room,
      outcome: 'signed-out',
      filed: 0,
      atMs: atMs,
    );
    try {
      await db.setSetting('last_wake_result', result.describe());
      await db.setSetting('last_wake_at', '$atMs');
    } catch (_) {}
    return result;
  }
  // Notification permission denied: Android silently drops
  // every alert this isolate posts, so "notified" would lie
  // in diagnostics. Filing still happens (unread on open);
  // the outcome says exactly why nothing appeared.
  var notificationsEnabled = true;
  try {
    notificationsEnabled = await notifications.areEnabled();
  } catch (_) {}
  Future<WakeResult> finish(String outcome, int filed) async {
    if (!notificationsEnabled &&
        const {
          'notified',
          'pull-failed-generic',
          'budget-generic',
          'invalid-room',
          'error',
        }.contains(outcome)) {
      outcome = 'permission-denied';
    }
    final result = WakeResult(
      room: room,
      outcome: outcome,
      filed: filed,
      atMs: atMs,
    );
    try {
      await db.setSetting('last_wake_result', result.describe());
      await db.setSetting('last_wake_at', '$atMs');
      if (messageId != null) {
        await db.setSetting('last_wake_mid', messageId);
      }
    } catch (_) {}
    return result;
  }

  try {
    // Never mint an identity in the background isolate: a wake
    // for a phone whose key is missing (restore-required)
    // must alert generically, not silently create a new ID
    // that strands the real chats/@username.
    await identity.ensureIdentity(allowCreate: false);
    // Honour the user's own toggles in this isolate too.
    notifications.applySoundVibrate(
      sound: (await db.setting('notif_sound')) != '0',
      vibrate: (await db.setting('notif_vibrate')) != '0',
    );
    // Phase-6 preferences in this isolate too: badge/LED/tone/
    // pattern/priority and sync audiences/rules must not revert
    // to defaults just because the app was closed.
    final p6 = P6Settings.decode(await db.setting(P6Settings.storageKey));
    notifications.applyPreferences(
      vibratePattern: p6.vibratePattern,
      ledColor: p6.ledColor,
      badge: p6.badge,
      highPriority: p6.highPriority,
      messageTone: p6.messageTone,
      statusTone: p6.statusTone,
    );
    final ghost = (await db.setting('ghost_mode')) == '1';
    final privacyGate = PrivacyGate(
      hidePresence:
          ghost ||
          (await db.setting('hide_online')) == '1' ||
          p6.lastSeen == PrivacyAudience.nobody,
      hideTyping: ghost || (await db.setting('hide_typing')) == '1',
      sendReadReceipts: !ghost && (await db.setting('read_receipts')) != '0',
    );
    wireLineStore(db, notifications);
    final showPreview = (await db.setting('show_preview')) != '0';
    // Smart alerts are ONE toggle in Settings; two legacy keys
    // exist (smart_large_groups + mentions_only_large_groups).
    // Effective = both on, read here — the wake isolate
    // previously used SyncEngine defaults, so turning
    // mentions-only off still suppressed closed-app alerts.
    final smartAlerts =
        (await db.setting('smart_large_groups')) != '0' &&
        (await db.setting('mentions_only_large_groups')) != '0';
    final digest = (await db.setting('digest_notifications')) == '1';
    final displayName = await db.setting('display_name') ?? 'You';
    final username = await db.setting('username');

    // Repeat-wake dedupe across isolates: the same message id
    // already filed on this phone and its chat read (or the
    // chat deleted) must never re-alert — not even the
    // pull-failure generic. A queued FCM retry landing after
    // the user read the message in the foreground was
    // re-alerting it whenever that retry's pull failed.
    Future<bool> alreadyReadWake() async {
      final mid = messageId;
      if (mid == null || mid.isEmpty) return false;
      // Already alerted once (local or FCM floor claim) or
      // already read: never alert this mid again.
      if (await db.hasNotified(mid)) return true;
      final filedMsg = await db.messageById(mid);
      if (filedMsg == null) return false;
      final c = room == null ? null : await db.chat(room);
      return c == null || c.unread == 0;
    }

    if (room == null || !Rooms.isValid(room)) {
      if (await alreadyReadWake()) return finish('already-read', 0);
      await notifications.showMessageOnce(
        alertId: messageId ?? 'generic:home',
        chatId: NotificationService.homePayload,
        title: 'X Group',
        body: 'New message',
        showPreview: false,
        badgeCount: await db.totalUnread(),
        actions: false,
      );
      return finish('invalid-room', 0);
    }

    final known = await db.chat(room);
    if (known != null && (await isMutedNow(db, known) || known.left)) {
      return finish('muted', 0);
    }
    if (known != null &&
        (known.joinState == 'waiting' || known.joinState == 'declined')) {
      return finish('muted', 0);
    }

    final sync =
        syncOverride ??
        SyncEngine(
          db: db,
          api: api,
          identity: identity,
          notifications: notifications,
          profile: () => Profile(displayName: displayName, username: username),
          mqtt: MqttClientTransport(clientId: identity.deviceId ?? 'device'),
          nostr: NostrRelayTransport(secret: () => identity.secret),
          showPreview: showPreview,
          mentionsOnlyLargeGroups: smartAlerts,
          privacyGate: () => privacyGate,
          p6: p6,
        );
    // Digest setting applies closed-app too (was foreground
    // only); flushed below — a 60s digest timer would die
    // with this isolate and the alert would never post.
    sync.digestNotifications = digest;
    sync.mentionsOnlyLargeGroups = smartAlerts;
    final unreadBefore = (await db.chat(room))?.unread ?? 0;
    var filed = 0;
    var pullOk = true;
    var timedOut = false;
    // Reset before the pull: lastPullOk starts true and is
    // only set by pullRoom, so a wake that threw early used
    // to report a stale success and skip the generic alert.
    sync.lastPullOk = false;
    final pull = sync.wakeRoom(room);
    try {
      filed = await pull.timeout(budget);
      pullOk = sync.lastPullOk;
      if (digest) {
        try {
          await sync.flushDigest(room);
        } catch (_) {}
      }
    } on TimeoutException {
      timedOut = true;
      pullOk = false;
    } catch (_) {
      pullOk = false;
    } finally {
      if (syncOverride == null) {
        if (timedOut) {
          // Never dispose mid-pull: the pull may still file +
          // alert (same stable notification id, so it replaces
          // the generic below rather than stacking). Dispose
          // when it actually finishes.
          unawaited(
            pull.then(
              (_) async {
                if (digest) {
                  try {
                    await sync.flushDigest(room);
                  } catch (_) {}
                }
                try {
                  await sync.dispose();
                } catch (_) {}
              },
              onError: (_) async {
                try {
                  await sync.dispose();
                } catch (_) {}
              },
            ),
          );
        } else {
          try {
            await sync.dispose();
          } catch (_) {}
        }
      }
    }

    final chat = await db.chat(room);
    final unreadAfter = chat?.unread ?? 0;
    if (timedOut && sync.wakeAlertCount > 0) {
      // Filing already alerted before the budget ran out;
      // a generic on top would double-alert.
      return finish('notified', filed);
    }
    if (filed > 0 || unreadAfter > unreadBefore) {
      // SyncEngine filing already posted the preview alert
      // (or the locked generic) — unless smart large-group
      // policy filed it silently (unread/badge only).
      return finish(
        sync.wakeAlertCount > 0 ? 'notified' : 'filed-silent',
        filed,
      );
    }
    if (!pullOk) {
      if (await alreadyReadWake()) return finish('already-read', 0);
      if (chat != null && !chat.left && !await isMutedNow(db, chat)) {
        // Locked chat: fully generic, no sender, no actions —
        // Reply/Mark-read from the shade must not bypass the
        // lock (the filing path in SyncEngine must match).
        await notifications.showMessageOnce(
          alertId: messageId ?? 'generic:$room:${chat.lastAt}',
          chatId: room,
          title: chat.lockedChat
              ? 'X Group'
              : chat.kind == ChatKind.dm
              ? chat.title
              : 'X Group',
          body: 'New message',
          showPreview: false,
          badgeCount: await db.totalUnread(),
          actions: !chat.lockedChat,
        );
        return finish(timedOut ? 'budget-generic' : 'pull-failed-generic', 0);
      }
      if (chat == null) {
        // First contact and we could not pull: still alert,
        // tap opens the DM once foreground sync files it.
        await notifications.showMessageOnce(
          alertId: messageId ?? 'generic:$room',
          chatId: room,
          title: 'X Group',
          body: 'New message',
          showPreview: false,
          badgeCount: await db.totalUnread(),
          actions: false,
        );
        return finish('pull-failed-generic', 0);
      }
      return finish('muted', 0);
    }
    return finish('already-read', 0);
  } catch (_) {
    // Last resort: a generic alert beats silence, but never
    // for a room we know is muted.
    try {
      final chat = room == null ? null : await db.chat(room);
      final mid = messageId;
      final filedMsg = (mid == null || mid.isEmpty)
          ? null
          : await db.messageById(mid);
      final alreadyRead =
          (mid != null && mid.isNotEmpty && await db.hasNotified(mid)) ||
          (filedMsg != null && (chat == null || chat.unread == 0));
      if (!alreadyRead &&
          (chat == null || (!chat.left && !await isMutedNow(db, chat)))) {
        await notifications.showMessageOnce(
          alertId: messageId ?? 'generic:${room ?? 'home'}',
          chatId: room != null && Rooms.isValid(room)
              ? room
              : NotificationService.homePayload,
          title: 'X Group',
          body: 'New message',
          showPreview: false,
          badgeCount: 0,
          actions: !(chat?.lockedChat ?? false),
        );
      }
    } catch (_) {}
    return finish('error', 0);
  }
}

/// Notification action (reply / mark-read / mute) with the app
/// closed. Same semantics as the foreground handler in
/// AppState; reply queues through the durable outbox and
/// flushes encrypted — never plaintext, never lost if the
/// flush cannot complete in this isolate (next open retries).
Future<String> handleNotificationAction({
  required AppDatabase db,
  required ApiClient api,
  required IdentityService identity,
  required NotificationService notifications,
  required String actionId,
  required String chatId,
  String? input,
  SyncEngine? syncOverride,
}) async {
  // Signed out: a stale shade action (reply/mark-read/mute)
  // must not mutate chats or send anything.
  if (await isExplicitlySignedOut(db)) return 'signed-out';
  wireLineStore(db, notifications);
  var chat = await db.chat(chatId);
  // Locked chat: no shade action may mark-read, mute or reply
  // — that would bypass the PIN/biometric the lock exists
  // for. The generic alert stays until the user unlocks.
  if (chat != null && chat.lockedChat) return 'locked-chat';
  if (chat == null) {
    // Unknown chat (first contact not filed yet, or the chat
    // was deleted after the alert posted). Never silently
    // drop a typed reply: queue it against a placeholder chat
    // so the durable outbox + foreground sync deliver it.
    if (!Rooms.isValid(chatId)) return 'unknown-chat';
    switch (actionId) {
      case NotificationService.actionMarkRead:
        await notifications.cancelForChat(chatId);
        await notifications.setBadge(await db.totalUnread());
        return 'unknown-chat-read-cleared';
      case NotificationService.actionMute:
      case NotificationService.actionMute1h:
      case NotificationService.actionMute8h:
        await db.insertChatIfAbsent(
          Chat(
            id: chatId,
            kind: Rooms.isDm(chatId) ? ChatKind.dm : ChatKind.group,
            title: Rooms.isDm(chatId) ? 'Chat' : 'Group',
            muted: true,
          ),
        );
        await _applyMuteUntil(db, chatId, actionId);
        await notifications.cancelForChat(chatId);
        await notifications.setBadge(await db.totalUnread());
        return 'muted';
      case NotificationService.actionReply:
        if ((input?.trim() ?? '').isEmpty) return 'empty-reply';
        await db.insertChatIfAbsent(
          Chat(
            id: chatId,
            kind: Rooms.isDm(chatId) ? ChatKind.dm : ChatKind.group,
            title: Rooms.isDm(chatId) ? 'Chat' : 'Group',
          ),
        );
        chat = await db.chat(chatId);
        if (chat == null) return 'unknown-chat';
      default:
        return 'unknown-action';
    }
  }
  try {
    // Reply needs the real identity; never mint one here.
    await identity.ensureIdentity(allowCreate: false);
  } catch (_) {
    return 'no-identity';
  }
  switch (actionId) {
    case NotificationService.actionMarkRead:
      await db.markRead(chatId);
      await notifications.cancelForChat(chatId);
      await notifications.setBadge(await db.totalUnread());
      return 'marked-read';
    case NotificationService.actionMute:
    case NotificationService.actionMute1h:
    case NotificationService.actionMute8h:
      // Local mute is effective immediately (background wake
      // checks it, incl. timed expiry); server room interest
      // refreshes next open.
      await db.upsertChat(chat.copyWith(muted: true));
      await _applyMuteUntil(db, chatId, actionId);
      await notifications.cancelForChat(chatId);
      await notifications.setBadge(await db.totalUnread());
      return 'muted';
    case NotificationService.actionReply:
      final text = input?.trim() ?? '';
      if (text.isEmpty) return 'empty-reply';
      final displayName = await db.setting('display_name') ?? 'You';
      final message = Message(
        id: Ids.newId('msg'),
        chatId: chatId,
        sender: displayName,
        senderId: identity.deviceId,
        senderPubkey: identity.publicKeyHex,
        body: text,
        createdAt: DateTime.now().millisecondsSinceEpoch,
        status: MessageStatus.pending,
      );
      await db.insertOutgoing(message);
      await db.markRead(chatId);
      await notifications.cancelForChat(chatId);
      await notifications.setBadge(await db.totalUnread());
      final sync =
          syncOverride ??
          SyncEngine(
            db: db,
            api: api,
            identity: identity,
            notifications: notifications,
            profile: () => Profile(displayName: displayName),
            mqtt: MqttClientTransport(clientId: identity.deviceId ?? 'device'),
            nostr: NostrRelayTransport(secret: () => identity.secret),
          );
      var timedOut = false;
      final flush = sync.flushOutbox();
      try {
        await flush.timeout(const Duration(seconds: 20));
      } on TimeoutException {
        timedOut = true;
      } catch (_) {
        // Outbox row is durable; foreground flush retries.
      } finally {
        if (syncOverride == null) {
          if (timedOut) {
            // Do not dispose mid-flush; the send may still land.
            unawaited(
              flush.then((_) => sync.dispose(), onError: (_) => sync.dispose()),
            );
          } else {
            try {
              await sync.dispose();
            } catch (_) {}
          }
        }
      }
      final sent = await db.messageById(message.id);
      return sent?.status == MessageStatus.sent ? 'reply-sent' : 'reply-queued';
    default:
      return 'unknown-action';
  }
}

Future<void> _applyMuteUntil(
  AppDatabase db,
  String chatId,
  String actionId,
) async {
  final duration = NotificationService.muteDurationFor(actionId);
  await db.setSetting(
    muteUntilKey(chatId),
    duration == null
        ? null
        : '${DateTime.now().millisecondsSinceEpoch + duration.inMilliseconds}',
  );
}

/// Top-level background action entry (plugin callback).
@pragma('vm:entry-point')
Future<void> notificationActionBackgroundHandler(
  NotificationResponse response,
) async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    DartPluginRegistrant.ensureInitialized();
  } catch (_) {}
  final chatId = response.payload;
  final actionId = response.actionId;
  if (chatId == null || chatId.isEmpty || actionId == null) return;
  try {
    final db = await AppDatabase.open();
    await handleNotificationAction(
      db: db,
      api: ApiClient(),
      identity: IdentityService(),
      notifications: NotificationService(),
      actionId: actionId,
      chatId: chatId,
      input: response.input,
    );
  } catch (_) {}
}
