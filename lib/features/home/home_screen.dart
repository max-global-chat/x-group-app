import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/models.dart';
import '../chat/chat_screen.dart';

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
    if (chats.isEmpty) {
      return const Center(child: Text('No chats yet — tap + to start.'));
    }
    return ListView.builder(
      itemCount: chats.length,
      itemBuilder: (context, i) {
        final chat = chats[i];
        return ListTile(
          minTileHeight: 72,
          leading: CircleAvatar(
            radius: 26,
            backgroundColor: Theme.of(context).colorScheme.primaryContainer,
            child: chat.kind == ChatKind.saved
                ? const Icon(Icons.bookmark)
                : Text(
                    chat.title.isEmpty
                        ? '?'
                        : chat.title.characters.first.toUpperCase(),
                  ),
          ),
          title: Text(chat.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(
            chat.lastMessage.isEmpty
                ? switch (chat.kind) {
                    ChatKind.group => 'Group',
                    ChatKind.dm =>
                      chat.username != null
                          ? '@${chat.username}'
                          : 'Direct message',
                    ChatKind.saved => 'Your private notes',
                  }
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
              if (chat.unread > 0) Badge(label: Text('${chat.unread}')),
            ],
          ),
          onTap: () => onOpenChat(chat),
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
