import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/app_state.dart';
import '../../core/theme.dart';
import '../../data/feature_gaps.dart' show chatFolders;
import '../../data/group_meta.dart';
import '../../data/member_contacts.dart';
import '../../data/models.dart';
import '../../data/permission_service.dart';
import '../group/group_avatar.dart';
import '../home/home_screen.dart' show openChat;
import '../privacy/report_dialog.dart';
import '../search/search_screen.dart';

/// Full-screen contact info (WhatsApp-style layout, X Group
/// identity): big photo, name, @username/code, Share/Search,
/// About, then every per-chat control wired to real services —
/// notifications, media visibility, encryption + safety
/// number, disappearing timer, chat lock, translate, groups
/// in common, create-group-with, add-to-groups/list/contacts,
/// report/block. Optional profile fields (bio, email, link,
/// verified, business) render only when actually present;
/// nothing is invented for a peer we know nothing about.
class ContactInfoScreen extends StatefulWidget {
  const ContactInfoScreen({
    super.key,
    required this.state,
    required this.chat,
    this.bio,
    this.email,
    this.link,
    this.verified = false,
    this.businessLabel,
    this.onGroupActions,
  });

  final AppState state;

  /// The DM chat with this person (created on member tap if
  /// needed, so per-chat controls always have a real chat).
  final Chat chat;
  final String? bio;
  final String? email;
  final String? link;
  final bool verified;

  /// e.g. 'Business Account' — only when known.
  final String? businessLabel;

  /// Admin actions for the group this profile was opened
  /// from (roles/remove/ban), kept reachable from here.
  final VoidCallback? onGroupActions;

  @override
  State<ContactInfoScreen> createState() => _ContactInfoScreenState();
}

class _ContactInfoScreenState extends State<ContactInfoScreen> {
  late Chat _chat;
  String? _safety;
  bool _identityChanged = false;
  bool _translateOn = false;
  List<Chat> _commonGroups = const [];
  bool _commonLoaded = false;

  AppState get state => widget.state;

  @override
  void initState() {
    super.initState();
    _chat = widget.chat;
    state.addListener(_reload);
    unawaited(_reload());
    unawaited(_loadCommonGroups());
  }

  @override
  void dispose() {
    state.removeListener(_reload);
    super.dispose();
  }

  Future<void> _reload() async {
    final fresh = await state.db.chat(_chat.id) ?? _chat;
    final safety = await state.safetyNumber(fresh);
    final changed = await state.identityChangedFor(fresh);
    final translate = await state.chatTranslateEnabled(fresh.id);
    if (!mounted) return;
    setState(() {
      _chat = fresh;
      _safety = safety;
      _identityChanged = changed;
      _translateOn = translate;
    });
  }

  /// Groups both of us are in, from real local rosters.
  Future<void> _loadCommonGroups() async {
    final peer = _chat.peerPubkey;
    final groups = state.chats
        .where((c) => c.kind == ChatKind.group && !c.left)
        .toList();
    final common = <Chat>[];
    if (peer != null && peer.isNotEmpty) {
      for (final group in groups) {
        try {
          final data = await state.groups.load(group.id);
          if (data.members.any((m) => m.pubkey == peer)) {
            common.add(group);
          }
        } catch (_) {
          // A group that fails to load simply isn't listed.
        }
      }
    }
    if (!mounted) return;
    setState(() {
      _commonGroups = common;
      _commonLoaded = true;
    });
  }

  void _snack(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  Future<void> _guard(Future<void> Function() action, String done) async {
    try {
      await action();
      await _reload();
      _snack(done);
    } on StateError catch (e) {
      _snack(e.message);
    } on ArgumentError catch (e) {
      _snack('${e.message}');
    } catch (_) {
      _snack('Something went wrong. Try again.');
    }
  }

  String get _profileLink => _chat.username == null
      ? 'https://x-group.is-a.dev/'
      : 'https://x-group.is-a.dev/#u=${Uri.encodeComponent(_chat.username!)}';

  Future<void> _shareProfile() => SharePlus.instance.share(
    ShareParams(
      text:
          '${_chat.title} on X Group'
          '${_chat.username != null ? ' (@${_chat.username})' : ''}\n'
          '$_profileLink',
    ),
  );

  GroupMember get _asMember => GroupMember(
    id: _chat.peerPubkey ?? _chat.id,
    name: _chat.title,
    username: _chat.username,
    code: _chat.code,
    pubkey: _chat.peerPubkey,
  );

  Future<void> _addToContacts() async {
    final perm = await state.permissions.request(AppPermission.contacts);
    if (perm.usable) {
      try {
        const channel = MethodChannel('dev.xgroup.app/contacts');
        final inserted = await channel.invokeMethod<int>('insertContacts', {
          'people': [
            {
              'name': _chat.title,
              'note': MemberContacts.noteFor(_asMember),
              'url': MemberContacts.profileUrl(_asMember),
            },
          ],
        });
        if (inserted != null && inserted > 0) {
          _snack('Added ${_chat.title} to phone contacts.');
          return;
        }
      } catch (_) {
        // Fall through to vCard.
      }
    }
    try {
      final dir = await getTemporaryDirectory();
      final file = File(
        '${dir.path}/x-group-contact-${DateTime.now().millisecondsSinceEpoch}.vcf',
      );
      await file.writeAsString(MemberContacts.vCards([_asMember]));
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(file.path, mimeType: 'text/vcard')],
          text: '${_chat.title} — X Group contact',
        ),
      );
    } catch (_) {
      _snack('Could not add to contacts here.');
    }
  }

  Future<void> _mediaSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheet) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const ListTile(title: Text('Media in this chat')),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 16),
                child: Text('Gallery visibility'),
              ),
              RadioGroup<String>(
                groupValue: _chat.mediaVisibility,
                onChanged: (v) async {
                  await state.setMediaVisibility(_chat, v!);
                  await _reload();
                  setSheet(() {});
                },
                child: Column(
                  children: [
                    for (final (value, label) in const [
                      ('default', 'Use app default'),
                      ('show', 'Show in gallery'),
                      ('hide', 'Keep only in X Group'),
                    ])
                      RadioListTile<String>(value: value, title: Text(label)),
                  ],
                ),
              ),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 16),
                child: Text('Auto-download'),
              ),
              RadioGroup<String>(
                groupValue: _chat.autoDownload,
                onChanged: (v) async {
                  await state.setChatAutoDownload(_chat, v!);
                  await _reload();
                  setSheet(() {});
                },
                child: Column(
                  children: [
                    for (final (value, label) in const [
                      ('default', 'Use app default'),
                      ('always', 'Always'),
                      ('never', 'Never — tap to download'),
                    ])
                      RadioListTile<String>(value: value, title: Text(label)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await _reload();
  }

  Future<void> _disappearSheet() async {
    final choice = await showModalBottomSheet<int>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text('Disappearing messages'),
              subtitle: Text(
                'New messages disappear after the timer. '
                'Older messages stay.',
              ),
            ),
            for (final ms in GroupMetaProtocol.disappearValues)
              ListTile(
                title: Text(GroupMetaProtocol.disappearLabel(ms)),
                trailing: _chat.disappearMs == ms
                    ? const Icon(Icons.check)
                    : null,
                onTap: () => Navigator.pop(context, ms),
              ),
          ],
        ),
      ),
    );
    if (choice == null || choice == _chat.disappearMs) return;
    await _guard(
      () => state.groups.setDisappear(_chat.id, choice),
      choice == 0
          ? 'Disappearing messages off.'
          : 'New messages will disappear after '
                '${GroupMetaProtocol.disappearLabel(choice)}.',
    );
  }

  void _encryptionSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Row(
                children: [
                  Icon(Icons.lock),
                  SizedBox(width: 10),
                  Text(
                    'Encryption',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              const Text(
                'Messages in this chat are end-to-end encrypted. '
                'Only you and this person can read them.',
              ),
              const SizedBox(height: 16),
              const Text(
                'Safety number',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              if (_identityChanged)
                const Padding(
                  padding: EdgeInsets.only(bottom: 8),
                  child: Text(
                    '⚠️ Safety number changed — confirm with this '
                    'person that this is still their device.',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
              SelectableText(
                _safety ??
                    'Waiting for their encryption key. It appears '
                        'once you exchange messages.',
                style: const TextStyle(fontFamily: 'monospace', fontSize: 16),
              ),
              const SizedBox(height: 8),
              const Text(
                'Compare it with the other person to be sure you '
                'are talking to the right device.',
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  if (_safety != null)
                    OutlinedButton.icon(
                      onPressed: () async {
                        await Clipboard.setData(ClipboardData(text: _safety!));
                        _snack('Safety number copied.');
                      },
                      icon: const Icon(Icons.copy),
                      label: const Text('Copy'),
                    ),
                  const Spacer(),
                  if (_identityChanged)
                    FilledButton(
                      onPressed: () async {
                        await state.confirmIdentity(_chat);
                        await _reload();
                        if (context.mounted) Navigator.pop(context);
                      },
                      child: const Text('Confirm identity'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _createGroupWith() async {
    final controller = TextEditingController(
      text: '${_chat.title} & ${state.profile.displayName}',
    );
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Create group with ${_chat.title}'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Group name'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('Create'),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty || !mounted) return;
    try {
      final group = await state.createGroup(name);
      // No silent add exists in X Group: the person joins via
      // the invite link, sent to them right here in the DM.
      await state.sendText(
        _chat,
        'Join the $name group on X Group\n'
        '${GroupMetaProtocol.inviteLink(group.id)}',
      );
      if (!mounted) return;
      _snack('Group created — invite sent to ${_chat.title}.');
      await openChat(context, state, group);
    } on ArgumentError catch (e) {
      _snack('${e.message}');
    } catch (_) {
      _snack('Could not create the group. Try again.');
    }
  }

  Future<void> _addToGroups() async {
    final mine = state.chats
        .where((c) => c.kind == ChatKind.group && !c.left)
        .toList();
    if (mine.isEmpty) {
      _snack('You have no groups yet — create one first.');
      return;
    }
    final commonIds = _commonGroups.map((c) => c.id).toSet();
    final picked = await showModalBottomSheet<Chat>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text('Add ${_chat.title} to a group'),
              subtitle: const Text(
                'They get the invite link in this chat and join '
                'with one tap.',
              ),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final group in mine)
                    ListTile(
                      leading: GroupAvatar(
                        name: group.title,
                        logo: group.logo,
                        radius: 20,
                      ),
                      title: Text(group.title),
                      subtitle: commonIds.contains(group.id)
                          ? const Text('Already in this group')
                          : null,
                      enabled: !commonIds.contains(group.id),
                      onTap: () => Navigator.pop(context, group),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    if (picked == null) return;
    await _guard(
      () => state.sendText(
        _chat,
        'Join the ${picked.title} group on X Group\n'
        '${GroupMetaProtocol.inviteLink(picked.id)}',
      ),
      'Invite to ${picked.title} sent to ${_chat.title}.',
    );
  }

  Future<void> _addToList() async {
    final folders = chatFolders(state.chats);
    final picked = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(title: Text('Add to list')),
            for (final folder in folders)
              ListTile(
                leading: const Icon(Icons.list),
                title: Text(folder),
                trailing: _chat.folder == folder
                    ? const Icon(Icons.check)
                    : null,
                onTap: () => Navigator.pop(context, folder),
              ),
            ListTile(
              leading: const Icon(Icons.add),
              title: const Text('New list…'),
              onTap: () => Navigator.pop(context, ''),
            ),
            if (_chat.folder != null)
              ListTile(
                leading: const Icon(Icons.remove_circle_outline),
                title: const Text('Remove from list'),
                onTap: () => Navigator.pop(context, '\x00remove'),
              ),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    if (picked == '\x00remove') {
      await _guard(
        () => state.setChatFolder(_chat, null),
        'Removed from list.',
      );
      return;
    }
    var folder = picked;
    if (folder.isEmpty) {
      final controller = TextEditingController();
      final created = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('New list'),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'List name'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, controller.text.trim()),
              child: const Text('Create'),
            ),
          ],
        ),
      );
      if (created == null || created.isEmpty) return;
      folder = created;
    }
    await _guard(
      () => state.setChatFolder(_chat, folder),
      'Added to list $folder.',
    );
  }

  @override
  Widget build(BuildContext context) {
    final strings = state.strings;
    final subtitle = [
      if (_chat.username != null) '@${_chat.username}',
      if (_chat.code != null) _chat.code!,
    ].join(' · ');
    final red = Theme.of(context).colorScheme.error;
    return Scaffold(
      body: CustomScrollView(
        slivers: [
          SliverAppBar(
            expandedHeight:
                330 +
                (MediaQuery.textScalerOf(context).scale(1) - 1).clamp(0, 1) *
                    120,
            pinned: true,
            title: Text(_chat.title),
            actions: [
              PopupMenuButton<String>(
                tooltip: strings.moreOptions,
                onSelected: (choice) {
                  if (choice == 'share') unawaited(_shareProfile());
                  if (choice == 'copy') {
                    Clipboard.setData(ClipboardData(text: _profileLink));
                    _snack('Profile link copied.');
                  }
                  if (choice == 'group') widget.onGroupActions?.call();
                },
                itemBuilder: (context) => [
                  const PopupMenuItem(
                    value: 'share',
                    child: Text('Share profile'),
                  ),
                  const PopupMenuItem(
                    value: 'copy',
                    child: Text('Copy profile link'),
                  ),
                  if (widget.onGroupActions != null)
                    const PopupMenuItem(
                      value: 'group',
                      child: Text('Group actions (roles, remove…)'),
                    ),
                ],
              ),
            ],
            flexibleSpace: FlexibleSpaceBar(
              background: SafeArea(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const SizedBox(height: 36),
                    GroupAvatar(
                      name: _chat.title,
                      logo: _chat.logo,
                      radius: 56,
                      pending: state.pendingAvatars.contains(_chat.id),
                    ),
                    const SizedBox(height: 12),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Flexible(
                            child: Text(
                              _chat.title,
                              style: const TextStyle(
                                fontSize: 24,
                                fontWeight: FontWeight.w600,
                              ),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                            ),
                          ),
                          if (widget.verified) ...[
                            const SizedBox(width: 6),
                            const Icon(
                              Icons.verified,
                              color: XColors.chatGreen,
                              semanticLabel: 'Verified',
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (subtitle.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        subtitle,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                    if (widget.businessLabel != null) ...[
                      const SizedBox(height: 2),
                      Text(
                        widget.businessLabel!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                    const SizedBox(height: 14),
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 12,
                      runSpacing: 8,
                      children: [
                        FilledButton.tonalIcon(
                          onPressed: _shareProfile,
                          icon: const Icon(Icons.share),
                          label: Text(strings.share),
                        ),
                        FilledButton.tonalIcon(
                          onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) =>
                                  SearchScreen(state: state, chatId: _chat.id),
                            ),
                          ),
                          icon: const Icon(Icons.search),
                          label: Text(strings.search),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
          SliverList.list(
            children: [
              if (widget.bio != null && widget.bio!.isNotEmpty)
                ListTile(
                  leading: const Icon(Icons.info_outline),
                  title: Text(widget.bio!),
                  subtitle: const Text('About'),
                ),
              if (widget.email != null && widget.email!.isNotEmpty)
                ListTile(
                  leading: const Icon(Icons.mail_outline),
                  title: Text(widget.email!),
                  onTap: () => launchUrl(
                    Uri(scheme: 'mailto', path: widget.email),
                    mode: LaunchMode.externalApplication,
                  ),
                ),
              if (widget.link != null && widget.link!.isNotEmpty)
                ListTile(
                  leading: const Icon(Icons.link),
                  title: Text(widget.link!),
                  onTap: () => launchUrl(
                    Uri.parse(widget.link!),
                    mode: LaunchMode.externalApplication,
                  ),
                ),
              if (widget.businessLabel != null)
                ListTile(
                  leading: const Icon(Icons.storefront_outlined),
                  title: Text(widget.businessLabel!),
                  subtitle: const Text('This account is a business account'),
                ),
              ListTile(
                leading: const Icon(Icons.person_add_outlined),
                title: const Text('Add to contacts'),
                onTap: _addToContacts,
              ),
              const Divider(),
              SwitchListTile(
                secondary: const Icon(Icons.notifications_outlined),
                title: Text(strings.notifications),
                subtitle: Text(
                  _chat.muted ? 'Muted for this chat' : 'On for this chat',
                ),
                value: !_chat.muted,
                onChanged: (value) => unawaited(
                  _guard(
                    () => state.setChatMuted(_chat, !value),
                    value
                        ? 'Notifications on for this chat.'
                        : 'Notifications muted for this chat.',
                  ),
                ),
              ),
              ListTile(
                leading: const Icon(Icons.photo_library_outlined),
                title: const Text('Media visibility'),
                subtitle: Text(switch (_chat.mediaVisibility) {
                  'show' => 'Show in gallery',
                  'hide' => 'Keep only in X Group',
                  _ => 'Use app default',
                }),
                trailing: const Icon(Icons.chevron_right),
                onTap: _mediaSheet,
              ),
              ListTile(
                leading: const Icon(Icons.lock_outline),
                title: Text(strings.encryption),
                subtitle: const Text(
                  'Messages are end-to-end encrypted. '
                  'Tap for the safety number.',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: _encryptionSheet,
              ),
              ListTile(
                leading: const Icon(Icons.timer_outlined),
                title: const Text('Disappearing messages'),
                subtitle: Text(
                  GroupMetaProtocol.disappearLabel(_chat.disappearMs),
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: _disappearSheet,
              ),
              SwitchListTile(
                secondary: const Icon(Icons.lock_person_outlined),
                title: Text(strings.chatLock),
                subtitle: Text(
                  _chat.lockedChat
                      ? 'Hidden behind your PIN in Locked chats'
                      : state.appLock.hasPin
                      ? 'Lock and hide this chat on this device'
                      : 'Set an app PIN first (Settings > Privacy)',
                ),
                value: _chat.lockedChat,
                onChanged: (value) => unawaited(
                  _guard(
                    () => state.setChatLocked(_chat, value),
                    value
                        ? 'Chat locked — find it in Locked chats.'
                        : 'Chat unlocked.',
                  ),
                ),
              ),
              ListTile(
                leading: const Icon(Icons.description_outlined),
                title: const Text('Transcripts'),
                subtitle: const Text(
                  'Voice-note transcripts are not available on '
                  'this phone yet',
                ),
                onTap: () => _snack(
                  'Transcripts need on-device speech recognition '
                  'for voice notes, which this phone does not '
                  'offer yet. Nothing is sent to a server.',
                ),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.translate),
                title: Text(strings.translateMessages),
                subtitle: const Text(
                  'Show Hindi/English translation under incoming '
                  'messages, translated on this phone only',
                ),
                value: _translateOn,
                onChanged: (value) => unawaited(
                  _guard(
                    () => state.setChatTranslate(_chat, value),
                    value
                        ? 'Translation on for this chat.'
                        : 'Translation off for this chat.',
                  ),
                ),
              ),
              const Divider(),
              ListTile(
                title: Text(
                  _commonLoaded && _commonGroups.isEmpty
                      ? 'No groups in common'
                      : '${_commonGroups.length} group(s) in common',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              for (final group in _commonGroups)
                ListTile(
                  leading: GroupAvatar(
                    name: group.title,
                    logo: group.logo,
                    radius: 20,
                  ),
                  title: Text(group.title),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => openChat(context, state, group),
                ),
              ListTile(
                leading: const CircleAvatar(child: Icon(Icons.group_add)),
                title: Text('Create group with ${_chat.title}'),
                onTap: _createGroupWith,
              ),
              ListTile(
                leading: const CircleAvatar(child: Icon(Icons.groups)),
                title: const Text('Add to groups'),
                subtitle: Text('Add this contact to groups you are in'),
                onTap: _addToGroups,
              ),
              ListTile(
                leading: const CircleAvatar(child: Icon(Icons.playlist_add)),
                title: const Text('Add to list'),
                subtitle: Text(
                  _chat.folder == null
                      ? 'File this chat under a Home list'
                      : 'In list: ${_chat.folder}',
                ),
                onTap: _addToList,
              ),
              if (widget.onGroupActions != null)
                ListTile(
                  leading: const Icon(Icons.admin_panel_settings_outlined),
                  title: const Text('Group actions'),
                  subtitle: const Text('Roles, remove, ban in this group'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: widget.onGroupActions,
                ),
              const Divider(),
              ListTile(
                leading: Icon(Icons.report_outlined, color: red),
                title: Text(
                  widget.businessLabel != null
                      ? 'Report business'
                      : strings.report,
                  style: TextStyle(color: red),
                ),
                onTap: () async {
                  await showReportDialog(context, state, chat: _chat);
                  await _reload();
                },
              ),
              ListTile(
                leading: Icon(Icons.block, color: red),
                title: Text(
                  state.isBlockedChat(_chat)
                      ? 'Unblock'
                      : widget.businessLabel != null
                      ? 'Block business'
                      : 'Block',
                  style: TextStyle(color: red),
                ),
                onTap: () async {
                  await confirmBlock(context, state, _chat);
                  await _reload();
                },
              ),
              const SizedBox(height: 24),
            ],
          ),
        ],
      ),
    );
  }
}
