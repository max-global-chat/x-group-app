import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/api_client.dart';

/// Optional account sign-in (recovery). The app works without an account;
/// signing in restores the same identity via the encrypted backup.
class SignInScreen extends StatefulWidget {
  const SignInScreen({super.key, required this.state});
  final AppState state;

  @override
  State<SignInScreen> createState() => _SignInScreenState();
}

class _SignInScreenState extends State<SignInScreen> {
  final _username = TextEditingController();
  final _password = TextEditingController();
  bool _busy = false;
  bool _showPassword = false;
  String? _error;
  String _mode = 'signin'; // signin|create|forgot
  final _code = TextEditingController();

  @override
  void initState() {
    super.initState();
    // Prefill once-known names; never ask again for what we know.
    _username.text =
        widget.state.accountUsername ?? widget.state.effectiveUsername ?? '';
  }

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      String outcome;
      if (_mode == 'create') {
        final code = await widget.state.createAccount(
          _username.text.trim(),
          _password.text,
        );
        _password.clear();
        if (!mounted) return;
        await showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (context) => AlertDialog(
            title: const Text('Your recovery code'),
            content: SelectableText(
              '$code\n\nSave it somewhere safe. It is shown once. '
              'Without your password AND this code, your backup '
              'cannot be opened.',
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('I saved it'),
              ),
            ],
          ),
        );
        outcome = 'Account created.';
      } else if (_mode == 'forgot') {
        outcome = await widget.state.forgotPassword(
          _username.text.trim(),
          _code.text.trim(),
          _password.text,
        );
        _password.clear();
        _code.clear();
      } else {
        outcome = await widget.state.signIn(
          _username.text.trim(),
          _password.text,
        );
        _password.clear();
      }
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(outcome)));
      Navigator.of(context).pop(true);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '$e'.replaceFirst('Bad state: ', ''));
    } finally {
      _password.clear(); // never leave a password sitting in the field
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(switch (_mode) {
          'create' => 'Create account',
          'forgot' => 'Forgot password',
          _ => 'Sign in',
        }),
      ),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Image.asset('assets/logo.png', height: 96),
          const SizedBox(height: 16),
          Text(switch (_mode) {
            'create' =>
              '${widget.state.strings.createSteps}\n\n'
                  '${widget.state.strings.passwordExplains}\n\n'
                  '${widget.state.strings.noOtp}',
            'forgot' => widget.state.strings.forgotGuidance,
            _ =>
              '${widget.state.strings.accountOptional}\n\n'
                  '${widget.state.strings.passwordExplains}\n\n'
                  '${widget.state.strings.noOtp}',
          }, textAlign: TextAlign.center),
          const SizedBox(height: 24),
          TextField(
            controller: _username,
            autocorrect: false,
            autofillHints: const [AutofillHints.username],
            decoration: const InputDecoration(
              labelText: 'Account username',
              helperText:
                  'The name you chose when creating the '
                  'account (not a phone number).',
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _password,
            obscureText: !_showPassword,
            autofillHints: const [AutofillHints.password],
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              labelText: _mode == 'forgot'
                  ? 'New password (8+ characters)'
                  : _mode == 'create'
                  ? 'Create password (8+ characters)'
                  : 'Password',
              helperText: _mode == 'signin'
                  ? null
                  : 'Opens your encrypted backup. We cannot see it.',
              suffixIcon: IconButton(
                icon: Icon(
                  _showPassword ? Icons.visibility_off : Icons.visibility,
                ),
                tooltip: _showPassword ? 'Hide password' : 'Show password',
                onPressed: () => setState(() => _showPassword = !_showPassword),
              ),
            ),
          ),
          if (_mode == 'forgot') ...[
            const SizedBox(height: 12),
            TextField(
              controller: _code,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'Recovery code',
                hintText: 'XXXX-XXXX-XXXX-XXXX-XXXX-XXXX',
              ),
            ),
          ],
          if (_mode == 'signin')
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: _busy
                    ? null
                    : () => setState(() {
                        _mode = 'forgot';
                        _error = null;
                      }),
                child: const Text('Forgot password'),
              ),
            ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
          const SizedBox(height: 20),
          FilledButton(
            onPressed: _busy ? null : _submit,
            child: Text(
              _busy
                  ? 'Please wait…'
                  : switch (_mode) {
                      'create' => 'Create account',
                      'forgot' => 'Reset password',
                      _ => 'Sign in',
                    },
            ),
          ),
          TextButton(
            onPressed: _busy
                ? null
                : () => setState(() {
                    _mode = _mode == 'create' ? 'signin' : 'create';
                    _error = null;
                  }),
            child: Text(
              _mode == 'create'
                  ? 'Already have an account? Sign in'
                  : 'New here? Create account',
            ),
          ),
          if (_mode != 'signin')
            TextButton(
              onPressed: _busy
                  ? null
                  : () => setState(() {
                      _mode = 'signin';
                      _error = null;
                    }),
              child: const Text('Back to sign in'),
            ),
          TextButton(
            onPressed: _busy ? null : () => Navigator.of(context).pop(false),
            child: const Text('Continue without account'),
          ),
        ],
      ),
    );
  }
}
