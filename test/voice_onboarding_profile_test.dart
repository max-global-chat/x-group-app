import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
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
import 'package:x_group_app/data/p6_settings.dart';
import 'package:x_group_app/data/privacy/app_lock_service.dart';
import 'package:x_group_app/data/settings_reset_code.dart';
import 'package:x_group_app/data/voice_help.dart';
import 'package:x_group_app/features/auth/onboarding_screen.dart';
import 'package:x_group_app/features/auth/sign_in_screen.dart';
import 'package:x_group_app/features/auth/voice_guidance.dart';
import 'package:x_group_app/features/search/person_profile_sheet.dart';
import 'package:x_group_app/features/search/search_screen.dart';

class _FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
}

int _dbCounter = 0;

Future<AppState> _makeState({http.Client? client}) async {
  FlutterSecureStorage.setMockInitialValues({});
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  // Unique file per state: the ffi in-memory path is shared
  // across tests and would leak chats/blocked between them.
  final db = await AppDatabase.open(
    path:
        '${Directory.systemTemp.path}/voice-profile-test-'
        '${DateTime.now().microsecondsSinceEpoch}-${_dbCounter++}.db',
  );
  final identity = IdentityService();
  await identity.ensureIdentity();
  final state = AppState(
    db: db,
    api: ApiClient(
      client: client ?? MockClient((_) async => http.Response('{}', 404)),
    ),
    identity: identity,
    notifications: _FakeNotifications(),
    appLock: AppLockService(
      kv: MemorySecureKv(),
      biometrics: FakeBiometricGateway(),
    ),
    settingsResetCode: SettingsResetCodeService(kv: MemorySecureKv()),
    enableSync: false,
  );
  await state.bootstrap();
  return state;
}

Future<void> _settle(WidgetTester tester) async {
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 300)),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void _bigSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(900, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<void> _show(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    200,
    scrollable: find
        .descendant(
          of: find.byType(ListView).first,
          matching: find.byType(Scrollable),
        )
        .first,
  );
  await tester.pump();
}

void main() {
  group('voice-guided create account', () {
    testWidgets('language first, Hindi steps spoken, focus/mute/replay/skip, '
        'ack gates create + Google', (tester) async {
      _bigSurface(tester);
      late AppState state;
      await tester.runAsync(() async => state = await _makeState());
      final tts = FakeVoiceHelpTts();
      await tester.pumpWidget(
        MaterialApp(
          home: SignInScreen(state: state, tts: tts),
        ),
      );
      await tester.pump();

      // Sign-in: Google gated by disclaimer ack, password not.
      final google = tester.widget<FilledButton>(
        find.byKey(const Key('google-sign-in')),
      );
      expect(google.onPressed, isNull);
      expect(find.byKey(const Key('signin-disclaimer-ack')), findsOneWidget);
      // Compact on sign-in: full disclaimer behind Read.
      await tester.ensureVisible(find.byKey(const Key('disclaimer-read')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('disclaimer-read')));
      await tester.pumpAndSettle();
      expect(find.textContaining('always find you'), findsOneWidget);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      // Create mode: language cards before any field/Google.
      await _show(tester, find.text('New here? Create account'));
      await tester.tap(find.text('New here? Create account'));
      await tester.pump();
      expect(find.byKey(const Key('signin-lang-hi')), findsOneWidget);
      expect(find.byKey(const Key('signin-lang-en')), findsOneWidget);
      expect(find.byKey(const Key('signin-username')), findsNothing);
      expect(find.byKey(const Key('google-sign-in')), findsNothing);
      expect(find.byKey(const Key('auth-submit')), findsNothing);

      // Hindi: fields appear, username step written + spoken hi-IN.
      await tester.tap(find.byKey(const Key('signin-lang-hi')));
      await _settle(tester);
      expect(state.language, 'hi');
      expect(find.byKey(const Key('signin-guide-panel')), findsOneWidget);
      expect(find.textContaining('यूज़रनेम चुनें'), findsWidgets);
      expect(tts.spoken, isNotEmpty);
      expect(tts.spoken.last.$2, 'hi-IN');
      expect(tts.spoken.last.$1, contains('यूज़रनेम'));
      // Focusing email moves guidance + voice to email step.
      await _show(tester, find.byKey(const Key('signin-email')));
      await tester.tap(find.byKey(const Key('signin-email')));
      await _settle(tester);
      expect(tts.spoken.last.$1, contains('ईमेल'));
      expect(find.byKey(const Key('signin-guide-text')), findsOneWidget);

      // Mute: focusing password shows text, speaks nothing.
      await tester.tap(find.byKey(const Key('signin-guide-mute')));
      await _settle(tester);
      final spokenWhenMuted = tts.spoken.length;
      await _show(tester, find.byKey(const Key('signin-password')));
      await tester.tap(find.byKey(const Key('signin-password')));
      await _settle(tester);
      expect(tts.spoken.length, spokenWhenMuted);
      expect(find.textContaining('पासवर्ड बनाएँ'), findsWidgets);

      // Replay speaks the current (password) step again.
      await tester.tap(find.byKey(const Key('signin-guide-replay')));
      await _settle(tester);
      expect(tts.spoken.length, greaterThan(spokenWhenMuted));
      expect(tts.spoken.last.$1, contains('पासवर्ड'));

      // Skip advances to the disclaimer step.
      await tester.tap(find.byKey(const Key('signin-guide-skip')));
      await _settle(tester);
      expect(tts.spoken.last.$1, contains('खोजकर आपको हमेशा'));

      // Create + Google stay disabled until ack ticked.
      await _show(tester, find.byKey(const Key('auth-submit')));
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('auth-submit')))
            .onPressed,
        isNull,
      );
      await _show(tester, find.byKey(const Key('signin-disclaimer-ack')));
      await tester.tap(find.byKey(const Key('signin-disclaimer-ack')));
      await _settle(tester);
      await _show(tester, find.byKey(const Key('auth-submit')));
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('auth-submit')))
            .onPressed,
        isNotNull,
      );
    });

    testWidgets('missing Hindi voice: honest fallback, text always', (
      tester,
    ) async {
      _bigSurface(tester);
      late AppState state;
      await tester.runAsync(() async => state = await _makeState());
      final tts = FakeVoiceHelpTts(available: false);
      await tester.pumpWidget(
        MaterialApp(
          home: SignInScreen(state: state, tts: tts),
        ),
      );
      await tester.pump();
      await _show(tester, find.text('New here? Create account'));
      await tester.tap(find.text('New here? Create account'));
      await tester.pump();
      await tester.tap(find.byKey(const Key('signin-lang-hi')));
      await _settle(tester);
      expect(tts.spoken, isEmpty);
      expect(find.byKey(const Key('signin-voice-unavailable')), findsOneWidget);
      expect(find.textContaining('हिंदी आवाज़ उपलब्ध नहीं'), findsOneWidget);
      // Written step still there, fields usable.
      expect(find.byKey(const Key('signin-guide-text')), findsOneWidget);
      await _show(tester, find.byKey(const Key('signin-username')));
      expect(find.byKey(const Key('signin-username')), findsOneWidget);
    });

    testWidgets('English path speaks en-IN', (tester) async {
      _bigSurface(tester);
      late AppState state;
      await tester.runAsync(() async => state = await _makeState());
      final tts = FakeVoiceHelpTts();
      await tester.pumpWidget(
        MaterialApp(
          home: SignInScreen(state: state, tts: tts),
        ),
      );
      await tester.pump();
      await _show(tester, find.text('New here? Create account'));
      await tester.tap(find.text('New here? Create account'));
      await tester.pump();
      await tester.tap(find.byKey(const Key('signin-lang-en')));
      await _settle(tester);
      expect(tts.spoken.last.$2, 'en-IN');
      expect(tts.spoken.last.$1, contains('username'));
    });

    test('guide steps cover username/email/password/disclaimer/'
        'recovery/verify, both languages', () {
      expect(signInGuideSteps.map((s) => s.id), [
        'username',
        'email',
        'password',
        'disclaimer',
        'recovery',
        'verify',
      ]);
      for (final step in [...signInGuideSteps, ...setupIdGuideSteps]) {
        expect(step.bodyEn, isNotEmpty, reason: step.id);
        expect(
          RegExp(r'[\u0900-\u097F]').hasMatch(step.bodyHi),
          isTrue,
          reason: step.id,
        );
      }
      // Discoverability disclaimer is in both languages.
      expect(disclaimerEn, contains('always find you'));
      expect(disclaimerEn, contains('no option to hide'));
      expect(disclaimerHi, contains('हमेशा पा सकते हैं'));
    });
  });

  group('voice-guided SetupId', () {
    testWidgets('language first, ack gates Create my ID, skip stays', (
      tester,
    ) async {
      _bigSurface(tester);
      late AppState state;
      await tester.runAsync(() async => state = await _makeState());
      final tts = FakeVoiceHelpTts();
      await tester.pumpWidget(
        MaterialApp(
          home: SetupIdScreen(state: state, onDone: () {}, tts: tts),
        ),
      );
      await tester.pump();
      expect(find.byKey(const Key('setupid-lang-hi')), findsOneWidget);
      expect(find.byKey(const Key('setupid-name')), findsNothing);
      await _show(tester, find.text('Skip for now'));
      expect(find.text('Skip for now'), findsOneWidget);
      await _show(tester, find.byKey(const Key('setupid-lang-hi')));

      await tester.tap(find.byKey(const Key('setupid-lang-hi')));
      await _settle(tester);
      expect(tts.spoken.last.$2, 'hi-IN');
      await _show(tester, find.byKey(const Key('setupid-create')));
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('setupid-create')))
            .onPressed,
        isNull,
      );
      // No hide-from-search opt-out anywhere.
      expect(find.text('Findable by search'), findsNothing);
      await _show(tester, find.byKey(const Key('setupid-disclaimer-ack')));
      await tester.tap(find.byKey(const Key('setupid-disclaimer-ack')));
      await _settle(tester);
      await _show(tester, find.byKey(const Key('setupid-create')));
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('setupid-create')))
            .onPressed,
        isNotNull,
      );
    });
  });

  group('person profile sheet', () {
    // Valid 64-hex pubkey so openDm can derive the DM room.
    const personPubkey =
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    const person = Person(
      pubkey: personPubkey,
      name: 'Meera Shah',
      username: 'meera',
      code: 'AB12',
      country: '🇮🇳',
    );
    // 1x1 transparent PNG.
    final photo =
        'data:image/png;base64,'
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=';

    test('photo gate is fail-closed on audience', () {
      expect(
        personPhotoVisible(
          photoDataUrl: photo,
          photoAudience: PrivacyAudience.everyone,
          isContact: false,
        ),
        isTrue,
      );
      expect(
        personPhotoVisible(
          photoDataUrl: photo,
          photoAudience: PrivacyAudience.contacts,
          isContact: false,
        ),
        isFalse,
      );
      expect(
        personPhotoVisible(
          photoDataUrl: photo,
          photoAudience: PrivacyAudience.contacts,
          isContact: true,
        ),
        isTrue,
      );
      expect(
        personPhotoVisible(
          photoDataUrl: photo,
          photoAudience: PrivacyAudience.nobody,
          isContact: true,
        ),
        isFalse,
      );
      // Unknown audience (search payload today) -> initials.
      expect(
        personPhotoVisible(
          photoDataUrl: photo,
          photoAudience: null,
          isContact: true,
        ),
        isFalse,
      );
      expect(
        personPhotoVisible(
          photoDataUrl: null,
          photoAudience: PrivacyAudience.everyone,
          isContact: true,
        ),
        isFalse,
      );
    });

    testWidgets('name/@username/code always, initials when photo restricted, '
        'photo when audience allows', (tester) async {
      _bigSurface(tester);
      late AppState state;
      await tester.runAsync(() async => state = await _makeState());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PersonProfileSheet(
              state: state,
              person: person,
              photoDataUrl: photo,
              photoAudience: PrivacyAudience.nobody,
              isContact: true,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const Key('person-initials')), findsOneWidget);
      expect(find.byKey(const Key('person-photo')), findsNothing);
      expect(find.text('MS'), findsOneWidget);
      expect(find.byKey(const Key('person-name')), findsOneWidget);
      expect(find.text('@meera'), findsOneWidget);
      expect(find.text('AB12'), findsOneWidget);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PersonProfileSheet(
              state: state,
              person: person,
              photoDataUrl: photo,
              photoAudience: PrivacyAudience.everyone,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const Key('person-photo')), findsOneWidget);
      expect(find.text('@meera'), findsOneWidget);
      expect(find.text('AB12'), findsOneWidget);
    });

    testWidgets('Message/Block/Report wired to state APIs', (tester) async {
      _bigSurface(tester);
      late AppState state;
      await tester.runAsync(() async => state = await _makeState());
      var messaged = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PersonProfileSheet(
              state: state,
              person: person,
              onMessage: () => messaged = true,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('person-message')));
      await tester.pump();
      expect(messaged, isTrue);

      // Report files a real report record (and blocks, default).
      await tester.tap(find.byKey(const Key('person-report')));
      await _settle(tester);
      expect(find.text('Report Meera Shah'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Report'));
      await _settle(tester);
      late List<dynamic> reports;
      await tester.runAsync(() async => reports = await state.reports());
      expect(reports, hasLength(1));
      expect(reports.first.targetPubkey, personPubkey);
      expect(state.blocked.any((b) => b.pubkey == personPubkey), isTrue);

      // Sheet now offers Unblock; unblocking clears it.
      await tester.pump();
      expect(find.text('Unblock'), findsOneWidget);
      await tester.tap(find.byKey(const Key('person-block')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('person-block-confirm')));
      await _settle(tester);
      expect(state.blocked.any((b) => b.pubkey == personPubkey), isFalse);

      // Block again through the sheet.
      await tester.tap(find.byKey(const Key('person-block')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('person-block-confirm')));
      await _settle(tester);
      expect(state.blocked.any((b) => b.pubkey == personPubkey), isTrue);
    });

    testWidgets('search people tile opens profile sheet, not DM', (
      tester,
    ) async {
      _bigSurface(tester);
      late AppState state;
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/people/search')) {
          return http.Response(
            jsonEncode({
              'ok': true,
              'people': [
                {
                  'pubkey': personPubkey,
                  'name': 'Meera Shah',
                  'username': 'meera',
                  'code': 'AB12',
                  'country': '',
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 404);
      });
      await tester.runAsync(
        () async => state = await _makeState(client: client),
      );
      await tester.pumpWidget(MaterialApp(home: SearchScreen(state: state)));
      await tester.pump();
      await tester.enterText(find.byType(TextField).first, 'meera');
      await tester.pump(const Duration(milliseconds: 400)); // debounce
      await _settle(tester);
      expect(find.text('Meera Shah'), findsOneWidget);
      await tester.tap(find.text('Meera Shah'));
      await _settle(tester);
      // Sheet, with identity + actions; no DM was created.
      expect(find.byKey(const Key('person-message')), findsOneWidget);
      expect(find.byKey(const Key('person-block')), findsOneWidget);
      expect(find.byKey(const Key('person-report')), findsOneWidget);
      expect(find.text('@meera'), findsWidgets);
      expect(find.text('AB12'), findsWidgets);
      expect(state.chats.where((c) => c.peerPubkey == personPubkey), isEmpty);
    });
  });
}
