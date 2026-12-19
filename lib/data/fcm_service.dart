import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';

import 'api_client.dart';
import 'notification_service.dart';

/// Firebase Cloud Messaging scaffold — ready for google-services.json.
///
/// Design (wake-up only, Signal/WhatsApp model):
/// - Server sends a DATA-ONLY message {room, badge} — never
///   message text, never sender preview. FCM/Google see no content.
/// - On wake, the app pulls ciphertext from our server, decrypts
///   on-device (SyncEngine), and posts the local notification with
///   preview (recipient toggle) + badge — same path as live sync.
/// - Without google-services.json (no Firebase project yet),
///   [tryInit] fails soft: build and app run normally, local
///   notifications only, diagnostics say so honestly.
/// Setup steps: docs/FCM.md.
@pragma('vm:entry-point')
Future<void> fcmBackgroundHandler(RemoteMessage message) async {
  // Background isolate: no SyncEngine/crypto here yet, so show a
  // content-free wake notification; tapping opens the exact chat
  // and the foreground sync decrypts + previews. Never display
  // anything from the FCM payload beyond the room id.
  try {
    await Firebase.initializeApp();
  } catch (_) {}
  final room = message.data['room'];
  final badge = int.tryParse(message.data['badge']?.toString() ?? '') ?? 0;
  final notifications = NotificationService();
  await notifications.showMessage(
    chatId: room is String && room.isNotEmpty ? room : 'home',
    title: 'X Group',
    body: 'New message',
    showPreview: false,
    badgeCount: badge,
  );
}

class FcmPushService implements PushService {
  FcmPushService({
    required this.api,
    required this.deviceId,
    required this.onWake,
  });

  final ApiClient api;
  final String Function() deviceId;

  /// Wake callback: pull + decrypt + notify via SyncEngine.
  final Future<void> Function(String? room) onWake;

  bool _configured = false;
  String? token;

  bool get configured => _configured;

  @override
  String get transportName => _configured
      ? 'Firebase wake-up push (content-free; decrypts on this phone)'
      : 'Local only — add google-services.json (Firebase project) '
            'for closed-app push; see docs/FCM.md';

  /// Returns true when Firebase config is present and push is live.
  Future<bool> tryInit() async {
    try {
      await Firebase.initializeApp();
    } catch (e) {
      // No google-services.json / GoogleService-Info.plist yet.
      debugPrint('FCM not configured: $e');
      _configured = false;
      return false;
    }
    _configured = true;
    FirebaseMessaging.onBackgroundMessage(fcmBackgroundHandler);
    final messaging = FirebaseMessaging.instance;
    // Permission is asked once in the first-open flow; here we
    // only read status so FCM never double-prompts.
    await messaging.setForegroundNotificationPresentationOptions(
      alert: false,
      badge: false,
      sound: false,
    );
    FirebaseMessaging.onMessage.listen((message) {
      // Foreground: decrypt-on-device path, no FCM-displayed text.
      unawaited(onWake(message.data['room'] as String?));
    });
    FirebaseMessaging.onMessageOpenedApp.listen((message) {
      unawaited(onWake(message.data['room'] as String?));
    });
    // Modern registration API (firebase_messaging 17):
    // register() + onRegistered stream (fires on refresh too).
    messaging.onRegistered.listen((fresh) {
      token = fresh;
      unawaited(api.registerPushToken(fresh, deviceId()));
    });
    await messaging.register();
    return true;
  }

  @override
  Future<void> register() async {
    if (!_configured) await tryInit();
  }
}
