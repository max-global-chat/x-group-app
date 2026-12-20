import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../../app/app_state.dart';
import '../../data/group_meta.dart';
import '../../data/privacy/app_lock_service.dart';
import '../../data/privacy/privacy_models.dart';
import '../../data/privacy/two_step_service.dart';
import 'lock_screen.dart';

/// Privacy & security: app lock, locked chats, ghost mode,
/// receipts, disappearing default, blocked people, reports,
/// two-step verification (local second factor), status audience.
/// Clean list, no novels (design rule).
class PrivacySettingsScreen extends StatefulWidget {
  const PrivacySettingsScreen({super.key, required this.state});
  final AppState state;

  @override
  State<PrivacySettingsScreen> createState() => _PrivacySettingsScreenState();
}

class _PrivacySettingsScreenState extends State<PrivacySettingsScreen> {
  bool _bioAvailable = false;
  List<ReportRecord> _reports = const [];

  AppState get state => widget.state;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final bio = await state.appLock.biometrics.available;
    final reports = await state.reports();
    if (!mounted) return;
    setState(() {
      _bioAvailable = bio;
      _reports = reports;
    });
  }

  void _snack(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  Future<void> _toggleAppLock(bool value) async {
    final lock = state.appLock;
    if (value) {
      if (!lock.hasPin) {
        final pin = await promptNewPin(context, title: 'Set app PIN');
        if (pin == null) return;
        await lock.setPin(pin);
      }
      await lock.setEnabled(true);
      await SecureWindow.setSecure(true);
      _snack('App lock on. X Group will ask for your PIN.');
    } else {
      final ok = await confirmWithPin(
        context,
        state,
        title: 'Turn off app lock',
        requireTwoStep: true,
      );
      if (!ok) return;
      await lock.setEnabled(false);
      await SecureWindow.setSecure(false);
      _snack('App lock off.');
    }
    if (mounted) setState(() {});
  }

  Future<void> _changePin() async {
    final lock = state.appLock;
    if (lock.hasPin) {
      final ok = await confirmWithPin(context, state, title: 'Current PIN');
      if (!ok || !mounted) return;
    }
    final pin = await promptNewPin(
      context,
      title: lock.hasPin ? 'New PIN' : 'Set app PIN',
    );
    if (pin == null) return;
    await lock.setPin(pin);
    _snack('PIN saved.');
    if (mounted) setState(() {});
  }

  Future<void> _removePin() async {
    final ok = await confirmWithPin(
      context,
      state,
      title: 'Remove PIN',
      requireTwoStep: true,
    );
    if (!ok) return;
    await state.appLock.removePin();
    await SecureWindow.setSecure(false);
    _snack('PIN removed. Locked chats will ask for a new PIN.');
    if (mounted) setState(() {});
  }

  Future<void> _setupTwoStep() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text('Two-step verification'),
              subtitle: Text(
                'A second check before privacy settings can be '
                'weakened on this phone.',
              ),
            ),
            ListTile(
              leading: const Icon(Icons.pin),
              title: const Text('PIN'),
              onTap: () => Navigator.pop(context, 'pin'),
            ),
            ListTile(
              leading: const Icon(Icons.qr_code_2),
              title: const Text('Authenticator app code'),
              subtitle: const Text('Google/Microsoft Authenticator, etc.'),
              onTap: () => Navigator.pop(context, 'totp'),
            ),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    if (choice == 'pin') {
      final pin = await promptNewPin(context, title: 'Two-step PIN');
      if (pin == null) return;
      await state.twoStep.enablePin(pin);
      _snack('Two-step verification on (PIN).');
    } else {
      final secret = await state.twoStep.beginTotp();
      if (!mounted) return;
      final uri = Totp.otpauthUri(
        secret,
        state.effectiveUsername ?? state.profile.displayName,
      );
      final controller = TextEditingController();
      final confirm = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Authenticator app'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'Scan with your authenticator app, or type the '
                  'key in. Then enter the 6-digit code it shows.',
                ),
                const SizedBox(height: 12),
                QrImageView(data: uri, size: 180),
                const SizedBox(height: 8),
                SelectableText(
                  secret,
                  style: const TextStyle(fontFamily: 'monospace'),
                ),
                TextField(
                  controller: controller,
                  keyboardType: TextInputType.number,
                  maxLength: 6,
                  decoration: const InputDecoration(labelText: '6-digit code'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Turn on'),
            ),
          ],
        ),
      );
      if (confirm != true) return;
      final ok = await state.twoStep.confirmTotp(controller.text);
      _snack(
        ok
            ? 'Two-step verification on (authenticator).'
            : 'That code is not correct. Try again.',
      );
    }
    if (mounted) setState(() {});
  }

  Future<void> _disableTwoStep() async {
    final ok = await confirmTwoStep(context, state);
    if (!ok) return;
    await state.twoStep.disable('');
    _snack('Two-step verification off.');
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Privacy & security')),
      body: AnimatedBuilder(
        animation: state,
        builder: (context, _) {
          final lock = state.appLock;
          return ListView(
            children: [
              const _Header('App lock'),
              SwitchListTile(
                secondary: const Icon(Icons.lock),
                title: const Text('Lock X Group'),
                subtitle: Text(
                  lock.hasPin
                      ? 'PIN required to open the app'
                      : 'Set a PIN, then lock the app with it',
                ),
                value: lock.enabled,
                onChanged: _toggleAppLock,
              ),
              ListTile(
                leading: const Icon(Icons.pin),
                title: Text(lock.hasPin ? 'Change PIN' : 'Set PIN'),
                subtitle: const Text('Also protects locked chats'),
                onTap: _changePin,
              ),
              SwitchListTile(
                secondary: const Icon(Icons.fingerprint),
                title: const Text('Fingerprint / face unlock'),
                subtitle: Text(
                  _bioAvailable
                      ? 'Unlock with biometrics, PIN as fallback'
                      : 'No fingerprint/face enrolled on this phone',
                ),
                value: lock.biometricEnabled && _bioAvailable,
                onChanged: _bioAvailable && lock.hasPin
                    ? (v) async {
                        if (v) {
                          final ok = await lock.biometrics.authenticate(
                            'Confirm biometrics for X Group',
                          );
                          if (!ok) {
                            _snack('Biometric check failed.');
                            return;
                          }
                        }
                        await lock.setBiometricEnabled(v);
                        if (mounted) setState(() {});
                      }
                    : null,
              ),
              ListTile(
                leading: const Icon(Icons.timer),
                title: const Text('Lock after'),
                subtitle: Text(switch (lock.timeoutMs) {
                  0 => 'Immediately',
                  60000 => '1 minute away',
                  300000 => '5 minutes away',
                  _ => '30 minutes away',
                }),
                onTap: lock.enabled
                    ? () async {
                        final choice = await showModalBottomSheet<int>(
                          context: context,
                          builder: (context) => SafeArea(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                for (final (ms, label) in const [
                                  (0, 'Immediately'),
                                  (60000, '1 minute'),
                                  (300000, '5 minutes'),
                                  (1800000, '30 minutes'),
                                ])
                                  ListTile(
                                    title: Text(label),
                                    trailing: lock.timeoutMs == ms
                                        ? const Icon(Icons.check)
                                        : null,
                                    onTap: () => Navigator.pop(context, ms),
                                  ),
                              ],
                            ),
                          ),
                        );
                        if (choice != null) {
                          await lock.setTimeoutMs(choice);
                          if (mounted) setState(() {});
                        }
                      }
                    : null,
              ),
              if (lock.hasPin)
                ListTile(
                  leading: const Icon(Icons.lock_open),
                  title: const Text('Remove PIN'),
                  onTap: _removePin,
                ),
              const _Header('Visibility'),
              SwitchListTile(
                secondary: const Icon(Icons.visibility_off),
                title: const Text('Ghost mode'),
                subtitle: const Text(
                  'Hide online, typing and read receipts. '
                  'You also stop seeing theirs.',
                ),
                value: state.ghostMode,
                onChanged: (v) => state.setPrivacy(ghost: v),
              ),
              SwitchListTile(
                title: const Text('Hide online status'),
                value: state.hideOnline || state.ghostMode,
                onChanged: state.ghostMode
                    ? null
                    : (v) => state.setPrivacy(hideOnlineValue: v),
              ),
              SwitchListTile(
                title: const Text('Hide typing indicator'),
                value: state.hideTyping || state.ghostMode,
                onChanged: state.ghostMode
                    ? null
                    : (v) => state.setPrivacy(hideTypingValue: v),
              ),
              SwitchListTile(
                title: const Text('Read receipts'),
                subtitle: const Text(
                  'Blue ticks. Off = delivered ticks only, both ways.',
                ),
                value: state.readReceipts && !state.ghostMode,
                onChanged: state.ghostMode
                    ? null
                    : (v) => state.setPrivacy(readReceiptsValue: v),
              ),
              SwitchListTile(
                title: const Text('Findable in people search'),
                subtitle: Text(switch (state.directoryPublishState) {
                  'published' =>
                    'On — people can find you by name, @username '
                        'or code',
                  'pending' => 'On — publishing to people search…',
                  'pending-server' =>
                    'On — waiting for the server to accept the '
                        'listing; people cannot find you yet',
                  _ =>
                    'Off by default — nobody can find you in '
                        'people search',
                }),
                value: state.directoryFindable,
                onChanged: (v) => state.setPrivacy(findable: v),
              ),
              const _Header('Chats'),
              ListTile(
                leading: const Icon(Icons.timer_outlined),
                title: const Text('Default disappearing timer'),
                subtitle: Text(
                  'New chats: ${GroupMetaProtocol.disappearLabel(state.defaultDisappearMs)}',
                ),
                onTap: () async {
                  final choice = await showModalBottomSheet<int>(
                    context: context,
                    builder: (context) => SafeArea(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final ms in GroupMetaProtocol.disappearValues)
                            ListTile(
                              title: Text(GroupMetaProtocol.disappearLabel(ms)),
                              trailing: state.defaultDisappearMs == ms
                                  ? const Icon(Icons.check)
                                  : null,
                              onTap: () => Navigator.pop(context, ms),
                            ),
                        ],
                      ),
                    ),
                  );
                  if (choice != null) await state.setDefaultDisappear(choice);
                },
              ),
              ListTile(
                leading: const Icon(Icons.lock_outline),
                title: const Text('Locked chats'),
                subtitle: Text(
                  state.lockedChats.isEmpty
                      ? 'Long-press a chat to lock it here'
                      : '${state.lockedChats.length} locked',
                ),
              ),
              const _Header('Two-step verification'),
              ListTile(
                leading: const Icon(Icons.verified_user),
                title: const Text('Two-step verification'),
                subtitle: Text(state.twoStep.label),
                trailing: state.twoStep.enabled
                    ? TextButton(
                        onPressed: _disableTwoStep,
                        child: const Text('Turn off'),
                      )
                    : null,
                onTap: state.twoStep.enabled ? null : _setupTwoStep,
              ),
              const _Header('Blocked'),
              if (state.blocked.isEmpty)
                const ListTile(
                  leading: Icon(Icons.block),
                  title: Text('No one blocked'),
                  subtitle: Text(
                    'Blocked people cannot message you or see '
                    'your status. They are not told.',
                  ),
                )
              else
                for (final person in state.blocked)
                  ListTile(
                    leading: const Icon(Icons.block),
                    title: Text(
                      person.name.isEmpty ? 'Blocked person' : person.name,
                    ),
                    subtitle: Text(
                      person.username != null ? '@${person.username}' : '',
                    ),
                    trailing: TextButton(
                      onPressed: () async {
                        await state.unblock(person);
                        _snack('Unblocked.');
                      },
                      child: const Text('Unblock'),
                    ),
                  ),
              const _Header('Reports'),
              if (_reports.isEmpty)
                const ListTile(
                  leading: Icon(Icons.report_outlined),
                  title: Text('No reports'),
                  subtitle: Text(
                    'Reports stay on this phone; group reports '
                    'also go to the group admins, encrypted.',
                  ),
                )
              else
                for (final report in _reports)
                  ListTile(
                    leading: Icon(
                      report.incoming ? Icons.report : Icons.report_outlined,
                    ),
                    title: Text('${report.reason} · ${report.targetName}'),
                    subtitle: Text(
                      '${report.incoming ? 'Reported to you · ' : ''}'
                      '${DateTime.fromMillisecondsSinceEpoch(report.createdAt)}',
                    ),
                    trailing: IconButton(
                      icon: const Icon(Icons.share),
                      tooltip: 'Share report',
                      onPressed: () => SharePlus.instance.share(
                        ShareParams(text: report.shareText),
                      ),
                    ),
                  ),
              const SizedBox(height: 24),
            ],
          );
        },
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header(this.text);
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
    child: Text(
      text,
      style: TextStyle(
        color: Theme.of(context).colorScheme.primary,
        fontWeight: FontWeight.w700,
      ),
    ),
  );
}
