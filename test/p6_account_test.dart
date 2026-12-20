import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/account/account_prefs.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/auth/session_store.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/features/account/account_hub_screen.dart';

class FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
  @override
  Future<void> cancelForChat(String chatId) async {}
}

ApiClient apiReturning(int status, [Map<String, dynamic> body = const {}]) =>
    ApiClient(
      client: MockClient((_) async => http.Response(jsonEncode(body), status)),
    );

Future<AppState> makeState(ApiClient api) async {
  FlutterSecureStorage.setMockInitialValues({});
  final db = await AppDatabase.open(
    path: inMemoryDatabasePath,
    singleInstance: false,
  );
  final identity = IdentityService();
  await identity.ensureIdentity();
  final state = AppState(
    db: db,
    api: api,
    identity: identity,
    notifications: FakeNotifications(),
    enableSync: false,
  );
  await state.bootstrap();
  return state;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('account prefs + business/creator kind', () {
    test('defaults: security + scam alerts on, personal', () {
      const prefs = AccountPrefs();
      expect(prefs.securityNotifications, isTrue);
      expect(prefs.scamAlerts, isTrue);
      expect(prefs.kind, AccountKind.personal);
    });

    test('business/creator are mutually exclusive, off = personal', () {
      var prefs = const AccountPrefs().toggleKind(AccountKind.business, true);
      expect(prefs.kind, AccountKind.business);
      prefs = prefs.toggleKind(AccountKind.creator, true);
      expect(prefs.kind, AccountKind.creator);
      prefs = prefs.toggleKind(AccountKind.business, false);
      expect(prefs.kind, AccountKind.creator); // not the active one
      prefs = prefs.toggleKind(AccountKind.creator, false);
      expect(prefs.kind, AccountKind.personal);
    });

    test('encode/decode round-trips, garbage falls back to defaults', () {
      const prefs = AccountPrefs(
        securityNotifications: false,
        kind: AccountKind.business,
        serverSyncPending: true,
      );
      final back = AccountPrefs.decode(prefs.encode());
      expect(back.securityNotifications, isFalse);
      expect(back.scamAlerts, isTrue);
      expect(back.kind, AccountKind.business);
      expect(back.serverSyncPending, isTrue);
      expect(AccountPrefs.decode('not json').kind, AccountKind.personal);
      expect(AccountPrefs.decode(null).scamAlerts, isTrue);
    });

    test('server 404 keeps local value, flags sync pending', () async {
      final store = <String, String?>{};
      final prefsStore = AccountPrefsStore(
        get: (k) async => store[k],
        set: (k, v) async => store[k] = v,
      );
      final stored = await prefsStore.saveAndSync(
        const AccountPrefs(kind: AccountKind.creator),
        api: apiReturning(404),
        signedIn: true,
      );
      expect(stored.kind, AccountKind.creator);
      expect(stored.serverSyncPending, isTrue);
      expect((await prefsStore.load()).kind, AccountKind.creator);
    });

    test('server ok clears pending; signed-out is local-only', () async {
      final store = <String, String?>{};
      final prefsStore = AccountPrefsStore(
        get: (k) async => store[k],
        set: (k, v) async => store[k] = v,
      );
      final synced = await prefsStore.saveAndSync(
        const AccountPrefs(serverSyncPending: true),
        api: apiReturning(200, {'ok': true}),
        signedIn: true,
      );
      expect(synced.serverSyncPending, isFalse);
      final local = await prefsStore.saveAndSync(
        const AccountPrefs(scamAlerts: false),
        api: apiReturning(500),
        signedIn: false,
      );
      expect(local.scamAlerts, isFalse);
      expect(local.serverSyncPending, isFalse);
    });
  });

  group('passkey capability is honest', () {
    test('capable phone + no server = serverPending, cannot enrol', () {
      final cap = PasskeyCapability.fromPlatform({
        'platform': 'android',
        'osVersion': '15',
        'credentialManager': true,
        'secureLock': true,
      }, serverReady: false);
      expect(cap.state, PasskeyState.serverPending);
      expect(cap.canEnrol, isFalse);
      expect(cap.detail, contains('not switched on yet'));
      expect(cap.detail, contains('no SMS'));
    });

    test('old OS or no secure lock = unsupported', () {
      for (final raw in [
        {'platform': 'android', 'credentialManager': false, 'secureLock': true},
        {'platform': 'android', 'credentialManager': true, 'secureLock': false},
      ]) {
        final cap = PasskeyCapability.fromPlatform(raw, serverReady: true);
        expect(cap.state, PasskeyState.unsupported);
        expect(cap.canEnrol, isFalse);
      }
    });

    test('missing channel = unknown, never ready', () {
      final cap = PasskeyCapability.fromPlatform(null, serverReady: true);
      expect(cap.state, PasskeyState.unknown);
      expect(cap.canEnrol, isFalse);
    });

    test('probe: server list alone does not unlock enrolment', () async {
      final probe = PasskeyProbe(
        api: apiReturning(200, {'ok': true, 'passkeys': []}),
      );
      // No platform channel in tests -> unknown, and signed-in
      // server reply without enrolmentEnabled stays not-ready.
      final cap = await probe.probe(signedIn: true);
      expect(cap.canEnrol, isFalse);
    });
  });

  group('linked devices', () {
    AuthSession s(int id, {bool current = false, int seen = 0}) => AuthSession(
      id: id,
      deviceLabel: 'Device $id',
      platform: 'android',
      createdAt: null,
      lastSeenAt: DateTime.fromMillisecondsSinceEpoch(seen),
      current: current,
    );

    test('current first, then most recently active', () {
      final sorted = LinkedDevices.sorted([
        s(1, seen: 100),
        s(2, current: true, seen: 1),
        s(3, seen: 300),
      ]);
      expect(sorted.map((e) => e.id), [2, 3, 1]);
      final devices = LinkedDevices(
        state: LinkedDevicesState.ready,
        sessions: sorted,
      );
      expect(devices.others.map((e) => e.id), [3, 1]);
      expect(devices.hasOthers, isTrue);
    });

    test('404 = server pending with no invented list', () {
      final devices = LinkedDevices.fromError(
        ApiException('nope', statusCode: 404),
      );
      expect(devices.state, LinkedDevicesState.serverPending);
      expect(devices.sessions, isEmpty);
      expect(devices.message, contains('cannot be signed out'));
      expect(devices.message, contains('changing your password'));
    });

    test('401 = signed out, other errors stay errors', () {
      expect(
        LinkedDevices.fromError(ApiException('x', statusCode: 401)).state,
        LinkedDevicesState.signedOut,
      );
      expect(
        LinkedDevices.fromError(ApiException('boom', statusCode: 500)).state,
        LinkedDevicesState.error,
      );
    });
  });

  group('username reserve + identifier change', () {
    test('pending is never claimed as reserved', () {
      expect(
        usernameReserveState(status: 'pending', effectiveUsername: 'sahil'),
        UsernameReserveState.pending,
      );
      expect(
        usernameReserveState(status: 'saved', effectiveUsername: 'sahil'),
        UsernameReserveState.reserved,
      );
      expect(
        usernameReserveState(status: 'taken', effectiveUsername: 'sahil'),
        UsernameReserveState.taken,
      );
      expect(
        usernameReserveState(status: 'none', effectiveUsername: null),
        UsernameReserveState.none,
      );
      expect(
        usernameReserveState(status: 'saved', effectiveUsername: 'admin'),
        UsernameReserveState.invalid,
      );
    });

    test('identifier parse: username vs email, no phone path', () {
      final user = IdentifierChange.parse('@Sahil_1');
      expect(user.kind, IdentifierKind.username);
      expect(user.value, 'sahil_1');
      expect(user.valid, isTrue);
      expect(user.warning, contains('alias for 30'));
      final email = IdentifierChange.parse('A@Example.com');
      expect(email.kind, IdentifierKind.email);
      expect(email.value, 'a@example.com');
      expect(email.warning, contains('No phone number'));
      expect(IdentifierChange.parse('ab').valid, isFalse);
      expect(IdentifierChange.parse('a@b').valid, isFalse);
      expect(IdentifierChange.parse('admin').error, contains('reserved'));
    });
  });

  group('scam alerts', () {
    const policy = ScamAlertPolicy(enabled: true);

    test('code/money/link/identity warnings', () {
      expect(
        policy.warnings(
          firstContact: false,
          identityChanged: false,
          body: 'please send me the verification code',
        ),
        [contains('Never share')],
      );
      expect(
        policy.warnings(
          firstContact: false,
          identityChanged: false,
          body: 'urgent payment, send money now',
        ),
        [contains('common scam')],
      );
      expect(
        policy.warnings(
          firstContact: true,
          identityChanged: false,
          body: 'hi https://example.com/win',
        ),
        [contains('contains a link')],
      );
      expect(
        policy.warnings(
          firstContact: false,
          identityChanged: true,
          body: 'hello',
        ),
        [contains('security key changed')],
      );
      expect(
        policy.warnings(
          firstContact: false,
          identityChanged: false,
          body: 'see you at 5',
        ),
        isEmpty,
      );
    });

    test('off means off', () {
      const off = ScamAlertPolicy(enabled: false);
      expect(
        off.warnings(
          firstContact: true,
          identityChanged: true,
          body: 'send the otp https://x.example',
        ),
        isEmpty,
      );
    });
  });

  group('account info export', () {
    test('contains profile/account/chats, never secrets', () {
      final info = AccountInfoExport.build(
        generatedAt: DateTime.utc(2026, 12, 21),
        displayName: 'Sahil',
        username: 'sahil1',
        code: 'S0EF',
        accountUsername: 'sahil1',
        accountEmail: 'a@example.com',
        emailVerified: true,
        hasPassword: true,
        hasRecoveryCode: true,
        prefs: const AccountPrefs(kind: AccountKind.business),
        chats: [(title: 'Family', kind: 'group', unread: 2, muted: false)],
        twoStepEnabled: true,
        appLockEnabled: false,
      );
      final text = AccountInfoExport.encode(info);
      expect(text, contains('Family'));
      expect(text, contains('business'));
      for (final banned in [
        '"password":',
        '"token"',
        '"recoverycode":',
        'privateKey',
        '"bundle":',
      ]) {
        expect(text.toLowerCase(), isNot(contains(banned.toLowerCase())));
      }
      expect(
        AccountInfoExport.fileName(DateTime.utc(2026, 12, 21)),
        'x-group-account-info-20261221.json',
      );
    });

    test('redact strips secret keys at any depth', () {
      final out =
          AccountInfoExport.redact({
                'keep': 1,
                'refresh_token': 'x',
                'nested': [
                  {'password': 'y', 'ok': true},
                ],
              })
              as Map<String, dynamic>;
      expect(out, {
        'keep': 1,
        'nested': [
          {'ok': true},
        ],
      });
    });

    test('server info request: pending/signed-out/accepted honest', () async {
      final pending = await requestServerAccountInfo(
        apiReturning(404),
        signedIn: true,
      );
      expect(pending.state, InfoRequestState.serverPending);
      expect(pending.message, contains('Nothing was requested'));
      final signedOut = await requestServerAccountInfo(
        apiReturning(200),
        signedIn: false,
      );
      expect(signedOut.state, InfoRequestState.signedOut);
      final accepted = await requestServerAccountInfo(
        apiReturning(200, {'ok': true}),
        signedIn: true,
      );
      expect(accepted.state, InfoRequestState.accepted);
    });
  });

  testWidgets('hub signed-out: QR reserve, devices, passkeys, toggles', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 5200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late AppState state;
    await tester.runAsync(() async {
      state = await makeState(apiReturning(404));
    });
    state.profile = const Profile(
      displayName: 'Sahil',
      username: 'sahil1',
      code: 'S0EF',
    );
    state.usernameStatus = 'saved';
    await tester.pumpWidget(MaterialApp(home: AccountHubScreen(state: state)));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('Account'), findsWidgets);
    expect(find.textContaining('Reserved for you'), findsWidgets);
    // Profile QR card present even without an account.
    expect(find.byKey(const Key('handle-card')), findsOneWidget);
    expect(find.textContaining('x-group.is-a.dev/u/sahil1'), findsWidgets);

    expect(find.text('Not signed in'), findsOneWidget);
    expect(find.text('Log out all other devices'), findsOneWidget);

    // No platform channel in tests: honest unknown, no enrol.
    expect(find.textContaining('unknown'), findsWidgets);
    expect(find.text('Add passkey'), findsNothing);
    expect(find.text('Two-step verification'), findsOneWidget);

    expect(find.text('Security notifications'), findsOneWidget);
    expect(find.text('Scam alerts'), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.ancestor(
          of: find.text('Business profile'),
          matching: find.byType(SwitchListTile),
        ),
        matching: find.byType(Switch),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    expect(state.accountPrefs.kind, AccountKind.business);
    // Persisted on-device.
    String? stored;
    await tester.runAsync(() async {
      stored = await state.db.setting(AccountPrefsStore.key);
    });
    expect(AccountPrefs.decode(stored).kind, AccountKind.business);

    expect(find.text('Export info from this phone'), findsOneWidget);
  });
}
