import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/core/strings.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/image_compressor.dart';
import 'package:x_group_app/data/notification_service.dart';

class FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
  @override
  Future<void> cancelForChat(String chatId) async {}
}

Future<AppState> makeState(AppDatabase db, ApiClient api) async {
  FlutterSecureStorage.setMockInitialValues({});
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

ApiClient apiFor(String mode) => ApiClient(
  client: MockClient((request) async {
    if (request.url.path.endsWith('/usernames/check')) {
      if (mode == 'offline') return http.Response('{}', 503);
      return http.Response(jsonEncode({'available': mode != 'taken'}), 200);
    }
    if (request.url.path.contains('/usernames/')) {
      if (mode == 'offline') return http.Response('{}', 503);
      return http.Response('{"ok":true}', 200);
    }
    return http.Response('{}', 404);
  }),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('username persistence (19 Dec bug)', () {
    test('taken name stays saved+prefilled across restart', () async {
      final db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      final state = await makeState(db, apiFor('taken'));
      await expectLater(
        state.claimUsername('sahil1'),
        throwsA(isA<StateError>()),
      );
      expect(state.effectiveUsername, 'sahil1');
      expect(state.usernameStatus, 'taken');
      // Simulate leaving and returning / app restart.
      final again = await makeState(db, apiFor('taken'));
      expect(again.effectiveUsername, 'sahil1');
      expect(again.usernameStatus, 'taken');
      await db.close();
    });

    test('offline name saved pending, then claimed saved', () async {
      final db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      final state = await makeState(db, apiFor('offline'));
      await expectLater(
        state.claimUsername('newname'),
        throwsA(isA<StateError>()),
      );
      expect(state.effectiveUsername, 'newname');
      expect(state.usernameStatus, 'pending');
      final online = await makeState(db, apiFor('ok'));
      // Bootstrap retries pending in background; claim explicitly too.
      expect(await online.claimUsername('newname'), 'newname');
      expect(online.profile.username, 'newname');
      expect(online.usernameStatus, 'saved');
      expect(online.usernamePending, isNull);
      final again = await makeState(db, apiFor('ok'));
      expect(again.effectiveUsername, 'newname');
      expect(again.usernameStatus, 'saved');
      await db.close();
    });
  });

  group('image sizing guidance', () {
    test('large photo auto-shrinks to profile target', () {
      final big = img.Image(width: 1200, height: 900);
      img.fill(big, color: img.ColorRgb8(200, 80, 40));
      // Noise so JPEG cannot trivially compress.
      for (var i = 0; i < 20000; i++) {
        big.setPixelRgb(
          (i * 37) % 1200,
          (i * 91) % 900,
          i % 256,
          (i * 3) % 256,
          (i * 7) % 256,
        );
      }
      final png = img.encodePng(big);
      final out = ImageCompressor.compress(png, ImageTargets.profile)!;
      expect(out.width, inInclusiveRange(512, 1024));
      expect(out.bytes.length, lessThanOrEqualTo(21000));
      expect(out.dataUrl.length, lessThanOrEqualTo(30000));
      expect(ImageTargets.profileGuidance, contains('automatically'));
      expect(ImageCompressor.compress([1, 2, 3], ImageTargets.media), isNull);
    });
  });

  test('account copy: Google/email sign-in, OTP reset, no recovery UI', () {
    for (final lang in ['en', 'hi']) {
      final s = AppStrings(lang);
      expect(s.noOtp, contains('OTP'));
      expect(s.forgotGuidance, contains('OTP'));
      expect(s.passwordExplains, isNotEmpty);
      expect(s.createSteps, contains('3)'));
    }
  });

  test('push diagnostics explain identity + registration', () async {
    final db = await AppDatabase.open(
      path: inMemoryDatabasePath,
      singleInstance: false,
    );
    final state = await makeState(db, apiFor('ok'));
    final diag = state.pushDiagnostics;
    expect(diag, contains('identity'));
    expect(diag, contains('different @username'));
    await db.close();
  });
}
