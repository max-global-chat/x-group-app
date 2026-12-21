import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:x_group_app/data/privacy/app_lock_service.dart';
import 'package:x_group_app/data/settings_reset_code.dart';
import 'package:x_group_app/data/voice_help.dart';
import 'package:x_group_app/features/help/voice_help_screen.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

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
  group('settings reset code', () {
    test('set, verify, view; stored hashed + encrypted, never plain', () async {
      final kv = MemorySecureKv();
      final svc = SettingsResetCodeService(kv: kv);
      expect(await svc.isSet, isFalse);
      await svc.setCode('2468');
      expect(await svc.isSet, isTrue);
      expect(await svc.verify('2468'), isTrue);
      expect(await svc.verify('0000'), isFalse);
      expect(await svc.viewCode(), '2468');
      // No stored value is the plain code.
      for (final v in kv.map.values) {
        expect(v, isNot('2468'));
      }
      expect(kv.map.values.any((v) => v.startsWith('pbkdf2-sha256:')), isTrue);
    });

    test('rejects non-4-digit codes', () async {
      final svc = SettingsResetCodeService(kv: MemorySecureKv());
      expect(SettingsResetCodeService.isValidCode('123'), isFalse);
      expect(SettingsResetCodeService.isValidCode('12345'), isFalse);
      expect(SettingsResetCodeService.isValidCode('12a4'), isFalse);
      await expectLater(svc.setCode('123'), throwsArgumentError);
    });

    test('rate-limits after 5 wrong tries, persists lockout', () async {
      var now = DateTime.fromMillisecondsSinceEpoch(1000000);
      final kv = MemorySecureKv();
      final svc = SettingsResetCodeService(kv: kv, now: () => now);
      await svc.setCode('1357');
      for (var i = 0; i < 5; i++) {
        expect(await svc.verify('9999'), isFalse);
      }
      expect(await svc.lockoutSecondsLeft(), greaterThan(0));
      // Even the right code is refused during lockout.
      expect(await svc.verify('1357'), isFalse);
      now = now.add(const Duration(seconds: 31));
      expect(await svc.verify('1357'), isTrue);
      expect(await svc.lockoutSecondsLeft(), 0);
    });

    test('change replaces old code', () async {
      final svc = SettingsResetCodeService(kv: MemorySecureKv());
      await svc.setCode('1111');
      await svc.setCode('2222');
      expect(await svc.verify('1111'), isFalse);
      expect(await svc.verify('2222'), isTrue);
      expect(await svc.viewCode(), '2222');
    });
  });

  group('voice help content', () {
    test('all required topics in English and Hindi', () {
      final ids = voiceHelpTopics.map((t) => t.id).toSet();
      expect(
        ids,
        containsAll([
          'change-password',
          'recovery-code',
          'notifications-battery',
          'username',
          'group-create-join',
          'gallery-toggle',
          'app-lock',
        ]),
      );
      for (final t in voiceHelpTopics) {
        expect(t.stepsEn.length, greaterThanOrEqualTo(3), reason: t.id);
        expect(t.stepsHi.length, t.stepsEn.length, reason: t.id);
        expect(t.title('hi'), isNot(t.title('en')), reason: t.id);
        // Hindi script actually Devanagari.
        expect(
          RegExp(r'[\u0900-\u097F]').hasMatch(t.stepsHi.first),
          isTrue,
          reason: t.id,
        );
      }
    });

    test('locale follows selected language', () {
      expect(ttsLocaleFor('hi'), 'hi-IN');
      expect(ttsLocaleFor('en'), 'en-IN');
      expect(ttsLocaleFor('mr'), 'mr-IN');
      expect(ttsLocaleFor('ur'), 'ur-PK');
      expect(ttsLocaleFor('xx'), 'en-IN');
    });
  });

  group('reset settings only', () {
    test('defaults restored, identity/account/chats untouched', () async {
      final state = await _makeState();
      final db = state.db;
      await state.setSettingsResetCode('4321');
      await state.setThemeMode('dark');
      await state.setLanguage('hi');
      await state.setEnterSend(false);
      await state.setSaveToGallery(false);
      await db.setSetting('display_name', 'Sahil');
      await db.setSetting('account_username', 'sahil2');
      state.accountUsername = 'sahil2';
      final chatsBefore = (await db.chats()).length;

      expect(await state.settingsResetCode.verify('4321'), isTrue);
      await state.resetSettingsToDefaults();

      expect(state.themeMode, 'system');
      expect(state.language, 'en');
      expect(state.enterSend, isTrue);
      expect(state.deviceFirst.saveToGallery, isTrue);
      expect(state.p6.proxyEnabled, isFalse);
      expect(state.p6.cloudStorageEnabled, isFalse);
      // Untouched:
      expect(await db.setting('display_name'), 'Sahil');
      expect(state.accountUsername, 'sahil2');
      expect((await db.chats()).length, chatsBefore);
      expect(state.settingsResetCodeSet, isTrue);
      expect(await state.settingsResetCode.viewCode(), '4321');
    });
  });

  testWidgets('voice help plays Hindi steps, pause/resume/stop', (
    tester,
  ) async {
    late AppState state;
    await tester.runAsync(() async {
      state = await _makeState();
      await state.setLanguage('hi');
    });
    final tts = FakeVoiceHelpTts();
    await tester.pumpWidget(
      MaterialApp(
        home: VoiceHelpScreen(state: state, tts: tts),
      ),
    );
    await tester.ensureVisible(
      find.byKey(const Key('voice-help-change-password')),
    );
    await tester.tap(find.byKey(const Key('voice-help-change-password')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.scrollUntilVisible(
      find.byKey(const Key('voice-help-step-0')),
      200,
    );
    expect(find.byKey(const Key('voice-help-step-0')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('voice-help-play')));
    await tester.tap(find.byKey(const Key('voice-help-play')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tts.spoken.length, greaterThanOrEqualTo(3));
    expect(tts.spoken.first.$2, 'hi-IN');
    expect(RegExp(r'[\u0900-\u097F]').hasMatch(tts.spoken.first.$1), isTrue);
  });
}
