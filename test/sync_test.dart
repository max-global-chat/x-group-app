import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/crypto/signal_crypto.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/transport/envelope.dart';
import 'package:x_group_app/data/transport/mqtt_transport.dart';
import 'package:x_group_app/data/transport/nostr_event.dart';
import 'package:x_group_app/data/transport/secp256k1.dart';
import 'package:x_group_app/data/transport/sync_engine.dart';

class FakeNotifications extends NotificationService {
  final shown = <(String, String, String)>[];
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
    shown.add((chatId, title, showPreview ? body : 'New message'));
  }
}

/// Shared in-memory MQTT bus: publish on one peer's fake is
/// delivered to every other peer (like a broker topic fan-out).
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
  final publishedChannels = <(String, String, Map<String, dynamic>, bool)>[];
  bool ack = true;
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
    publishedChannels.add((room, channel, object, retain));
    if (ack) bus?.deliver(this, room, channel, object);
    return ack;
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

/// In-memory fake of the Hostinger messages API: verifies the
/// signed event like schnorr.php, stores per room, cursor pull.
class FakeServer {
  final Map<String, List<Map<String, dynamic>>> rooms = {};
  int nextId = 1;

  http.Client get client => MockClient((request) async {
    if (request.method == 'POST' && request.url.path.endsWith('/messages')) {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final room = body['room'] as String;
      final event = NostrEvent.tryParse(body['event']);
      if (event == null || event.tag('g') != room || !await event.verify()) {
        return http.Response('{"ok":false}', 400);
      }
      final rows = rooms.putIfAbsent(room, () => []);
      final content = jsonDecode(event.content) as Map<String, dynamic>;
      if (rows.any((r) => r['mid'] == content['id'])) {
        return http.Response('{"ok":true,"duplicate":true}', 200);
      }
      rows.add({'row': nextId++, 'mid': content['id'], 'event': body['event']});
      return http.Response('{"ok":true,"id":${nextId - 1}}', 201);
    }
    if (request.method == 'GET' && request.url.path.endsWith('/messages')) {
      final room = request.url.queryParameters['room']!;
      final since = int.parse(request.url.queryParameters['since'] ?? '0');
      final rows = (rooms[room] ?? [])
          .where((r) => (r['row'] as int) > since)
          .toList();
      final next = rows.isEmpty ? since : rows.last['row'] as int;
      return http.Response(
        jsonEncode({
          'ok': true,
          'messages': rows.map((r) => r['event']).toList(),
          'next': next,
        }),
        200,
      );
    }
    return http.Response('{"ok":false}', 404);
  });
}

/// Per-peer secure storage (the platform mock is global, which
/// would make two test peers share one Signal identity).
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
}

Future<(AppDatabase, IdentityService, SyncEngine, FakeNotifications, FakeMqtt)>
makePeer(FakeServer server, String name, [FakeBus? bus]) async {
  final db = await AppDatabase.open(
    path: inMemoryDatabasePath,
    singleInstance: false,
  );
  final storage = FakeSecureStorage();
  final identity = IdentityService(storage);
  await identity.ensureIdentity();
  final notifications = FakeNotifications();
  final mqtt = FakeMqtt(bus);
  final engine = SyncEngine(
    db: db,
    api: ApiClient(client: server.client),
    identity: identity,
    notifications: notifications,
    profile: () => Profile(displayName: name, code: 'ABCD'),
    mqtt: mqtt,
    crypto: SignalCrypto(db: db, identity: identity, storage: storage),
  );
  // No engine.start() in tests (timers); wire MQTT inbound by hand.
  mqtt.controller.stream.listen(
    (event) => engine.ingestChannel(event.$1, event.$2, event.$3),
  );
  return (db, identity, engine, notifications, mqtt);
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('group message delivers native -> server -> native, deduped', () async {
    final server = FakeServer();
    final bus = FakeBus();
    final (dbA, _, engineA, _, mqttA) = await makePeer(server, 'Asha', bus);
    final (dbB, _, engineB, notifB, _) = await makePeer(server, 'Bala', bus);
    const room = 'gc-abcdefghij';
    await dbA.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Family'),
    );
    await dbB.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Family'),
    );
    // E2EE key exchange over MQTT: bundles both ways (join
    // rotation is debounced; the first send fans its distribution
    // out to known members before the envelope).
    await engineA.crypto.init();
    await engineB.crypto.init();
    await engineA.crypto.publishBundle(room);
    await engineB.crypto.publishBundle(room);
    await Future<void>.delayed(const Duration(milliseconds: 300));

    const message = Message(
      id: 'msg-1',
      chatId: room,
      sender: 'Asha',
      body: 'hello from native',
      createdAt: 1797624000000,
    );
    await dbA.insertOutgoing(message);
    await engineA.flushOutbox();
    expect(await dbA.pendingOutbox(), isEmpty);
    expect((await dbA.messages(room)).single.status, MessageStatus.sent);
    final sentEnvelope = mqttA.published
        .where((p) => p.$2 == 'messages')
        .single
        .$3;
    expect(sentEnvelope['v'], 2, reason: 'group send is encrypted v2');
    expect(sentEnvelope['skm'], isA<String>());
    expect(
      mqttA.published.any((p) => p.$2 == 'keydist'),
      isTrue,
      reason: 'sender key distributed before ciphertext',
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));

    await engineB.pullRoom(room);
    var received = await dbB.messages(room);
    for (
      var i = 0;
      i < 200 && (received.isEmpty || received.single.locked);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await engineB.retryLocked();
      received = await dbB.messages(room);
    }
    expect(received.single.body, 'hello from native');
    expect(received.single.sender, 'Asha');
    expect(received.single.mine, isFalse);
    expect(await dbB.totalUnread(), 1);
    expect(notifB.shown.single.$3, 'hello from native');

    // Second pull + MQTT copy of the same message: no duplicate,
    // no second unread/notification.
    await engineB.pullRoom(room);
    await engineB.ingestObject(room, sentEnvelope);
    expect(await dbB.messages(room), hasLength(1));
    expect(await dbB.totalUnread(), 1);
    expect(notifB.shown, hasLength(1));
    await Future<void>.delayed(const Duration(seconds: 2));
    await dbA.close();
    await dbB.close();
  });

  test('own signed echo confirms outbox, never unreads', () async {
    final server = FakeServer();
    final (db, identity, engine, notif, _) = await makePeer(server, 'Asha');
    const room = 'gc-abcdefghij';
    await db.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Family'),
    );
    const message = Message(
      id: 'msg-own',
      chatId: room,
      sender: 'Asha',
      body: 'mine',
      createdAt: 1797624000000,
    );
    await db.insertOutgoing(message);
    // The same message lands on the server via another leg/device;
    // pulling it back must confirm, not duplicate or unread.
    final event = await Envelope.signedEvent(
      secret: identity.secret,
      room: room,
      object: Envelope.plainText(
        message: message,
        fromId: identity.deviceId!,
        name: 'Asha',
      ),
    );
    await ApiClient(
      client: server.client,
    ).publishMessage(room: room, event: event.toJson());
    await engine.pullRoom(room);
    expect(await db.pendingOutbox(), isEmpty);
    expect((await db.messages(room)).single.status, MessageStatus.sent);
    expect(await db.totalUnread(), 0);
    expect(notif.shown, isEmpty);
    await db.close();
  });

  test('v2 envelope files pending placeholder + neutral notify', () async {
    final server = FakeServer();
    final (db, identity, engine, notif, _) = await makePeer(server, 'Bala');
    const room = 'gc-abcdefghij';
    await db.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Family'),
    );
    final senderSecret = Secp256k1.generateSecret();
    final senderPub = Secp256k1.publicKeyHex(senderSecret);
    final event = await Envelope.signedEvent(
      secret: senderSecret,
      room: room,
      object: {
        'v': 2,
        'enc': 1,
        'id': 'msg-enc',
        'from': senderPub,
        'dist': 'dist-1',
        'room': room,
        'skm': 'AAAA',
        'ts': 1797624000000,
        'push': 1,
      },
    );
    await ApiClient(
      client: server.client,
    ).publishMessage(room: room, event: event.toJson());
    await engine.pullRoom(room);
    // Invisible until readable: not in chat, no preview.
    expect(await db.messages(room), isEmpty);
    expect((await db.lockedMessages(chatId: room)).single.locked, isTrue);
    expect((await db.chat(room))!.lastMessage, '');
    // Pending rows never count unread/badge until readable.
    expect(await db.totalUnread(), 0);
    expect(notif.shown.single.$3, 'New message');
    expect(identity.publicKeyHex, isNot(senderPub));
    await db.close();
  });

  test('DM send is encrypted v2 and decrypts at the peer', () async {
    final server = FakeServer();
    final bus = FakeBus();
    final (dbA, idA, engineA, _, mqttA) = await makePeer(server, 'Asha', bus);
    final (dbB, idB, engineB, _, _) = await makePeer(server, 'Bala', bus);
    final room = Rooms.dmRoomId(idA.publicKeyHex!, idB.publicKeyHex!)!;
    await dbA.upsertChat(
      Chat(
        id: room,
        kind: ChatKind.dm,
        title: 'Bala',
        peerPubkey: idB.publicKeyHex,
      ),
    );
    await dbB.upsertChat(
      Chat(
        id: room,
        kind: ChatKind.dm,
        title: 'Asha',
        peerPubkey: idA.publicKeyHex,
      ),
    );
    await engineA.crypto.init();
    await engineB.crypto.init();
    await engineA.crypto.publishBundle(room);
    await engineB.crypto.publishBundle(room);
    for (var i = 0; i < 200; i++) {
      final aKnows = await engineA.crypto.knownMembers(room);
      final bKnows = await engineB.crypto.knownMembers(room);
      if (aKnows.contains(idB.publicKeyHex) &&
          bKnows.contains(idA.publicKeyHex)) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }

    await dbA.insertOutgoing(
      Message(
        id: 'msg-dm',
        chatId: room,
        sender: 'Asha',
        body: 'secret hello',
        createdAt: 1000,
      ),
    );
    await engineA.flushOutbox();
    expect(await dbA.pendingOutbox(), isEmpty);
    final envelope = mqttA.published.where((p) => p.$2 == 'messages').single.$3;
    expect(envelope['v'], 2);
    expect(jsonEncode(envelope), isNot(contains('secret hello')));
    expect(jsonEncode(server.rooms), isNot(contains('secret hello')));

    await engineB.pullRoom(room);
    // Key exchange + decrypt are async over the bus; poll briefly.
    var received = await dbB.messages(room);
    for (
      var i = 0;
      i < 200 && (received.isEmpty || received.single.locked);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await engineB.retryLocked();
      received = await dbB.messages(room);
    }
    expect(received.single.body, 'secret hello');
    expect(received.single.locked, isFalse);
    await Future<void>.delayed(const Duration(seconds: 2));
    await dbA.close();
    await dbB.close();
  });

  test('first-contact dmhello creates DM room and announces bundle', () async {
    final server = FakeServer();
    final bus = FakeBus();
    final (dbA, idA, engineA, _, _) = await makePeer(server, 'Asha', bus);
    final (dbB, idB, engineB, _, mqttB) = await makePeer(server, 'Bala', bus);
    final room = Rooms.dmRoomId(idA.publicKeyHex!, idB.publicKeyHex!)!;
    expect(await dbB.chat(room), isNull);
    await engineB.ingestChannel('dm-inbox/x', 'hello', {
      'v': 1,
      'from': idA.publicKeyHex,
      'fromId': idA.deviceId,
      'name': 'Asha',
      'code': 'ABCD',
      'room': room,
      'ts': DateTime.now().millisecondsSinceEpoch,
    });
    final chat = await dbB.chat(room);
    expect(chat, isNotNull);
    expect(chat!.title, 'Asha');
    expect(chat.peerPubkey, idA.publicKeyHex);
    // Bundle announced so the peer can distribute sender keys.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(mqttB.published.where((p) => p.$2 == 'keybundle'), isNotEmpty);
    expect(engineA, isNotNull);
    await dbA.close();
    await dbB.close();
  });

  test('failed flush backs off, stays pending', () async {
    final db = await AppDatabase.open(
      path: inMemoryDatabasePath,
      singleInstance: false,
    );
    FlutterSecureStorage.setMockInitialValues({});
    final identity = IdentityService();
    await identity.ensureIdentity();
    final mqtt = FakeMqtt()..ack = false;
    final engine = SyncEngine(
      db: db,
      api: ApiClient(client: MockClient((_) async => http.Response('{}', 500))),
      identity: identity,
      notifications: FakeNotifications(),
      profile: () => const Profile(displayName: 'Asha'),
      mqtt: mqtt,
    );
    const room = 'gc-abcdefghij';
    await db.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Family'),
    );
    await db.insertOutgoing(
      const Message(
        id: 'msg-fail',
        chatId: room,
        sender: 'Asha',
        body: 'retry me',
        createdAt: 1000,
      ),
    );
    await engine.flushOutbox();
    final rows = await db.pendingOutbox();
    expect(rows, hasLength(1));
    expect(rows.single['attempts'], 1);
    expect(
      (rows.single['next_retry'] as int),
      greaterThan(DateTime.now().millisecondsSinceEpoch),
    );
    expect((await db.messages(room)).single.status, MessageStatus.pending);
    await db.close();
  });
}
