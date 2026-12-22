import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/auth/auth_models.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/transport/envelope.dart';
import 'package:x_group_app/features/settings/settings_screen.dart';

class _FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
  @override
  Future<void> cancelForChat(String chatId) async {}
}

Future<AppState> _state() async {
  FlutterSecureStorage.setMockInitialValues({});
  final db = await AppDatabase.open(
    path: inMemoryDatabasePath,
    singleInstance: false,
  );
  final identity = IdentityService();
  await identity.ensureIdentity();
  final state = AppState(
    db: db,
    api: ApiClient(client: MockClient((_) async => http.Response('{}', 404))),
    identity: identity,
    notifications: _FakeNotifications(),
    enableSync: false,
  );
  await state.bootstrap();
  return state;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('envelope carries sender name + @username onto message', () {
    final inbound = Envelope.parseObject(
      {
        'id': 'm1',
        'type': 'text',
        'text': 'hello',
        'name': 'Aniket',
        'username': 'aniket1',
        'fromId': 'dev1',
        'ts': 1700000000000,
      },
      room: 'gc-abcdefghij',
      myPubkey: 'a' * 64,
      myDeviceId: 'me',
      authorPubkey: 'b' * 64,
    );
    expect(inbound, isNotNull);
    expect(inbound!.message.sender, 'Aniket');
    expect(inbound.message.senderUsername, 'aniket1');
    final round = Message.fromMap(inbound.message.toMap());
    expect(round.senderUsername, 'aniket1');
  });

  test('logout state returns to welcome, chats kept', () async {
    final state = await _state();
    await state.markIdentitySetupDone();
    expect(state.needsIdentitySetup, isFalse);
    // Legacy flag alone (update artefact) never logs out.
    state.signedOut = true;
    expect(state.needsIdentitySetup, isFalse);
    // Explicit Logout tap does return to Welcome.
    state.signedOutExplicit = true;
    expect(state.needsIdentitySetup, isTrue);
    await state.markIdentitySetupDone();
    expect(state.signedOut, isFalse);
    expect(state.needsIdentitySetup, isFalse);
  });

  test('unknown endpoint never shown to user', () {
    final m = FriendlyAuthErrors.message(
      'not_found',
      serverMessage: 'unknown endpoint',
    );
    expect(m, isNot(contains('unknown endpoint')));
    expect(m, contains('temporarily unavailable'));
    expect(
      FriendlyAuthErrors.message(null, serverMessage: 'unknown endpoint'),
      isNot(contains('unknown endpoint')),
    );
  });

  test('server api keeps auth hook wired', () {
    final src = File('server/tools-server-api/api.php').readAsStringSync();
    expect(src, contains("require_once __DIR__ . '/auth.php'"));
    expect(src, contains('xg_auth2_handle(\$method, \$parts)'));
    expect(src, contains('xg_auth2_cron()'));
  });

  test('permissions gate is after welcome in root', () {
    final src = File('lib/app/app.dart').readAsStringSync();
    expect(
      src.indexOf('WelcomeScreen('),
      lessThan(src.indexOf('PermissionFlowScreen(')),
    );
  });

  test('notification flush re-checks unread (no re-notify seen)', () {
    final src = File(
      'lib/data/transport/sync_engine.dart',
    ).readAsStringSync();
    expect(src, contains('fresh.unread == 0'));
    // Durable key-exchange pull + delayed heal re-ask.
    expect(src, contains("chan == 'keydist'"));
    expect(src, contains('First-contact race'));
  });

  testWidgets('settings: no recovery UI, Logout at bottom', (tester) async {
    late AppState state;
    await tester.runAsync(() async => state = await _state());
    state.accountUsername = 'iam_x';
    await tester.pumpWidget(MaterialApp(home: SettingsScreen(state: state)));
    await tester.pump();
    expect(find.textContaining('Account & recovery'), findsNothing);
    expect(find.textContaining('recovery code'), findsNothing);
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings-logout')),
      400,
    );
    await tester.pump();
    expect(find.text('Logout'), findsOneWidget);
    await tester.tap(find.byKey(const Key('settings-logout')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('logout-confirm')), findsOneWidget);
  });
}
