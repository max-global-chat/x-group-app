import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../../app/app_state.dart';
import '../../data/group_meta.dart';
import '../../data/models.dart';
import '../../data/updates.dart';
import '../group/group_avatar.dart';

String _cleanError(Object e) => e.toString().replaceFirst(
  RegExp(r'^(Bad state|Invalid argument\(s\)): '),
  '',
);

void _snack(BuildContext context, String text) {
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }
}

/// Create-channel dialog. Returns the created chat, or null.
Future<Chat?> showCreateChannelDialog(
  BuildContext context,
  AppState state,
) async {
  final name = TextEditingController();
  final description = TextEditingController();
  String? error;
  var busy = false;
  final chat = await showDialog<Chat>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        title: Text(state.strings.createChannel),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                key: const ValueKey('channel-name'),
                controller: name,
                autofocus: true,
                maxLength: ChannelCaps.maxNameLength,
                decoration: const InputDecoration(
                  labelText: 'Channel name',
                  hintText: 'e.g. X Group news',
                ),
                onChanged: (_) => setState(() => error = null),
              ),
              TextField(
                key: const ValueKey('channel-description'),
                controller: description,
                maxLength: ChannelCaps.maxDescriptionLength,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: 'Description (optional)',
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'Only you and admins you add can post. Posts are '
                'end-to-end encrypted to followers, up to '
                '${ChannelCaps.maxFollowers} followers. Share the '
                'invite link so people can follow.',
                style: TextStyle(fontSize: 13),
              ),
              if (error != null) ...[
                const SizedBox(height: 8),
                Text(
                  error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: busy ? null : () => Navigator.pop(context),
            child: Text(state.strings.cancel),
          ),
          FilledButton(
            key: const ValueKey('channel-create-confirm'),
            onPressed: busy
                ? null
                : () async {
                    setState(() {
                      busy = true;
                      error = null;
                    });
                    try {
                      final created = await state.createChannel(
                        name.text,
                        description: description.text,
                      );
                      if (context.mounted) Navigator.pop(context, created);
                    } catch (e) {
                      setState(() {
                        busy = false;
                        error = _cleanError(e);
                      });
                    }
                  },
            child: busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(state.strings.create),
          ),
        ],
      ),
    ),
  );
  name.dispose();
  description.dispose();
  return chat;
}

/// Follow-by-link dialog. Returns the followed chat, or null.
Future<Chat?> showFollowChannelDialog(
  BuildContext context,
  AppState state,
) async {
  final link = TextEditingController();
  String? error;
  var busy = false;
  final chat = await showDialog<Chat>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        title: Text(state.strings.followChannel),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              key: const ValueKey('channel-follow-link'),
              controller: link,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'Channel invite link or code',
                hintText: 'https://x-group.is-a.dev/#g=gc-…',
              ),
              onChanged: (_) => setState(() => error = null),
            ),
            const SizedBox(height: 8),
            const Text(
              'There is no public channel directory yet — '
              'following works by invite link, like groups. '
              'Posts stay end-to-end encrypted.',
              style: TextStyle(fontSize: 13),
            ),
            if (error != null) ...[
              const SizedBox(height: 8),
              Text(
                error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: busy ? null : () => Navigator.pop(context),
            child: Text(state.strings.cancel),
          ),
          FilledButton(
            key: const ValueKey('channel-follow-confirm'),
            onPressed: busy
                ? null
                : () async {
                    setState(() {
                      busy = true;
                      error = null;
                    });
                    try {
                      final followed = await state.followChannel(link.text);
                      if (context.mounted) Navigator.pop(context, followed);
                    } catch (e) {
                      setState(() {
                        busy = false;
                        error = _cleanError(e);
                      });
                    }
                  },
            child: busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(state.strings.follow),
          ),
        ],
      ),
    ),
  );
  link.dispose();
  return chat;
}

/// One channel: feed of admin posts, composer for
/// owner/admins, follow/unfollow, share link, mute.
class ChannelScreen extends StatefulWidget {
  const ChannelScreen({super.key, required this.state, required this.chat});
  final AppState state;
  final Chat chat;

  @override
  State<ChannelScreen> createState() => _ChannelScreenState();
}

class _ChannelScreenState extends State<ChannelScreen> {
  final _composer = TextEditingController();
  ChannelInfo? _info;
  List<Message> _posts = const [];
  bool _loading = true;
  bool _posting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _composer.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final info = await widget.state.channelInfo(widget.chat.id);
      final posts = info == null
          ? const <Message>[]
          : await widget.state.channelPosts(info.chat);
      if (!mounted) return;
      setState(() {
        _info = info;
        _posts = posts;
        _loading = false;
      });
      if (info != null) await widget.state.markChannelRead(info.chat);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _cleanError(e);
      });
    }
  }

  Future<void> _post() async {
    final info = _info;
    if (info == null || _posting) return;
    setState(() => _posting = true);
    try {
      await widget.state.postToChannel(info.chat, _composer.text);
      _composer.clear();
      await _load();
    } catch (e) {
      if (mounted) _snack(context, _cleanError(e));
    } finally {
      if (mounted) setState(() => _posting = false);
    }
  }

  Future<void> _toggleFollow() async {
    final info = _info;
    if (info == null) return;
    if (info.following && !info.chat.left) {
      final confirm = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('Unfollow ${info.chat.title}?'),
          content: Text(
            info.mine
                ? 'You own this channel. Unfollowing leaves it on '
                      'this phone; followers keep their copy.'
                : 'New posts will stop arriving. Posts already on '
                      'this phone stay until you delete them.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(widget.state.strings.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(widget.state.strings.unfollow),
            ),
          ],
        ),
      );
      if (confirm != true || !mounted) return;
      try {
        await widget.state.unfollowChannel(info.chat);
        if (mounted) _snack(context, 'Unfollowed ${info.chat.title}.');
        await _load();
      } catch (e) {
        if (mounted) _snack(context, _cleanError(e));
      }
    } else {
      try {
        await widget.state.followChannel(info.chat.id);
        if (mounted) _snack(context, 'Following ${info.chat.title}.');
        await _load();
      } catch (e) {
        if (mounted) _snack(context, _cleanError(e));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final info = _info;
    final chat = info?.chat ?? widget.chat;
    final link = GroupMetaProtocol.inviteLink(chat.id);
    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            GroupAvatar(name: chat.title, logo: chat.logo, radius: 18),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(chat.title, overflow: TextOverflow.ellipsis),
                  Text(
                    info == null
                        ? 'Channel'
                        : info.isFull
                        ? 'This channel is full'
                        : '${info.followerCount} follower'
                              '${info.followerCount == 1 ? '' : 's'}'
                              '${info.mine ? ' · You own this' : ''}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh',
            onPressed: _loading ? null : _load,
          ),
          PopupMenuButton<String>(
            onSelected: (choice) async {
              switch (choice) {
                case 'share':
                  await SharePlus.instance.share(
                    ShareParams(text: 'Follow ${chat.title} on X Group\n$link'),
                  );
                case 'copy':
                  await Clipboard.setData(ClipboardData(text: link));
                  if (context.mounted) {
                    _snack(context, 'Channel link copied.');
                  }
                case 'mute':
                  await widget.state.setChatMuted(chat, !chat.muted);
                  await _load();
                case 'follow':
                  await _toggleFollow();
              }
            },
            itemBuilder: (context) => [
              const PopupMenuItem(
                value: 'share',
                child: Text('Share channel link'),
              ),
              const PopupMenuItem(
                value: 'copy',
                child: Text('Copy channel link'),
              ),
              PopupMenuItem(
                value: 'mute',
                child: Text(chat.muted ? 'Unmute' : 'Mute'),
              ),
              PopupMenuItem(
                value: 'follow',
                child: Text(
                  info != null && info.following && !chat.left
                      ? widget.state.strings.unfollow
                      : widget.state.strings.follow,
                ),
              ),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          if (chat.description != null && chat.description!.isNotEmpty)
            ListTile(
              leading: const Icon(Icons.campaign_outlined),
              title: Text(chat.description!),
              subtitle: const Text('End-to-end encrypted · only admins post'),
            ),
          if (info != null && !info.verifiedChannel)
            const MaterialBanner(
              content: Text(
                'Checking this channel… its signed details have '
                'not arrived yet. Posts appear once it confirms.',
              ),
              actions: [SizedBox.shrink()],
            ),
          Expanded(child: _feed(context)),
          _composerBar(context),
        ],
      ),
    );
  }

  Widget _feed(BuildContext context) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_error!, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _load,
              child: Text(widget.state.strings.retry),
            ),
          ],
        ),
      );
    }
    if (_posts.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'No posts yet. New posts from the channel admins '
            'will appear here.',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView.builder(
        padding: const EdgeInsets.all(12),
        itemCount: _posts.length,
        itemBuilder: (context, i) {
          final post = _posts[i];
          return Card(
            margin: const EdgeInsets.only(bottom: 10),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          post.mine ? 'You' : post.sender,
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ),
                      Text(
                        formatAgo(post.createdAt, now),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      if (post.mine) ...[
                        const SizedBox(width: 6),
                        Icon(
                          post.status == MessageStatus.pending ||
                                  post.status == MessageStatus.sending
                              ? Icons.schedule
                              : post.status == MessageStatus.failed
                              ? Icons.error_outline
                              : Icons.done_all,
                          size: 16,
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 6),
                  if (post.body.isNotEmpty) SelectableText(post.body),
                  if (post.mediaName != null) ...[
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        const Icon(Icons.attach_file, size: 16),
                        const SizedBox(width: 4),
                        Expanded(child: Text(post.mediaName!)),
                      ],
                    ),
                  ],
                  if (post.status == MessageStatus.failed)
                    TextButton(
                      onPressed: () async {
                        await widget.state.retryMessage(post);
                        await _load();
                      },
                      child: const Text('Retry sending'),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _composerBar(BuildContext context) {
    final info = _info;
    if (_loading || info == null) return const SizedBox.shrink();
    if (!info.canPost) {
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
          child: Row(
            children: [
              const Icon(Icons.lock_outline, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  info.postBlockReason ??
                      'Only the channel owner and admins can post here.',
                ),
              ),
              if (!info.following || info.chat.left)
                FilledButton(
                  onPressed: info.isFull ? null : _toggleFollow,
                  child: Text(
                    info.isFull
                        ? 'This channel is full'
                        : widget.state.strings.follow,
                  ),
                ),
            ],
          ),
        ),
      );
    }
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: TextField(
                key: const ValueKey('channel-post-input'),
                controller: _composer,
                minLines: 1,
                maxLines: 5,
                maxLength: ChannelCaps.maxPostLength,
                decoration: const InputDecoration(
                  hintText: 'Post to channel…',
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.all(Radius.circular(24)),
                  ),
                  counterText: '',
                ),
              ),
            ),
            const SizedBox(width: 8),
            IconButton.filled(
              key: const ValueKey('channel-post-send'),
              tooltip: 'Post',
              onPressed: _posting ? null : _post,
              icon: _posting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.send),
            ),
          ],
        ),
      ),
    );
  }
}
