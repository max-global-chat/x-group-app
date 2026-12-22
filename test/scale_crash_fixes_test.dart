import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/gallery_saver.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/media_store.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/privacy/privacy_models.dart';
import 'package:x_group_app/data/transport/blossom_client.dart';
import 'package:x_group_app/data/transport/envelope.dart';
import 'package:x_group_app/data/transport/mqtt_transport.dart';
import 'package:x_group_app/data/transport/secp256k1.dart';
import 'package:x_group_app/data/transport/sync_engine.dart';
import 'package:x_group_app/main.dart';

class FakeNotifications extends NotificationService {
  final shown = <String>[];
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
  }) async => shown.add(chatId);
  @override
  Future<void> cancelForChat(String chatId) async {}
  @override
  Future<void> setBadge(int count) async {}
}

class FakeMqtt implements MqttTransport {
  final controller =
      StreamController<(String, String, Map<String, dynamic>)>.broadcast();
  final published = <(String, String)>[];
  @override
  Stream<(String, String, Map<String, dynamic>)> get inbound =>
      controller.stream;
  @override
  bool get connected => false;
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
    published.add((room, channel));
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
  Future<bool> publishTopic(String topic, Map<String, dynamic> object) async =>
      true;
  @override
  set onConnected(void Function()? callback) {}
  @override
  Future<void> dispose() => controller.close();
}

class FakeCrypto implements CryptoService {
  final inners = <String, Map<String, dynamic>>{};
  int encryptCalls = 0;
  Completer<void>? encryptGate;
  final encryptEntered = Completer<void>();
  @override
  bool get isReady => true;
  @override
  bool get isSignalBacked => false;
  @override
  Future<bool> init() async => true;
  @override
  Future<bool> publishBundle(String room) async => true;
  @override
  Future<String> ingestBundle(String room, Map<String, dynamic> event) async =>
      'ok';
  @override
  Future<String> ingestKeyDist(
    String room,
    Map<String, dynamic> object, {
    String? authorPubkey,
  }) async => 'ok';
  @override
  Future<String> ingestKeyReq(String room, Map<String, dynamic> event) async =>
      'ok';
  @override
  Future<bool> requestKeys(
    String room,
    String senderPub, {
    String? dist,
  }) async => true;
  @override
  Future<Map<String, dynamic>?> encryptObject(
    String room,
    Map<String, dynamic> object,
  ) async {
    encryptCalls++;
    if (!encryptEntered.isCompleted) encryptEntered.complete();
    final gate = encryptGate;
    if (gate != null) await gate.future;
    return {...object, 'v': 2, 'enc': 1};
  }

  @override
  Future<Map<String, dynamic>?> decryptEnvelope(
    String room,
    Map<String, dynamic> envelope,
  ) async => inners[envelope['id']];
  @override
  Future<List<String>> knownMembers(String room) async => const [];
  @override
  Future<void> purgeRoomMember(
    String room, {
    String? pubkey,
    String? deviceId,
  }) async {}
}

Future<(AppDatabase, IdentityService)> makeDbIdentity() async {
  FlutterSecureStorage.setMockInitialValues({});
  final db = await AppDatabase.open(
    path: inMemoryDatabasePath,
    singleInstance: false,
  );
  final identity = IdentityService();
  await identity.ensureIdentity();
  return (db, identity);
}

SyncEngine makeEngine(
  AppDatabase db,
  IdentityService identity,
  FakeNotifications notif, {
  ApiClient? api,
  FakeCrypto? crypto,
  FakeMqtt? mqtt,
}) => SyncEngine(
  db: db,
  api:
      api ??
      ApiClient(
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({'ok': true, 'messages': [], 'next': 0}),
            200,
          ),
        ),
      ),
  identity: identity,
  notifications: notif,
  profile: () => const Profile(displayName: 'Bala', username: 'bala1'),
  mqtt: mqtt ?? FakeMqtt(),
  crypto: crypto ?? FakeCrypto(),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test(
    'concurrent pullRoom: alerts defer until last pull, then show once',
    () async {
      final (db, identity) = await makeDbIdentity();
      const roomA = 'gc-aaaaaaaaaa';
      const roomB = 'gc-bbbbbbbbbb';
      for (final room in [roomA, roomB]) {
        await db.upsertChat(Chat(id: room, kind: ChatKind.group, title: room));
      }
      final senderSecret = Secp256k1.generateSecret();
      final senderPub = Secp256k1.publicKeyHex(senderSecret);
      final now = DateTime.now().millisecondsSinceEpoch;
      Future<Map<String, dynamic>> signed(String room, String id) async =>
          (await Envelope.signedEvent(
            secret: senderSecret,
            room: room,
            object: {
              'v': 2,
              'enc': 1,
              'id': id,
              'from': senderPub,
              'dist': 'dist-1',
              'room': room,
              'skm': 'AAAA',
              'ts': now,
              'push': 1,
            },
          )).toJson();
      final events = {
        roomA: await signed(roomA, 'msg-a'),
        roomB: await signed(roomB, 'msg-b'),
      };
      final crypto = FakeCrypto();
      for (final (room, id) in [(roomA, 'msg-a'), (roomB, 'msg-b')]) {
        crypto.inners[id] = {
          'v': 1,
          'id': id,
          'type': 'text',
          'text': 'hello $id',
          'name': 'Asha',
          'fromId': 'dev-asha',
          'ts': now,
          '_room': room,
        };
      }
      // Room B's pull blocks until released; room A answers at once.
      final gateB = Completer<void>();
      final served = <String>{};
      final api = ApiClient(
        client: MockClient((request) async {
          if (request.method == 'GET' &&
              request.url.path.endsWith('/messages')) {
            final room = request.url.queryParameters['room']!;
            if (room == roomB && !gateB.isCompleted) await gateB.future;
            final first = served.add(room);
            return http.Response(
              jsonEncode({
                'ok': true,
                'messages': first ? [events[room]] : [],
                'next': first ? 7 : 7,
              }),
              200,
            );
          }
          return http.Response('{"ok":true}', 200);
        }),
      );
      final notif = FakeNotifications();
      final engine = makeEngine(db, identity, notif, api: api, crypto: crypto);

      final pullA = engine.pullRoom(roomA);
      final pullB = engine.pullRoom(roomB);
      // A finishes while B is still in flight: its alert must
      // stay deferred (old bool code flushed + un-deferred here).
      expect(await pullA, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(notif.shown, isEmpty, reason: 'B still pulling: no flush yet');

      gateB.complete();
      expect(await pullB, isTrue);
      expect(notif.shown.toSet(), {roomA, roomB});
      expect(notif.shown, hasLength(2), reason: 'each room alerts once');

      // Deferral must be fully released afterwards (old code left
      // it stuck on, swallowing every later alert): a fresh
      // message in A alerts normally.
      crypto.inners['msg-a2'] = {
        'v': 1,
        'id': 'msg-a2',
        'type': 'text',
        'text': 'again',
        'name': 'Asha',
        'fromId': 'dev-asha',
        'ts': now + 1000,
        '_room': roomA,
      };
      events[roomA] = await signed(roomA, 'msg-a2');
      served.remove(roomA);
      await db.setSetting('sync_cursor:$roomA', '0');
      expect(await engine.pullRoom(roomA), isTrue);
      expect(notif.shown.where((r) => r == roomA), hasLength(2));
      await engine.dispose();
      await db.close();
    },
  );

  test(
    'flushOutbox single-flight: concurrent calls publish each row once',
    () async {
      final (db, identity) = await makeDbIdentity();
      const room = 'gc-aaaaaaaaaa';
      await db.upsertChat(
        const Chat(id: room, kind: ChatKind.group, title: 'F'),
      );
      Message outgoing(String id, int at) => Message(
        id: id,
        chatId: room,
        sender: 'Bala',
        body: 'hi $id',
        createdAt: at,
        mine: true,
        status: MessageStatus.pending,
      );
      final now = DateTime.now().millisecondsSinceEpoch;
      await db.insertOutgoing(outgoing('out-1', now));
      final crypto = FakeCrypto()..encryptGate = Completer<void>();
      final mqtt = FakeMqtt();
      final engine = makeEngine(
        db,
        identity,
        FakeNotifications(),
        crypto: crypto,
        mqtt: mqtt,
      );

      final flush1 = engine.flushOutbox();
      await crypto.encryptEntered.future;
      // Second caller joins the in-flight flush instead of
      // snapshotting the same row and publishing it again.
      final flush2 = engine.flushOutbox();
      // Enqueued mid-flush: the queued extra pass must send it.
      await db.insertOutgoing(outgoing('out-2', now + 1));
      final flush3 = engine.flushOutbox();
      crypto.encryptGate!.complete();
      await Future.wait([flush1, flush2, flush3]);

      expect(crypto.encryptCalls, 2, reason: 'one encrypt per message');
      expect(mqtt.published.where((p) => p.$1 == room), hasLength(2));
      expect(await db.pendingOutbox(), isEmpty);
      expect((await db.messageById('out-1'))!.status, MessageStatus.sent);
      expect((await db.messageById('out-2'))!.status, MessageStatus.sent);
      await engine.dispose();
      await db.close();
    },
  );

  test('empty pull + empty flush complete cleanly, twice', () async {
    // Regression: with nothing pending, the notification flush
    // body completes synchronously; the single-flight slot
    // must not throw or go stale and swallow later work.
    final (db, identity) = await makeDbIdentity();
    const room = 'gc-aaaaaaaaaa';
    await db.upsertChat(const Chat(id: room, kind: ChatKind.group, title: 'F'));
    final engine = makeEngine(db, identity, FakeNotifications());
    await engine.flushOutbox();
    await engine.flushOutbox();
    expect(await engine.pullRoom(room), isFalse);
    expect(await engine.pullRoom(room), isFalse);
    await engine.dispose();
    await db.close();
  });

  group('gallery byte-copy ceiling', () {
    test('saveBytes refuses over-cap bytes without channel call', () async {
      var calls = 0;
      final channel = MethodChannel('test/gallery');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls++;
            return 'content://x';
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final saver = GallerySaver(channel);
      final big = List<int>.filled(GallerySaver.maxGalleryBytes + 1, 0);
      expect(await saver.saveBytes(bytes: big, fileName: 'v.mp4'), isNull);
      expect(calls, 0);
      expect(
        await saver.saveBytes(bytes: const [1, 2, 3], fileName: 'a.jpg'),
        'content://x',
      );
      expect(calls, 1);
    });

    test('saveFile skips a large file by length, small file saves', () async {
      var calls = 0;
      final channel = MethodChannel('test/gallery2');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls++;
            return 'content://y';
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final dir = await Directory.systemTemp.createTemp('gallery-cap');
      addTearDown(() => dir.delete(recursive: true));
      // Sparse file over the cap: length check must skip it
      // without reading the contents into RAM.
      final big = File('${dir.path}/big.mp4');
      final raf = await big.open(mode: FileMode.write);
      await raf.truncate(GallerySaver.maxGalleryBytes + 1);
      await raf.close();
      final saver = GallerySaver(channel);
      expect(await saver.saveFile(big, fileName: 'big.mp4'), isNull);
      expect(calls, 0);

      final small = File('${dir.path}/small.jpg')
        ..writeAsBytesSync(const [1, 2, 3]);
      expect(await saver.saveFile(small, fileName: 'small.jpg'), 'content://y');
      expect(calls, 1);
      // MediaStore entry point used by the chunked tail.
      final store = MediaStore(dir);
      expect(
        await store.saveExistingToGallery(
          file: big,
          fileName: 'big.mp4',
          gallerySaver: saver,
        ),
        isNull,
      );
      expect(calls, 1, reason: 'large chunked file never byte-copied');
    });
  });

  group('hosted/status download caps', () {
    test('hostedDownloadCap: declared size cannot raise the cap', () {
      const hard = SyncEngine.hostedMaxBytes + 16;
      expect(SyncEngine.hostedMaxBytes, 25 * 1024 * 1024);
      expect(SyncEngine.hostedDownloadCap(0), hard);
      expect(SyncEngine.hostedDownloadCap(-5), hard);
      expect(SyncEngine.hostedDownloadCap(2 * 1024 * 1024 * 1024), hard);
      expect(
        SyncEngine.hostedDownloadCap(1024),
        1024 + 1024 * 1024,
        reason: 'small declared size keeps the tight cap',
      );
      expect(SyncEngine.hostedDownloadCap(SyncEngine.hostedMaxBytes), hard);
    });

    test('status video cap constant + blossom default cap', () {
      expect(StatusUpdate.maxVideoBytes, 25 * 1024 * 1024);
      expect(
        BlossomClient.defaultMaxDownloadBytes,
        StatusUpdate.maxVideoBytes + 16,
      );
    });

    test('blossom download aborts an over-cap body by default', () async {
      final client = BlossomClient(
        client: MockClient.streaming((request, body) async {
          // Declared length over the default cap: rejected
          // before buffering the body.
          return http.StreamedResponse(
            Stream.value(List<int>.filled(1024, 0)),
            200,
            contentLength: BlossomClient.defaultMaxDownloadBytes + 1,
          );
        }),
      );
      expect(await client.download('https://blossom.example.com/x'), isNull);
    });
  });

  testWidgets('startup error UI shows message + working retry', (tester) async {
    var retries = 0;
    await tester.pumpWidget(StartupErrorApp(onRetry: () => retries++));
    expect(find.textContaining('could not open its storage'), findsOneWidget);
    expect(find.textContaining('were not changed'), findsOneWidget);
    await tester.tap(find.text('Try again'));
    expect(retries, 1);
  });
}
