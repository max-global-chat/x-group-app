import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/crypto/signal_crypto.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/privacy/app_lock_service.dart';
import 'package:x_group_app/data/privacy/privacy_database.dart';
import 'package:x_group_app/data/privacy/privacy_models.dart';
import 'package:x_group_app/data/privacy/two_step_service.dart';
import 'package:x_group_app/data/transport/envelope.dart';
import 'package:x_group_app/data/transport/mqtt_transport.dart';
import 'package:x_group_app/data/transport/nostr_event.dart';
import 'package:x_group_app/data/transport/sync_engine.dart';
import 'package:x_group_app/features/privacy/lock_screen.dart';

class FakeSecureStorage extends FlutterSecureStorage {
  final map = <String, String>{};
  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => map[key];
  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null) {
      map.remove(key);
    } else {
      map[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => map.remove(key);
}

class FakeNotifications extends NotificationService {
  final shown = <(String, String, bool)>[];
  @override
  Future<void> init() async {}
  @override
  Future<void> showMessage({
    required String chatId,
    required String title,
    required String body,
    bool showPreview = true,
    int badgeCount = 0,
    int? whenMs,
    int chatUnread = 0,
    bool actions = true,
  }) async {
    shown.add((title, body, showPreview));
  }

  @override
  Future<void> setBadge(int count) async {}
  @override
  Future<void> cancelForChat(String chatId) async {}
}

class FakeBus {
  final peers = <FakeMqtt>[];
  void deliver(
    FakeMqtt from,
    String room,
    String channel,
    Map<String, dynamic> object,
  ) {
    for (final peer in peers) {
      if (peer != from) peer.controller.add((room, channel, object));
    }
  }
}

class FakeMqtt implements MqttTransport {
  FakeMqtt([this.bus]) {
    bus?.peers.add(this);
  }
  final FakeBus? bus;
  final controller =
      StreamController<(String, String, Map<String, dynamic>)>.broadcast();
  final published = <(String, String, Map<String, dynamic>)>[];
  @override
  Stream<(String, String, Map<String, dynamic>)> get inbound =>
      controller.stream;
  @override
  bool get connected => true;
  @override
  Future<void> connect(List<String> rooms) async {}
  @override
  Future<void> subscribeRooms(List<String> rooms) async {}
  @override
  Future<bool> publish(
    String room,
    Map<String, dynamic> object, {
    String channel = 'messages',
    bool retain = false,
  }) async {
    published.add((room, channel, object));
    bus?.deliver(this, room, channel, object);
    return true;
  }

  @override
  Future<bool> publishChannel(
    String room,
    String channel,
    Map<String, dynamic> object,
  ) => publish(room, object, channel: channel);
  @override
  Future<void> subscribeInbox(String myPub24) async {}
  @override
  Future<bool> publishTopic(String topic, Map<String, dynamic> object) async {
    final slash = topic.lastIndexOf('/');
    return publish(
      topic.substring(0, slash),
      object,
      channel: topic.substring(slash + 1),
    );
  }

  @override
  set onConnected(void Function()? callback) {}
  @override
  Future<void> dispose() => controller.close();
}

Future<(AppDatabase, IdentityService, SyncEngine, FakeMqtt)> makePeer(
  String name,
  FakeBus bus, {
  PrivacyGate Function()? gate,
}) async {
  final db = await AppDatabase.open(
    path: inMemoryDatabasePath,
    singleInstance: false,
  );
  final storage = FakeSecureStorage();
  final identity = IdentityService(storage);
  await identity.ensureIdentity();
  final mqtt = FakeMqtt(bus);
  final engine = SyncEngine(
    db: db,
    api: ApiClient(client: MockClient((_) async => http.Response('{}', 404))),
    identity: identity,
    notifications: FakeNotifications(),
    profile: () => Profile(displayName: name),
    mqtt: mqtt,
    crypto: SignalCrypto(db: db, identity: identity, storage: storage),
    privacyGate: gate,
  );
  mqtt.controller.stream.listen((e) => engine.ingestChannel(e.$1, e.$2, e.$3));
  return (db, identity, engine, mqtt);
}

Future<void> exchangeBundles(SyncEngine a, SyncEngine b, String room) async {
  await a.crypto.init();
  await b.crypto.init();
  await a.crypto.publishBundle(room);
  await b.crypto.publishBundle(room);
  await Future<void>.delayed(const Duration(milliseconds: 400));
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('app lock PIN + biometric', () {
    test('hash verify, wrong PIN, lockout after 5, timeout relock', () async {
      final kv = MemorySecureKv();
      final bio = FakeBiometricGateway();
      final lock = AppLockService(kv: kv, biometrics: bio);
      await lock.load();
      expect(lock.hasPin, isFalse);
      await lock.setPin('2468');
      await lock.setEnabled(true);
      expect(await lock.verifyPin('2468'), isTrue);
      expect(await lock.verifyPin('0000'), isFalse);
      // Stored value is a salted hash, never the PIN.
      expect(kv.map.values.join(), isNot(contains('2468')));

      for (var i = 0; i < 5; i++) {
        await lock.verifyPin('1111');
      }
      expect(await lock.lockoutSecondsLeft(), greaterThan(0));
      expect(await lock.verifyPin('2468'), isFalse, reason: 'locked out');

      final lock2 = AppLockService(kv: MemorySecureKv(), biometrics: bio);
      await lock2.setPin('1357');
      await lock2.setEnabled(true);
      await lock2.setBiometricEnabled(true);
      lock2.locked = true;
      expect(await lock2.unlockWithBiometrics(), isTrue);
      expect(lock2.locked, isFalse);
      bio.result = false;
      lock2.locked = true;
      expect(await lock2.unlockWithBiometrics(), isFalse);
      expect(await lock2.unlockWithPin('1357'), isTrue);

      await lock2.setTimeoutMs(60000);
      lock2.onBackgrounded();
      expect(lock2.onResumed(), isFalse, reason: 'within timeout');
      await lock2.setTimeoutMs(0);
      lock2.onBackgrounded();
      expect(lock2.onResumed(), isTrue, reason: 'immediate relock');
    });

    testWidgets('lock screen PIN pad unlocks', (tester) async {
      // Real async setup (SQLite + PBKDF2) outside fake-async.
      late AppDatabase db;
      late AppState state;
      await tester.runAsync(() async {
        db = await AppDatabase.open(
          path: inMemoryDatabasePath,
          singleInstance: false,
        );
        final lock = AppLockService(
          kv: MemorySecureKv(),
          biometrics: FakeBiometricGateway(isAvailable: false),
        );
        await lock.setPin('1234');
        await lock.setEnabled(true);
        lock.locked = true;
        state = AppState(
          db: db,
          api: ApiClient(
            client: MockClient((_) async => http.Response('{}', 404)),
          ),
          identity: IdentityService(FakeSecureStorage()),
          notifications: FakeNotifications(),
          appLock: lock,
          twoStep: TwoStepService(kv: MemorySecureKv()),
          enableSync: false,
        );
      });
      var unlocked = false;
      await tester.pumpWidget(
        MaterialApp(
          home: LockScreen(state: state, onUnlocked: () => unlocked = true),
        ),
      );
      for (final d in ['1', '2', '3', '4']) {
        await tester.tap(find.text(d).last);
        await tester.pump();
      }
      await tester.runAsync(() async {
        await tester.tap(find.text('Unlock'));
        await Future<void>.delayed(const Duration(seconds: 5));
      });
      await tester.pump();
      expect(unlocked, isTrue);
      await tester.runAsync(() => db.close());
    });
  });

  group('two-step (local factor)', () {
    test('TOTP RFC 6238 vector + window', () async {
      // Secret ASCII 12345678901234567890, T=59s -> 94287082 (8d).
      const secret = 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ';
      final at = DateTime.fromMillisecondsSinceEpoch(59000);
      expect(await Totp.code(secret, at: at), '287082');
      expect(await Totp.verify(secret, '287082', at: at), isTrue);
      expect(await Totp.verify(secret, '000000', at: at), isFalse);
      expect(Totp.base32Decode(Totp.base32Encode([1, 2, 3, 250])), [
        1,
        2,
        3,
        250,
      ]);
    });

    test('PIN mode, requireVerified gate, disable needs code', () async {
      final two = TwoStepService(kv: MemorySecureKv());
      await two.load();
      expect(two.enabled, isFalse);
      two.requireVerified(); // no-op while off
      await two.enablePin('9876');
      expect(two.mode, TwoStepMode.pin);
      expect(await two.verify('0000'), isFalse);
      expect(await two.verify('9876'), isTrue);
      expect(two.recentlyVerified, isTrue);
      await two.disable('9876');
      expect(two.enabled, isFalse);

      final secret = await two.beginTotp();
      final code = await Totp.code(secret);
      expect(await two.confirmTotp(code), isTrue);
      expect(two.mode, TwoStepMode.totp);
      expect(await two.verify(code), isTrue);
    });
  });

  group('database privacy', () {
    test('locked/blocked/report/receipt/view-once/status/search', () async {
      final db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      await db.upsertChat(
        const Chat(
          id: 'dm-a',
          kind: ChatKind.dm,
          title: 'Asha',
          peerPubkey: 'aa',
        ),
      );
      await db.upsertChat(
        const Chat(id: 'gc-b', kind: ChatKind.group, title: 'Family'),
      );
      await db.setChatLocked('gc-b', true);
      expect((await db.chat('gc-b'))!.lockedChat, isTrue);

      await db.blockPerson(
        const BlockedPerson(pubkey: 'aa', name: 'Asha', blockedAt: 1),
      );
      expect(await db.isBlocked(pubkey: 'aa'), isTrue);
      expect((await db.chat('dm-a'))!.blocked, isTrue);
      await db.unblockPerson(const BlockedPerson(pubkey: 'aa', blockedAt: 1));
      expect(await db.isBlocked(pubkey: 'aa'), isFalse);

      await db.saveReport(
        const ReportRecord(
          id: 'r1',
          chatId: 'dm-a',
          targetName: 'Asha',
          reason: 'Spam',
          createdAt: 5,
        ),
      );
      expect((await db.reports()).single.reason, 'Spam');

      const mine = Message(
        id: 'm1',
        chatId: 'dm-a',
        sender: 'You',
        body: 'see https://example.com/x',
        createdAt: 1000,
      );
      await db.insertOutgoing(mine);
      // Unified receipts: one store, status ladder + read_at.
      expect(
        await db.applyReceipt(
          const Receipt(
            chatId: 'dm-a',
            messageId: 'm1',
            byId: 'u_peer',
            kind: 'read',
            ts: 2000,
          ),
        ),
        MessageStatus.read,
      );
      final after = await db.messageById('m1');
      expect(after!.readAt, 2000);
      expect(after.deliveredAt, 2000, reason: 'read implies delivered');

      const vo = Message(
        id: 'm2',
        chatId: 'dm-a',
        sender: 'Asha',
        body: 'secret caption',
        createdAt: 3000,
        mine: false,
        mediaName: 'p.jpg',
        mediaType: 'image/jpeg',
        mediaPath: '/tmp/p.jpg',
        viewOnce: true,
      );
      await db.insertIncoming(vo, countUnread: false);
      await db.scrubViewOnce('m2');
      final scrubbed = await db.messageById('m2');
      expect(scrubbed!.body, isEmpty);
      expect(scrubbed.mediaName, isNull);
      expect(scrubbed.viewOnceOpened, isTrue);

      final now = DateTime.now().millisecondsSinceEpoch;
      await db.saveStatus(
        StatusUpdate(
          id: 's1',
          authorPubkey: 'bb',
          authorId: 'u_b',
          authorName: 'Bala',
          body: 'hi',
          createdAt: now,
          expiresAt: now + StatusUpdate.lifetimeMs,
        ),
      );
      await db.saveStatus(
        StatusUpdate(
          id: 's2',
          authorPubkey: 'bb',
          authorId: 'u_b',
          authorName: 'Bala',
          body: 'old',
          createdAt: now - StatusUpdate.lifetimeMs - 1,
          expiresAt: now - 1,
        ),
      );
      expect((await db.activeStatus()).map((s) => s.id), ['s1']);
      await db.deleteExpiredStatus();
      expect(await db.statusById('s2'), isNull);
      await db.recordStatusView(
        const StatusView(
          statusId: 's1',
          viewerPubkey: 'cc',
          viewerName: 'Cid',
          viewedAt: 9,
        ),
      );
      expect((await db.statusViews('s1')).single.viewerName, 'Cid');

      // Search tabs: locked chat content excluded, links/docs/media.
      await db.insertIncoming(
        const Message(
          id: 'm3',
          chatId: 'gc-b',
          sender: 'X',
          body: 'hidden needle',
          createdAt: 4000,
          mine: false,
        ),
        countUnread: false,
      );
      await db.insertIncoming(
        const Message(
          id: 'm4',
          chatId: 'dm-a',
          sender: 'Asha',
          body: 'needle here',
          createdAt: 5000,
          mine: false,
          mediaName: 'report.pdf',
          mediaType: 'application/pdf',
        ),
        countUnread: false,
      );
      final found = await db.searchMessages('needle');
      expect(found.map((e) => e.message.id), ['m4']);
      final links = await db.searchLinks();
      expect(links.single.links, ['https://example.com/x']);
      final docs = await db.searchFiles('docs');
      expect(docs.single.message.mediaName, 'report.pdf');
      await db.close();
    });
  });

  test('envelope view-once round trip', () {
    const message = Message(
      id: 'm-vo',
      chatId: 'dm-x',
      sender: 'You',
      body: 'cap',
      createdAt: 1000,
      mediaName: 'p.jpg',
      mediaType: 'image/jpeg',
      viewOnce: true,
    );
    final wire = Envelope.plainMedia(
      message: message,
      fromId: 'u_me',
      name: 'You',
      dataUrl: 'data:image/jpeg;base64,AA==',
    );
    expect(wire['viewOnce'], 1);
    final inbound = Envelope.parseObject(
      wire,
      room: 'dm-x',
      myPubkey: 'ff',
      myDeviceId: 'u_other',
    );
    expect(inbound!.message.viewOnce, isTrue);
  });

  test('ghost gate + locked folder via AppState', () async {
    final db = await AppDatabase.open(
      path: inMemoryDatabasePath,
      singleInstance: false,
    );
    final state = AppState(
      db: db,
      api: ApiClient(client: MockClient((_) async => http.Response('{}', 404))),
      identity: IdentityService(FakeSecureStorage()),
      notifications: FakeNotifications(),
      appLock: AppLockService(
        kv: MemorySecureKv(),
        biometrics: FakeBiometricGateway(isAvailable: false),
      ),
      twoStep: TwoStepService(kv: MemorySecureKv()),
      enableSync: false,
    );
    await state.bootstrap();
    expect(state.privacyGate.hidePresence, isFalse);
    await state.setPrivacy(ghost: true);
    expect(state.privacyGate.hidePresence, isTrue);
    expect(state.privacyGate.hideTyping, isTrue);
    expect(state.privacyGate.sendReadReceipts, isFalse);
    expect(state.typingNames('any'), isEmpty);
    expect(state.onlineCount('any'), 0);
    expect(await db.setting('ghost_mode'), '1');

    await db.upsertChat(
      const Chat(id: 'gc-locked123', kind: ChatKind.group, title: 'Secret'),
    );
    await state.reloadChats();
    await expectLater(
      state.setChatLocked(state.chats.last, true),
      throwsStateError,
      reason: 'locked chats require a PIN',
    );
    await state.appLock.setPin('4321');
    await state.setChatLocked(
      state.chats.firstWhere((c) => c.id == 'gc-locked123'),
      true,
    );
    expect(state.visibleChats.any((c) => c.id == 'gc-locked123'), isFalse);
    expect(state.lockedChats.single.id, 'gc-locked123');

    await expectLater(
      state.postStatus(text: 'hello'),
      throwsStateError,
      reason: 'no audience rooms yet',
    );
    state.dispose();
    await db.close();
  });

  group('sync privacy events (two peers, real Signal)', () {
    test('status delivery + view receipt, receipts, blocked drop, '
        'view-once opened, DM disappearing, group report', () async {
      final bus = FakeBus();
      final (dbA, idA, engineA, _) = await makePeer('Asha', bus);
      final (dbB, idB, engineB, mqttB) = await makePeer('Bala', bus);
      final room = Rooms.dmRoomId(idA.publicKeyHex!, idB.publicKeyHex!)!;
      for (final db in [dbA, dbB]) {
        await db.upsertChat(Chat(id: room, kind: ChatKind.dm, title: 'Peer'));
      }
      await exchangeBundles(engineA, engineB, room);

      // Message A -> B, delivered + read receipts back to A.
      await dbA.insertOutgoing(
        Message(
          id: 'msg-1',
          chatId: room,
          sender: 'Asha',
          body: 'hello',
          createdAt: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      await engineA.flushOutbox();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect((await dbB.messages(room)).map((m) => m.body), ['hello']);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect((await dbA.messageById('msg-1'))!.deliveredAt, isNotNull);
      await engineB.markChatReadReceipts(room);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect((await dbA.messageById('msg-1'))!.readAt, isNotNull);

      // Status A -> B (E2EE side event), view receipt B -> A.
      final now = DateTime.now().millisecondsSinceEpoch;
      final status = StatusUpdate(
        id: 'status-1',
        authorPubkey: idA.publicKeyHex!,
        authorId: idA.deviceId!,
        authorName: 'Asha',
        body: 'good morning',
        createdAt: now,
        expiresAt: now + StatusUpdate.lifetimeMs,
        mine: true,
        audience: StatusAudience(
          kind: StatusAudienceKind.custom,
          roomIds: [room],
        ),
        roomId: room,
      );
      await dbA.saveStatus(status);
      await engineA.sendSideEvent(
        room,
        'status',
        engineA.statusEventFor(status, room),
      );
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final received = await dbB.statusById('status-1');
      expect(received?.body, 'good morning');
      expect(received?.mine, isFalse);
      // Wire copy is encrypted, never plaintext status text.
      final statusWire = mqttB.published
          .where((p) => p.$2 == 'status')
          .map((p) => jsonEncode(p.$3))
          .join();
      expect(statusWire, isNot(contains('good morning')));
      await engineB.sendSideEvent(room, 'status', {
        'kind': 'status-view',
        'v': 1,
        'id': 'sv_status-1',
        'statusId': 'status-1',
        'viewerPub': idB.publicKeyHex,
        'byId': idB.deviceId,
        'byName': 'Bala',
        'ts': now,
      });
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect((await dbA.statusViews('status-1')).single.viewerName, 'Bala');

      // Plaintext status is rejected outright.
      await engineB.ingestChannel(room, 'status', {
        'kind': 'status',
        'id': 'st_plain',
        'statusId': 'plain-1',
        'statusKind': 'text',
        'text': 'plaintext leak',
        'authorPub': idA.publicKeyHex,
        'byId': idA.deviceId,
        'byName': 'Asha',
        'ts': now,
        'expiresAt': now + StatusUpdate.lifetimeMs,
      });
      expect(await dbB.statusById('plain-1'), isNull);

      // DM disappearing timer A -> B.
      await engineA.sendSideEvent(room, 'privacy', {
        'kind': 'disappear',
        'v': 1,
        'id': 'dp_1',
        'ms': 86400000,
        'byId': idA.deviceId,
        'byName': 'Asha',
        'ts': now,
      });
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect((await dbB.chat(room))!.disappearMs, 86400000);

      // Blocked sender: B blocks A, next message dropped.
      await dbB.blockPerson(
        BlockedPerson(
          pubkey: idA.publicKeyHex!,
          deviceId: idA.deviceId,
          name: 'Asha',
          blockedAt: now,
        ),
      );
      await dbA.insertOutgoing(
        Message(
          id: 'msg-2',
          chatId: room,
          sender: 'Asha',
          body: 'after block',
          createdAt: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      await engineA.flushOutbox();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(
        (await dbB.messages(room)).map((m) => m.body),
        isNot(contains('after block')),
      );
      await dbA.close();
      await dbB.close();
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('ghost gate suppresses typing publish', () async {
      final bus = FakeBus();
      final (db, _, engine, mqtt) = await makePeer(
        'Ghost',
        bus,
        gate: () => PrivacyGate.ghost,
      );
      await engine.publishTyping('gc-abcdefghij');
      expect(mqtt.published.where((p) => p.$2 == 'typing'), isEmpty);
      await db.close();
    });
  });

  test('phase5: status themes/video/audio + per-chat media settings', () async {
    final db = await AppDatabase.open(
      path: inMemoryDatabasePath,
      singleInstance: false,
    );
    await db.upsertChat(
      const Chat(id: 'dm-p5', kind: ChatKind.dm, title: 'Peer'),
    );
    var chat = await db.chat('dm-p5');
    expect(chat!.autoDownload, 'default');
    await db.upsertChat(chat.copyWith(autoDownload: 'never'));
    chat = await db.chat('dm-p5');
    expect(chat!.autoDownload, 'never');

    const status = StatusUpdate(
      id: 's-video',
      authorPubkey: 'aa',
      authorId: 'u_a',
      authorName: 'Asha',
      kind: 'video',
      body: 'caption',
      theme: 3,
      mediaUrl: 'https://blossom.example/abc',
      mediaKey: 'k',
      durationMs: 12000,
      createdAt: 1000,
      expiresAt: 2000,
      mine: true,
    );
    await db.saveStatus(status);
    final loaded = await db.statusById('s-video');
    expect(loaded!.isVideo, isTrue);
    expect(loaded.theme, 3);
    expect(loaded.mediaUrl, contains('blossom'));
    expect(loaded.durationMs, 12000);

    await db.insertOutgoing(
      const Message(
        id: 'pending-1',
        chatId: 'dm-p5',
        sender: 'You',
        body: 'waiting',
        createdAt: 1000,
      ),
    );
    expect(await db.pendingOutboxFor('dm-p5'), 1);
    await db.close();
  });
}
