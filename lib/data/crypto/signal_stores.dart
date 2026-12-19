import 'dart:typed_data';

import 'package:libsignal/libsignal.dart';
import 'package:sqflite/sqflite.dart';

/// Durable libsignal stores backed by the app SQLite database.
///
/// Contract (libsignal SECURITY.md): every write future completes
/// only after the SQLite write commits, so a crash can never rewind
/// a ratchet / sender-key chain and reuse a message key. Callers
/// (SignalCrypto) additionally serialize whole operations — a lock
/// inside the store alone cannot protect load→ratchet→store.
///
/// The Signal identity keypair itself is NOT stored here; it lives
/// in flutter_secure_storage (platform keystore). Signed/Kyber
/// pre-key records (which contain their private halves, like the
/// PWA's IndexedDB records) are serialized rows in SQLite.
class SignalStores {
  SignalStores(this._db);

  final Database _db;

  late final identity = _IdentityStore(_db);
  late final session = _SessionStore(_db);
  late final preKey = _PreKeyStore(_db);
  late final signedPreKey = _SignedPreKeyStore(_db);
  late final kyberPreKey = _KyberPreKeyStore(_db);
  late final senderKey = _SenderKeyStore(_db);

  /// Set by SignalCrypto.init before any cipher use.
  void bindIdentity(IdentityKeyPair pair, int registrationId) {
    identity._pair = pair;
    identity._registrationId = registrationId;
  }
}

Uint8List _bytes(Object? v) =>
    v is Uint8List ? v : Uint8List.fromList((v as List).cast<int>());

class _IdentityStore implements IdentityKeyStore {
  _IdentityStore(this._db);
  final Database _db;
  IdentityKeyPair? _pair;
  int _registrationId = 0;

  @override
  Future<IdentityKeyPair> getIdentityKeyPair() async {
    final pair = _pair;
    if (pair == null) throw StateError('signal identity not bound');
    return pair;
  }

  @override
  Future<int> getLocalRegistrationId() async => _registrationId;

  @override
  Future<bool> saveIdentity(
    ProtocolAddress address,
    PublicKey identityKey,
  ) async {
    final existing = await getIdentity(address);
    final serialized = identityKey.serialize();
    if (existing != null && _listEquals(existing.serialize(), serialized)) {
      return false; // unchanged: cheap no-op, already durable
    }
    await _db.insert('signal_identities', {
      'name': address.name(),
      'device_id': address.deviceId(),
      'identity_key': serialized,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    return true;
  }

  @override
  Future<PublicKey?> getIdentity(ProtocolAddress address) async {
    final rows = await _db.query(
      'signal_identities',
      where: 'name = ? AND device_id = ?',
      whereArgs: [address.name(), address.deviceId()],
    );
    if (rows.isEmpty) return null;
    return PublicKey.deserialize(bytes: _bytes(rows.first['identity_key']));
  }

  @override
  Future<bool> isTrustedIdentity(
    ProtocolAddress address,
    PublicKey identityKey,
    Direction direction,
  ) async {
    // TOFU, matching the PWA: first sight trusted, a changed key is
    // not. (The ciphers enforce this via getIdentity; this mirrors
    // the same policy for any direct caller.)
    final existing = await getIdentity(address);
    if (existing == null) return true;
    return _listEquals(existing.serialize(), identityKey.serialize());
  }
}

bool _listEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

class _SessionStore implements SessionStore {
  _SessionStore(this._db);
  final Database _db;

  @override
  Future<SessionRecord?> loadSession(ProtocolAddress address) async {
    final rows = await _db.query(
      'signal_sessions',
      where: 'name = ? AND device_id = ?',
      whereArgs: [address.name(), address.deviceId()],
    );
    if (rows.isEmpty) return null;
    return SessionRecord.deserialize(bytes: _bytes(rows.first['record']));
  }

  @override
  Future<void> storeSession(ProtocolAddress address, SessionRecord record) =>
      _db.insert('signal_sessions', {
        'name': address.name(),
        'device_id': address.deviceId(),
        'record': record.serialize(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);

  @override
  Future<bool> containsSession(ProtocolAddress address) async =>
      (await loadSession(address)) != null;

  @override
  Future<void> deleteSession(ProtocolAddress address) => _db.delete(
    'signal_sessions',
    where: 'name = ? AND device_id = ?',
    whereArgs: [address.name(), address.deviceId()],
  );

  @override
  Future<void> deleteAllSessions(String name) =>
      _db.delete('signal_sessions', where: 'name = ?', whereArgs: [name]);

  @override
  Future<List<int>> getSubDeviceSessions(String name) async {
    final rows = await _db.query(
      'signal_sessions',
      columns: ['device_id'],
      where: 'name = ?',
      whereArgs: [name],
    );
    return rows.map((r) => r['device_id']! as int).toList();
  }
}

class _PreKeyStore implements PreKeyStore {
  _PreKeyStore(this._db);
  final Database _db;

  @override
  Future<PreKeyRecord?> loadPreKey(int preKeyId) async {
    final rows = await _db.query(
      'signal_prekeys',
      where: 'id = ?',
      whereArgs: [preKeyId],
    );
    if (rows.isEmpty) return null;
    return PreKeyRecord.deserialize(bytes: _bytes(rows.first['record']));
  }

  @override
  Future<void> storePreKey(int preKeyId, PreKeyRecord record) => _db.insert(
    'signal_prekeys',
    {'id': preKeyId, 'record': record.serialize()},
    conflictAlgorithm: ConflictAlgorithm.replace,
  );

  @override
  Future<bool> containsPreKey(int preKeyId) async =>
      (await loadPreKey(preKeyId)) != null;

  @override
  Future<void> removePreKey(int preKeyId) =>
      _db.delete('signal_prekeys', where: 'id = ?', whereArgs: [preKeyId]);

  @override
  Future<List<int>> getAllPreKeyIds() async {
    final rows = await _db.query('signal_prekeys', columns: ['id']);
    return rows.map((r) => r['id']! as int).toList();
  }
}

class _SignedPreKeyStore implements SignedPreKeyStore {
  _SignedPreKeyStore(this._db);
  final Database _db;

  @override
  Future<SignedPreKeyRecord?> loadSignedPreKey(int signedPreKeyId) async {
    final rows = await _db.query(
      'signal_signed_prekeys',
      where: 'id = ?',
      whereArgs: [signedPreKeyId],
    );
    if (rows.isEmpty) return null;
    return SignedPreKeyRecord.deserialize(bytes: _bytes(rows.first['record']));
  }

  @override
  Future<void> storeSignedPreKey(
    int signedPreKeyId,
    SignedPreKeyRecord record,
  ) => _db.insert('signal_signed_prekeys', {
    'id': signedPreKeyId,
    'record': record.serialize(),
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  @override
  Future<bool> containsSignedPreKey(int signedPreKeyId) async =>
      (await loadSignedPreKey(signedPreKeyId)) != null;

  @override
  Future<void> removeSignedPreKey(int signedPreKeyId) => _db.delete(
    'signal_signed_prekeys',
    where: 'id = ?',
    whereArgs: [signedPreKeyId],
  );

  @override
  Future<List<int>> getAllSignedPreKeyIds() async {
    final rows = await _db.query('signal_signed_prekeys', columns: ['id']);
    return rows.map((r) => r['id']! as int).toList();
  }
}

class _KyberPreKeyStore implements KyberPreKeyStore {
  _KyberPreKeyStore(this._db);
  final Database _db;

  @override
  Future<KyberPreKeyRecord?> loadKyberPreKey(int kyberPreKeyId) async {
    final rows = await _db.query(
      'signal_kyber_prekeys',
      where: 'id = ?',
      whereArgs: [kyberPreKeyId],
    );
    if (rows.isEmpty) return null;
    return KyberPreKeyRecord.deserialize(bytes: _bytes(rows.first['record']));
  }

  @override
  Future<void> storeKyberPreKey(int kyberPreKeyId, KyberPreKeyRecord record) =>
      _db.insert('signal_kyber_prekeys', {
        'id': kyberPreKeyId,
        'record': record.serialize(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);

  @override
  Future<bool> containsKyberPreKey(int kyberPreKeyId) async =>
      (await loadKyberPreKey(kyberPreKeyId)) != null;

  /// Our Kyber pre-key is last-resort (id 1, same as the PWA): keep
  /// serving it, but durably record each (kyber, signed, baseKey)
  /// agreement triple and refuse a replay with `false`.
  @override
  Future<bool> markKyberPreKeyUsed(
    int kyberPreKeyId,
    int signedPreKeyId,
    PublicKey baseKey,
  ) async {
    final rowId = await _db.insert('signal_kyber_used', {
      'kyber_id': kyberPreKeyId,
      'signed_id': signedPreKeyId,
      'base_key': baseKey.serialize(),
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    return rowId != 0;
  }

  @override
  Future<void> removeKyberPreKey(int kyberPreKeyId) => _db.delete(
    'signal_kyber_prekeys',
    where: 'id = ?',
    whereArgs: [kyberPreKeyId],
  );

  @override
  Future<List<int>> getAllKyberPreKeyIds() async {
    final rows = await _db.query('signal_kyber_prekeys', columns: ['id']);
    return rows.map((r) => r['id']! as int).toList();
  }
}

class _SenderKeyStore implements SenderKeyStore {
  _SenderKeyStore(this._db);
  final Database _db;

  @override
  Future<Uint8List?> loadSenderKey(SenderKeyName senderKeyName) async {
    final rows = await _db.query(
      'signal_sender_keys',
      where: 'name = ? AND device_id = ? AND dist = ?',
      whereArgs: [
        senderKeyName.sender.name(),
        senderKeyName.sender.deviceId(),
        senderKeyName.distributionId,
      ],
    );
    if (rows.isEmpty) return null;
    return _bytes(rows.first['record']);
  }

  @override
  Future<void> storeSenderKey(SenderKeyName senderKeyName, Uint8List record) =>
      _db.insert('signal_sender_keys', {
        'name': senderKeyName.sender.name(),
        'device_id': senderKeyName.sender.deviceId(),
        'dist': senderKeyName.distributionId,
        'record': record,
      }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<void> deleteSenderKey(String name, String dist) => _db.delete(
    'signal_sender_keys',
    where: 'name = ? AND dist = ?',
    whereArgs: [name, dist],
  );
}
