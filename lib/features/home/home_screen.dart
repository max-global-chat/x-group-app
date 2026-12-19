import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../chat/chat_screen.dart';
import '../group/group_avatar.dart';
import '../search/search_screen.dart';

String _timeLabel(int ms) {
  if (ms == 0) return '';
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  final now = DateTime.now();
  final hh = t.hour % 12 == 0 ? 12 : t.hour % 12;
  final mm = t.minute.toString().padLeft(2, '0');
  final ampm = t.hour < 12 ? 'am' : 'pm';
  final sameDay =
      t.year == now.year && t.month == now.month && t.day == now.day;
  final yesterday = now.subtract(const Duration(days: 1));
  final isYesterday =
      t.year == yesterday.year &&
      t.month == yesterday.month &&
      t.day == yesterday.day;
  if (sameDay) return '$hh:$mm $ampm';
  if (isYesterday) return 'Yesterday';
  return '${t.day}/${t.month}/${t.year % 100}';
}

/// Chat list: search pill, large avatars, bold titles, muted
/// one-line previews, green time + unread badge, inset dividers.
class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key, required this.state, required this.onOpenChat});
  final AppState state;
  final void Function(Chat) onOpenChat;

  @override
  Widget build(BuildContext context) {
    final chats = state.chats;
    final strings = state.strings;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final muted = dark ? XColors.mutedDark : XColors.mutedLight;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
          child: Material(
            color: dark ? XColors.composerDark : const Color(0xFFF0F2F5),
            borderRadius: BorderRadius.circular(24),
            child: InkWell(
              key: const ValueKey('home-search'),
              borderRadius: BorderRadius.circular(24),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => SearchScreen(state: state),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                child: Row(
                  children: [
                    Icon(Icons.search, size: 20, color: muted),
                    const SizedBox(width: 12),
                    Text(
                      strings.searchChats,
                      style: TextStyle(fontSize: 15, color: muted),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        Expanded(
          child: chats.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Image.asset('assets/logo.png', width: 96, height: 96),
                        const SizedBox(height: 16),
                        Text(
                          strings.noChats,
                          textAlign: TextAlign.center,
                          style: TextStyle(color: muted, fontSize: 15),
                        ),
                      ],
                    ),
                  ),
                )
              : ListView.builder(
                  // Fixed row height + modest cache: smooth scroll
                  // on low-end phones with hundreds of chats.
                  itemExtent: 76,
                  cacheExtent: 760,
                  itemCount: chats.length,
                  itemBuilder: (context, i) {
                    final chat = chats[i];
                    final unread = chat.unread > 0;
                    return Semantics(
                      button: true,
                      label:
                          '${chat.title}'
                          '${unread ? ', ${strings.unreadLabel(chat.unread)}' : ''}',
                      child: InkWell(
                        onTap: () => onOpenChat(chat),
                        child: Padding(
                          padding: const EdgeInsets.only(left: 14, right: 16),
                          child: Row(
                            children: [
                              chat.kind == ChatKind.saved
                                  ? const CircleAvatar(
                                      radius: 26,
                                      backgroundColor: XColors.chatGreen,
                                      child: Icon(
                                        Icons.bookmark,
                                        color: Colors.white,
                                      ),
                                    )
                                  : GroupAvatar(
                                      name: chat.title,
                                      logo: chat.logo,
                                      radius: 26,
                                    ),
                              const SizedBox(width: 14),
                              Expanded(
                                child: Container(
                                  decoration: BoxDecoration(
                                    border: Border(
                                      bottom: BorderSide(
                                        color: dark
                                            ? const Color(0xFF222D34)
                                            : const Color(0xFFE9EDEF),
                                      ),
                                    ),
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Column(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              chat.title,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                fontSize: 16.5,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                            const SizedBox(height: 3),
                                            Text(
                                              chat.left
                                                  ? strings.youLeftGroup
                                                  : chat.joinState == 'waiting'
                                                  ? strings.waitingApproval
                                                  : chat.lastMessage.isEmpty
                                                  ? switch (chat.kind) {
                                                      ChatKind.group =>
                                                        strings.group,
                                                      ChatKind.dm =>
                                                        chat.username != null
                                                            ? '@${chat.username}'
                                                            : strings
                                                                  .directMessage,
                                                      ChatKind.saved =>
                                                        strings.savedNotes,
                                                    }
                                                  : chat.lastMessage,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 13.5,
                                                color: muted,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Column(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        crossAxisAlignment:
                                            CrossAxisAlignment.end,
                                        children: [
                                          Text(
                                            _timeLabel(chat.lastAt),
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: unread
                                                  ? FontWeight.w700
                                                  : FontWeight.w400,
                                              color: unread
                                                  ? XColors.sendGreen
                                                  : muted,
                                            ),
                                          ),
                                          const SizedBox(height: 6),
                                          Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              if (chat.favorite)
                                                Icon(
                                                  Icons.star,
                                                  size: 15,
                                                  color: muted,
                                                ),
                                              if (chat.muted)
                                                Icon(
                                                  Icons.volume_off,
                                                  size: 15,
                                                  color: muted,
                                                ),
                                              if (unread) ...[
                                                const SizedBox(width: 5),
                                                Badge(
                                                  label: Text('${chat.unread}'),
                                                ),
                                              ],
                                            ],
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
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
