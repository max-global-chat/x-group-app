import 'models.dart';

/// Feature-gap slice (Dec 2026 research, docs/FEATURE-GAPS.md):
/// scheduled messages, chat pin/archive/folders+filters, local
/// message search, multi-select forward, message reminders.
///
/// Everything here is LOCAL-FIRST and E2EE-compatible by
/// construction: scheduled text and reminders live only in this
/// phone's SQLite until due, then travel through the normal
/// encrypted send path. No server ever holds a scheduled
/// plaintext, a folder name, or a search query — unlike cloud
/// messengers where organization/search happen server-side.

/// A text message queued on-device to send at [sendAt] (ms epoch).
class ScheduledMessage {
  const ScheduledMessage({
    required this.id,
    required this.chatId,
    required this.body,
    required this.sendAt,
    required this.createdAt,
  });
  final String id;
  final String chatId;
  final String body;
  final int sendAt;
  final int createdAt;

  Map<String, Object?> toMap() => {
    'id': id,
    'chat_id': chatId,
    'body': body,
    'send_at': sendAt,
    'created_at': createdAt,
  };

  factory ScheduledMessage.fromMap(Map<String, Object?> m) => ScheduledMessage(
    id: m['id']! as String,
    chatId: m['chat_id']! as String,
    body: m['body']! as String,
    sendAt: (m['send_at'] as int?) ?? 0,
    createdAt: (m['created_at'] as int?) ?? 0,
  );
}

/// "Remind me about this message" — local only. When due, the
/// snippet lands in Saved messages + a local notification; if the
/// app was closed it fires on next open (never a server push of
/// message content).
class MessageReminder {
  const MessageReminder({
    required this.id,
    required this.chatId,
    required this.messageId,
    required this.snippet,
    required this.remindAt,
    required this.createdAt,
    this.done = false,
  });
  final String id;
  final String chatId;
  final String messageId;
  final String snippet;
  final int remindAt;
  final int createdAt;
  final bool done;

  Map<String, Object?> toMap() => {
    'id': id,
    'chat_id': chatId,
    'message_id': messageId,
    'snippet': snippet,
    'remind_at': remindAt,
    'created_at': createdAt,
    'done': done ? 1 : 0,
  };

  factory MessageReminder.fromMap(Map<String, Object?> m) => MessageReminder(
    id: m['id']! as String,
    chatId: m['chat_id']! as String,
    messageId: m['message_id']! as String,
    snippet: (m['snippet'] as String?) ?? '',
    remindAt: (m['remind_at'] as int?) ?? 0,
    createdAt: (m['created_at'] as int?) ?? 0,
    done: ((m['done'] as int?) ?? 0) == 1,
  );
}

/// Built-in home filters; custom folders are free-text names on
/// the chat row and appear as extra chips.
enum ChatFilter { all, unread, groups, dms, favorites, archived }

/// Apply a built-in filter (or a custom [folder]) to [chats].
/// Archived chats hide from every view except Archived/folder —
/// WhatsApp/Telegram behaviour: archiving declutters, never deletes.
List<Chat> filterChats(
  List<Chat> chats, {
  ChatFilter filter = ChatFilter.all,
  String? folder,
}) {
  if (folder != null) {
    return chats.where((c) => c.folder == folder).toList();
  }
  return switch (filter) {
    ChatFilter.all => chats.where((c) => !c.archived).toList(),
    ChatFilter.unread =>
      chats.where((c) => !c.archived && c.unread > 0).toList(),
    ChatFilter.groups =>
      chats.where((c) => !c.archived && c.kind == ChatKind.group).toList(),
    ChatFilter.dms =>
      chats.where((c) => !c.archived && c.kind == ChatKind.dm).toList(),
    ChatFilter.favorites =>
      chats.where((c) => !c.archived && c.favorite).toList(),
    ChatFilter.archived => chats.where((c) => c.archived).toList(),
  };
}

/// Distinct custom folder names, alphabetical.
List<String> chatFolders(List<Chat> chats) {
  final names = <String>{
    for (final c in chats)
      if (c.folder != null && c.folder!.trim().isNotEmpty) c.folder!.trim(),
  }.toList()..sort();
  return names;
}

/// Pinned first (newest pin first), then most recent activity.
int compareChatsForHome(Chat a, Chat b) {
  if (a.pinnedChat != b.pinnedChat) return a.pinnedChat ? -1 : 1;
  if (a.pinnedAt != b.pinnedAt) return b.pinnedAt.compareTo(a.pinnedAt);
  if (a.lastAt != b.lastAt) return b.lastAt.compareTo(a.lastAt);
  return a.title.compareTo(b.title);
}

/// Message-search kinds (local decrypted history only).
enum MessageSearchKind { all, media, links, starred }

/// Pure predicate mirroring the SQL search, for tests/UI reuse.
bool messageMatchesSearch(
  Message m, {
  required String query,
  MessageSearchKind kind = MessageSearchKind.all,
}) {
  if (m.deleted || m.locked || m.viewOnce || m.expiresAt != null) return false;
  final q = query.trim().toLowerCase();
  if (q.isNotEmpty &&
      !m.body.toLowerCase().contains(q) &&
      !(m.mediaName ?? '').toLowerCase().contains(q) &&
      !m.sender.toLowerCase().contains(q)) {
    return false;
  }
  return switch (kind) {
    MessageSearchKind.all => true,
    MessageSearchKind.media => m.hasMedia,
    MessageSearchKind.links =>
      m.body.contains('http://') || m.body.contains('https://'),
    MessageSearchKind.starred => m.starred,
  };
}

/// Schedule validation: at least 1 minute ahead, at most 1 year
/// (generous vs WhatsApp's 14 days — the queue is on-device, so a
/// long horizon costs nothing). Returns an error or null.
String? validateSchedule(int sendAtMs, int nowMs) {
  if (sendAtMs < nowMs + 60 * 1000) {
    return 'Pick a time at least 1 minute from now.';
  }
  if (sendAtMs > nowMs + 365 * 24 * 60 * 60 * 1000) {
    return 'Pick a time within the next year.';
  }
  return null;
}

/// Reminder presets: (label, offset from now).
const reminderPresets = <(String, Duration)>[
  ('In 1 hour', Duration(hours: 1)),
  ('In 3 hours', Duration(hours: 3)),
  ('Tomorrow', Duration(days: 1)),
  ('Next week', Duration(days: 7)),
];

/// Forwardable = readable content we can re-send through the
/// normal encrypted path. Locked/deleted/poll messages are not
/// forwarded (a poll's votes belong to its original chat).
bool isForwardable(Message m) =>
    !m.deleted && !m.locked && !m.isPoll && !m.viewOnce && m.expiresAt == null;

/// Text to forward when the original media file is not on this
/// phone: caption if any, else an honest placeholder naming the
/// file (never a dead server link — media keys stay in-chat).
String forwardFallbackText(Message m) {
  if (m.viewOnce || m.expiresAt != null || m.locked || m.deleted) return '';
  if (m.body.trim().isNotEmpty) return m.body.trim();
  if (m.hasMedia) return '📎 ${m.mediaName ?? 'File'} (forwarded)';
  return '';
}

/// ---- Status / Stories (24h, privacy-first) ----
///
/// A status is shared ONLY with the audience the author picks,
/// as a Signal-encrypted side event into those existing DM/group
/// rooms — there is no public status feed, no server copy, and
/// no audience beyond people you already chat with. Every status
/// expires 24h after posting and is swept from this phone.
