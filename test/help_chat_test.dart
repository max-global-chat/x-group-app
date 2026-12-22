import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/help_chat.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/privacy/app_lock_service.dart';
import 'package:x_group_app/data/settings_reset_code.dart';
import 'package:x_group_app/data/voice_help.dart';
import 'package:x_group_app/features/help/help_chat_screen.dart';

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

void main() {
  group('help chat keyword matching', () {
    test('english, hindi and hinglish', () {
      expect(matchHelpTopic('reset password'), 'reset-password');
      expect(matchHelpTopic('I forgot password'), 'reset-password');
      expect(matchHelpTopic('पासवर्ड भूल गया'), 'reset-password');
      expect(matchHelpTopic('password bhool gaya'), 'reset-password');
      expect(matchHelpTopic('change password'), 'change-password');
      expect(matchHelpTopic('recovery code kho gaya'), 'reset-password');
      expect(matchHelpTopic('4 digit settings code'), 'settings-reset-code');
      expect(matchHelpTopic('सेटिंग्स रीसेट कोड'), 'settings-reset-code');
      expect(
        matchHelpTopic('notification nahi aa raha'),
        'notifications-battery',
      );
      expect(matchHelpTopic('username change'), 'username');
      expect(matchHelpTopic('group join karna hai'), 'group-create-join');
      expect(matchHelpTopic('gallery me photo save'), 'gallery-toggle');
      expect(matchHelpTopic('app lock pin'), 'app-lock');
      expect(matchHelpTopic('something else entirely'), isNull);
      expect(matchHelpTopic('   '), isNull);
    });

    test('every chip title matches its own topic in both languages', () {
      for (final topic in voiceHelpTopics) {
        expect(matchHelpTopic(topic.titleEn), topic.id, reason: topic.id);
        expect(matchHelpTopic(topic.titleHi), topic.id, reason: topic.id);
      }
    });

    test('reset/recovery answers never display a code', () {
      for (final id in ['reset-password', 'change-password']) {
        final topic = helpTopicById(id)!;
        for (final steps in [topic.stepsEn, topic.stepsHi]) {
          final joined = steps.join(' ');
          // No code-shaped strings (XXXX-XXXX-…) in help text.
          expect(RegExp(r'[A-Z0-9]{4}-[A-Z0-9]{4}').hasMatch(joined), isFalse);
        }
      }
    });
  });

  testWidgets('language first (Hindi persists), then chat answer + voice', (
    tester,
  ) async {
    late AppState state;
    await tester.runAsync(() async => state = await _makeState());
    final tts = FakeVoiceHelpTts();
    await tester.pumpWidget(
      MaterialApp(
        home: HelpChatScreen(state: state, tts: tts),
      ),
    );
    // Language picker first, no chat input yet.
    expect(find.byKey(const Key('help-lang-hi')), findsOneWidget);
    expect(find.byKey(const Key('help-chat-input')), findsNothing);

    await tester.tap(find.byKey(const Key('help-lang-hi')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(state.language, 'hi');
    late String? persisted;
    await tester.runAsync(
      () async => persisted = await state.db.setting('language'),
    );
    expect(persisted, 'hi');
    expect(find.textContaining('नमस्ते'), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('help-chat-input')),
      'पासवर्ड भूल गया',
    );
    await tester.tap(find.byKey(const Key('help-chat-send')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('पासवर्ड रीसेट करें'), findsWidgets);
    expect(find.byKey(const Key('help-open-reset-password')), findsOneWidget);

    await tester.ensureVisible(
      find.byKey(const Key('help-voice-reset-password')),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('help-voice-reset-password')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tts.spoken, isNotEmpty);
    expect(tts.spoken.first.$2, 'hi-IN');
    expect(tts.spoken.first.$1, contains('साइन-इन'));
  });

  testWidgets('english flow, other issue offers report', (tester) async {
    late AppState state;
    await tester.runAsync(() async => state = await _makeState());
    await tester.pumpWidget(
      MaterialApp(
        home: HelpChatScreen(state: state, tts: FakeVoiceHelpTts()),
      ),
    );
    await tester.tap(find.byKey(const Key('help-lang-en')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(state.language, 'en');
    await tester.enterText(
      find.byKey(const Key('help-chat-input')),
      'reset password',
    );
    await tester.tap(find.byKey(const Key('help-chat-send')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('Forgot password'), findsWidgets);

    await tester.enterText(
      find.byKey(const Key('help-chat-input')),
      'my screen is purple',
    );
    await tester.tap(find.byKey(const Key('help-chat-send')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.scrollUntilVisible(
      find.byKey(const Key('help-open-other')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byKey(const Key('help-open-other')), findsOneWidget);
    expect(find.text('Send a report'), findsOneWidget);
  });
}
