import 'package:google_sign_in/google_sign_in.dart'
    hide GoogleIdentity; // ours is in google_auth.dart

import 'google_auth.dart';

/// Real Google picker via google_sign_in 7.x: on Android this is
/// the one-tap Credential Manager account picker; the user picks
/// an account and we get an ID token whose audience is the WEB
/// client ID (passed as `serverClientId`), which the server
/// verifies against Google's JWKS. Identity scopes only — no
/// Drive/Gmail/contacts authorization is ever requested.
///
/// Without a compiled-in GOOGLE_WEB_CLIENT_ID this behaves
/// exactly like [UnconfiguredGoogleGateway]: friendly setup
/// message, never a fake sign-in.
class PluginGoogleGateway implements GoogleSignInGateway {
  PluginGoogleGateway({GoogleSignIn? signIn})
    : _signIn = signIn ?? GoogleSignIn.instance;

  final GoogleSignIn _signIn;
  Future<void>? _initializing;

  @override
  bool get configured => GoogleAuthConfig.configured;

  Future<void> _ensureInitialized() {
    // initialize() must be called exactly once per instance.
    return _initializing ??= _signIn.initialize(
      serverClientId: GoogleAuthConfig.webClientId,
    );
  }

  @override
  Future<GoogleIdentity> signIn() async {
    if (!configured) {
      throw StateError(GoogleAuthConfig.setupMessage);
    }
    try {
      await _ensureInitialized();
      final account = await _signIn.authenticate();
      final idToken = account.authentication.idToken;
      if (idToken == null || idToken.isEmpty) {
        throw StateError(
          'Google did not return a sign-in token. '
          'Try again, or use username/email below.',
        );
      }
      return GoogleIdentity(
        idToken: idToken,
        email: account.email,
        displayName: account.displayName,
        photoUrl: account.photoUrl,
      );
    } on GoogleSignInException catch (e) {
      throw StateError(switch (e.code) {
        GoogleSignInExceptionCode.canceled ||
        GoogleSignInExceptionCode.interrupted =>
          'Google sign-in was cancelled.',
        GoogleSignInExceptionCode.clientConfigurationError ||
        GoogleSignInExceptionCode.providerConfigurationError =>
          GoogleAuthConfig.setupMessage,
        _ =>
          'Google sign-in could not be completed. '
              'Try again, or use username/email below.',
      });
    }
  }
}
