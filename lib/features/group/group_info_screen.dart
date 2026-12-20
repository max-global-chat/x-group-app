import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:open_filex/open_filex.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../../app/app_state.dart';
import '../../core/theme.dart';
import '../../data/database.dart';
import '../../data/group_meta.dart';
import '../../data/group_roles.dart';
import '../../data/group_service.dart';
import '../../data/image_compressor.dart';
import '../../data/media_store.dart';
import '../../data/models.dart';
import '../home/home_screen.dart';
import '../privacy/report_dialog.dart';
import '../search/search_screen.dart';
import 'avatar_crop.dart';
import 'group_avatar.dart';

/// WhatsApp-style group info: collapsing header (photo, name,
/// member count, description), Share/Search pills, sticky
/// Members / Media / Settings tabs. Everything edits through
/// GroupService so changes publish on the PWA meta protocol.
class GroupInfoScreen extends StatefulWidget {
  const GroupInfoScreen({super.key, required this.state, required this.chat});
  final AppState state;
  final Chat chat;

  @override
  State<GroupInfoScreen> createState() => _GroupInfoScreenState();
}

class _GroupInfoScreenState extends State<GroupInfoScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  GroupInfoData? _data;
  bool _loadFailed = false;
  String _memberQuery = '';
  int _memberPages = 1;
  final _memberSearchFocus = FocusNode();

  AppState get state => widget.state;
  String get roomId => widget.chat.id;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 3, vsync: this);
    state.addListener(_load);
    unawaited(_load());
  }

  @override
  void dispose() {
    state.removeListener(_load);
    _tabs.dispose();
    _memberSearchFocus.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final data = await state.groups.load(roomId);
      if (mounted) {
        setState(() {
          _data = data;
          _loadFailed = false;
        });
      }
    } catch (_) {
      // Do not silently pop: the user may just need a retry, and
      // a vanished screen with no explanation reads as a crash.
      if (mounted && _data == null) setState(() => _loadFailed = true);
    }
  }

  void _snack(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  Future<void> _guard(Future<void> Function() action, String done) async {
    try {
      await action();
      await _load();
      _snack(done);
    } on StateError catch (e) {
      _snack(e.message);
    } on ArgumentError catch (e) {
      _snack('${e.message}');
    } catch (_) {
      _snack('Something went wrong. Try again.');
    }
  }

  String get _inviteLink => GroupMetaProtocol.inviteLink(roomId);

  Future<void> _shareInvite() async {
    if (_data?.isFull ?? false) {
      _snack(
        'This group is full at 5,000 members — the invite link '
        'will not admit anyone new until someone leaves.',
      );
      return;
    }
    final name = _data?.chat.title ?? widget.chat.title;
    await SharePlus.instance.share(
      ShareParams(text: 'Join the $name group on X Group\n$_inviteLink'),
    );
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    if (data == null) {
      final strings = state.strings;
      return Scaffold(
        appBar: AppBar(title: Text(widget.chat.title)),
        body: Center(
          child: _loadFailed
              ? Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        strings.groupInfoLoadError,
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 16),
                      FilledButton(
                        onPressed: _load,
                        child: Text(strings.retry),
                      ),
                    ],
                  ),
                )
              : Semantics(liveRegion: true, child: Text(strings.loading)),
        ),
      );
    }
    final chat = data.chat;
    return Scaffold(
      body: NestedScrollView(
        headerSliverBuilder: (context, innerBoxIsScrolled) => [
          SliverAppBar(
            // Grow with text scale so name/description/buttons
            // are not clipped at 2x.
            expandedHeight:
                340 +
                (MediaQuery.textScalerOf(context).scale(1) - 1).clamp(0, 1) *
                    160,
            pinned: true,
            forceElevated: innerBoxIsScrolled,
            title: innerBoxIsScrolled ? Text(chat.title) : null,
            flexibleSpace: FlexibleSpaceBar(
              background: SafeArea(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const SizedBox(height: 40),
                    GroupAvatar(
                      name: chat.title,
                      logo: chat.logo,
                      radius: 52,
                      pending: state.pendingAvatars.contains(chat.id),
                    ),
                    const SizedBox(height: 12),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: Text(
                        chat.title,
                        style: const TextStyle(
                          fontSize: 24,
                          fontWeight: FontWeight.w600,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${state.strings.group} · '
                      '${state.strings.memberCountLabel(data.memberCount)}',
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 8),
                    InkWell(
                      onTap: () => _editDescription(data),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 32),
                        child: Text(
                          data.description?.text ?? 'Add group description',
                          style: TextStyle(
                            color: data.description == null
                                ? XColors.chatGreen
                                : null,
                          ),
                          textAlign: TextAlign.center,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 12,
                      runSpacing: 8,
                      children: [
                        FilledButton.tonalIcon(
                          style: FilledButton.styleFrom(
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(24),
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 22,
                              vertical: 12,
                            ),
                          ),
                          onPressed: _shareInvite,
                          icon: const Icon(Icons.share),
                          label: Text(state.strings.share),
                        ),
                        FilledButton.tonalIcon(
                          style: FilledButton.styleFrom(
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(24),
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 22,
                              vertical: 12,
                            ),
                          ),
                          onPressed: () {
                            _tabs.animateTo(0);
                            _memberSearchFocus.requestFocus();
                          },
                          icon: const Icon(Icons.search),
                          label: Text(state.strings.search),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
          SliverPersistentHeader(
            pinned: true,
            delegate: _TabBarDelegate(
              TabBar(
                controller: _tabs,
                tabs: [
                  Tab(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(state.strings.members),
                        if (data.pending.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Badge(label: Text('${data.pending.length}')),
                        ],
                      ],
                    ),
                  ),
                  Tab(text: state.strings.media),
                  Tab(text: state.strings.settings),
                ],
              ),
            ),
          ),
        ],
        body: TabBarView(
          controller: _tabs,
          children: [
            _membersTab(data),
            _MediaTab(
              state: state,
              data: data,
              onChanged: _load,
              snack: _snack,
            ),
            _settingsTab(data),
          ],
        ),
      ),
    );
  }

  // ---- Members tab ----

  Widget _membersTab(GroupInfoData data) {
    final query = _memberQuery.trim().toLowerCase();
    final filtered = data.members.where((m) {
      if (query.isEmpty) return true;
      return m.name.toLowerCase().contains(query) ||
          (m.username ?? '').toLowerCase().contains(query) ||
          (m.code ?? '').toLowerCase().contains(query);
    }).toList();
    // Paginated + virtualized: 50 rows per page, ListView.builder
    // only builds on-screen rows even in a 5,000-member group.
    final visible = filtered
        .take(_memberPages * GroupCap.memberPageSize)
        .toList();
    final header = <Widget>[
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        child: Text(
          '${data.memberCount} members',
          style: Theme.of(context).textTheme.titleSmall,
        ),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: TextField(
          focusNode: _memberSearchFocus,
          decoration: const InputDecoration(
            hintText: 'Search members',
            prefixIcon: Icon(Icons.search),
            isDense: true,
          ),
          onChanged: (value) => setState(() {
            _memberQuery = value;
            _memberPages = 1;
          }),
        ),
      ),
      ListTile(
        leading: const CircleAvatar(child: Icon(Icons.person_add)),
        title: const Text('Add members'),
        subtitle: Text(
          data.isFull
              ? 'This group is full at 5,000 members — no one '
                    'new can be added until someone leaves.'
              : data.safety.approveJoin
              ? 'Share the invite link — new members need admin approval'
              : 'Share the invite link — anyone with it can join',
        ),
        onTap: data.isFull
            ? () => _snack('This group is full at 5,000 members.')
            : () => _addMembersSheet(data),
      ),
      if (data.pending.isNotEmpty && data.can(GroupPerm.approveMembers))
        ListTile(
          leading: Badge(
            label: Text('${data.pending.length}'),
            child: const CircleAvatar(child: Icon(Icons.how_to_reg)),
          ),
          title: const Text('Pending requests'),
          subtitle: Text('${data.pending.length} waiting for approval'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _pendingSheet(data),
        ),
      if (data.held.isNotEmpty)
        ListTile(
          leading: Badge(
            label: Text('${data.held.length}'),
            child: const CircleAvatar(child: Icon(Icons.pending_actions)),
          ),
          title: const Text('Held messages'),
          subtitle: Text('${data.held.length} waiting for moderator approval'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _heldSheet(data),
        ),
      if (data.bannedMembers.isNotEmpty && data.can(GroupPerm.banMembers))
        ListTile(
          leading: const CircleAvatar(child: Icon(Icons.block)),
          title: const Text('Banned members'),
          subtitle: Text('${data.bannedMembers.length} banned'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _bannedSheet(data),
        ),
      const Divider(),
    ];
    final footer = <Widget>[
      if (filtered.length > visible.length)
        ListTile(
          title: Text(
            'Show more members '
            '(${visible.length} of ${filtered.length})',
          ),
          trailing: const Icon(Icons.expand_more),
          onTap: () => setState(() => _memberPages++),
        ),
      const Divider(),
      ListTile(
        leading: const Icon(Icons.history),
        title: const Text('View member changes'),
        onTap: () => _memberChangesSheet(data),
      ),
      if (data.can(GroupPerm.viewAudit))
        ListTile(
          leading: const Icon(Icons.fact_check),
          title: const Text('Audit log'),
          subtitle: const Text('Roles, removals, bans and settings'),
          onTap: () => _auditSheet(data),
        ),
      const Padding(
        padding: EdgeInsets.all(16),
        child: Text(
          'Members shown are people this phone has seen in the '
          'group. There is no server roster.',
          style: TextStyle(fontSize: 12),
        ),
      ),
    ];
    return ListView.builder(
      padding: EdgeInsets.zero,
      itemCount: header.length + visible.length + footer.length,
      itemBuilder: (context, i) {
        if (i < header.length) return header[i];
        final memberIndex = i - header.length;
        if (memberIndex < visible.length) {
          return _memberRow(data, visible[memberIndex]);
        }
        return footer[memberIndex - visible.length];
      },
    );
  }

  Widget _memberRow(GroupInfoData data, GroupMember member) {
    final online = !member.isMe && state.isMemberOnline(roomId, member.id);
    final subtitle = [
      if (online) 'online',
      if (member.username != null && member.username!.isNotEmpty)
        '@${member.username}',
      if (member.code != null && member.code!.isNotEmpty) member.code!,
      if (member.country.isNotEmpty) GroupMetaProtocol.flagFor(member.country),
    ].join(' · ');
    return ListTile(
      leading: Stack(
        children: [
          GroupAvatar(name: member.name, radius: 24),
          if (online)
            Positioned(
              right: 0,
              bottom: 0,
              child: Container(
                width: 12,
                height: 12,
                decoration: BoxDecoration(
                  color: Colors.green,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: Theme.of(context).scaffoldBackgroundColor,
                    width: 2,
                  ),
                ),
              ),
            ),
        ],
      ),
      title: Text(member.isMe ? 'You' : member.name),
      subtitle: subtitle.isEmpty ? null : Text(subtitle),
      trailing: member.role != 'member'
          ? Chip(
              label: Text(GroupRoleX.parse(member.role).label),
              visualDensity: VisualDensity.compact,
              backgroundColor: XColors.sendGreen.withValues(alpha: 0.22),
            )
          : null,
      onTap: () => _memberSheet(data, member),
    );
  }

  Future<void> _memberSheet(GroupInfoData data, GroupMember member) async {
    final actor = data.myEntry;
    final target = GroupRoles.entryOf(data.meta, member.id);
    final bootstrap = data.roles.isEmpty;
    bool canSet(GroupRole role) => GroupRoles.canSetRole(
      actor: actor,
      target: target,
      nextRole: role,
      bootstrap: bootstrap,
      targetIsActor: member.isMe,
    );
    final canRemove = GroupRoles.canModerateMember(
      actor: actor,
      target: target,
      perm: GroupPerm.removeMembers,
    );
    final canBan = GroupRoles.canModerateMember(
      actor: actor,
      target: target,
      perm: GroupPerm.banMembers,
    );
    final banned = data.safety.isBanned(member.id);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: GroupAvatar(name: member.name, radius: 28),
                title: Text(member.isMe ? 'You' : member.name),
                subtitle: Text(
                  [
                    if (member.username != null) '@${member.username}',
                    if (member.code != null) member.code!,
                    if (member.country.isNotEmpty)
                      GroupMetaProtocol.flagFor(member.country),
                    target.role.label,
                    if (banned) 'Banned',
                  ].join(' · '),
                ),
              ),
              if (!member.isMe && member.pubkey != null)
                ListTile(
                  leading: const Icon(Icons.chat_bubble_outline),
                  title: const Text('Message'),
                  onTap: () async {
                    Navigator.pop(context);
                    final chat = await state.openDm(
                      Person(
                        pubkey: member.pubkey!,
                        name: member.name,
                        username: member.username,
                        code: member.code,
                        country: member.country,
                      ),
                    );
                    if (context.mounted) await openChat(context, state, chat);
                  },
                ),
              if (bootstrap && member.isMe)
                ListTile(
                  leading: const Icon(Icons.workspace_premium),
                  title: const Text('Become group owner'),
                  subtitle: const Text('No owner yet — claim ownership'),
                  onTap: () {
                    Navigator.pop(context);
                    unawaited(
                      _guard(
                        () => state.groups.setRole(
                          roomId,
                          member,
                          GroupRole.owner,
                        ),
                        'You are now the group owner.',
                      ),
                    );
                  },
                ),
              for (final role in [
                GroupRole.coAdmin,
                GroupRole.moderator,
                GroupRole.member,
              ])
                if (!bootstrap && target.role != role && canSet(role))
                  ListTile(
                    leading: Icon(switch (role) {
                      GroupRole.coAdmin => Icons.admin_panel_settings,
                      GroupRole.moderator => Icons.shield,
                      _ => Icons.person_outline,
                    }),
                    title: Text(switch (role) {
                      GroupRole.coAdmin => 'Make co-admin',
                      GroupRole.moderator => 'Make moderator',
                      _ => 'Remove role (member)',
                    }),
                    onTap: () {
                      Navigator.pop(context);
                      unawaited(
                        _guard(
                          () => state.groups.setRole(roomId, member, role),
                          '${member.name} is now ${role.label}.',
                        ),
                      );
                    },
                  ),
              if (!bootstrap &&
                  actor.role == GroupRole.owner &&
                  !member.isMe &&
                  target.role != GroupRole.owner)
                ListTile(
                  leading: const Icon(Icons.workspace_premium),
                  title: const Text('Transfer ownership'),
                  subtitle: const Text(
                    'They become owner; you become co-admin',
                  ),
                  onTap: () async {
                    Navigator.pop(context);
                    final ok = await _confirm(
                      'Transfer ownership?',
                      '${member.name} becomes the group owner and '
                          'you become a co-admin. Only they can '
                          'transfer it back.',
                      'Transfer',
                    );
                    if (ok) {
                      await _guard(
                        () => state.groups.setRole(
                          roomId,
                          member,
                          GroupRole.owner,
                        ),
                        '${member.name} is now the group owner.',
                      );
                    }
                  },
                ),
              if ((target.role == GroupRole.coAdmin ||
                      target.role == GroupRole.moderator) &&
                  (actor.role == GroupRole.owner ||
                      (actor.can(GroupPerm.manageRoles) &&
                          actor.role.rank > target.role.rank)))
                ListTile(
                  leading: const Icon(Icons.tune),
                  title: const Text('Custom permissions'),
                  subtitle: Text(
                    target.perms == null
                        ? 'Using ${target.role.label} defaults'
                        : '${target.perms!.length} permissions granted',
                  ),
                  onTap: () {
                    Navigator.pop(context);
                    unawaited(_permissionsSheet(data, member, target));
                  },
                ),
              if (canRemove && !banned)
                ListTile(
                  leading: const Icon(Icons.person_remove),
                  title: const Text('Remove from group'),
                  subtitle: const Text('They can rejoin with the link'),
                  onTap: () async {
                    Navigator.pop(context);
                    final ok = await _confirm(
                      'Remove ${member.name}?',
                      'They will stop receiving messages here and '
                          'can rejoin with the invite link.',
                      'Remove',
                    );
                    if (ok) {
                      await _guard(
                        () => state.groups.removeMember(roomId, member),
                        '${member.name} removed.',
                      );
                    }
                  },
                ),
              if (canBan && !banned)
                ListTile(
                  leading: Icon(
                    Icons.block,
                    color: Theme.of(context).colorScheme.error,
                  ),
                  title: const Text('Ban from group'),
                  subtitle: const Text(
                    'The invite link stops working for them',
                  ),
                  onTap: () async {
                    Navigator.pop(context);
                    final ok = await _confirm(
                      'Ban ${member.name}?',
                      'They cannot rejoin until unbanned.',
                      'Ban',
                    );
                    if (ok) {
                      await _guard(
                        () => state.groups.banMember(roomId, member),
                        '${member.name} banned.',
                      );
                    }
                  },
                ),
              if (banned && data.can(GroupPerm.banMembers))
                ListTile(
                  leading: const Icon(Icons.lock_open),
                  title: const Text('Unban'),
                  onTap: () {
                    Navigator.pop(context);
                    unawaited(
                      _guard(
                        () => state.groups.unbanMember(roomId, member),
                        '${member.name} unbanned.',
                      ),
                    );
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _permissionsSheet(
    GroupInfoData data,
    GroupMember member,
    RoleEntry target,
  ) async {
    final selected = {...target.effectivePerms};
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheetState) => SafeArea(
          child: SizedBox(
            height: MediaQuery.sizeOf(context).height * 0.75,
            child: Column(
              children: [
                ListTile(
                  title: Text('${member.name} — permissions'),
                  subtitle: Text('${target.role.label} · untick to restrict'),
                ),
                Expanded(
                  child: ListView(
                    children: [
                      for (final perm in GroupPerm.all)
                        CheckboxListTile(
                          title: Text(GroupPerm.labels[perm] ?? perm),
                          value: selected.contains(perm),
                          onChanged: (value) => setSheetState(() {
                            if (value == true) {
                              selected.add(perm);
                            } else {
                              selected.remove(perm);
                            }
                          }),
                        ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(
                    children: [
                      TextButton(
                        onPressed: () {
                          Navigator.pop(context);
                          unawaited(
                            _guard(
                              () => state.groups.setRole(
                                roomId,
                                member,
                                target.role,
                                clearPerms: true,
                              ),
                              'Default permissions restored.',
                            ),
                          );
                        },
                        child: const Text('Use defaults'),
                      ),
                      const Spacer(),
                      FilledButton(
                        onPressed: () {
                          Navigator.pop(context);
                          unawaited(
                            _guard(
                              () => state.groups.setRole(
                                roomId,
                                member,
                                target.role,
                                perms: selected.toList(),
                              ),
                              'Permissions updated.',
                            ),
                          );
                        },
                        child: const Text('Save'),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _heldSheet(GroupInfoData data) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(context).height * 0.7,
          child: Column(
            children: [
              const ListTile(
                title: Text('Held messages'),
                subtitle: Text(
                  'Auto-moderation held these on this phone. '
                  'Approve to show them in the group here.',
                ),
              ),
              Expanded(
                child: ListView.builder(
                  itemCount: data.held.length,
                  itemBuilder: (context, i) {
                    final held = data.held[i];
                    return ListTile(
                      leading: GroupAvatar(name: held.sender, radius: 24),
                      title: Text(held.sender),
                      subtitle: Text(
                        '${held.reason}\n'
                        '${held.body.isEmpty ? (held.mediaName ?? '') : held.body}',
                      ),
                      isThreeLine: true,
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            icon: const Icon(
                              Icons.check_circle,
                              color: Colors.green,
                            ),
                            tooltip: 'Approve',
                            onPressed: () {
                              Navigator.pop(context);
                              unawaited(
                                _guard(
                                  () => state.groups.approveHeld(roomId, held),
                                  'Message approved.',
                                ),
                              );
                            },
                          ),
                          IconButton(
                            icon: const Icon(Icons.cancel, color: Colors.red),
                            tooltip: 'Reject',
                            onPressed: () {
                              Navigator.pop(context);
                              unawaited(
                                _guard(
                                  () => state.groups.rejectHeld(roomId, held),
                                  'Message rejected.',
                                ),
                              );
                            },
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _bannedSheet(GroupInfoData data) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(title: Text('Banned members')),
            for (final member in data.bannedMembers)
              ListTile(
                leading: GroupAvatar(name: member.name, radius: 24),
                title: Text(member.name),
                trailing: TextButton(
                  onPressed: () {
                    Navigator.pop(context);
                    unawaited(
                      _guard(
                        () => state.groups.unbanMember(roomId, member),
                        '${member.name} unbanned.',
                      ),
                    );
                  },
                  child: const Text('Unban'),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _auditSheet(GroupInfoData data) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(context).height * 0.7,
          child: Column(
            children: [
              const ListTile(
                title: Text('Audit log'),
                subtitle: Text('Shared moderation history for this group'),
              ),
              Expanded(
                child: data.audit.isEmpty
                    ? const Center(child: Text('No entries yet.'))
                    : ListView.builder(
                        itemCount: data.audit.length,
                        itemBuilder: (context, i) {
                          final entry = data.audit[i];
                          final when = DateTime.fromMillisecondsSinceEpoch(
                            entry.at,
                          );
                          return ListTile(
                            leading: const Icon(Icons.fact_check_outlined),
                            title: Text(entry.label),
                            subtitle: Text(
                              '${when.day}/${when.month}/${when.year} '
                              '${when.hour}:${when.minute.toString().padLeft(2, '0')}',
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _addMembersSheet(GroupInfoData data) async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text('Add members'),
              subtitle: Text(
                'Groups have no server roster — people join with '
                'the invite link or QR code.',
              ),
            ),
            ListTile(
              leading: const Icon(Icons.person_add_alt),
              title: const Text('Invite a person'),
              subtitle: const Text(
                'Sends them the invite link in a DM — they tap '
                'Join Now',
              ),
              onTap: () {
                Navigator.pop(context);
                unawaited(_invitePersonSheet());
              },
            ),
            ListTile(
              leading: const Icon(Icons.share),
              title: const Text('Share invite link'),
              onTap: () {
                Navigator.pop(context);
                unawaited(_shareInvite());
              },
            ),
            ListTile(
              leading: const Icon(Icons.link),
              title: const Text('Copy invite link'),
              subtitle: Text(_inviteLink),
              onTap: () async {
                await Clipboard.setData(ClipboardData(text: _inviteLink));
                if (context.mounted) Navigator.pop(context);
                _snack('Invite link copied.');
              },
            ),
            ListTile(
              leading: const Icon(Icons.qr_code),
              title: const Text('Invite QR code'),
              onTap: () {
                Navigator.pop(context);
                _showQr(data);
              },
            ),
            ListTile(
              leading: const Icon(Icons.search),
              title: const Text('Find people'),
              subtitle: const Text('Search by name, @username or code'),
              onTap: () {
                Navigator.pop(context);
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => SearchScreen(state: state),
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  /// Invite by person: search people, then DM them the
  /// invite link (AppState.invitePersonToGroup). There is
  /// no server roster to silently add someone — joining is
  /// always their tap, approval groups included.
  Future<void> _invitePersonSheet() async {
    final group = _data?.chat ?? widget.chat;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) {
        var query = '';
        var results = const <Person>[];
        var searching = false;
        String? error;
        Timer? debounce;
        return StatefulBuilder(
          builder: (context, setSheetState) => SafeArea(
            child: Padding(
              padding: EdgeInsets.only(
                left: 16,
                right: 16,
                top: 16,
                bottom: MediaQuery.viewInsetsOf(context).bottom + 16,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Invite a person',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'They get the invite link in a DM and tap '
                    'Join Now. Nobody is added silently.',
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    autofocus: true,
                    decoration: const InputDecoration(
                      hintText: 'Name, @username or code',
                      prefixIcon: Icon(Icons.search),
                      isDense: true,
                    ),
                    onChanged: (value) {
                      query = value;
                      debounce?.cancel();
                      if (value.trim().length < 2) {
                        setSheetState(() {
                          results = const [];
                          error = null;
                          searching = false;
                        });
                        return;
                      }
                      debounce = Timer(
                        const Duration(milliseconds: 350),
                        () async {
                          setSheetState(() => searching = true);
                          try {
                            final found = await state.api.searchPeople(value);
                            if (query != value) return;
                            setSheetState(() {
                              results = found;
                              error = null;
                              searching = false;
                            });
                          } catch (_) {
                            if (query != value) return;
                            setSheetState(() {
                              error =
                                  'Search failed. Check your '
                                  'connection and try again.';
                              searching = false;
                            });
                          }
                        },
                      );
                    },
                  ),
                  if (searching) ...[
                    const SizedBox(height: 12),
                    const LinearProgressIndicator(),
                  ],
                  if (error != null) ...[
                    const SizedBox(height: 12),
                    Text(error!),
                  ],
                  if (!searching &&
                      query.trim().length >= 2 &&
                      results.isEmpty &&
                      error == null) ...[
                    const SizedBox(height: 12),
                    const Text(
                      'No one found. They may not be findable '
                      'in people search — share the invite '
                      'link instead.',
                    ),
                  ],
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      children: [
                        for (final person in results)
                          ListTile(
                            leading: GroupAvatar(
                              name: person.displayName,
                              radius: 20,
                            ),
                            title: Text(person.displayName),
                            subtitle: Text(
                              [
                                if (person.username != null)
                                  '@${person.username}',
                                if (person.code != null) person.code!,
                              ].join(' · '),
                            ),
                            trailing: const Icon(Icons.send),
                            onTap: () async {
                              Navigator.pop(sheetContext);
                              await _guard(
                                () => state
                                    .invitePersonToGroup(group, person)
                                    .then((_) {}),
                                'Invite sent to '
                                '${person.displayName} — they '
                                'tap Join Now to enter.',
                              );
                            },
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _pendingSheet(GroupInfoData data) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text('Pending requests'),
              subtitle: Text('Approve people waiting to join this group.'),
            ),
            for (final request in data.pending)
              ListTile(
                leading: GroupAvatar(name: request.name, radius: 24),
                title: Text(request.name),
                subtitle: Text(
                  [
                    if (request.code != null) request.code!,
                    if (request.country.isNotEmpty)
                      GroupMetaProtocol.flagFor(request.country),
                  ].join(' · '),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.check_circle, color: Colors.green),
                      tooltip: 'Approve',
                      onPressed: () {
                        Navigator.pop(context);
                        unawaited(
                          _guard(
                            () => state.groups.decideJoinRequest(
                              roomId,
                              request,
                              approve: true,
                            ),
                            '${request.name} approved — they can join now.',
                          ),
                        );
                      },
                    ),
                    IconButton(
                      icon: const Icon(Icons.cancel, color: Colors.red),
                      tooltip: 'Decline',
                      onPressed: () {
                        Navigator.pop(context);
                        unawaited(
                          _guard(
                            () => state.groups.decideJoinRequest(
                              roomId,
                              request,
                              approve: false,
                            ),
                            '${request.name} declined.',
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _memberChangesSheet(GroupInfoData data) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(context).height * 0.6,
          child: Column(
            children: [
              const ListTile(title: Text('Member changes')),
              Expanded(
                child: data.changes.isEmpty
                    ? const Center(child: Text('No changes recorded yet.'))
                    : ListView.builder(
                        itemCount: data.changes.length,
                        itemBuilder: (context, i) {
                          final change = data.changes[i];
                          final when = DateTime.fromMillisecondsSinceEpoch(
                            change.at,
                          );
                          return ListTile(
                            leading: const Icon(Icons.person_outline),
                            title: Text(change.label),
                            subtitle: Text(
                              '${when.day}/${when.month}/${when.year}'
                              '${change.byName.isEmpty ? '' : ' · by ${change.byName}'}',
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ---- Settings tab ----

  Widget _settingsTab(GroupInfoData data) {
    final chat = data.chat;
    final red = Theme.of(context).colorScheme.error;
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        ListTile(
          leading: const Icon(Icons.edit),
          title: const Text('Edit group name'),
          subtitle: Text(chat.title),
          onTap: () => _editName(data),
        ),
        ListTile(
          leading: const Icon(Icons.photo_camera),
          title: const Text('Edit group photo'),
          onTap: () => _editPhoto(data),
        ),
        ListTile(
          leading: const Icon(Icons.description),
          title: const Text('Edit group description'),
          subtitle: Text(data.description?.text ?? 'Add group description'),
          onTap: () => _editDescription(data),
        ),
        const Divider(),
        ListTile(
          leading: const Icon(Icons.link),
          title: const Text('Invite link'),
          subtitle: Text(_inviteLink),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                icon: const Icon(Icons.copy),
                tooltip: 'Copy link',
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: _inviteLink));
                  _snack('Invite link copied.');
                },
              ),
              IconButton(
                icon: const Icon(Icons.share),
                tooltip: 'Share link',
                onPressed: _shareInvite,
              ),
            ],
          ),
          onTap: () => _showQr(data),
        ),
        ListTile(
          leading: const Icon(Icons.qr_code),
          title: const Text('Invite QR code'),
          onTap: () => _showQr(data),
        ),
        const Divider(),
        const ListTile(
          title: Text(
            'Group permissions',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.how_to_reg),
          title: const Text('Approve new members'),
          subtitle: Text(
            data.can(GroupPerm.approveMembers)
                ? "New members can't read messages until approved. "
                      'They can still see the group name and picture.'
                : 'Only admins/moderators with approval permission '
                      'can change this.',
          ),
          value: data.safety.approveJoin,
          onChanged: data.can(GroupPerm.approveMembers)
              ? (value) => unawaited(
                  _guard(
                    () => state.groups.setApproveJoin(roomId, value),
                    value
                        ? 'New members now need approval.'
                        : 'Anyone with the link can join.',
                  ),
                )
              : null,
        ),
        SwitchListTile(
          secondary: const Icon(Icons.campaign),
          title: const Text('Announcement only'),
          subtitle: Text(
            data.can(GroupPerm.manageGroup)
                ? 'Only owner, co-admins and moderators can send. '
                      'Members can still read everything.'
                : 'Only admins with group-settings permission can '
                      'change this.',
          ),
          value: data.safety.announcementOnly,
          onChanged: data.can(GroupPerm.manageGroup)
              ? (value) => unawaited(
                  _guard(
                    () => state.groups.setAnnouncementOnly(roomId, value),
                    value
                        ? 'Announcement only — admins/moderators can send.'
                        : 'Everyone can send.',
                  ),
                )
              : null,
        ),
        ListTile(
          leading: const Icon(Icons.hourglass_top),
          title: const Text('Slow mode'),
          subtitle: Text(
            data.safety.slowSec == 0
                ? 'Off'
                : 'Members wait ${SendGate.slowLabel(data.safety.slowSec)} '
                      'between messages (admins/moderators exempt)',
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: data.can(GroupPerm.manageGroup)
              ? () => _slowModeSheet(data)
              : () => _snack(
                  'Only admins with group-settings permission can '
                  'change slow mode.',
                ),
        ),
        ListTile(
          leading: const Icon(Icons.smart_toy_outlined),
          title: const Text('Auto-moderation'),
          subtitle: Text(_automodSummary(data)),
          trailing: const Icon(Icons.chevron_right),
          onTap: data.can(GroupPerm.manageAutomod)
              ? () => _automodSheet(data)
              : () => _snack(
                  'Only admins with auto-moderation permission can '
                  'change this.',
                ),
        ),
        const Divider(),
        const ListTile(
          title: Text('Topics', style: TextStyle(fontWeight: FontWeight.w700)),
        ),
        if (data.topics.where((t) => !t.archived).isEmpty)
          const ListTile(
            leading: Icon(Icons.topic_outlined),
            title: Text('No topics yet'),
            subtitle: Text('Topics organise a busy group by subject'),
          ),
        for (final topic in data.topics.where((t) => !t.archived))
          ListTile(
            leading: const Icon(Icons.topic),
            title: Text(topic.name),
            trailing: data.can(GroupPerm.manageTopics)
                ? PopupMenuButton<String>(
                    onSelected: (choice) =>
                        unawaited(_topicAction(data, topic, choice)),
                    itemBuilder: (context) => const [
                      PopupMenuItem(value: 'rename', child: Text('Rename')),
                      PopupMenuItem(value: 'archive', child: Text('Archive')),
                      PopupMenuItem(value: 'delete', child: Text('Delete')),
                    ],
                  )
                : null,
          ),
        for (final topic in data.topics.where((t) => t.archived))
          ListTile(
            leading: const Icon(Icons.archive_outlined),
            title: Text(
              topic.name,
              style: const TextStyle(decoration: TextDecoration.lineThrough),
            ),
            subtitle: const Text('Archived'),
            trailing: data.can(GroupPerm.manageTopics)
                ? TextButton(
                    onPressed: () => unawaited(
                      _guard(
                        () =>
                            state.groups.setTopicArchived(roomId, topic, false),
                        'Topic restored.',
                      ),
                    ),
                    child: const Text('Restore'),
                  )
                : null,
          ),
        if (data.can(GroupPerm.manageTopics))
          ListTile(
            leading: const Icon(Icons.add),
            title: const Text('Create topic'),
            onTap: () => _createTopic(data),
          ),
        const ListTile(
          leading: Icon(Icons.lock_open),
          title: Text('Edit group info'),
          subtitle: Text(
            'Everyone in the group can change the name, photo '
            'and description.',
          ),
        ),
        const Divider(),
        SwitchListTile(
          secondary: const Icon(Icons.star),
          title: const Text('Add to Favorites'),
          value: chat.favorite,
          onChanged: (value) => unawaited(
            _guard(
              () => state.setChatFavorite(chat, value),
              value ? 'Added to Favorites.' : 'Removed from Favorites.',
            ),
          ),
        ),
        ListTile(
          leading: const Icon(Icons.list),
          title: const Text('Add to list'),
          subtitle: const Text('Lists are not in this build yet.'),
          onTap: () => _snack('Lists are not in this build yet.'),
        ),
        ListTile(
          leading: const Icon(Icons.ios_share),
          title: const Text('Export chat'),
          subtitle: const Text('Share a text copy of this chat'),
          onTap: () => unawaited(_exportChat(data)),
        ),
        const Divider(),
        ListTile(
          leading: Icon(Icons.delete_sweep, color: red),
          title: Text('Clear chat', style: TextStyle(color: red)),
          subtitle: const Text('Deletes messages on this phone only'),
          onTap: () => _confirmClear(data),
        ),
        if (!chat.left)
          ListTile(
            leading: Icon(Icons.exit_to_app, color: red),
            title: Text('Leave group', style: TextStyle(color: red)),
            onTap: () => _confirmLeave(data),
          )
        else
          ListTile(
            leading: Icon(Icons.delete, color: red),
            title: Text('Delete group', style: TextStyle(color: red)),
            subtitle: const Text('Removes this group from this phone'),
            onTap: () => _confirmDeleteLocal(data),
          ),
        if (!chat.left && data.iAmAdmin)
          ListTile(
            leading: Icon(Icons.delete_outline, color: red),
            title: Text(
              'Delete group from this phone',
              style: TextStyle(color: red),
            ),
            subtitle: const Text(
              'Admin delete is local only — other members keep '
              'their copy of the group.',
            ),
            onTap: () => _confirmDeleteLocal(data),
          ),
        ListTile(
          leading: Icon(Icons.report, color: red),
          title: Text('Report group', style: TextStyle(color: red)),
          onTap: () => _reportDialog(data),
        ),
        const SizedBox(height: 16),
        Center(
          child: Text(
            _createdFooter(data),
            style: Theme.of(context).textTheme.bodySmall,
            textAlign: TextAlign.center,
          ),
        ),
        const SizedBox(height: 24),
      ],
    );
  }

  String _createdFooter(GroupInfoData data) {
    final createdBy = data.chat.createdBy;
    final createdAt = data.chat.createdAt;
    final date = createdAt > 0
        ? DateTime.fromMillisecondsSinceEpoch(createdAt)
        : null;
    final dateText = date == null
        ? ''
        : ' on ${date.day}/${date.month}/${date.year}';
    if (createdBy != null && createdBy.isNotEmpty) {
      return 'Group created by $createdBy$dateText';
    }
    return 'Group$dateText';
  }

  String _automodSummary(GroupInfoData data) {
    final config = AutomodConfig.fromSafety(data.safety.raw);
    if (!config.enabled && data.safety.keywords.isEmpty) return 'Off';
    final parts = <String>[
      if (config.maxPerMinute > 0) '${config.maxPerMinute}/min',
      if (config.maxLinks >= 0)
        config.maxLinks == 0 ? 'no links' : 'max ${config.maxLinks} links',
      if (config.newMemberMinutes > 0)
        'new members held ${config.newMemberMinutes}m',
      if (data.safety.keywords.isNotEmpty)
        '${data.safety.keywords.length} blocked words',
      config.hold ? 'hold for approval' : 'block',
    ];
    return parts.join(' · ');
  }

  Future<void> _slowModeSheet(GroupInfoData data) async {
    final choice = await showModalBottomSheet<int>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text('Slow mode'),
              subtitle: Text(
                'Members wait between messages. Owner, co-admins '
                'and moderators are exempt.',
              ),
            ),
            for (final sec in SendGate.slowChoices)
              ListTile(
                title: Text(SendGate.slowLabel(sec)),
                trailing: data.safety.slowSec == sec
                    ? const Icon(Icons.check)
                    : null,
                onTap: () => Navigator.pop(context, sec),
              ),
          ],
        ),
      ),
    );
    if (choice == null || choice == data.safety.slowSec) return;
    await _guard(
      () => state.groups.setSlowMode(roomId, choice),
      choice == 0
          ? 'Slow mode off.'
          : 'Slow mode: ${SendGate.slowLabel(choice)} between messages.',
    );
  }

  Future<void> _automodSheet(GroupInfoData data) async {
    var config = AutomodConfig.fromSafety(data.safety.raw);
    final keywordsController = TextEditingController(
      text: data.safety.keywords.join(', '),
    );
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheetState) => SafeArea(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const ListTile(
                  title: Text('Auto-moderation'),
                  subtitle: Text(
                    'Applies to members only. Held messages wait '
                    'in the approve queue on moderators\' phones.',
                  ),
                ),
                SwitchListTile(
                  title: const Text('Enabled'),
                  value: config.enabled,
                  onChanged: (v) =>
                      setSheetState(() => config = config.copyWith(enabled: v)),
                ),
                ListTile(
                  title: const Text('Rate limit'),
                  subtitle: Text(
                    config.maxPerMinute == 0
                        ? 'Off'
                        : 'Max ${config.maxPerMinute} messages per minute',
                  ),
                  trailing: SizedBox(
                    width: 132,
                    child: DropdownButton<int>(
                      isExpanded: true,
                      value: config.maxPerMinute,
                      items: [
                        for (final v in [0, 3, 5, 10, 20])
                          DropdownMenuItem(
                            value: v,
                            child: Text(v == 0 ? 'Off' : '$v/min'),
                          ),
                      ],
                      onChanged: (v) => setSheetState(
                        () => config = config.copyWith(maxPerMinute: v ?? 0),
                      ),
                    ),
                  ),
                ),
                ListTile(
                  title: const Text('Links per message'),
                  subtitle: Text(switch (config.maxLinks) {
                    -1 => 'Unlimited',
                    0 => 'No links allowed',
                    _ => 'Max ${config.maxLinks}',
                  }),
                  trailing: SizedBox(
                    width: 132,
                    child: DropdownButton<int>(
                      isExpanded: true,
                      value: config.maxLinks,
                      items: [
                        for (final v in [-1, 0, 1, 3, 5])
                          DropdownMenuItem(
                            value: v,
                            child: Text(switch (v) {
                              -1 => 'Unlimited',
                              0 => 'None',
                              _ => '$v',
                            }),
                          ),
                      ],
                      onChanged: (v) => setSheetState(
                        () => config = config.copyWith(maxLinks: v ?? -1),
                      ),
                    ),
                  ),
                ),
                ListTile(
                  title: const Text('New-member hold'),
                  subtitle: Text(
                    config.newMemberMinutes == 0
                        ? 'Off'
                        : 'First ${config.newMemberMinutes} minutes held',
                  ),
                  trailing: SizedBox(
                    width: 132,
                    child: DropdownButton<int>(
                      isExpanded: true,
                      value: config.newMemberMinutes,
                      items: [
                        for (final v in [0, 10, 60, 1440])
                          DropdownMenuItem(
                            value: v,
                            child: Text(switch (v) {
                              0 => 'Off',
                              1440 => '24 hours',
                              _ => '$v min',
                            }),
                          ),
                      ],
                      onChanged: (v) => setSheetState(
                        () =>
                            config = config.copyWith(newMemberMinutes: v ?? 0),
                      ),
                    ),
                  ),
                ),
                SwitchListTile(
                  title: const Text('Hold instead of block'),
                  subtitle: const Text(
                    'On: approve queue. Off: message is dropped.',
                  ),
                  value: config.hold,
                  onChanged: (v) => setSheetState(
                    () =>
                        config = config.copyWith(action: v ? 'hold' : 'block'),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: TextField(
                    controller: keywordsController,
                    decoration: const InputDecoration(
                      labelText: 'Blocked words (comma separated)',
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: FilledButton(
                    onPressed: () {
                      Navigator.pop(context);
                      unawaited(
                        _guard(
                          () => state.groups.setAutomod(
                            roomId,
                            config,
                            keywords: keywordsController.text
                                .split(',')
                                .map((w) => w.trim())
                                .where((w) => w.isNotEmpty)
                                .toList(),
                          ),
                          'Auto-moderation updated.',
                        ),
                      );
                    },
                    child: const Text('Save'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _createTopic(GroupInfoData data) async {
    final name = await _textDialog('Create topic', 'Topic name');
    if (name == null || name.trim().isEmpty) return;
    await _guard(
      () => state.groups.createTopic(roomId, name),
      'Topic created.',
    );
  }

  Future<void> _topicAction(
    GroupInfoData data,
    GroupTopic topic,
    String choice,
  ) async {
    switch (choice) {
      case 'rename':
        final name = await _textDialog(
          'Rename topic',
          'Topic name',
          initial: topic.name,
        );
        if (name == null || name.trim().isEmpty) return;
        await _guard(
          () => state.groups.renameTopic(roomId, topic, name),
          'Topic renamed.',
        );
      case 'archive':
        await _guard(
          () => state.groups.setTopicArchived(roomId, topic, true),
          'Topic archived.',
        );
      case 'delete':
        final ok = await _confirm(
          'Delete topic?',
          '"${topic.name}" will be removed for everyone.',
          'Delete',
        );
        if (ok) {
          await _guard(
            () => state.groups.deleteTopic(roomId, topic),
            'Topic deleted.',
          );
        }
    }
  }

  Future<String?> _textDialog(
    String title,
    String hint, {
    String initial = '',
  }) async {
    final controller = TextEditingController(text: initial);
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: GroupTopics.maxNameLength,
          decoration: InputDecoration(hintText: hint),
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
  }

  Future<void> _editName(GroupInfoData data) async {
    final controller = TextEditingController(text: data.chat.title);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Group name'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: GroupMetaProtocol.maxNameLength,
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
    if (name == null || name.trim().isEmpty) return;
    await _guard(
      () => state.groups.setName(roomId, name),
      'Group name updated for everyone.',
    );
  }

  Future<void> _editDescription(GroupInfoData data) async {
    final controller = TextEditingController(
      text: data.description?.text ?? '',
    );
    final text = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Group description'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: GroupMetaProtocol.maxDescriptionLength,
          maxLines: 4,
          decoration: const InputDecoration(
            hintText: 'What is this group about?',
          ),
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
    if (text == null) return;
    await _guard(
      () => state.groups.setDescription(roomId, text),
      text.trim().isEmpty
          ? 'Description removed.'
          : 'Description updated for everyone.',
    );
  }

  Future<void> _editPhoto(GroupInfoData data) async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo),
              title: const Text('Choose photo'),
              subtitle: const Text(ImageTargets.groupGuidance),
              onTap: () => Navigator.pop(context, 'pick'),
            ),
            if (data.chat.logo != null)
              ListTile(
                leading: const Icon(Icons.delete),
                title: const Text('Remove photo'),
                onTap: () => Navigator.pop(context, 'remove'),
              ),
          ],
        ),
      ),
    );
    if (choice == 'remove') {
      await _guard(
        () => state.setGroupLogo(data.chat, ''),
        'Group photo removed for everyone.',
      );
      return;
    }
    if (choice != 'pick') return;
    // Square crop + WebP 512-1024 under the PWA 200k cap.
    // Silent update: meta only, no chat notice/push.
    final picked = await ImagePicker().pickImage(source: ImageSource.gallery);
    if (picked == null || !mounted) return;
    final bytes = await File(picked.path).readAsBytes();
    if (!mounted) return;
    final crop = await showAvatarCrop(
      context,
      bytes,
      title: 'Crop group photo',
    );
    if (crop == null) return;
    final compressed = AvatarCompressor.squareAvatar(
      bytes,
      maxBytes: ImageTargets.group.maxBytes,
      crop: crop,
    );
    if (compressed == null) {
      _snack('That file is not a photo we can read. Try JPG or PNG.');
      return;
    }
    await _guard(
      () => state.setGroupLogo(data.chat, compressed.dataUrl),
      'Group photo updated for everyone '
      '(${compressed.width}×${compressed.height} WebP, '
      '${compressed.sizeLabel}).',
    );
  }

  void _showQr(GroupInfoData data) {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(data.chat.title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            QrImageView(
              data: _inviteLink,
              size: 220,
              backgroundColor: Colors.white,
            ),
            const SizedBox(height: 12),
            const Text(
              'Scan to join this group on X Group',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 4),
            SelectableText(
              _inviteLink,
              style: const TextStyle(fontSize: 12),
              textAlign: TextAlign.center,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: _inviteLink));
              _snack('Invite link copied.');
            },
            child: const Text('Copy link'),
          ),
          FilledButton(onPressed: _shareInvite, child: const Text('Share')),
        ],
      ),
    );
  }

  Future<void> _exportChat(GroupInfoData data) async {
    final messages = await state.db.messages(roomId, limit: 500);
    final buffer = StringBuffer('${data.chat.title} — X Group export\n');
    for (final message in messages) {
      final when = DateTime.fromMillisecondsSinceEpoch(message.createdAt);
      buffer.writeln(
        '[${when.day}/${when.month}/${when.year} '
        '${when.hour}:${when.minute.toString().padLeft(2, '0')}] '
        '${message.sender}: '
        '${message.deleted ? 'This message was deleted' : message.body}',
      );
    }
    await SharePlus.instance.share(ShareParams(text: buffer.toString()));
  }

  Future<void> _confirmClear(GroupInfoData data) async {
    final ok = await _confirm(
      'Clear chat?',
      'All messages in this group will be deleted from this '
          'phone. Other members keep theirs.',
      'Clear chat',
    );
    if (ok) {
      await _guard(() => state.clearChat(data.chat), 'Chat cleared.');
    }
  }

  Future<void> _confirmLeave(GroupInfoData data) async {
    final ok = await _confirm(
      'Leave "${data.chat.title}"?',
      data.iAmAdmin
          ? 'You are a group admin. Leaving does not remove you '
                'from the admin list until another admin removes '
                'you. You can delete the group from this phone '
                'after leaving.'
          : 'You will stop receiving messages from this group. '
                'You can delete it from this phone after leaving.',
      'Leave group',
    );
    if (!ok) return;
    await state.leaveGroup(data.chat);
    await _load();
    _snack('You left the group.');
  }

  Future<void> _confirmDeleteLocal(GroupInfoData data) async {
    final ok = await _confirm(
      'Delete "${data.chat.title}"?',
      'This group and its messages will be removed from this '
          'phone only. Other members keep their copy.',
      'Delete group',
    );
    if (!ok) return;
    await state.deleteGroupLocal(data.chat);
    if (mounted) {
      // Back past the chat screen to Home.
      Navigator.of(context).popUntil((route) => route.isFirst);
    }
  }

  Future<void> _reportDialog(GroupInfoData data) async {
    // Real report: saved on-device, sent E2EE to group admins,
    // optional block of a member happens via message report.
    final filed = await showReportDialog(context, state, chat: data.chat);
    if (filed && mounted) {
      final leave = await _confirm(
        'Leave this group too?',
        'Leaving stops its messages reaching this phone.',
        'Leave group',
      );
      if (leave) await _confirmLeave(data);
    }
  }

  Future<bool> _confirm(String title, String body, String action) async {
    final result = await showDialog<bool>(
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
    return result ?? false;
  }
}

class _TabBarDelegate extends SliverPersistentHeaderDelegate {
  _TabBarDelegate(this.tabBar);
  final TabBar tabBar;

  @override
  double get minExtent => tabBar.preferredSize.height;
  @override
  double get maxExtent => tabBar.preferredSize.height;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    return Material(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: tabBar,
    );
  }

  @override
  bool shouldRebuild(_TabBarDelegate oldDelegate) =>
      oldDelegate.tabBar != tabBar;
}

/// Media tab: gallery grid, storage, notifications, media
/// visibility, encryption info, disappearing timer.
class _MediaTab extends StatefulWidget {
  const _MediaTab({
    required this.state,
    required this.data,
    required this.onChanged,
    required this.snack,
  });
  final AppState state;
  final GroupInfoData data;
  final Future<void> Function() onChanged;
  final void Function(String) snack;

  @override
  State<_MediaTab> createState() => _MediaTabState();
}

class _MediaTabState extends State<_MediaTab> {
  List<Message> _media = const [];
  int _mediaBytes = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_loadMedia());
  }

  @override
  void didUpdateWidget(_MediaTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.data.chat.id != widget.data.chat.id) {
      unawaited(_loadMedia());
    }
  }

  Future<void> _loadMedia() async {
    final media = await widget.state.db.mediaMessages(widget.data.chat.id);
    final storage = await widget.state.db.storageByChat();
    final bytes = storage
        .where((row) => row.chatId == widget.data.chat.id)
        .map((row) => row.mediaBytes)
        .firstOrNull;
    if (mounted) {
      setState(() {
        _media = media;
        _mediaBytes = bytes ?? 0;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final data = widget.data;
    final chat = data.chat;
    final images = _media.where((m) => m.isImage).toList();
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        if (images.isEmpty)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: Text('No photos shared yet.')),
          )
        else
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            padding: const EdgeInsets.all(6),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              crossAxisSpacing: 4,
              mainAxisSpacing: 4,
            ),
            itemCount: images.length,
            itemBuilder: (context, i) {
              final message = images[i];
              return Semantics(
                button: true,
                label: 'Photo from ${message.sender}',
                excludeSemantics: true,
                onTap: () async {
                  if (message.mediaOnDevice) {
                    await OpenFilex.open(message.mediaPath!);
                  }
                },
                child: InkWell(
                  onTap: () async {
                    if (message.mediaOnDevice) {
                      await OpenFilex.open(message.mediaPath!);
                    } else {
                      final ok = await widget.state.downloadMedia(message);
                      widget.snack(
                        ok ? 'Saved to this phone.' : 'Download failed.',
                      );
                      await _loadMedia();
                    }
                  },
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: message.mediaOnDevice
                        ? Image.file(
                            File(message.mediaPath!),
                            fit: BoxFit.cover,
                            cacheWidth: 360,
                          )
                        : const ColoredBox(
                            color: Colors.black12,
                            child: Icon(Icons.download),
                          ),
                  ),
                ),
              );
            },
          ),
        const Divider(),
        ListTile(
          leading: const Icon(Icons.storage),
          title: const Text('Manage storage'),
          subtitle: Text(
            '${MediaStore.formatBytes(_mediaBytes)} of media on this phone',
          ),
          trailing: TextButton(
            onPressed: _mediaBytes == 0
                ? null
                : () async {
                    await widget.state.mediaStore.clearChat(chat.id);
                    await widget.state.db.clearChatMedia(chat.id);
                    await _loadMedia();
                    widget.snack('Media cleared from this phone.');
                  },
            child: const Text('Clear'),
          ),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.notifications),
          title: const Text('Notifications'),
          subtitle: Text(chat.muted ? 'Muted' : 'On for this group'),
          value: !chat.muted,
          onChanged: (value) async {
            await widget.state.setChatMuted(chat, !value);
            await widget.onChanged();
          },
        ),
        ListTile(
          leading: const Icon(Icons.photo_library),
          title: const Text('Media visibility'),
          subtitle: Text(switch (chat.mediaVisibility) {
            'show' => 'Show new media in this phone\'s gallery',
            'hide' => 'Keep new media only inside X Group',
            _ => 'Use the app default',
          }),
          onTap: () => _mediaVisibilitySheet(chat),
        ),
        ListTile(
          leading: const Icon(Icons.download_outlined),
          title: const Text('Auto-download media'),
          subtitle: Text(switch (chat.autoDownload) {
            'always' => 'Always',
            'never' => 'Never — tap to download',
            _ => 'Use the app default',
          }),
          onTap: () async {
            final choice = await showModalBottomSheet<String>(
              context: context,
              builder: (context) => SafeArea(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final (value, label) in const [
                      ('default', 'Use app default'),
                      ('always', 'Always'),
                      ('never', 'Never — tap to download'),
                    ])
                      ListTile(
                        title: Text(label),
                        trailing: chat.autoDownload == value
                            ? const Icon(Icons.check)
                            : null,
                        onTap: () => Navigator.pop(context, value),
                      ),
                  ],
                ),
              ),
            );
            if (choice != null) {
              await widget.state.setChatAutoDownload(chat, choice);
              await widget.onChanged();
            }
          },
        ),
        ListTile(
          leading: const Icon(Icons.lock),
          title: const Text('Encryption'),
          subtitle: Text(
            data.meta['e2ee'] == true
                ? 'This group uses end-to-end encryption in the '
                      'web app. This build cannot decrypt those '
                      'messages yet — they show as locked, and '
                      'messages you send here are not encrypted.'
                : 'Group encryption is not in this build yet — '
                      'messages you send here are not encrypted. '
                      'Locked messages were encrypted by the sender.',
          ),
        ),
        ListTile(
          leading: const Icon(Icons.timer),
          title: const Text('Disappearing messages'),
          subtitle: Text(
            GroupMetaProtocol.disappearLabel(chat.disappearMs) == 'Off'
                ? 'Off'
                : 'New messages disappear after '
                      '${GroupMetaProtocol.disappearLabel(chat.disappearMs)}',
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _disappearSheet(data),
        ),
      ],
    );
  }

  Future<void> _mediaVisibilitySheet(Chat chat) async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (value, label) in [
              ('default', 'Use app default'),
              ('show', 'Show in gallery'),
              ('hide', 'Keep only in X Group'),
            ])
              ListTile(
                title: Text(label),
                trailing: chat.mediaVisibility == value
                    ? const Icon(Icons.check)
                    : null,
                onTap: () => Navigator.pop(context, value),
              ),
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                'This build keeps media inside the app either '
                'way; the choice is saved for when gallery '
                'saving lands.',
                style: TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
      ),
    );
    if (choice == null) return;
    await widget.state.setMediaVisibility(chat, choice);
    await widget.onChanged();
  }

  Future<void> _disappearSheet(GroupInfoData data) async {
    final canChange = data.iAmAdmin || data.admins.isEmpty;
    final choice = await showModalBottomSheet<int>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text('Disappearing messages'),
              subtitle: Text(
                'While a timer is on, every new message '
                'disappears after that time. It never deletes '
                'messages sent before the change.',
              ),
            ),
            for (final value in GroupMetaProtocol.disappearValues)
              ListTile(
                title: Text(GroupMetaProtocol.disappearLabel(value)),
                trailing: data.chat.disappearMs == value
                    ? const Icon(Icons.check)
                    : null,
                enabled: canChange,
                onTap: () => Navigator.pop(context, value),
              ),
            if (!canChange)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('Only group admins can change the timer.'),
              ),
          ],
        ),
      ),
    );
    if (choice == null || choice == data.chat.disappearMs) return;
    try {
      await widget.state.groups.setDisappear(data.chat.id, choice);
      await widget.onChanged();
      widget.snack(
        choice == 0
            ? 'Disappearing messages off.'
            : 'New messages will disappear after '
                  '${GroupMetaProtocol.disappearLabel(choice)}.',
      );
    } on StateError catch (e) {
      widget.snack(e.message);
    }
  }
}
