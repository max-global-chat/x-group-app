import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

import '../account_service.dart';

/// Google sign-in (primary auth path, phase 2).
///
/// The owner's Web OAuth client ID is compiled in as the
/// default (public value, docs/GOOGLE-LOGIN.md); override with
///   --dart-define=GOOGLE_WEB_CLIENT_ID=xxxx.apps.googleusercontent.com
///   --dart-define=GOOGLE_ANDROID_CLIENT_ID=yyyy.apps.googleusercontent.com
/// The web client ID is passed to the plugin as `serverClientId`
/// so the ID token's audience is the web client; the server
/// verifies it against Google's JWKS and its own configured
/// audience list (private config.php). No client secret ever
/// ships in the app. Android additionally needs an Android
/// OAuth client (package + signing SHA-1) in Google Cloud or
/// the picker fails; username/email remains fully usable.
///
/// The platform picker (google_sign_in 7.x, one-tap Credential
/// Manager account picker on Android) lives in
/// google_sign_in_gateway.dart behind [GoogleSignInGateway];
/// PKCE/state/nonce helpers here are the web/PWA flow and are
/// unit-tested.
abstract final class GoogleAuthConfig {
  /// Public Web OAuth client ID (Firebase project x-group-c57f3,
  /// Google provider enabled 21 Dec 2026). Client IDs are not
  /// secret — they ship in every APK — so the real ID is the
  /// default and plain CI builds get working Google sign-in;
  /// --dart-define=GOOGLE_WEB_CLIENT_ID=... still overrides.
  static const defaultWebClientId =
      '417257532249-gclrke1hh09vntrsde744j05q13293ee.apps.googleusercontent.com';
  static const webClientId = String.fromEnvironment(
    'GOOGLE_WEB_CLIENT_ID',
    defaultValue: defaultWebClientId,
  );
  static const androidClientId = String.fromEnvironment(
    'GOOGLE_ANDROID_CLIENT_ID',
  );
  static bool get configured => webClientId.isNotEmpty;
  static const setupMessage =
      'Google sign-in is being set up. '
      'Use username/email below for now.';

  /// Shown wherever Google sign-in is offered: Google sign-in
  /// turns Google backup (google-wrap) ON by default so deleting
  /// / reinstalling the app still restores the identity, and the
  /// trade-off is stated before the user taps, never after.
  static const backupTradeoffEn =
      'Signing in with Google also turns on Google backup by '
      'default: if you delete and reinstall the app, signing in '
      'with Google restores your identity and chats list. '
      'Trade-off: our server holds a helper secret that, '
      'together with Google sign-in, unwraps the encrypted '
      'backup — so the server operator could technically open '
      'it, unlike password/recovery-code only, where we '
      'cannot. You can turn Google backup off later in '
      'Account settings.';

  /// Compact form for the sign-in screen (full text above is
  /// shown in the username step and Account settings).
  static const backupTradeoffShortEn =
      'Google backup turns on by default with Google sign-in, '
      'so a reinstall restores your identity. Trade-off: our '
      'server holds a helper secret that, with Google sign-in, '
      'can unwrap your backup — the server operator could '
      'technically open it. Turn it off anytime in Account '
      'settings.';
  static const backupTradeoffShortHi =
      'Google साइन इन से Google बैकअप अपने आप चालू होता है, '
      'ताकि दोबारा लगाने पर पहचान वापस आए। समझौता: सर्वर पर '
      'रहा सहायक सीक्रेट Google साइन इन के साथ बैकअप खोल '
      'सकता है — सर्वर चलाने वाला तकनीकी रूप से उसे खोल '
      'सकता है। Account settings से कभी भी बंद करें।';
  static const backupTradeoffHi =
      'Google से साइन इन करने पर Google बैकअप अपने आप चालू हो '
      'जाता है: ऐप हटाकर दोबारा लगाने पर Google साइन इन से '
      'आपकी पहचान और चैट सूची वापस आ जाएगी। समझौता यह है: '
      'हमारे सर्वर पर एक सहायक सीक्रेट रहता है जो Google साइन '
      'इन के साथ मिलकर एन्क्रिप्टेड बैकअप खोलता है — यानी '
      'सर्वर चलाने वाला तकनीकी रूप से उसे खोल सकता है, जबकि '
      'सिर्फ पासवर्ड/रिकवरी कोड में हम नहीं खोल सकते। बाद में '
      'Account settings से Google बैकअप बंद कर सकते हैं।';
}

class GoogleIdentity {
  const GoogleIdentity({
    required this.idToken,
    this.email,
    this.displayName,
    this.photoUrl,
  });

  /// Sent once to the server for JWKS verification; never stored.
  final String idToken;
  final String? email;
  final String? displayName;
  final String? photoUrl;
}

abstract interface class GoogleSignInGateway {
  bool get configured;
  Future<GoogleIdentity> signIn();
}

/// Fallback when no web client ID was compiled in: fails
/// friendly, never fakes a sign-in.
class UnconfiguredGoogleGateway implements GoogleSignInGateway {
  const UnconfiguredGoogleGateway();
  @override
  bool get configured => false;
  @override
  Future<GoogleIdentity> signIn() async =>
      throw StateError(GoogleAuthConfig.setupMessage);
}

/// Thrown by AppState.signInWithGoogle when the server says this
/// Google account has no X Group username yet. Carries an
/// auto-generated, availability-checked [suggestedUsername] to
/// prefill (editable) plus numeric-suffix [suggestions]. The
/// pending Google identity stays in AppState memory only, so
/// confirming the username does not re-open the account picker.
class GoogleUsernameNeeded implements Exception {
  const GoogleUsernameNeeded({
    required this.suggestedUsername,
    required this.suggestions,
    this.displayName,
    this.email,
  });
  final String suggestedUsername;
  final List<String> suggestions;
  final String? displayName;
  final String? email;
  @override
  String toString() => 'Pick a username to finish creating your account.';
}

/// Auto-username from a Google profile: display name first, then
/// the email local part. Sanitized to 3–20 chars of [a-z0-9_]
/// (no dots in generated names), never reserved. Uniqueness is
/// by numeric suffix: base, base1, base2, …
abstract final class GoogleUsernameGenerator {
  static const _diacritics = {
    'à': 'a',
    'á': 'a',
    'â': 'a',
    'ã': 'a',
    'ä': 'a',
    'å': 'a',
    'æ': 'ae',
    'ç': 'c',
    'è': 'e',
    'é': 'e',
    'ê': 'e',
    'ë': 'e',
    'ì': 'i',
    'í': 'i',
    'î': 'i',
    'ï': 'i',
    'ñ': 'n',
    'ò': 'o',
    'ó': 'o',
    'ô': 'o',
    'õ': 'o',
    'ö': 'o',
    'ø': 'o',
    'œ': 'oe',
    'ù': 'u',
    'ú': 'u',
    'û': 'u',
    'ü': 'u',
    'ý': 'y',
    'ÿ': 'y',
    'ß': 'ss',
    'š': 's',
    'ž': 'z',
    'č': 'c',
    'ğ': 'g',
    'ı': 'i',
    'ş': 's',
    'ł': 'l',
    'đ': 'd',
    'þ': 'th',
  };

  /// Lowercase, fold common Latin diacritics, map every other
  /// character to `_`, collapse/trim `_`, cap at 20. May return
  /// fewer than 3 chars (or empty) for unusable input — callers
  /// fall through to the next source; [base] guarantees validity.
  static String sanitize(String raw) {
    final out = StringBuffer();
    for (final ch in raw.trim().toLowerCase().split('')) {
      final folded = _diacritics[ch] ?? ch;
      for (final c in folded.split('')) {
        out.write(RegExp(r'[a-z0-9]').hasMatch(c) ? c : '_');
      }
    }
    var s = out.toString().replaceAll(RegExp(r'_+'), '_');
    s = s.replaceAll(RegExp(r'^_+|_+$'), '');
    if (s.length > 20) s = s.substring(0, 20).replaceAll(RegExp(r'_+$'), '');
    return s;
  }

  /// A valid, non-reserved base username for this Google profile.
  static String base({String? displayName, String? email}) {
    final sources = [?displayName, ?email?.split('@').first];
    for (final source in sources) {
      final s = sanitize(source);
      if (s.length >= 3 && Usernames.validate(s) == null) return s;
    }
    // Short / reserved / unusable (e.g. "Al", "Admin", emoji-only
    // name with a numeric email): keep what we have and pad with
    // a neutral suffix until valid.
    var seed = '';
    for (final source in sources) {
      final s = sanitize(source);
      if (s.isNotEmpty) {
        seed = s;
        break;
      }
    }
    if (seed.isEmpty) seed = 'xgroup';
    for (final suffix in ['_xg', '_chat', '_user', '1']) {
      final room = 20 - suffix.length;
      final stem = seed.length > room ? seed.substring(0, room) : seed;
      final candidate = '${stem.replaceAll(RegExp(r'_+$'), '')}$suffix';
      if (Usernames.validate(candidate) == null) return candidate;
    }
    return 'xgroup_user';
  }

  /// base, base1, base2, … — each 3–20 chars of [a-z0-9_], valid
  /// and non-reserved, base truncated so the suffix always fits.
  static List<String> candidates({
    String? displayName,
    String? email,
    int count = 12,
  }) {
    final b = base(displayName: displayName, email: email);
    final out = <String>[b];
    for (var n = 1; out.length < count; n++) {
      final suffix = '$n';
      final room = 20 - suffix.length;
      final stem = (b.length > room ? b.substring(0, room) : b).replaceAll(
        RegExp(r'_+$'),
        '',
      );
      final candidate = '$stem$suffix';
      if (Usernames.validate(candidate) == null && !out.contains(candidate)) {
        out.add(candidate);
      }
    }
    return out;
  }

  /// First [count] candidates the server does not report taken.
  /// [isAvailable] returns true/false, or null when unknown
  /// (offline / old server): unknown candidates are kept in
  /// order after confirmed-available ones, never claimed free —
  /// the server re-checks on submit either way.
  static Future<List<String>> uniqueSuggestions({
    String? displayName,
    String? email,
    required Future<bool?> Function(String username) isAvailable,
    int count = 4,
  }) async {
    final available = <String>[];
    final unknown = <String>[];
    for (final candidate in candidates(
      displayName: displayName,
      email: email,
      count: 20,
    )) {
      if (available.length >= count) break;
      bool? ok;
      try {
        ok = await isAvailable(candidate);
      } catch (_) {
        ok = null;
      }
      if (ok == true) {
        available.add(candidate);
      } else if (ok == null) {
        unknown.add(candidate);
        // Availability service unreachable: stop probing, the
        // plain candidate order is the honest fallback.
        if (unknown.length >= count) break;
      }
    }
    return [...available, ...unknown].take(count).toList();
  }
}

abstract final class OAuthPkce {
  static final _random = Random.secure();

  static String _b64url(List<int> bytes) =>
      base64UrlEncode(bytes).replaceAll('=', '');

  static String randomToken([int bytes = 32]) =>
      _b64url(List<int>.generate(bytes, (_) => _random.nextInt(256)));

  /// RFC 7636 verifier: 43–128 chars, unreserved set.
  static String codeVerifier() => randomToken(48);

  static Future<String> codeChallenge(String verifier) async {
    final hash = await Sha256().hash(utf8.encode(verifier));
    return _b64url(hash.bytes);
  }

  /// Authorization URL (web/PWA). Scopes are identity-only:
  /// openid email profile — no Drive/Gmail/contacts access.
  static Uri authorizationUrl({
    required String clientId,
    required String redirectUri,
    required String state,
    required String nonce,
    required String challenge,
  }) => Uri.https('accounts.google.com', '/o/oauth2/v2/auth', {
    'client_id': clientId,
    'redirect_uri': redirectUri,
    'response_type': 'code',
    'scope': 'openid email profile',
    'state': state,
    'nonce': nonce,
    'code_challenge': challenge,
    'code_challenge_method': 'S256',
    'prompt': 'select_account',
  });
}
