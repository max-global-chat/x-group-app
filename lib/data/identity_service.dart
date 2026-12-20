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
  static const _deviceIdKey = 'identity_device_id_v1';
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

  Future<String> ensureIdentity() async {
    if (_publicKeyHex != null) return _publicKeyHex!;
    final existing = await _storage.read(key: _secretKey);
    List<int>? secret;
    if (existing != null && existing.isNotEmpty) {
      try {
        final decoded = base64Decode(existing);
        if (Secp256k1.isValidSecret(decoded)) secret = decoded;
      } catch (_) {
        secret = null;
      }
      if (secret == null) {
        throw StateError(corruptMessage);
      }
    }
    if (secret == null) {
      secret = Secp256k1.generateSecret();
      await _storage.write(key: _secretKey, value: base64Encode(secret));
    }
    _secret = secret;
    _publicKeyHex = Secp256k1.publicKeyHex(secret);

    _deviceId = await _storage.read(key: _deviceIdKey);
    if (_deviceId == null || _deviceId!.isEmpty) {
      final rng = Random.secure();
      const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
      _deviceId =
          'u_${List.generate(12, (_) => chars[rng.nextInt(chars.length)]).join()}';
      await _storage.write(key: _deviceIdKey, value: _deviceId);
    }
    return _publicKeyHex!;
  }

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
    await _storage.write(key: _secretKey, value: base64Encode(bytes));
    _secret = bytes;
    _publicKeyHex = Secp256k1.publicKeyHex(bytes);
    if (deviceId != null &&
        deviceId.startsWith('u_') &&
        deviceId.length > 2 &&
        deviceId.length <= 64) {
      _deviceId = deviceId;
      await _storage.write(key: _deviceIdKey, value: deviceId);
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
