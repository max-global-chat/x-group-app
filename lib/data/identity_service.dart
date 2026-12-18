import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Device identity: an Ed25519 signing keypair generated on first open,
/// private seed kept in the platform keystore (Android Keystore / iOS
/// Keychain) via flutter_secure_storage — never in SQLite, never sent
/// anywhere. The public key hex is the device identity other clients see.
///
/// HONEST GAP: full Signal-protocol E2EE (libsignal Sender Keys, interop
/// with the web envelopes) is a spike behind [CryptoService]; this MVP
/// establishes identity keys + storage correctly and does NOT pretend
/// messages are Signal-encrypted yet.
class IdentityService {
  IdentityService([FlutterSecureStorage? storage])
    : _storage = storage ?? const FlutterSecureStorage();

  static const _seedKey = 'identity_ed25519_seed_v1';
  final FlutterSecureStorage _storage;
  final Ed25519 _algorithm = Ed25519();

  SimpleKeyPair? _keyPair;
  String? _publicKeyHex;

  String? get publicKeyHex => _publicKeyHex;

  Future<String> ensureIdentity() async {
    if (_publicKeyHex != null) return _publicKeyHex!;
    final existing = await _storage.read(key: _seedKey);
    if (existing != null) {
      final seed = base64Decode(existing);
      _keyPair = await _algorithm.newKeyPairFromSeed(seed);
    } else {
      _keyPair = await _algorithm.newKeyPair();
      final seed = await _keyPair!.extractPrivateKeyBytes();
      await _storage.write(key: _seedKey, value: base64Encode(seed));
    }
    final publicKey = await _keyPair!.extractPublicKey();
    _publicKeyHex = publicKey.bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    return _publicKeyHex!;
  }

  /// Short fingerprint for profile/safety display.
  String get fingerprint {
    final hex = _publicKeyHex ?? '';
    if (hex.length < 16) return hex;
    return '${hex.substring(0, 8)}…${hex.substring(hex.length - 8)}';
  }
}

/// Crypto facade. Features depend on this interface only, so the
/// libsignal binding (AGPL, unofficial Dart FFI wrapper — see mastery
/// brief §5) can land without touching UI/data code.
abstract interface class CryptoService {
  Future<List<int>> encryptForRoom(String roomId, List<int> plaintext);
  Future<List<int>> decryptFromRoom(String roomId, List<int> ciphertext);
  bool get isSignalBacked;
}

/// Placeholder until the libsignal interop spike passes. Deliberately
/// throws instead of silently sending plaintext labelled "encrypted".
class PendingSignalCrypto implements CryptoService {
  @override
  bool get isSignalBacked => false;

  @override
  Future<List<int>> encryptForRoom(String roomId, List<int> plaintext) =>
      throw StateError(
        'Signal E2EE not yet wired in native MVP — see docs/NATIVE.md',
      );

  @override
  Future<List<int>> decryptFromRoom(String roomId, List<int> ciphertext) =>
      throw StateError(
        'Signal E2EE not yet wired in native MVP — see docs/NATIVE.md',
      );
}
