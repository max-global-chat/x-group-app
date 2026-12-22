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
import 'package:x_group_app/data/help_chat.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/voice_help.dart';
import 'package:x_group_app/features/help/help_chat_screen.dart';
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

  test('native-created group meta flips e2ee on at publish', () async {
    final state = await _state();
    final chat = await state.createGroup('Family');
    // createGroup publishes meta unawaited; poll for the flip.
    Map<String, dynamic>? meta;
    for (var i = 0; i < 50; i++) {
      meta = await state.db.groupMetaJson(chat.id);
      if (meta?['e2ee'] == true) break;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(meta?['e2ee'], isTrue);
    expect((meta?['e2eeTs'] as num?) ?? 0, greaterThan(0));
  });

  test('no recovery-code UI or stale help copy in owned surfaces', () {
    for (final path in [
      'lib/features/settings/settings_screen.dart',
      'lib/features/account/account_hub_screen.dart',
      'lib/features/auth/account_screen.dart',
      'lib/features/help/help_chat_screen.dart',
    ]) {
      final src = File(path).readAsStringSync();
      expect(src, isNot(contains("Text('Your recovery code')")), reason: path);
      expect(src, isNot(contains('SettingsSection.recovery')), reason: path);
    }
    expect(voiceHelpTopics.map((t) => t.id), isNot(contains('recovery-code')));
    expect(matchHelpTopic('recovery code kho gaya'), 'reset-password');
    for (final path in [
      'lib/data/voice_help.dart',
      'lib/data/help_center.dart',
      'lib/data/help_questions.dart',
      'lib/data/auth/auth_models.dart',
      'lib/core/strings.dart',
    ]) {
      final src = File(path).readAsStringSync().toLowerCase();
      expect(src, isNot(contains('account is optional')), reason: path);
      expect(src, isNot(contains('without an account')), reason: path);
      expect(src, isNot(contains('save a recovery code')), reason: path);
      expect(src, isNot(contains('messaging locked')), reason: path);
      expect(src, isNot(contains('messaging unlocks')), reason: path);
    }
    for (final path in [
      'lib/features/home/home_screen.dart',
      'lib/features/group/join_screen.dart',
    ]) {
      expect(
        File(path).readAsStringSync(),
        isNot(contains('messaging locked')),
        reason: path,
      );
    }
  });

  test('chat send guards: duplicate text + voice try/catch', () {
    final src = File('lib/features/chat/chat_screen.dart').readAsStringSync();
    expect(src, contains('if (text.isEmpty || _sending) return;'));
    expect(src, contains('if (_sendingVoice) return;'));
    expect(src, contains('Could not send the voice note'));
  });

  testWidgets('settings hides Owner/Diagnostics for non-owner', (tester) async {
    late AppState state;
    await tester.runAsync(() async => state = await _state());
    state.accountUsername = 'someone_else';
    state.accountEmail = 'someone@example.com';
    await tester.pumpWidget(MaterialApp(home: SettingsScreen(state: state)));
    await tester.pump();
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings-logout')),
      400,
    );
    await tester.pump();
    expect(find.byKey(const Key('settings-owner-dashboard')), findsNothing);
    expect(find.byKey(const Key('settings-diagnostics')), findsNothing);
    expect(find.text('Owner dashboard'), findsNothing);
    expect(find.text('Notification diagnostics'), findsNothing);
  });

  testWidgets('settings shows Owner/Diagnostics for the owner', (tester) async {
    late AppState state;
    await tester.runAsync(() async => state = await _state());
    state.accountUsername = 'iam_x';
    await tester.pumpWidget(MaterialApp(home: SettingsScreen(state: state)));
    await tester.pump();
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings-owner-dashboard')),
      400,
    );
    await tester.pump();
    expect(find.byKey(const Key('settings-owner-dashboard')), findsOneWidget);
    expect(find.byKey(const Key('settings-diagnostics')), findsOneWidget);
  });

  testWidgets('help chat starts in the language passed from Help', (
    tester,
  ) async {
    late AppState state;
    await tester.runAsync(() async => state = await _state());
    await tester.pumpWidget(
      MaterialApp(
        home: HelpChatScreen(
          state: state,
          tts: FakeVoiceHelpTts(),
          initialLanguage: 'hi',
        ),
      ),
    );
    await tester.pump();
    // No second language picker; Hindi greeting + input ready.
    expect(find.byKey(const Key('help-lang-hi')), findsNothing);
    expect(find.byKey(const Key('help-chat-input')), findsOneWidget);
    expect(find.textContaining('नमस्ते'), findsOneWidget);
  });

  test('final gates: tap, cloud OFF periodic, no recovery dialog', () {
    final app = File('lib/app/app.dart').readAsStringSync();
    expect(app, contains('notifications.onTapChat'));
    expect(
      app,
      contains('widget.state.signedOut && widget.state.signedOutExplicit'),
    );
    final state = File('lib/app/app_state.dart').readAsStringSync();
    expect(state, contains("'e2ee': true"));
    expect(state, isNot(contains('messages unlock once')));
    expect(state, contains('bool get _cloudBackupOff'));
    expect(state, contains('if (_cloudBackupOff) return false;'));
    expect(state, contains('_backupNow({bool explicit = false})'));
    // Explicit Google/sign-in backups keep running when OFF.
    expect(
      RegExp(r'_backupNow\(explicit: true\)').allMatches(state).length,
      greaterThanOrEqualTo(2),
    );
    final signIn = File(
      'lib/features/auth/sign_in_screen.dart',
    ).readAsStringSync();
    expect(signIn, isNot(contains('result.recoveryCode')));
    expect(signIn, isNot(contains('signin-recovery-replay')));
  });
}
