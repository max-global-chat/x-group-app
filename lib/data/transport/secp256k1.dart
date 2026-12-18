import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// secp256k1 + BIP340 Schnorr, pure Dart.
///
/// X Group identity is a Nostr keypair: the PWA signs kind-1 events
/// with BIP340 and the server verifies them (schnorr.php) before
/// storing. Native must speak exactly that, so identity here is a
/// secp256k1 secret with an x-only public key — NOT Ed25519.
///
/// Implemented from the BIP340 spec and tested against its official
/// test vectors (test/bip340_test.dart). Point math uses BigInt
/// affine coordinates: fine for sign/verify a few times per message,
/// not constant-time — the secret never leaves the device and the
/// threat model is the same honest-users model as the PWA. If a
/// maintained audited Dart binding appears, swap behind this API.
abstract final class Secp256k1 {
  static final BigInt p = BigInt.parse(
    'FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F',
    radix: 16,
  );
  static final BigInt n = BigInt.parse(
    'FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141',
    radix: 16,
  );
  static final BigInt gx = BigInt.parse(
    '79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798',
    radix: 16,
  );
  static final BigInt gy = BigInt.parse(
    '483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8',
    radix: 16,
  );

  static bool isValidSecret(List<int> secret) {
    if (secret.length != 32) return false;
    final d = _int(secret);
    return d > BigInt.zero && d < n;
  }

  static List<int> generateSecret() {
    final rng = Random.secure();
    while (true) {
      final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
      if (isValidSecret(bytes)) return bytes;
    }
  }

  /// x-only public key (32 bytes) for [secret].
  static List<int> publicKey(List<int> secret) {
    final point = _mul(_int(secret), (gx, gy));
    return _bytes(point.$1);
  }

  static String publicKeyHex(List<int> secret) => hex(publicKey(secret));

  /// BIP340 sign [message] (any length; hashed per spec via the
  /// challenge, message itself is not pre-hashed by the caller).
  /// [auxRand] is 32 bytes; injectable for test vectors.
  static Future<List<int>> sign(
    List<int> secret,
    List<int> message, {
    List<int>? auxRand,
  }) async {
    final d0 = _int(secret);
    if (d0 <= BigInt.zero || d0 >= n) {
      throw ArgumentError('invalid secret key');
    }
    final point = _mul(d0, (gx, gy));
    final d = point.$2.isEven ? d0 : n - d0;
    final px = _bytes(point.$1);
    final aux = auxRand ?? _random32();
    final t = _xor(_bytes(d), await _taggedHash('BIP0340/aux', aux));
    final rand = await _taggedHash('BIP0340/nonce', [...t, ...px, ...message]);
    final k0 = _int(rand) % n;
    if (k0 == BigInt.zero) throw StateError('nonce generation failed');
    final rPoint = _mul(k0, (gx, gy));
    final k = rPoint.$2.isEven ? k0 : n - k0;
    final rx = _bytes(rPoint.$1);
    final e =
        _int(
          await _taggedHash('BIP0340/challenge', [...rx, ...px, ...message]),
        ) %
        n;
    final sig = [...rx, ..._bytes((k + e * d) % n)];
    if (!await verify(px, message, sig)) {
      throw StateError('signature self-check failed');
    }
    return sig;
  }

  /// BIP340 verify. Returns false (never throws) on any bad input.
  static Future<bool> verify(
    List<int> publicKey,
    List<int> message,
    List<int> signature,
  ) async {
    try {
      if (publicKey.length != 32 || signature.length != 64) return false;
      final px = _int(publicKey);
      final rx = _int(signature.sublist(0, 32));
      final s = _int(signature.sublist(32));
      if (px >= p || rx >= p || s >= n) return false;
      final point = _liftX(px);
      if (point == null) return false;
      final e =
          _int(
            await _taggedHash('BIP0340/challenge', [
              ...signature.sublist(0, 32),
              ...publicKey,
              ...message,
            ]),
          ) %
          n;
      // R = s*G - e*P
      final r = _add(_mul(s, (gx, gy)), _neg(_mul(e, point)));
      if (r == null) return false;
      return r.$2.isEven && r.$1 == rx;
    } catch (_) {
      return false;
    }
  }

  static Future<List<int>> _taggedHash(String tag, List<int> data) async {
    final tagHash = await _sha256(utf8.encode(tag));
    return _sha256([...tagHash, ...tagHash, ...data]);
  }

  static Future<List<int>> _sha256(List<int> data) async {
    final hash = await Sha256().hash(data);
    return hash.bytes;
  }

  static (BigInt, BigInt)? _liftX(BigInt x) {
    if (x >= p) return null;
    final ySq = (x.modPow(BigInt.from(3), p) + BigInt.from(7)) % p;
    final y = ySq.modPow((p + BigInt.one) ~/ BigInt.from(4), p);
    if ((y * y) % p != ySq) return null;
    return (x, y.isEven ? y : p - y);
  }

  static (BigInt, BigInt)? _add((BigInt, BigInt)? a, (BigInt, BigInt)? b) {
    if (a == null) return b;
    if (b == null) return a;
    final (x1, y1) = a;
    final (x2, y2) = b;
    if (x1 == x2 && (y1 + y2) % p == BigInt.zero) return null;
    final BigInt slope;
    if (x1 == x2 && y1 == y2) {
      slope = (BigInt.from(3) * x1 * x1) * (BigInt.two * y1).modInverse(p) % p;
    } else {
      slope = (y2 - y1) * (x2 - x1).modInverse(p) % p;
    }
    final x3 = (slope * slope - x1 - x2) % p;
    final y3 = (slope * (x1 - x3) - y1) % p;
    return (x3, y3);
  }

  static (BigInt, BigInt)? _neg((BigInt, BigInt)? a) =>
      a == null ? null : (a.$1, (p - a.$2) % p);

  static (BigInt, BigInt) _mul(BigInt k, (BigInt, BigInt) point) {
    (BigInt, BigInt)? result;
    (BigInt, BigInt)? addend = point;
    var scalar = k;
    while (scalar > BigInt.zero) {
      if (scalar.isOdd) result = _add(result, addend);
      addend = _add(addend, addend);
      scalar >>= 1;
    }
    return result!;
  }

  static BigInt _int(List<int> bytes) {
    var value = BigInt.zero;
    for (final b in bytes) {
      value = (value << 8) | BigInt.from(b & 0xff);
    }
    return value;
  }

  static List<int> _bytes(BigInt value) {
    final out = Uint8List(32);
    var v = value;
    for (var i = 31; i >= 0; i--) {
      out[i] = (v & BigInt.from(0xff)).toInt();
      v >>= 8;
    }
    return out;
  }

  static List<int> _xor(List<int> a, List<int> b) =>
      List<int>.generate(a.length, (i) => a[i] ^ b[i]);

  static List<int> _random32() {
    final rng = Random.secure();
    return List<int>.generate(32, (_) => rng.nextInt(256));
  }

  static String hex(List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static List<int> unhex(String hex) {
    final out = <int>[];
    for (var i = 0; i + 1 < hex.length; i += 2) {
      out.add(int.parse(hex.substring(i, i + 2), radix: 16));
    }
    return out;
  }
}
