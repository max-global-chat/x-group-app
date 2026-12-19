import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../../app/app_state.dart';
import '../../data/database.dart';
import '../../data/media_store.dart';
import '../../data/permission_service.dart';
import '../auth/sign_in_screen.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: AnimatedBuilder(
        animation: state,
        builder: (context, _) => ListView(
          children: [
            ListTile(
              leading: state.profile.photo != null
                  ? CircleAvatar(
                      radius: 26,
                      backgroundImage: MemoryImage(
                        base64Decode(state.profile.photo!.split(',').last),
                      ),
                    )
                  : Image.asset('assets/logo.png', width: 52, height: 52),
              title: Text(state.profile.displayName),
              subtitle: Text(
                [
                  if (state.profile.username != null)
                    '@${state.profile.username}',
                  if (state.profile.code != null) state.profile.code!,
                  'ID ${state.identity.fingerprint}',
                ].join(' · '),
              ),
              trailing: const Icon(Icons.edit),
              onTap: () => _editProfile(context),
            ),
            const Divider(),
            ListTile(
              leading: const Icon(Icons.account_circle),
              title: Text(
                state.accountUsername == null
                    ? 'Account & recovery'
                    : 'Signed in as ${state.accountUsername}',
              ),
              subtitle: Text(
                state.accountUsername == null
                    ? 'Optional — restore your identity after deleting the app'
                    : 'Tap to sign out',
              ),
              onTap: () async {
                if (state.accountUsername == null) {
                  await Navigator.of(context).push<bool>(
                    MaterialPageRoute(
                      builder: (_) => SignInScreen(state: state),
                    ),
                  );
                } else {
                  await state.signOut();
                }
              },
            ),
            if (state.accountUsername != null) ...[
              ListTile(
                leading: const Icon(Icons.password),
                title: const Text('Change password'),
                onTap: () => _changePassword(context),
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
                onTap: () => _regenCode(context),
              ),
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: const Text('Delete account'),
                subtitle: const Text(
                  'Deletes the server account + encrypted backup. '
                  'Chats on this phone stay.',
                ),
                onTap: () => _deleteAccount(context),
              ),
            ],
            _AppearanceSection(state: state),
            _NotificationsSection(state: state),
            _PrivacySection(state: state),
            _PermissionsSection(state: state),
            _StorageSection(state: state),
            _DiagnosticsSection(state: state),
            const ListTile(
              leading: Icon(Icons.lock),
              title: Text('Encryption'),
              subtitle: Text(
                'Messages are end-to-end encrypted (Signal). '
                'Identity keys stay in this phone\'s keystore. '
                'Safety numbers live in a 1-to-1 chat\'s info.',
              ),
            ),
            ListTile(
              leading: const Icon(Icons.help_outline),
              title: const Text('Help & feedback'),
              subtitle: const Text(
                'x-group.is-a.dev — unlimited messages, no phone '
                'number, no account needed.',
              ),
              onTap: () => _about(context),
            ),
            ListTile(
              leading: Image.asset('assets/logo.png', width: 40, height: 40),
              title: const Text('About X Group'),
              subtitle: const Text(
                'Version 1.0.3 · Unlimited messages. Chats stay on '
                'your phone, unlimited, until you delete them.',
              ),
              onTap: () => _about(context),
            ),
          ],
        ),
      ),
    );
  }

  void _snack(BuildContext context, String text) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _about(BuildContext context) async {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Image.asset('assets/logo.png', width: 96, height: 96),
            const SizedBox(height: 12),
            const Text(
              'X Group',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
            ),
            const Text(
              'Version 1.0.3\nUnlimited, encrypted group chat. '
              'Your chats live on your phone.',
              textAlign: TextAlign.center,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _editProfile(BuildContext context) async {
    final name = TextEditingController(text: state.profile.displayName);
    final username = TextEditingController(text: state.profile.username ?? '');
    final save = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Profile'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: name,
              maxLength: 30,
              decoration: const InputDecoration(labelText: 'Display name'),
            ),
            TextField(
              controller: username,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: '@username (unique)',
                prefixText: '@',
              ),
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera),
              title: const Text('Change photo'),
              onTap: () async {
                final picked = await ImagePicker().pickImage(
                  source: ImageSource.gallery,
                  maxWidth: 256,
                  maxHeight: 256,
                  imageQuality: 70,
                );
                if (picked == null) return;
                final bytes = await picked.readAsBytes();
                try {
                  await state.setProfilePhoto(
                    'data:image/jpeg;base64,${base64Encode(bytes)}',
                  );
                } on ArgumentError catch (e) {
                  if (context.mounted) _snack(context, e.message as String);
                }
              },
            ),
            if (state.profile.photo != null)
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: const Text('Remove photo'),
                onTap: () => state.setProfilePhoto(null),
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
    if (save != true || !context.mounted) return;
    if (name.text.trim().isNotEmpty) await state.setDisplayName(name.text);
    final wanted = username.text.trim();
    if (wanted.isNotEmpty && wanted != (state.profile.username ?? '')) {
      try {
        final claimed = await state.claimUsername(wanted);
        if (context.mounted) _snack(context, 'You are @$claimed now.');
      } catch (e) {
        if (context.mounted) {
          _snack(context, e.toString().replaceFirst('Bad state: ', ''));
        }
      }
    }
  }

  Future<void> _changePassword(BuildContext context) async {
    final current = TextEditingController();
    final next = TextEditingController();
    final save = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Change password'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: current,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'Current password'),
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
            child: const Text('Change'),
          ),
        ],
      ),
    );
    if (save != true || !context.mounted) return;
    try {
      await state.changeAccountPassword(current.text, next.text);
      if (context.mounted) _snack(context, 'Password changed.');
    } catch (e) {
      if (context.mounted) _snack(context, '$e');
    }
  }

  Future<void> _regenCode(BuildContext context) async {
    try {
      final code = await state.regenerateRecoveryCode();
      if (!context.mounted) return;
      await showDialog<void>(
        context: context,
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
    } catch (e) {
      if (context.mounted) _snack(context, '$e');
    }
  }

  Future<void> _deleteAccount(BuildContext context) async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete account?'),
        content: const Text(
          'The server account and its encrypted backup are deleted. '
          'Chats and identity on this phone stay.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (sure != true || !context.mounted) return;
    try {
      await state.deleteAccount();
      if (context.mounted) _snack(context, 'Account deleted.');
    } catch (e) {
      if (context.mounted) _snack(context, '$e');
    }
  }
}

class _PermissionsSection extends StatefulWidget {
  const _PermissionsSection({required this.state});
  final AppState state;
  @override
  State<_PermissionsSection> createState() => _PermissionsSectionState();
}

class _PermissionsSectionState extends State<_PermissionsSection>
    with WidgetsBindingObserver {
  Map<AppPermission, PermissionState> _statuses = const {};
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) _refresh();
  }

  Future<void> _refresh() async {
    final all = await widget.state.permissions.allStatuses();
    if (mounted) setState(() => _statuses = all);
  }

  @override
  Widget build(BuildContext context) {
    return ExpansionTile(
      leading: const Icon(Icons.verified_user),
      title: const Text('Permissions'),
      subtitle: const Text('Device-level — chat is never blocked'),
      children: [
        for (final p in AppPermission.values)
          ListTile(
            title: Text(p.label),
            subtitle: Text(_statuses[p]?.label ?? 'Checking…'),
            trailing: TextButton(
              onPressed: () async {
                final st = _statuses[p];
                if (st == PermissionState.permanentlyDenied ||
                    st == PermissionState.restricted) {
                  await widget.state.permissions.openSettings();
                } else {
                  await widget.state.permissions.request(p);
                }
                await _refresh();
              },
              child: Text(
                (_statuses[p]?.usable ?? false) ? 'Allowed' : 'Allow',
              ),
            ),
          ),
        ListTile(
          leading: const Icon(Icons.settings),
          title: const Text('Open phone Settings'),
          onTap: () => widget.state.permissions.openSettings(),
        ),
      ],
    );
  }
}

class _StorageSection extends StatefulWidget {
  const _StorageSection({required this.state});
  final AppState state;
  @override
  State<_StorageSection> createState() => _StorageSectionState();
}

class _StorageSectionState extends State<_StorageSection> {
  int _total = 0;
  List<({String chatId, int messages, int mediaBytes})> _rows = const [];
  Map<String, String> _titles = const {};
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final usage = await widget.state.mediaStore.usage();
    final rows = await widget.state.db.storageByChat();
    final chats = await widget.state.db.chats();
    if (!mounted) return;
    setState(() {
      _total = usage.totalBytes;
      _rows = rows;
      _titles = {for (final c in chats) c.id: c.title};
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    return ExpansionTile(
      leading: const Icon(Icons.storage),
      title: const Text('Storage on this phone'),
      subtitle: Text(
        'Chats & media use your storage, not ours · '
        '${MediaStore.formatBytes(_total)} media',
      ),
      children: [
        SwitchListTile(
          title: const Text('Auto-download media'),
          subtitle: const Text('Save received photos/files to this phone'),
          value: state.autoDownloadMedia,
          onChanged: (v) async {
            await state.setAutoDownloadMedia(v);
          },
        ),
        for (final r in _rows)
          ListTile(
            title: Text(_titles[r.chatId] ?? r.chatId),
            subtitle: Text(
              '${r.messages} messages · ${MediaStore.formatBytes(r.mediaBytes)} media',
            ),
            trailing: r.mediaBytes > 0
                ? TextButton(
                    onPressed: () async {
                      await state.mediaStore.clearChat(r.chatId);
                      await state.db.clearChatMedia(r.chatId);
                      await _load();
                    },
                    child: const Text('Clear media'),
                  )
                : null,
          ),
      ],
    );
  }
}

class _DiagnosticsSection extends StatefulWidget {
  const _DiagnosticsSection({required this.state});
  final AppState state;
  @override
  State<_DiagnosticsSection> createState() => _DiagnosticsSectionState();
}

class _DiagnosticsSectionState extends State<_DiagnosticsSection> {
  String _info = 'Tap refresh';
  Future<void> _load() async {
    final state = widget.state;
    final notif = await state.permissions.status(AppPermission.notifications);
    final enabled = await state.notifications.areEnabled();
    final battery = await state.permissions.status(AppPermission.battery);
    final unread = await state.db.totalUnread();
    if (!mounted) return;
    setState(
      () => _info =
          'Notification permission: ${notif.label}\n'
          'Notifications enabled: $enabled\n'
          'Channel: Messages (high, sound + vibrate, badge)\n'
          'Unread badge count: $unread\n'
          'Battery unrestricted: ${battery.label}\n'
          'Preview: ${state.showPreview ? 'on' : 'off'}\n'
          'Push: ${state.pushStatus}. Keep battery Unrestricted '
          'for X Group so alerts are not delayed.',
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    return ExpansionTile(
      leading: const Icon(Icons.monitor_heart),
      title: const Text('Notification diagnostics'),
      children: [
        ListTile(title: Text(_info)),
        ListTile(
          leading: const Icon(Icons.refresh),
          title: const Text('Refresh diagnostics'),
          onTap: _load,
        ),
        ListTile(
          leading: const Icon(Icons.send),
          title: const Text('Send test notification'),
          onTap: () async {
            await state.notifications.showMessage(
              chatId: 'saved',
              title: 'X Group',
              body: 'Preview test — this text shows in the notification.',
              showPreview: state.showPreview,
              badgeCount: await state.db.totalUnread(),
            );
          },
        ),
      ],
    );
  }
}

class _AppearanceSection extends StatelessWidget {
  const _AppearanceSection({required this.state});
  final AppState state;
  @override
  Widget build(BuildContext context) => ExpansionTile(
    leading: const Icon(Icons.dark_mode),
    title: const Text('Appearance'),
    subtitle: Text(switch (state.themeMode) {
      'light' => 'Light',
      'dark' => 'Dark',
      _ => 'System default',
    }),
    children: [
      RadioGroup<String>(
        groupValue: state.themeMode,
        onChanged: (v) => state.setThemeMode(v ?? 'system'),
        child: Column(
          children: [
            for (final (value, label) in [
              ('system', 'System default'),
              ('light', 'Light'),
              ('dark', 'Dark'),
            ])
              RadioListTile<String>(value: value, title: Text(label)),
          ],
        ),
      ),
      SwitchListTile(
        title: const Text('Enter is send'),
        value: state.enterSend,
        onChanged: state.setEnterSend,
      ),
    ],
  );
}

class _NotificationsSection extends StatelessWidget {
  const _NotificationsSection({required this.state});
  final AppState state;
  @override
  Widget build(BuildContext context) => ExpansionTile(
    leading: const Icon(Icons.notifications),
    title: const Text('Notifications'),
    children: [
      SwitchListTile(
        title: const Text('Show message preview in notifications'),
        value: state.showPreview,
        onChanged: state.setShowPreview,
      ),
      SwitchListTile(
        title: const Text('Sound'),
        value: state.notifSound,
        onChanged: state.setNotifSound,
      ),
      SwitchListTile(
        title: const Text('Vibrate'),
        value: state.notifVibrate,
        onChanged: state.setNotifVibrate,
      ),
    ],
  );
}

class _PrivacySection extends StatelessWidget {
  const _PrivacySection({required this.state});
  final AppState state;
  @override
  Widget build(BuildContext context) => ExpansionTile(
    leading: const Icon(Icons.privacy_tip),
    title: const Text('Privacy'),
    subtitle: const Text('You choose who can find and message you'),
    children: [
      SwitchListTile(
        title: const Text('Findable in people search'),
        subtitle: const Text(
          'Off by default. People with your @username or invite '
          'link can still message you.',
        ),
        value: state.directoryFindable,
        onChanged: (v) => state.setPrivacy(findable: v),
      ),
      SwitchListTile(
        title: const Text('Hide online status'),
        value: state.hideOnline,
        onChanged: (v) => state.setPrivacy(hideOnlineValue: v),
      ),
      const ListTile(
        leading: Icon(Icons.lock),
        title: Text('End-to-end encrypted'),
        subtitle: Text(
          'Messages and media are encrypted on this phone. '
          'The server cannot read them.',
        ),
      ),
    ],
  );
}
