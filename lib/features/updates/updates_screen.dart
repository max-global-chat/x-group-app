import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/models.dart';
import '../../data/privacy/privacy_models.dart';
import '../../data/updates.dart';
import '../group/group_avatar.dart';
import '../status/status_screen.dart';
import 'channel_screen.dart';
import 'events_screen.dart';

/// Updates tab (Phase 6): horizontal status row with a privacy
/// lock, Channels feed entry list (create/follow), and Events.
/// Status itself keeps its full screen (composer/viewer) —
/// this row is the WhatsApp-style entry into it.
class UpdatesScreen extends StatefulWidget {
  const UpdatesScreen({super.key, required this.state});
  final AppState state;

  @override
  State<UpdatesScreen> createState() => _UpdatesScreenState();
}

class _UpdatesScreenState extends State<UpdatesScreen> {
  List<ChannelInfo> _channels = const [];
  List<EventItem> _events = const [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final channels = await widget.state.loadChannels();
      final events = await widget.state.loadEvents();
      if (!mounted) return;
      setState(() {
        _channels = channels;
        _events = events;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString().replaceFirst(
          RegExp(r'^(Bad state|Invalid argument\(s\)): '),
          '',
        );
      });
    }
  }

  Future<void> _statusPrivacy() async {
    final picked = await pickStatusAudience(
      context,
      widget.state,
      widget.state.statusAudience,
    );
    if (picked == null || !mounted) return;
    await widget.state.setStatusAudience(picked);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Status privacy: ${picked.label}. '
            'Applies to new status updates.',
          ),
        ),
      );
    }
  }

  Future<void> _openChannel(Chat chat) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ChannelScreen(state: widget.state, chat: chat),
      ),
    );
    await _load();
  }

  Future<void> _createChannel() async {
    final chat = await showCreateChannelDialog(context, widget.state);
    if (chat != null && mounted) {
      await _load();
      await _openChannel(chat);
    }
  }

  Future<void> _followChannel() async {
    final chat = await showFollowChannelDialog(context, widget.state);
    if (chat != null && mounted) {
      await _load();
      await _openChannel(chat);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.state,
      builder: (context, _) {
        final strings = widget.state.strings;
        final now = DateTime.now().millisecondsSinceEpoch;
        final upcoming = filterEvents(_events, EventFilter.upcoming, now);
        final notResponded = filterEvents(
          _events,
          EventFilter.notResponded,
          now,
        );
        return Scaffold(
          body: RefreshIndicator(
            onRefresh: _load,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              children: [
                _statusHeader(context),
                _statusRow(context),
                const Divider(height: 24),
                _sectionHeader(
                  context,
                  strings.channels,
                  actions: [
                    IconButton(
                      key: const ValueKey('updates-follow-channel'),
                      icon: const Icon(Icons.link),
                      tooltip: strings.followChannel,
                      onPressed: _followChannel,
                    ),
                    IconButton(
                      key: const ValueKey('updates-create-channel'),
                      icon: const Icon(Icons.add),
                      tooltip: strings.createChannel,
                      onPressed: _createChannel,
                    ),
                  ],
                ),
                ..._channelSection(context),
                const Divider(height: 24),
                _sectionHeader(
                  context,
                  strings.events,
                  actions: [
                    IconButton(
                      key: const ValueKey('updates-create-event'),
                      icon: const Icon(Icons.add),
                      tooltip: strings.newEvent,
                      onPressed: () async {
                        final created = await showCreateEventDialog(
                          context,
                          widget.state,
                        );
                        if (created != null && mounted) await _load();
                      },
                    ),
                  ],
                ),
                ListTile(
                  key: const ValueKey('updates-open-events'),
                  leading: const CircleAvatar(child: Icon(Icons.event)),
                  title: Text(
                    upcoming.isEmpty
                        ? 'No upcoming events'
                        : '${upcoming.length} upcoming event'
                              '${upcoming.length == 1 ? '' : 's'}',
                  ),
                  subtitle: Text(
                    notResponded.isEmpty
                        ? 'Tap to view all events'
                        : '${notResponded.length} waiting for your response',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () async {
                    await Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => EventsScreen(state: widget.state),
                      ),
                    );
                    await _load();
                  },
                ),
                const SizedBox(height: 88),
              ],
            ),
          ),
          floatingActionButton: FloatingActionButton(
            key: const ValueKey('updates-fab'),
            tooltip: strings.createChannel,
            onPressed: _createChannel,
            child: const Icon(Icons.campaign),
          ),
        );
      },
    );
  }

  Widget _sectionHeader(
    BuildContext context,
    String title, {
    List<Widget> actions = const [],
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 8, 0),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              style: Theme.of(
                context,
              ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          ...actions,
        ],
      ),
    );
  }

  Widget _statusHeader(BuildContext context) {
    final strings = widget.state.strings;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 0),
      child: Row(
        children: [
          Expanded(
            child: Text(
              strings.status,
              style: Theme.of(
                context,
              ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          Text(
            widget.state.statusAudience.label,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          IconButton(
            key: const ValueKey('updates-status-privacy'),
            icon: const Icon(Icons.lock_outline),
            tooltip: strings.statusPrivacy,
            onPressed: _statusPrivacy,
          ),
        ],
      ),
    );
  }

  Widget _statusRow(BuildContext context) {
    final state = widget.state;
    final now = DateTime.now().millisecondsSinceEpoch;
    final all = state.statusUpdates.where((s) => !s.expiredAt(now)).toList();
    final mine = all.where((s) => s.mine).toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    final byAuthor = <String, List<StatusUpdate>>{};
    for (final s in all.where((s) => !s.mine)) {
      (byAuthor[s.authorPubkey] ??= []).add(s);
    }
    for (final list in byAuthor.values) {
      list.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    }
    final authors = byAuthor.values.toList()
      ..sort((a, b) => b.last.createdAt.compareTo(a.last.createdAt));
    final statusScreen = StatusScreen(state: state);

    Widget circle({
      required String label,
      required String name,
      String? logo,
      required bool ring,
      required bool unviewed,
      bool addBadge = false,
      required VoidCallback onTap,
      Key? key,
    }) {
      return InkWell(
        key: key,
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: SizedBox(
          width: 76,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Stack(
                children: [
                  Container(
                    padding: const EdgeInsets.all(2.5),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: !ring
                            ? Colors.transparent
                            : unviewed
                            ? Theme.of(context).colorScheme.primary
                            : Theme.of(context).colorScheme.outlineVariant,
                        width: 2.5,
                      ),
                    ),
                    child: GroupAvatar(name: name, logo: logo, radius: 27),
                  ),
                  if (addBadge)
                    Positioned(
                      right: 0,
                      bottom: 0,
                      child: CircleAvatar(
                        radius: 10,
                        backgroundColor: Theme.of(context).colorScheme.primary,
                        child: const Icon(
                          Icons.add,
                          size: 14,
                          color: Colors.white,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
      );
    }

    return SizedBox(
      height: 104,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
        children: [
          circle(
            key: const ValueKey('updates-my-status'),
            label: state.strings.myStatus,
            name: state.profile.displayName,
            logo: state.profile.photo,
            ring: mine.isNotEmpty,
            unviewed: false,
            addBadge: true,
            onTap: () async {
              if (mine.isEmpty) {
                await statusScreen.addStatus(context);
              } else {
                await statusScreen.openViewer(context, mine);
              }
              await _load();
            },
          ),
          for (final updates in authors)
            circle(
              label: updates.last.authorName,
              name: updates.last.authorName,
              ring: true,
              unviewed: updates.any((s) => !s.viewed),
              onTap: () async {
                await statusScreen.openViewer(context, updates);
                await _load();
              },
            ),
          if (authors.isEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 8, top: 18),
              child: SizedBox(
                width: 180,
                child: Text(
                  'No status updates yet',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ),
        ],
      ),
    );
  }

  List<Widget> _channelSection(BuildContext context) {
    final strings = widget.state.strings;
    if (_loading) {
      return const [
        Padding(
          padding: EdgeInsets.all(24),
          child: Center(child: CircularProgressIndicator()),
        ),
      ];
    }
    if (_error != null) {
      return [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              Text(_error!, textAlign: TextAlign.center),
              const SizedBox(height: 8),
              FilledButton(onPressed: _load, child: Text(strings.retry)),
            ],
          ),
        ),
      ];
    }
    if (_channels.isEmpty) {
      return [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Follow a channel with its invite link, or create '
                'your own. Only admins post; posts are end-to-end '
                'encrypted to followers.',
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                children: [
                  FilledButton.icon(
                    onPressed: _createChannel,
                    icon: const Icon(Icons.campaign),
                    label: Text(strings.createChannel),
                  ),
                  OutlinedButton.icon(
                    onPressed: _followChannel,
                    icon: const Icon(Icons.link),
                    label: Text(strings.followChannel),
                  ),
                ],
              ),
            ],
          ),
        ),
      ];
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    return [
      for (final info in _channels)
        ListTile(
          key: ValueKey('channel-${info.chat.id}'),
          leading: GroupAvatar(
            name: info.chat.title,
            logo: info.chat.logo,
            radius: 24,
          ),
          title: Row(
            children: [
              Expanded(
                child: Text(info.chat.title, overflow: TextOverflow.ellipsis),
              ),
              if (info.chat.lastAt > 0)
                Text(
                  formatAgo(info.chat.lastAt, now),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
            ],
          ),
          subtitle: Text(
            info.chat.left
                ? 'Unfollowed'
                : info.chat.joinState == 'checking'
                ? 'Checking this channel…'
                : info.chat.joinState == 'full' || info.isFull
                ? 'This channel is full'
                : info.chat.lastMessage.isEmpty
                ? '${info.followerCount} followers'
                : info.chat.lastMessage,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: info.chat.unread > 0 && !info.chat.left
              ? Badge(label: Text('${info.chat.unread}'))
              : info.mine
              ? const Icon(Icons.campaign_outlined)
              : null,
          onTap: () => _openChannel(info.chat),
        ),
    ];
  }
}
