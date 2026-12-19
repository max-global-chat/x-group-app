import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/data/crypto/signal_crypto.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/transport/nostr_event.dart';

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

class Peer {
  Peer(this.db, this.identity, this.crypto, this.out, this.storage);
  final AppDatabase db;
  final IdentityService identity;
  final SignalCrypto crypto;
  final List<(String, Map<String, dynamic>)> out;
  final FakeSecureStorage storage;
  String get pub => identity.publicKeyHex!;
}

Future<Peer> makePeer() async {
  final db = await AppDatabase.open(
    path: inMemoryDatabasePath,
    singleInstance: false,
  );
  final storage = FakeSecureStorage();
  final identity = IdentityService(storage);
  await identity.ensureIdentity();
  final out = <(String, Map<String, dynamic>)>[];
  final crypto = SignalCrypto(
    db: db,
    identity: identity,
    storage: storage,
    publishChannel: (room, channel, object) async {
      out.add((channel, object));
      return true;
    },
  );
  expect(await crypto.init(), isTrue);
  return Peer(db, identity, crypto, out, storage);
}

/// Deliver everything [from] published to [to], in order.
Future<List<String>> route(String room, Peer from, Peer to) async {
  final items = List.of(from.out);
  from.out.clear();
  final statuses = <String>[];
  for (final (channel, object) in items) {
    statuses.add(switch (channel) {
      'keybundle' => await to.crypto.ingestBundle(room, object),
      'keydist' => await to.crypto.ingestKeyDist(room, object),
      'keyreq' => await to.crypto.ingestKeyReq(room, object),
      _ => 'skip',
    });
  }
  return statuses;
}

Map<String, dynamic> inner(Peer from, String room, String id, String text) => {
  'v': 1,
  'id': id,
  'type': 'text',
  'text': text,
  'fromId': from.identity.deviceId,
  'name': 'Peer',
  'code': '',
  'country': '',
  'ts': 1797624000000,
  '_room': room,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  const room = 'gc-cryptotest';

  test('keyreq heals a locked message', () async {
    final a = await makePeer();
    final b = await makePeer();
    // A encrypts before B is known: no distribution reaches B.
    final envelope = await a.crypto.encryptObject(
      room,
      inner(a, room, 'm1', 'heal me'),
    );
    expect(envelope, isNotNull);
    expect(await b.crypto.decryptEnvelope(room, envelope!), isNull);

    // B asks (signed keyreq + bundle), A answers with distribution.
    expect(
      await b.crypto.requestKeys(room, a.pub, dist: envelope['dist'] as String),
      isTrue,
    );
    final aStatuses = await route(room, b, a);
    expect(aStatuses, contains('answered'));
    final bStatuses = await route(room, a, b);
    expect(bStatuses, contains('ok'));
    final plain = await b.crypto.decryptEnvelope(room, envelope);
    expect(plain?['text'], 'heal me');
    await a.db.close();
    await b.db.close();
  });

  test(
    'rotation changes dist, old messages still decrypt, archive bounded',
    () async {
      final a = await makePeer();
      final b = await makePeer();
      await a.crypto.publishBundle(room);
      await route(room, a, b);
      await b.crypto.publishBundle(room);
      await route(room, b, a);
      await route(room, a, b);

      final env1 = await a.crypto.encryptObject(
        room,
        inner(a, room, 'm1', 'one'),
      );
      await route(room, a, b);
      expect((await b.crypto.decryptEnvelope(room, env1!))?['text'], 'one');

      expect(await a.crypto.rotateNow(room), isTrue);
      await route(room, a, b);
      final env2 = await a.crypto.encryptObject(
        room,
        inner(a, room, 'm2', 'two'),
      );
      expect(env2!['dist'], isNot(env1['dist']));
      await route(room, a, b);
      expect((await b.crypto.decryptEnvelope(room, env2))?['text'], 'two');

      // Archive bound: 35 rotations keep at most 30 archived dists.
      for (var i = 0; i < 35; i++) {
        await a.crypto.rotateNow(room);
        a.out.clear();
      }
      final rows = await a.db.raw.query(
        'signal_archive',
        where: 'room = ?',
        whereArgs: [room],
      );
      expect(rows.length, lessThanOrEqualTo(30));
      await a.db.close();
      await b.db.close();
    },
  );

  test('duplicate keydist (MQTT+relay) dedupes, diagnostics clean', () async {
    final a = await makePeer();
    final b = await makePeer();
    final dm = Rooms.dmRoomId(a.pub, b.pub)!;
    await a.crypto.publishBundle(dm);
    await route(dm, a, b);
    await b.crypto.publishBundle(dm);
    // B's bundle -> A: A sends distribution to B. Capture it and
    // deliver the SAME keydist object twice (two transports).
    final items = List.of(b.out);
    b.out.clear();
    for (final (channel, object) in items) {
      if (channel == 'keybundle') await a.crypto.ingestBundle(dm, object);
    }
    final dists = a.out.where((e) => e.$1 == 'keydist').toList();
    expect(dists, isNotEmpty);
    final first = await b.crypto.ingestKeyDist(dm, dists.first.$2);
    final second = await b.crypto.ingestKeyDist(dm, dists.first.$2);
    expect(first, 'ok');
    expect(second, 'duplicate');
    expect(b.crypto.keyDistFailed, 0);
    expect(b.crypto.diagnostics, contains('keydist ok/failed: 1/0'));
    await a.db.close();
    await b.db.close();
  });

  test('24h epoch rotates lazily on send', () async {
    final a = await makePeer();
    final env1 = await a.crypto.encryptObject(
      room,
      inner(a, room, 'm1', 'one'),
    );
    await a.db.raw.update(
      'signal_room_keys',
      {
        'dist_ts':
            DateTime.now().millisecondsSinceEpoch - SignalCrypto.epochMs - 1000,
      },
      where: 'room = ?',
      whereArgs: [room],
    );
    final env2 = await a.crypto.encryptObject(
      room,
      inner(a, room, 'm2', 'two'),
    );
    expect(env2!['dist'], isNot(env1!['dist']));
    await a.db.close();
  });

  test('identity + records survive a restart (durable stores)', () async {
    final a = await makePeer();
    final b = await makePeer();
    await a.crypto.publishBundle(room);
    await route(room, a, b);
    await b.crypto.publishBundle(room);
    await route(room, b, a);
    await route(room, a, b);
    final env1 = await a.crypto.encryptObject(
      room,
      inner(a, room, 'm1', 'one'),
    );
    await route(room, a, b);
    expect((await b.crypto.decryptEnvelope(room, env1!))?['text'], 'one');

    // New SignalCrypto over the same DB + secure storage = restart:
    // identity, session and sender-key records reload from disk.
    final env2 = await a.crypto.encryptObject(
      room,
      inner(a, room, 'm2', 'two'),
    );
    await route(room, a, b);
    final restarted = SignalCrypto(
      db: b.db,
      identity: b.identity,
      storage: b.storage,
    );
    expect(await restarted.init(), isTrue);
    expect((await restarted.decryptEnvelope(room, env2!))?['text'], 'two');
    await a.db.close();
    await b.db.close();
  });
}
