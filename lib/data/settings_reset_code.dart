import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

import 'privacy/app_lock_service.dart';

/// A user-chosen 4-digit code that resets *settings only*.
///
/// It is deliberately separate from the account recovery code,
/// account password and app-lock PIN: entering it can never
/// delete or replace identity, chats, groups, account or E2EE
/// keys. Verification uses a salted PBKDF2 hash (PinHasher).
/// Because the user must also be able to view the code later,
/// a second copy is AES-256-GCM encrypted with a random key;
/// hash, ciphertext and key all live only in the platform
/// keystore (SecureKv), never SQLite/logs/server. Viewing is
/// gated by the caller (biometric / app PIN / account password).
class SettingsResetCodeService {
  SettingsResetCodeService({SecureKv? kv, DateTime Function()? now})
    : _kv = kv ?? FlutterSecureKv(),
      _now = now ?? DateTime.now;

  final SecureKv _kv;
  final DateTime Function() _now;

  static const _hashKey = 'settings_reset_code_hash_v1';
  static const _cipherKey = 'settings_reset_code_cipher_v1';
  static const _keyKey = 'settings_reset_code_key_v1';
  static const _failKey = 'settings_reset_code_failures_v1';
  static const _lockedUntilKey = 'settings_reset_code_locked_until_v1';

  static bool isValidCode(String code) => RegExp(r'^\d{4}$').hasMatch(code);

  Future<bool> get isSet async => (await _kv.read(_hashKey)) != null;

  Future<void> setCode(String code) async {
    if (!isValidCode(code)) {
      throw ArgumentError('Settings reset code must be exactly 4 digits.');
    }
    final key = List<int>.generate(32, (_) => Random.secure().nextInt(256));
    final box = await AesGcm.with256bits().encrypt(
      utf8.encode(code),
      secretKey: SecretKey(key),
    );
    await _kv.write(_hashKey, await PinHasher.hash(code));
    await _kv.write(_keyKey, base64Encode(key));
    await _kv.write(
      _cipherKey,
      jsonEncode({
        'nonce': base64Encode(box.nonce),
        'cipher': base64Encode(box.cipherText),
        'mac': base64Encode(box.mac.bytes),
      }),
    );
    await _clearFailures();
  }

  /// Decrypt for display. Caller MUST have confirmed biometric,
  /// app-lock PIN or account password first. Returns null if
  /// unset/corrupt; never logs the code.
  Future<String?> viewCode() async {
    final rawKey = await _kv.read(_keyKey);
    final rawCipher = await _kv.read(_cipherKey);
    if (rawKey == null || rawCipher == null) return null;
    try {
      final j = jsonDecode(rawCipher) as Map<String, dynamic>;
      final clear = await AesGcm.with256bits().decrypt(
        SecretBox(
          base64Decode(j['cipher'] as String),
          nonce: base64Decode(j['nonce'] as String),
          mac: Mac(base64Decode(j['mac'] as String)),
        ),
        secretKey: SecretKey(base64Decode(rawKey)),
      );
      final code = utf8.decode(clear);
      return isValidCode(code) ? code : null;
    } catch (_) {
      return null;
    }
  }

  Future<int> lockoutSecondsLeft() async {
    final until = int.tryParse(await _kv.read(_lockedUntilKey) ?? '') ?? 0;
    final left = until - _now().millisecondsSinceEpoch;
    return left <= 0 ? 0 : (left / 1000).ceil();
  }

  /// Rate-limited verification: 5 free tries, then 30s doubling
  /// to a 15-minute cap (persisted across restarts).
  Future<bool> verify(String code) async {
    if (!isValidCode(code)) return false;
    if (await lockoutSecondsLeft() > 0) return false;
    final ok = await PinHasher.verify(code, await _kv.read(_hashKey));
    if (ok) {
      await _clearFailures();
      return true;
    }
    final fails = (int.tryParse(await _kv.read(_failKey) ?? '') ?? 0) + 1;
    await _kv.write(_failKey, '$fails');
    if (fails >= 5) {
      final over = fails - 5;
      final waitMs = over >= 5 ? 900000 : 30000 << over;
      await _kv.write(
        _lockedUntilKey,
        '${_now().millisecondsSinceEpoch + waitMs}',
      );
    }
    return false;
  }

  Future<void> _clearFailures() async {
    await _kv.write(_failKey, null);
    await _kv.write(_lockedUntilKey, null);
  }
}
