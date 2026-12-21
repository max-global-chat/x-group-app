import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/account_service.dart';
import '../../data/api_client.dart';
import '../../data/auth/auth_models.dart';
import '../../data/auth/google_auth.dart';
import '../../data/voice_help.dart';
import 'onboarding_screen.dart';
import 'voice_guidance.dart';

/// Voice-guide steps for account creation, in field order.
/// Recovery and verify follow creation; guidance moves to
/// them automatically when those screens appear. The
/// recovery *code itself* is never spoken.
const signInGuideSteps = <VoiceGuideStep>[
  VoiceGuideStep(
    id: 'username',
    titleEn: 'Choose a username',
    titleHi: 'यूज़रनेम चुनें',
    bodyEn:
        'Pick a unique username, 3 to 20 characters: small '
        'letters, numbers, dots or underscores. People will '
        'always be able to find you by searching this username '
        'or your name.',
    bodyHi:
        'एक अनोखा यूज़रनेम चुनें, 3 से 20 अक्षर: छोटे अक्षर, '
        'नंबर, बिंदु या अंडरस्कोर। लोग इस यूज़रनेम या आपके '
        'नाम को खोजकर आपको हमेशा पा सकेंगे।',
  ),
  VoiceGuideStep(
    id: 'email',
    titleEn: 'Your email',
    titleHi: 'आपका ईमेल',
    bodyEn:
        'Your email is only for verification and password '
        'reset. It is never shown to other users.',
    bodyHi:
        'आपका ईमेल सिर्फ सत्यापन और पासवर्ड रीसेट के लिए है। '
        'यह दूसरे उपयोगकर्ताओं को कभी नहीं दिखता।',
  ),
  VoiceGuideStep(
    id: 'password',
    titleEn: 'Create a password',
    titleHi: 'पासवर्ड बनाएँ',
    bodyEn:
        'Use at least 8 characters. This password opens your '
        'encrypted backup. We cannot see it, so keep it safe '
        'and never share it.',
    bodyHi:
        'कम से कम 8 अक्षर रखें। यह पासवर्ड आपका एन्क्रिप्टेड '
        'बैकअप खोलता है। हम इसे देख नहीं सकते, इसलिए इसे '
        'सुरक्षित रखें और किसी के साथ साझा न करें।',
  ),
  VoiceGuideStep(
    id: 'disclaimer',
    titleEn: 'Please understand first',
    titleHi: 'शुरू करने से पहले समझें',
    bodyEn: disclaimerEn,
    bodyHi: disclaimerHi,
  ),
  VoiceGuideStep(
    id: 'recovery',
    titleEn: 'Your recovery code',
    titleHi: 'आपका रिकवरी कोड',
    bodyEn:
        'After creating your account you will see a recovery '
        'code once. Save it somewhere safe and never share '
        'it. It opens your encrypted backup if you forget '
        'your password. We will never ask for it, and it is '
        'never read aloud.',
    bodyHi:
        'खाता बनाने के बाद आपको एक बार रिकवरी कोड दिखेगा। '
        'उसे सुरक्षित जगह पर रखें और किसी के साथ साझा न '
        'करें। पासवर्ड भूलने पर वही आपका एन्क्रिप्टेड बैकअप '
        'खोलता है। हम उसे कभी नहीं माँगेंगे, और वह कभी '
        'बोलकर नहीं सुनाया जाता।',
  ),
  VoiceGuideStep(
    id: 'verify',
    titleEn: 'Verify your email',
    titleHi: 'ईमेल सत्यापित करें',
    bodyEn:
        'We emailed a 6-digit code. Enter it here within 15 '
        'minutes. Check your Spam folder if it does not '
        'arrive, or tap Resend code after the wait.',
    bodyHi:
        'हमने ईमेल पर 6 अंकों का कोड भेजा है। उसे 15 मिनट '
        'के अंदर यहाँ लिखें। न आए तो स्पैम फ़ोल्डर देखें, या '
        'इंतज़ार के बाद कोड फिर भेजें दबाएँ।',
  ),
];

/// Auth phase 2: Google first, then username/email + password.
/// Account stays optional; no phone number is ever asked for.
/// Modes: signin | create | forgot (email code / recovery code) |
/// forgotUsername | verify (email OTP after signup) |
/// googleUsername (first Google sign-in: auto-generated username
/// prefilled, editable, disclaimer ack required).
class SignInScreen extends StatefulWidget {
  const SignInScreen({super.key, required this.state, this.tts});
  final AppState state;

  /// Injectable for tests; defaults to offline system TTS.
  final VoiceHelpTts? tts;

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

  /// Voice guidance for create mode (+ verify/recovery).
  /// Language is chosen before any create field is shown.
  late final VoiceGuideController _guide = VoiceGuideController(
    steps: signInGuideSteps,
    tts: widget.tts,
  );
  final _usernameFocus = FocusNode();
  final _emailFocus = FocusNode();
  final _passwordFocus = FocusNode();

  /// Disclaimer acknowledgement: required to create an
  /// account by form and to continue with Google (Google may
  /// create the account). Plain password sign-in is not gated.
  bool _disclaimerAck = false;

  String get _guideLanguage =>
      _guide.language ?? (widget.state.language == 'hi' ? 'hi' : 'en');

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
    _disclaimerAck = widget.state.discoverabilityDisclaimerAcked;
    _password.addListener(() => setState(() {}));
    // Guidance follows the field being filled (create mode).
    _usernameFocus.addListener(() => _guideField('username', _usernameFocus));
    _emailFocus.addListener(() => _guideField('email', _emailFocus));
    _passwordFocus.addListener(() => _guideField('password', _passwordFocus));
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
    _guide.dispose();
    _usernameFocus.dispose();
    _emailFocus.dispose();
    _passwordFocus.dispose();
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

  void _guideField(String stepId, FocusNode node) {
    if (!node.hasFocus || _mode != 'create' || _guide.language == null) {
      return;
    }
    unawaited(_guide.goTo(stepId));
  }

  Future<void> _chooseGuideLanguage(String language) async {
    try {
      await widget.state.setLanguage(language);
    } catch (_) {
      // Guidance language still applies on this screen even if
      // persisting the app language fails.
    }
    if (!mounted) return;
    // Rebuild so fields replace the language cards; the
    // controller alone only rebuilds the guidance panel.
    setState(() {});
    await _guide.chooseLanguage(language);
    if (mounted) setState(() {});
  }

  void _onDisclaimerAck(bool value) {
    setState(() => _disclaimerAck = value);
    if (_mode == 'create' && _guide.language != null) {
      unawaited(_guide.goTo('disclaimer'));
    }
  }

  void _onUsernameChanged(String value) {
    _debounce?.cancel();
    final u = Usernames.normalize(value);
    setState(() {
      _usernameAvailable = null;
      _usernameReason = Usernames.validate(u);
      // googleUsername keeps the auto-generated alternatives
      // visible even when the prefill itself is valid/free.
      _suggestions = _usernameReason == null
          ? (_mode == 'googleUsername' ? _suggestions : const [])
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
                    : (_mode == 'googleUsername' ? _suggestions : const []));
        });
      } catch (_) {
        // Offline/old server: unknown is never shown as available.
        if (mounted) setState(() => _usernameAvailable = null);
      }
    });
  }

  /// Continue with Google. Disclaimer acknowledgement is
  /// required first (Google may create the account, and the
  /// username is always discoverable). On first sign-in the
  /// server asks for a username: [GoogleUsernameNeeded] carries
  /// one auto-generated from the Google name/email, prefilled
  /// editable in googleUsername mode — confirming it does not
  /// re-open the account picker.
  Future<void> _google({bool confirmUsername = false}) async {
    if (_busy || !_disclaimerAck) return;
    final username = Usernames.normalize(_username.text);
    if (confirmUsername && Usernames.validate(username) != null) {
      setState(
        () => _error =
            'Usernames are 3–20 characters: small letters, '
            'numbers and underscores.',
      );
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final outcome = await widget.state.signInWithGoogle(
        username: confirmUsername
            ? username
            : (_mode == 'create' && username.isNotEmpty ? username : null),
      );
      await widget.state.acknowledgeDiscoverabilityDisclaimer();
      if (!mounted) return;
      _snack(outcome);
      await _maybeOnboard();
      if (mounted) Navigator.of(context).pop(true);
    } on GoogleUsernameNeeded catch (needed) {
      if (!mounted) return;
      setState(() {
        _mode = 'googleUsername';
        _username.text = needed.suggestedUsername;
        _suggestions = needed.suggestions;
        _usernameAvailable = null;
        _usernameReason = null;
        _info =
            'Almost there — we made this username from your '
            'Google name. Keep it or change it, then tap '
            'Continue.';
      });
      _onUsernameChanged(needed.suggestedUsername);
    } catch (e) {
      if (mounted) setState(() => _error = _friendly(e));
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
    if (_mode == 'create' && !_disclaimerAck) {
      setState(
        () => _error = _guideLanguage == 'hi'
            ? 'आगे बढ़ने के लिए कृपया समझकर सहमति दें।'
            : 'Please tick "I understand and agree" to continue.',
      );
      unawaited(_guide.goTo('disclaimer'));
      return;
    }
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
    // Speak the recovery guidance (never the code itself);
    // the same words are written in the dialog.
    unawaited(_guide.goTo('recovery'));
    final hindi = _guideLanguage == 'hi';
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(hindi ? 'आपका रिकवरी कोड' : 'Your recovery code'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(result.recoveryCode),
                const SizedBox(height: 12),
                Text(
                  hindi
                      ? 'इसे सुरक्षित जगह पर रखें। यह सिर्फ एक बार '
                            'दिखता है और कभी बोलकर नहीं सुनाया जाता। '
                            'सिर्फ ईमेल रीसेट से आपका एन्क्रिप्टेड '
                            'बैकअप नहीं खुलता — यह कोड (या Google '
                            'रिकवरी, अगर चालू करें) खोल सकता है। '
                            'किसी के साथ साझा न करें।'
                      : 'Save it somewhere safe. It is shown once '
                            'and is never read aloud. Email reset '
                            'alone cannot open your encrypted '
                            'backup — this code (or Google '
                            'recovery, if you turn it on) can. '
                            'Never share it.',
                ),
                if (_guide.voiceUnavailable) ...[
                  const SizedBox(height: 8),
                  Text(
                    hindi
                        ? 'इस फ़ोन पर हिंदी आवाज़ उपलब्ध नहीं है — '
                              'ऊपर लिखा पढ़ सकते हैं।'
                        : 'No English voice on this phone — '
                              'you can read the text above.',
                    key: const Key('signin-voice-unavailable'),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton.icon(
              key: const Key('signin-recovery-replay'),
              onPressed: () => unawaited(_guide.replay()),
              icon: const Icon(Icons.replay),
              label: Text(hindi ? 'फिर सुनें' : 'Replay'),
            ),
            TextButton.icon(
              key: const Key('signin-recovery-mute'),
              onPressed: () async {
                await _guide.toggleMute();
                setDialogState(() {});
              },
              icon: Icon(
                _guide.muted
                    ? Icons.volume_up_outlined
                    : Icons.volume_off_outlined,
              ),
              label: Text(
                _guide.muted
                    ? (hindi ? 'आवाज़ चालू करें' : 'Unmute')
                    : (hindi ? 'आवाज़ बंद करें' : 'Mute'),
              ),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context),
              child: Text(hindi ? 'मैंने सहेज लिया' : 'I saved it'),
            ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (result.verificationSent) {
      _resend.markSent();
      _startTick();
      unawaited(_guide.goTo('verify'));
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
        key: const Key('signin-password'),
        controller: _password,
        focusNode: _passwordFocus,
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
    // Create mode is language-first: no fields, no Google,
    // until Hindi/English is chosen.
    final createNeedsLanguage = _mode == 'create' && _guide.language == null;
    return Scaffold(
      // Guidance stays pinned at the bottom: step text and
      // Replay/Mute/Skip are always visible while filling
      // fields, never scrolled away.
      bottomNavigationBar:
          (_mode == 'create' || _mode == 'verify') && _guide.language != null
          ? SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                child: VoiceGuidancePanel(
                  controller: _guide,
                  keyPrefix: 'signin',
                ),
              ),
            )
          : null,
      appBar: AppBar(
        title: Text(switch (_mode) {
          'create' => 'Create account',
          'googleUsername' => 'Choose your username',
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
          if (createNeedsLanguage) ...[
            VoiceLanguageCards(
              keyPrefix: 'signin',
              onChoose: (language) => unawaited(_chooseGuideLanguage(language)),
            ),
            const SizedBox(height: 16),
          ],
          if ((_mode == 'signin' || _mode == 'create') &&
              !createNeedsLanguage) ...[
            FilledButton.icon(
              key: const Key('google-sign-in'),
              onPressed:
                  _busy ||
                      !_disclaimerAck ||
                      !widget.state.googleGateway.configured
                  ? null
                  : () => _google(),
              icon: const Icon(Icons.login),
              label: const Text('Continue with Google'),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                _guideLanguage == 'hi'
                    ? GoogleAuthConfig.backupTradeoffShortHi
                    : GoogleAuthConfig.backupTradeoffShortEn,
                key: const Key('google-backup-tradeoff'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            if (_mode == 'signin') ...[
              const SizedBox(height: 12),
              DisclaimerAck(
                compact: true,
                language: _guideLanguage,
                value: _disclaimerAck,
                onChanged: _onDisclaimerAck,
                checkboxKey: const Key('signin-disclaimer-ack'),
                helperText: _guideLanguage == 'hi'
                    ? 'सिर्फ Google के लिए ज़रूरी है।'
                    : 'Needed for Google only.',
              ),
            ],
            if (!widget.state.googleGateway.configured)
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
          if (_mode == 'create' && !createNeedsLanguage) ...[
            TextField(
              key: const Key('signin-username'),
              controller: _username,
              focusNode: _usernameFocus,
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
              key: const Key('signin-email'),
              controller: _email,
              focusNode: _emailFocus,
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
            const SizedBox(height: 16),
            DisclaimerAck(
              language: _guideLanguage,
              value: _disclaimerAck,
              onChanged: _onDisclaimerAck,
              checkboxKey: const Key('signin-disclaimer-ack'),
            ),
          ] else if (createNeedsLanguage) ...[
            // Language cards above are the whole form until a
            // language is chosen; mode toggles below stay.
          ] else if (_mode == 'googleUsername') ...[
            TextField(
              key: const Key('google-username'),
              controller: _username,
              focusNode: _usernameFocus,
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
                    ? '3–20 chars: letters, numbers, underscores.'
                    : _usernameAvailable == true
                    ? 'Available — people can always find you by '
                          'searching this username or your name.'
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
            Text(
              _guideLanguage == 'hi'
                  ? GoogleAuthConfig.backupTradeoffHi
                  : GoogleAuthConfig.backupTradeoffEn,
              key: const Key('google-backup-tradeoff'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 16),
            DisclaimerAck(
              language: _guideLanguage,
              value: _disclaimerAck,
              onChanged: _onDisclaimerAck,
              checkboxKey: const Key('signin-disclaimer-ack'),
            ),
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
          if (!createNeedsLanguage)
            FilledButton(
              key: const Key('auth-submit'),
              onPressed:
                  _busy ||
                      locked ||
                      ((_mode == 'create' || _mode == 'googleUsername') &&
                          !_disclaimerAck)
                  ? null
                  : _mode == 'googleUsername'
                  ? () => _google(confirmUsername: true)
                  : _submit,
              child: Text(
                _busy
                    ? 'Please wait…'
                    : switch (_mode) {
                        'create' => 'Create account',
                        'googleUsername' => 'Continue',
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
          if (_mode != 'googleUsername')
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
