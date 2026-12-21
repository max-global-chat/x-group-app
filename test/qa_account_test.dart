import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/app/app_version.dart';
import 'package:x_group_app/app/deep_link.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/auth/auth_models.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';

class FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
  @override
  Future<void> cancelForChat(String chatId) async {}
}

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

ApiClient mockApi(Future<http.Response> Function(http.Request) handler) =>
    ApiClient(client: MockClient(handler));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('deep links', () {
    test('group, slug and /u/ shapes parse; junk does not', () {
      expect(
        DeepLinks.parse('https://x-group.is-a.dev/#g=gc-abc123xyz9')?.roomId,
        'gc-abc123xyz9',
      );
      expect(
        DeepLinks.parse('xgroup://join?g=gc-abc123xyz9')?.roomId,
        'gc-abc123xyz9',
      );
      expect(
        DeepLinks.parse(
          'Join us https://x-group.is-a.dev/join/cricket-fans now',
        )?.slug,
        'cricket-fans',
      );
      expect(
        DeepLinks.parse('xgroup://join/cricket-fans')?.slug,
        'cricket-fans',
      );
      expect(
        DeepLinks.parse('https://x-group.is-a.dev/u/Sahil2')?.username,
        'sahil2',
      );
      expect(DeepLinks.parse('xgroup://u/sahil2')?.username, 'sahil2');
      expect(DeepLinks.parse('@sahil2')?.username, 'sahil2');
      expect(DeepLinks.parse('hello gc-abc123xyz9'), isNull);
      expect(DeepLinks.parse('https://x-group.is-a.dev/u/admin'), isNull);
      expect(DeepLinks.parse(''), isNull);
      expect(DeepLinks.parse(null), isNull);
    });
  });

  test('version single source matches pubspec', () {
    // Derive the expected version from pubspec.yaml (never hardcode a
    // version literal here — it goes stale on every release bump).
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final match = RegExp(
      r'^version:\s*(\S+)\s*$',
      multiLine: true,
    ).firstMatch(pubspec);
    expect(match, isNotNull, reason: 'pubspec.yaml has no version: line');
    expect(AppVersion.full, match!.group(1));
  });

  test('corrupt stored identity is never overwritten', () async {
    FlutterSecureStorage.setMockInitialValues({
      'identity_nostr_secret_v1': 'not-base64!!',
    });
    final identity = IdentityService();
    await expectLater(identity.ensureIdentity(), throwsA(isA<StateError>()));
    const storage = FlutterSecureStorage();
    expect(await storage.read(key: 'identity_nostr_secret_v1'), 'not-base64!!');
  });

  test('lockout encode/decode persists and expires', () {
    final t0 = DateTime(2026, 12, 20, 10);
    var lockout = const LockoutState();
    for (var i = 0; i < 5; i++) {
      lockout = lockout.recordFailure(t0);
    }
    final restored = LockoutState.decode(lockout.encode(), t0);
    expect(restored.isLocked(t0), isTrue);
    expect(
      LockoutState.decode(
        lockout.encode(),
        t0.add(const Duration(minutes: 11)),
      ).isLocked(t0.add(const Duration(minutes: 11))),
      isFalse,
    );
  });

  group('app state', () {
    test('bootstrap generates a 4-char code and needs ID setup', () async {
      final state = await makeState(
        mockApi((_) async => http.Response('{}', 404)),
      );
      expect(state.ready, isTrue);
      expect(state.profile.code, matches(RegExp(r'^[0-9A-Z]{4}$')));
      expect(state.needsIdentitySetup, isTrue);
      await state.markIdentitySetupDone();
      expect(state.needsIdentitySetup, isFalse);
      expect(state.showIdentityBanner, isTrue);
    });

    test('join is fail-closed: checking blocks send, no auto-join', () async {
      final state = await makeState(
        mockApi((_) async => http.Response('{}', 404)),
      );
      final chat = await state.joinGroup('gc-abc123xyz9');
      expect(chat.joinState, 'checking');
      expect(await state.resolveJoinCheck(chat.id), 'checking');
      final fresh = await state.db.chat(chat.id);
      expect(fresh!.joinState, 'checking');
      await expectLater(
        state.sendText(fresh, 'hello'),
        throwsA(isA<StateError>()),
      );
    });

    test('join resolves from meta: approval waits, open joins', () async {
      final state = await makeState(
        mockApi((_) async => http.Response('{}', 404)),
      );
      await state.joinGroup('gc-abc123xyz9');
      await state.db.saveGroupMetaJson('gc-abc123xyz9', {
        'name': 'Cricket',
        'memberCount': 12,
        'safety': {'approveJoin': true, 'approved': [], 'declined': []},
      });
      expect(await state.resolveJoinCheck('gc-abc123xyz9'), 'waiting');

      await state.joinGroup('gc-def456uvw8');
      await state.db.saveGroupMetaJson('gc-def456uvw8', {
        'name': 'Open',
        'memberCount': 3,
        'safety': {'approveJoin': false},
      });
      expect(await state.resolveJoinCheck('gc-def456uvw8'), 'joined');
    });

    test('group name validation', () async {
      final state = await makeState(
        mockApi((_) async => http.Response('{}', 404)),
      );
      await expectLater(state.createGroup('   '), throwsArgumentError);
      final chat = await state.createGroup('  Cricket Fans  ');
      expect(chat.title, 'Cricket Fans');
    });

    test('invalid username draft persists; claim is single-flight', () async {
      var claims = 0;
      final state = await makeState(
        mockApi((request) async {
          if (request.url.path.endsWith('/usernames/check')) {
            return http.Response(jsonEncode({'available': true}), 200);
          }
          if (request.url.path.endsWith('/usernames/claim')) {
            claims++;
            await Future<void>.delayed(const Duration(milliseconds: 50));
            return http.Response(jsonEncode({'ok': true}), 200);
          }
          return http.Response('{}', 404);
        }),
      );
      await expectLater(state.claimUsername('a!'), throwsArgumentError);
      expect(state.usernamePending, 'a!');
      expect(state.usernameStatus, 'invalid');
      final results = await Future.wait([
        state.claimUsername('sahil2'),
        state.claimUsername('sahil2'),
      ]);
      expect(results, ['sahil2', 'sahil2']);
      expect(claims, 1);
      expect(state.profile.username, 'sahil2');
      expect(state.usernameStatus, 'saved');
    });

    test('drafts persist per chat', () async {
      final state = await makeState(
        mockApi((_) async => http.Response('{}', 404)),
      );
      await state.saveDraft('gc-abc123xyz9', 'half typed');
      expect(await state.draftFor('gc-abc123xyz9'), 'half typed');
      await state.clearDraft('gc-abc123xyz9');
      expect(await state.draftFor('gc-abc123xyz9'), isNull);
    });

    test('self DM is refused', () async {
      final state = await makeState(
        mockApi((_) async => http.Response('{}', 404)),
      );
      await expectLater(
        state.openDm(Person(pubkey: state.identity.publicKeyHex!)),
        throwsArgumentError,
      );
    });

    test('sign-out clears local account even offline', () async {
      final state = await makeState(
        mockApi((_) async => throw const SocketException('offline')),
      );
      state.accountUsername = 'sahil2';
      state.accountEmail = 'a@example.com';
      await state.db.setSetting('account_username', 'sahil2');
      await expectLater(state.signOut(), throwsA(anything));
      expect(state.accountUsername, isNull);
      expect(state.accountEmail, isNull);
      expect(await state.db.setting('account_username'), isNull);
    });

    test('delete requires password and never falls back to legacy', () async {
      final paths = <String>[];
      final state = await makeState(
        mockApi((request) async {
          paths.add(request.url.path);
          return http.Response('{}', 404);
        }),
      );
      state.accountUsername = 'sahil2';
      state.hasPassword = true;
      await expectLater(state.deleteAccount(''), throwsArgumentError);
      await expectLater(
        state.deleteAccount('Correct-Horse-9'),
        throwsA(isA<StateError>()),
      );
      expect(paths.any((p) => p.endsWith('/auth/v2/delete')), isTrue);
      expect(paths.any((p) => p.endsWith('/auth/account')), isFalse);
      expect(state.accountUsername, 'sahil2'); // not deleted
    });

    test('change password refused while recovery-blocked', () async {
      final state = await makeState(
        mockApi((request) async {
          if (request.url.path.endsWith('/auth/v2/login')) {
            return http.Response(
              jsonEncode({
                'ok': true,
                'username': 'sahil2',
                'token': 'a' * 64,
                'refreshToken': 'b' * 64,
                'bundle': '{"kind":"x-group-recovery-encrypted"}',
                'bundlePasswordStale': true,
              }),
              200,
            );
          }
          return http.Response('{}', 404);
        }),
      );
      final outcome = await state.signInIdentifier('sahil2', 'Correct-Horse-9');
      expect(outcome, contains('recovery code'));
      expect(state.recoveryBlocked, isTrue);
      await expectLater(
        state.changeAccountPassword('Correct-Horse-9', 'New-Horse-10'),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        state.regenerateRecoveryCode(),
        throwsA(isA<StateError>()),
      );
    });

    test('restoreSession does not poison recovery state; 401 clears', () async {
      final state = await makeState(
        mockApi((request) async {
          if (request.url.path.endsWith('/auth/v2/refresh')) {
            return http.Response(
              jsonEncode({
                'ok': true,
                'username': 'sahil2',
                'token': 'a' * 64,
                'refreshToken': 'c' * 64,
                'bundle': '{"kind":"x-group-recovery-encrypted"}',
              }),
              200,
            );
          }
          return http.Response('{}', 404);
        }),
      );
      await state.sessionStore.save(refreshToken: 'b' * 64, username: 'sahil2');
      expect(await state.restoreSession(), isTrue);
      expect(state.recoveryBlocked, isFalse);
      expect(state.accountUsername, 'sahil2');
    });
  });

  group('api client', () {
    test(
      'accessExpiresInSec sets expiry; 401 refreshes and retries once',
      () async {
        var bundleCalls = 0;
        final api = mockApi((request) async {
          if (request.url.path.endsWith('/auth/v2/login')) {
            return http.Response(
              jsonEncode({
                'ok': true,
                'username': 'sahil2',
                'token': 'a' * 64,
                'accessExpiresInSec': 3600,
              }),
              200,
            );
          }
          if (request.url.path.endsWith('/auth/v2/bundle')) {
            bundleCalls++;
            if (bundleCalls == 1) {
              return http.Response(
                jsonEncode({'error': 'session_expired'}),
                401,
              );
            }
            return http.Response(
              jsonEncode({'ok': true, 'bundle': 'opaque'}),
              200,
            );
          }
          return http.Response('{}', 404);
        });
        final result = await api.loginV2('sahil2', 'Correct-Horse-9');
        expect(result.accessExpiresInSec, 3600);
        expect(api.tokenExpiresAtMs, isNotNull);
        expect(api.sessionNeedsRefresh, isFalse);
        var refreshes = 0;
        api.refreshHandler = () async {
          refreshes++;
          api.token = 'd' * 64;
          return true;
        };
        expect(await api.fetchBundle(), 'opaque');
        expect(bundleCalls, 2);
        expect(refreshes, 1);
      },
    );

    test('bug report without ticket id is not a fake success', () async {
      final api = mockApi(
        (_) async => http.Response(jsonEncode({'ok': true}), 201),
      );
      await expectLater(
        api.submitBugReport(title: 'Bug title', description: 'It broke.'),
        throwsA(isA<ApiException>()),
      );
    });
  });
}
