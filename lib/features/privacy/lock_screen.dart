import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/privacy/app_lock_service.dart';

/// Full-screen app lock: PIN pad, biometric button when enrolled
/// + enabled. Shown over everything (including a restored chat)
/// until unlocked; content behind it is not built.
class LockScreen extends StatefulWidget {
  const LockScreen({super.key, required this.state, required this.onUnlocked});
  final AppState state;
  final VoidCallback onUnlocked;

  @override
  State<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends State<LockScreen> {
  String _pin = '';
  String? _error;
  bool _busy = false;
  bool _bioAvailable = false;

  @override
  void initState() {
    super.initState();
    unawaited(_initBio());
  }

  Future<void> _initBio() async {
    final lock = widget.state.appLock;
    final available = lock.biometricEnabled && await lock.biometrics.available;
    if (!mounted) return;
    setState(() => _bioAvailable = available);
    if (available) unawaited(_tryBiometric());
  }

  Future<void> _tryBiometric() async {
    if (_busy) return;
    setState(() => _busy = true);
    final ok = await widget.state.appLock.unlockWithBiometrics();
    if (!mounted) return;
    setState(() => _busy = false);
    if (ok) widget.onUnlocked();
  }

  Future<void> _submit() async {
    if (_pin.length < 4 || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final lock = widget.state.appLock;
    final ok = await lock.unlockWithPin(_pin);
    if (!mounted) return;
    if (ok) {
      widget.onUnlocked();
      return;
    }
    final wait = await lock.lockoutSecondsLeft();
    setState(() {
      _busy = false;
      _pin = '';
      _error = wait > 0
          ? 'Too many tries. Wait $wait seconds.'
          : 'Wrong PIN. Try again.';
    });
  }

  void _key(String digit) {
    if (_busy || _pin.length >= 6) return;
    setState(() {
      _pin += digit;
      _error = null;
    });
    if (_pin.length == 6) unawaited(_submit());
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            const Spacer(),
            Image.asset('assets/logo.png', width: 88, height: 88),
            const SizedBox(height: 16),
            Text(
              'X Group is locked',
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            const SizedBox(height: 8),
            Text(
              _error ?? 'Enter your PIN',
              style: TextStyle(
                color: _error == null
                    ? null
                    : Theme.of(context).colorScheme.error,
              ),
            ),
            const SizedBox(height: 20),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                for (var i = 0; i < 6; i++)
                  Container(
                    margin: const EdgeInsets.symmetric(horizontal: 6),
                    width: 14,
                    height: 14,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: i < _pin.length
                          ? Theme.of(context).colorScheme.primary
                          : Theme.of(
                              context,
                            ).colorScheme.surfaceContainerHighest,
                    ),
                  ),
              ],
            ),
            const Spacer(),
            _PinPad(
              onDigit: _key,
              onBackspace: () => setState(
                () => _pin = _pin.isEmpty
                    ? _pin
                    : _pin.substring(0, _pin.length - 1),
              ),
              onSubmit: _pin.length >= 4 ? _submit : null,
              submitLabel: 'Unlock',
              busy: _busy,
            ),
            if (_bioAvailable)
              TextButton.icon(
                onPressed: _busy ? null : _tryBiometric,
                icon: const Icon(Icons.fingerprint),
                label: const Text('Use fingerprint / face'),
              ),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }
}

class _PinPad extends StatelessWidget {
  const _PinPad({
    required this.onDigit,
    required this.onBackspace,
    required this.onSubmit,
    required this.submitLabel,
    this.busy = false,
  });
  final void Function(String) onDigit;
  final VoidCallback onBackspace;
  final VoidCallback? onSubmit;
  final String submitLabel;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    Widget key(String label, VoidCallback? onTap, {Widget? child}) => SizedBox(
      width: 84,
      height: 64,
      child: TextButton(
        onPressed: busy ? null : onTap,
        child: child ?? Text(label, style: const TextStyle(fontSize: 26)),
      ),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final row in const [
          ['1', '2', '3'],
          ['4', '5', '6'],
          ['7', '8', '9'],
        ])
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [for (final d in row) key(d, () => onDigit(d))],
          ),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            key(
              submitLabel,
              onSubmit,
              child: Text(submitLabel, style: const TextStyle(fontSize: 16)),
            ),
            key('0', () => onDigit('0')),
            key('⌫', onBackspace, child: const Icon(Icons.backspace_outlined)),
          ],
        ),
      ],
    );
  }
}

/// Prompt for the app PIN (and biometric when enabled) for one
/// sensitive action: locked-chats folder, turning app lock off.
/// Returns true only on a correct PIN / biometric match. When
/// two-step verification is on, its code is asked as well.
Future<bool> confirmWithPin(
  BuildContext context,
  AppState state, {
  required String title,
  bool requireTwoStep = false,
}) async {
  final lock = state.appLock;
  if (lock.biometricEnabled && await lock.biometrics.available) {
    if (!context.mounted) return false;
    final useBio = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: const Text('Confirm it is you to continue.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Use PIN'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Fingerprint / face'),
          ),
        ],
      ),
    );
    if (useBio == true && await lock.authenticateOnce()) {
      if (!requireTwoStep) return true;
      if (!context.mounted) return true;
      return _confirmTwoStep(context, state);
    }
    if (!context.mounted) return false;
  }
  if (!context.mounted) return false;
  final messenger = ScaffoldMessenger.of(context);
  final pin = await _pinDialog(context, title: title);
  if (pin == null) return false;
  if (!await lock.verifyPin(pin)) {
    messenger.showSnackBar(const SnackBar(content: Text('Wrong PIN.')));
    return false;
  }
  if (!requireTwoStep) return true;
  if (!context.mounted) return true;
  return _confirmTwoStep(context, state);
}

Future<bool> _confirmTwoStep(BuildContext context, AppState state) async {
  if (!state.twoStep.enabled || state.twoStep.recentlyVerified) return true;
  final code = await _codeDialog(
    context,
    title: 'Two-step verification',
    hint: state.twoStep.mode.name == 'totp'
        ? '6-digit authenticator code'
        : 'Two-step PIN',
  );
  if (code == null) return false;
  final ok = await state.twoStep.verify(code);
  if (!ok && context.mounted) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('That code is not correct.')));
  }
  return ok;
}

/// Standalone two-step prompt (privacy actions). Phase-2 auth
/// worker: reuse this + TwoStepService for account actions.
Future<bool> confirmTwoStep(BuildContext context, AppState state) =>
    _confirmTwoStep(context, state);

Future<String?> _pinDialog(BuildContext context, {required String title}) {
  final controller = TextEditingController();
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: controller,
        autofocus: true,
        obscureText: true,
        keyboardType: TextInputType.number,
        maxLength: 6,
        decoration: const InputDecoration(labelText: 'PIN (4–6 digits)'),
        onSubmitted: (v) => Navigator.pop(context, v),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, controller.text),
          child: const Text('Confirm'),
        ),
      ],
    ),
  );
}

Future<String?> _codeDialog(
  BuildContext context, {
  required String title,
  required String hint,
}) {
  final controller = TextEditingController();
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: controller,
        autofocus: true,
        obscureText: true,
        keyboardType: TextInputType.number,
        maxLength: 6,
        decoration: InputDecoration(labelText: hint),
        onSubmitted: (v) => Navigator.pop(context, v),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, controller.text),
          child: const Text('Confirm'),
        ),
      ],
    ),
  );
}

/// Set/change PIN flow: new PIN twice. Returns the PIN or null.
Future<String?> promptNewPin(
  BuildContext context, {
  String title = 'Set PIN',
}) async {
  final first = await _pinDialog(context, title: title);
  if (first == null || !context.mounted) return null;
  if (!PinHasher.isValidPin(first)) {
    if (!context.mounted) return null;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('PIN must be 4–6 digits.')));
    return null;
  }
  final second = await _pinDialog(context, title: 'Enter PIN again');
  if (second == null || !context.mounted) return null;
  if (first != second) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('PINs do not match.')));
    return null;
  }
  return first;
}
