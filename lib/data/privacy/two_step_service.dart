import 'dart:math';

import 'package:cryptography/cryptography.dart';

import 'app_lock_service.dart';

/// RFC 6238 TOTP (SHA-1, 30s step, 6 digits) — the same codes
/// authenticator apps produce, so users can enrol X Group in
/// Google/Microsoft Authenticator etc. Verified against the
/// RFC 6238 test vectors in privacy_status_test.dart.
abstract final class Totp {
  static const _b32 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';

  static String base32Encode(List<int> bytes) {
    final out = StringBuffer();
    var acc = 0, bits = 0;
    for (final b in bytes) {
      acc = (acc << 8) | b;
      bits += 8;
      while (bits >= 5) {
        bits -= 5;
        out.write(_b32[(acc >> bits) & 31]);
      }
    }
    if (bits > 0) out.write(_b32[(acc << (5 - bits)) & 31]);
    return out.toString();
  }

  static List<int>? base32Decode(String input) {
    final clean = input.toUpperCase().replaceAll(RegExp(r'[\s=-]'), '');
    if (clean.isEmpty) return null;
    final out = <int>[];
    var acc = 0, bits = 0;
    for (final ch in clean.split('')) {
      final v = _b32.indexOf(ch);
      if (v < 0) return null;
      acc = (acc << 5) | v;
      bits += 5;
      if (bits >= 8) {
        bits -= 8;
        out.add((acc >> bits) & 0xff);
      }
    }
    return out;
  }

  static String generateSecret() {
    final rng = Random.secure();
    return base32Encode(List<int>.generate(20, (_) => rng.nextInt(256)));
  }

  static Future<String> codeForCounter(List<int> secret, int counter) async {
    final msg = List<int>.generate(8, (i) => (counter >> (8 * (7 - i))) & 0xff);
    final mac = await Hmac.sha1().calculateMac(
      msg,
      secretKey: SecretKey(secret),
    );
    final h = mac.bytes;
    final offset = h[h.length - 1] & 0x0f;
    final binary =
        ((h[offset] & 0x7f) << 24) |
        ((h[offset + 1] & 0xff) << 16) |
        ((h[offset + 2] & 0xff) << 8) |
        (h[offset + 3] & 0xff);
    return (binary % 1000000).toString().padLeft(6, '0');
  }

  static Future<String> code(String base32Secret, {DateTime? at}) async {
    final secret = base32Decode(base32Secret);
    if (secret == null) return '';
    final counter = (at ?? DateTime.now()).millisecondsSinceEpoch ~/ 30000;
    return codeForCounter(secret, counter);
  }

  /// Accept the current step ±1 (clock skew), nothing wider.
  static Future<bool> verify(
    String base32Secret,
    String candidate, {
    DateTime? at,
  }) async {
    final clean = candidate.replaceAll(RegExp(r'\s'), '');
    if (!RegExp(r'^\d{6}$').hasMatch(clean)) return false;
    final secret = base32Decode(base32Secret);
    if (secret == null || secret.length < 10) return false;
    final counter = (at ?? DateTime.now()).millisecondsSinceEpoch ~/ 30000;
    for (final delta in const [-1, 0, 1]) {
      if (await codeForCounter(secret, counter + delta) == clean) {
        return true;
      }
    }
    return false;
  }

  static String otpauthUri(String secret, String account) =>
      'otpauth://totp/${Uri.encodeComponent('X Group:$account')}'
      '?secret=$secret&issuer=${Uri.encodeComponent('X Group')}'
      '&algorithm=SHA1&digits=6&period=30';
}

enum TwoStepMode { none, pin, totp }

/// Two-step verification as a LOCAL second factor (PIN or TOTP)
/// for privacy-sensitive actions on this device: turning app
/// lock off, removing the app PIN, opening locked chats when
/// app lock itself is off, and turning 2SV itself off.
///
/// Interface for the Phase-2 auth worker (separate branch owns
/// Google/email/OTP + account 2SV): this service is deliberately
/// NOT wired into account actions or auth screens here, to avoid
/// conflicts. Auth can reuse [verify] / [requireVerified] /
/// [recentlyVerified] as the on-device second step, or replace
/// the backing store with a server-verified factor behind the
/// same surface. Secrets stay in the platform keystore; the
/// server never sees them.
class TwoStepService {
  TwoStepService({SecureKv? kv}) : _kv = kv ?? FlutterSecureKv();
  final SecureKv _kv;

  static const _modeKey = 'two_step_mode_v1';
  static const _pinHashKey = 'two_step_pin_hash_v1';
  static const _totpKey = 'two_step_totp_secret_v1';

  TwoStepMode mode = TwoStepMode.none;
  bool get enabled => mode != TwoStepMode.none;

  /// A successful check covers sensitive actions for 5 minutes.
  int _verifiedUntilMs = 0;
  bool get recentlyVerified =>
      DateTime.now().millisecondsSinceEpoch < _verifiedUntilMs;

  Future<void> load() async {
    mode = switch (await _kv.read(_modeKey)) {
      'pin' => TwoStepMode.pin,
      'totp' => TwoStepMode.totp,
      _ => TwoStepMode.none,
    };
  }

  Future<void> enablePin(String pin) async {
    if (!PinHasher.isValidPin(pin)) {
      throw ArgumentError('PIN must be 4–6 digits.');
    }
    await _kv.write(_pinHashKey, await PinHasher.hash(pin));
    await _kv.write(_totpKey, null);
    mode = TwoStepMode.pin;
    await _kv.write(_modeKey, 'pin');
    _verifiedUntilMs = DateTime.now().millisecondsSinceEpoch + 300000;
  }

  /// Returns the secret to show once (for authenticator enrolment).
  /// Stays pending until [confirmTotp] proves the user saved it.
  String? _pendingTotp;
  Future<String> beginTotp() async {
    _pendingTotp = Totp.generateSecret();
    return _pendingTotp!;
  }

  Future<bool> confirmTotp(String code) async {
    final secret = _pendingTotp;
    if (secret == null || !await Totp.verify(secret, code)) return false;
    await _kv.write(_totpKey, secret);
    await _kv.write(_pinHashKey, null);
    mode = TwoStepMode.totp;
    await _kv.write(_modeKey, 'totp');
    _pendingTotp = null;
    _verifiedUntilMs = DateTime.now().millisecondsSinceEpoch + 300000;
    return true;
  }

  Future<bool> verify(String code) async {
    final ok = switch (mode) {
      TwoStepMode.none => true,
      TwoStepMode.pin => await PinHasher.verify(
        code.trim(),
        await _kv.read(_pinHashKey),
      ),
      TwoStepMode.totp => await Totp.verify(
        await _kv.read(_totpKey) ?? '',
        code,
      ),
    };
    if (ok) {
      _verifiedUntilMs = DateTime.now().millisecondsSinceEpoch + 300000;
    }
    return ok;
  }

  /// Gate for sensitive account actions. Throws a StateError the
  /// UI recognises ('two-step-required') so it can prompt + retry.
  void requireVerified() {
    if (enabled && !recentlyVerified) {
      throw StateError('two-step-required');
    }
  }

  Future<void> disable(String code) async {
    if (!recentlyVerified && !await verify(code)) {
      throw StateError('That code is not correct.');
    }
    mode = TwoStepMode.none;
    _verifiedUntilMs = 0;
    await _kv.write(_modeKey, null);
    await _kv.write(_pinHashKey, null);
    await _kv.write(_totpKey, null);
  }

  /// For the settings screen: never reveals the secret itself.
  String get label => switch (mode) {
    TwoStepMode.none => 'Off',
    TwoStepMode.pin => 'On · PIN',
    TwoStepMode.totp => 'On · authenticator code',
  };
}
