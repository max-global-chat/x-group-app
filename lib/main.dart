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
  await notifications.init();
  final state = AppState(
    db: db,
    api: ApiClient(),
    identity: IdentityService(),
    notifications: notifications,
  );
  await state.bootstrap();
  runApp(XGroupApp(state: state));
}
