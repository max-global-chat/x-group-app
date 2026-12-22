import 'dart:async';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';

import 'app/app.dart';
import 'app/app_state.dart';
import 'data/api_client.dart';
import 'data/database.dart';
import 'data/fcm_service.dart';
import 'data/identity_service.dart';
import 'data/notification_service.dart';
import 'data/wake_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Register the background wake handler FIRST, before any
  // await that could delay it: the plugin persists this
  // callback so a killed app can still be woken. tryInit
  // re-registers (idempotent) once identity/sync exist.
  try {
    FirebaseMessaging.onBackgroundMessage(fcmBackgroundHandler);
  } catch (_) {}
  final AppDatabase db;
  try {
    db = await AppDatabase.open();
  } catch (_) {
    // Storage failure (corrupt/full/unavailable DB) must never
    // be a black screen or a crash loop with no way out: show
    // a plain error with Retry. Nothing is deleted or reset —
    // retrying (or freeing space and reopening) is the fix.
    runApp(StartupErrorApp(onRetry: () => unawaited(main())));
    return;
  }
  final notifications = NotificationService()
    ..backgroundActionHandler = notificationActionBackgroundHandler;
  // Do not block first frame on plugin init (launch speed),
  // and a notification-plugin failure must never take the app
  // down with an unhandled async error: chat still works,
  // alerts simply stay off until a later launch succeeds.
  unawaited(() async {
    try {
      await notifications.init();
    } catch (_) {}
  }());
  final state = AppState(
    db: db,
    api: ApiClient(),
    identity: IdentityService(),
    notifications: notifications,
  );
  // First frame (splash with exact logo) immediately; bootstrap
  // completes behind it and the root swaps in when ready.
  runApp(XGroupApp(state: state));
  unawaited(state.bootstrap());
}

/// Shown only when the on-device database cannot be opened.
/// Deliberately standalone (no AppState/theme dependencies —
/// those need the DB) with a working Retry.
class StartupErrorApp extends StatelessWidget {
  const StartupErrorApp({super.key, required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: SafeArea(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Image.asset(
                    'assets/logo.png',
                    width: 96,
                    height: 96,
                    errorBuilder: (_, _, _) =>
                        const Icon(Icons.chat_bubble_outline, size: 96),
                  ),
                  const SizedBox(height: 24),
                  const Text(
                    'X Group could not open its storage on this phone.',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'Your chats and identity were not changed. '
                    'Free up some space if storage is full, then try again.',
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 24),
                  FilledButton(
                    onPressed: onRetry,
                    child: const Text('Try again'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
