import 'dart:async';

import 'package:flutter/material.dart';

import 'app/app.dart';
import 'app/app_state.dart';
import 'data/api_client.dart';
import 'data/database.dart';
import 'data/identity_service.dart';
import 'data/notification_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final db = await AppDatabase.open();
  final notifications = NotificationService();
  // Do not block first frame on plugin init (launch speed).
  unawaited(notifications.init());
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
