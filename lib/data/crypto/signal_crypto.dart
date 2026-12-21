import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:libsignal/libsignal.dart';
import 'package:sqflite/sqflite.dart';

import '../database.dart';
import '../group_meta.dart';
import '../group_roles.dart';
import '../identity_service.dart';
import '../privacy/privacy_database.dart';
import '../transport/nostr_event.dart';
import 'signal_stores.dart';

/// Signal Sender-Keys E2EE, PWA-protocol compatible. See
/// crypto_service.dart for the wire shapes.
///
/// Every public operation runs through one serialized queue: the
/// load→ratchet→store cycle for sessions and sender keys must
/// never overlap itself (message-key reuse), and key exchange
/// interleaves with encrypt/decrypt. Volume is chat-scale, so a
/// single queue is the safe, simple choice.
class SignalCrypto implements CryptoService {
  SignalCrypto({
    required this.db,
    required this.identity,
    FlutterSecureStorage? storage,
    this.publishChannel,
  }) : _storage = storage ?? const FlutterSecureStorage(),
       _stores = SignalStores(db.raw);

  final AppDatabase db;
  final IdentityService identity;
  final FlutterSecureStorage _storage;
  final SignalStores _stores;

  /// MQTT publish leg, wired by SyncEngine: (room, channel, object).
  Future<bool> Function(String room, String channel, Map<String, dynamic>)?
  publishChannel;

  /// Fired when a known pubkey presents a NEW Signal identity
  /// (reinstall or impersonation) — UI warns + safety number.
  void Function(String pubkey)? onIdentityChanged;

  static const _identityKey = 'signal_identity_v1';
  static const epochMs = 24 * 60 * 60 * 1000;
  static const archiveMax = 30;
  static const archiveMs = 30 * 24 * 60 * 60 * 1000;
  static const _keyReqDebounceMs = 5000;

  bool _ready = false;
  Future<bool>? _initFuture;
  IdentityKeyPair? _pair;
  int _regId = 0;
  SignedPreKeyRecord? _signedPreKey;
  KyberPreKeyRecord? _kyberPreKey;

  /// Keydists that arrived before their sender's bundle (backfill
  /// order), drained when the bundle lands. Bounded, deduped.
  final List<({String room, Map<String, dynamic> object})> _pendingKeyDist = [];

  /// Exact keydists already imported (MQTT + relay + backfill all
  /// deliver the same object). Re-decrypting a prekey keydist
  /// fails (kyber replay guard / ratchet moved on) and used to
  /// look like a broken session; dedupe before decrypt.
  final Set<String> _seenKeyDist = {};

  // Diagnostics (status only — never content or key material).
  String? lastBundleStatus;
  String? lastKeyDistStatus;
  String? lastKeyReqStatus;
  String? lastDecryptError;
  int keyDistOk = 0;
  int keyDistFailed = 0;

  String get diagnostics =>
      'E2EE ready: $_ready, bundle: ${lastBundleStatus ?? 'none yet'}, '
      'keydist ok/failed: $keyDistOk/$keyDistFailed'
      '${lastKeyDistStatus != null ? ' (last: $lastKeyDistStatus)' : ''}, '
      'keyreq: ${lastKeyReqStatus ?? 'none yet'}'
      '${lastDecryptError != null ? ', last decrypt error: $lastDecryptError' : ''}';
  final Map<String, int> _lastKeyReqAt = {};
  final Map<String, Timer> _joinRotateTimers = {};

  Future<void> _queue = Future.value();

  @override
  bool get isReady => _ready;
  @override
  bool get isSignalBacked => _ready;

  String get _myPub => identity.publicKeyHex ?? '';
  String get _myDeviceId => identity.deviceId ?? '';
  ProtocolAddress get _myAddr => ProtocolAddress(name: _myPub, deviceId: 1);
  static ProtocolAddress _addr(String pub) =>
      ProtocolAddress(name: pub, deviceId: 1);
  Database get _raw => db.raw;

  Future<T> _serialized<T>(Future<T> Function() op) {
    final result = _queue.then((_) => op());
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }

  // ---------------------------------------------------------------- init

  @override
  Future<bool> init() => _initFuture ??= _serialized(_init);

  Future<bool> _init() async {
    if (_ready) return true;
    try {
      await identity.ensureIdentity();
      if (_myPub.isEmpty) return false;
      await LibSignal.init();
      await _loadOrCreateIdentity();
      _stores.bindIdentity(_pair!, _regId);
      await _loadOrCreatePreKeys();
      _ready = true;
      return true;
    } catch (_) {
      // No secrets in logs; caller holds sends / files locked.
      _ready = false;
      return false;
    }
  }

  Future<void> _loadOrCreateIdentity() async {
    final saved = await _storage.read(key: _identityKey);
    if (saved != null) {
      try {
        final decoded = jsonDecode(saved) as Map<String, dynamic>;
        _pair = IdentityKeyPair.deserialize(
          bytes: base64Decode(decoded['identity'] as String),
        );
        _regId = (decoded['regId'] as num).toInt();
        if (_regId > 0) return;
      } catch (_) {
        _pair = null;
      }
    }
    _pair = IdentityKeyPair.generate();
    // libsignal registration ids: 1..16383 (PWA generateRegistrationId).
    _regId = 1 + Random.secure().nextInt(16383);
    await _storage.write(
      key: _identityKey,
      value: jsonEncode({
        'identity': base64Encode(_pair!.serialize()),
        'regId': _regId,
      }),
    );
  }

  Future<void> _loadOrCreatePreKeys() async {
    _signedPreKey = await _stores.signedPreKey.loadSignedPreKey(1);
    if (_signedPreKey == null) {
      final priv = PrivateKey.generate();
      final pub = priv.getPublicKey();
      _signedPreKey = SignedPreKeyRecord(
        id: 1,
        timestamp: BigInt.from(DateTime.now().millisecondsSinceEpoch),
        publicKey: pub,
        privateKey: priv,
        signature: _pair!.sign(message: pub.serialize()).toList(),
      );
      await _stores.signedPreKey.storeSignedPreKey(1, _signedPreKey!);
    }
    _kyberPreKey = await _stores.kyberPreKey.loadKyberPreKey(1);
    if (_kyberPreKey == null) {
      final keyPair = KyberKeyPair.generate();
      _kyberPreKey = KyberPreKeyRecord.create(
        id: 1,
        timestamp: BigInt.from(DateTime.now().millisecondsSinceEpoch),
        keyPair: keyPair,
        signature: _pair!
            .sign(message: keyPair.getPublicKey().serialize())
            .toList(),
      );
      await _stores.kyberPreKey.storeKyberPreKey(1, _kyberPreKey!);
    }
  }

  GroupCipher get _groupCipher => GroupCipher(
    senderKeyStore: _stores.senderKey,
    identityKeyStore: _stores.identity,
  );
  SessionBuilder get _sessionBuilder => SessionBuilder(
    localAddress: _myAddr,
    sessionStore: _stores.session,
    identityKeyStore: _stores.identity,
  );
  SessionCipher get _sessionCipher => SessionCipher(
    localAddress: _myAddr,
    sessionStore: _stores.session,
    identityKeyStore: _stores.identity,
    preKeyStore: _stores.preKey,
    signedPreKeyStore: _stores.signedPreKey,
    kyberPreKeyStore: _stores.kyberPreKey,
  );

  // ------------------------------------------------------------- bundles

  Map<String, dynamic> bundleObject() => {
    'nostrPub': _myPub,
    'deviceId': _myDeviceId,
    'regId': _regId,
    'identityKey': base64Encode(_pair!.publicKey),
    'signedPreKey': {
      'id': _signedPreKey!.id(),
      'pub': base64Encode(_signedPreKey!.publicKey()),
      'sig': base64Encode(_signedPreKey!.signature()),
    },
    'preKeys': <dynamic>[],
    'kyberPreKey': {
      'id': _kyberPreKey!.id(),
      'pub': base64Encode(_kyberPreKey!.getPublicKey().serialize()),
      'sig': base64Encode(_kyberPreKey!.signature()),
    },
  };

  Future<NostrEvent> _signedChannelEvent(
    String room,
    String channel,
    Map<String, dynamic> object,
  ) => NostrEvent.sign(
    secret: identity.secret,
    kind: 1,
    tags: [
      ['g', room],
      ['c', channel],
    ],
    content: jsonEncode(object),
  );

  @override
  Future<bool> publishBundle(String room) =>
      _serialized(() => _publishBundle(room));

  Future<bool> _publishBundle(String room) async {
    if (!_ready || !Rooms.isValid(room)) return false;
    if (!await _ownEligible(room)) return false; // waiting/banned: no bundle
    final publish = publishChannel;
    if (publish == null) return false;
    try {
      final event = await _signedChannelEvent(
        room,
        'keybundle',
        bundleObject(),
      );
      return await publish(room, 'keybundle', event.toJson());
    } catch (_) {
      return false;
    }
  }

  static final _hex64 = RegExp(r'^[0-9a-f]{64}$');

  /// DM guard (PWA dmKeyEligible): in a DM room only the peer may
  /// supply/receive sender keys.
  bool _dmEligible(String room, String peerPub) {
    if (!Rooms.isDm(room)) return true;
    if (peerPub == _myPub || !_hex64.hasMatch(peerPub)) return false;
    return Rooms.dmParty(room, peerPub);
  }

  /// Membership gate for ALL key material (bundle/keyreq/
  /// archive/fanout): waiting/banned/removed/full outsiders get
  /// NO keys, and I publish/ask for none while waiting/banned.
  Future<bool> _ownEligible(String room) async {
    if (Rooms.isDm(room)) return true;
    final chat = await db.chat(room);
    if (chat == null) return true; // no local join state yet
    if (chat.left) return false;
    return chat.joinState == 'joined';
  }

  Future<bool> _peerEligible(
    String room,
    String peerPub, {
    String? deviceId,
  }) async {
    if (!_dmEligible(room, peerPub)) return false;
    if (await db.isBlocked(pubkey: peerPub, deviceId: deviceId)) {
      return false;
    }
    if (Rooms.isDm(room)) return true;
    if (!await _ownEligible(room)) return false;
    final meta = await db.groupMetaJson(room);
    if (meta == null) return true; // no meta yet: open group
    final safety = GroupSafety.fromMeta(meta['safety']);
    final memberCount = (meta['memberCount'] as num?)?.toInt() ?? 0;
    final needsCheck =
        safety.approveJoin ||
        safety.banned.isNotEmpty ||
        safety.removed.isNotEmpty ||
        memberCount >= GroupCap.maxMembers;
    if (!needsCheck) return true;
    var id = deviceId;
    id ??= await db.boundDeviceId(room, peerPub);
    if (id == null || id.isEmpty) {
      // Unknown device: only an approval entry naming this
      // pubkey makes them a member of an approval group; a
      // ban/removal entry naming it excludes them anywhere.
      bool listed(List<List<dynamic>> list) =>
          list.any((e) => e.length > 2 && e[2] == peerPub);
      if (listed(safety.banned) || listed(safety.removed)) return false;
      if (safety.approveJoin) return listed(safety.approved);
      return memberCount < GroupCap.maxMembers ||
          (await knownMembers(room)).contains(peerPub);
    }
    if (GroupRoles.roleOf(meta, id).isPrivileged) {
      return safety.bannedAt(id) == 0;
    }
    var joinedAfter = 0;
    for (final row in await db.membersSeen(room)) {
      if (row['member_id'] == id) {
        joinedAfter = (row['joined_at'] as int?) ?? 0;
      }
    }
    final state = safety.stateFor(id, joinedAfterMs: joinedAfter);
    if (state == 'banned' || state == 'removed' || state == 'declined') {
      return false;
    }
    if (safety.approveJoin && state != 'approved') return false;
    if (memberCount >= GroupCap.maxMembers &&
        state != 'approved' &&
        !(await knownMembers(room)).contains(peerPub)) {
      return false; // full: outsiders get no keys
    }
    return true;
  }

  @override
  Future<void> purgeRoomMember(
    String room, {
    String? pubkey,
    String? deviceId,
  }) => _serialized(() async {
    final pubs = <String>{if (pubkey != null && pubkey.isNotEmpty) pubkey};
    if (deviceId != null && deviceId.isNotEmpty) {
      final bound = await db.boundPubkey(room, deviceId);
      if (bound != null) pubs.add(bound);
      try {
        final rows = await _raw.query(
          'signal_bundles',
          columns: ['pubkey'],
          where: 'device_id = ?',
          whereArgs: [deviceId],
        );
        pubs.addAll(rows.map((r) => r['pubkey']! as String));
      } catch (_) {}
    }
    for (final pub in pubs) {
      await _raw.delete(
        'signal_room_members',
        where: 'room = ? AND pubkey = ?',
        whereArgs: [room, pub],
      );
      await _raw.delete(
        'signal_dist_sent',
        where: 'room = ? AND pubkey = ?',
        whereArgs: [room, pub],
      );
      await _raw.delete(
        'signal_known',
        where: 'room = ? AND pubkey = ?',
        whereArgs: [room, pub],
      );
    }
    // Rotate so the purged member's copy of my old sender key
    // cannot read anything sent from now on.
    await _rotate(room);
  });

  @override
  Future<String> ingestBundle(String room, Map<String, dynamic> event) =>
      _serialized(() async {
        final status = await _ingestBundle(room, event);
        lastBundleStatus = status;
        return status;
      });

  Future<String> _ingestBundle(String room, Map<String, dynamic> event) async {
    if (!_ready) return 'not-ready';
    final parsed = NostrEvent.tryParse(event);
    if (parsed == null || parsed.kind != 1) return 'bad-event';
    if (parsed.tag('c') != 'keybundle' || parsed.tag('g') != room) {
      return 'bad-tags';
    }
    if (!await parsed.verify()) return 'bad-signature';
    Map<String, dynamic> bundle;
    try {
      final decoded = jsonDecode(parsed.content);
      if (decoded is! Map<String, dynamic>) return 'bad-json';
      bundle = decoded;
    } catch (_) {
      return 'bad-json';
    }
    final pub = bundle['nostrPub'];
    if (pub is! String || pub != parsed.pubkey) return 'pubkey-mismatch';
    if (pub == _myPub) return 'self';
    if (!_validBundleShape(bundle)) return 'bad-bundle';
    if (!_dmEligible(room, pub)) return 'dm-third-party';
    final bundleDevice = bundle['deviceId'];
    if (bundleDevice is! String ||
        bundleDevice.isEmpty ||
        bundleDevice.length > 128) {
      return 'bad-bundle';
    }
    if (!await _peerEligible(room, pub, deviceId: bundleDevice)) {
      return 'not-member';
    }
    // deviceId<->pubkey binding (TOFU pin from the signed
    // bundle): any conflict with an existing pin rejects.
    final pinnedPub = await db.boundPubkey(room, bundleDevice);
    if (pinnedPub != null && pinnedPub != pub) return 'binding-conflict';
    final pinnedDevice = await db.boundDeviceId(room, pub);
    if (pinnedDevice != null && pinnedDevice != bundleDevice) {
      return 'binding-conflict';
    }
    try {
      final clash = await _raw.query(
        'signal_bundles',
        columns: ['pubkey'],
        where: 'device_id = ? AND pubkey != ?',
        whereArgs: [bundleDevice, pub],
        limit: 1,
      );
      if (clash.isNotEmpty) return 'binding-conflict';
    } catch (_) {}

    final prevRows = await _raw.query(
      'signal_bundles',
      where: 'pubkey = ?',
      whereArgs: [pub],
    );
    final prev = prevRows.isEmpty ? null : prevRows.first;
    final prevEvTs = (prev?['ev_ts'] as int?) ?? 0;
    if (prev != null && prevEvTs > 0 && parsed.createdAt < prevEvTs) {
      return 'stale-bundle';
    }
    final isNewPubkey = prev == null;
    final prevIdentity = prev == null
        ? null
        : (jsonDecode(prev['bundle'] as String)
              as Map<String, dynamic>)['identityKey'];
    final identityChanged =
        prevIdentity != null && prevIdentity != bundle['identityKey'];

    await _raw.insert('signal_bundles', {
      'pubkey': pub,
      'bundle': jsonEncode(bundle),
      'device_id': bundle['deviceId'] as String?,
      'ev_ts': parsed.createdAt,
      'seen_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    await _raw.insert('signal_room_members', {
      'room': room,
      'pubkey': pub,
      'last_seen': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    if (Rooms.isGroup(room)) {
      await db.noteMemberSeen(
        room,
        memberId: bundleDevice,
        pubkey: pub,
        pubkeyTrusted: true,
      );
    }

    if (identityChanged) {
      onIdentityChanged?.call(pub);
      // Same Nostr key, new Signal identity (reinstall/impersonation):
      // drop the old session so the next distribution is a fresh
      // prekey message; the stored identity is replaced by
      // libsignal only after it verifies the new bundle's session.
      // Keep the old identity row: getIdentity then refuses the new
      // key until... PWA un-trusts and waits for user confirmation.
      // Native has no safety-number UI yet, so mirror the practical
      // PWA heal: reset session, accept the signed bundle binding.
      await _stores.session.deleteSession(_addr(pub));
      await _raw.delete(
        'signal_identities',
        where: 'name = ?',
        whereArgs: [pub],
      );
      await _raw.delete(
        'signal_dist_sent',
        where: 'pubkey = ?',
        whereArgs: [pub],
      );
      await _raw.delete('signal_known', where: 'pubkey = ?', whereArgs: [pub]);
    }

    await _drainPendingKeyDist(pub);

    final roomKey = await _roomKey(room);
    final distSent = await _distSentTo(room, pub);
    final known = await _isKnown(room, pub);
    if (Rooms.isDm(room)) {
      // The peer IS the room: no join rotation (it would orphan
      // messages sent before their bundle arrived). Serve current
      // distribution + archive.
      if (isNewPubkey || identityChanged) {
        await _resetSession(pub);
      }
      await _sendDistributionTo(room, pub, force: isNewPubkey);
      if (!known) await _sendArchiveTo(room, pub);
    } else if (isNewPubkey && !identityChanged) {
      // Genuinely new member of a group: rotate (debounced, a
      // backfill burst must not rotate per bundle) so they cannot
      // read pre-join messages; rotation fans out to all members
      // including the newcomer, plus archive for full history.
      _scheduleJoinRotate(room);
    } else {
      if (roomKey.dist != null && distSent != roomKey.dist) {
        await _sendDistributionTo(room, pub);
      }
      if (!known) await _sendArchiveTo(room, pub);
    }
    if (isNewPubkey) {
      // Announce myself back so they can open my distributions.
      await _publishBundle(room);
    }
    return isNewPubkey ? 'new-member' : 'refresh';
  }

  /// Identity block for the encrypted recovery bundle (PWA
  /// exportIdentity shape). Encrypt immediately; never log.
  Future<Map<String, dynamic>?> exportSignalIdentity() async {
    if (!await init()) return null;
    return {
      'identity': base64Encode(_pair!.serialize()),
      'regId': _regId,
      if (_signedPreKey != null)
        'signedPrekey': {
          'id': _signedPreKey!.id(),
          'pub': base64Encode(_signedPreKey!.publicKey()),
          'sig': base64Encode(_signedPreKey!.signature()),
          'record': base64Encode(_signedPreKey!.serialize()),
        },
      if (_kyberPreKey != null)
        'kyberPrekey': {
          'id': _kyberPreKey!.id(),
          'pub': base64Encode(_kyberPreKey!.getPublicKey().serialize()),
          'sig': base64Encode(_kyberPreKey!.signature()),
          'record': base64Encode(_kyberPreKey!.serialize()),
        },
    };
  }

  /// Import identity from a decrypted bundle: validate first,
  /// wipe old-identity sessions/sender keys, then store. Caller
  /// must re-init (ready flag reset here).
  Future<bool> importSignalIdentity(Map<String, dynamic> signal) =>
      _serialized(() async {
        try {
          await LibSignal.init();
          final pair = IdentityKeyPair.deserialize(
            bytes: base64Decode(signal['identity'] as String),
          );
          final regId = (signal['regId'] as num).toInt();
          if (regId <= 0) return false;
          SignedPreKeyRecord? sp;
          KyberPreKeyRecord? kp;
          final spRaw = signal['signedPrekey'];
          if (spRaw is Map && spRaw['record'] is String) {
            sp = SignedPreKeyRecord.deserialize(
              bytes: base64Decode(spRaw['record'] as String),
            );
          }
          final kpRaw = signal['kyberPrekey'];
          if (kpRaw is Map && kpRaw['record'] is String) {
            kp = KyberPreKeyRecord.deserialize(
              bytes: base64Decode(kpRaw['record'] as String),
            );
          }
          for (final table in [
            'signal_sessions',
            'signal_sender_keys',
            'signal_identities',
            'signal_dist_sent',
            'signal_known',
            'signal_room_keys',
            'signal_archive',
          ]) {
            await _raw.delete(table);
          }
          await _storage.write(
            key: _identityKey,
            value: jsonEncode({
              'identity': base64Encode(pair.serialize()),
              'regId': regId,
            }),
          );
          if (sp != null) {
            await _stores.signedPreKey.storeSignedPreKey(sp.id(), sp);
          }
          if (kp != null) {
            await _stores.kyberPreKey.storeKyberPreKey(kp.id(), kp);
          }
          _pair = pair;
          _regId = regId;
          _signedPreKey = sp;
          _kyberPreKey = kp;
          _stores.bindIdentity(_pair!, _regId);
          await _loadOrCreatePreKeys();
          _ready = true;
          return true;
        } catch (_) {
          return false;
        }
      });

  static String uuidFor(String pubHex) {
    final b = pubHex.length >= 32 ? pubHex.substring(0, 32) : pubHex;
    if (b.length < 32) return b;
    return '${b.substring(0, 8)}-${b.substring(8, 12)}-'
        '${b.substring(12, 16)}-${b.substring(16, 20)}-${b.substring(20, 32)}';
  }

  /// 60-digit safety number (libsignal Fingerprint, PWA parity:
  /// 5200 iterations, version 2, uuid derived from Nostr pubkey).
  /// Null until the peer bundle is known.
  Future<String?> safetyNumber(String peerPub) async {
    if (!await init()) return null;
    final bundle = await _bundleFor(peerPub);
    final peerKey = bundle?['identityKey'];
    if (peerKey is! String || peerKey.isEmpty) return null;
    try {
      final fp = Fingerprint(
        iterations: 5200,
        version: 2,
        localIdentifier: utf8.encode(uuidFor(_myPub)),
        localPublicKey: _pair!.publicKey,
        remoteIdentifier: utf8.encode(uuidFor(peerPub)),
        remotePublicKey: base64Decode(peerKey),
      );
      return fp.displayString();
    } catch (_) {
      return null;
    }
  }

  bool _validBundleShape(Map<String, dynamic> b) {
    bool keyPart(Object? v) =>
        v is Map &&
        v['id'] is num &&
        v['pub'] is String &&
        (v['pub'] as String).isNotEmpty &&
        v['sig'] is String &&
        (v['sig'] as String).isNotEmpty;
    return b['regId'] is num &&
        b['identityKey'] is String &&
        (b['identityKey'] as String).isNotEmpty &&
        keyPart(b['signedPreKey']) &&
        keyPart(b['kyberPreKey']);
  }

  Future<Map<String, dynamic>?> _bundleFor(String pub) async {
    final rows = await _raw.query(
      'signal_bundles',
      where: 'pubkey = ?',
      whereArgs: [pub],
    );
    if (rows.isEmpty) return null;
    try {
      return jsonDecode(rows.first['bundle'] as String) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<List<String>> knownMembers(String room) async {
    final rows = await _raw.query(
      'signal_room_members',
      columns: ['pubkey'],
      where: 'room = ?',
      whereArgs: [room],
      orderBy: 'last_seen DESC',
    );
    return rows.map((r) => r['pubkey']! as String).toList();
  }

  // ------------------------------------------------------- room key state

  Future<
    ({
      String? dist,
      Uint8List? distBytes,
      int distTs,
      String? prevDist,
      Uint8List? prevBytes,
      int prevTs,
    })
  >
  _roomKey(String room) async {
    final rows = await _raw.query(
      'signal_room_keys',
      where: 'room = ?',
      whereArgs: [room],
    );
    if (rows.isEmpty) {
      return (
        dist: null,
        distBytes: null,
        distTs: 0,
        prevDist: null,
        prevBytes: null,
        prevTs: 0,
      );
    }
    final r = rows.first;
    Uint8List? bytes(Object? v) =>
        v == null ? null : Uint8List.fromList((v as List).cast<int>());
    return (
      dist: r['dist'] as String?,
      distBytes: bytes(r['dist_bytes']),
      distTs: (r['dist_ts'] as int?) ?? 0,
      prevDist: r['prev_dist'] as String?,
      prevBytes: bytes(r['prev_bytes']),
      prevTs: (r['prev_ts'] as int?) ?? 0,
    );
  }

  Future<void> _saveRoomKey(
    String room, {
    String? dist,
    Uint8List? distBytes,
    int distTs = 0,
    String? prevDist,
    Uint8List? prevBytes,
    int prevTs = 0,
  }) => _raw.insert('signal_room_keys', {
    'room': room,
    'dist': dist,
    'dist_bytes': distBytes,
    'dist_ts': distTs,
    'prev_dist': prevDist,
    'prev_bytes': prevBytes,
    'prev_ts': prevTs,
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  static String _uuid() {
    final rng = Random.secure();
    final b = List<int>.generate(16, (_) => rng.nextInt(256));
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    String h(int i) => b[i].toRadixString(16).padLeft(2, '0');
    return '${h(0)}${h(1)}${h(2)}${h(3)}-${h(4)}${h(5)}-${h(6)}${h(7)}-'
        '${h(8)}${h(9)}-${h(10)}${h(11)}${h(12)}${h(13)}${h(14)}${h(15)}';
  }

  /// Create (or reuse) this room's distribution. The sender-key
  /// record is persisted by the store before this returns.
  Future<String> _createDistribution(String room) async {
    final st = await _roomKey(room);
    if (st.dist != null) return st.dist!;
    final dist = _uuid();
    final distBytes = await _groupCipher.createDistributionMessage(
      _myAddr,
      dist,
    );
    await _saveRoomKey(
      room,
      dist: dist,
      distBytes: distBytes,
      distTs: DateTime.now().millisecondsSinceEpoch,
      prevDist: st.prevDist,
      prevBytes: st.prevBytes,
      prevTs: st.prevTs,
    );
    await _raw.delete('signal_dist_sent', where: 'room = ?', whereArgs: [room]);
    return dist;
  }

  Future<void> _archiveDist(String room, String dist, Uint8List? bytes) async {
    if (bytes == null) return;
    await _raw.insert('signal_archive', {
      'room': room,
      'dist': dist,
      'bytes': bytes,
      'ts': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    // Bounded: 30 entries / 30 days, oldest evicted.
    final cutoff = DateTime.now().millisecondsSinceEpoch - archiveMs;
    await _raw.delete(
      'signal_archive',
      where: 'room = ? AND ts <= ?',
      whereArgs: [room, cutoff],
    );
    final rows = await _raw.query(
      'signal_archive',
      columns: ['dist'],
      where: 'room = ?',
      whereArgs: [room],
      orderBy: 'ts DESC',
    );
    for (final row in rows.skip(archiveMax)) {
      await _raw.delete(
        'signal_archive',
        where: 'room = ? AND dist = ?',
        whereArgs: [room, row['dist']],
      );
    }
  }

  /// Immediate sender-key fanout bound. Rotating in a
  /// 5,000-member group must not pairwise-encrypt + publish
  /// 5,000 keydist objects before the next message can send:
  /// the 256 most-recently-seen members get it now, everyone
  /// else heals lazily via bundle/keyreq when they next open
  /// the group (locked placeholder + key request, existing
  /// heal path). Cost per rotation/send is O(256), not O(n).
  static const fanoutLimit = 256;

  static List<String> fanoutTargets(List<String> membersByRecency) =>
      membersByRecency.take(fanoutLimit).toList();

  /// Rotate: retire current distribution into prev (36h grace in
  /// the PWA; here prev is kept until the next rotation replaces
  /// it) + archive, create a fresh one, fan out to room members.
  Future<bool> _rotate(String room) async {
    if (!_ready) return false;
    try {
      final st = await _roomKey(room);
      if (st.dist != null) {
        await _archiveDist(room, st.dist!, st.distBytes);
      }
      await _saveRoomKey(
        room,
        prevDist: st.dist,
        prevBytes: st.distBytes,
        prevTs: DateTime.now().millisecondsSinceEpoch,
      );
      await _createDistribution(room);
      for (final pub in await knownMembers(room)) {
        if (!await _peerEligible(room, pub)) {
          await _raw.delete(
            'signal_room_members',
            where: 'room = ? AND pubkey = ?',
            whereArgs: [room, pub],
          );
          await _raw.delete(
            'signal_dist_sent',
            where: 'room = ? AND pubkey = ?',
            whereArgs: [room, pub],
          );
          await _raw.delete(
            'signal_known',
            where: 'room = ? AND pubkey = ?',
            whereArgs: [room, pub],
          );
        }
      }
      for (final pub in fanoutTargets(await knownMembers(room))) {
        if (_dmEligible(room, pub)) {
          await _sendDistributionTo(room, pub);
          if (!await _isKnown(room, pub)) await _sendArchiveTo(room, pub);
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  void _scheduleJoinRotate(String room) {
    if (_joinRotateTimers.containsKey(room)) return;
    _joinRotateTimers[room] = Timer(const Duration(seconds: 5), () {
      _joinRotateTimers.remove(room);
      unawaited(_serialized(() => _rotate(room)));
    });
  }

  /// Test/maintenance hook: rotate now instead of after debounce.
  Future<bool> rotateNow(String room) => _serialized(() => _rotate(room));

  // ------------------------------------------------- pairwise + keydist

  Future<bool> _ensureSession(String peerPub) async {
    if (await _stores.session.containsSession(_addr(peerPub))) return true;
    final b = await _bundleFor(peerPub);
    if (b == null) return false;
    final signed = b['signedPreKey'] as Map;
    final kyber = b['kyberPreKey'] as Map;
    await _sessionBuilder.processPreKeyBundle(
      _addr(peerPub),
      PreKeyBundle(
        registrationId: (b['regId'] as num).toInt(),
        deviceId: 1,
        signedPreKeyId: (signed['id'] as num).toInt(),
        signedPreKeyPublic: base64Decode(signed['pub'] as String),
        signedPreKeySignature: base64Decode(signed['sig'] as String),
        identityKey: base64Decode(b['identityKey'] as String),
        kyberPreKeyId: (kyber['id'] as num).toInt(),
        kyberPreKeyPublic: base64Decode(kyber['pub'] as String),
        kyberPreKeySignature: base64Decode(kyber['sig'] as String),
      ),
    );
    return true;
  }

  Future<void> _resetSession(String peerPub) =>
      _stores.session.deleteSession(_addr(peerPub));

  Future<String?> _distSentTo(String room, String pub) async {
    final rows = await _raw.query(
      'signal_dist_sent',
      where: 'room = ? AND pubkey = ?',
      whereArgs: [room, pub],
    );
    return rows.isEmpty ? null : rows.first['dist'] as String?;
  }

  Future<bool> _isKnown(String room, String pub) async {
    final rows = await _raw.query(
      'signal_known',
      where: 'room = ? AND pubkey = ?',
      whereArgs: [room, pub],
    );
    return rows.isNotEmpty;
  }

  /// Pairwise-encrypt raw distribution bytes to [peerPub] and
  /// publish the PWA keydist object on `<room>/keydist`.
  Future<bool> _sendDistributionBytesTo(
    String room,
    String peerPub,
    String dist,
    Uint8List bytes,
  ) async {
    if (!await _peerEligible(room, peerPub)) return false;
    final publish = publishChannel;
    if (publish == null) return false;
    try {
      if (!await _ensureSession(peerPub)) return false;
      final ct = await _sessionCipher.encrypt(_addr(peerPub), bytes);
      final object = <String, dynamic>{
        'to': peerPub,
        'from': _myPub,
        'type': ct.type.value, // 3 = prekey, 2 = signal (PWA values)
        'body': base64Encode(ct.ciphertext),
        'dist': dist,
        'room': room,
      };
      final ok = await publish(room, 'keydist', object);
      final st = await _roomKey(room);
      if (ok && dist == st.dist) {
        await _raw.insert('signal_dist_sent', {
          'room': room,
          'pubkey': peerPub,
          'dist': dist,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      return ok;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _sendDistributionTo(
    String room,
    String peerPub, {
    bool force = false,
  }) async {
    var st = await _roomKey(room);
    if (!force &&
        st.dist != null &&
        await _distSentTo(room, peerPub) == st.dist) {
      return true;
    }
    await _createDistribution(room);
    st = await _roomKey(room);
    if (st.dist == null || st.distBytes == null) return false;
    return _sendDistributionBytesTo(room, peerPub, st.dist!, st.distBytes!);
  }

  Future<bool> _sendArchiveTo(String room, String peerPub) async {
    if (!await _peerEligible(room, peerPub)) return false;
    final st = await _roomKey(room);
    final rows = await _raw.query(
      'signal_archive',
      where: 'room = ?',
      whereArgs: [room],
      orderBy: 'ts ASC',
    );
    var allOk = true;
    for (final row in rows) {
      final dist = row['dist'] as String;
      if (dist == st.dist) continue;
      final bytes = row['bytes'];
      if (bytes == null) continue;
      final ok = await _sendDistributionBytesTo(
        room,
        peerPub,
        dist,
        Uint8List.fromList((bytes as List).cast<int>()),
      );
      if (!ok) allOk = false;
    }
    if (!allOk) return false;
    await _raw.insert('signal_known', {
      'room': room,
      'pubkey': peerPub,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    return true;
  }

  @override
  Future<String> ingestKeyDist(
    String room,
    Map<String, dynamic> object, {
    String? authorPubkey,
  }) => _serialized(() async {
    final status = await _ingestKeyDist(room, object, authorPubkey);
    lastKeyDistStatus = status;
    if (status == 'ok') keyDistOk++;
    if (status == 'decrypt-failed') keyDistFailed++;
    return status;
  });

  Future<String> _ingestKeyDist(
    String room,
    Map<String, dynamic> object,
    String? authorPubkey,
  ) async {
    if (!_ready) return 'not-ready';
    final to = object['to'];
    final from = object['from'];
    if (to != _myPub) return 'not-for-me';
    if (from is! String || !_hex64.hasMatch(from)) return 'bad-from';
    if (authorPubkey != null && authorPubkey != from) return 'from-mismatch';
    final objectRoom = object['room'];
    if (objectRoom is String && objectRoom.isNotEmpty && objectRoom != room) {
      return 'room-mismatch';
    }
    if (!_dmEligible(room, from)) return 'dm-third-party';
    if (!await _peerEligible(room, from)) return 'not-member';
    final dedupeKey =
        '$room|$from|${object['dist']}|${object['type']}|${object['body']}';
    if (_seenKeyDist.contains(dedupeKey)) return 'duplicate';
    if (await _bundleFor(from) == null) {
      _queueKeyDist(room, object);
      return 'no-bundle';
    }
    try {
      final type = (object['type'] as num?)?.toInt();
      final body = base64Decode(object['body'] as String);
      final CiphertextMessage ct;
      if (type == 3) {
        ct = CiphertextMessage(
          type: CiphertextMessageType.preKey,
          ciphertext: body,
        );
      } else if (type == 2 || type == 1) {
        ct = CiphertextMessage(
          type: CiphertextMessageType.signal,
          ciphertext: body,
        );
      } else {
        return 'bad-type';
      }
      final plaintext = await _sessionCipher.decrypt(_addr(from), ct);
      // Distribution id: trust the bytes themselves; the object's
      // dist field is a hint that must agree when present.
      final distId = SenderKeyDistributionMessage.deserialize(
        data: plaintext,
      ).distributionId();
      await _groupCipher.processDistributionMessage(
        _addr(from),
        distId,
        plaintext,
      );
      await _raw.insert('signal_room_members', {
        'room': room,
        'pubkey': from,
        'last_seen': DateTime.now().millisecondsSinceEpoch,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      if (_seenKeyDist.length >= 512) _seenKeyDist.clear();
      _seenKeyDist.add(dedupeKey);
      return 'ok';
    } catch (e) {
      lastDecryptError = 'keydist:${e.runtimeType}';
      return 'decrypt-failed';
    }
  }

  void _queueKeyDist(String room, Map<String, dynamic> object) {
    final key = '${object['from']}|${object['dist']}|$room';
    for (final pending in _pendingKeyDist) {
      if ('${pending.object['from']}|${pending.object['dist']}|${pending.room}' ==
          key) {
        return;
      }
    }
    if (_pendingKeyDist.length >= 64) _pendingKeyDist.removeAt(0);
    _pendingKeyDist.add((room: room, object: object));
  }

  Future<void> _drainPendingKeyDist(String fromPub) async {
    final mine = _pendingKeyDist
        .where((p) => p.object['from'] == fromPub)
        .toList();
    _pendingKeyDist.removeWhere((p) => p.object['from'] == fromPub);
    for (final pending in mine) {
      await _ingestKeyDist(pending.room, pending.object, null);
    }
  }

  // -------------------------------------------------------------- keyreq

  @override
  Future<bool> requestKeys(String room, String senderPub, {String? dist}) =>
      _serialized(() async {
        final ok = await _requestKeys(room, senderPub, dist);
        lastKeyReqStatus = ok ? 'sent' : 'not-sent';
        return ok;
      });

  Future<bool> _requestKeys(String room, String senderPub, String? dist) async {
    if (!_ready || senderPub == _myPub || !_hex64.hasMatch(senderPub)) {
      return false;
    }
    if (!_dmEligible(room, senderPub)) return false;
    if (!await _ownEligible(room)) return false;
    final publish = publishChannel;
    if (publish == null) return false;
    final key = '$room:$senderPub:${dist ?? ''}';
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - (_lastKeyReqAt[key] ?? 0) < _keyReqDebounceMs) return false;
    _lastKeyReqAt[key] = now;
    try {
      final object = <String, dynamic>{
        'type': 'keyreq',
        'from': _myPub,
        'need': senderPub,
        'room': room,
        'ts': now,
        'dist': ?dist,
      };
      final event = await _signedChannelEvent(room, 'keyreq', object);
      // Also re-publish my bundle: the sender may not hold it, and
      // without it they cannot encrypt a distribution to me.
      // Bundle first, keyreq second, so the answer can be
      // encrypted to a bundle the sender just recorded.
      await _publishBundle(room);
      final ok = await publish(room, 'keyreq', event.toJson());
      // A publish that never left this phone must not debounce
      // the heal retry: transports racing at first contact
      // otherwise strand the ask for the full debounce window
      // on every failed attempt.
      if (!ok) _lastKeyReqAt.remove(key);
      return ok;
    } catch (_) {
      _lastKeyReqAt.remove(key);
      return false;
    }
  }

  @override
  Future<String> ingestKeyReq(String room, Map<String, dynamic> event) =>
      _serialized(() => _ingestKeyReq(room, event));

  Future<String> _ingestKeyReq(String room, Map<String, dynamic> event) async {
    if (!_ready) return 'not-ready';
    final parsed = NostrEvent.tryParse(event);
    if (parsed == null || parsed.kind != 1) return 'unsigned';
    if (parsed.tag('c') != 'keyreq' || parsed.tag('g') != room) {
      return 'bad-tags';
    }
    if (!await parsed.verify()) return 'bad-signature';
    Map<String, dynamic> req;
    try {
      final decoded = jsonDecode(parsed.content);
      if (decoded is! Map<String, dynamic>) return 'bad-json';
      req = decoded;
    } catch (_) {
      return 'bad-json';
    }
    if (req['type'] != 'keyreq' || req['from'] != parsed.pubkey) {
      return 'from-mismatch';
    }
    final from = req['from'] as String;
    final need = req['need'];
    if (!_hex64.hasMatch(from) || need != _myPub || from == _myPub) {
      return 'not-for-me';
    }
    if (req['room'] != null && req['room'] != room) return 'room-mismatch';
    if (!_dmEligible(room, from)) return 'dm-third-party';
    if (!await _peerEligible(room, from)) return 'not-member';
    final ts = req['ts'];
    if (ts is! num ||
        (DateTime.now().millisecondsSinceEpoch - ts.toInt()).abs() >
            archiveMs) {
      return 'stale';
    }
    final dist = req['dist'] is String ? req['dist'] as String : null;
    final debounceKey = 'answer:$room:$from:${dist ?? ''}';
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - (_lastKeyReqAt[debounceKey] ?? 0) < _keyReqDebounceMs) {
      return 'debounced';
    }
    _lastKeyReqAt[debounceKey] = now;

    await _publishBundle(room);
    final bundle = await _bundleFor(from);
    final members = await knownMembers(room);
    final plausible =
        bundle != null &&
        (members.contains(from) ||
            Rooms.isDm(room) ||
            await _isKnown(room, from));
    if (!plausible) return 'bundle-only';

    await _resetSession(from); // answer as a prekey message (PWA heal)
    final st = await _roomKey(room);
    if (dist != null && dist == st.prevDist && st.prevBytes != null) {
      await _sendDistributionBytesTo(room, from, dist, st.prevBytes!);
    } else if (dist != null && dist != st.dist) {
      final rows = await _raw.query(
        'signal_archive',
        where: 'room = ? AND dist = ?',
        whereArgs: [room, dist],
      );
      if (rows.isEmpty || rows.first['bytes'] == null) {
        // Asked dist is gone from the archive (rotated out /
        // evicted): answering nothing strands the requester
        // re-asking the same dead dist forever. The requester
        // is already proven plausible for THIS room, so send
        // the current distribution — it unlocks everything
        // under the live key and nothing wider.
        await _sendDistributionTo(room, from, force: true);
        return 'answered-current';
      }
      await _sendDistributionBytesTo(
        room,
        from,
        dist,
        Uint8List.fromList((rows.first['bytes'] as List).cast<int>()),
      );
    } else {
      await _sendDistributionTo(room, from, force: true);
    }
    return 'answered';
  }

  // ----------------------------------------------------- encrypt/decrypt

  @override
  Future<Map<String, dynamic>?> encryptObject(
    String room,
    Map<String, dynamic> object,
  ) => _serialized(() => _encryptObject(room, object));

  Future<Map<String, dynamic>?> _encryptObject(
    String room,
    Map<String, dynamic> object,
  ) async {
    if (!_ready || !Rooms.isValid(room)) return null;
    if (!await _ownEligible(room)) return null;
    try {
      var st = await _roomKey(room);
      if (st.dist != null &&
          st.distTs > 0 &&
          DateTime.now().millisecondsSinceEpoch - st.distTs > epochMs) {
        await _rotate(room); // 24h epoch, lazily on send
        st = await _roomKey(room);
      } else {
        await _createDistribution(room);
        st = await _roomKey(room);
      }
      if (st.dist == null) return null;
      // Fan this room's sender key out before the ciphertext
      // (bounded: most-recent 256; the rest heal on keyreq).
      for (final pub in fanoutTargets(await knownMembers(room))) {
        if (_dmEligible(room, pub)) {
          try {
            await _sendDistributionTo(room, pub);
          } catch (_) {}
        }
      }
      final plaintext = utf8.encode(jsonEncode(object));
      final ct = await _groupCipher.encrypt(_myAddr, st.dist!, plaintext);
      // Sender-key record was persisted by the store before encrypt
      // returned, so a reload cannot reuse this chain index.
      final type = object['type'] as String?;
      final pushWorthy = !const {
        'location-update',
        'p2p-signal',
        'group-note',
        'notice',
      }.contains(type);
      return {
        'v': 2,
        'enc': 1,
        'id': object['id'],
        'from': _myPub,
        'dist': st.dist,
        'room': room,
        'skm': base64Encode(ct),
        'ts': DateTime.now().millisecondsSinceEpoch,
        'push': pushWorthy ? 1 : 0,
      };
    } catch (_) {
      return null;
    }
  }

  @override
  Future<Map<String, dynamic>?> decryptEnvelope(
    String room,
    Map<String, dynamic> envelope,
  ) => _serialized(() => _decryptEnvelope(room, envelope));

  Future<Map<String, dynamic>?> _decryptEnvelope(
    String room,
    Map<String, dynamic> envelope,
  ) async {
    if (!_ready) return null;
    final from = envelope['from'];
    final skm = envelope['skm'];
    if (from is! String || !_hex64.hasMatch(from) || skm is! String) {
      return null;
    }
    if (from == _myPub) return null; // own echo; local copy exists
    if (!await _peerEligible(room, from)) return null;
    try {
      final bytes = base64Decode(skm);
      // Embedded distribution id is authoritative (PWA store lookup
      // is keyed by it); envelope dist is a hint for keyreq.
      final distId = SenderKeyMessage.deserialize(data: bytes).distributionId();
      final plaintext = await _groupCipher.decrypt(_addr(from), distId, bytes);
      final decoded = jsonDecode(utf8.decode(plaintext));
      if (decoded is! Map<String, dynamic>) return null;
      final innerRoom = decoded['_room'];
      if (innerRoom != null && innerRoom != room) return null;
      return decoded;
    } catch (e) {
      // Reason class only (e.g. no sender key yet vs bad MAC):
      // diagnostics must never carry content or key material.
      lastDecryptError = 'envelope:${e.runtimeType}';
      return null;
    }
  }

  void dispose() {
    for (final timer in _joinRotateTimers.values) {
      timer.cancel();
    }
    _joinRotateTimers.clear();
  }
}
