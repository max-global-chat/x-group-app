import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Local notifications + the seam FCM plugs into. FCM-READY, NOT
/// FCM-LIVE: no Firebase project yet (needs owner's Google
/// account). Until then notifications fire while the process is
/// alive; a fully closed app cannot be woken — diagnostics say
/// so honestly. Later: wake-up push -> fetch -> decrypt -> show.
class NotificationService {
  NotificationService([FlutterLocalNotificationsPlugin? plugin])
    : _plugin = plugin ?? FlutterLocalNotificationsPlugin();
  final FlutterLocalNotificationsPlugin _plugin;
  void Function(String chatId)? onTapChat;
  bool sound = true;
  bool vibrate = true;
  bool _ready = false;
  String? _launchChatId;
  static const channelId = 'messages_v2';
  static const _channel = AndroidNotificationChannel(
    channelId,
    'Messages',
    description: 'New X Group messages',
    importance: Importance.high,
    playSound: true,
    enableVibration: true,
    showBadge: true,
  );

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
        if (p != null && p.isNotEmpty) onTapChat?.call(p);
      },
    );
    await _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.createNotificationChannel(_channel);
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
  /// channel showBadge (Android launcher variance applies).
  /// app_badge_plus was removed: its Gradle script breaks on the
  /// current toolchain (CI-proven), and a badge plugin must never
  /// block the build.
  Future<void> setBadge(int count) async {}

  Future<void> showMessage({
    required String chatId,
    required String title,
    required String body,
    bool showPreview = true,
    int badgeCount = 0,
  }) async {
    await init();
    await _plugin.show(
      chatId.hashCode & 0x7fffffff,
      title,
      showPreview ? body : 'New message',
      NotificationDetails(
        android: AndroidNotificationDetails(
          _channel.id,
          _channel.name,
          channelDescription: _channel.description,
          importance: Importance.high,
          priority: Priority.high,
          playSound: sound,
          enableVibration: vibrate,
          number: badgeCount > 0 ? badgeCount : null,
          category: AndroidNotificationCategory.message,
          visibility: NotificationVisibility.private,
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
      chatId.hashCode & 0x7fffffff,
      title,
      '$count new messages',
      NotificationDetails(
        android: AndroidNotificationDetails(
          _channel.id,
          _channel.name,
          channelDescription: _channel.description,
          importance: Importance.high,
          priority: Priority.high,
          playSound: sound,
          enableVibration: vibrate,
          number: badgeCount > 0 ? badgeCount : null,
          category: AndroidNotificationCategory.message,
          visibility: NotificationVisibility.private,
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
    await init();
    await _plugin.cancel(chatId.hashCode & 0x7fffffff);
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
