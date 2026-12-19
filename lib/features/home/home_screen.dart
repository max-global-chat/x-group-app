import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/models.dart';
import '../chat/chat_screen.dart';
import '../group/group_avatar.dart';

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
    final chats = state.chats;
    final strings = state.strings;
    if (chats.isEmpty) {
      return Center(child: Text(strings.noChats));
    }
    return ListView.builder(
      // Fixed row height + modest cache: smooth scroll on
      // low-end phones with hundreds of chats.
      itemExtent: 72,
      cacheExtent: 720,
      itemCount: chats.length,
      itemBuilder: (context, i) {
        final chat = chats[i];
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
