import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';

class _FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
}

ApiClient _api() => ApiClient(
  client: MockClient((_) async => http.Response(jsonEncode({'ok': true}), 200)),
);

Future<AppState> _state(AppDatabase db, IdentityService identity) async {
  final state = AppState(
    db: db,
    api: _api(),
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

  test('mirror repairs a missing primary identity copy', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final first = IdentityService();
    final pub = await first.ensureIdentity();
    final storage = const FlutterSecureStorage();
    await storage.delete(key: 'identity_nostr_secret_v1');
    await storage.delete(key: 'identity_device_id_v1');
    final reopened = IdentityService();
    expect(await reopened.ensureIdentity(allowCreate: false), pub);
    expect(reopened.deviceId, first.deviceId);
    expect(await storage.read(key: 'identity_nostr_secret_v1'), isNotNull);
  });

  test('mismatched identity copies fail closed', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final a = IdentityService();
    await a.ensureIdentity();
    FlutterSecureStorage.setMockInitialValues({});
    final b = IdentityService();
    await b.ensureIdentity();
    final storage = const FlutterSecureStorage();
    final bSecret = await storage.read(key: 'identity_nostr_secret_v1');
    FlutterSecureStorage.setMockInitialValues({
      'identity_nostr_secret_v1': base64Encode(
        List<int>.generate(32, (i) => i + 1),
      ),
      'identity_nostr_secret_mirror_v1': bSecret!,
    });
    expect(
      () => IdentityService().ensureIdentity(),
      throwsA(isA<StateError>()),
    );
  });

  test('existing traces + missing key require restore, no new ID', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final db = await AppDatabase.open(
      path: inMemoryDatabasePath,
      singleInstance: false,
    );
    await db.setSetting('display_name', 'Sahil');
    await db.setSetting('username', 'sahil2');
    await db.setSetting('code', 'S0EF');
    await db.upsertChat(
      const Chat(id: 'gc-existing1', kind: ChatKind.group, title: 'Family'),
    );
    final identity = IdentityService();
    final state = await _state(db, identity);
    expect(state.identityRestoreRequired, isTrue);
    expect(state.ready, isFalse);
    expect(identity.publicKeyHex, isNull);
    expect(await identity.hasStoredIdentity(), isFalse);
  });

  test('existing upgrade preserves identity, name, username, code', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final identity = IdentityService();
    final pub = await identity.ensureIdentity();
    final db = await AppDatabase.open(
      path: inMemoryDatabasePath,
      singleInstance: false,
    );
    await db.setSetting('display_name', 'Sahil');
    await db.setSetting('username', 'sahil2');
    await db.setSetting('username_status', 'saved');
    await db.setSetting('code', 'S0EF');
    await db.setSetting('identity_setup_done', '1');
    final state = await _state(db, IdentityService());
    expect(state.ready, isTrue);
    expect(state.identity.publicKeyHex, pub);
    expect(state.profile.displayName, 'Sahil');
    expect(state.profile.username, 'sahil2');
    expect(state.profile.code, 'S0EF');
    expect(state.needsIdentitySetup, isFalse);
  });

  test('secure profile snapshot repairs blank SQLite profile', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final identity = IdentityService();
    final pub = await identity.ensureIdentity();
    await identity.writeProfileSnapshot({
      'displayName': 'Sahil',
      'username': 'sahil2',
      'usernameStatus': 'saved',
      'code': 'S0EF',
      'accountUsername': 'sahil2',
    });
    final db = await AppDatabase.open(
      path: inMemoryDatabasePath,
      singleInstance: false,
    );
    final state = await _state(db, IdentityService());
    expect(state.identity.publicKeyHex, pub);
    expect(state.profile.displayName, 'Sahil');
    expect(state.profile.username, 'sahil2');
    expect(state.profile.code, 'S0EF');
    expect(await db.setting('display_name'), 'Sahil');
    expect(await db.setting('username'), 'sahil2');
  });
}
