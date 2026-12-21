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
import 'package:x_group_app/data/privacy/privacy_database.dart';
import 'package:x_group_app/data/transport/mqtt_transport.dart';
import 'package:x_group_app/data/transport/nostr_event.dart';
import 'package:x_group_app/data/transport/secp256k1.dart';
import 'package:x_group_app/data/transport/sync_engine.dart';

class FakeNotifications extends NotificationService {
  final shown = <(String, String, String, int)>[];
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
    shown.add((chatId, title, showPreview ? body : 'New message', badgeCount));
  }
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
  final inboxSubs = <String>[];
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
  Future<void> subscribeInbox(String myPub24) async => inboxSubs.add(myPub24);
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

/// Crypto that can never decrypt: records every key ask.
class NeverCrypto implements CryptoService {
  final asks = <(String, String, String?)>[];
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
  }) async {
    asks.add((room, senderPub, dist));
    return true;
  }

  @override
  Future<Map<String, dynamic>?> encryptObject(
    String room,
    Map<String, dynamic> object,
  ) async => null;
  @override
  Future<Map<String, dynamic>?> decryptEnvelope(
    String room,
    Map<String, dynamic> envelope,
  ) async => null;
  @override
  Future<List<String>> knownMembers(String room) async => const [];
  @override
  Future<void> purgeRoomMember(
    String room, {
    String? pubkey,
    String? deviceId,
  }) async {}
}

ApiClient emptyApi() => ApiClient(
  client: MockClient(
    (_) async =>
        http.Response(jsonEncode({'ok': true, 'messages': [], 'next': 0}), 200),
  ),
);

Future<(AppDatabase, IdentityService, SyncEngine, FakeNotifications, FakeMqtt)>
makePeer(String name, {FakeBus? bus, CryptoService? crypto}) async {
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
    api: emptyApi(),
    identity: identity,
    notifications: notifications,
    profile: () => Profile(displayName: name, code: 'ABCD'),
    mqtt: mqtt,
    crypto:
        crypto ?? SignalCrypto(db: db, identity: identity, storage: storage),
  );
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

  test('heal backoff is bounded and monotonic', () {
    final delays = [for (var i = 0; i < 8; i++) SyncEngine.healBackoffMs(i)];
    expect(delays, [2000, 5000, 15000, 30000, 60000, 60000, 60000, 60000]);
  });

  test('pending row: neutral everywhere, unread only when readable', () async {
    final (db, _, engine, notif, _) = await makePeer('Bala');
    const room = 'gc-abcdefghij';
    await db.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Family'),
    );
    final senderPub = Secp256k1.publicKeyHex(Secp256k1.generateSecret());
    await engine.ingestObject(room, {
      'v': 2,
      'enc': 1,
      'id': 'msg-pending',
      'from': senderPub,
      'dist': 'dist-1',
      'room': room,
      'skm': 'AAAA',
      'ts': DateTime.now().millisecondsSinceEpoch,
      'push': 1,
    });
    final pending = (await db.messages(room)).single;
    expect(pending.locked, isTrue);
    expect(pending.body, Message.pendingBody);
    expect((await db.chat(room))!.lastMessage, Message.pendingBody);
    expect((await db.chat(room))!.unread, 0);
    expect(await db.totalUnread(), 0, reason: 'badge counts readable only');
    expect(notif.shown.single.$3, Message.pendingBody);
    expect(notif.shown.single.$4, 0, reason: 'notification badge excludes it');
    // Search never surfaces pending rows.
    expect(await db.searchMessages('Receiving'), isEmpty);
    expect(await db.recentMessages(), isEmpty);

    // Key lands: same row unlocks, unread counts now, preview real.
    await db.unlockMessage(
      Message(
        id: pending.id,
        chatId: room,
        sender: 'Asha',
        body: 'hello at last',
        createdAt: pending.createdAt,
        mine: false,
        senderPubkey: senderPub,
      ),
      countUnread: true,
    );
    final unlocked = (await db.messages(room)).single;
    expect(unlocked.locked, isFalse);
    expect(unlocked.body, 'hello at last');
    expect((await db.chat(room))!.lastMessage, 'hello at last');
    expect(await db.totalUnread(), 1);
    expect(
      (await db.searchMessages('hello at last')).single.message.id,
      'msg-pending',
    );
    await engine.dispose();
    await db.close();
  });

  test('legacy locked label in stored rows never resurfaces', () async {
    final (db, _, engine, _, _) = await makePeer('Bala');
    const room = 'gc-abcdefghij';
    await db.raw.insert('chats', {
      'id': room,
      'kind': 'group',
      'title': 'Family',
      'last_message': 'Locked message',
      'last_at': 1000,
      'unread': 0,
    });
    await db.raw.insert('messages', {
      'id': 'old-1',
      'chat_id': room,
      'sender': 'Asha',
      'body': '🔒 Locked message',
      'created_at': 1000,
      'mine': 0,
      'status': 'sent',
      'locked': 1,
      'envelope_skm': 'AAAA',
    });
    expect((await db.messages(room)).single.body, Message.pendingBody);
    expect((await db.chat(room))!.lastMessage, Message.pendingBody);
    expect(
      AppDatabase.safeSnippet((await db.messages(room)).single),
      Message.pendingBody,
    );
    await engine.dispose();
    await db.close();
  });

  test('keyreq alternates exact dist and current-dist ask', () async {
    final crypto = NeverCrypto();
    final (db, _, engine, _, _) = await makePeer('Bala', crypto: crypto);
    const room = 'gc-abcdefghij';
    await db.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Family'),
    );
    final senderPub = Secp256k1.publicKeyHex(Secp256k1.generateSecret());
    await engine.ingestObject(room, {
      'v': 2,
      'enc': 1,
      'id': 'msg-pending',
      'from': senderPub,
      'dist': 'dist-old',
      'room': room,
      'skm': 'AAAA',
      'ts': DateTime.now().millisecondsSinceEpoch,
      'push': 1,
    });
    crypto.asks.clear();
    await engine.retryLocked(requestKeys: true, room: room);
    await engine.retryLocked(requestKeys: true, room: room);
    await engine.retryLocked(requestKeys: true, room: room);
    expect(crypto.asks.map((a) => a.$3).toList(), [
      'dist-old',
      null,
      'dist-old',
    ]);
    await engine.dispose();
    await db.close();
  });

  test(
    'readable re-send replaces pending placeholder, even across rooms',
    () async {
      final crypto = NeverCrypto();
      final (db, _, engine, _, _) = await makePeer('Bala', crypto: crypto);
      const oldRoom = 'gc-abcdefghij';
      const newRoom = 'gc-klmnopqrst';
      await db.upsertChat(
        const Chat(id: oldRoom, kind: ChatKind.group, title: 'Old'),
      );
      await db.upsertChat(
        const Chat(id: newRoom, kind: ChatKind.group, title: 'New'),
      );
      final senderPub = Secp256k1.publicKeyHex(Secp256k1.generateSecret());
      final now = DateTime.now().millisecondsSinceEpoch;
      await engine.ingestObject(oldRoom, {
        'v': 2,
        'enc': 1,
        'id': 'msg-resent',
        'from': senderPub,
        'dist': 'dist-old',
        'room': oldRoom,
        'skm': 'AAAA',
        'ts': now,
        'push': 1,
      });
      expect((await db.messages(oldRoom)).single.locked, isTrue);
      // Sender re-encrypts / re-sends readable copy, same id.
      await engine.ingestObject(newRoom, {
        'v': 1,
        'id': 'msg-resent',
        'type': 'text',
        'text': 'readable now',
        'fromId': 'u_sender',
        'name': 'Asha',
        'code': 'ABCD',
        'country': '',
        'ts': now,
        '_room': newRoom,
      });
      expect(await db.messages(oldRoom), isEmpty);
      expect((await db.chat(oldRoom))!.lastMessage, '');
      final filed = (await db.messages(newRoom)).single;
      expect(filed.locked, isFalse);
      expect(filed.body, 'readable now');
      expect(await db.totalUnread(), 1);
      await engine.dispose();
      await db.close();
    },
  );

  test(
    'old-identity DM: hello from current identity, no futile keyreq',
    () async {
      final crypto = NeverCrypto();
      final (db, identity, engine, _, mqtt) = await makePeer(
        'Bala',
        crypto: crypto,
      );
      final senderPub = Secp256k1.publicKeyHex(Secp256k1.generateSecret());
      final oldPub = Secp256k1.publicKeyHex(Secp256k1.generateSecret());
      // Room derived from sender + a previous identity of mine.
      final room = Rooms.dmRoomId(senderPub, oldPub)!;
      expect(Rooms.dmParty(room, identity.publicKeyHex!), isFalse);
      await engine.ingestObject(room, {
        'v': 2,
        'enc': 1,
        'id': 'msg-old-id',
        'from': senderPub,
        'dist': 'dist-1',
        'room': room,
        'skm': 'AAAA',
        'ts': DateTime.now().millisecondsSinceEpoch,
        'push': 1,
      });
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(crypto.asks, isEmpty, reason: 'keyreq in that room is rejected');
      final hellos = mqtt.published.where((p) => p.$2 == 'hello').toList();
      expect(hellos, isNotEmpty);
      expect(hellos.first.$1, 'dm-inbox/${senderPub.substring(0, 24)}');
      expect(hellos.first.$3['from'], identity.publicKeyHex);
      expect(
        hellos.first.$3['room'],
        Rooms.dmRoomId(identity.publicKeyHex!, senderPub),
      );
      await engine.dispose();
      await db.close();
    },
  );

  test('stale hello heals existing DM, never resurrects deleted one', () async {
    final (db, idB, engine, _, mqtt) = await makePeer('Bala');
    final senderPub = Secp256k1.publicKeyHex(Secp256k1.generateSecret());
    final room = Rooms.dmRoomId(idB.publicKeyHex!, senderPub)!;
    final staleTs = DateTime.now().millisecondsSinceEpoch - 48 * 60 * 60 * 1000;
    Map<String, dynamic> hello() => {
      'v': 1,
      'from': senderPub,
      'fromId': 'u_sender',
      'name': 'Asha',
      'code': 'ABCD',
      'room': room,
      'ts': staleTs,
    };
    await engine.ingestChannel('dm-inbox/x', 'hello', hello());
    expect(await db.chat(room), isNull, reason: 'no resurrection');
    await db.upsertChat(
      Chat(id: room, kind: ChatKind.dm, title: 'Asha', peerPubkey: senderPub),
    );
    await engine.crypto.init();
    mqtt.published.clear();
    await engine.ingestChannel('dm-inbox/x', 'hello', hello());
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(
      mqtt.published.where((p) => p.$2 == 'keybundle'),
      isNotEmpty,
      reason: 'existing DM still announces bundle to heal',
    );
    await engine.dispose();
    await db.close();
  });

  test('inbox subscription follows identity replacement', () async {
    final (db, identity, engine, _, mqtt) = await makePeer('Bala');
    await engine.syncNow();
    expect(mqtt.inboxSubs, [identity.publicKeyHex!.substring(0, 24)]);
    final newSecret = Secp256k1.generateSecret();
    final newHex = newSecret
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    await identity.importIdentity(nostrSkHex: newHex);
    await engine.syncNow();
    expect(mqtt.inboxSubs.last, identity.publicKeyHex!.substring(0, 24));
    expect(mqtt.inboxSubs.toSet(), hasLength(2));
    await engine.dispose();
    await db.close();
  });

  test(
    'first-contact web-style DM to fresh identity auto-heals readable',
    () async {
      final bus = FakeBus();
      final (dbA, idA, engineA, _, _) = await makePeer('Asha', bus: bus);
      final (dbB, idB, engineB, notifB, _) = await makePeer('Bala', bus: bus);
      final room = Rooms.dmRoomId(idA.publicKeyHex!, idB.publicKeyHex!)!;
      // Sender opens DM and sends before receiver knows the room
      // or has exchanged any bundle (fresh Google identity).
      await dbA.upsertChat(
        Chat(
          id: room,
          kind: ChatKind.dm,
          title: 'Bala',
          peerPubkey: idB.publicKeyHex,
        ),
      );
      await engineA.crypto.init();
      await engineB.crypto.init();
      await dbA.insertOutgoing(
        Message(
          id: 'msg-first',
          chatId: room,
          sender: 'Asha',
          body: 'first hello',
          createdAt: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      await engineA.flushOutbox();
      // Receiver files it pending (no sender key yet) or readable
      // if key exchange raced ahead; either way it must end
      // readable with no manual retry and unread counted once.
      var received = await dbB.messages(room);
      for (
        var i = 0;
        i < 100 && (received.isEmpty || received.single.locked);
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        if (received.isNotEmpty && received.single.locked) {
          expect(received.single.body, Message.pendingBody);
          expect(await dbB.totalUnread(), 0);
          await engineB.healRoom(room);
        }
        received = await dbB.messages(room);
      }
      expect(received.single.locked, isFalse);
      expect(received.single.body, 'first hello');
      expect((await dbB.chat(room))!.lastMessage, 'first hello');
      expect(await dbB.totalUnread(), 1);
      expect(
        notifB.shown.map((n) => n.$3),
        isNot(contains(contains('Locked'))),
      );
      // Let in-flight bundle/keydist legs settle before closing
      // the DBs (same guard as sync_test).
      await Future<void>.delayed(const Duration(seconds: 2));
      await engineA.dispose();
      await engineB.dispose();
      await dbA.close();
      await dbB.close();
    },
  );
}
