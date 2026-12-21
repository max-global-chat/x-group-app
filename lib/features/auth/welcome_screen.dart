import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import 'onboarding_screen.dart';
import 'sign_in_screen.dart';

/// First-open welcome/login. Google is primary and asks for
/// nothing else: display name + unique @username are taken
/// from the Google account automatically (editable later in
/// Settings) and the user lands straight in chats. Email and
/// account-free ID creation are secondary paths. Any pending
/// invite/deep link is handled by the root gate once
/// [onDone] fires, so it survives every path here.
class WelcomeScreen extends StatefulWidget {
  const WelcomeScreen({super.key, required this.state, required this.onDone});
  final AppState state;
  final VoidCallback onDone;

  @override
  State<WelcomeScreen> createState() => _WelcomeScreenState();
}

class _WelcomeScreenState extends State<WelcomeScreen> {
  bool _busy = false;
  String? _error;

  bool get _hindi => widget.state.effectiveLanguage == 'hi';

  Future<void> _google() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // Tap = agree copy below covers the mandatory-
      // discoverability disclaimer; record the ack.
      await widget.state.acknowledgeDiscoverabilityDisclaimer();
      final outcome = await widget.state.signInWithGoogle();
      await widget.state.markIdentitySetupDone();
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(outcome)));
      widget.onDone();
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = '$e'
              .replaceFirst('Bad state: ', '')
              .replaceFirst('Invalid argument(s): ', ''),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _email() async {
    final done = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => SignInScreen(state: widget.state),
      ),
    );
    if (done == true && mounted) {
      await widget.state.markIdentitySetupDone();
      if (mounted) widget.onDone();
    }
  }

  @override
  Widget build(BuildContext context) {
    final hindi = _hindi;
    return Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const SizedBox(height: 32),
            Image.asset('assets/logo.png', height: 110),
            const SizedBox(height: 20),
            Text(
              hindi ? 'X Group में स्वागत है' : 'Welcome to X Group',
              style: Theme.of(context).textTheme.headlineSmall,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 10),
            Text(
              hindi
                  ? 'फ़ोन नंबर नहीं चाहिए। Google से एक टैप में '
                        'साइन इन करें — नाम और @username अपने आप '
                        'बन जाएँगे, बाद में Settings में बदल सकते हैं।'
                  : 'No phone number. Sign in with Google in one '
                        'tap — your name and @username are set up '
                        'automatically and can be changed later in '
                        'Settings.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 28),
            FilledButton.icon(
              key: const Key('welcome-google'),
              onPressed: _busy || !widget.state.googleGateway.configured
                  ? null
                  : () => unawaited(_google()),
              icon: const Icon(Icons.login),
              label: Text(
                _busy
                    ? (hindi ? 'साइन इन हो रहा है…' : 'Signing in…')
                    : (hindi ? 'Google से जारी रखें' : 'Continue with Google'),
              ),
            ),
            const SizedBox(height: 10),
            Text(
              hindi
                  ? 'जारी रखने से आप सहमत हैं कि लोग आपका नाम '
                        'या @username खोजकर आपको हमेशा पा सकेंगे — '
                        'पूरी तरह छिपने का विकल्प नहीं है। Google '
                        'बैकअप चालू रहेगा ताकि ऐप दोबारा इंस्टॉल '
                        'करने पर आपकी ID वापस आ जाए।'
                  : 'By continuing you agree that people can '
                        'always find you by searching your name or '
                        '@username — there is no option to hide '
                        'completely. Google backup stays on so '
                        'reinstalling restores your ID.',
              key: const Key('welcome-disclaimer'),
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
            const SizedBox(height: 20),
            OutlinedButton.icon(
              key: const Key('welcome-email'),
              onPressed: _busy ? null : () => unawaited(_email()),
              icon: const Icon(Icons.email_outlined),
              label: Text(hindi ? 'ईमेल से जारी रखें' : 'Continue with email'),
            ),
            const SizedBox(height: 8),
            TextButton(
              key: const Key('welcome-create-id'),
              onPressed: _busy
                  ? null
                  : () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => SetupIdScreen(
                          state: widget.state,
                          onDone: () {
                            Navigator.of(context).pop();
                            widget.onDone();
                          },
                        ),
                      ),
                    ),
              child: Text(
                hindi
                    ? 'बिना अकाउंट ID बनाएँ'
                    : 'Create an ID without an account',
              ),
            ),
          ],
        ),
      ),
    );
  }
}
