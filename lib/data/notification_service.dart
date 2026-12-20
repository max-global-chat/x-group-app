import 'dart:convert';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Local notifications: the surface both live sync and the FCM
/// background wake post to. FCM itself is data-only (no content
/// ever reaches Google); the phone decrypts and shows this.
///
/// Notification id is a STABLE hash of the chat id (FNV-1a):
/// Dart's String.hashCode is not guaranteed identical across
/// isolates/runs, so the background isolate's notification and
/// the foreground's cancel-on-open could use different ids —
/// duplicate alerts that never clear. Same chat = same id =
/// replace, never stack duplicates.
class NotificationService {
  NotificationService([FlutterLocalNotificationsPlugin? plugin])
    : _plugin = plugin ?? FlutterLocalNotificationsPlugin();
  final FlutterLocalNotificationsPlugin _plugin;
  void Function(String chatId)? onTapChat;

  /// Foreground action (reply/mark-read/mute) handler, wired by
  /// AppState. Background actions go through
  /// [backgroundActionHandler] (top-level, set in main).
  void Function(String actionId, String chatId, String? input)? onAction;
  DidReceiveBackgroundNotificationResponseCallback? backgroundActionHandler;

  static const actionReply = 'reply';
  static const actionMarkRead = 'mark_read';

  /// Mute durations. Android shows at most 3 actions in the
  /// shade, so Reply / Mark read / Mute 1h are the visible
  /// three; 8h and always are handled end-to-end (wake_service)
  /// for any surface that can offer them (chat mute menu).
  static const actionMute = 'mute'; // always
  static const actionMute1h = 'mute_1h';
  static const actionMute8h = 'mute_8h';
  static bool isMuteAction(String actionId) =>
      actionId == actionMute ||
      actionId == actionMute1h ||
      actionId == actionMute8h;

  /// Mute length for an action; null = always (no expiry).
  static Duration? muteDurationFor(String actionId) => switch (actionId) {
    actionMute1h => const Duration(hours: 1),
    actionMute8h => const Duration(hours: 8),
    _ => null,
  };

  /// Summary / invalid-room tap target: Home, never Saved
  /// messages. Not a chat id — tap handlers must treat it (and
  /// any unknown id) as "stay on Home".
  static const homePayload = '__home__';
  static const groupKey = 'xgroup_messages';
  static int get summaryId => idForChat('__summary__');

  /// Sound/vibrate dedupe: re-alerting the same chat inside
  /// this window updates silently (content still replaces).
  static const alertDedupeMs = 2500;
  final Map<String, int> _lastAlertAt = {};
  static bool shouldAlert(int? lastMs, int nowMs) =>
      lastMs == null || nowMs - lastMs >= alertDedupeMs;

  /// Recent lines per chat for MessagingStyle grouping.
  final Map<String, List<(String, String, int)>> _lines = {};
  bool sound = true;
  bool vibrate = true;

  /// Grouped lines must survive isolate death: every closed-app
  /// wake is a fresh isolate, so in-memory lines alone made
  /// each wake replace the grouped notification with a single
  /// line. The owner wires these to DB settings
  /// (`notif_lines:<chatId>`, see wake_service.wireLineStore);
  /// lines are the already-redacted title/body shown in the
  /// shade (generic when preview is off or the chat is locked),
  /// capped at 5, dropped after 24h, cleared on cancel.
  Future<List<(String, String, int)>> Function(String chatId)? loadLines;
  Future<void> Function(String chatId, List<(String, String, int)> lines)?
  saveLines;

  static String encodeLines(List<(String, String, int)> lines) => jsonEncode([
    for (final l in lines)
      {
        't': l.$1.length > 80 ? l.$1.substring(0, 80) : l.$1,
        'b': l.$2.length > 200 ? l.$2.substring(0, 200) : l.$2,
        'at': l.$3,
      },
  ]);

  static List<(String, String, int)> decodeLines(String? raw, {int? nowMs}) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final cutoff =
          (nowMs ?? DateTime.now().millisecondsSinceEpoch) - 86400000;
      final out = <(String, String, int)>[];
      for (final e in decoded) {
        if (e is Map &&
            e['t'] is String &&
            e['b'] is String &&
            e['at'] is num) {
          final at = (e['at'] as num).toInt();
          if (at >= cutoff) out.add((e['t'] as String, e['b'] as String, at));
        }
      }
      return out.length > 5 ? out.sublist(out.length - 5) : out;
    } catch (_) {
      return const [];
    }
  }

  /// Apply the user's sound/vibrate toggles. Call on load (the
  /// toggles were read into AppState but never pushed here, so
  /// a restart silently re-enabled sound+vibrate until the
  /// user re-toggled) and on every toggle change.
  void applySoundVibrate({required bool sound, required bool vibrate}) {
    this.sound = sound;
    this.vibrate = vibrate;
  }

  /// Real channel the next alert will use (diagnostics must
  /// not hard-code "sound + vibrate").
  String get activeChannelId => channelIdFor(sound: sound, vibrate: vibrate);
  String get channelDescription =>
      'Channel: Messages ($activeChannelId, high importance, '
      'sound ${sound ? 'on' : 'off'}, '
      'vibrate ${vibrate ? 'on' : 'off'}, badge on)';
  bool _ready = false;
  String? _launchChatId;

  /// Base channel (sound+vibrate). Android freezes a channel's
  /// sound/vibration at creation, so the in-app toggles select
  /// among channel variants instead of pretending per-message
  /// flags work on Android 8+.
  static const channelId = 'messages_v2';
  static String channelIdFor({required bool sound, required bool vibrate}) =>
      switch ((sound, vibrate)) {
        (true, true) => channelId,
        (true, false) => 'messages_v2_s',
        (false, true) => 'messages_v2_v',
        (false, false) => 'messages_v2_q',
      };

  static AndroidNotificationChannel _channelFor(bool sound, bool vibrate) =>
      AndroidNotificationChannel(
        channelIdFor(sound: sound, vibrate: vibrate),
        'Messages',
        description: 'New X Group messages',
        importance: Importance.high,
        playSound: sound,
        enableVibration: vibrate,
        showBadge: true,
      );

  /// Stable cross-isolate notification id for a chat.
  static int idForChat(String chatId) {
    var hash = 0x811c9dc5;
    for (final unit in chatId.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return hash == 0 ? 1 : hash;
  }

  Future<void> init() async {
    if (_ready) return;
    const settings = InitializationSettings(
      android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      iOS: DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      ),
    );
    await _plugin.initialize(
      settings,
      onDidReceiveNotificationResponse: (r) {
        final p = r.payload;
        if (p == null || p.isEmpty) return;
        final action = r.actionId;
        if (action != null && action.isNotEmpty) {
          onAction?.call(action, p, r.input);
        } else {
          onTapChat?.call(p);
        }
      },
      onDidReceiveBackgroundNotificationResponse: backgroundActionHandler,
    );
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    for (final s in [true, false]) {
      for (final v in [true, false]) {
        await android?.createNotificationChannel(_channelFor(s, v));
      }
    }
    final launch = await _plugin.getNotificationAppLaunchDetails();
    if (launch?.didNotificationLaunchApp ?? false) {
      _launchChatId = launch?.notificationResponse?.payload;
    }
    _ready = true;
  }

  String? takeLaunchChatId() {
    final id = _launchChatId;
    _launchChatId = null;
    return (id == null || id.isEmpty) ? null : id;
  }

  Future<bool> requestPermission() async {
    await init();
    final a = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    return await a?.requestNotificationsPermission() ?? true;
  }

  Future<bool> areEnabled() async {
    await init();
    final a = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    return await a?.areNotificationsEnabled() ?? true;
  }

  /// Launcher badge: carried by the notification `number` +
  /// channel showBadge (Android has no standard badge API;
  /// launcher variance applies, and swiping the alert away can
  /// clear the badge while unread remains in-app).
  /// app_badge_plus was removed: its Gradle script breaks on the
  /// current toolchain (CI-proven), and a badge plugin must never
  /// block the build.
  Future<void> setBadge(int count) async {
    // Silent group summary: Android groups per-chat alerts
    // under this; it must never sound/vibrate itself.
    try {
      await init();
      if (count <= 0) {
        await _plugin.cancel(summaryId);
        _lines.clear();
        return;
      }
      final channel = _channelFor(false, false);
      await _plugin.show(
        summaryId,
        'X Group',
        '$count unread message${count == 1 ? '' : 's'}',
        NotificationDetails(
          android: AndroidNotificationDetails(
            channel.id,
            channel.name,
            channelDescription: channel.description,
            importance: Importance.low,
            priority: Priority.low,
            playSound: false,
            enableVibration: false,
            number: count,
            groupKey: groupKey,
            setAsGroupSummary: true,
            groupAlertBehavior: GroupAlertBehavior.children,
            onlyAlertOnce: true,
            silent: true,
          ),
        ),
        payload: homePayload,
      );
    } catch (_) {}
  }

  /// Shade actions (Android cap: 3 visible). Locked chats and
  /// non-chat payloads get none — callers pass actions:false
  /// for locked chats so Reply cannot bypass the lock.
  static List<AndroidNotificationAction> shadeActions(String chatId) =>
      (chatId == 'saved' || chatId == homePayload)
      ? const []
      : const [
          AndroidNotificationAction(
            actionReply,
            'Reply',
            inputs: [AndroidNotificationActionInput(label: 'Reply…')],
            semanticAction: SemanticAction.reply,
          ),
          AndroidNotificationAction(
            actionMarkRead,
            'Mark read',
            semanticAction: SemanticAction.markAsRead,
          ),
          AndroidNotificationAction(
            actionMute1h,
            'Mute 1h',
            semanticAction: SemanticAction.mute,
          ),
        ];

  Future<void> showMessage({
    required String chatId,
    required String title,
    required String body,
    bool showPreview = true,
    int badgeCount = 0,
    int? whenMs,
    int chatUnread = 0,
    bool actions = true,
  }) async {
    await init();
    var text = showPreview && body.isNotEmpty ? body : 'New message';
    if (chatUnread > 1 && showPreview) {
      text = '$text  ·  $chatUnread unread';
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final alert = shouldAlert(_lastAlertAt[chatId], nowMs);
    if (alert) _lastAlertAt[chatId] = nowMs;
    final channel = _channelFor(sound && alert, vibrate && alert);
    var lines = _lines[chatId];
    if (lines == null) {
      // Fresh isolate (closed-app wake): restore grouped lines
      // persisted by the previous isolate instead of replacing
      // the group with this single line.
      lines = [];
      try {
        lines.addAll(await loadLines?.call(chatId) ?? const []);
      } catch (_) {}
      _lines[chatId] = lines;
    }
    lines.add((title, text, whenMs ?? nowMs));
    if (lines.length > 5) lines.removeRange(0, lines.length - 5);
    try {
      await saveLines?.call(chatId, List.of(lines));
    } catch (_) {}
    await _plugin.show(
      idForChat(chatId),
      title,
      text,
      NotificationDetails(
        android: AndroidNotificationDetails(
          channel.id,
          channel.name,
          channelDescription: channel.description,
          importance: Importance.high,
          priority: Priority.high,
          playSound: sound && alert,
          enableVibration: vibrate && alert,
          number: badgeCount > 0 ? badgeCount : null,
          category: AndroidNotificationCategory.message,
          visibility: NotificationVisibility.private,
          when: whenMs,
          showWhen: whenMs != null,
          groupKey: groupKey,
          groupAlertBehavior: GroupAlertBehavior.children,
          onlyAlertOnce: !alert,
          styleInformation: MessagingStyleInformation(
            const Person(name: 'You'),
            conversationTitle: title,
            groupConversation: true,
            messages: [
              for (final line in lines)
                Message(
                  line.$2,
                  DateTime.fromMillisecondsSinceEpoch(line.$3),
                  Person(name: line.$1),
                ),
            ],
          ),
          actions: actions ? shadeActions(chatId) : const [],
        ),
        iOS: DarwinNotificationDetails(
          presentAlert: true,
          presentBadge: true,
          presentSound: sound,
          badgeNumber: badgeCount,
        ),
      ),
      payload: chatId,
    );
    if (badgeCount > 0) await setBadge(badgeCount);
  }

  /// Digest summary: one notification for a burst in a chat,
  /// inbox-style lines (preview toggle honoured by caller
  /// passing generic lines when preview is off).
  Future<void> showDigest({
    required String chatId,
    required String title,
    required List<String> lines,
    int badgeCount = 0,
    bool actions = true,
  }) async {
    await init();
    final count = lines.length;
    await _plugin.show(
      idForChat(chatId),
      title,
      '$count new messages',
      NotificationDetails(
        android: AndroidNotificationDetails(
          channelIdFor(sound: sound, vibrate: vibrate),
          'Messages',
          channelDescription: 'New chat messages',
          importance: Importance.high,
          priority: Priority.high,
          playSound: sound,
          enableVibration: vibrate,
          number: badgeCount > 0 ? badgeCount : null,
          category: AndroidNotificationCategory.message,
          visibility: NotificationVisibility.private,
          groupKey: groupKey,
          groupAlertBehavior: GroupAlertBehavior.children,
          actions: actions ? shadeActions(chatId) : const [],
          styleInformation: InboxStyleInformation(
            lines.take(6).toList(),
            contentTitle: title,
            summaryText: '$count new messages',
          ),
        ),
        iOS: DarwinNotificationDetails(
          presentAlert: true,
          presentBadge: true,
          presentSound: sound,
          badgeNumber: badgeCount,
          threadIdentifier: chatId,
        ),
      ),
      payload: chatId,
    );
  }

  Future<void> cancelForChat(String chatId) async {
    _lines.remove(chatId);
    _lastAlertAt.remove(chatId);
    try {
      await saveLines?.call(chatId, const []);
    } catch (_) {}
    try {
      await init();
      await _plugin.cancel(idForChat(chatId));
    } catch (_) {
      // Plugin unavailable in this isolate: the DB state
      // (read/muted) is already correct; alert clears on open.
    }
  }
}

abstract interface class PushService {
  Future<void> register();
  String get transportName;
}

class LocalOnlyPush implements PushService {
  @override
  Future<void> register() async {}
  @override
  String get transportName =>
      'Local only — closed-app push needs the Firebase project (not created yet)';
}
