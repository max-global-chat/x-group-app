import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:local_auth/local_auth.dart';

/// Secure key/value seam: platform keystore in production,
/// in-memory in tests. PIN hashes + TOTP secrets live here,
/// never in SQLite and never logged.
abstract interface class SecureKv {
  Future<String?> read(String key);
  Future<void> write(String key, String? value);
}

class FlutterSecureKv implements SecureKv {
  FlutterSecureKv([FlutterSecureStorage? storage])
    : _storage = storage ?? const FlutterSecureStorage();
  final FlutterSecureStorage _storage;
  @override
  Future<String?> read(String key) => _storage.read(key: key);
  @override
  Future<void> write(String key, String? value) => value == null
      ? _storage.delete(key: key)
      : _storage.write(key: key, value: value);
}

class MemorySecureKv implements SecureKv {
  final map = <String, String>{};
  @override
  Future<String?> read(String key) async => map[key];
  @override
  Future<void> write(String key, String? value) async {
    if (value == null) {
      map.remove(key);
    } else {
      map[key] = value;
    }
  }
}

/// PIN hashing: PBKDF2-HMAC-SHA256 with a per-PIN random salt.
/// A 4-6 digit PIN is low-entropy, so the KDF cost + the
/// persisted attempt lockout are what slow guessing down; the
/// hash itself only ever sits in the platform keystore.
abstract final class PinHasher {
  // 50k: unlock must feel instant on a low-end phone; the
  // persisted attempt lockout + keystore storage carry the rest
  // of the guessing resistance for a 4-6 digit PIN.
  static const iterations = 50000;
  static final _random = Random.secure();

  static bool isValidPin(String pin) => RegExp(r'^\d{4,6}$').hasMatch(pin);

  static Future<String> hash(String pin) async {
    final salt = List<int>.generate(16, (_) => _random.nextInt(256));
    final key = await _derive(pin, salt, iterations);
    return 'pbkdf2-sha256:$iterations:${base64Encode(salt)}:'
        '${base64Encode(key)}';
  }

  static Future<bool> verify(String pin, String? stored) async {
    if (stored == null) return false;
    final parts = stored.split(':');
    if (parts.length != 4 || parts[0] != 'pbkdf2-sha256') return false;
    final iter = int.tryParse(parts[1]) ?? 0;
    if (iter < 10000 || iter > 2000000) return false;
    try {
      final salt = base64Decode(parts[2]);
      final expected = base64Decode(parts[3]);
      final actual = await _derive(pin, salt, iter);
      if (actual.length != expected.length) return false;
      var diff = 0;
      for (var i = 0; i < actual.length; i++) {
        diff |= actual[i] ^ expected[i];
      }
      return diff == 0;
    } catch (_) {
      return false;
    }
  }

  static Future<List<int>> _derive(String pin, List<int> salt, int iter) {
    final pbkdf2 = Pbkdf2(
      macAlgorithm: Hmac.sha256(),
      iterations: iter,
      bits: 256,
    );
    return pbkdf2
        .deriveKey(secretKey: SecretKey(utf8.encode(pin)), nonce: salt)
        .then((k) => k.extractBytes());
  }
}

/// Biometric seam. Production uses local_auth (fingerprint/face,
/// device-credential fallback off — our own PIN is the fallback,
/// so a weak phone PIN cannot bypass the app PIN).
abstract interface class BiometricGateway {
  Future<bool> get available;
  Future<bool> authenticate(String reason);
}

class LocalAuthGateway implements BiometricGateway {
  LocalAuthGateway([LocalAuthentication? auth])
    : _auth = auth ?? LocalAuthentication();
  final LocalAuthentication _auth;

  @override
  Future<bool> get available async {
    try {
      if (!await _auth.canCheckBiometrics) return false;
      final enrolled = await _auth.getAvailableBiometrics();
      return enrolled.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> authenticate(String reason) async {
    try {
      return await _auth.authenticate(
        localizedReason: reason,
        biometricOnly: true,
        persistAcrossBackgrounding: true,
      );
    } on LocalAuthException {
      return false;
    } catch (_) {
      return false;
    }
  }
}

class FakeBiometricGateway implements BiometricGateway {
  FakeBiometricGateway({this.isAvailable = true, this.result = true});
  bool isAvailable;
  bool result;
  int calls = 0;
  @override
  Future<bool> get available async => isAvailable;
  @override
  Future<bool> authenticate(String reason) async {
    calls++;
    return isAvailable && result;
  }
}

/// App lock + locked-chats PIN, with attempt lockout.
/// State (hash, toggles, failures) persists in [SecureKv];
/// the unlocked/locked session state is memory-only.
class AppLockService {
  AppLockService({SecureKv? kv, BiometricGateway? biometrics})
    : _kv = kv ?? FlutterSecureKv(),
      biometrics = biometrics ?? LocalAuthGateway();

  final SecureKv _kv;
  final BiometricGateway biometrics;

  static const _hashKey = 'app_lock_pin_hash_v1';
  static const _enabledKey = 'app_lock_enabled_v1';
  static const _bioKey = 'app_lock_biometric_v1';
  static const _timeoutKey = 'app_lock_timeout_ms_v1';
  static const _failKey = 'app_lock_failures_v1';
  static const _lockedUntilKey = 'app_lock_locked_until_v1';

  bool _hasPin = false;
  bool enabled = false;
  bool biometricEnabled = false;

  /// Re-lock after this long in the background (0 = immediately).
  int timeoutMs = 0;
  bool get hasPin => _hasPin;

  /// Session state: true while the lock screen must show.
  bool locked = false;
  int? _backgroundedAt;

  Future<void> load() async {
    _hasPin = (await _kv.read(_hashKey)) != null;
    enabled = _hasPin && (await _kv.read(_enabledKey)) == '1';
    biometricEnabled = (await _kv.read(_bioKey)) == '1';
    timeoutMs = int.tryParse(await _kv.read(_timeoutKey) ?? '') ?? 0;
    locked = enabled;
  }

  Future<void> setPin(String pin) async {
    if (!PinHasher.isValidPin(pin)) {
      throw ArgumentError('PIN must be 4–6 digits.');
    }
    await _kv.write(_hashKey, await PinHasher.hash(pin));
    _hasPin = true;
    await _clearFailures();
  }

  Future<bool> verifyPin(String pin) async {
    final until = int.tryParse(await _kv.read(_lockedUntilKey) ?? '') ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now < until) return false;
    final ok = await PinHasher.verify(pin, await _kv.read(_hashKey));
    if (ok) {
      await _clearFailures();
    } else {
      final fails = (int.tryParse(await _kv.read(_failKey) ?? '') ?? 0) + 1;
      await _kv.write(_failKey, '$fails');
      // 5 free tries, then 30s doubling to a 15-minute cap.
      if (fails >= 5) {
        final over = fails - 5;
        final waitMs = over >= 5 ? 900000 : 30000 << over;
        await _kv.write(_lockedUntilKey, '${now + waitMs}');
      }
    }
    return ok;
  }

  /// Seconds until another PIN attempt is allowed (0 = now).
  Future<int> lockoutSecondsLeft() async {
    final until = int.tryParse(await _kv.read(_lockedUntilKey) ?? '') ?? 0;
    final left = until - DateTime.now().millisecondsSinceEpoch;
    return left <= 0 ? 0 : (left / 1000).ceil();
  }

  Future<void> _clearFailures() async {
    await _kv.write(_failKey, null);
    await _kv.write(_lockedUntilKey, null);
  }

  Future<void> setEnabled(bool value) async {
    if (value && !_hasPin) {
      throw StateError('Set a PIN first.');
    }
    enabled = value;
    await _kv.write(_enabledKey, value ? '1' : '0');
    if (!value) locked = false;
  }

  Future<void> setBiometricEnabled(bool value) async {
    biometricEnabled = value;
    await _kv.write(_bioKey, value ? '1' : '0');
  }

  Future<void> setTimeoutMs(int value) async {
    timeoutMs = value.clamp(0, 30 * 60 * 1000);
    await _kv.write(_timeoutKey, '$timeoutMs');
  }

  /// Remove the PIN entirely (caller verified it first). Locked
  /// chats keep their flag but the folder then asks for a new PIN.
  Future<void> removePin() async {
    await _kv.write(_hashKey, null);
    _hasPin = false;
    enabled = false;
    locked = false;
    await _kv.write(_enabledKey, '0');
    await _clearFailures();
  }

  Future<bool> unlockWithPin(String pin) async {
    if (!await verifyPin(pin)) return false;
    locked = false;
    return true;
  }

  Future<bool> unlockWithBiometrics() async {
    if (!biometricEnabled) return false;
    if (!await biometrics.available) return false;
    final ok = await biometrics.authenticate('Unlock X Group');
    if (ok) locked = false;
    return ok;
  }

  /// One-shot authentication for the locked-chats folder / a
  /// sensitive action, without touching the session lock state.
  Future<bool> authenticateOnce({String? pin}) async {
    if (pin != null) return verifyPin(pin);
    if (biometricEnabled && await biometrics.available) {
      return biometrics.authenticate('Confirm it is you');
    }
    return false;
  }

  void onBackgrounded() {
    _backgroundedAt = DateTime.now().millisecondsSinceEpoch;
  }

  /// True when returning to the foreground must re-lock.
  bool onResumed() {
    if (!enabled || locked) return locked;
    final at = _backgroundedAt;
    _backgroundedAt = null;
    if (at == null) return false;
    if (DateTime.now().millisecondsSinceEpoch - at >= timeoutMs) {
      locked = true;
    }
    return locked;
  }

  void lockNow() {
    if (enabled) locked = true;
  }
}

/// FLAG_SECURE on Android: hides content in recents/screenshots
/// while app lock is on or a view-once item is open. Best-effort;
/// other platforms ignore it.
abstract final class SecureWindow {
  static const _channel = MethodChannel('xgroup/secure_window');
  static Future<void> setSecure(bool secure) async {
    try {
      await _channel.invokeMethod<void>('setSecure', {'secure': secure});
    } catch (_) {}
  }
}
