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
import 'package:x_group_app/data/help_questions.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/privacy/app_lock_service.dart';
import 'package:x_group_app/data/settings_reset_code.dart';
import 'package:x_group_app/data/voice_help.dart';
import 'package:x_group_app/features/help/help_screen.dart';

class _FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
}

Future<AppState> _makeState() async {
  FlutterSecureStorage.setMockInitialValues({});
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  final db = await AppDatabase.open(path: inMemoryDatabasePath);
  final identity = IdentityService();
  await identity.ensureIdentity();
  final state = AppState(
    db: db,
    api: ApiClient(client: MockClient((_) async => http.Response('{}', 404))),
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

void main() {
  test('every FAQ topic has Hindi question + answer', () {
    expect(faqMissingHindi, isEmpty);
    expect(helpQuestions.length, greaterThanOrEqualTo(Faq.entries.length));
    for (final q in helpQuestions) {
      expect(q.questionHi, isNotEmpty, reason: q.id);
      expect(q.answerHi, isNotEmpty, reason: q.id);
      expect(
        RegExp(r'[\u0900-\u097F]').hasMatch(q.questionHi),
        isTrue,
        reason: q.id,
      );
      expect(
        RegExp(r'[\u0900-\u097F]').hasMatch(q.answerHi),
        isTrue,
        reason: q.id,
      );
    }
  });

  testWidgets('Hindi first: questions Hindi, tap speaks hi-IN, stop/replay', (
    tester,
  ) async {
    late AppState state;
    await tester.runAsync(() async => state = await _makeState());
    final tts = FakeVoiceHelpTts();
    await tester.pumpWidget(
      MaterialApp(
        home: HelpScreen(state: state, tts: tts),
      ),
    );
    // Language choice first — no questions, no search yet.
    expect(find.byKey(const Key('help-lang-hi')), findsOneWidget);
    expect(find.byKey(const Key('help-lang-en')), findsOneWidget);
    expect(find.byKey(const Key('faq-search')), findsNothing);
    expect(find.text('Do I need a phone number?'), findsNothing);

    await tester.tap(find.byKey(const Key('help-lang-hi')));
    await _settle(tester);
    expect(state.language, 'hi');
    late String? persisted;
    await tester.runAsync(
      () async => persisted = await state.db.setting('language'),
    );
    expect(persisted, 'hi');
    expect(find.text('क्या मुझे फ़ोन नंबर चाहिए?'), findsOneWidget);
    expect(find.text('Do I need a phone number?'), findsNothing);

    await tester.tap(find.text('क्या मुझे फ़ोन नंबर चाहिए?'));
    await _settle(tester);
    // Written Hindi answer visible + spoken in Hindi.
    expect(find.textContaining('कभी फ़ोन नंबर नहीं माँगता'), findsOneWidget);
    expect(tts.spoken, isNotEmpty);
    expect(tts.spoken.last.$2, 'hi-IN');
    expect(tts.spoken.last.$1, contains('फ़ोन नंबर'));
    expect(find.text('फिर सुनें'), findsOneWidget);
    expect(find.text('रोकें'), findsOneWidget);

    // Replay speaks again in Hindi.
    final before = tts.spoken.length;
    await tester.tap(find.text('फिर सुनें'));
    await _settle(tester);
    expect(tts.spoken.length, greaterThan(before));
    expect(tts.spoken.last.$2, 'hi-IN');

    // Help chat / voice entries below the questions.
    await tester.scrollUntilVisible(
      find.byKey(const Key('help-chat-tile')),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byKey(const Key('help-chat-tile')), findsOneWidget);
    expect(find.byKey(const Key('voice-help-tile')), findsOneWidget);
  });

  testWidgets('English first: questions English, tap speaks en-IN', (
    tester,
  ) async {
    late AppState state;
    await tester.runAsync(() async => state = await _makeState());
    final tts = FakeVoiceHelpTts();
    await tester.pumpWidget(
      MaterialApp(
        home: HelpScreen(state: state, tts: tts),
      ),
    );
    await tester.tap(find.byKey(const Key('help-lang-en')));
    await _settle(tester);
    expect(state.language, 'en');
    expect(find.text('Do I need a phone number?'), findsOneWidget);

    await tester.tap(find.text('Do I need a phone number?'));
    await _settle(tester);
    expect(find.textContaining('never asks for a phone number'), findsWidgets);
    expect(tts.spoken, isNotEmpty);
    expect(tts.spoken.last.$2, 'en-IN');
    expect(tts.spoken.last.$1, contains('phone number'));
    expect(find.text('Replay'), findsOneWidget);
    expect(find.text('Stop'), findsOneWidget);

    // Search still filters in English mode.
    await tester.enterText(
      find.byKey(const Key('faq-search')),
      'forgot password',
    );
    await tester.pump();
    expect(find.text('I forgot my password'), findsOneWidget);
    expect(find.text('Do I need a phone number?'), findsNothing);
  });
}
