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
  /// invalid-room | error
  final String outcome;
  final String? room;
  final int filed;
  final int atMs;

  String describe() {
    final when = DateTime.fromMillisecondsSinceEpoch(atMs).toLocal();
    final hh = when.hour.toString().padLeft(2, '0');
    final mm = when.minute.toString().padLeft(2, '0');
    return '$hh:$mm $outcome'
        '${room == null ? '' : ' ($room)'}'
        '${filed > 0 ? ', $filed new' : ''}';
  }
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
  SyncEngine? syncOverride,
  Duration budget = const Duration(seconds: 25),
}) async {
  final atMs = DateTime.now().millisecondsSinceEpoch;
  Future<WakeResult> finish(String outcome, int filed) async {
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
    await identity.ensureIdentity();
    // Honour the user's own toggles in this isolate too.
    notifications.sound = (await db.setting('notif_sound')) != '0';
    notifications.vibrate = (await db.setting('notif_vibrate')) != '0';
    final showPreview = (await db.setting('show_preview')) != '0';
    final displayName = await db.setting('display_name') ?? 'You';
    final username = await db.setting('username');

    if (room == null || !Rooms.isValid(room)) {
      await notifications.showMessage(
        chatId: 'saved',
        title: 'X Group',
        body: 'New message',
        showPreview: false,
        badgeCount: await db.totalUnread(),
      );
      return finish('invalid-room', 0);
    }

    final known = await db.chat(room);
    if (known != null && (known.muted || known.left)) {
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
        );
    final unreadBefore = (await db.chat(room))?.unread ?? 0;
    var filed = 0;
    var pullOk = true;
    try {
      filed = await sync.wakeRoom(room).timeout(budget);
      pullOk = sync.lastPullOk;
    } catch (_) {
      pullOk = false;
    } finally {
      if (syncOverride == null) {
        try {
          await sync.dispose();
        } catch (_) {}
      }
    }

    final chat = await db.chat(room);
    final unreadAfter = chat?.unread ?? 0;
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
      if (chat != null && !chat.muted && !chat.left) {
        await notifications.showMessage(
          chatId: room,
          title: chat.kind == ChatKind.dm ? chat.title : 'X Group',
          body: 'New message',
          showPreview: false,
          badgeCount: await db.totalUnread(),
        );
        return finish('pull-failed-generic', 0);
      }
      if (chat == null) {
        // First contact and we could not pull: still alert,
        // tap opens the DM once foreground sync files it.
        await notifications.showMessage(
          chatId: room,
          title: 'X Group',
          body: 'New message',
          showPreview: false,
          badgeCount: await db.totalUnread(),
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
      if (chat == null || (!chat.muted && !chat.left)) {
        await notifications.showMessage(
          chatId: room != null && Rooms.isValid(room) ? room : 'saved',
          title: 'X Group',
          body: 'New message',
          showPreview: false,
          badgeCount: 0,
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
  final chat = await db.chat(chatId);
  if (chat == null) return 'unknown-chat';
  await identity.ensureIdentity();
  switch (actionId) {
    case NotificationService.actionMarkRead:
      await db.markRead(chatId);
      await notifications.cancelForChat(chatId);
      await notifications.setBadge(await db.totalUnread());
      return 'marked-read';
    case NotificationService.actionMute:
      // Local mute is effective immediately (background wake
      // checks it); server room interest refreshes next open.
      await db.upsertChat(chat.copyWith(muted: true));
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
      try {
        await sync.flushOutbox().timeout(const Duration(seconds: 20));
      } catch (_) {
        // Outbox row is durable; foreground flush retries.
      } finally {
        if (syncOverride == null) {
          try {
            await sync.dispose();
          } catch (_) {}
        }
      }
      final sent = await db.messageById(message.id);
      return sent?.status == MessageStatus.sent ? 'reply-sent' : 'reply-queued';
    default:
      return 'unknown-action';
  }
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
