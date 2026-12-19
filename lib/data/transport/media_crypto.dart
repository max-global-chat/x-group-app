import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Hosted-media encryption, byte-compatible with the PWA
/// (index.html E2EE.encryptMedia/decryptMedia):
/// AES-256-GCM, random 32-byte key + 12-byte IV per file,
/// uploaded bytes are ciphertext‖16-byte tag (WebCrypto layout),
/// mediaTag = last 16 bytes (b64), mediaHash = SHA-256 hex of the
/// uploaded bytes. Key/IV/tag/hash travel ONLY inside the Signal
/// E2EE envelope — Blossom/the server see ciphertext only.
/// If encryption fails the send stays in the outbox; plaintext is
/// never uploaded to a host.
class EncryptedMedia {
  const EncryptedMedia({
    required this.bytes,
    required this.keyB64,
    required this.ivB64,
    required this.tagB64,
    required this.hashHex,
  });
  final List<int> bytes;
  final String keyB64;
  final String ivB64;
  final String tagB64;
  final String hashHex;
}

abstract final class MediaCrypto {
  static final _aes = AesGcm.with256bits();
  static final _random = Random.secure();

  static List<int> _rand(int n) =>
      List<int>.generate(n, (_) => _random.nextInt(256));

  static Future<String> sha256Hex(List<int> bytes) async {
    final hash = await Sha256().hash(bytes);
    return hash.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static Future<EncryptedMedia> encrypt(List<int> plain) async {
    final key = _rand(32);
    final iv = _rand(12);
    final box = await _aes.encrypt(plain, secretKey: SecretKey(key), nonce: iv);
    final bytes = Uint8List.fromList([...box.cipherText, ...box.mac.bytes]);
    return EncryptedMedia(
      bytes: bytes,
      keyB64: base64Encode(key),
      ivB64: base64Encode(iv),
      tagB64: base64Encode(box.mac.bytes),
      hashHex: await sha256Hex(bytes),
    );
  }

  /// Verify hash (when present) then decrypt ct‖tag. Throws on
  /// tamper/wrong key — caller keeps the delivery copy for retry
  /// and never saves corrupt plaintext.
  static Future<List<int>> decrypt(
    List<int> bytes, {
    required String keyB64,
    required String ivB64,
    String? hashHex,
  }) async {
    if (bytes.length < 16) throw const FormatException('media too short');
    if (hashHex != null && hashHex.isNotEmpty) {
      if (await sha256Hex(bytes) != hashHex.toLowerCase()) {
        throw const FormatException('media hash mismatch');
      }
    }
    final key = base64Decode(keyB64);
    final iv = base64Decode(ivB64);
    if (key.length != 32 || iv.length != 12) {
      throw const FormatException('bad media key/iv');
    }
    final ct = bytes.sublist(0, bytes.length - 16);
    final tag = bytes.sublist(bytes.length - 16);
    return _aes.decrypt(
      SecretBox(ct, nonce: iv, mac: Mac(tag)),
      secretKey: SecretKey(key),
    );
  }
}
