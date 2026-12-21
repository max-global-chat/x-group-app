import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../app/app_state.dart';
import '../../data/account/account_prefs.dart';
import '../../data/auth/auth_models.dart';
import '../auth/account_screen.dart';
import '../auth/handle_card.dart';
import '../auth/onboarding_screen.dart';
import '../auth/sign_in_screen.dart';
import '../group/group_avatar.dart';
import '../privacy/lock_screen.dart';
import '../privacy/privacy_settings_screen.dart';
import '../tools/tools_screen.dart';

/// Phase 6 Settings > Account hub: profile QR + username
/// reserve/edit, linked devices, passkey capability, password /
/// email / identifier, two-step, security notifications, scam
/// alerts, business/creator kind, info export, delete.
/// Everything wires to the existing auth in AppState; anything
/// the staged server cannot do yet is labelled pending, never
/// faked. Free auth only — no phone number, no SMS.
class AccountHubScreen extends StatefulWidget {
  const AccountHubScreen({super.key, required this.state});
  final AppState state;

  @override
  State<AccountHubScreen> createState() => _AccountHubScreenState();
}

class _AccountHubScreenState extends State<AccountHubScreen> {
  LinkedDevices _devices = const LinkedDevices(state: LinkedDevicesState.error);
  bool _devicesLoading = false;
  PasskeyCapability? _passkey;
  bool _busy = false;

  AppState get state => widget.state;
  bool get _signedIn => state.accountUsername != null;

  @override
  void initState() {
    super.initState();
    _loadDevices();
    _loadPasskey();
  }

  void _snack(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  Future<void> _loadDevices() async {
    if (!_signedIn) {
      setState(
        () => _devices = const LinkedDevices(
          state: LinkedDevicesState.signedOut,
          message:
              'Sign in to see linked devices. Chatting works '
              'without an account; an account is what links '
              'devices and restores your identity.',
        ),
      );
      return;
    }
    setState(() => _devicesLoading = true);
    try {
      final sessions = await state.api.listSessions();
      if (mounted) {
        setState(
          () => _devices = LinkedDevices(
            state: LinkedDevicesState.ready,
            sessions: LinkedDevices.sorted(sessions),
          ),
        );
      }
    } catch (e) {
      if (mounted) setState(() => _devices = LinkedDevices.fromError(e));
    } finally {
      if (mounted) setState(() => _devicesLoading = false);
    }
  }

  Future<void> _loadPasskey() async {
    final cap = await PasskeyProbe(api: state.api).probe(signedIn: _signedIn);
    if (mounted) setState(() => _passkey = cap);
  }

  Future<void> _run(Future<void> Function() action, String? done) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
      if (done != null) _snack(done);
    } catch (e) {
      _snack(
        '$e'
            .replaceFirst('Bad state: ', '')
            .replaceFirst('Invalid argument(s): ', ''),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirm(String title, String body, String action) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(action),
          ),
        ],
      ),
    );
    return ok == true;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Account')),
      body: AnimatedBuilder(
        animation: state,
        builder: (context, _) => ListView(
          children: [
            _profileSection(context),
            const Divider(),
            _sectionTitle('Linked devices'),
            _devicesSection(context),
            const Divider(),
            _sectionTitle('Sign-in & security'),
            ..._securityTiles(context),
            const Divider(),
            _sectionTitle('Alerts & profile type'),
            ..._alertTiles(context),
            const Divider(),
            _sectionTitle('Business'),
            ListTile(
              leading: const Icon(Icons.storefront_outlined),
              title: const Text('Business Platform'),
              subtitle: const Text(
                'Profile, catalog, lists, quick replies and manual orders — same as the Tools tab',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => ToolsScreen(state: state),
                ),
              ),
            ),
            SwitchListTile(
              secondary: const Icon(Icons.subscriptions_outlined),
              title: const Text('Subscriptions'),
              subtitle: Text(
                state.p6.subscriptionsEnabled
                    ? 'Section on. No paid plans are offered and nothing is charged.'
                    : 'Optional section, off by default. No payments.',
              ),
              value: state.p6.subscriptionsEnabled,
              onChanged: (v) =>
                  state.updateP6(state.p6.copyWith(subscriptionsEnabled: v)),
            ),
            if (state.p6.subscriptionsEnabled)
              const ListTile(
                leading: Icon(Icons.info_outline),
                title: Text('No subscriptions available'),
                subtitle: Text(
                  'X Group is free. This only shows the section; there is no checkout or recurring charge.',
                ),
              ),
            const Divider(),
            _sectionTitle('Your information'),
            ..._infoTiles(context),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }

  Widget _sectionTitle(String text) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
    child: Text(
      text,
      style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
    ),
  );

  // ---- Profile QR + reserve/edit username ----

  Widget _profileSection(BuildContext context) {
    final username = state.effectiveUsername;
    final reserve = usernameReserveState(
      status: state.usernameStatus,
      effectiveUsername: username,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          leading: GroupAvatar(
            name: state.profile.displayName,
            logo: state.profile.photo,
            radius: 26,
            pending: state.pendingAvatars.contains('profile'),
          ),
          title: Text(state.profile.displayName),
          subtitle: Text(
            [
              if (username != null) '@$username',
              reserve.label,
              if (state.profile.code != null) 'Code ${state.profile.code}',
              if (state.accountPrefs.kind != AccountKind.personal)
                state.accountPrefs.kind.label,
            ].join(' · '),
          ),
          trailing: const Icon(Icons.edit),
          onTap: _busy ? null : _editProfile,
        ),
        if (username != null && reserve != UsernameReserveState.invalid)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: HandleCard(
              username: username,
              displayName: state.profile.displayName,
              photoDataUrl: state.profile.photo,
              bio: state.profile.bio,
            ),
          )
        else
          const ListTile(
            leading: Icon(Icons.qr_code),
            title: Text('Your profile QR'),
            subtitle: Text(
              'Reserve a @username to get a QR and invite link '
              'people can scan to message you. It contains only '
              'your username — no phone number.',
            ),
          ),
        ListTile(
          leading: const Icon(Icons.alternate_email),
          title: Text(
            username == null ? 'Reserve a @username' : 'Edit @username',
          ),
          subtitle: Text(reserve.label),
          trailing: const Icon(Icons.chevron_right),
          onTap: _busy ? null : _reserveUsername,
        ),
        ListTile(
          leading: const Icon(Icons.photo_camera_outlined),
          title: const Text('Photo & bio'),
          subtitle: const Text('Profile photo, bio and invite link'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => OnboardingScreen(state: state),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _editProfile() async {
    final name = TextEditingController(text: state.profile.displayName);
    final bio = TextEditingController(text: state.profile.bio ?? '');
    final save = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Edit profile'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: name,
              maxLength: 30,
              decoration: const InputDecoration(labelText: 'Display name'),
            ),
            TextField(
              controller: bio,
              maxLength: 160,
              decoration: const InputDecoration(labelText: 'Bio'),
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
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (save != true || !mounted) return;
    await _run(() async {
      if (name.text.trim().isNotEmpty) {
        await state.setDisplayName(name.text);
      }
      await state.setBio(bio.text);
    }, 'Profile saved.');
  }

  Future<void> _reserveUsername() async {
    final controller = TextEditingController(
      text: state.effectiveUsername ?? '',
    );
    bool? available;
    Timer? debounce;
    final save = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) {
          final parsed = IdentifierChange.parse(controller.text);
          final taken =
              available == false ||
              (state.usernameStatus == 'taken' &&
                  controller.text.trim() == state.effectiveUsername);
          return AlertDialog(
            title: const Text('Reserve @username'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Your @username is how people find and message '
                  'you — no phone number. It is saved on this '
                  'phone as you type and reserved once the '
                  'server confirms it.',
                ),
                TextField(
                  controller: controller,
                  autocorrect: false,
                  autofocus: true,
                  onChanged: (value) {
                    // Draft persists as typed, even when invalid.
                    state.saveUsernameDraft(value);
                    available = null;
                    setLocal(() {});
                    debounce?.cancel();
                    final p = IdentifierChange.parse(value);
                    if (!p.valid) return;
                    debounce = Timer(
                      const Duration(milliseconds: 450),
                      () async {
                        final result = await state.api.usernameAvailable(
                          p.value,
                        );
                        if (context.mounted &&
                            IdentifierChange.parse(controller.text).value ==
                                p.value) {
                          available = result;
                          setLocal(() {});
                        }
                      },
                    );
                  },
                  decoration: InputDecoration(
                    labelText: '@username (unique)',
                    prefixText: '@',
                    errorText: controller.text.trim().isEmpty
                        ? null
                        : parsed.error ??
                              (taken ? 'That username is taken.' : null),
                    helperText: switch ((parsed.valid, available)) {
                      (false, _) => '3–20 chars: letters, digits, . _',
                      (true, true) => 'Available — tap Reserve.',
                      (true, false) => 'Taken — try a suggestion.',
                      (true, null) =>
                        'Checking… (offline names stay saved as pending)',
                    },
                  ),
                ),
                if (taken && controller.text.trim().isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final s in UsernameSuggestions.forName(
                        controller.text,
                      ))
                        ActionChip(
                          label: Text('@$s'),
                          onPressed: () {
                            controller.text = s;
                            state.saveUsernameDraft(s);
                            available = null;
                            setLocal(() {});
                          },
                        ),
                    ],
                  ),
                ],
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: parsed.valid
                    ? () => Navigator.pop(context, true)
                    : null,
                child: const Text('Reserve'),
              ),
            ],
          );
        },
      ),
    );
    debounce?.cancel();
    if (save != true || !mounted) return;
    await _run(() async {
      final claimed = await state.claimUsername(controller.text);
      if (mounted) _snack('@$claimed reserved for you.');
    }, null);
  }

  // ---- Linked devices ----

  Widget _devicesSection(BuildContext context) {
    if (_devicesLoading && _devices.sessions.isEmpty) {
      return const Padding(
        padding: EdgeInsets.all(16),
        child: CircularProgressIndicator(),
      );
    }
    return Column(
      children: [
        if (_devices.state != LinkedDevicesState.ready)
          ListTile(
            leading: Icon(
              _devices.state == LinkedDevicesState.serverPending
                  ? Icons.cloud_off_outlined
                  : Icons.devices_outlined,
            ),
            title: Text(switch (_devices.state) {
              LinkedDevicesState.serverPending =>
                'Linked devices — server update pending',
              LinkedDevicesState.signedOut => 'Not signed in',
              _ => 'Linked devices unavailable',
            }),
            subtitle: Text(_devices.message ?? ''),
            trailing: _signedIn
                ? IconButton(
                    icon: const Icon(Icons.refresh),
                    tooltip: 'Try again',
                    onPressed: _loadDevices,
                  )
                : null,
          ),
        for (final s in _devices.sessions)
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
                if (s.createdAt != null)
                  'linked ${s.createdAt!.toLocal().toString().split('.').first}',
                if (s.lastSeenAt != null)
                  'last active ${s.lastSeenAt!.toLocal().toString().split('.').first}',
              ].join(' · '),
            ),
            trailing: s.current
                ? const Chip(label: Text('This device'))
                : IconButton(
                    icon: const Icon(Icons.logout),
                    tooltip: 'Log out this device',
                    onPressed: _busy
                        ? null
                        : () async {
                            if (!await _confirm(
                              'Log out ${s.deviceLabel}?',
                              'That device will need to sign in '
                                  'again. Chats on it stay on it.',
                              'Log out',
                            )) {
                              return;
                            }
                            await _run(() async {
                              await state.api.revokeSession(s.id);
                              await _loadDevices();
                            }, 'Device logged out.');
                          },
                  ),
          ),
        ListTile(
          leading: const Icon(Icons.devices_other),
          title: const Text('Log out all other devices'),
          subtitle: Text(
            _devices.state == LinkedDevicesState.ready
                ? _devices.hasOthers
                      ? '${_devices.others.length} other device(s) '
                            'will need to sign in again.'
                      : 'No other devices are signed in.'
                : 'Available once linked devices load from the server.',
          ),
          enabled:
              _devices.state == LinkedDevicesState.ready &&
              _devices.hasOthers &&
              !_busy,
          onTap: () async {
            if (!await confirmTwoStep(context, state)) return;
            if (!mounted) return;
            if (!await _confirm(
              'Log out all other devices?',
              'Every other signed-in device will need to sign '
                  'in again. This device stays signed in.',
              'Log out others',
            )) {
              return;
            }
            await _run(() async {
              await state.api.logoutOtherSessions();
              await _loadDevices();
            }, 'Other devices logged out.');
          },
        ),
      ],
    );
  }

  // ---- Sign-in & security ----

  List<Widget> _securityTiles(BuildContext context) {
    final passkey = _passkey;
    return [
      ListTile(
        leading: const Icon(Icons.account_circle),
        title: Text(
          _signedIn
              ? 'Signed in as ${state.accountUsername}'
              : 'Account & recovery (optional)',
        ),
        subtitle: Text(
          _signedIn
              ? [
                  if (state.accountEmail != null) state.accountEmail!,
                  if (state.emailVerified == true) 'email verified',
                  if (state.emailVerified == false) 'email not verified',
                  'Tap to sign out on this device',
                ].join(' · ')
              : 'Google, or username/email + password. '
                    'No phone number, no SMS.',
        ),
        onTap: _busy
            ? null
            : () async {
                if (!_signedIn) {
                  await Navigator.of(context).push<bool>(
                    MaterialPageRoute(
                      builder: (_) => SignInScreen(state: state),
                    ),
                  );
                  await _loadDevices();
                  await _loadPasskey();
                } else if (await _confirm(
                  'Sign out on this device?',
                  'Chats and identity on this phone stay. '
                      'Other devices stay signed in.',
                  'Sign out',
                )) {
                  await _run(() async {
                    await state.signOut();
                    await _loadDevices();
                  }, 'Signed out.');
                }
              },
      ),
      ListTile(
        leading: const Icon(Icons.fingerprint),
        title: Text(passkey?.headline ?? 'Passkeys'),
        subtitle: Text(
          passkey == null
              ? 'Checking this phone…'
              : [
                  passkey.detail,
                  if (passkey.osVersion != null)
                    '${passkey.platform} ${passkey.osVersion}',
                ].join('\n'),
        ),
        // No enrol button until the WebAuthn client+server
        // flow exists end-to-end: a button that cannot create
        // a real passkey would be fake. Capability above is
        // the honest state (see docs/PHASE6-ACCOUNT.md).
      ),
      if (_signedIn) ...[
        ListTile(
          leading: const Icon(Icons.password),
          title: Text(
            state.hasPassword == false ? 'Set a password' : 'Change password',
          ),
          subtitle: Text(
            state.hasPassword == false
                ? 'Google-only account: add a password + recovery '
                      'code as a backup sign-in.'
                : 'Changing it signs out other devices.',
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: _busy ? null : _changePassword,
        ),
        ListTile(
          leading: const Icon(Icons.key),
          title: Text(
            state.hasRecoveryCode == true
                ? 'New recovery code'
                : 'Create recovery code',
          ),
          subtitle: const Text(
            'Needed if you forget your password. Shown once.',
          ),
          onTap: _busy ? null : _regenCode,
        ),
        ListTile(
          leading: const Icon(Icons.email_outlined),
          title: const Text('Change email'),
          subtitle: Text(
            state.accountEmail == null
                ? 'Add a verified email for resets and security alerts'
                : '${state.accountEmail} · verified with a 6-digit code',
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => AccountScreen(state: state),
            ),
          ),
        ),
        ListTile(
          leading: const Icon(Icons.swap_horiz),
          title: const Text('Change identifier'),
          subtitle: const Text(
            'Change the @username or email you sign in with',
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: _busy ? null : _changeIdentifier,
        ),
      ],
      ListTile(
        leading: const Icon(Icons.pin_outlined),
        title: const Text('Two-step verification'),
        subtitle: Text(
          state.twoStep.enabled
              ? '${state.twoStep.label} — asked before sensitive '
                    'account changes on this phone'
              : 'Off — add a PIN or authenticator code for '
                    'sensitive account changes',
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => PrivacySettingsScreen(state: state),
          ),
        ),
      ),
      ListTile(
        leading: const Icon(Icons.lock_outline),
        title: const Text('App lock'),
        subtitle: Text(
          state.appLock.enabled
              ? 'On — PIN/biometric opens the app'
              : 'Off — lock the app with PIN/biometric',
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => PrivacySettingsScreen(state: state),
          ),
        ),
      ),
      if (_signedIn)
        ListTile(
          leading: const Icon(Icons.g_mobiledata),
          title: const Text('Google backup & more'),
          subtitle: const Text(
            'Google backup (on with Google sign-in), deactivate, delete '
            '(7-day grace)',
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => AccountScreen(state: state),
            ),
          ),
        ),
    ];
  }

  Future<void> _changePassword() async {
    if (!await confirmTwoStep(context, state)) return;
    if (!mounted) return;
    final googleOnly = state.hasPassword == false;
    final current = TextEditingController();
    final next = TextEditingController();
    final save = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(googleOnly ? 'Set a password' : 'Change password'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!googleOnly)
              TextField(
                controller: current,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'Current password',
                ),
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
            child: Text(googleOnly ? 'Set password' : 'Change'),
          ),
        ],
      ),
    );
    if (save != true || !mounted) return;
    String? recoveryCode;
    await _run(() async {
      recoveryCode = await state.changeAccountPassword(current.text, next.text);
      current.clear();
      next.clear();
      await _loadDevices();
    }, 'Password changed. Other devices were signed out.');
    if (!mounted || recoveryCode == null) return;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('Your recovery code'),
        content: SelectableText(
          '$recoveryCode\n\nSave it somewhere safe. It is shown '
          'once and opens your encrypted backup.',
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

  Future<void> _regenCode() async {
    if (!await confirmTwoStep(context, state)) return;
    String? code;
    await _run(() async {
      code = await state.regenerateRecoveryCode();
    }, 'New recovery code created.');
    if (!mounted || code == null) return;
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
  }

  Future<void> _changeIdentifier() async {
    if (!await confirmTwoStep(context, state)) return;
    if (!mounted) return;
    final controller = TextEditingController();
    final save = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) {
          final parsed = IdentifierChange.parse(controller.text);
          return AlertDialog(
            title: const Text('Change identifier'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Enter a new @username or a new email. '
                  'Phone numbers are never used.',
                ),
                TextField(
                  controller: controller,
                  autocorrect: false,
                  autofocus: true,
                  onChanged: (_) => setLocal(() {}),
                  decoration: InputDecoration(
                    labelText: 'New @username or email',
                    errorText: controller.text.trim().isEmpty
                        ? null
                        : parsed.error,
                    helperText: controller.text.trim().isEmpty
                        ? null
                        : parsed.warning,
                    helperMaxLines: 4,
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
                onPressed: parsed.valid
                    ? () => Navigator.pop(context, true)
                    : null,
                child: const Text('Continue'),
              ),
            ],
          );
        },
      ),
    );
    if (save != true || !mounted) return;
    final parsed = IdentifierChange.parse(controller.text);
    if (parsed.kind == IdentifierKind.email) {
      // Email change needs the verified-code flow in Account.
      _snack('Verify the new email with the code we send it.');
      await Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => AccountScreen(state: state)),
      );
      return;
    }
    await _run(() async {
      final username = await state.changeAccountUsername(parsed.value);
      if (mounted) {
        _snack(
          '@$username is your identifier now. Your old handle '
          'works for 30 more days.',
        );
      }
    }, null);
  }

  // ---- Alerts & profile type ----

  List<Widget> _alertTiles(BuildContext context) {
    final prefs = state.accountPrefs;
    Future<void> update(AccountPrefs next) async {
      await state.setAccountPrefs(next);
      if (state.accountPrefs.serverSyncPending) {
        _snack(
          'Saved on this phone. Server sync is pending until '
          'the server update is deployed.',
        );
      }
    }

    return [
      SwitchListTile(
        secondary: const Icon(Icons.notifications_active_outlined),
        title: const Text('Security notifications'),
        subtitle: const Text(
          'Alert me about new sign-ins, new linked devices and '
          'password, email or username changes',
        ),
        value: prefs.securityNotifications,
        onChanged: (v) => update(prefs.copyWith(securityNotifications: v)),
      ),
      SwitchListTile(
        secondary: const Icon(Icons.shield_outlined),
        title: const Text('Scam alerts'),
        subtitle: const Text(
          'Warn about first-contact links, changed security '
          'keys, and requests for codes, passwords or money. '
          'X Group staff never ask for your code.',
        ),
        value: prefs.scamAlerts,
        onChanged: (v) => update(prefs.copyWith(scamAlerts: v)),
      ),
      SwitchListTile(
        secondary: const Icon(Icons.storefront_outlined),
        title: const Text('Business profile'),
        subtitle: Text(AccountKind.business.description),
        value: prefs.kind == AccountKind.business,
        onChanged: (v) => update(prefs.toggleKind(AccountKind.business, v)),
      ),
      SwitchListTile(
        secondary: const Icon(Icons.star_outline),
        title: const Text('Creator profile'),
        subtitle: Text(AccountKind.creator.description),
        value: prefs.kind == AccountKind.creator,
        onChanged: (v) => update(prefs.toggleKind(AccountKind.creator, v)),
      ),
      if (prefs.serverSyncPending)
        const ListTile(
          leading: Icon(Icons.cloud_off_outlined),
          title: Text('Saved on this phone'),
          subtitle: Text(
            'These choices apply here now. Syncing them to your '
            'account waits for the server update.',
          ),
        ),
    ];
  }

  // ---- Info export / delete ----

  List<Widget> _infoTiles(BuildContext context) {
    return [
      ListTile(
        leading: const Icon(Icons.download_outlined),
        title: const Text('Request account info'),
        subtitle: const Text(
          'Ask for the server-held copy (account record, '
          'linked-device metadata) by email',
        ),
        onTap: _busy
            ? null
            : () async {
                final result = await requestServerAccountInfo(
                  state.api,
                  signedIn: _signedIn,
                );
                _snack(result.message);
              },
      ),
      ListTile(
        leading: const Icon(Icons.folder_outlined),
        title: const Text('Export info from this phone'),
        subtitle: const Text(
          'Profile, account, security settings and chat list '
          'as a JSON file. No message contents, passwords, '
          'codes or keys.',
        ),
        onTap: _busy ? null : _exportInfo,
      ),
      if (_signedIn) ...[
        ListTile(
          leading: const Icon(Icons.pause_circle_outline),
          title: const Text('Deactivate account'),
          subtitle: const Text(
            'Hides your profile until you sign in again. '
            'Chats on this phone stay.',
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => AccountScreen(state: state),
            ),
          ),
        ),
        ListTile(
          leading: const Icon(Icons.delete_outline),
          title: const Text('Delete account'),
          subtitle: const Text(
            '7-day grace period, password required. Chats on '
            'this phone stay yours.',
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => AccountScreen(state: state),
            ),
          ),
        ),
      ],
    ];
  }

  Future<void> _exportInfo() async {
    if (!await confirmTwoStep(context, state)) return;
    await _run(() async {
      final now = DateTime.now();
      final info = AccountInfoExport.build(
        generatedAt: now,
        displayName: state.profile.displayName,
        username: state.effectiveUsername,
        code: state.profile.code,
        bio: state.profile.bio,
        accountUsername: state.accountUsername,
        accountEmail: state.accountEmail,
        emailVerified: state.emailVerified,
        hasPassword: state.hasPassword,
        hasRecoveryCode: state.hasRecoveryCode,
        prefs: state.accountPrefs,
        chats: [
          for (final c in state.chats)
            (
              title: c.title,
              kind: c.kind.name,
              unread: c.unread,
              muted: c.muted,
            ),
        ],
        twoStepEnabled: state.twoStep.enabled,
        appLockEnabled: state.appLock.enabled,
      );
      final text = AccountInfoExport.encode(
        AccountInfoExport.redact(info) as Map<String, dynamic>,
      );
      final dir = await getTemporaryDirectory();
      final file = File('${dir.path}/${AccountInfoExport.fileName(now)}');
      await file.writeAsString(text);
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(file.path, mimeType: 'application/json')],
          subject: 'X Group account info',
        ),
      );
    }, 'Account info export ready to share.');
  }
}
