import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/api_client.dart';
import '../../data/auth/auth_models.dart';
import '../../data/auth/profile_photo.dart';
import '../../data/auth/session_store.dart';
import 'handle_card.dart';

/// Account management (phase 2): active devices, change email
/// (verified), Google recovery opt-in, deactivate, delete with
/// 7-day grace. Password change stays in Settings (existing).
class AccountScreen extends StatefulWidget {
  const AccountScreen({super.key, required this.state});
  final AppState state;

  @override
  State<AccountScreen> createState() => _AccountScreenState();
}

class _AccountScreenState extends State<AccountScreen> {
  List<AuthSession>? _sessions;
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _loadSessions();
  }

  Future<void> _loadSessions() async {
    try {
      final sessions = await widget.state.api.listSessions();
      if (mounted) setState(() => _sessions = sessions);
    } on ApiException catch (e) {
      if (mounted) {
        setState(
          () => _error = e.statusCode == 404
              ? 'Active devices will appear once the server update '
                    'is deployed.'
              : e.message,
        );
      }
    }
  }

  void _snack(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<String?> _askPassword(String title, String body) async {
    final controller = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(body),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'Password'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Confirm'),
          ),
        ],
      ),
    );
    final value = ok == true ? controller.text : null;
    controller.clear();
    return value;
  }

  Future<void> _run(Future<void> Function() action, String done) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
      if (mounted) _snack(done);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) {
        setState(() => _error = '$e'.replaceFirst('Bad state: ', ''));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _changeEmail() async {
    final email = TextEditingController();
    final password = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Change email'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'We email a 6-digit code to the new address. Your '
              'email changes only after you enter it.',
            ),
            TextField(
              controller: email,
              keyboardType: TextInputType.emailAddress,
              decoration: const InputDecoration(labelText: 'New email'),
            ),
            TextField(
              controller: password,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'Current password'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Send code'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    if (!EmailAddress.isValid(email.text)) {
      setState(() => _error = FriendlyAuthErrors.message('bad_email'));
      return;
    }
    // Honest outcomes: 'Later' or a failed confirm never
    // reports 'Email updated'.
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.state.api.changeEmail(email.text.trim(), password.text);
      password.clear();
      if (!mounted) return;
      final code = TextEditingController();
      final confirm = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Enter the code'),
          content: TextField(
            controller: code,
            keyboardType: TextInputType.number,
            maxLength: 6,
            decoration: const InputDecoration(
              labelText: '6-digit code',
              helperText: ResendCooldown.spamNote,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Later'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Verify & change'),
            ),
          ],
        ),
      );
      if (!mounted) return;
      if (confirm != true) {
        _snack(
          'Code sent to ${email.text.trim()}. Your email has '
          'not changed yet.',
        );
        return;
      }
      final confirmed = await widget.state.api.confirmEmailChange(
        code.text.trim(),
      );
      widget.state.accountEmail = confirmed ?? email.text.trim();
      widget.state.emailVerified = true;
      if (mounted) {
        setState(() {});
        _snack('Email updated.');
      }
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) {
        setState(() => _error = '$e'.replaceFirst('Bad state: ', ''));
      }
    } finally {
      password.clear();
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _setPassword() async {
    final next = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Set a password'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'A password plus a recovery code lets you sign in '
              'and open your encrypted backup even without Google.',
            ),
            TextField(
              controller: next,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: 'New password (8+ characters)',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Set password'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    String? recoveryCode;
    await _run(() async {
      recoveryCode = await widget.state.changeAccountPassword('', next.text);
      next.clear();
    }, 'Password set.');
    if (!mounted) return;
    setState(() {});
    if (recoveryCode != null) {
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          title: const Text('Your recovery code'),
          content: SelectableText(
            '$recoveryCode\n\nSave it somewhere safe. It is '
            'shown once and opens your encrypted backup if you '
            'forget your password.',
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('I saved it'),
            ),
          ],
        ),
      );
    }
  }

  Future<void> _changeUsername() async {
    final controller = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Change username'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              UsernameChangePolicy.warning(
                widget.state.accountUsername ?? '',
                'newname',
              ).replaceAll('@newname', 'your new handle'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'New username (3-20 characters)',
                prefixText: '@',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Change'),
          ),
        ],
      ),
    );
    if (ok != true || controller.text.trim().isEmpty) return;
    await _run(() async {
      await widget.state.changeAccountUsername(controller.text);
    }, 'Username changed. Your old handle works for 30 more days.');
    if (mounted) setState(() {});
  }

  Future<void> _toggleGoogleRecovery(bool enable) async {
    if (enable) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Turn on Google recovery?'),
          content: const Text(
            'With Google backup, signing in with Google on a '
            'new phone can open your encrypted backup.\n\n'
            'Trade-off: to do that, our server holds a helper '
            'secret that, together with Google sign-in, unwraps '
            'the backup. That means the server operator could '
            'technically open it — unlike password/recovery-code '
            'only, where we cannot. Google sign-in turns it on '
            'by default; you can turn it off any time here.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Keep it off'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Turn on'),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }
    await _run(
      () => enable
          ? widget.state.enableGoogleRecovery()
          : widget.state.disableGoogleRecovery(),
      enable ? 'Google recovery on.' : 'Google recovery off.',
    );
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    return Scaffold(
      appBar: AppBar(title: const Text('Account')),
      body: ListView(
        children: [
          ListTile(
            leading: const Icon(Icons.account_circle),
            title: Text(state.accountUsername ?? 'Not signed in'),
            subtitle: Text(
              [
                if (state.accountEmail != null) state.accountEmail!,
                if (state.emailVerified == true) 'email verified',
                if (state.emailVerified == false) 'email not verified',
                if (state.deleteAfter != null)
                  deletionGraceLabel(
                    DateTime.tryParse(state.deleteAfter!) ?? DateTime.now(),
                  ),
              ].join(' · '),
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          const ListTile(
            title: Text(
              'Active devices',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
          if (_sessions == null && _error == null)
            const Padding(
              padding: EdgeInsets.all(16),
              child: CircularProgressIndicator(),
            ),
          for (final s in _sessions ?? const <AuthSession>[])
            ListTile(
              leading: Icon(
                s.platform == 'ios' ? Icons.phone_iphone : Icons.smartphone,
              ),
              title: Text(
                s.current ? '${s.deviceLabel} (this device)' : s.deviceLabel,
              ),
              subtitle: Text(
                [
                  if (s.platform.isNotEmpty) s.platform,
                  if (s.lastSeenAt != null)
                    'last active ${s.lastSeenAt!.toLocal()}',
                ].join(' · '),
              ),
              trailing: s.current
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.logout),
                      tooltip: 'Sign out this device',
                      onPressed: _busy
                          ? null
                          : () => _run(() async {
                              await state.api.revokeSession(s.id);
                              await _loadSessions();
                            }, 'Device signed out.'),
                    ),
            ),
          ListTile(
            leading: const Icon(Icons.devices_other),
            title: const Text('Sign out all other devices'),
            onTap: _busy
                ? null
                : () => _run(() async {
                    await state.api.logoutOtherSessions();
                    await _loadSessions();
                  }, 'Other devices signed out.'),
          ),
          if (state.hasPassword == false)
            ListTile(
              leading: const Icon(Icons.password),
              title: const Text('Google-only account — set a password'),
              subtitle: Text(
                state.googleWrapEnabled
                    ? 'Google backup is on, so Google sign-in '
                          'restores your identity after a '
                          'reinstall. Still set a password and '
                          'save a recovery code, so you can get '
                          'in if Google access is lost.'
                    : 'Set a password and save a recovery code, '
                          'so you can still get in if Google '
                          'access is lost. Google alone cannot '
                          'open your encrypted backup while '
                          'Google backup is off.',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: _busy ? null : _setPassword,
            ),
          if (state.accountUsername != null)
            Padding(
              padding: const EdgeInsets.all(16),
              child: HandleCard(
                username: state.accountUsername!,
                displayName: state.profile.displayName,
                photoDataUrl: state.profile.photo,
                bio: state.profile.bio,
              ),
            ),
          ListTile(
            leading: const Icon(Icons.alternate_email),
            title: const Text('Change username'),
            subtitle: const Text(
              'Old handle aliases for 30 days; change once '
              'every 14 days',
            ),
            onTap: _busy ? null : _changeUsername,
          ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.email_outlined),
            title: const Text('Change email'),
            subtitle: const Text('Verified with a 6-digit code'),
            onTap: _busy ? null : _changeEmail,
          ),
          SwitchListTile(
            secondary: const Icon(Icons.key_outlined),
            title: const Text('Google backup'),
            subtitle: const Text(
              'Let Google sign-in open your encrypted backup, '
              'so a reinstall restores your identity. On by '
              'default with Google sign-in — tap for the '
              'trade-off.',
            ),
            value: state.googleWrapEnabled,
            onChanged: _busy ? null : _toggleGoogleRecovery,
          ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.pause_circle_outline),
            title: const Text('Deactivate account'),
            subtitle: const Text(
              'Hides your profile and stops sign-in until you '
              'sign in again. Chats on this phone stay.',
            ),
            onTap: _busy
                ? null
                : () async {
                    final pw = await _askPassword(
                      'Deactivate account?',
                      'You can reactivate any time by signing in.',
                    );
                    if (pw == null) return;
                    await _run(
                      () => state.deactivateAccount(pw),
                      'Account deactivated. You are signed out here.',
                    );
                    if (context.mounted && state.accountUsername == null) {
                      Navigator.of(context).pop();
                    }
                  },
          ),
          ListTile(
            leading: const Icon(Icons.delete_outline),
            title: const Text('Delete account'),
            subtitle: const Text(
              '7-day grace period: sign in within 7 days to '
              'cancel. Then the account and encrypted backup are '
              'removed. Chats on this phone stay yours.',
            ),
            onTap: _busy
                ? null
                : () async {
                    final pw = await _askPassword(
                      'Delete account?',
                      'Deletion happens after 7 days unless you '
                          'sign in to cancel.',
                    );
                    if (pw == null) return;
                    await _run(() async {
                      await state.deleteAccount(pw);
                    }, 'Deletion scheduled. Sign in within 7 days to cancel.');
                    if (context.mounted && state.accountUsername == null) {
                      Navigator.of(context).pop();
                    }
                  },
          ),
          if (state.deleteAfter != null)
            ListTile(
              leading: const Icon(Icons.restore),
              title: const Text('Cancel deletion'),
              onTap: _busy
                  ? null
                  : () => _run(() async {
                      await state.api.cancelDeletion();
                      state.deleteAfter = null;
                    }, 'Deletion cancelled.'),
            ),
        ],
      ),
    );
  }
}
