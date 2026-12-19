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
  static const actionMute = 'mute';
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
        payload: 'saved',
      );
    } catch (_) {}
  }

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
    final lines = _lines.putIfAbsent(chatId, () => []);
    lines.add((title, text, whenMs ?? nowMs));
    if (lines.length > 5) lines.removeRange(0, lines.length - 5);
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
          actions: actions && chatId != 'saved'
              ? const [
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
                    actionMute,
                    'Mute',
                    semanticAction: SemanticAction.mute,
                  ),
                ]
              : const [],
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
          actions: chatId != 'saved'
              ? const [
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
                    actionMute,
                    'Mute',
                    semanticAction: SemanticAction.mute,
                  ),
                ]
              : const [],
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
