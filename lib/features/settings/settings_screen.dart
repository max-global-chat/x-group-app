import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../../app/app_state.dart';
import '../../app/app_version.dart';
import '../../data/account_service.dart';
import '../../data/database.dart';
import '../../data/device_first.dart';
import '../admin/admin_screen.dart';
import '../explore/explore_screen.dart';
import '../../data/image_compressor.dart';
import '../../data/media_store.dart';
import '../../data/permission_service.dart';
import '../../core/strings.dart' show appLanguages;
import '../account/account_hub_screen.dart';
import '../auth/sign_in_screen.dart';
import '../group/avatar_crop.dart';
import '../group/group_avatar.dart';
import '../privacy/privacy_settings_screen.dart';
import 'p6_sections.dart';
import 'settings_reset_section.dart';
import '../help/help_screen.dart';
import '../updates/updates_screen.dart';
import '../../core/theme.dart';
import '../chat/chat_ui.dart';

/// Sections a help deep-link can scroll straight to.
enum SettingsSection {
  profile,
  account,
  password,
  recovery,
  privacy,
  notifications,
  storage,
  resetCode,
}

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.state, this.focusSection});
  final AppState state;
  final SettingsSection? focusSection;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  AppState get state => widget.state;
  final _sectionKeys = {for (final s in SettingsSection.values) s: GlobalKey()};
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    final focus = widget.focusSection;
    if (focus != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        // Sections below the fold are not built yet in a lazy
        // ListView; scroll in steps until the target exists.
        for (var i = 0; i < 12; i++) {
          if (!mounted) return;
          final ctx = _sectionKeys[focus]?.currentContext;
          if (ctx != null && ctx.mounted) {
            await Scrollable.ensureVisible(
              ctx,
              duration: const Duration(milliseconds: 300),
              alignment: 0.05,
            );
            return;
          }
          if (!mounted || !_scroll.hasClients) return;
          final pos = _scroll.position;
          await pos.animateTo(
            (pos.pixels + 600).clamp(0, pos.maxScrollExtent),
            duration: const Duration(milliseconds: 120),
            curve: Curves.easeOut,
          );
          await Future<void>.delayed(const Duration(milliseconds: 60));
        }
      });
    }
  }

  Widget _section(SettingsSection section, Widget child) =>
      KeyedSubtree(key: _sectionKeys[section], child: child);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(state.strings.settings)),
      body: AnimatedBuilder(
        animation: state,
        builder: (context, _) => ListView(
          controller: _scroll,
          children: [
            _section(
              SettingsSection.profile,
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
                    if (state.effectiveUsername != null)
                      '@${state.effectiveUsername}'
                          '${state.usernameStatus == 'saved' ? '' : ' (${state.usernameStatus})'}',
                    if (state.profile.code != null) state.profile.code!,
                    'ID ${state.identity.fingerprint}',
                  ].join(' · '),
                ),
                trailing: const Icon(Icons.edit),
                onTap: () => _editProfile(context),
              ),
            ),
            const Divider(),
            _section(
              SettingsSection.account,
              ListTile(
                leading: const Icon(Icons.account_circle),
                title: Text(
                  state.accountUsername == null
                      ? state.strings.accountRecovery
                      : 'Signed in as ${state.accountUsername}',
                ),
                subtitle: Text(
                  state.accountUsername == null
                      ? 'Optional — Google, or username/email + password. '
                            'No phone number.'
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
                    try {
                      await state.signOut();
                      if (context.mounted) _snack(context, 'Signed out.');
                    } catch (e) {
                      if (context.mounted) {
                        _snack(
                          context,
                          'Signed out on this phone. The server '
                          'session may still be active — sign out '
                          'other devices after signing in again.',
                        );
                      }
                    }
                  }
                },
              ),
            ),
            ListTile(
              leading: const Icon(Icons.manage_accounts_outlined),
              title: const Text('Account'),
              subtitle: const Text(
                'Profile QR & @username, linked devices, '
                'passkeys, password & email, two-step, security '
                'alerts, business/creator, info export',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => AccountHubScreen(state: state),
                ),
              ),
            ),
            if (state.accountUsername != null) ...[
              _section(
                SettingsSection.password,
                ListTile(
                  leading: const Icon(Icons.password),
                  title: Text(
                    state.hasPassword == false
                        ? 'Set a password'
                        : 'Change password',
                  ),
                  subtitle: state.hasPassword == false
                      ? const Text(
                          'Google-only account: add a password + '
                          'recovery code as a backup sign-in.',
                        )
                      : null,
                  onTap: () => _changePassword(context),
                ),
              ),
              _section(
                SettingsSection.recovery,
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
              ),
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: const Text('Delete account'),
                subtitle: const Text(
                  '7-day grace period, password required. Chats '
                  'on this phone stay.',
                ),
                onTap: () => _deleteAccount(context),
              ),
            ],
            _section(SettingsSection.privacy, _PrivacySection(state: state)),
            P6ChatsSection(state: state),
            _section(
              SettingsSection.notifications,
              _NotificationsSection(state: state),
            ),
            _AppearanceSection(state: state),
            _PermissionsSection(state: state),
            _section(SettingsSection.storage, _StorageSection(state: state)),
            _section(
              SettingsSection.resetCode,
              SettingsResetSection(state: state),
            ),
            ListTile(
              leading: const Icon(Icons.donut_large_outlined),
              title: Text(state.strings.updates),
              subtitle: const Text('Status, channels you follow and events.'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => UpdatesScreen(state: state),
                ),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.explore),
              title: const Text('Explore groups'),
              subtitle: const Text(
                'Public groups by category. Private groups '
                'never appear here.',
              ),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => ExploreScreen(state: state),
                ),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.admin_panel_settings),
              title: const Text('Owner dashboard'),
              subtitle: const Text(
                'Super Admin only. Counts and metadata — '
                'encrypted messages cannot be read here.',
              ),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => AdminScreen(state: state),
                ),
              ),
            ),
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
              title: Text(state.strings.helpFeedback),
              subtitle: const Text(
                'FAQ, feedback, reports, privacy, terms and app info.',
              ),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => HelpScreen(state: state)),
              ),
            ),
            ListTile(
              leading: ExcludeSemantics(
                child: Image.asset('assets/logo.png', width: 40, height: 40),
              ),
              title: Text(state.strings.about),
              subtitle: const Text(
                '${AppVersion.label} · Unlimited messages. Chats '
                'stay on your phone, unlimited, until you delete '
                'them.',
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
            ExcludeSemantics(
              child: Image.asset('assets/logo.png', width: 96, height: 96),
            ),
            const SizedBox(height: 12),
            const Text(
              'X Group',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
            ),
            const Text(
              '${AppVersion.label}\nUnlimited, encrypted group '
              'chat. Your chats live on your phone.',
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
    final username = TextEditingController(text: state.effectiveUsername ?? '');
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
            StatefulBuilder(
              builder: (context, setLocal) => TextField(
                controller: username,
                autocorrect: false,
                onChanged: (value) {
                  // Draft persists as typed, even when invalid.
                  state.saveUsernameDraft(value);
                  setLocal(() {});
                },
                decoration: InputDecoration(
                  labelText: '@username (unique)',
                  prefixText: '@',
                  errorText:
                      username.text.trim().isNotEmpty &&
                          Usernames.validate(username.text) != null
                      ? '3–20 chars: lowercase letters, digits, '
                            'dots, underscores.'
                      : null,
                  helperText: state.usernameClaiming
                      ? 'Claiming…'
                      : switch (state.usernameStatus) {
                          'saved' =>
                            'Saved — you do not need to enter it again.',
                          'pending' =>
                            'Saved on this phone — claiming when online.',
                          'taken' => 'Taken — pick another name.',
                          'invalid' => 'Saved as a draft — fix it to claim it.',
                          _ => 'Saved on this phone as soon as you type.',
                        },
                ),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera),
              title: const Text('Change photo'),
              subtitle: const Text(
                'Square-cropped to 512×512 WebP automatically. '
                'Up to 5 changes an hour.',
              ),
              onTap: () async {
                final picked = await ImagePicker().pickImage(
                  source: ImageSource.gallery,
                );
                if (picked == null || !context.mounted) return;
                final bytes = await picked.readAsBytes();
                if (!context.mounted) return;
                final crop = await showAvatarCrop(
                  context,
                  bytes,
                  title: 'Crop profile photo',
                );
                if (crop == null) return;
                final compressed = AvatarCompressor.squareAvatar(
                  bytes,
                  maxBytes: ImageTargets.profile.maxBytes,
                  crop: crop,
                );
                if (compressed == null) {
                  if (context.mounted) {
                    _snack(context, 'That file is not a photo we can read.');
                  }
                  return;
                }
                try {
                  await state.setProfilePhoto(compressed.dataUrl);
                } on StateError catch (e) {
                  if (context.mounted) _snack(context, e.message);
                  return;
                }
                if (context.mounted) {
                  _snack(
                    context,
                    'Profile photo saved '
                    '(${compressed.width}×${compressed.height} WebP, '
                    '${compressed.sizeLabel}).',
                  );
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
    if (name.text.trim().isNotEmpty) {
      try {
        await state.setDisplayName(name.text);
      } catch (e) {
        if (context.mounted) {
          _snack(context, '$e'.replaceFirst('Invalid argument(s): ', ''));
        }
        return;
      }
    }
    final wanted = username.text.trim();
    if (wanted.isNotEmpty && wanted != (state.profile.username ?? '')) {
      try {
        final claimed = await state.claimUsername(wanted);
        if (context.mounted) {
          _snack(context, state.strings.usernameSaved(claimed));
        }
      } catch (e) {
        if (context.mounted) {
          _snack(
            context,
            '$e'
                .replaceFirst('Bad state: ', '')
                .replaceFirst('Invalid argument(s): ', ''),
          );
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
      final recoveryCode = await state.changeAccountPassword(
        current.text,
        next.text,
      );
      current.clear();
      next.clear();
      if (!context.mounted) return;
      if (recoveryCode != null) {
        await showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (context) => AlertDialog(
            title: const Text('Your recovery code'),
            content: SelectableText(
              '$recoveryCode\n\nSave it somewhere safe. It is '
              'shown once and opens your encrypted backup.',
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('I saved it'),
              ),
            ],
          ),
        );
      } else {
        _snack(context, 'Password changed.');
      }
    } catch (e) {
      if (context.mounted) {
        _snack(
          context,
          '$e'
              .replaceFirst('Bad state: ', '')
              .replaceFirst('Invalid argument(s): ', ''),
        );
      }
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
    final password = TextEditingController();
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete account?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'Deletion starts a 7-day grace period: sign in '
              'within 7 days to cancel. After that the server '
              'account and encrypted backup are removed. Chats '
              'and identity on this phone stay.',
            ),
            const SizedBox(height: 12),
            TextField(
              controller: password,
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
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (sure != true || !context.mounted) return;
    try {
      await state.deleteAccount(password.text);
      password.clear();
      if (context.mounted) {
        _snack(context, 'Deletion scheduled. Sign in within 7 days to cancel.');
      }
    } catch (e) {
      if (context.mounted) {
        _snack(
          context,
          '$e'
              .replaceFirst('Bad state: ', '')
              .replaceFirst('Invalid argument(s): ', ''),
        );
      }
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
          title: const Text('Low-RAM mode'),
          subtitle: const Text(
            'Smaller pages and image cache, plain wallpaper, fewer '
            'parallel syncs, slower background checks. For older phones.',
          ),
          value: state.lowRamMode,
          onChanged: (v) {
            PaintingBinding.instance.imageCache.maximumSizeBytes = v
                ? 16 << 20
                : 64 << 20;
            if (v) PaintingBinding.instance.imageCache.clear();
            state.setLowRamMode(v);
          },
        ),
        SwitchListTile(
          title: const Text('Notification digest'),
          subtitle: const Text(
            'Batch bursts into one summary per chat '
            '(5 messages or 60 seconds)',
          ),
          value: state.digestNotifications,
          onChanged: (v) => state.setDigestNotifications(v),
        ),
        SwitchListTile(
          title: const Text('Auto-download media'),
          subtitle: const Text('Save received photos/files to this phone'),
          value: state.autoDownloadMedia,
          onChanged: (v) async {
            await state.setAutoDownloadMedia(v);
          },
        ),
        SwitchListTile(
          title: const Text('Save to gallery'),
          subtitle: const Text(
            'Photos, audio and video also save to the '
            '"X Group" album. Off keeps them only inside '
            'the app (private storage).',
          ),
          value: state.deviceFirst.saveToGallery,
          onChanged: (v) => state.setSaveToGallery(v),
        ),
        const ListTile(
          title: Text('Auto-download by network'),
          subtitle: Text(
            'Chats live on your phone. The server only relays '
            'encrypted messages, then deletes its copy once '
            'your phone has them.',
          ),
        ),
        for (final network in [
          NetworkKind.wifi,
          NetworkKind.mobile,
          NetworkKind.roaming,
        ]) ...[
          ListTile(
            title: Text(switch (network) {
              NetworkKind.wifi => 'On Wi-Fi',
              NetworkKind.roaming => 'When roaming',
              _ => 'On mobile data',
            }, style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
          for (final kind in MediaKind.values)
            SwitchListTile(
              title: Text(switch (kind) {
                MediaKind.photo => 'Photos',
                MediaKind.audio => 'Audio',
                MediaKind.video => 'Video',
                MediaKind.document => 'Documents',
              }),
              value: state.deviceFirst.shouldAutoDownload(kind, network),
              onChanged: (v) => state.setAutoDownloadCell(network, kind, v),
            ),
        ],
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
        P6StorageExtras(state: state),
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
    // Diagnostics refresh also retries the token fetch, so the
    // screen shows the live result/error, not a stale snapshot.
    await state.push?.register();
    final notif = await state.permissions.status(AppPermission.notifications);
    final enabled = await state.notifications.areEnabled();
    final battery = await state.permissions.status(AppPermission.battery);
    final unread = await state.db.totalUnread();
    if (!mounted) return;
    // Safe diagnostics: counts/states only. The old text
    // hard-coded the channel line and listed every registered
    // room id + the identity fingerprint (pushDiagnostics).
    final push = state.push;
    final who = state.effectiveUsername != null
        ? '@${state.effectiveUsername} (${state.usernameStatus})'
        : 'no @username yet';
    setState(
      () => _info =
          'Notification permission: ${notif.label}\n'
          'Notifications enabled: $enabled\n'
          '${state.notifications.channelDescription}\n'
          'Unread badge count: $unread\n'
          'Battery unrestricted: ${battery.label}\n'
          'Preview: ${state.showPreview ? 'on' : 'off'}\n'
          'Chain: token → server registration → wake → '
          'pull/decrypt → alert\n'
          '${push == null ? 'Push: not started' : push.diagnosticsLines().join('\n')}\n'
          'Last wake: ${state.lastWakeResult ?? 'none yet — close the app and have someone message you'}\n'
          'This phone identity: ${state.profile.displayName}, $who\n'
          'Note: messages sent to a different @username/identity '
          'will not wake this phone. Sign in (Account & recovery) '
          'to restore that identity here.\n'
          'Keep battery Unrestricted for X Group so alerts are '
          'not delayed. If alerts still arrive only when you '
          'open the app: phone Settings → Apps → X Group → '
          'Battery → Unrestricted, and allow background/'
          'autostart if your phone offers it (Xiaomi/Oppo/'
          'Vivo/Samsung). Force-stopping the app blocks all '
          'alerts until you open it again.',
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
          leading: const Icon(Icons.battery_saver),
          title: const Text('Allow battery unrestricted'),
          subtitle: const Text(
            'So closed-app alerts are not delayed by the phone',
          ),
          onTap: () async {
            await state.permissions.request(AppPermission.battery);
            await _load();
          },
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
    title: Text(state.strings.appearance),
    subtitle: Text(switch (state.themeMode) {
      'light' => state.strings.light,
      'dark' => state.strings.dark,
      _ => state.strings.systemDefault,
    }),
    children: [
      RadioGroup<String>(
        groupValue: state.themeMode,
        onChanged: (v) => state.setThemeMode(v ?? 'system'),
        child: Column(
          children: [
            for (final (value, label) in [
              ('system', state.strings.systemDefault),
              ('light', state.strings.light),
              ('dark', state.strings.dark),
            ])
              RadioListTile<String>(value: value, title: Text(label)),
          ],
        ),
      ),
      ListTile(
        leading: const Icon(Icons.wallpaper),
        title: Text(state.strings.wallpaper),
        subtitle: Text(state.strings.wallpaperAllChats),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Row(
          children: [
            for (final option in ChatWallpaper.values) ...[
              Expanded(
                child: Semantics(
                  button: true,
                  selected: state.chatWallpaper == option.name,
                  label: switch (option) {
                    ChatWallpaper.doodle => state.strings.wallpaperDoodle,
                    ChatWallpaper.plain => state.strings.wallpaperPlain,
                    ChatWallpaper.marigold => state.strings.wallpaperMarigold,
                  },
                  excludeSemantics: true,
                  onTap: () => state.setChatWallpaper(option.name),
                  child: InkWell(
                    key: ValueKey('settings-wallpaper-${option.name}'),
                    borderRadius: BorderRadius.circular(12),
                    onTap: () => state.setChatWallpaper(option.name),
                    child: Column(
                      children: [
                        Container(
                          height: 72,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: state.chatWallpaper == option.name
                                  ? XColors.chatGreen
                                  : Theme.of(
                                      context,
                                    ).colorScheme.outlineVariant,
                              width: state.chatWallpaper == option.name
                                  ? 2.4
                                  : 1,
                            ),
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(11),
                            child: ChatWallpaperBackground(
                              wallpaper: option,
                              child: const SizedBox.expand(),
                            ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(switch (option) {
                          ChatWallpaper.doodle => state.strings.wallpaperDoodle,
                          ChatWallpaper.plain => state.strings.wallpaperPlain,
                          ChatWallpaper.marigold =>
                            state.strings.wallpaperMarigold,
                        }, style: const TextStyle(fontSize: 13)),
                      ],
                    ),
                  ),
                ),
              ),
              if (option != ChatWallpaper.values.last)
                const SizedBox(width: 10),
            ],
          ],
        ),
      ),
      ListTile(
        leading: const Icon(Icons.language),
        title: Text(state.strings.languageLabel),
        subtitle: Text(
          state.language == 'system'
              ? state.strings.systemDefault
              : appLanguages
                        .where((l) => l.code == state.language)
                        .map((l) => '${l.nativeName} · ${l.englishName}')
                        .firstOrNull ??
                    state.language,
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () async {
          final choice = await showModalBottomSheet<String>(
            context: context,
            isScrollControlled: true,
            builder: (context) => SafeArea(
              child: ListView(
                shrinkWrap: true,
                children: [
                  ListTile(
                    title: Text(
                      state.strings.languageLabel,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    subtitle: const Text(
                      'Core screens translate now; long-tail text falls back to English/Hindi.',
                    ),
                  ),
                  ListTile(
                    title: Text(state.strings.systemDefault),
                    trailing: state.language == 'system'
                        ? const Icon(Icons.check)
                        : null,
                    onTap: () => Navigator.pop(context, 'system'),
                  ),
                  for (final l in appLanguages)
                    ListTile(
                      title: Text(l.nativeName),
                      subtitle: Text(l.englishName),
                      trailing: state.language == l.code
                          ? const Icon(Icons.check)
                          : null,
                      onTap: () => Navigator.pop(context, l.code),
                    ),
                ],
              ),
            ),
          );
          if (choice != null) await state.setLanguage(choice);
        },
      ),
      ListTile(
        leading: const Icon(Icons.text_fields),
        title: Text(state.strings.textSize),
        subtitle: Text(state.strings.textSizeHint),
      ),
      Slider(
        value: state.textScale,
        min: 0.85,
        max: 1.4,
        divisions: 11,
        label: '${(state.textScale * 100).round()}%',
        onChanged: state.setTextScale,
      ),
      P6AppearanceExtras(state: state),
    ],
  );
}

class _NotificationsSection extends StatelessWidget {
  const _NotificationsSection({required this.state});
  final AppState state;
  @override
  Widget build(BuildContext context) => ExpansionTile(
    leading: const Icon(Icons.notifications),
    title: Text(state.strings.notifications),
    children: [
      SwitchListTile(
        title: Text(state.strings.showPreview),
        value: state.showPreview,
        onChanged: state.setShowPreview,
      ),
      SwitchListTile(
        title: const Text('Smart alerts for large groups'),
        subtitle: const Text(
          'Groups with 500+ members alert only for mentions, '
          '@all and admins; the rest count as unread silently',
        ),
        // ONE toggle: two legacy keys back it
        // (smart_large_groups + mentions_only_large_groups);
        // show the effective value and write both, so a stuck
        // legacy key cannot silently override this switch.
        value: state.smartLargeGroups && state.mentionsOnlyLargeGroups,
        onChanged: (v) async {
          await state.setSmartLargeGroups(v);
          await state.setMentionsOnlyLargeGroups(v);
        },
      ),
      SwitchListTile(
        title: Text(state.strings.sound),
        value: state.notifSound,
        onChanged: state.setNotifSound,
      ),
      SwitchListTile(
        title: Text(state.strings.vibrate),
        value: state.notifVibrate,
        onChanged: state.setNotifVibrate,
      ),
      P6NotificationsExtras(state: state),
    ],
  );
}

class _PrivacySection extends StatelessWidget {
  const _PrivacySection({required this.state});
  final AppState state;
  @override
  Widget build(BuildContext context) => ListTile(
    leading: const Icon(Icons.privacy_tip),
    title: Text(state.strings.privacy),
    subtitle: Text(
      [
        if (state.appLock.enabled) 'App lock on',
        if (state.ghostMode) 'Ghost mode on',
        if (state.lockedChats.isNotEmpty)
          '${state.lockedChats.length} locked chats',
        if (!state.appLock.enabled && !state.ghostMode)
          'App lock, ghost mode, blocked, two-step',
      ].join(' · '),
    ),
    trailing: const Icon(Icons.chevron_right),
    onTap: () => Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PrivacySettingsScreen(state: state),
      ),
    ),
  );
}
