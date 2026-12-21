import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/account_service.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/auth/google_auth.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/features/auth/sign_in_screen.dart';

class FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
  @override
  Future<void> cancelForChat(String chatId) async {}
}

class FakeGoogleGateway implements GoogleSignInGateway {
  int calls = 0;
  @override
  bool get configured => true;
  @override
  Future<GoogleIdentity> signIn() async {
    calls++;
    return const GoogleIdentity(
      idToken: 'fake-id-token',
      email: 'sahil.khan@example.com',
      displayName: 'Sahil Khan',
    );
  }
}

Future<AppState> makeState(ApiClient api, GoogleSignInGateway gateway) async {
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
    googleGateway: gateway,
    enableSync: false,
  );
  await state.bootstrap();
  return state;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('google client config', () {
    test('web client ID compiled in by default (public value)', () {
      // Plain CI builds (no --dart-define) must offer Google
      // sign-in; the ID is public, the secret never ships.
      expect(GoogleAuthConfig.configured, isTrue);
      expect(
        GoogleAuthConfig.webClientId,
        '417257532249-gclrke1hh09vntrsde744j05q13293ee'
        '.apps.googleusercontent.com',
      );
    });
  });

  group('google username generation', () {
    test('sanitizes display name to [a-z0-9_], 3-20 chars', () {
      expect(
        GoogleUsernameGenerator.base(
          displayName: 'Sahil Khan',
          email: 'x@example.com',
        ),
        'sahil_khan',
      );
      expect(
        GoogleUsernameGenerator.base(displayName: '  José   María!! '),
        'jose_maria',
      );
      expect(GoogleUsernameGenerator.base(displayName: 'A.B-C D'), 'a_b_c_d');
      // Long names truncate to 20, never trailing underscore.
      final long = GoogleUsernameGenerator.base(
        displayName: 'Alexanderthegreatofmacedon',
      );
      expect(long.length, 20);
      expect(RegExp(r'^[a-z0-9_]{3,20}$').hasMatch(long), isTrue);
    });

    test('falls back to email local part, pads short/reserved', () {
      expect(
        GoogleUsernameGenerator.base(
          displayName: '😀😀',
          email: 'Priya.Sharma99@example.com',
        ),
        'priya_sharma99',
      );
      expect(GoogleUsernameGenerator.base(displayName: 'Al'), 'al_xg');
      expect(GoogleUsernameGenerator.base(displayName: 'Admin'), 'admin_xg');
      expect(GoogleUsernameGenerator.base(), 'xgroup_xg');
      for (final name in ['Al', 'Admin', '', '123', '___']) {
        final u = GoogleUsernameGenerator.base(displayName: name);
        expect(Usernames.validate(u), isNull, reason: '$name -> $u');
      }
    });

    test('numeric suffix candidates always fit 20 chars', () {
      final candidates = GoogleUsernameGenerator.candidates(
        displayName: 'Sahil Khan',
        count: 5,
      );
      expect(candidates, [
        'sahil_khan',
        'sahil_khan1',
        'sahil_khan2',
        'sahil_khan3',
        'sahil_khan4',
      ]);
      final long = GoogleUsernameGenerator.candidates(
        displayName: 'a' * 30,
        count: 12,
      );
      for (final u in long) {
        expect(u.length, lessThanOrEqualTo(20), reason: u);
        expect(Usernames.validate(u), isNull, reason: u);
      }
      expect(long[1].endsWith('1'), isTrue);
      expect(long[10].endsWith('10'), isTrue);
    });

    test('unique suggestions skip taken, tolerate unknown', () async {
      final taken = {'sahil_khan', 'sahil_khan1'};
      final suggestions = await GoogleUsernameGenerator.uniqueSuggestions(
        displayName: 'Sahil Khan',
        isAvailable: (u) async => !taken.contains(u),
      );
      expect(suggestions.first, 'sahil_khan2');
      expect(suggestions, hasLength(4));

      // Availability service down: plain candidate order, no hang.
      final offline = await GoogleUsernameGenerator.uniqueSuggestions(
        displayName: 'Sahil Khan',
        isAvailable: (u) async => throw StateError('offline'),
      );
      expect(offline.first, 'sahil_khan');
    });
  });

  group('google-only wrap crypto (restore simulation)', () {
    test('envelope with only a google wrap opens with the google '
        'secret and nothing else', () async {
      const secret = 'pepperhex.google-sub-123';
      final enc = await RecoveryCrypto.encryptEnvelope(
        '{"identity":"secret"}',
        googleSecret: secret,
      );
      expect(enc.passwordWrap, isNull);
      expect(enc.recoveryWrap, isNull);
      expect(enc.googleWrap, isNotNull);
      final dec = await RecoveryCrypto.decryptEnvelope(
        enc.envelope,
        secret,
        'google',
      );
      expect(dec.plainText, '{"identity":"secret"}');
      await expectLater(
        RecoveryCrypto.decryptEnvelope(enc.envelope, 'wrong', 'google'),
        throwsA(anything),
      );
      await expectLater(
        RecoveryCrypto.decryptEnvelope(enc.envelope, secret, 'password'),
        throwsA(anything),
      );
      // No wrap at all is refused, never produced.
      await expectLater(
        RecoveryCrypto.encryptEnvelope('{"x":1}'),
        throwsA(isA<StateError>()),
      );
    });

    test('re-encrypting without a password preserves password + '
        'recovery wraps (auto-backup after Google restore)', () async {
      const secret = 'pepperhex.google-sub-123';
      final code = RecoveryCrypto.generateRecoveryCode();
      final first = await RecoveryCrypto.encryptEnvelope(
        '{"v":1}',
        password: 'Correct-Horse-9',
        recoveryCode: code,
        googleSecret: secret,
      );
      // Simulate reinstall: open via google, auto-backup with no
      // password in memory.
      final opened = await RecoveryCrypto.decryptEnvelope(
        first.envelope,
        secret,
        'google',
      );
      final second = await RecoveryCrypto.encryptEnvelope(
        '{"v":2}',
        existingKey: opened.bundleKey,
        existingPasswordWrap: opened.passwordWrap,
        existingRecoveryWrap: opened.recoveryWrap,
        existingGoogleWrap: opened.googleWrap,
      );
      for (final (s, which) in [
        ('Correct-Horse-9', 'password'),
        (code, 'recovery'),
        (secret, 'google'),
      ]) {
        final dec = await RecoveryCrypto.decryptEnvelope(
          second.envelope,
          s,
          which,
        );
        expect(dec.plainText, '{"v":2}', reason: which);
      }
    });
  });

  group('google sign-in flow (fake server)', () {
    test('needsUsername prefill -> confirm -> google-wrap on by '
        'default + auto-backup; reinstall restores identity', () async {
      const googleSecret = 'pepperhex.google-sub-123';
      String? uploadedBundle;
      var bundleUploads = 0;

      Map<String, dynamic> googleAccount({String? bundle}) => {
        'ok': true,
        'username': 'sahil_khan1',
        'token': 'access-token',
        'refreshToken': 'refresh-token',
        'email': 'sahil.khan@example.com',
        'emailVerified': true,
        'hasPassword': false,
        'googleWrapEnabled': bundle != null,
        'bundle': ?bundle,
        if (bundle != null) 'googleSecret': googleSecret,
      };

      ApiClient fakeApi({required bool returning}) => ApiClient(
        client: MockClient((request) async {
          final path = request.url.path;
          final body = request.body.isEmpty
              ? <String, dynamic>{}
              : jsonDecode(request.body) as Map<String, dynamic>;
          Map<String, dynamic> out;
          if (path.endsWith('/auth/v2/google')) {
            expect(body['idToken'], 'fake-id-token');
            if (!returning && body['username'] == null) {
              out = {
                'ok': true,
                'needsUsername': true,
                'suggestedUsername': 'sahil_khan1',
                'suggestions': ['sahil_khan1', 'sahil_khan2'],
              };
            } else {
              out = googleAccount(bundle: returning ? uploadedBundle : null);
            }
          } else if (path.endsWith('/auth/v2/google-wrap/enable')) {
            out = {'ok': true, 'googleSecret': googleSecret};
          } else if (path.endsWith('/auth/v2/bundle')) {
            uploadedBundle = body['bundle'] as String;
            bundleUploads++;
            out = {'ok': true};
          } else if (path.endsWith('/auth/v2/availability')) {
            out = {
              'ok': true,
              'usernameAvailable': body['username'] != 'sahil_khan',
              'suggestions': <String>[],
            };
          } else {
            out = {'ok': true, 'available': true};
          }
          return http.Response(jsonEncode(out), 200);
        }),
      );

      // First install: picker -> needsUsername with prefill.
      final gateway = FakeGoogleGateway();
      final first = await makeState(fakeApi(returning: false), gateway);
      addTearDown(first.dispose);
      GoogleUsernameNeeded? needed;
      try {
        await first.signInWithGoogle();
      } on GoogleUsernameNeeded catch (e) {
        needed = e;
      }
      expect(needed, isNotNull);
      expect(needed!.suggestedUsername, 'sahil_khan1');
      expect(needed.suggestions, contains('sahil_khan2'));
      expect(gateway.calls, 1);

      // Confirm (editable prefill): no second picker, wrap on,
      // backup uploaded and openable only via the google secret.
      final outcome = await first.signInWithGoogle(
        username: needed.suggestedUsername,
      );
      expect(gateway.calls, 1, reason: 'picker must not re-open');
      expect(outcome, contains('Google backup is on'));
      expect(first.googleWrapEnabled, isTrue);
      expect(first.accountUsername, 'sahil_khan1');
      expect(bundleUploads, 1);
      final dec = await RecoveryCrypto.decryptEnvelope(
        uploadedBundle!,
        googleSecret,
        'google',
      );
      final plain = jsonDecode(dec.plainText) as Map<String, dynamic>;
      expect((plain['identity'] as Map)['nostrSk'], first.identity.secretHex);
      final originalPubkey = first.identity.publicKeyHex;

      // Delete + reinstall: fresh identity, Google sign-in
      // restores the original identity and auto-backs-up again.
      final second = await makeState(
        fakeApi(returning: true),
        FakeGoogleGateway(),
      );
      addTearDown(second.dispose);
      expect(second.identity.publicKeyHex, isNot(originalPubkey));
      final restored = await second.signInWithGoogle();
      expect(restored, contains('Identity restored'));
      expect(restored, contains('Google backup is on'));
      expect(second.identity.publicKeyHex, originalPubkey);
      expect(second.googleWrapEnabled, isTrue);
      expect(bundleUploads, 2, reason: 'auto-backup after login');
      final dec2 = await RecoveryCrypto.decryptEnvelope(
        uploadedBundle!,
        googleSecret,
        'google',
      );
      expect(
        ((jsonDecode(dec2.plainText) as Map)['identity'] as Map)['nostrSk'],
        first.identity.secretHex,
      );
    });

    test('local generation when server sends no suggestions', () async {
      final api = ApiClient(
        client: MockClient((request) async {
          final path = request.url.path;
          final body = request.body.isEmpty
              ? <String, dynamic>{}
              : jsonDecode(request.body) as Map<String, dynamic>;
          if (path.endsWith('/auth/v2/google')) {
            return http.Response(
              jsonEncode({'ok': true, 'needsUsername': true}),
              200,
            );
          }
          if (path.endsWith('/auth/v2/availability')) {
            // sahil_khan taken -> numeric suffix wins.
            return http.Response(
              jsonEncode({
                'ok': true,
                'usernameAvailable': body['username'] != 'sahil_khan',
                'suggestions': <String>[],
              }),
              200,
            );
          }
          return http.Response(jsonEncode({'ok': true}), 200);
        }),
      );
      final state = await makeState(api, FakeGoogleGateway());
      addTearDown(state.dispose);
      await expectLater(
        state.signInWithGoogle(),
        throwsA(
          isA<GoogleUsernameNeeded>().having(
            (e) => e.suggestedUsername,
            'suggestedUsername',
            'sahil_khan1',
          ),
        ),
      );
    });
  });

  group('google sign-in screen', () {
    testWidgets('disclaimer ack gates Google; needsUsername '
        'prefills editable username with trade-off text', (tester) async {
      final api = ApiClient(
        client: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/auth/v2/google')) {
            return http.Response(
              jsonEncode({
                'ok': true,
                'needsUsername': true,
                'suggestedUsername': 'sahil_khan1',
                'suggestions': ['sahil_khan1', 'sahil_khan2'],
              }),
              200,
            );
          }
          if (path.endsWith('/auth/v2/availability')) {
            return http.Response(
              jsonEncode({
                'ok': true,
                'usernameAvailable': true,
                'suggestions': <String>[],
              }),
              200,
            );
          }
          return http.Response(jsonEncode({'ok': true}), 200);
        }),
      );
      late AppState state;
      await tester.runAsync(
        () async => state = await makeState(api, FakeGoogleGateway()),
      );
      addTearDown(state.dispose);
      tester.view.physicalSize = const Size(900, 6000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(home: SignInScreen(state: state)));
      await tester.pump();

      FilledButton googleButton() =>
          tester.widget(find.byKey(const Key('google-sign-in')));
      // No ack -> Google disabled; trade-off stated before tap.
      expect(googleButton().onPressed, isNull);
      expect(find.byKey(const Key('google-backup-tradeoff')), findsOneWidget);
      expect(
        find.textContaining('Google backup turns on by default'),
        findsOneWidget,
      );

      await tester.ensureVisible(
        find.byKey(const Key('signin-disclaimer-ack')),
      );
      await tester.tap(find.byKey(const Key('signin-disclaimer-ack')));
      await tester.pump();
      expect(googleButton().onPressed, isNotNull);

      await tester.ensureVisible(find.byKey(const Key('google-sign-in')));
      await tester.tap(find.byKey(const Key('google-sign-in')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 500)),
      );
      await tester.pump();

      // Prefilled, editable, suggestions offered.
      final field = find.byKey(const Key('google-username'));
      expect(field, findsOneWidget);
      expect(tester.widget<TextField>(field).controller!.text, 'sahil_khan1');
      expect(find.text('@sahil_khan2'), findsOneWidget);
      await tester.enterText(field, 'my_own_name');
      await tester.pump();
      expect(tester.widget<TextField>(field).controller!.text, 'my_own_name');

      // Un-ticking the disclaimer re-gates Continue.
      FilledButton submit() =>
          tester.widget(find.byKey(const Key('auth-submit')));
      expect(submit().onPressed, isNotNull);
      await tester.ensureVisible(
        find.byKey(const Key('signin-disclaimer-ack')),
      );
      await tester.tap(find.byKey(const Key('signin-disclaimer-ack')));
      await tester.pump();
      expect(submit().onPressed, isNull);
    });
  });
}
