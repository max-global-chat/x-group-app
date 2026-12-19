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
import '../../data/group_service.dart';
import '../../data/image_compressor.dart';
import '../../data/media_store.dart';
import '../../data/models.dart';
import '../../data/scale_policy.dart';
import '../home/home_screen.dart';
import '../search/search_screen.dart';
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
  String _memberQuery = '';
  // Lazy roster: one SQL page at a time, virtualised by
  // ListView.builder. Never the whole 100k list in memory/UI.
  List<GroupMember> _roster = const [];
  int _rosterTotal = 0;
  int _rosterPinned = 0;
  bool _rosterHasMore = false;
  bool _rosterLoading = false;
  Timer? _searchDebounce;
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
    _searchDebounce?.cancel();
    _memberSearchFocus.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final data = await state.groups.load(roomId);
      if (mounted) {
        setState(() {
          _data = data;
          if (_memberQuery.isEmpty) {
            _roster = data.members;
            _rosterTotal = data.seenCount;
            _rosterHasMore = data.hasMoreMembers;
            _rosterPinned = data.members
                .where((m) => m.isMe || m.isAdmin)
                .length;
          }
        });
      }
    } catch (_) {
      // Group deleted locally while open: leave the screen.
      if (mounted && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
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
    final name = _data?.chat.title ?? widget.chat.title;
    await SharePlus.instance.share(
      ShareParams(text: 'Join the $name group on X Group\n$_inviteLink'),
    );
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    if (data == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final chat = data.chat;
    return Scaffold(
      body: NestedScrollView(
        headerSliverBuilder: (context, innerBoxIsScrolled) => [
          SliverAppBar(
            expandedHeight: 330,
            pinned: true,
            forceElevated: innerBoxIsScrolled,
            title: innerBoxIsScrolled ? Text(chat.title) : null,
            flexibleSpace: FlexibleSpaceBar(
              background: SafeArea(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const SizedBox(height: 40),
                    GroupAvatar(name: chat.title, logo: chat.logo, radius: 52),
                    const SizedBox(height: 12),
                    Text(
                      chat.title,
                      style: Theme.of(context).textTheme.headlineSmall,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Group · ${data.memberCount} '
                      '${data.memberCount == 1 ? 'member' : 'members'}',
                      style: Theme.of(context).textTheme.bodyMedium,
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
                                ? XColors.burntOrange
                                : null,
                          ),
                          textAlign: TextAlign.center,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        FilledButton.tonalIcon(
                          onPressed: _shareInvite,
                          icon: const Icon(Icons.share),
                          label: const Text('Share'),
                        ),
                        const SizedBox(width: 12),
                        FilledButton.tonalIcon(
                          onPressed: () {
                            _tabs.animateTo(0);
                            _memberSearchFocus.requestFocus();
                          },
                          icon: const Icon(Icons.search),
                          label: const Text('Search'),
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
                        const Text('Members'),
                        if (data.pending.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Badge(label: Text('${data.pending.length}')),
                        ],
                      ],
                    ),
                  ),
                  const Tab(text: 'Media'),
                  const Tab(text: 'Settings'),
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

  Future<void> _searchMembers(String value) async {
    setState(() => _memberQuery = value);
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 300), () async {
      final page = await state.groups.membersPage(roomId, query: value);
      if (!mounted || _memberQuery != value) return;
      setState(() {
        _roster = page.members;
        _rosterTotal = page.total;
        _rosterHasMore = page.hasMore;
        _rosterPinned = page.members.where((m) => m.isMe || m.isAdmin).length;
      });
    });
  }

  Future<void> _loadMoreMembers() async {
    if (_rosterLoading || !_rosterHasMore) return;
    _rosterLoading = true;
    try {
      final offset = _roster.length - _rosterPinned;
      final page = await state.groups.membersPage(
        roomId,
        query: _memberQuery,
        offset: offset < 0 ? 0 : offset,
      );
      if (!mounted) return;
      setState(() {
        _roster = [..._roster, ...page.members];
        _rosterTotal = page.total;
        _rosterHasMore = page.hasMore;
      });
    } finally {
      _rosterLoading = false;
    }
  }

  Widget _membersTab(GroupInfoData data) {
    // Header rows + roster rows + footer, built lazily: only
    // visible rows exist as widgets, however large the group.
    const headerCount = 5;
    return ListView.builder(
      padding: EdgeInsets.zero,
      itemCount: headerCount + _roster.length + 3,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Text(
              _memberQuery.isEmpty
                  ? '${data.memberCount} members'
                  : '$_rosterTotal matching members',
              style: Theme.of(context).textTheme.titleSmall,
            ),
          );
        }
        if (index == 1) {
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: TextField(
              focusNode: _memberSearchFocus,
              decoration: const InputDecoration(
                hintText: 'Search members',
                prefixIcon: Icon(Icons.search),
                isDense: true,
              ),
              onChanged: _searchMembers,
            ),
          );
        }
        if (index == 2) {
          if (data.isFull) {
            return const ListTile(
              leading: CircleAvatar(child: Icon(Icons.group_off)),
              title: Text('This group is full'),
              subtitle: Text(
                '100,000 members — no one new can be added until '
                'someone leaves. Existing members keep full access.',
              ),
            );
          }
          return ListTile(
            leading: const CircleAvatar(child: Icon(Icons.person_add)),
            title: const Text('Add members'),
            subtitle: Text(
              data.isAlmostFull
                  ? 'Almost full — ${data.memberCount} of 100,000 members'
                  : data.safety.approveJoin
                  ? 'Share the invite link — new members need admin approval'
                  : 'Share the invite link — anyone with it can join',
            ),
            onTap: () => _addMembersSheet(data),
          );
        }
        if (index == 3) {
          if (data.pending.isEmpty || !(data.iAmAdmin || data.admins.isEmpty)) {
            return const SizedBox.shrink();
          }
          return ListTile(
            leading: Badge(
              label: Text('${data.pending.length}'),
              child: const CircleAvatar(child: Icon(Icons.how_to_reg)),
            ),
            title: const Text('Pending requests'),
            subtitle: Text(
              data.pending.length >= GroupScale.pendingPageSize
                  ? '${GroupScale.pendingPageSize}+ waiting for approval'
                  : '${data.pending.length} waiting for approval',
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _pendingSheet(data),
          );
        }
        if (index == 4) return const Divider();
        final memberIndex = index - headerCount;
        if (memberIndex < _roster.length) {
          if (_rosterHasMore && memberIndex >= _roster.length - 5) {
            WidgetsBinding.instance.addPostFrameCallback(
              (_) => _loadMoreMembers(),
            );
          }
          return _memberRow(data, _roster[memberIndex]);
        }
        final footer = memberIndex - _roster.length;
        if (footer == 0) {
          if (!_rosterHasMore) return const SizedBox.shrink();
          return ListTile(
            title: Text(
              'Showing ${_roster.length} of $_rosterTotal — load more',
            ),
            trailing: const Icon(Icons.expand_more),
            onTap: _loadMoreMembers,
          );
        }
        if (footer == 1) {
          return Column(
            children: [
              const Divider(),
              ListTile(
                leading: const Icon(Icons.history),
                title: const Text('View member changes'),
                onTap: () => _memberChangesSheet(data),
              ),
            ],
          );
        }
        return const Padding(
          padding: EdgeInsets.all(16),
          child: Text(
            'Members shown are people this phone has seen in the '
            'group, loaded a page at a time. There is no server '
            'roster.',
            style: TextStyle(fontSize: 12),
          ),
        );
      },
    );
  }

  Widget _memberRow(GroupInfoData data, GroupMember member) {
    final subtitle = [
      if (member.username != null && member.username!.isNotEmpty)
        '@${member.username}',
      if (member.code != null && member.code!.isNotEmpty) member.code!,
      if (member.country.isNotEmpty) GroupMetaProtocol.flagFor(member.country),
    ].join(' · ');
    return ListTile(
      leading: GroupAvatar(name: member.name, radius: 24),
      title: Text(member.isMe ? 'You' : member.name),
      subtitle: subtitle.isEmpty ? null : Text(subtitle),
      trailing: member.isAdmin
          ? Chip(
              label: const Text('Admin'),
              visualDensity: VisualDensity.compact,
              backgroundColor: XColors.marigold.withValues(alpha: 0.25),
            )
          : null,
      onTap: () => _memberSheet(data, member),
    );
  }

  Future<void> _memberSheet(GroupInfoData data, GroupMember member) async {
    final canManageAdmins =
        data.iAmAdmin || (data.admins.isEmpty && member.isMe);
    await showModalBottomSheet<void>(
      context: context,
      builder: (context) => SafeArea(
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
                  if (member.isAdmin) 'Group admin',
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
            if (canManageAdmins && !member.isAdmin)
              ListTile(
                leading: const Icon(Icons.admin_panel_settings),
                title: Text(
                  data.admins.isEmpty ? 'Become an admin' : 'Make group admin',
                ),
                onTap: () {
                  Navigator.pop(context);
                  unawaited(
                    _guard(
                      () => state.groups.setAdmin(roomId, member, true),
                      '${member.name} is now an admin.',
                    ),
                  );
                },
              ),
            if (canManageAdmins && member.isAdmin && data.admins.length > 1)
              ListTile(
                leading: const Icon(Icons.remove_moderator),
                title: const Text('Remove as admin'),
                onTap: () {
                  Navigator.pop(context);
                  unawaited(
                    _guard(
                      () => state.groups.setAdmin(roomId, member, false),
                      '${member.name} is no longer an admin.',
                    ),
                  );
                },
              ),
          ],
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
            data.iAmAdmin
                ? "New members can't read messages until approved. "
                      'They can still see the group name and picture.'
                : 'Only group admins can change this.',
          ),
          value: data.safety.approveJoin,
          onChanged: data.iAmAdmin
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
          title: const Text('Only admins can send messages'),
          subtitle: Text(
            data.iAmAdmin
                ? 'Members can still read everything.'
                : 'Only group admins can change this.',
          ),
          value: data.safety.raw['announcement'] == true,
          onChanged: data.iAmAdmin
              ? (value) => unawaited(
                  _guard(
                    () => state.groups.setAnnouncementOnly(roomId, value),
                    value ? 'Only admins can send now.' : 'Everyone can send.',
                  ),
                )
              : null,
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
        () => state.groups.setLogo(roomId, ''),
        'Group photo removed for everyone.',
      );
      return;
    }
    if (choice != 'pick') return;
    // Any photo: auto-resized/compressed under the PWA 200k cap.
    final picked = await ImagePicker().pickImage(source: ImageSource.gallery);
    if (picked == null) return;
    final bytes = await File(picked.path).readAsBytes();
    final compressed = ImageCompressor.compress(bytes, ImageTargets.group);
    if (compressed == null) {
      _snack('That file is not a photo we can read. Try JPG or PNG.');
      return;
    }
    await _guard(
      () => state.groups.setLogo(roomId, compressed.dataUrl),
      'Group photo updated for everyone '
      '(${compressed.width}×${compressed.height}, '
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
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Report group'),
        content: const Text(
          'X Group has no central moderation server, so there is '
          'no one to send a report to. Leaving the group stops '
          'its messages reaching this phone, and deleting it '
          'removes it completely.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(context);
              unawaited(_confirmLeave(data));
            },
            child: const Text('Leave group'),
          ),
        ],
      ),
    );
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
            padding: const EdgeInsets.all(4),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              crossAxisSpacing: 4,
              mainAxisSpacing: 4,
            ),
            itemCount: images.length,
            itemBuilder: (context, i) {
              final message = images[i];
              return InkWell(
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
                child: message.mediaOnDevice
                    ? Image.file(File(message.mediaPath!), fit: BoxFit.cover)
                    : const ColoredBox(
                        color: Colors.black12,
                        child: Icon(Icons.download),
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
