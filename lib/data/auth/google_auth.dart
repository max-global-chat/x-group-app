import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

/// Google sign-in (primary auth path, phase 2).
///
/// Configuration is a PLACEHOLDER until the owner creates the
/// Google Cloud OAuth clients (docs/AUTH.md): pass at build time
///   --dart-define=GOOGLE_WEB_CLIENT_ID=xxxx.apps.googleusercontent.com
///   --dart-define=GOOGLE_ANDROID_CLIENT_ID=yyyy.apps.googleusercontent.com
/// No client secret ever ships in the app; the server verifies the
/// ID token against Google's JWKS and its own configured audience
/// list (private config.php). Until configured, the button explains
/// setup is pending and username/email remains fully usable.
///
/// The platform picker itself is behind [GoogleSignInGateway] so a
/// native plugin (google_sign_in / Credential Manager) can be wired
/// without touching callers; PKCE/state/nonce helpers here are the
/// web/PWA flow and are unit-tested.
abstract final class GoogleAuthConfig {
  static const webClientId = String.fromEnvironment('GOOGLE_WEB_CLIENT_ID');
  static const androidClientId = String.fromEnvironment(
    'GOOGLE_ANDROID_CLIENT_ID',
  );
  static bool get configured => webClientId.isNotEmpty;
  static const setupMessage =
      'Google sign-in is being set up. '
      'Use username/email below for now.';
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

/// Default until the owner supplies client IDs + the platform
/// plugin is added: fails friendly, never fakes a sign-in.
class UnconfiguredGoogleGateway implements GoogleSignInGateway {
  const UnconfiguredGoogleGateway();
  @override
  bool get configured => false;
  @override
  Future<GoogleIdentity> signIn() async =>
      throw StateError(GoogleAuthConfig.setupMessage);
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
