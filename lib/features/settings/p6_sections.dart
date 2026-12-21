import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../app/app_state.dart';
import '../../core/theme.dart';
import '../../data/media_store.dart';
import '../../data/models.dart';
import '../../data/p6_settings.dart';
import '../../data/proxy_config.dart';

/// Phase-6 settings sections: Chats, Appearance extras,
/// Notifications extras, Storage & data extras. Kept in one
/// file so settings_screen.dart stays readable; every control
/// writes through AppState.updateP6 (persist + enforce).

void _snack(BuildContext context, String text) {
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }
}

/// Radio-choice row: tap opens a bottom sheet, current value is
/// the subtitle. Used for every enumerated phase-6 setting.
class P6ChoiceTile extends StatelessWidget {
  const P6ChoiceTile({
    super.key,
    required this.title,
    required this.value,
    required this.options,
    required this.onChanged,
    this.icon,
    this.subtitle,
  });
  final String title;

  /// Current value key; [options] maps key -> label.
  final String value;
  final Map<String, String> options;
  final ValueChanged<String> onChanged;
  final IconData? icon;
  final String? subtitle;

  @override
  Widget build(BuildContext context) => ListTile(
    leading: icon == null ? null : Icon(icon),
    title: Text(title),
    subtitle: Text([options[value] ?? value, ?subtitle].join(' · ')),
    trailing: const Icon(Icons.chevron_right),
    onTap: () async {
      final choice = await showModalBottomSheet<String>(
        context: context,
        builder: (context) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text(
                  title,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
              for (final e in options.entries)
                ListTile(
                  title: Text(e.value),
                  trailing: e.key == value ? const Icon(Icons.check) : null,
                  onTap: () => Navigator.pop(context, e.key),
                ),
            ],
          ),
        ),
      );
      if (choice != null && choice != value) onChanged(choice);
    },
  );
}

// ---------------------------------------------------------------- Chats

class P6ChatsSection extends StatelessWidget {
  const P6ChatsSection({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final p6 = state.p6;
    return ExpansionTile(
      leading: const Icon(Icons.chat_bubble_outline),
      title: const Text('Chats'),
      subtitle: const Text('Media visibility, font, archive, backup & history'),
      children: [
        P6ChoiceTile(
          icon: Icons.photo_library_outlined,
          title: 'Media visibility',
          subtitle: 'New media in phone gallery (per-chat setting wins)',
          value: p6.mediaVisibilityDefault,
          options: const {
            'show': 'Show in gallery',
            'hide': 'Hide from gallery',
          },
          onChanged: (v) =>
              state.updateP6(p6.copyWith(mediaVisibilityDefault: v)),
        ),
        P6ChoiceTile(
          icon: Icons.font_download_outlined,
          title: 'Font',
          subtitle: 'Text size is under Appearance',
          value: p6.fontFamily,
          options: const {
            'system': 'System',
            'rounded': 'Rounded',
            'serif': 'Serif',
            'mono': 'Monospace',
          },
          onChanged: (v) => state.updateP6(p6.copyWith(fontFamily: v)),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.keyboard_return),
          title: Text(state.strings.enterIsSend),
          subtitle: const Text(
            'On: Enter sends. Off: Enter adds a new line. Hardware keyboards follow the same rule.',
          ),
          value: state.enterSend,
          onChanged: state.setEnterSend,
        ),
        SwitchListTile(
          secondary: const Icon(Icons.emoji_emotions_outlined),
          title: const Text('Sticker suggestions'),
          subtitle: const Text('Recent stickers tab in the sticker picker'),
          value: p6.stickerSuggestions,
          onChanged: (v) => state.updateP6(p6.copyWith(stickerSuggestions: v)),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.perm_media_outlined),
          title: const Text('Show recent media'),
          subtitle: const Text('Recent photos row in the attach sheet'),
          value: p6.showRecentMedia,
          onChanged: (v) => state.updateP6(p6.copyWith(showRecentMedia: v)),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.archive_outlined),
          title: const Text('Keep chats archived'),
          subtitle: const Text(
            'Archived chats stay archived when new messages arrive. '
            'Off: a new message brings the chat back.',
          ),
          value: p6.keepArchived,
          onChanged: (v) => state.updateP6(p6.copyWith(keepArchived: v)),
        ),
        const Divider(),
        P6ChoiceTile(
          icon: Icons.backup_outlined,
          title: 'Backup',
          subtitle: state.accountUsername == null
              ? 'Encrypted account backup — sign in to enable. '
                    'Chats always stay on this phone.'
              : 'Encrypted backup auto-sync. Last: '
                    '${_lastBackupLabel(state)}',
          value: p6.backupFrequency,
          options: const {
            'always': 'Always (every change)',
            'daily': 'Daily',
            'weekly': 'Weekly',
            'monthly': 'Monthly',
            'off': 'Off (manual only)',
          },
          onChanged: (v) => state.updateP6(p6.copyWith(backupFrequency: v)),
        ),
        ListTile(
          leading: const Icon(Icons.ios_share),
          title: const Text('Export chat history'),
          subtitle: const Text(
            'Plaintext JSON file (no media files, no view-once). '
            'Anyone with the file can read it — keep it private.',
          ),
          onTap: () => _export(context),
        ),
        ListTile(
          leading: const Icon(Icons.file_download_outlined),
          title: const Text('Import chat history'),
          subtitle: const Text(
            'Merge an X Group export file. Existing chats and '
            'messages are never overwritten.',
          ),
          onTap: () => _import(context),
        ),
        ListTile(
          leading: const Icon(Icons.swap_horiz),
          title: const Text('Transfer chats to a new phone'),
          subtitle: const Text(
            'Export here, import on the new phone — or sign in '
            'with your account there to restore the encrypted '
            'backup. There is no direct phone-to-phone transfer yet.',
          ),
          onTap: () => _export(context),
        ),
        ListTile(
          leading: const Icon(Icons.history),
          title: const Text('Chat history'),
          subtitle: const Text(
            'Clear all chat history on this phone. Chats, groups '
            'and your identity stay. Saved messages are kept.',
          ),
          onTap: () => _clearHistory(context),
        ),
      ],
    );
  }

  String _lastBackupLabel(AppState state) {
    final ms = int.tryParse(state.lastBackupAt ?? '');
    if (ms == null) return 'never on this phone';
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${d.day}/${d.month}/${d.year}';
  }

  Future<void> _export(BuildContext context) async {
    // All chats or one chat.
    final chats = state.chats
        .where((c) => c.kind != ChatKind.saved && !c.left)
        .toList();
    final choice = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(
              title: Text(
                'Export which chats?',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              subtitle: Text(
                'The file is plaintext. Media files and '
                'view-once messages are not included.',
              ),
            ),
            ListTile(
              leading: const Icon(Icons.forum_outlined),
              title: const Text('All chats'),
              onTap: () => Navigator.pop(context, ''),
            ),
            for (final c in chats)
              ListTile(
                title: Text(c.title),
                subtitle: Text(
                  c.kind == ChatKind.group ? 'Group' : 'Direct message',
                ),
                onTap: () => Navigator.pop(context, c.id),
              ),
          ],
        ),
      ),
    );
    if (choice == null || !context.mounted) return;
    try {
      final body = await state.exportChatHistory(
        chatId: choice.isEmpty ? null : choice,
      );
      final dir = await getTemporaryDirectory();
      final file = File(
        '${dir.path}/x-group-chat-export-'
        '${DateTime.now().millisecondsSinceEpoch}.json',
      );
      await file.writeAsString(body);
      if (!context.mounted) return;
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(file.path, mimeType: 'application/json')],
          text: 'X Group chat export (plaintext — keep private)',
        ),
      );
    } catch (e) {
      if (context.mounted) _snack(context, 'Export failed: $e');
    }
  }

  Future<void> _import(BuildContext context) async {
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json', 'txt'],
        withData: true,
      );
      final file = picked?.files.firstOrNull;
      if (file == null || !context.mounted) return;
      final bytes = file.bytes;
      final raw = bytes != null
          ? utf8.decode(bytes, allowMalformed: false)
          : file.path != null
          ? await File(file.path!).readAsString()
          : null;
      if (raw == null || !context.mounted) return;
      final result = await state.importChatHistory(raw);
      if (context.mounted) {
        _snack(
          context,
          'Imported ${result.messages} messages into '
          '${result.chats} chats '
          '(${result.skipped} already here or skipped).',
        );
      }
    } on FormatException catch (e) {
      if (context.mounted) _snack(context, e.message);
    } catch (e) {
      if (context.mounted) _snack(context, 'Import failed: $e');
    }
  }

  Future<void> _clearHistory(BuildContext context) async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Clear all chat history?'),
        content: const Text(
          'Every message and its media files will be deleted '
          'from this phone. Chats, groups, your identity and '
          'Saved messages stay. This cannot be undone, and it '
          'does not delete anything from other people\'s phones.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Clear history'),
          ),
        ],
      ),
    );
    if (sure != true || !context.mounted) return;
    final cleared = await state.clearAllChatHistory();
    if (context.mounted) {
      _snack(context, 'History cleared for $cleared chats.');
    }
  }
}

// ----------------------------------------------------------- Appearance

class P6AppearanceExtras extends StatelessWidget {
  const P6AppearanceExtras({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final p6 = state.p6;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Column(
      children: [
        ListTile(
          leading: const Icon(Icons.palette_outlined),
          title: const Text('Accent colour'),
          subtitle: const Text('Buttons, tabs and badges. Logo never changes.'),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Row(
            children: [
              for (final accent in const [
                'marigold',
                'green',
                'orange',
                'plum',
                'blue',
              ])
                Expanded(
                  child: Semantics(
                    button: true,
                    selected: p6.accent == accent,
                    label: 'Accent $accent',
                    excludeSemantics: true,
                    onTap: () => state.updateP6(p6.copyWith(accent: accent)),
                    child: InkWell(
                      key: ValueKey('settings-accent-$accent'),
                      borderRadius: BorderRadius.circular(12),
                      onTap: () => state.updateP6(p6.copyWith(accent: accent)),
                      child: Column(
                        children: [
                          Container(
                            height: 44,
                            decoration: BoxDecoration(
                              color: accentColor(accent, dark: dark),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: p6.accent == accent
                                    ? Theme.of(context).colorScheme.onSurface
                                    : Colors.transparent,
                                width: 2.4,
                              ),
                            ),
                            child: p6.accent == accent
                                ? const Icon(Icons.check, color: Colors.white)
                                : null,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            accent[0].toUpperCase() + accent.substring(1),
                            style: const TextStyle(fontSize: 12),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.contrast),
          title: const Text('High contrast'),
          subtitle: const Text('Stronger text and outlines'),
          value: p6.highContrast,
          onChanged: (v) => state.updateP6(p6.copyWith(highContrast: v)),
        ),
        P6ChoiceTile(
          icon: Icons.animation,
          title: 'Animations',
          subtitle: 'Phone reduce-motion is always honoured',
          value: p6.animations,
          options: const {'on': 'On', 'reduced': 'Reduced', 'off': 'Off'},
          onChanged: (v) => state.updateP6(p6.copyWith(animations: v)),
        ),
        P6ChoiceTile(
          icon: Icons.apps,
          title: 'App icon',
          subtitle: 'Same X Group logo, different background',
          value: p6.appIcon,
          options: const {
            'default': 'Cream (default)',
            'marigold': 'Marigold',
            'plum': 'Plum',
            'dark': 'Dark',
          },
          onChanged: (v) async {
            final ok = await state.setAppIcon(v);
            if (context.mounted) {
              _snack(
                context,
                ok
                    ? 'App icon updated. The launcher may take a '
                          'moment to show it.'
                    : 'Saved. This phone could not switch the '
                          'launcher icon automatically.',
              );
            }
          },
        ),
      ],
    );
  }
}

// -------------------------------------------------------- Notifications

class P6NotificationsExtras extends StatelessWidget {
  const P6NotificationsExtras({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final p6 = state.p6;
    return Column(
      children: [
        P6ChoiceTile(
          icon: Icons.vibration,
          title: 'Vibrate pattern',
          value: p6.vibratePattern,
          options: const {
            'default': 'Default',
            'short': 'Short',
            'long': 'Long',
          },
          onChanged: (v) => state.updateP6(p6.copyWith(vibratePattern: v)),
        ),
        P6ChoiceTile(
          icon: Icons.lightbulb_outline,
          title: 'Notification light (LED)',
          subtitle: 'Only on phones with a notification LED',
          value: p6.ledColor,
          options: const {
            'off': 'Off',
            'green': 'Green',
            'orange': 'Orange',
            'blue': 'Blue',
            'white': 'White',
          },
          onChanged: (v) => state.updateP6(p6.copyWith(ledColor: v)),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.badge_outlined),
          title: const Text('Unread badge'),
          subtitle: const Text('Unread count on the app icon / summary'),
          value: p6.badge,
          onChanged: (v) => state.updateP6(p6.copyWith(badge: v)),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.priority_high),
          title: const Text('High-priority notifications'),
          subtitle: const Text(
            'Heads-up alerts. Off: quieter, shade-only alerts.',
          ),
          value: p6.highPriority,
          onChanged: (v) => state.updateP6(p6.copyWith(highPriority: v)),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.favorite_border),
          title: const Text('Reaction notifications'),
          subtitle: const Text('When someone reacts to your message'),
          value: p6.reactionNotifications,
          onChanged: (v) =>
              state.updateP6(p6.copyWith(reactionNotifications: v)),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.donut_large),
          title: const Text('Status notifications'),
          subtitle: const Text('When a contact posts a new Status'),
          value: p6.statusNotifications,
          onChanged: (v) => state.updateP6(p6.copyWith(statusNotifications: v)),
        ),
        P6ChoiceTile(
          icon: Icons.music_note_outlined,
          title: 'Message tone',
          value: p6.messageTone,
          options: const {'default': 'Default', 'chime': 'Chime', 'pop': 'Pop'},
          onChanged: (v) => state.updateP6(p6.copyWith(messageTone: v)),
        ),
        P6ChoiceTile(
          icon: Icons.music_note,
          title: 'Status tone',
          value: p6.statusTone,
          options: const {'default': 'Default', 'chime': 'Chime', 'pop': 'Pop'},
          onChanged: (v) => state.updateP6(p6.copyWith(statusTone: v)),
        ),
        const ListTile(
          subtitle: Text(
            'Android lets you override sound, vibration and '
            'importance per channel in phone Settings — that '
            'override wins over these choices.',
          ),
        ),
      ],
    );
  }
}

// -------------------------------------------------------------- Storage

class P6StorageExtras extends StatefulWidget {
  const P6StorageExtras({super.key, required this.state});
  final AppState state;
  @override
  State<P6StorageExtras> createState() => _P6StorageExtrasState();
}

class _P6StorageExtrasState extends State<P6StorageExtras> {
  NetworkUsage _usage = const NetworkUsage();

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final usage = await widget.state.networkUsage();
    if (mounted) setState(() => _usage = usage);
  }

  Future<ProxyConfig?> _proxyDialog(BuildContext context, P6Settings p6) async {
    final host = TextEditingController(text: p6.proxyHost);
    final port = TextEditingController(
      text: p6.proxyPort == 0 ? '' : '${p6.proxyPort}',
    );
    String? error;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) => AlertDialog(
          title: const Text('Proxy'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'HTTP proxy for restricted networks. Applies to server/media/WebSocket relay traffic; MQTT remains direct fallback. No proxy is provided by X Group.',
              ),
              TextField(
                controller: host,
                autocorrect: false,
                decoration: const InputDecoration(labelText: 'Proxy host'),
              ),
              TextField(
                controller: port,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  labelText: 'Port',
                  errorText: error,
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
              onPressed: () {
                error = ProxyConfig.validate(host.text, port.text);
                if (error != null) {
                  setLocal(() {});
                  return;
                }
                Navigator.pop(context, true);
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    if (ok != true) return null;
    return ProxyConfig(
      enabled: true,
      host: host.text.trim(),
      port: int.parse(port.text.trim()),
    );
  }

  static const _capOptions = <String, String>{
    '0': 'No limit',
    '5': 'Up to 5 MB',
    '10': 'Up to 10 MB',
    '25': 'Up to 25 MB',
    '50': 'Up to 50 MB',
    '100': 'Up to 100 MB',
  };

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final p6 = state.p6;
    final since = _usage.sinceMs == 0
        ? 'since counting started'
        : 'since ${DateTime.fromMillisecondsSinceEpoch(_usage.sinceMs).day}/'
              '${DateTime.fromMillisecondsSinceEpoch(_usage.sinceMs).month}/'
              '${DateTime.fromMillisecondsSinceEpoch(_usage.sinceMs).year}';
    return Column(
      children: [
        ListTile(
          leading: const Icon(Icons.network_check),
          title: const Text('Network usage'),
          subtitle: Text(
            'Sent ${MediaStore.formatBytes(_usage.sentBytes)} '
            '(media ${MediaStore.formatBytes(_usage.sentMediaBytes)}) · '
            'Received ${MediaStore.formatBytes(_usage.receivedBytes)} '
            '(media ${MediaStore.formatBytes(_usage.receivedMediaBytes)}) '
            '$since. Counted on this phone only, approximate — '
            'never reported anywhere.',
          ),
          trailing: TextButton(
            onPressed: () async {
              await state.resetNetworkUsage();
              await _load();
            },
            child: const Text('Reset'),
          ),
        ),
        P6ChoiceTile(
          icon: Icons.high_quality_outlined,
          title: 'Media upload quality',
          subtitle: 'Photos only — files always send as-is',
          value: p6.uploadQuality,
          options: const {
            'auto': 'Auto (recommended)',
            'best': 'Best quality',
            'dataSaver': 'Data saver',
          },
          onChanged: (v) => state.updateP6(p6.copyWith(uploadQuality: v)),
        ),
        const ListTile(
          title: Text(
            'Auto-download size limit',
            style: TextStyle(fontWeight: FontWeight.w600),
          ),
          subtitle: Text(
            'Bigger media waits for your tap instead of '
            'downloading by itself.',
          ),
        ),
        P6ChoiceTile(
          title: 'On Wi-Fi',
          value: '${p6.autoDownloadMaxMbWifi}',
          options: _capOptions,
          onChanged: (v) =>
              state.updateP6(p6.copyWith(autoDownloadMaxMbWifi: int.parse(v))),
        ),
        P6ChoiceTile(
          title: 'On mobile data',
          value: '${p6.autoDownloadMaxMbMobile}',
          options: _capOptions,
          onChanged: (v) => state.updateP6(
            p6.copyWith(autoDownloadMaxMbMobile: int.parse(v)),
          ),
        ),
        const Divider(),
        SwitchListTile(
          secondary: const Icon(Icons.cloud_outlined),
          title: const Text('Cloud storage'),
          subtitle: Text(
            p6.cloudStorageEnabled
                ? 'On: encrypted identity/account backup only. Chats and media stay on this phone; server is a temporary relay.'
                : 'Off by default. Chats and media stay on this phone; server disk stays minimal.',
          ),
          value: p6.cloudStorageEnabled,
          onChanged: (v) => state.updateP6(
            p6.copyWith(
              cloudStorageEnabled: v,
              backupFrequency: v
                  ? (p6.backupFrequency == 'off'
                        ? 'always'
                        : p6.backupFrequency)
                  : 'off',
            ),
          ),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.vpn_lock_outlined),
          title: const Text('Proxy'),
          subtitle: Text(
            p6.proxyEnabled
                ? 'On: ${p6.proxyHost}:${p6.proxyPort} for HTTP/WebSocket relay traffic. MQTT stays direct as fallback.'
                : 'For restricted networks. Off by default.',
          ),
          value: p6.proxyEnabled,
          onChanged: (v) async {
            if (!v) {
              await state.updateP6(p6.copyWith(proxyEnabled: false));
              return;
            }
            final cfg = await _proxyDialog(context, p6);
            if (cfg != null) {
              await state.updateP6(
                p6.copyWith(
                  proxyEnabled: true,
                  proxyHost: cfg.host,
                  proxyPort: cfg.port,
                ),
              );
            }
          },
        ),
        if (p6.proxyHost.isNotEmpty)
          ListTile(
            leading: const Icon(Icons.settings_ethernet),
            title: const Text('Proxy settings'),
            subtitle: Text('${p6.proxyHost}:${p6.proxyPort}'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () async {
              final cfg = await _proxyDialog(context, p6);
              if (cfg != null) {
                await state.updateP6(
                  p6.copyWith(proxyHost: cfg.host, proxyPort: cfg.port),
                );
              }
            },
          ),
        P6ChoiceTile(
          title: 'When roaming',
          value: '${p6.autoDownloadMaxMbRoaming}',
          options: _capOptions,
          onChanged: (v) => state.updateP6(
            p6.copyWith(autoDownloadMaxMbRoaming: int.parse(v)),
          ),
        ),
      ],
    );
  }
}
