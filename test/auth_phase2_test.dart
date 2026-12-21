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
import 'package:x_group_app/data/auth/auth_models.dart';
import 'package:image/image.dart' as img;
import 'package:x_group_app/data/auth/google_auth.dart';
import 'package:x_group_app/data/auth/profile_photo.dart';
import 'package:x_group_app/features/auth/handle_card.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/hardening.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/features/auth/sign_in_screen.dart';
import 'package:x_group_app/features/help/help_screen.dart';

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('auth models', () {
    test('email validation', () {
      expect(EmailAddress.isValid('A.B+x@example.co.in'), isTrue);
      expect(EmailAddress.isValid('a@b'), isFalse);
      expect(EmailAddress.isValid('a b@example.com'), isFalse);
      expect(EmailAddress.isValid('a..b@example.com'), isFalse);
      expect(EmailAddress.looksLikeEmail('sahil'), isFalse);
    });

    test('password strength meter scoring', () {
      expect(Passwords.assess('').strength, PasswordStrength.empty);
      expect(Passwords.assess('abc').acceptable, isFalse);
      expect(Passwords.assess('password1').acceptable, isFalse);
      expect(
        Passwords.assess('sahil-2026', username: 'sahil').acceptable,
        isFalse,
      );
      final strong = Passwords.assess('Correct-Horse-9!');
      expect(strong.score, 4);
      expect(strong.label, 'Strong');
      expect(strong.acceptable, isTrue);
    });

    test('username suggestions are valid and deterministic', () {
      final s = UsernameSuggestions.forName('sahil');
      expect(s.length, 4);
      expect(s, UsernameSuggestions.forName('@Sahil'));
      for (final name in s) {
        expect(Usernames.validate(name), isNull, reason: name);
      }
    });

    test('friendly errors never leak raw codes', () {
      expect(FriendlyAuthErrors.message('locked'), contains('Too many tries'));
      expect(FriendlyAuthErrors.message('otp_expired'), contains('expired'));
      expect(
        FriendlyAuthErrors.message('weird_code'),
        'Something went wrong. Please try again.',
      );
    });

    test('resend cooldown 60s + spam note', () {
      final cooldown = ResendCooldown();
      // Fake time throughout: every read takes the same t0-based
      // clock. (canResend used to read the wall clock, so this
      // failed once real time passed t0 + 60s.)
      final t0 = DateTime(2026, 12, 20, 2);
      expect(cooldown.canResend(t0), isTrue);
      cooldown.markSent(t0);
      expect(cooldown.remaining(t0), 60);
      expect(cooldown.canResend(t0), isFalse);
      expect(cooldown.canResend(t0.add(const Duration(seconds: 59))), isFalse);
      expect(cooldown.remaining(t0.add(const Duration(seconds: 61))), 0);
      expect(cooldown.canResend(t0.add(const Duration(seconds: 61))), isTrue);
      expect(ResendCooldown.spamNote, contains('Spam'));
    });

    test('lockout: 5 fails -> 10 minute countdown', () {
      var lockout = const LockoutState();
      final t0 = DateTime(2026, 12, 20, 2);
      for (var i = 0; i < 4; i++) {
        lockout = lockout.recordFailure(t0);
      }
      expect(lockout.isLocked(t0), isFalse);
      lockout = lockout.recordFailure(t0);
      expect(lockout.isLocked(t0), isTrue);
      expect(lockout.remainingSeconds(t0), inInclusiveRange(600, 601));
      expect(lockout.countdownLabel(t0), contains('10m'));
      expect(lockout.isLocked(t0.add(const Duration(minutes: 11))), isFalse);
    });

    test('invite link /u/username roundtrip, no ids leaked', () {
      final link = InviteLinks.forUsername('@Sahil2');
      expect(link, 'https://x-group.is-a.dev/u/sahil2');
      expect(InviteLinks.usernameFromLink(link), 'sahil2');
      expect(InviteLinks.usernameFromLink('https://x.test/g/abc'), isNull);
    });

    test('faq search', () {
      expect(Faq.search('').length, Faq.entries.length);
      expect(
        Faq.search('forgot password').map((e) => e.question),
        contains('I forgot my password'),
      );
      expect(Faq.search('phone number').first.question, contains('phone'));
      expect(Faq.search('zzzz'), isEmpty);
    });

    test('bug report validation', () {
      expect(
        const BugReportDraft(title: 'x', description: 'short').validate(),
        isNotNull,
      );
      expect(
        const BugReportDraft(
          title: 'Late notification',
          description: 'Message arrived 10 minutes late.',
          screenshotBytes: 3 * 1024 * 1024,
        ).validate(),
        contains('2 MB'),
      );
      expect(
        const BugReportDraft(
          title: 'Late notification',
          description: 'Message arrived 10 minutes late.',
          contactEmail: 'a@example.com',
        ).validate(),
        isNull,
      );
    });

    test('deletion grace label', () {
      final label = deletionGraceLabel(
        DateTime(2026, 12, 27),
        DateTime(2026, 12, 20),
      );
      expect(label, contains('Sign in to cancel'));
    });
  });

  group('google oauth helpers', () {
    test('web client ID configured by default; unconfigured '
        'gateway still fails friendly', () async {
      // Public web client ID compiled in (docs/GOOGLE-LOGIN.md);
      // dart-define can override. The fallback gateway used
      // when no ID is compiled in must never fake a sign-in.
      expect(GoogleAuthConfig.configured, isTrue);
      expect(
        GoogleAuthConfig.webClientId,
        endsWith('.apps.googleusercontent.com'),
      );
      expect(
        const UnconfiguredGoogleGateway().signIn(),
        throwsA(isA<StateError>()),
      );
    });

    test('pkce verifier/challenge + auth url scopes', () async {
      final verifier = OAuthPkce.codeVerifier();
      expect(verifier.length, inInclusiveRange(43, 128));
      final challenge = await OAuthPkce.codeChallenge(verifier);
      expect(challenge, isNot(contains('=')));
      final url = OAuthPkce.authorizationUrl(
        clientId: 'web-client-id',
        redirectUri: 'https://x-group.is-a.dev/auth/google',
        state: 'state123',
        nonce: 'nonce123',
        challenge: challenge,
      );
      expect(url.queryParameters['scope'], 'openid email profile');
      expect(url.queryParameters['code_challenge_method'], 'S256');
      expect(url.queryParameters['response_type'], 'code');
    });
  });

  group('google wrap crypto (opt-in)', () {
    test('password, recovery and google wraps all open; wrong '
        'google secret fails; wraps preserved on re-encrypt', () async {
      final code = RecoveryCrypto.generateRecoveryCode();
      const googleSecret = 'pepperhex.google-sub-123';
      final enc = await RecoveryCrypto.encryptEnvelope(
        '{"identity":"secret"}',
        password: 'Correct-Horse-9',
        recoveryCode: code,
        googleSecret: googleSecret,
      );
      expect(enc.googleWrap, isNotNull);
      for (final (secret, which) in [
        ('Correct-Horse-9', 'password'),
        (code, 'recovery'),
        (googleSecret, 'google'),
      ]) {
        final dec = await RecoveryCrypto.decryptEnvelope(
          enc.envelope,
          secret,
          which,
        );
        expect(dec.plainText, '{"identity":"secret"}', reason: which);
        expect(dec.googleWrap, isNotNull, reason: which);
      }
      await expectLater(
        RecoveryCrypto.decryptEnvelope(enc.envelope, 'wrong-pepper', 'google'),
        throwsA(anything),
      );
      // Auto-backup re-encrypt keeps google + recovery wraps.
      final again = await RecoveryCrypto.encryptEnvelope(
        '{"identity":"secret2"}',
        password: 'Correct-Horse-9',
        existingKey: enc.bundleKey,
        existingRecoveryWrap: enc.recoveryWrap,
        existingGoogleWrap: enc.googleWrap,
      );
      final dec = await RecoveryCrypto.decryptEnvelope(
        again.envelope,
        googleSecret,
        'google',
      );
      expect(dec.plainText, '{"identity":"secret2"}');
    });
  });

  group('auth v2 api client', () {
    test('availability, login lockout error, refresh rotation '
        'fields, bug ticket', () async {
      final api = ApiClient(
        client: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/auth/v2/availability')) {
            return http.Response(
              jsonEncode({
                'ok': true,
                'usernameAvailable': false,
                'usernameReason': 'taken',
                'suggestions': ['sahil_xg'],
                'emailFormatValid': true,
                'emailAvailable': null,
              }),
              200,
            );
          }
          if (path.endsWith('/auth/v2/login')) {
            return http.Response(
              jsonEncode({
                'ok': false,
                'error': 'locked',
                'message': 'raw server text',
                'retryAfterSec': 540,
              }),
              429,
            );
          }
          if (path.endsWith('/auth/v2/refresh')) {
            return http.Response(
              jsonEncode({
                'ok': true,
                'username': 'sahil2',
                'token': 'a' * 64,
                'refreshToken': 'b' * 64,
                'emailVerified': true,
              }),
              200,
            );
          }
          if (path.endsWith('/support/bug-report')) {
            return http.Response(
              jsonEncode({'ok': true, 'ticketId': 'XG-ABCD1234'}),
              201,
            );
          }
          return http.Response('{}', 404);
        }),
      );
      final avail = await api.checkAvailability(
        username: 'sahil',
        email: 'a@example.com',
      );
      expect(avail.usernameAvailable, isFalse);
      expect(avail.suggestions, ['sahil_xg']);
      expect(avail.emailFormatValid, isTrue);
      await expectLater(
        api.loginV2('sahil', 'whatever-1'),
        throwsA(
          isA<ApiException>()
              .having((e) => e.code, 'code', 'locked')
              .having((e) => e.retryAfterSec, 'retryAfterSec', 540)
              .having((e) => e.message, 'message', contains('Too many')),
        ),
      );
      final refreshed = await api.refreshSession('c' * 64);
      expect(refreshed.username, 'sahil2');
      expect(refreshed.refreshToken, 'b' * 64);
      expect(api.token, 'a' * 64);
      final ticket = await api.submitBugReport(
        title: 'Late notification',
        description: 'Message arrived late.',
      );
      expect(ticket, 'XG-ABCD1234');
    });

    test('sign-in falls back to legacy login on v2 404 '
        '(staged server not deployed)', () async {
      final paths = <String>[];
      final api = ApiClient(
        client: MockClient((request) async {
          paths.add(request.url.path);
          if (request.url.path.endsWith('/auth/login')) {
            return http.Response(
              jsonEncode({'ok': true, 'username': 'sahil2', 'token': 't'}),
              200,
            );
          }
          return http.Response('{}', 404);
        }),
      );
      final state = await makeState(api);
      final outcome = await state.signInIdentifier('sahil2', 'Correct-Horse-9');
      expect(outcome, contains('Signed in'));
      expect(paths.any((p) => p.endsWith('/auth/v2/login')), isTrue);
      expect(paths.any((p) => p.endsWith('/auth/login')), isTrue);
      expect(state.accountUsername, 'sahil2');
    });
  });

  group('phase 5', () {
    test('dp square crop webp 512 from wide source', () {
      final src = img.Image(width: 1200, height: 600);
      img.fill(src, color: img.ColorRgb8(200, 100, 50));
      final processed = ProfilePhotoProcessor.process(
        img.encodePng(src),
        size: 512,
      );
      expect(processed, isNotNull);
      expect(processed!.width, 512);
      expect(processed.height, 512);
      expect(processed.isWebP, isTrue);
      expect(processed.dataUrl, startsWith('data:image/webp;base64,'));
      expect(ProfilePhotoProcessor.process([1, 2, 3]), isNull);
      final big = ProfilePhotoProcessor.process(img.encodePng(src), size: 4096);
      expect(big!.width, lessThanOrEqualTo(1024));
    });

    test('initials + photo rate limit 5/hour', () {
      expect(initialsFor(displayName: 'Sahil Khan'), 'SK');
      expect(initialsFor(username: '@sahil2'), 'S');
      expect(initialsFor(), 'X');
      final limiter = PhotoChangeRateLimiter();
      final t0 = DateTime(2026, 12, 20, 2);
      for (var i = 0; i < 5; i++) {
        expect(limiter.canChange(t0), isTrue);
        limiter.record(t0);
      }
      expect(limiter.canChange(t0), isFalse);
      expect(limiter.retryIn(t0), const Duration(hours: 1));
      expect(limiter.canChange(t0.add(const Duration(minutes: 61))), isTrue);
      final roundtrip = PhotoChangeRateLimiter.decode(limiter.encode());
      expect(roundtrip.history.length, limiter.history.length);
    });

    test('username change policy alias30 cooldown14 + warning', () {
      final t0 = DateTime(2026, 12, 20);
      expect(UsernameChangePolicy.canChange(null, t0), isTrue);
      expect(
        UsernameChangePolicy.canChange(
          t0.subtract(const Duration(days: 13)),
          t0,
        ),
        isFalse,
      );
      expect(
        UsernameChangePolicy.canChange(
          t0.subtract(const Duration(days: 14)),
          t0,
        ),
        isTrue,
      );
      expect(UsernameChangePolicy.aliasExpiresAt(t0).difference(t0).inDays, 30);
      final warning = UsernameChangePolicy.warning('sahil1', 'sahil2');
      expect(warning, contains('alias'));
      expect(warning, contains('30 days'));
      expect(warning, contains('14 days'));
    });

    test('clock skew warning threshold', () {
      final now = DateTime.fromMillisecondsSinceEpoch(1800000000000);
      final ok = ClockSkew.fromServerTime(1800000060, now);
      expect(ok.needsWarning, isFalse);
      final skewed = ClockSkew.fromServerTime(1800003600, now);
      expect(skewed.needsWarning, isTrue);
      expect(skewed.warning, contains('automatic'));
    });

    testWidgets('handle QR card shows handle, link, no phone', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: HandleCard(username: 'sahil2', displayName: 'Sahil'),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const Key('handle-card')), findsOneWidget);
      expect(find.text('@sahil2'), findsOneWidget);
      expect(find.text('https://x-group.is-a.dev/u/sahil2'), findsOneWidget);
      expect(find.textContaining('No phone number'), findsOneWidget);
    });
  });

  group('auth widgets', () {
    late AppState sharedState;
    setUpAll(() async {
      sharedState = await makeState(
        ApiClient(client: MockClient((_) async => http.Response('{}', 404))),
      );
    });
    testWidgets('sign-in shows Google first, no phone field', (tester) async {
      await tester.pumpWidget(
        MaterialApp(home: SignInScreen(state: sharedState)),
      );
      await tester.pump();
      expect(find.byKey(const Key('google-sign-in')), findsOneWidget);
      expect(find.text('Continue with Google'), findsOneWidget);
      expect(find.textContaining('No phone number'), findsOneWidget);
      // Google-backup trade-off copy sits under the Google
      // button, so the forgot links are a short scroll down.
      expect(find.byKey(const Key('google-backup-tradeoff')), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('Forgot password'),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Forgot password'), findsOneWidget);
      expect(find.text('Forgot username'), findsOneWidget);
    });

    testWidgets('faq search filters entries', (tester) async {
      await tester.pumpWidget(
        MaterialApp(home: HelpScreen(state: sharedState)),
      );
      await tester.pump();
      // Help is language-first: choose English, then questions.
      await tester.tap(find.byKey(const Key('help-lang-en')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
      await tester.pump();
      expect(find.text('Do I need a phone number?'), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('faq-search')),
        'forgot password',
      );
      await tester.pump();
      expect(find.text('I forgot my password'), findsOneWidget);
      expect(find.text('Do I need a phone number?'), findsNothing);
    });
  });
}
