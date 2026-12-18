import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Local notifications + the seam FCM plugs into.
///
/// FCM-READY, NOT FCM-LIVE: there is no Firebase project yet (needs the
/// user's Google account). When it exists: add firebase_core +
/// firebase_messaging, register the device token with the backend, and
/// on a wake-up push fetch ciphertext, decrypt, then call
/// [showMessage] — no plaintext ever transits FCM (mastery brief §6).
/// Until then this service proves permission, channel, preview and
/// tap-routing on-device.
class NotificationService {
  NotificationService([FlutterLocalNotificationsPlugin? plugin])
    : _plugin = plugin ?? FlutterLocalNotificationsPlugin();

  final FlutterLocalNotificationsPlugin _plugin;
  void Function(String chatId)? onTapChat;
  bool _ready = false;

  static const _channel = AndroidNotificationChannel(
    'messages',
    'Messages',
    description: 'New X Group messages',
    importance: Importance.high,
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
      onDidReceiveNotificationResponse: (response) {
        final payload = response.payload;
        if (payload != null && payload.isNotEmpty) onTapChat?.call(payload);
      },
    );
    await _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.createNotificationChannel(_channel);
    _ready = true;
  }

  /// Device-level permission: ask once via the system prompt (Android 13+).
  Future<bool> requestPermission() async {
    await init();
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    final granted = await android?.requestNotificationsPermission();
    return granted ?? true;
  }

  Future<void> showMessage({
    required String chatId,
    required String title,
    required String body,
    bool showPreview = true,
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
        ),
        iOS: const DarwinNotificationDetails(),
      ),
      payload: chatId,
    );
  }
}

/// Push transport seam. [LocalOnlyPush] is today's reality;
/// FcmPush implements the same interface once Firebase exists.
abstract interface class PushService {
  Future<void> register();
  String get transportName;
}

class LocalOnlyPush implements PushService {
  @override
  Future<void> register() async {}
  @override
  String get transportName => 'local-only (FCM pending Firebase project)';
}
