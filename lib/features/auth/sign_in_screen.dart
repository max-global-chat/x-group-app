import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/account_service.dart';
import '../../data/api_client.dart';
import '../../data/auth/auth_models.dart';
import '../../data/auth/google_auth.dart';
import 'onboarding_screen.dart';

/// Auth phase 2: Google first, then username/email + password.
/// Account stays optional; no phone number is ever asked for.
/// Modes: signin | create | forgot (email code / recovery code) |
/// forgotUsername | verify (email OTP after signup).
class SignInScreen extends StatefulWidget {
  const SignInScreen({super.key, required this.state});
  final AppState state;

  @override
  State<SignInScreen> createState() => _SignInScreenState();
}

class _SignInScreenState extends State<SignInScreen> {
  final _identifier = TextEditingController(); // username or email
  final _username = TextEditingController();
  final _email = TextEditingController();
  final _password = TextEditingController();
  final _code = TextEditingController(); // recovery code or OTP
  bool _busy = false;
  bool _showPassword = false;
  String? _error;
  String? _info;
  String _mode = 'signin';
  bool _forgotByEmail = true;

  // Realtime availability (create mode).
  Timer? _debounce;
  bool? _usernameAvailable;
  String? _usernameReason;
  List<String> _suggestions = const [];

  // Lockout countdown (5 fails -> 10 min, server-enforced too).
  LockoutState _lockout = const LockoutState();
  Timer? _tick;
  final _resend = ResendCooldown();

  @override
  void initState() {
    super.initState();
    final known =
        widget.state.accountUsername ?? widget.state.effectiveUsername ?? '';
    _identifier.text = known;
    _username.text = known;
    _password.addListener(() => setState(() {}));
    unawaited(
      widget.state.loadLockout().then((lockout) {
        if (mounted) {
          setState(() => _lockout = lockout);
          if (_lockout.isLocked()) _startTick();
        }
      }),
    );
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _tick?.cancel();
    for (final c in [_identifier, _username, _email, _password, _code]) {
      c.dispose();
    }
    super.dispose();
  }

  void _startTick() {
    _tick?.cancel();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() {});
      if (!_lockout.isLocked() && _resend.canResend()) _tick?.cancel();
    });
  }

  void _onUsernameChanged(String value) {
    _debounce?.cancel();
    final u = Usernames.normalize(value);
    setState(() {
      _usernameAvailable = null;
      _usernameReason = Usernames.validate(u);
      _suggestions = _usernameReason == null
          ? const []
          : UsernameSuggestions.forName(u);
    });
    if (_usernameReason != null) return;
    _debounce = Timer(const Duration(milliseconds: 400), () async {
      try {
        final r = await widget.state.api.checkAvailability(username: u);
        if (!mounted || Usernames.normalize(_username.text) != u) return;
        setState(() {
          _usernameAvailable = r.usernameAvailable;
          _usernameReason = r.usernameReason;
          _suggestions = r.suggestions.isNotEmpty
              ? r.suggestions
              : (r.usernameAvailable == false
                    ? UsernameSuggestions.forName(u)
                    : const []);
        });
      } catch (_) {
        // Offline/old server: unknown is never shown as available.
        if (mounted) setState(() => _usernameAvailable = null);
      }
    });
  }

  Future<void> _google() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final outcome = await widget.state.signInWithGoogle(
        username: _username.text.trim().isEmpty ? null : _username.text.trim(),
      );
      if (!mounted) return;
      _snack(outcome);
      await _maybeOnboard();
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      if ('$e'.contains('Pick a username')) {
        setState(() {
          _mode = 'create';
          _info =
              'Almost there — pick a username, then tap '
              'Continue with Google again.';
        });
      } else {
        setState(() => _error = _friendly(e));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _friendly(Object e) {
    if (e is ApiException) return e.message;
    return '$e'
        .replaceFirst('Bad state: ', '')
        .replaceFirst('Invalid argument(s): ', '');
  }

  void _snack(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<void> _maybeOnboard() async {
    if (!mounted) return;
    if (await widget.state.onboardingDone) return;
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => OnboardingScreen(state: widget.state)),
    );
  }

  Future<void> _submit() async {
    // Lockout gates sign-in only — create/forgot/verify stay open.
    if (_busy || (_mode == 'signin' && _lockout.isLocked())) return;
    setState(() {
      _busy = true;
      _error = null;
      _info = null;
    });
    try {
      switch (_mode) {
        case 'create':
          await _create();
        case 'verify':
          await widget.state.api.verifyEmail(code: _code.text.trim());
          widget.state.emailVerified = true;
          if (!mounted) return;
          _snack('Email verified.');
          await _maybeOnboard();
          if (mounted) Navigator.of(context).pop(true);
        case 'forgot':
          await _forgot();
        case 'forgotUsername':
          await widget.state.api.forgotUsername(_email.text.trim());
          if (!mounted) return;
          setState(
            () => _info =
                'If an account uses that email, we have sent the '
                'username to it. ${ResendCooldown.spamNote}',
          );
        default:
          final outcome = await widget.state.signInIdentifier(
            _identifier.text.trim(),
            _password.text,
          );
          _lockout = const LockoutState();
          unawaited(widget.state.saveLockout(_lockout));
          if (!mounted) return;
          _snack(outcome);
          await _maybeOnboard();
          if (mounted) Navigator.of(context).pop(true);
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      // Lockout counts ONLY sign-in invalid-credentials (and a
      // server 'locked'), never network/other-mode failures.
      if (_mode == 'signin' && e.code == 'locked') {
        _lockout = LockoutState(
          failedAttempts: LockoutState.maxAttempts,
          lockedUntil: DateTime.now().add(
            Duration(seconds: e.retryAfterSec ?? 600),
          ),
        );
        unawaited(widget.state.saveLockout(_lockout));
        _startTick();
      } else if (_mode == 'signin' &&
          (e.code == 'invalid_credentials' || e.code == 'bad_credentials')) {
        _lockout = _lockout.recordFailure();
        unawaited(widget.state.saveLockout(_lockout));
        if (_lockout.isLocked()) _startTick();
      }
      setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = _friendly(e));
    } finally {
      _password.clear(); // never leave a password sitting in the field
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _create() async {
    final username = Usernames.normalize(_username.text);
    final reason = Usernames.validate(username);
    if (reason != null) {
      throw StateError(
        FriendlyAuthErrors.message(
          reason == 'reserved' ? 'bad_username' : 'bad_username',
        ),
      );
    }
    if (!EmailAddress.isValid(_email.text)) {
      throw StateError(FriendlyAuthErrors.message('bad_email'));
    }
    if (!Passwords.assess(_password.text, username: username).acceptable) {
      throw StateError(FriendlyAuthErrors.message('weak_password'));
    }
    final result = await widget.state.createAccountWithEmail(
      username,
      _email.text.trim(),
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
          '${result.recoveryCode}\n\nSave it somewhere safe. It is '
          'shown once. Email reset alone cannot open your '
          'encrypted backup — this code (or Google recovery, if '
          'you turn it on) can.',
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('I saved it'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (result.verificationSent) {
      _resend.markSent();
      _startTick();
      setState(() {
        _mode = 'verify';
        _info =
            'We emailed a 6-digit code to ${_email.text.trim()}. '
            '${ResendCooldown.spamNote}';
      });
    } else {
      _snack(
        'Account created. Email verification has not been sent '
        'yet — it starts once the server update is deployed.',
      );
      await _maybeOnboard();
      if (mounted) Navigator.of(context).pop(true);
    }
  }

  Future<void> _forgot() async {
    if (_forgotByEmail) {
      if (_code.text.trim().isEmpty) {
        // Step 1: request link + code (generic response).
        await widget.state.api.forgotPasswordEmail(
          _identifier.text.trim().isNotEmpty
              ? _identifier.text.trim()
              : _email.text.trim(),
        );
        _resend.markSent();
        _startTick();
        if (!mounted) return;
        setState(
          () => _info =
              'If that account exists, a reset link and 6-digit '
              'code are on their way (valid 15 minutes). '
              '${ResendCooldown.spamNote}\n\nEnter the code and a '
              'new password below. Note: email reset cannot by '
              'itself open your encrypted backup — use your '
              'recovery code for that.',
        );
        return;
      }
      // Step 2: code + new password. Identifier may be a
      // username (code was emailed to the account address) or
      // the email itself — server resolves either.
      final identifier = _identifier.text.trim().isNotEmpty
          ? _identifier.text.trim()
          : _email.text.trim();
      final result = await widget.state.api.resetPasswordEmail(
        email: EmailAddress.looksLikeEmail(identifier) ? identifier : null,
        identifier: identifier,
        code: _code.text.trim(),
        newPassword: _password.text,
        deviceId: widget.state.identity.deviceId,
        deviceLabel: 'This phone',
      );
      final outcome = await widget.state.applyEmailResetResult(
        result,
        _password.text,
      );
      if (!mounted) return;
      _snack(
        result.bundlePasswordStale
            ? 'Password reset. $outcome'
            : 'Password reset. You are signed in.',
      );
      await _maybeOnboard();
      if (mounted) Navigator.of(context).pop(true);
    } else {
      final outcome = await widget.state.forgotPassword(
        _identifier.text.trim(),
        _code.text.trim(),
        _password.text,
      );
      if (!mounted) return;
      _snack(outcome);
      Navigator.of(context).pop(true);
    }
  }

  Future<void> _resendCode() async {
    if (!_resend.canResend()) return;
    try {
      if (_mode == 'verify') {
        await widget.state.api.resendVerification(_email.text.trim());
      } else {
        await widget.state.api.forgotPasswordEmail(_identifier.text.trim());
      }
      _resend.markSent();
      _startTick();
      if (mounted) {
        setState(() => _info = 'Sent again. ${ResendCooldown.spamNote}');
      }
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  Widget _strengthMeter() {
    final a = Passwords.assess(_password.text, username: _username.text.trim());
    if (a.strength == PasswordStrength.empty) return const SizedBox.shrink();
    final color = switch (a.score) {
      0 || 1 => Colors.red,
      2 => Colors.orange,
      3 => Colors.lightGreen,
      _ => Colors.green,
    };
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LinearProgressIndicator(
            key: const Key('password-strength'),
            value: a.score / 4,
            color: color,
            minHeight: 6,
          ),
          const SizedBox(height: 4),
          Text(
            'Password strength: ${a.label}'
            '${a.hints.isEmpty ? '' : ' — ${a.hints.first}'}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }

  Widget _passwordField(String label) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      TextField(
        controller: _password,
        obscureText: !_showPassword,
        autofillHints: [
          _mode == 'signin'
              ? AutofillHints.password
              : AutofillHints.newPassword,
        ],
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          labelText: label,
          helperText: _mode == 'signin'
              ? null
              : 'Opens your encrypted backup. We cannot see it.',
          suffixIcon: IconButton(
            icon: Icon(_showPassword ? Icons.visibility_off : Icons.visibility),
            tooltip: _showPassword ? 'Hide password' : 'Show password',
            onPressed: () => setState(() => _showPassword = !_showPassword),
          ),
        ),
      ),
      if (_mode != 'signin') _strengthMeter(),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final locked = _mode == 'signin' && _lockout.isLocked();
    return Scaffold(
      appBar: AppBar(
        title: Text(switch (_mode) {
          'create' => 'Create account',
          'verify' => 'Verify email',
          'forgot' => 'Forgot password',
          'forgotUsername' => 'Forgot username',
          _ => 'Sign in',
        }),
      ),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Image.asset('assets/logo.png', height: 96),
          const SizedBox(height: 12),
          const Text(
            'No phone number needed. An account is optional — '
            'it restores your identity on a new phone.',
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 20),
          if (_mode == 'signin' || _mode == 'create') ...[
            FilledButton.icon(
              key: const Key('google-sign-in'),
              onPressed: _busy || !GoogleAuthConfig.configured ? null : _google,
              icon: const Icon(Icons.login),
              label: const Text('Continue with Google'),
            ),
            if (!GoogleAuthConfig.configured)
              const Padding(
                padding: EdgeInsets.only(top: 6),
                child: Text(
                  GoogleAuthConfig.setupMessage,
                  textAlign: TextAlign.center,
                ),
              ),
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 14),
              child: Row(
                children: [
                  Expanded(child: Divider()),
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: 10),
                    child: Text('or'),
                  ),
                  Expanded(child: Divider()),
                ],
              ),
            ),
          ],
          if (_mode == 'create') ...[
            TextField(
              controller: _username,
              autocorrect: false,
              autofillHints: const [AutofillHints.username],
              onChanged: _onUsernameChanged,
              decoration: InputDecoration(
                labelText: 'Username',
                prefixText: '@',
                suffixIcon: _usernameAvailable == null
                    ? null
                    : Icon(
                        _usernameAvailable! ? Icons.check_circle : Icons.cancel,
                        color: _usernameAvailable! ? Colors.green : Colors.red,
                      ),
                helperText: _usernameReason != null
                    ? '3–20 chars: letters, numbers, dots, underscores.'
                    : _usernameAvailable == true
                    ? 'Available'
                    : _usernameAvailable == false
                    ? 'Taken — try a suggestion:'
                    : 'Checking…',
              ),
            ),
            if (_suggestions.isNotEmpty)
              Wrap(
                spacing: 8,
                children: [
                  for (final s in _suggestions)
                    ActionChip(
                      label: Text('@$s'),
                      onPressed: () {
                        _username.text = s;
                        _onUsernameChanged(s);
                      },
                    ),
                ],
              ),
            const SizedBox(height: 12),
            TextField(
              controller: _email,
              keyboardType: TextInputType.emailAddress,
              autocorrect: false,
              autofillHints: const [AutofillHints.email],
              decoration: InputDecoration(
                labelText: 'Email',
                helperText:
                    'For verification and password reset. '
                    'Never shown to other users.',
                errorText:
                    _email.text.isNotEmpty && !EmailAddress.isValid(_email.text)
                    ? 'That email does not look right.'
                    : null,
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 12),
            _passwordField('Create password (8+ characters)'),
          ] else if (_mode == 'verify') ...[
            TextField(
              controller: _code,
              keyboardType: TextInputType.number,
              maxLength: 6,
              decoration: const InputDecoration(
                labelText: '6-digit code',
                helperText: 'From the email we just sent. Valid 15 minutes.',
              ),
            ),
          ] else if (_mode == 'forgotUsername') ...[
            TextField(
              controller: _email,
              keyboardType: TextInputType.emailAddress,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'Your email',
                helperText:
                    'If an account uses it, we email the username. '
                    'Same message either way, for privacy.',
              ),
            ),
          ] else ...[
            TextField(
              controller: _identifier,
              autocorrect: false,
              autofillHints: const [AutofillHints.username],
              decoration: const InputDecoration(labelText: 'Username or email'),
            ),
            const SizedBox(height: 12),
            if (_mode == 'forgot') ...[
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: true, label: Text('Email code')),
                  ButtonSegment(value: false, label: Text('Recovery code')),
                ],
                selected: {_forgotByEmail},
                onSelectionChanged: (s) =>
                    setState(() => _forgotByEmail = s.first),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _code,
                autocorrect: false,
                keyboardType: _forgotByEmail
                    ? TextInputType.number
                    : TextInputType.text,
                decoration: InputDecoration(
                  labelText: _forgotByEmail
                      ? '6-digit code (leave blank to request one)'
                      : 'Recovery code',
                  hintText: _forgotByEmail
                      ? '123456'
                      : 'XXXX-XXXX-XXXX-XXXX-XXXX-XXXX',
                ),
              ),
              const SizedBox(height: 12),
            ],
            _passwordField(
              _mode == 'forgot' ? 'New password (8+ characters)' : 'Password',
            ),
          ],
          if (_mode == 'signin')
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => setState(() {
                          _mode = 'forgotUsername';
                          _error = null;
                        }),
                  child: const Text('Forgot username'),
                ),
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => setState(() {
                          _mode = 'forgot';
                          _error = null;
                        }),
                  child: const Text('Forgot password'),
                ),
              ],
            ),
          if (widget.state.api.clockSkew?.needsWarning ?? false)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                widget.state.api.clockSkew!.warning,
                key: const Key('clock-skew-warning'),
              ),
            ),
          if (locked)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                'Too many tries. ${_lockout.countdownLabel()}',
                key: const Key('lockout-countdown'),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          if (_info != null) ...[const SizedBox(height: 12), Text(_info!)],
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
          if (_mode == 'verify' || (_mode == 'forgot' && _forgotByEmail))
            TextButton(
              onPressed: _resend.canResend() && !_busy ? _resendCode : null,
              child: Text(
                _resend.canResend()
                    ? 'Resend code'
                    : 'Resend code in ${_resend.remaining()}s',
              ),
            ),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: _busy || locked ? null : _submit,
            child: Text(
              _busy
                  ? 'Please wait…'
                  : switch (_mode) {
                      'create' => 'Create account',
                      'verify' => 'Verify',
                      'forgot' =>
                        _forgotByEmail && _code.text.trim().isEmpty
                            ? 'Email me a reset code'
                            : 'Reset password',
                      'forgotUsername' => 'Email my username',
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
                    _info = null;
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
                      _info = null;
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
