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
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/discoverability.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/p6_settings.dart';
import 'package:x_group_app/features/auth/onboarding_screen.dart';
import 'package:x_group_app/features/auth/sign_in_screen.dart';
import 'package:x_group_app/features/privacy/discoverability_disclaimer.dart';
import 'package:x_group_app/features/privacy/privacy_settings_screen.dart';

class _FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
}

/// Records every request; directory publish + username claim
/// succeed, login returns [loginBundle] when set.
class _Recorder {
  final requests = <http.Request>[];
  String? loginBundle;
  String? registeredBundle;

  List<http.Request> get directory =>
      requests.where((r) => r.url.path.endsWith('/directory')).toList();

  ApiClient get api => ApiClient(
    client: MockClient((request) async {
      requests.add(request);
      final path = request.url.path;
      Map<String, dynamic> body;
      if (path.endsWith('/usernames/check')) {
        body = {'ok': true, 'available': true};
      } else if (path.endsWith('/auth/login')) {
        body = {'ok': true, 'username': 'sahil2', 'bundle': loginBundle};
      } else if (path.endsWith('/auth/register')) {
        registeredBundle =
            (jsonDecode(request.body) as Map)['bundle'] as String?;
        body = {'ok': true, 'username': 'sahil2'};
      } else {
        body = {'ok': true};
      }
      return http.Response(jsonEncode(body), 200);
    }),
  );
}

Future<AppState> _makeState(
  _Recorder recorder, {
  Map<String, String> seed = const {},
}) async {
  FlutterSecureStorage.setMockInitialValues({});
  final db = await AppDatabase.open(
    path: inMemoryDatabasePath,
    singleInstance: false,
  );
  for (final entry in seed.entries) {
    await db.setSetting(entry.key, entry.value);
  }
  final identity = IdentityService();
  await identity.ensureIdentity();
  final state = AppState(
    db: db,
    api: recorder.api,
    identity: identity,
    notifications: _FakeNotifications(),
    enableSync: false,
  );
  await state.bootstrap();
  return state;
}

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 100 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(condition(), isTrue);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('disclaimer constants + notice rule', () {
    test('EN/HI copy present, Hindi is Devanagari', () {
      expect(DiscoverabilityDisclaimer.bodyEn, contains('always on'));
      expect(DiscoverabilityDisclaimer.bodyEn, contains('cannot be turned'));
      expect(
        RegExp(r'[\u0900-\u097F]').hasMatch(DiscoverabilityDisclaimer.bodyHi),
        isTrue,
      );
      expect(
        DiscoverabilityDisclaimer.title('hi'),
        DiscoverabilityDisclaimer.titleHi,
      );
      expect(
        DiscoverabilityDisclaimer.title('en'),
        DiscoverabilityDisclaimer.titleEn,
      );
      expect(
        DiscoverabilityDisclaimer.title('mr'),
        DiscoverabilityDisclaimer.titleEn,
      );
    });

    test('one-time notice only for unacked existing users', () {
      bool needs(bool ack, bool existing) =>
          DiscoverabilityDisclaimer.needsOneTimeNotice(
            acknowledged: ack,
            hasExistingIdentity: existing,
          );
      expect(needs(false, true), isTrue);
      expect(needs(true, true), isFalse);
      expect(needs(false, false), isFalse);
      expect(needs(true, false), isFalse);
    });

    test('privacy checkup: people search always-on, never unsafe', () {
      for (final findable in [true, false]) {
        final items = privacyCheckup(
          p6: P6Settings.defaults,
          appLockOn: false,
          twoStepOn: false,
          readReceiptsOn: true,
          ghostMode: false,
          findableInSearch: findable,
          defaultDisappearMs: 0,
          lockedChats: 0,
        );
        final item = items.singleWhere((i) => i.id == 'findable');
        expect(item.ok, isTrue);
        expect(item.title, contains('always on'));
        expect(item.detail, contains('cannot be turned off'));
      }
    });
  });

  group('mandatory discoverability state', () {
    test('migration forces opted-out existing user on + notice', () async {
      final recorder = _Recorder();
      final state = await _makeState(
        recorder,
        seed: {
          'directory_findable': '0',
          'directory_publish_state': 'off',
          'identity_setup_done': '1',
          'username': 'sahil2',
          'display_name': 'Sahil',
        },
      );
      expect(state.directoryFindable, isTrue);
      expect(await state.db.setting('directory_findable'), '1');
      expect(state.directoryPublishState, 'pending');
      expect(state.discoverabilityDisclaimerAcked, isFalse);
      expect(state.needsDiscoverabilityNotice, isTrue);

      await state.acknowledgeDiscoverabilityDisclaimer();
      expect(state.needsDiscoverabilityNotice, isFalse);
      expect(
        await state.db.setting(DiscoverabilityDisclaimer.ackSettingKey),
        '1',
      );
      await _until(() => recorder.directory.isNotEmpty);
      final publish = recorder.directory.first;
      expect(publish.method, 'POST');
      final sent = jsonDecode(publish.body) as Map;
      expect(sent['findable'], isTrue);
      expect((sent['profile'] as Map)['findable'], isTrue);
      await _until(() => state.directoryPublishState == 'published');
    });

    test('fresh user: findable on, no notice before setup', () async {
      final state = await _makeState(_Recorder());
      expect(state.directoryFindable, isTrue);
      expect(await state.db.setting('directory_findable'), '1');
      expect(state.directoryPublishState, isNot('off'));
      expect(state.needsDiscoverabilityNotice, isFalse);
    });

    test('username draft keystrokes never flip setup/notice gates', () async {
      final state = await _makeState(_Recorder());
      expect(state.needsIdentitySetup, isTrue);
      expect(state.needsDiscoverabilityNotice, isFalse);
      // Every prefix, as typed: the draft persists (prefill),
      // but neither gate may move until Create/Skip is tapped.
      for (final prefix in ['s', 'sa', 'sah', 'sahi', 'sahil', 'sahil4']) {
        await state.saveUsernameDraft(prefix);
        expect(state.effectiveUsername, prefix);
        expect(state.needsIdentitySetup, isTrue, reason: prefix);
        expect(state.needsDiscoverabilityNotice, isFalse, reason: prefix);
      }
      // Clearing the field clears the draft, gates unmoved.
      await state.saveUsernameDraft('');
      expect(state.usernamePending, isNull);
      expect(state.effectiveUsername, isNull);
      expect(state.needsIdentitySetup, isTrue);
      expect(state.needsDiscoverabilityNotice, isFalse);
    });

    test('setPrivacy(findable: false) is ignored and publishes', () async {
      final recorder = _Recorder();
      final state = await _makeState(recorder);
      await state.setPrivacy(findable: false);
      expect(state.directoryFindable, isTrue);
      expect(await state.db.setting('directory_findable'), '1');
      await _until(() => recorder.directory.isNotEmpty);
      expect(recorder.directory.first.method, 'POST');
      // No DELETE/unpublish was ever sent.
      expect(recorder.requests.where((r) => r.method == 'DELETE'), isEmpty);
    });

    test('reset preserves findable + disclaimer ack', () async {
      final recorder = _Recorder();
      final state = await _makeState(recorder);
      await state.acknowledgeDiscoverabilityDisclaimer();
      await _until(() => state.directoryPublishState == 'published');
      await state.resetSettingsToDefaults();
      expect(state.directoryFindable, isTrue);
      expect(state.directoryPublishState, isNot('off'));
      expect(await state.db.setting('directory_findable'), '1');
      expect(state.discoverabilityDisclaimerAcked, isTrue);
      expect(
        await state.db.setting(DiscoverabilityDisclaimer.ackSettingKey),
        '1',
      );
      expect(state.needsDiscoverabilityNotice, isFalse);
    });

    test('claiming a username publishes the listing', () async {
      final recorder = _Recorder();
      final state = await _makeState(recorder);
      expect(recorder.directory, isEmpty);
      await state.claimUsername('sahil2');
      await _until(() => recorder.directory.isNotEmpty);
      final sent = jsonDecode(recorder.directory.first.body) as Map;
      expect((sent['profile'] as Map)['username'], 'sahil2');
      expect((sent['profile'] as Map)['findable'], isTrue);
    });

    test('backup writes findable=1 and carries the ack', () async {
      final recorder = _Recorder();
      final state = await _makeState(recorder);
      await state.acknowledgeDiscoverabilityDisclaimer();
      await state.createAccount('sahil2', 'Correct-Horse-9');
      expect(recorder.registeredBundle, isNotNull);
      final dec = await RecoveryCrypto.decryptEnvelope(
        recorder.registeredBundle!,
        'Correct-Horse-9',
        'password',
      );
      final bundle = jsonDecode(dec.plainText) as Map;
      final settings = bundle['settings'] as Map;
      expect(settings['gc_directory_findable_v1'], '1');
      expect(settings['discoverability_disclaimer_ack_v1'], '1');
    });

    test('restore of an opted-out backup is forced on', () async {
      final recorder = _Recorder();
      final state = await _makeState(recorder);
      // Simulate stale local opt-out + an old backup that
      // recorded findable off.
      await state.db.setSetting('directory_findable', '0');
      await state.db.setSetting('directory_publish_state', 'off');
      state.directoryPublishState = 'off';
      final plain = {
        'kind': 'x-group-recovery',
        'v': 1,
        'identity': {
          'nostrSk': state.identity.secretHex,
          'profile': {'name': 'Sahil', 'username': 'sahil2'},
        },
        'groups': [],
        'dms': [],
        'settings': {
          'gc_directory_findable_v1': '0',
          'discoverability_disclaimer_ack_v1': '1',
        },
      };
      final enc = await RecoveryCrypto.encryptEnvelope(
        jsonEncode(plain),
        password: 'Correct-Horse-9',
      );
      recorder.loginBundle = enc.envelope;
      final outcome = await state.signIn('sahil2', 'Correct-Horse-9');
      expect(outcome, contains('restored'));
      expect(state.directoryFindable, isTrue);
      expect(await state.db.setting('directory_findable'), '1');
      expect(state.directoryPublishState, isNot('off'));
      expect(state.discoverabilityDisclaimerAcked, isTrue);
      await _until(() => recorder.directory.isNotEmpty);
    });
  });

  group('discoverability UI', () {
    testWidgets('setup: no switch, ack required to create/skip', (
      tester,
    ) async {
      late AppState state;
      await tester.runAsync(() async {
        state = await _makeState(_Recorder());
      });
      tester.view.physicalSize = const Size(900, 6000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: SetupIdScreen(state: state, onDone: () {}),
        ),
      );
      await tester.pump();
      // Language first (voice guidance), then the form.
      await tester.tap(find.byKey(const Key('setupid-lang-en')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
      await tester.pump();
      expect(find.byType(SwitchListTile), findsNothing);
      expect(find.byType(Switch), findsNothing);
      FilledButton create() =>
          tester.widget(find.widgetWithText(FilledButton, 'Create my ID'));
      expect(create().onPressed, isNull);
      await tester.ensureVisible(
        find.byKey(const Key('setupid-disclaimer-ack')),
      );
      await tester.tap(find.byKey(const Key('setupid-disclaimer-ack')));
      await tester.pump();
      expect(create().onPressed, isNotNull);
    });

    testWidgets(
      'setup: typing a full username never triggers the notice gate',
      (tester) async {
        late AppState state;
        await tester.runAsync(() async {
          state = await _makeState(_Recorder());
        });
        tester.view.physicalSize = const Size(900, 6000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        // Mirror the root gate order in app.dart: setup first,
        // then the one-time notice, then home. Before the fix
        // the first keystroke swapped setup for the notice.
        await tester.pumpWidget(
          MaterialApp(
            home: AnimatedBuilder(
              animation: state,
              builder: (context, _) => state.needsIdentitySetup
                  ? SetupIdScreen(state: state, onDone: () {})
                  : state.needsDiscoverabilityNotice
                  ? DiscoverabilityNoticeScreen(state: state, onDone: () {})
                  : const Scaffold(body: Text('home')),
            ),
          ),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('setupid-lang-en')));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 300)),
        );
        await tester.pump();
        final field = find.byKey(const Key('setupid-username'));
        await tester.ensureVisible(field);
        await tester.tap(field);
        await tester.pump();
        // Focus alone must not gate either.
        expect(find.byType(SetupIdScreen), findsOneWidget);
        expect(find.byType(DiscoverabilityNoticeScreen), findsNothing);
        for (final prefix in ['s', 'sa', 'sah', 'sahi', 'sahil', 'sahil4']) {
          await tester.enterText(field, prefix);
          // Let the draft save + availability check land.
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 500)),
          );
          await tester.pump();
          expect(find.byType(SetupIdScreen), findsOneWidget, reason: prefix);
          expect(
            find.byType(DiscoverabilityNoticeScreen),
            findsNothing,
            reason: prefix,
          );
          expect(
            find.byKey(const Key('discoverability-continue')),
            findsNothing,
            reason: prefix,
          );
          // Typed text is preserved, never swallowed by a gate.
          expect(
            tester.widget<TextField>(field).controller!.text,
            prefix,
            reason: prefix,
          );
        }
        // Inline ack is the defined gate: Create stays disabled
        // until it is ticked, then enables with text intact.
        FilledButton create() =>
            tester.widget(find.widgetWithText(FilledButton, 'Create my ID'));
        expect(create().onPressed, isNull);
        await tester.ensureVisible(
          find.byKey(const Key('setupid-disclaimer-ack')),
        );
        await tester.tap(find.byKey(const Key('setupid-disclaimer-ack')));
        await tester.pump();
        expect(create().onPressed, isNotNull);
        expect(tester.widget<TextField>(field).controller!.text, 'sahil4');
      },
    );

    testWidgets('sign-in create: typing a full username is never gated', (
      tester,
    ) async {
      late AppState state;
      await tester.runAsync(() async {
        state = await _makeState(_Recorder());
      });
      tester.view.physicalSize = const Size(900, 6000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(home: SignInScreen(state: state)));
      await tester.pump();
      await tester.tap(find.text('New here? Create account'));
      await tester.pump();
      await tester.tap(find.byKey(const Key('signin-lang-en')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
      await tester.pump();
      final field = find.byKey(const Key('signin-username'));
      await tester.ensureVisible(field);
      await tester.tap(field);
      await tester.pump();
      for (final prefix in ['s', 'sa', 'sah', 'sahi', 'sahil', 'sahil4']) {
        await tester.enterText(field, prefix);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 500)),
        );
        await tester.pump();
        expect(find.byType(SignInScreen), findsOneWidget, reason: prefix);
        expect(
          find.byType(DiscoverabilityNoticeScreen),
          findsNothing,
          reason: prefix,
        );
        expect(
          tester.widget<TextField>(field).controller!.text,
          prefix,
          reason: prefix,
        );
      }
      // Submit remains the gate: disabled until ack ticked.
      FilledButton submit() =>
          tester.widget(find.byKey(const Key('auth-submit')));
      expect(submit().onPressed, isNull);
      await tester.ensureVisible(
        find.byKey(const Key('signin-disclaimer-ack')),
      );
      await tester.tap(find.byKey(const Key('signin-disclaimer-ack')));
      await tester.pump();
      expect(submit().onPressed, isNotNull);
      expect(tester.widget<TextField>(field).controller!.text, 'sahil4');
    });

    testWidgets('privacy: always-on info, no findable switch', (tester) async {
      late AppState state;
      await tester.runAsync(() async {
        state = await _makeState(_Recorder());
      });
      tester.view.physicalSize = const Size(900, 6000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(home: PrivacySettingsScreen(state: state)),
      );
      await tester.pump();
      await tester.scrollUntilVisible(
        find.text('Findable in people search'),
        300,
      );
      await tester.pump();
      expect(find.text('Always on'), findsOneWidget);
      expect(
        find.ancestor(
          of: find.text('Findable in people search'),
          matching: find.byType(SwitchListTile),
        ),
        findsNothing,
      );
      // Unacked: disclaimer ack is offered right there.
      expect(find.byKey(const Key('discoverability-ack')), findsOneWidget);
    });

    testWidgets('existing-user notice in Hindi, ack to continue', (
      tester,
    ) async {
      late AppState state;
      await tester.runAsync(() async {
        state = await _makeState(
          _Recorder(),
          seed: {'identity_setup_done': '1', 'language': 'hi'},
        );
      });
      expect(state.needsDiscoverabilityNotice, isTrue);
      var done = false;
      await tester.pumpWidget(
        MaterialApp(
          home: DiscoverabilityNoticeScreen(
            state: state,
            onDone: () => done = true,
          ),
        ),
      );
      await tester.pump();
      expect(find.text(DiscoverabilityDisclaimer.titleHi), findsOneWidget);
      FilledButton cont() =>
          tester.widget(find.byKey(const Key('discoverability-continue')));
      expect(cont().onPressed, isNull);
      await tester.tap(find.byKey(const Key('discoverability-ack')));
      await tester.pump();
      expect(cont().onPressed, isNotNull);
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('discoverability-continue')));
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });
      await tester.pump();
      expect(done, isTrue);
      expect(state.discoverabilityDisclaimerAcked, isTrue);
      expect(state.needsDiscoverabilityNotice, isFalse);
    });
  });
}
