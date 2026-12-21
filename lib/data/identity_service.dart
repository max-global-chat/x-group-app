import 'dart:convert';
import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'transport/secp256k1.dart';

export 'crypto/crypto_service.dart';

/// Device identity: a secp256k1 (Nostr) keypair generated on first
/// open, secret kept in the platform keystore via
/// flutter_secure_storage — never in SQLite, never sent anywhere.
/// The x-only public key hex is the identity other clients see:
/// DM rooms derive from it, events are BIP340 signed with it, the
/// server verifies those signatures. Slice 1's Ed25519 identity
/// cannot sign Nostr events and is replaced before any release.
class IdentityService {
  IdentityService([FlutterSecureStorage? storage])
    : _storage = storage ?? const FlutterSecureStorage();

  static const _secretKey = 'identity_nostr_secret_v1';
  static const _secretMirrorKey = 'identity_nostr_secret_mirror_v1';
  static const _deviceIdKey = 'identity_device_id_v1';
  static const _deviceIdMirrorKey = 'identity_device_id_mirror_v1';
  static const _profileSnapshotKey = 'identity_profile_snapshot_v1';
  final FlutterSecureStorage _storage;

  List<int>? _secret;
  String? _publicKeyHex;
  String? _deviceId;

  String? get publicKeyHex => _publicKeyHex;

  /// Stable per-device id riding on messages as fromId/deviceId,
  /// same shape as the PWA's myId ('u_' + uid).
  String? get deviceId => _deviceId;

  /// Secret bytes for signing. Must not be persisted or logged.
  List<int> get secret {
    final secret = _secret;
    if (secret == null) throw StateError('identity not initialised');
    return secret;
  }

  /// Thrown when a stored identity exists but cannot be read.
  /// NEVER overwrite it with a fresh key: that silently destroys
  /// the user's identity, chats' keys and @username binding.
  /// Bootstrap shows recovery guidance instead.
  static const corruptMessage =
      'Your saved identity on this phone could not be read, so '
      'nothing was changed. Restart the app; if this keeps '
      'happening, sign in with your account + recovery code to '
      'restore it. Do not clear app data.';

  List<int>? _decodeSecret(String? value) {
    if (value == null || value.isEmpty) return null;
    try {
      final decoded = base64Decode(value);
      return Secp256k1.isValidSecret(decoded) ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  /// True if either the primary or mirrored identity copy is
  /// present. Callers use this BEFORE generation so an update or
  /// partial storage loss can never silently mint a new ID over
  /// evidence of an existing account/chats.
  Future<bool> hasStoredIdentity() async {
    if (_publicKeyHex != null) return true;
    final values = await Future.wait([
      _storage.read(key: _secretKey),
      _storage.read(key: _secretMirrorKey),
    ]);
    return values.any((v) => v != null && v.isNotEmpty);
  }

  Future<String> ensureIdentity({bool allowCreate = true}) async {
    if (_publicKeyHex != null) return _publicKeyHex!;
    final stored = await Future.wait([
      _storage.read(key: _secretKey),
      _storage.read(key: _secretMirrorKey),
    ]);
    final primary = _decodeSecret(stored[0]);
    final mirror = _decodeSecret(stored[1]);
    final anyStored = stored.any((v) => v != null && v.isNotEmpty);
    if (anyStored && primary == null && mirror == null) {
      throw StateError(corruptMessage);
    }
    if (primary != null &&
        mirror != null &&
        base64Encode(primary) != base64Encode(mirror)) {
      // Two different valid identities: choosing either silently
      // could strand chats/@username. Fail closed for recovery.
      throw StateError(corruptMessage);
    }
    var secret = primary ?? mirror;
    if (secret == null) {
      if (!allowCreate) {
        throw StateError(
          'No saved identity was found on this phone. Sign in to '
          'restore your existing ID, or explicitly create a new one.',
        );
      }
      secret = Secp256k1.generateSecret();
    }
    // Repair whichever copy was missing (partial wipe/update).
    final encoded = base64Encode(secret);
    if (stored[0] != encoded) {
      await _storage.write(key: _secretKey, value: encoded);
    }
    if (stored[1] != encoded) {
      await _storage.write(key: _secretMirrorKey, value: encoded);
    }
    _secret = secret;
    _publicKeyHex = Secp256k1.publicKeyHex(secret);

    final deviceIds = await Future.wait([
      _storage.read(key: _deviceIdKey),
      _storage.read(key: _deviceIdMirrorKey),
    ]);
    _deviceId = deviceIds.firstWhere(
      (v) => v != null && v.isNotEmpty,
      orElse: () => null,
    );
    if (_deviceId == null || _deviceId!.isEmpty) {
      final rng = Random.secure();
      const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
      _deviceId =
          'u_${List.generate(12, (_) => chars[rng.nextInt(chars.length)]).join()}';
    }
    if (deviceIds[0] != _deviceId) {
      await _storage.write(key: _deviceIdKey, value: _deviceId);
    }
    if (deviceIds[1] != _deviceId) {
      await _storage.write(key: _deviceIdMirrorKey, value: _deviceId);
    }
    return _publicKeyHex!;
  }

  /// Non-secret profile snapshot mirrored beside the identity.
  /// SQLite remains primary; this repairs name/@username/code if
  /// an update/partial clear loses settings but keeps identity.
  Future<Map<String, dynamic>?> readProfileSnapshot() async {
    try {
      final raw = await _storage.read(key: _profileSnapshotKey);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> writeProfileSnapshot(Map<String, Object?> snapshot) =>
      _storage.write(key: _profileSnapshotKey, value: jsonEncode(snapshot));

  /// Hex secret for the encrypted recovery bundle ONLY. Caller
  /// must encrypt immediately; never log or persist plaintext.
  String get secretHex =>
      secret.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  /// Replace identity from a decrypted recovery bundle. Validates
  /// before writing; caller restarts sync/crypto afterwards.
  Future<bool> importIdentity({
    required String nostrSkHex,
    String? deviceId,
  }) async {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(nostrSkHex)) return false;
    final bytes = <int>[
      for (var i = 0; i < 64; i += 2)
        int.parse(nostrSkHex.substring(i, i + 2), radix: 16),
    ];
    if (!Secp256k1.isValidSecret(bytes)) return false;
    final encoded = base64Encode(bytes);
    await _storage.write(key: _secretKey, value: encoded);
    await _storage.write(key: _secretMirrorKey, value: encoded);
    _secret = bytes;
    _publicKeyHex = Secp256k1.publicKeyHex(bytes);
    if (deviceId != null &&
        deviceId.startsWith('u_') &&
        deviceId.length > 2 &&
        deviceId.length <= 64) {
      _deviceId = deviceId;
      await _storage.write(key: _deviceIdKey, value: deviceId);
      await _storage.write(key: _deviceIdMirrorKey, value: deviceId);
    }
    return true;
  }

  String get fingerprint {
    final hex = _publicKeyHex ?? '';
    if (hex.length < 16) return hex;
    return '${hex.substring(0, 8)}…${hex.substring(hex.length - 8)}';
  }
}

// E2EE lives in lib/data/crypto/: CryptoService facade +
// SignalCrypto (Signal Sender Keys, PWA-compatible). The old
// PendingSignalCrypto stub is gone; sends are held only while
// SignalCrypto is not ready, never downgraded to plaintext.
