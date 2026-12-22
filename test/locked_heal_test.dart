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

  /// Channels to drop (simulate a lost keydist leg).
  final dropChannels = <String>{};
  void deliver(
    FakeMqtt from,
    String room,
    String channel,
    Map<String, dynamic> object,
  ) {
    if (dropChannels.contains(channel)) return;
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

  /// When true, asks report "not sent" (debounced / publish
  /// failed) exactly like SignalCrypto.requestKeys.
  bool failAsks = false;
  int decryptCalls = 0;

  /// When set, decryptEnvelope returns this inner object
  /// (the sender key has landed).
  Map<String, dynamic>? decryptInner;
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
    return !failAsks;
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
  ) async {
    decryptCalls++;
    return decryptInner;
  }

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

  test('first heal retry asks current dist, then alternates', () async {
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
    // The ingest ask already named the exact dist; the first
    // heal retry must ask for the current distribution (the
    // shape a sender whose archive lost dist-old answers),
    // not repeat the exact-dist ask into the debounce.
    expect(crypto.asks.map((a) => a.$3).toList(), ['dist-old']);
    await engine.retryLocked(requestKeys: true, room: room);
    await engine.retryLocked(requestKeys: true, room: room);
    await engine.retryLocked(requestKeys: true, room: room);
    expect(crypto.asks.map((a) => a.$3).toList(), [
      'dist-old',
      null,
      'dist-old',
      null,
    ]);
    await engine.dispose();
    await db.close();
  });

  test('a not-sent ask does not consume the alternation shape', () async {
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
    crypto.failAsks = true; // debounced / publish never left
    await engine.retryLocked(requestKeys: true, room: room);
    crypto.failAsks = false;
    await engine.retryLocked(requestKeys: true, room: room);
    await engine.retryLocked(requestKeys: true, room: room);
    // The failed current-dist ask is retried, not skipped.
    expect(crypto.asks.map((a) => a.$3).toList(), [null, null, 'dist-old']);
    await engine.dispose();
    await db.close();
  });

  test(
    'new pending message re-arms exhausted heal; duplicate does not',
    () async {
      final crypto = NeverCrypto();
      final (db, _, engine, _, _) = await makePeer('Bala', crypto: crypto);
      const room = 'gc-abcdefghij';
      await db.upsertChat(
        const Chat(id: room, kind: ChatKind.group, title: 'Family'),
      );
      final senderPub = Secp256k1.publicKeyHex(Secp256k1.generateSecret());
      final now = DateTime.now().millisecondsSinceEpoch;
      // Older message already readable in the same thread.
      await db.insertIncoming(
        Message(
          id: 'msg-old',
          chatId: room,
          sender: 'Asha',
          body: 'older readable',
          createdAt: now - 60000,
          mine: false,
          senderPubkey: senderPub,
        ),
        countUnread: false,
      );
      Map<String, dynamic> envelope(String id) => {
        'v': 2,
        'enc': 1,
        'id': id,
        'from': senderPub,
        'dist': 'dist-new',
        'room': room,
        'skm': 'AAAA',
        'ts': now,
        'push': 1,
      };
      await engine.ingestObject(room, envelope('msg-pending-1'));
      // Earlier heal episode exhausted its bounded budget.
      engine.debugSetHealAttempts(room, SyncEngine.healMaxAttempts);
      // Duplicate delivery of the same pending row: no re-arm.
      await engine.ingestObject(room, envelope('msg-pending-1'));
      expect(engine.healAttemptsFor(room), SyncEngine.healMaxAttempts);
      // A genuinely new pending message: fresh heal episode.
      await engine.ingestObject(room, envelope('msg-pending-2'));
      expect(engine.healAttemptsFor(room), 0);
      final bodies = (await db.messages(room)).map((m) => m.body).toList();
      expect(bodies, contains('older readable'));
      expect(bodies.where((b) => b == Message.pendingBody), hasLength(2));
      expect(bodies.join(), isNot(contains('Locked')));
      await engine.dispose();
      await db.close();
    },
  );

  test('global retry unlock clears the room heal budget', () async {
    final crypto = NeverCrypto();
    final (db, _, engine, _, _) = await makePeer('Bala', crypto: crypto);
    const room = 'gc-abcdefghij';
    await db.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Family'),
    );
    final senderPub = Secp256k1.publicKeyHex(Secp256k1.generateSecret());
    final now = DateTime.now().millisecondsSinceEpoch;
    await engine.ingestObject(room, {
      'v': 2,
      'enc': 1,
      'id': 'msg-pending',
      'from': senderPub,
      'dist': 'dist-1',
      'room': room,
      'skm': 'AAAA',
      'ts': now,
      'push': 1,
    });
    engine.debugSetHealAttempts(room, SyncEngine.healMaxAttempts);
    // Sender key lands; the 60s bundle-timer global retry
    // (room == null) unlocks it.
    crypto.decryptInner = {
      'v': 1,
      'id': 'msg-pending',
      'type': 'text',
      'text': 'readable at last',
      'fromId': 'u_sender',
      'name': 'Asha',
      'code': 'ABCD',
      'country': '',
      'ts': now,
      '_room': room,
    };
    await engine.retryLocked(requestKeys: true);
    final unlocked = (await db.messages(room)).single;
    expect(unlocked.locked, isFalse);
    expect(unlocked.body, 'readable at last');
    expect(engine.healAttemptsFor(room), 0);
    expect(engine.lastLockedCount, 0);
    await engine.dispose();
    await db.close();
  });

  test('keydist in another room retries this sender pending rows', () async {
    final crypto = NeverCrypto();
    final (db, _, engine, _, _) = await makePeer('Bala', crypto: crypto);
    const roomA = 'gc-abcdefghij';
    const roomB = 'gc-klmnopqrst';
    await db.upsertChat(
      const Chat(id: roomA, kind: ChatKind.group, title: 'A'),
    );
    await db.upsertChat(
      const Chat(id: roomB, kind: ChatKind.group, title: 'B'),
    );
    final senderPub = Secp256k1.publicKeyHex(Secp256k1.generateSecret());
    await engine.ingestObject(roomA, {
      'v': 2,
      'enc': 1,
      'id': 'msg-pending',
      'from': senderPub,
      'dist': 'dist-1',
      'room': roomA,
      'skm': 'AAAA',
      'ts': DateTime.now().millisecondsSinceEpoch,
      'push': 1,
    });
    final before = crypto.decryptCalls;
    await engine.ingestChannel(roomB, 'keydist', {
      'to': 'me',
      'from': senderPub,
      'dist': 'dist-1',
      'room': roomB,
    });
    expect(
      crypto.decryptCalls,
      greaterThan(before),
      reason: 'pending row in room A retried when the key landed',
    );
    await engine.dispose();
    await db.close();
  });

  test('resumeHeal re-asks for pending rows after reopen', () async {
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
      'dist': 'dist-1',
      'room': room,
      'skm': 'AAAA',
      'ts': DateTime.now().millisecondsSinceEpoch,
      'push': 1,
    });
    crypto.asks.clear();
    await engine.resumeHeal();
    expect(crypto.asks, hasLength(1));
    expect(crypto.asks.single.$1, room);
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

  test(
    'existing contact, rotated key, lost keydist: new DM heals readable',
    () async {
      final bus = FakeBus();
      final (dbA, idA, engineA, _, _) = await makePeer('Asha', bus: bus);
      final (dbB, idB, engineB, notifB, _) = await makePeer('Bala', bus: bus);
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
      Future<void> send(String id, String body) async {
        await dbA.insertOutgoing(
          Message(
            id: id,
            chatId: room,
            sender: 'Asha',
            body: body,
            createdAt: DateTime.now().millisecondsSinceEpoch,
          ),
        );
        await engineA.flushOutbox();
      }

      // Older DM readable: key exchange established.
      await send('msg-old', 'older readable');
      var received = await dbB.messages(room);
      for (
        var i = 0;
        i < 100 && (received.isEmpty || received.last.locked);
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        if (received.isNotEmpty && received.last.locked) {
          await engineB.healRoom(room);
        }
        received = await dbB.messages(room);
      }
      expect(received.last.body, 'older readable');
      expect(received.last.locked, isFalse);

      // Sender rotates (24h epoch / stale session) and the
      // keydist leg is lost: the new DM files pending while
      // the older one stays readable — the reported shape.
      bus.dropChannels.add('keydist');
      await (engineA.crypto as SignalCrypto).rotateNow(room);
      await send('msg-new', 'new after rotation');
      received = await dbB.messages(room);
      for (var i = 0; i < 50 && received.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        received = await dbB.messages(room);
      }
      expect(received, hasLength(2));
      expect(received.first.body, 'older readable');
      expect(received.last.locked, isTrue);
      expect(received.last.body, Message.pendingBody);
      expect(received.last.body, isNot(contains('Locked')));

      // Leg restored: heal asks by name, sender answers, the
      // same row unlocks in place with no manual retry.
      bus.dropChannels.remove('keydist');
      for (var i = 0; i < 100 && received.last.locked; i++) {
        await engineB.healRoom(room);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        received = await dbB.messages(room);
      }
      expect(received.last.locked, isFalse);
      expect(received.last.body, 'new after rotation');
      expect((await dbB.chat(room))!.lastMessage, 'new after rotation');
      expect(
        notifB.shown.map((n) => n.$3),
        isNot(contains(contains('Locked'))),
      );
      await Future<void>.delayed(const Duration(seconds: 2));
      await engineA.dispose();
      await engineB.dispose();
      await dbA.close();
      await dbB.close();
    },
  );
}
