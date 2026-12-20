import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/feature_gaps.dart';
import '../../data/models.dart';
import '../chat/chat_screen.dart';
import '../group/group_avatar.dart';
import '../privacy/lock_screen.dart';
import '../privacy/report_dialog.dart';
import '../auth/onboarding_screen.dart';
import '../search/search_screen.dart';
import '../status/status_screen.dart';
import '../../core/strings.dart';
import '../../core/theme.dart';

String _timeLabel(AppStrings strings, int ms) {
  if (ms == 0) return '';
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  final now = DateTime.now();
  final sameDay =
      t.year == now.year && t.month == now.month && t.day == now.day;
  if (sameDay) return strings.timeLabel(t);
  return strings.dayLabel(t, now: now);
}

/// Home chat list with local organization: filter chips
/// (All/Unread/Groups/DMs/Favorites/Archived + custom folders),
/// pinned chats first, long-press to pin/archive/file a chat.
/// Organization is on-device only — never synced or shared.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.state, required this.onOpenChat});
  final AppState state;
  final void Function(Chat) onOpenChat;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  ChatFilter _filter = ChatFilter.all;
  String? _folder;

  Future<void> _chatMenu(Chat chat) async {
    final state = widget.state;
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: Icon(
                  chat.pinnedChat ? Icons.push_pin : Icons.push_pin_outlined,
                ),
                title: Text(
                  chat.pinnedChat
                      ? state.strings.unpinChat
                      : state.strings.pinChat,
                ),
                onTap: () => Navigator.pop(context, 'pin'),
              ),
              ListTile(
                leading: Icon(
                  chat.archived ? Icons.unarchive : Icons.archive_outlined,
                ),
                title: Text(
                  chat.archived
                      ? state.strings.unarchive
                      : state.strings.archive,
                ),
                onTap: () => Navigator.pop(context, 'archive'),
              ),
              ListTile(
                leading: const Icon(Icons.folder_outlined),
                title: Text(
                  chat.folder == null
                      ? state.strings.addToFolder
                      : state.strings.folderNamed(chat.folder!),
                ),
                onTap: () => Navigator.pop(context, 'folder'),
              ),
              ListTile(
                leading: Icon(chat.favorite ? Icons.star : Icons.star_border),
                title: Text(
                  chat.favorite
                      ? state.strings.removeFromFavorites
                      : state.strings.favorite,
                ),
                onTap: () => Navigator.pop(context, 'favorite'),
              ),
              ListTile(
                leading: Icon(chat.muted ? Icons.volume_up : Icons.volume_off),
                title: Text(
                  chat.muted ? state.strings.unmute : state.strings.mute,
                ),
                onTap: () => Navigator.pop(context, 'mute'),
              ),
              ListTile(
                leading: Icon(chat.lockedChat ? Icons.lock_open : Icons.lock),
                title: Text(
                  chat.lockedChat
                      ? state.strings.unlockChat
                      : state.strings.lockChat,
                ),
                subtitle: Text(state.strings.hiddenBehindPin),
                onTap: () => Navigator.pop(context, 'lock'),
              ),
              if (chat.kind == ChatKind.dm)
                ListTile(
                  leading: const Icon(Icons.block),
                  title: Text(
                    state.isBlockedChat(chat)
                        ? state.strings.unblock
                        : state.strings.block,
                  ),
                  onTap: () => Navigator.pop(context, 'block'),
                ),
            ],
          ),
        ),
      ),
    );
    if (choice == null || !mounted) return;
    try {
      await _applyMenuChoice(choice, chat);
    } on StateError catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(e.message)));
      }
    }
  }

  Future<void> _applyMenuChoice(String choice, Chat chat) async {
    final state = widget.state;
    switch (choice) {
      case 'lock':
        await state.setChatLocked(chat, !chat.lockedChat);
      case 'block':
        await confirmBlock(context, state, chat);
      case 'pin':
        await state.setChatPinned(chat, !chat.pinnedChat);
      case 'archive':
        await state.setChatArchived(chat, !chat.archived);
      case 'favorite':
        await state.setChatFavorite(chat, !chat.favorite);
      case 'mute':
        await state.setChatMuted(chat, !chat.muted);
      case 'folder':
        await _folderPicker(chat);
    }
  }

  Future<void> _folderPicker(Chat chat) async {
    final folders = chatFolders(widget.state.chats);
    final controller = TextEditingController();
    final choice = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(widget.state.strings.folder),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final f in folders)
                ListTile(
                  leading: const Icon(Icons.folder),
                  title: Text(f),
                  trailing: chat.folder == f ? const Icon(Icons.check) : null,
                  onTap: () => Navigator.pop(context, f),
                ),
              if (chat.folder != null)
                ListTile(
                  leading: const Icon(Icons.folder_off_outlined),
                  title: Text(widget.state.strings.removeFromFolder),
                  onTap: () => Navigator.pop(context, ''),
                ),
              TextField(
                controller: controller,
                decoration: InputDecoration(
                  hintText: widget.state.strings.newFolderHint,
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(widget.state.strings.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: Text(widget.state.strings.save),
          ),
        ],
      ),
    );
    if (choice == null) return;
    await widget.state.setChatFolder(chat, choice.isEmpty ? null : choice);
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final strings = state.strings;
    final folders = chatFolders(state.visibleChats);
    // A folder that no longer exists (last chat removed) falls
    // back to All instead of showing a dead empty view.
    final folder = (_folder != null && folders.contains(_folder))
        ? _folder
        : null;
    // Locked chats live in their folder, never in this list.
    final chats = filterChats(
      state.visibleChats,
      filter: _filter,
      folder: folder,
    )..sort(compareChatsForHome);
    final labels = <ChatFilter, String>{
      ChatFilter.all: strings.all,
      ChatFilter.unread: strings.unread,
      ChatFilter.groups: strings.groups,
      ChatFilter.dms: strings.dms,
      ChatFilter.favorites: strings.favorites,
      ChatFilter.archived: strings.archived,
    };
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 6, 14, 2),
          child: InkWell(
            key: const ValueKey('home-search'),
            borderRadius: BorderRadius.circular(24),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => SearchScreen(state: state),
              ),
            ),
            child: Container(
              constraints: const BoxConstraints(minHeight: 42),
              padding: const EdgeInsets.symmetric(horizontal: 16),
              decoration: BoxDecoration(
                color: Theme.of(context).brightness == Brightness.dark
                    ? const Color(0xFF1F2C34)
                    : const Color(0xFFF0F2F5),
                borderRadius: BorderRadius.circular(24),
              ),
              child: Row(
                children: [
                  const Icon(Icons.search, size: 20),
                  const SizedBox(width: 12),
                  Flexible(
                    child: Text(
                      strings.searchChats,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (state.showIdentityBanner)
          MaterialBanner(
            content: const Text(
              'Set up your ID so friends can find you by '
              '@username or code.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => SetupIdScreen(
                      state: state,
                      onDone: () => Navigator.of(context).pop(),
                    ),
                  ),
                ),
                child: const Text('Set up ID'),
              ),
            ],
          ),
        if (state.notificationsDenied)
          MaterialBanner(
            content: const Text(
              'Notifications are off — messages only alert you '
              'when you open the app.',
            ),
            actions: [
              TextButton(
                onPressed: () => state.permissions.openSettings(),
                child: const Text('Allow'),
              ),
            ],
          ),
        ListTile(
          dense: true,
          leading: const CircleAvatar(
            radius: 20,
            child: Icon(Icons.add_circle_outline, size: 20),
          ),
          title: Text(strings.status),
          subtitle: Text(strings.statusSubtitle),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => StatusScreen(state: state)),
          ),
        ),
        if (state.lockedChats.isNotEmpty)
          ListTile(
            dense: true,
            leading: const Icon(Icons.lock),
            title: Text(strings.lockedChats),
            trailing: Badge(label: Text('${state.lockedChats.length}')),
            onTap: () => openLockedChats(context, state, widget.onOpenChat),
          ),
        SizedBox(
          height: 56,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            children: [
              for (final f in ChatFilter.values)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(labels[f]!),
                    selected: folder == null && _filter == f,
                    onSelected: (_) => setState(() {
                      _filter = f;
                      _folder = null;
                    }),
                  ),
                ),
              for (final name in folders)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    avatar: const Icon(Icons.folder, size: 16),
                    label: Text(name),
                    selected: folder == name,
                    onSelected: (_) => setState(() => _folder = name),
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: chats.isEmpty
              ? Center(
                  child: Text(
                    state.chats.isEmpty
                        ? strings.noChats
                        : folder != null
                        ? strings.noChatsInFolder(folder)
                        : _filter == ChatFilter.archived
                        ? strings.noArchivedChats
                        : strings.nothingHereYet,
                  ),
                )
              : ListView.builder(
                  // Fixed extent only at normal text size; large
                  // text needs rows to grow instead of clipping.
                  itemExtent: MediaQuery.textScalerOf(context).scale(1) > 1.15
                      ? null
                      : 72,
                  cacheExtent: state.lowRamMode ? 240 : 720,
                  itemCount: chats.length,
                  itemBuilder: (context, i) {
                    final chat = chats[i];
                    return Semantics(
                      button: true,
                      excludeSemantics: true,
                      onTap: () => widget.onOpenChat(chat),
                      onLongPress: () => _chatMenu(chat),
                      label: [
                        chat.title,
                        if (chat.left)
                          strings.youLeftGroup
                        else if (chat.lastMessage.isNotEmpty)
                          chat.lastMessage,
                        if (chat.unread > 0) strings.unreadLabel(chat.unread),
                        if (chat.pinnedChat) strings.pin,
                        if (chat.muted) strings.mute,
                        if (chat.favorite) strings.favorite,
                        _timeLabel(strings, chat.lastAt),
                      ].where((e) => e.isNotEmpty).join(', '),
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
                                      color: Theme.of(
                                        context,
                                      ).scaffoldBackgroundColor,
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
                                style: TextStyle(
                                  fontSize: 16.5,
                                  fontWeight: chat.unread > 0
                                      ? FontWeight.w700
                                      : FontWeight.w600,
                                ),
                              ),
                            ),
                            if (chat.kind == ChatKind.group &&
                                state.presenceBadge(chat).online > 0) ...[
                              const SizedBox(width: 6),
                              Text(
                                strings.onlineCount(
                                  state.presenceBadge(chat).online,
                                ),
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(color: XColors.buttonGreen),
                              ),
                            ],
                          ],
                        ),
                        subtitle: Text(
                          chat.left
                              ? strings.youLeftGroup
                              : chat.joinState == 'checking'
                              ? 'Checking this group… messaging locked'
                              : chat.joinState == 'waiting'
                              ? strings.waitingApproval
                              : chat.joinState == 'full'
                              ? strings.groupFull
                              : chat.lastMessage.isEmpty
                              ? switch (chat.kind) {
                                  ChatKind.group => strings.group,
                                  ChatKind.dm =>
                                    chat.username != null
                                        ? '@${chat.username}'
                                        : strings.directMessage,
                                  ChatKind.saved => strings.savedNotes,
                                }
                              : state.chatOnline(chat) &&
                                    chat.kind == ChatKind.dm
                              ? '${strings.online} · ${chat.lastMessage}'
                              : chat.lastMessage,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerRight,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              Text(
                                _timeLabel(strings, chat.lastAt),
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: chat.unread > 0
                                      ? FontWeight.w700
                                      : FontWeight.w400,
                                  color: chat.unread > 0
                                      ? XColors.buttonGreen
                                      : null,
                                ),
                              ),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (chat.pinnedChat)
                                    const Icon(Icons.push_pin, size: 14),
                                  if (chat.favorite)
                                    const Icon(Icons.star, size: 14),
                                  if (chat.muted)
                                    const Icon(Icons.volume_off, size: 14),
                                  if (chat.unread > 0)
                                    Badge(label: Text('${chat.unread}')),
                                ],
                              ),
                            ],
                          ),
                        ),
                        onTap: () => widget.onOpenChat(chat),
                        onLongPress: () => _chatMenu(chat),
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
Future<void> openChat(
  BuildContext context,
  AppState state,
  Chat chat, {
  String? focusMessageId,
}) async {
  await state.openedChat(chat.id);
  if (!context.mounted) return;
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) =>
          ChatScreen(state: state, chat: chat, focusMessageId: focusMessageId),
    ),
  );
  await state.reloadChats();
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
      appBar: AppBar(title: Text(state.strings.lockedChats)),
      body: AnimatedBuilder(
        animation: state,
        builder: (context, _) {
          final chats = state.lockedChats;
          if (chats.isEmpty) {
            return Center(child: Text(state.strings.noLockedChats));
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
                onLongPress: () async {
                  // Unlock from inside the folder.
                  await state.setChatLocked(chat, false);
                },
              );
            },
          );
        },
      ),
    );
  }
}
