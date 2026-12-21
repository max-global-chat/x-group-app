import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

/// Account recovery bundle crypto — byte-compatible with the PWA
/// envelope v4: random 32-byte bundle key AES-256-GCM-encrypts the
/// bundle; the key is wrapped under PBKDF2-HMAC-SHA256-600k keys
/// derived from the password and (when present) the recovery code.
/// Server stores ciphertext only and cannot read it. Secrets live
/// in memory only, never persisted or logged.
abstract final class RecoveryCrypto {
  static final _aes = AesGcm.with256bits();
  static final _random = Random.secure();
  static const iterations = 600000;
  static const _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

  static List<int> _rand(int n) =>
      List<int>.generate(n, (_) => _random.nextInt(256));

  /// 15 random bytes = 120 bits, Crockford base32 grouped.
  static String generateRecoveryCode() {
    final bytes = _rand(15);
    final out = StringBuffer();
    var acc = 0, bits = 0;
    for (final b in bytes) {
      acc = (acc << 8) | b;
      bits += 8;
      while (bits >= 5) {
        bits -= 5;
        out.write(_alphabet[(acc >> bits) & 31]);
      }
    }
    final raw = out.toString();
    return [
      for (var i = 0; i < raw.length; i += 4)
        raw.substring(i, i + 4 > raw.length ? raw.length : i + 4),
    ].join('-');
  }

  static String normalizeRecoveryCode(String code) {
    final norm = code.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
    return RegExp(r'^[0-9A-HJKMNP-TV-Z]{24}$').hasMatch(norm) ? norm : '';
  }

  static Future<SecretKey> _kek(String secret, List<int> salt, int iter) {
    final pbkdf2 = Pbkdf2(
      macAlgorithm: Hmac.sha256(),
      iterations: iter,
      bits: 256,
    );
    return pbkdf2.deriveKey(
      secretKey: SecretKey(utf8.encode(secret)),
      nonce: salt,
    );
  }

  static Future<Map<String, dynamic>> _wrap(
    List<int> bundleKey,
    String secret,
    String wrapName,
  ) async {
    final salt = _rand(16);
    final iv = _rand(12);
    final box = await _aes.encrypt(
      bundleKey,
      secretKey: await _kek(secret, salt, iterations),
      nonce: iv,
      aad: utf8.encode('x-group-recovery-wrap:v4:$wrapName'),
    );
    return {
      'kdf': {
        'name': 'PBKDF2',
        'hash': 'SHA-256',
        'iterations': iterations,
        'salt': base64Encode(salt),
      },
      'cipher': {'name': 'AES-GCM', 'iv': base64Encode(iv)},
      'ct': base64Encode([...box.cipherText, ...box.mac.bytes]),
    };
  }

  static Future<List<int>> _unwrap(
    Map wrap,
    String secret,
    String wrapName,
  ) async {
    final kdf = wrap['kdf'] as Map?;
    final cipher = wrap['cipher'] as Map?;
    final iter = (kdf?['iterations'] as num?)?.toInt() ?? 0;
    if (kdf?['name'] != 'PBKDF2' ||
        kdf?['hash'] != 'SHA-256' ||
        iter < 100000 ||
        iter > 2000000 ||
        cipher?['name'] != 'AES-GCM') {
      throw const FormatException('bad wrap');
    }
    final salt = base64Decode(kdf!['salt'] as String);
    final iv = base64Decode(cipher!['iv'] as String);
    final ct = base64Decode(wrap['ct'] as String);
    if (salt.length != 16 || iv.length != 12 || ct.length != 48) {
      throw const FormatException('bad wrap');
    }
    final key = await _aes.decrypt(
      SecretBox(
        ct.sublist(0, ct.length - 16),
        nonce: iv,
        mac: Mac(ct.sublist(ct.length - 16)),
      ),
      secretKey: await _kek(secret, salt, iter),
      aad: utf8.encode('x-group-recovery-wrap:v4:$wrapName'),
    );
    if (key.length != 32) throw const FormatException('bad wrap');
    return key;
  }

  /// Encrypt bundle plaintext. [existingKey]/[existingRecoveryWrap]
  /// reuse keeps the recovery wrap valid across re-encryption
  /// (PWA session-key rule); a fresh key only carries a recovery
  /// wrap when [recoveryCode] is supplied now.
  ///
  /// Google wrap: [googleSecret] is the server-released pepper
  /// bound to the verified Google subject (see docs/AUTH.md —
  /// server-assisted unwrap trade-off, stated to the user before
  /// Google sign-in, which enables it by default).
  /// [existingGoogleWrap] is preserved across re-encryption
  /// exactly like the recovery wrap, so auto-backup never
  /// silently drops it. Old clients ignore the extra wrap;
  /// password/recovery wraps are unchanged, so identity/E2EE
  /// behaviour does not change.
  ///
  /// [password] may be null for a Google-only account (no
  /// password set yet): the envelope then carries no password
  /// wrap, or preserves [existingPasswordWrap] when re-encrypting
  /// a bundle this device already opened (e.g. via Google), so a
  /// password wrap is never silently dropped either. At least
  /// one wrap (password / recovery / google) must result.
  static Future<
    ({
      String envelope,
      List<int> bundleKey,
      Map<String, dynamic>? passwordWrap,
      Map<String, dynamic>? recoveryWrap,
      Map<String, dynamic>? googleWrap,
    })
  >
  encryptEnvelope(
    String plainText, {
    String? password,
    String? recoveryCode,
    List<int>? existingKey,
    Map<String, dynamic>? existingPasswordWrap,
    Map<String, dynamic>? existingRecoveryWrap,
    String? googleSecret,
    Map<String, dynamic>? existingGoogleWrap,
  }) async {
    final bundleKey = existingKey ?? _rand(32);
    final normCode = recoveryCode == null
        ? ''
        : normalizeRecoveryCode(recoveryCode);
    Map<String, dynamic>? recoveryWrap;
    if (normCode.isNotEmpty) {
      recoveryWrap = await _wrap(bundleKey, normCode, 'recovery');
    } else if (existingKey != null) {
      recoveryWrap = existingRecoveryWrap;
    }
    Map<String, dynamic>? googleWrap;
    if (googleSecret != null && googleSecret.isNotEmpty) {
      googleWrap = await _wrap(bundleKey, googleSecret, 'google');
    } else if (existingKey != null) {
      googleWrap = existingGoogleWrap;
    }
    Map<String, dynamic>? passwordWrap;
    if (password != null && password.isNotEmpty) {
      passwordWrap = await _wrap(bundleKey, password, 'password');
    } else if (existingKey != null) {
      passwordWrap = existingPasswordWrap;
    }
    if (passwordWrap == null && recoveryWrap == null && googleWrap == null) {
      // An envelope nobody can open must never be produced.
      throw StateError(
        'Backup needs a password, recovery code, '
        'or Google backup to open it.',
      );
    }
    final iv = _rand(12);
    final box = await _aes.encrypt(
      utf8.encode(plainText),
      secretKey: SecretKey(bundleKey),
      nonce: iv,
      aad: utf8.encode('x-group-recovery-encrypted:v4'),
    );
    final env = {
      'v': 4,
      'kind': 'x-group-recovery-encrypted',
      'cipher': {'name': 'AES-GCM', 'iv': base64Encode(iv)},
      'wraps': {
        'password': passwordWrap,
        'recovery': recoveryWrap,
        'google': googleWrap,
      },
      'ct': base64Encode([...box.cipherText, ...box.mac.bytes]),
    };
    return (
      envelope: const JsonEncoder.withIndent('  ').convert(env),
      bundleKey: bundleKey,
      passwordWrap: passwordWrap,
      recoveryWrap: recoveryWrap,
      googleWrap: googleWrap,
    );
  }

  /// Decrypt with password ('password'), recovery code
  /// ('recovery') or the Google pepper secret ('google', when
  /// Google backup is on). Throws on wrong secret / tamper /
  /// absent wrap. Returns every wrap present so re-encryption
  /// can preserve them all.
  static Future<
    ({
      String plainText,
      List<int> bundleKey,
      Map<String, dynamic>? passwordWrap,
      Map<String, dynamic>? recoveryWrap,
      Map<String, dynamic>? googleWrap,
    })
  >
  decryptEnvelope(String text, String secret, String which) async {
    final env = jsonDecode(text);
    if (env is! Map ||
        env['kind'] != 'x-group-recovery-encrypted' ||
        env['v'] != 4) {
      throw const FormatException('bad envelope');
    }
    final wraps = env['wraps'] as Map?;
    final wrap = wraps?[which];
    if (wrap is! Map) throw const FormatException('bad envelope');
    final bundleKey = await _unwrap(
      wrap,
      which == 'recovery' ? normalizeRecoveryCode(secret) : secret,
      which,
    );
    final cipher = env['cipher'] as Map?;
    final iv = base64Decode(cipher?['iv'] as String? ?? '');
    final ct = base64Decode(env['ct'] as String? ?? '');
    if (iv.length != 12 || ct.length <= 16 || ct.length > 1200000) {
      throw const FormatException('bad envelope');
    }
    final plain = await _aes.decrypt(
      SecretBox(
        ct.sublist(0, ct.length - 16),
        nonce: iv,
        mac: Mac(ct.sublist(ct.length - 16)),
      ),
      secretKey: SecretKey(bundleKey),
      aad: utf8.encode('x-group-recovery-encrypted:v4'),
    );
    Map<String, dynamic>? wrapOf(String name) {
      final w = wraps?[name];
      return w is Map ? Map<String, dynamic>.from(w) : null;
    }

    return (
      plainText: utf8.decode(plain),
      bundleKey: bundleKey,
      passwordWrap: wrapOf('password'),
      recoveryWrap: wrapOf('recovery'),
      googleWrap: wrapOf('google'),
    );
  }
}

/// Username rules (PWA validateUsername; server authoritative).
abstract final class Usernames {
  static const reserved = {
    'admin',
    'xgroup',
    'support',
    'official',
    'system',
    'root',
    'help',
    'staff',
    'team',
    'security',
    'mod',
    'moderator',
    'everyone',
    'all',
    'here',
    'channel',
    'owner',
    'founder',
    'abuse',
    'spam',
    'billing',
    'legal',
    'privacy',
    'terms',
    'about',
    'login',
    'signup',
    'register',
    'settings',
    'profile',
    'home',
    'chat',
    'message',
    'messages',
    'user',
    'users',
    'guest',
    'anonymous',
    'unknown',
    'someone',
    'deleted',
    'api',
    'www',
    'mail',
    'email',
    'contact',
    'info',
    'news',
    'app',
    'whatsapp',
    'telegram',
    'instagram',
    'meta',
    'google',
    'apple',
  };

  static String normalize(String raw) =>
      raw.trim().replaceFirst(RegExp(r'^@+'), '').trim().toLowerCase();

  /// Returns error reason or null when valid.
  static String? validate(String raw) {
    final u = normalize(raw);
    if (u.isEmpty) return 'empty';
    if (u.length < 3) return 'too_short';
    if (u.length > 20) return 'too_long';
    if (!RegExp(r'^[a-z0-9._]+$').hasMatch(u)) return 'bad_chars';
    if (u.startsWith('.')) return 'dot_start';
    if (u.endsWith('.')) return 'dot_end';
    if (u.contains('..')) return 'dot_double';
    if (reserved.contains(u)) return 'reserved';
    return null;
  }
}
