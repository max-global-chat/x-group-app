// Perf guards for the "app lags like an overloaded phone" fixes:
// notify coalescing, reloadChats single-flight, timer bounds,
// background-isolate image work, and Jacobian secp256k1.
// These pin the BEHAVIOUR (counts/bounds), not wall-clock speed,
// except one deliberately loose crypto ceiling.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/auth/profile_photo.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/hardening.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/image_compressor.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/sticker_service.dart';
import 'package:x_group_app/data/transport/secp256k1.dart';
import 'package:x_group_app/features/group/group_avatar.dart';

class _FakeNotifications extends NotificationService {
  final List<int> badges = [];
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async => badges.add(count);
  @override
  Future<void> cancelForChat(String chatId) async {}
}

Future<(AppState, _FakeNotifications)> _state() async {
  final db = await AppDatabase.open(
    path: inMemoryDatabasePath,
    singleInstance: false,
  );
  final notifications = _FakeNotifications();
  final state = AppState(
    db: db,
    api: ApiClient(client: MockClient((_) async => http.Response('{}', 404))),
    identity: IdentityService(),
    notifications: notifications,
    enableSync: false,
  );
  return (state, notifications);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('ephemeral notify: burst coalesces to leading + one trailing', () async {
    final (state, _) = await _state();
    var count = 0;
    state.addListener(() => count++);
    // Presence/typing/transfer storm: 50 signals at once must not
    // be 50 whole-app rebuilds.
    for (var i = 0; i < 50; i++) {
      state.notifyEphemeral();
    }
    expect(count, 1, reason: 'leading edge only');
    await Future<void>.delayed(
      AppState.ephemeralNotifyWindow + const Duration(milliseconds: 80),
    );
    expect(count, 2, reason: 'one trailing notify settles latest state');
    state.dispose();
  });

  test('real notify cancels pending ephemeral trailing notify', () async {
    final (state, _) = await _state();
    var count = 0;
    state.addListener(() => count++);
    state.notifyEphemeral(); // leading
    state.notifyEphemeral(); // schedules trailing
    state.notifyListeners(); // real change: trailing now redundant
    expect(count, 2);
    await Future<void>.delayed(
      AppState.ephemeralNotifyWindow + const Duration(milliseconds: 80),
    );
    expect(count, 2, reason: 'no redundant rebuild after real notify');
    state.dispose();
  });

  test(
    'reloadChats: concurrent burst is single-flight, badge deduped',
    () async {
      final (state, notifications) = await _state();
      await state.db.upsertChat(
        const Chat(
          id: 'gc-abcdefghij',
          kind: ChatKind.group,
          title: 'G',
          unread: 3,
        ),
      );
      await state.db.upsertChat(
        const Chat(
          id: 'gc-klmnopqrst',
          kind: ChatKind.group,
          title: 'Muted',
          unread: 9,
          muted: true,
        ),
      );
      var count = 0;
      state.addListener(() => count++);
      // Sync onChanged burst: 20 reload requests at once.
      await Future.wait([for (var i = 0; i < 20; i++) state.reloadChats()]);
      expect(
        count,
        lessThanOrEqualTo(2),
        reason: 'one run + at most one dirty rerun, not 20 reloads',
      );
      expect(state.chats.length, 2);
      // Badge = unmuted unread only, pushed once.
      expect(notifications.badges, [3]);
      await state.reloadChats();
      expect(
        notifications.badges,
        [3],
        reason: 'unchanged badge is not re-pushed to the platform',
      );
      state.dispose();
    },
  );

  test(
    'visibleChats/lockedChats are cached views, refreshed on reload',
    () async {
      final (state, _) = await _state();
      await state.db.upsertChat(
        const Chat(id: 'gc-abcdefghij', kind: ChatKind.group, title: 'G'),
      );
      await state.reloadChats();
      expect(identical(state.visibleChats, state.visibleChats), isTrue);
      expect(state.visibleChats.length, 1);
      await state.db.upsertChat(
        const Chat(
          id: 'gc-klmnopqrst',
          kind: ChatKind.group,
          title: 'Locked',
          lockedChat: true,
        ),
      );
      await state.reloadChats();
      expect(state.visibleChats.length, 1);
      expect(state.lockedChats.length, 1);
      state.dispose();
    },
  );

  test('timer bounds: no sub-second periodic work sneaks back in', () {
    expect(
      AppState.ephemeralNotifyWindow.inMilliseconds,
      inInclusiveRange(50, 500),
    );
    const normal = LowRamPolicy(enabled: false);
    const lowRam = LowRamPolicy(enabled: true);
    expect(normal.syncInterval.inSeconds, greaterThanOrEqualTo(10));
    expect(lowRam.syncInterval, greaterThan(normal.syncInterval));
    expect(normal.bundleInterval.inSeconds, greaterThanOrEqualTo(30));
    expect(lowRam.bundleInterval, greaterThan(normal.bundleInterval));
  });

  test('secp256k1 Jacobian: generator point + sign/verify roundtrip', () async {
    // Secret 1 -> public key is the generator's x coordinate.
    final one = [...List<int>.filled(31, 0), 1];
    expect(
      Secp256k1.publicKeyHex(one),
      '79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798',
    );
    final secret = List<int>.filled(32, 7);
    final pub = Secp256k1.publicKey(secret);
    final sig = await Secp256k1.sign(secret, List<int>.filled(32, 9));
    expect(await Secp256k1.verify(pub, List<int>.filled(32, 9), sig), isTrue);
    expect(await Secp256k1.verify(pub, List<int>.filled(32, 8), sig), isFalse);
    // Loose ceiling only: catches a return to per-add modular
    // inverses (the old affine form) without flaking on slow CI.
    final sw = Stopwatch()..start();
    for (var i = 0; i < 10; i++) {
      await Secp256k1.verify(pub, List<int>.filled(32, 9), sig);
    }
    expect(sw.elapsedMilliseconds, lessThan(3000));
  });

  test('image work runs via isolate variants with identical results', () async {
    final src = img.Image(width: 800, height: 600, numChannels: 3);
    img.fill(src, color: img.ColorRgb8(200, 120, 40));
    final png = img.encodePng(src);

    final sync = ImageCompressor.compress(png, ImageTargets.media)!;
    final async = await ImageCompressor.compressAsync(png, ImageTargets.media);
    expect(async, isNotNull);
    expect(async!.width, sync.width);
    expect(async.height, sync.height);
    expect(async.bytes.length, sync.bytes.length);

    final avatar = await AvatarCompressor.squareAvatarAsync(
      png,
      maxBytes: ImageTargets.profile.maxBytes,
    );
    expect(avatar, isNotNull);
    expect(avatar!.width, avatar.height);
    expect(
      avatar.bytes.length,
      lessThanOrEqualTo(ImageTargets.profile.maxBytes),
    );

    final photo = await ProfilePhotoProcessor.processAsync(png);
    expect(photo, isNotNull);
    expect(photo!.isWebP, isTrue);

    final stickers = await StickerMaker.makeManyAsync([
      png,
      png,
      [1, 2, 3],
    ]);
    expect(stickers.length, 3);
    expect(stickers[0], isNotNull);
    expect(stickers[2], isNull, reason: 'undecodable input stays null');
  });

  test('cachedDataUrlBytes returns the same instance (image-cache warm)', () {
    final url = 'data:image/png;base64,${base64Encode([1, 2, 3, 4])}';
    final a = cachedDataUrlBytes(url);
    final b = cachedDataUrlBytes(url);
    expect(a, isNotNull);
    expect(identical(a, b), isTrue);
    expect(cachedDataUrlBytes('not-a-data-url'), isNull);
    expect(cachedDataUrlBytes('data:image/png;base64,!!!'), isNull);
  });
}
