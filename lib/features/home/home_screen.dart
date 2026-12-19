import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/models.dart';
import '../chat/chat_screen.dart';
import '../group/group_avatar.dart';
import '../privacy/lock_screen.dart';
import '../privacy/report_dialog.dart';

String _timeLabel(int ms) {
  if (ms == 0) return '';
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  final now = DateTime.now();
  final hh = t.hour % 12 == 0 ? 12 : t.hour % 12;
  final mm = t.minute.toString().padLeft(2, '0');
  final ampm = t.hour < 12 ? 'am' : 'pm';
  final sameDay =
      t.year == now.year && t.month == now.month && t.day == now.day;
  return sameDay ? '$hh:$mm $ampm' : '${t.day}/${t.month}';
}

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key, required this.state, required this.onOpenChat});
  final AppState state;
  final void Function(Chat) onOpenChat;

  @override
  Widget build(BuildContext context) {
    // Locked chats live in their folder, never in this list.
    final chats = state.visibleChats;
    final lockedCount = state.lockedChats.length;
    final strings = state.strings;
    if (chats.isEmpty && lockedCount == 0) {
      return Center(child: Text(strings.noChats));
    }
    return ListView.builder(
      cacheExtent: 720,
      itemCount: chats.length + (lockedCount > 0 ? 1 : 0),
      itemBuilder: (context, i) {
        if (lockedCount > 0 && i == 0) {
          return ListTile(
            minTileHeight: 56,
            leading: const Icon(Icons.lock),
            title: const Text('Locked chats'),
            trailing: Badge(label: Text('$lockedCount')),
            onTap: () => openLockedChats(context, state, onOpenChat),
          );
        }
        final chat = chats[i - (lockedCount > 0 ? 1 : 0)];
        return Semantics(
          button: true,
          label:
              '${chat.title}'
              '${chat.unread > 0 ? ', ${strings.unreadLabel(chat.unread)}' : ''}',
          child: ListTile(
            minTileHeight: 72,
            leading: Stack(
              children: [
                chat.kind == ChatKind.saved
                    ? CircleAvatar(
                        radius: 26,
                        backgroundColor: Theme.of(
                          context,
                        ).colorScheme.primaryContainer,
                        child: const Icon(Icons.bookmark),
                      )
                    : GroupAvatar(
                        name: chat.title,
                        logo: chat.logo,
                        radius: 26,
                      ),
                // Presence badge: green dot when peer/anyone online.
                if (state.chatOnline(chat))
                  Positioned(
                    right: 0,
                    bottom: 0,
                    child: Container(
                      width: 14,
                      height: 14,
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
            title: Row(
              children: [
                Flexible(
                  child: Text(
                    chat.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                // Presence badge: green dot (DM peer online) /
                // online count (group), from 90s presence data.
                if (chat.kind == ChatKind.group &&
                    state.presenceBadge(chat).online > 0) ...[
                  const SizedBox(width: 6),
                  Text(
                    '${state.presenceBadge(chat).online} online',
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: Colors.green),
                  ),
                ],
              ],
            ),
            subtitle: Text(
              chat.left
                  ? 'You left this group'
                  : chat.joinState == 'waiting'
                  ? strings.waitingApproval
                  : chat.lastMessage.isEmpty
                  ? switch (chat.kind) {
                      ChatKind.group => strings.group,
                      ChatKind.dm =>
                        chat.username != null
                            ? '@${chat.username}'
                            : strings.directMessage,
                      ChatKind.saved => strings.savedNotes,
                    }
                  : state.chatOnline(chat) && chat.kind == ChatKind.dm
                  ? 'online · ${chat.lastMessage}'
                  : chat.lastMessage,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  _timeLabel(chat.lastAt),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (chat.favorite) const Icon(Icons.star, size: 14),
                    if (chat.muted) const Icon(Icons.volume_off, size: 14),
                    if (chat.unread > 0) Badge(label: Text('${chat.unread}')),
                  ],
                ),
              ],
            ),
            onTap: () => onOpenChat(chat),
            onLongPress: () => _chatMenu(context, state, chat),
          ),
        );
      },
    );
  }
}

/// Opens a chat and records it as the restore point. Back returns Home
/// (Navigator pop) — exit only from Home.
Future<void> openChat(BuildContext context, AppState state, Chat chat) async {
  await state.openedChat(chat.id);
  if (!context.mounted) return;
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => ChatScreen(state: state, chat: chat),
    ),
  );
  await state.reloadChats();
}

/// Long-press chat menu: lock/unlock, mute, favourite, block.
Future<void> _chatMenu(BuildContext context, AppState state, Chat chat) async {
  final choice = await showModalBottomSheet<String>(
    context: context,
    builder: (context) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(title: Text(chat.title)),
          ListTile(
            leading: Icon(chat.lockedChat ? Icons.lock_open : Icons.lock),
            title: Text(chat.lockedChat ? 'Unlock chat' : 'Lock chat'),
            subtitle: const Text('Hidden behind your PIN'),
            onTap: () => Navigator.pop(context, 'lock'),
          ),
          ListTile(
            leading: Icon(chat.muted ? Icons.volume_up : Icons.volume_off),
            title: Text(chat.muted ? 'Unmute' : 'Mute'),
            onTap: () => Navigator.pop(context, 'mute'),
          ),
          ListTile(
            leading: Icon(chat.favorite ? Icons.star : Icons.star_border),
            title: Text(chat.favorite ? 'Unfavourite' : 'Favourite'),
            onTap: () => Navigator.pop(context, 'fav'),
          ),
          if (chat.kind == ChatKind.dm)
            ListTile(
              leading: const Icon(Icons.block),
              title: Text(state.isBlockedChat(chat) ? 'Unblock' : 'Block'),
              onTap: () => Navigator.pop(context, 'block'),
            ),
        ],
      ),
    ),
  );
  if (choice == null || !context.mounted) return;
  try {
    switch (choice) {
      case 'lock':
        await state.setChatLocked(chat, !chat.lockedChat);
      case 'mute':
        await state.setChatMuted(chat, !chat.muted);
      case 'fav':
        await state.setChatFavorite(chat, !chat.favorite);
      case 'block':
        await confirmBlock(context, state, chat);
    }
  } on StateError catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(e.message)));
    }
  }
}

/// Locked-chats folder: PIN/biometric (plus two-step when on)
/// before any locked chat title is shown.
Future<void> openLockedChats(
  BuildContext context,
  AppState state,
  void Function(Chat) onOpenChat,
) async {
  if (!state.appLock.hasPin) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Set an app PIN first (Settings > Privacy).'),
      ),
    );
    return;
  }
  final ok = await confirmWithPin(
    context,
    state,
    title: 'Locked chats',
    requireTwoStep: true,
  );
  if (!ok || !context.mounted) return;
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => _LockedChatsScreen(state: state, onOpenChat: onOpenChat),
    ),
  );
}

class _LockedChatsScreen extends StatelessWidget {
  const _LockedChatsScreen({required this.state, required this.onOpenChat});
  final AppState state;
  final void Function(Chat) onOpenChat;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Locked chats')),
      body: AnimatedBuilder(
        animation: state,
        builder: (context, _) {
          final chats = state.lockedChats;
          if (chats.isEmpty) {
            return const Center(child: Text('No locked chats.'));
          }
          return ListView.builder(
            itemCount: chats.length,
            itemBuilder: (context, i) {
              final chat = chats[i];
              return ListTile(
                minTileHeight: 72,
                leading: chat.kind == ChatKind.saved
                    ? const CircleAvatar(child: Icon(Icons.bookmark))
                    : GroupAvatar(
                        name: chat.title,
                        logo: chat.logo,
                        radius: 26,
                      ),
                title: Text(chat.title),
                subtitle: Text(
                  chat.lastMessage.isEmpty ? '' : chat.lastMessage,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: chat.unread > 0
                    ? Badge(label: Text('${chat.unread}'))
                    : const Icon(Icons.lock, size: 16),
                onTap: () => onOpenChat(chat),
                onLongPress: () => _chatMenu(context, state, chat),
              );
            },
          );
        },
      ),
    );
  }
}
