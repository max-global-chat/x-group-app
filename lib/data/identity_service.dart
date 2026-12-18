import 'dart:convert';
import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'transport/secp256k1.dart';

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

  Future<String> ensureIdentity() async {
    if (_publicKeyHex != null) return _publicKeyHex!;
    final existing = await _storage.read(key: _secretKey);
    List<int>? secret;
    if (existing != null) {
      try {
        final decoded = base64Decode(existing);
        if (Secp256k1.isValidSecret(decoded)) secret = decoded;
      } catch (_) {
        secret = null;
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

  String get fingerprint {
    final hex = _publicKeyHex ?? '';
    if (hex.length < 16) return hex;
    return '${hex.substring(0, 8)}…${hex.substring(hex.length - 8)}';
  }
}

/// Crypto facade. Features depend on this interface only.
///
/// E2EE STATUS (honest): the PWA encrypts with Signal Sender Keys
/// (libsignal WASM); DMs always, groups from birth. The only Dart
/// binding speaking the modern libsignal wire format is the
/// unofficial `libsignal` FFI package (Rust core, prebuilt Android
/// arm64) — AGPL-3.0, so distributing the app then requires
/// publishing the whole app source under AGPL. That is a
/// client/licensing decision, so it is NOT integrated yet. Until
/// then: inbound v2 = locked placeholders, DM sends held (never
/// plaintext), group sends v1 plaintext (PWA marks them plain).
/// See docs/TRANSPORT.md.
abstract interface class CryptoService {
  Future<List<int>> encryptForRoom(String roomId, List<int> plaintext);
  Future<List<int>> decryptFromRoom(String roomId, List<int> ciphertext);
  bool get isSignalBacked;
}

class PendingSignalCrypto implements CryptoService {
  @override
  bool get isSignalBacked => false;

  @override
  Future<List<int>> encryptForRoom(String roomId, List<int> plaintext) =>
      throw StateError(
        'Signal E2EE not yet wired in native app — see docs/TRANSPORT.md',
      );

  @override
  Future<List<int>> decryptFromRoom(String roomId, List<int> ciphertext) =>
      throw StateError(
        'Signal E2EE not yet wired in native app — see docs/TRANSPORT.md',
      );
}
