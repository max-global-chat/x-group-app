import 'package:flutter/material.dart';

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
              leading: Image.asset('assets/logo.png', width: 52, height: 52),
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
              onTap: () => _editName(context),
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
            SwitchListTile(
              secondary: const Icon(Icons.notifications),
              title: const Text('Show message preview in notifications'),
              value: state.showPreview,
              onChanged: state.setShowPreview,
            ),
            _PermissionsSection(state: state),
            _StorageSection(state: state),
            _DiagnosticsSection(state: state),
            const ListTile(
              leading: Icon(Icons.lock),
              title: Text('Encryption'),
              subtitle: Text(
                'Identity keys are stored in this phone\'s keystore. '
                'Signal end-to-end encryption is being wired next; '
                'this build does not claim it yet.',
              ),
            ),
            const ListTile(
              leading: Icon(Icons.info_outline),
              title: Text('About X Group'),
              subtitle: Text(
                'Unlimited messages. Chats stay on your phone, '
                'unlimited, until you delete them.',
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _editName(BuildContext context) async {
    final controller = TextEditingController(text: state.profile.displayName);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Display name'),
        content: TextField(
          controller: controller,
          maxLength: 30,
          autofocus: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (name != null && name.trim().isNotEmpty) {
      await state.setDisplayName(name);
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
          'Push: local only — closed-app alerts need the Firebase '
          'project (not created yet). Keep battery Unrestricted '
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
