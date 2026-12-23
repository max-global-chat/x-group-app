import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'feature_gaps.dart';
import 'group_meta.dart';
import 'privacy/privacy_database.dart';
import 'models.dart';

/// Local-first SQLite store. Chats/messages live on the phone until the
/// user deletes them; the server is delivery/backfill, not the archive.
class AppDatabase {
  AppDatabase(this._db);
  final Database _db;

  /// Schema v10: Phase 1-5 integrated schema (single bump).
  static const _version = 12;
  static int get schemaVersion => _version;

  /// Raw handle for the Signal stores (same SQLite file, own tables).
  Database get raw => _db;

  /// Home-list snippet that never leaks view-once/disappearing/
  /// locked content (captions and filenames included).
  static String safeSnippet(Message m) {
    if (m.deleted) return 'This message was deleted';
    if (m.locked) return ''; // invisible until readable
    if (m.viewOnce) return m.isImage ? 'View-once photo' : 'View-once video';
    if (m.expiresAt != null) return 'Disappearing message';
    return m.body;
  }

  static Future<void> purgeFiles(Iterable<String?> paths) async {
    for (final path in paths) {
      if (path == null || path.isEmpty) continue;
      for (final candidate in [path, '$path.part']) {
        try {
          await File(candidate).delete();
        } catch (_) {}
      }
    }
  }

  static Future<AppDatabase> open({
    String? path,
    bool singleInstance = true,
  }) async {
    final dbPath = path ?? p.join(await getDatabasesPath(), 'x_group.db');
    final db = await openDatabase(
      dbPath,
      version: _version,
      singleInstance: singleInstance,
      onUpgrade: (db, oldVersion, _) async {
        // v10 (Phase 1-5 integration): ONE idempotent ensure-all
        // migration. Every column add checks PRAGMA first and every
        // table/index uses IF NOT EXISTS, so upgrading from v7 (or
        // any older/partially-migrated build, process death
        // mid-migration included) converges to the same schema as
        // a fresh install, and re-running it is a no-op.
        Future<void> addColumn(String table, String column) async {
          final rows = await db.rawQuery('PRAGMA table_info($table)');
          if (rows.isEmpty) return; // table created below, full shape
          final name = column.split(' ').first;
          if (rows.any((r) => r['name'] == name)) return;
          await db.execute('ALTER TABLE $table ADD COLUMN $column');
        }

        const chatColumns = [
          'description TEXT',
          'logo TEXT',
          'created_by TEXT',
          'created_at INTEGER NOT NULL DEFAULT 0',
          'disappear_ms INTEGER NOT NULL DEFAULT 0',
          'favorite INTEGER NOT NULL DEFAULT 0',
          "media_visibility TEXT NOT NULL DEFAULT 'default'",
          "auto_download TEXT NOT NULL DEFAULT 'default'",
          'left_group INTEGER NOT NULL DEFAULT 0',
          "join_state TEXT NOT NULL DEFAULT 'joined'",
          'locked_chat INTEGER NOT NULL DEFAULT 0',
          'blocked INTEGER NOT NULL DEFAULT 0',
          'pinned_at INTEGER NOT NULL DEFAULT 0',
          'archived INTEGER NOT NULL DEFAULT 0',
          'folder TEXT',
        ];
        const messageColumns = [
          'locked INTEGER NOT NULL DEFAULT 0',
          'sender_pubkey TEXT',
          'sender_id TEXT',
          'sender_username TEXT',
          'deleted INTEGER NOT NULL DEFAULT 0',
          'deleted_by TEXT',
          'media_path TEXT',
          'media_name TEXT',
          'media_type TEXT',
          'media_size INTEGER NOT NULL DEFAULT 0',
          'media_url TEXT',
          'media_data TEXT',
          'envelope_skm TEXT',
          'envelope_dist TEXT',
          'expires_at INTEGER',
          'reply_to_id TEXT',
          'reply_to_sender TEXT',
          'reply_to_snippet TEXT',
          'edited INTEGER NOT NULL DEFAULT 0',
          'edited_ts INTEGER',
          'starred INTEGER NOT NULL DEFAULT 0',
          'pinned INTEGER NOT NULL DEFAULT 0',
          'pinned_ts INTEGER NOT NULL DEFAULT 0',
          'duration_ms INTEGER NOT NULL DEFAULT 0',
          'peaks TEXT',
          'media_key TEXT',
          'media_iv TEXT',
          'media_tag TEXT',
          'media_hash TEXT',
          'poll_json TEXT',
          'thumb_path TEXT',
          'media_chunks TEXT',
          'sticker INTEGER NOT NULL DEFAULT 0',
          'contact_json TEXT',
          'event_json TEXT',
          'view_once INTEGER NOT NULL DEFAULT 0',
          'view_once_opened INTEGER NOT NULL DEFAULT 0',
          'delivered_at INTEGER',
          'read_at INTEGER',
        ];
        for (final col in chatColumns) {
          await addColumn('chats', col);
        }
        for (final col in messageColumns) {
          await addColumn('messages', col);
        }
        await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_messages_chat '
          'ON messages(chat_id, created_at)',
        );
        await db.execute(
          'CREATE TABLE IF NOT EXISTS outbox('
          'message_id TEXT PRIMARY KEY, chat_id TEXT NOT NULL, '
          'attempts INTEGER NOT NULL DEFAULT 0, '
          'next_retry INTEGER NOT NULL DEFAULT 0)',
        );
        await db.execute(
          'CREATE TABLE IF NOT EXISTS settings'
          '(key TEXT PRIMARY KEY, value TEXT)',
        );
        await _createNotifiedAlerts(db);
        // v12 seed: every message already filed before this
        // update has already had its chance to alert (or was
        // read silently). Seeding stops the update itself —
        // and every later app open/pull/resume — from
        // re-notifying the same old message (23 Dec report).
        await db.execute(
          'INSERT OR IGNORE INTO notified_alerts(alert_id, chat_id, at_ms) '
          'SELECT id, chat_id, created_at FROM messages WHERE mine = 0',
        );
        for (final sql in signalTables) {
          await db.execute(sql);
        }
        await _createGroupTables(db);
        await addColumn('members_seen', 'joined_at INTEGER NOT NULL DEFAULT 0');
        await _createSlice6Tables(db);
        await _createPollTables(db);
        await _createHardeningIndexes(db);
        await _createMediaSyncTables(db);
        await _createCardTables(db);
        await _createHeldTable(db);
        await addColumn('held_messages', 'payload_json TEXT');
        await createPrivacyTables(db);
        await _createFeatureGapTables(db);
        // Obsolete duplicate stores from pre-integration branches:
        // receipts live in `receipts`, status in `status_updates`.
        await db.execute('DROP TABLE IF EXISTS message_receipts');
        await db.execute('DROP TABLE IF EXISTS status_posts');
      },
      onCreate: (db, _) async {
        final batch = db.batch();
        batch.execute('''
          CREATE TABLE chats(
            id TEXT PRIMARY KEY, kind TEXT NOT NULL, title TEXT NOT NULL,
            username TEXT, code TEXT, peer_pubkey TEXT,
            last_message TEXT NOT NULL DEFAULT '', last_at INTEGER NOT NULL DEFAULT 0,
            unread INTEGER NOT NULL DEFAULT 0, muted INTEGER NOT NULL DEFAULT 0,
            description TEXT, logo TEXT, created_by TEXT,
            created_at INTEGER NOT NULL DEFAULT 0,
            disappear_ms INTEGER NOT NULL DEFAULT 0,
            favorite INTEGER NOT NULL DEFAULT 0,
            media_visibility TEXT NOT NULL DEFAULT 'default',
            auto_download TEXT NOT NULL DEFAULT 'default',
            left_group INTEGER NOT NULL DEFAULT 0,
            join_state TEXT NOT NULL DEFAULT 'joined',
            locked_chat INTEGER NOT NULL DEFAULT 0,
            blocked INTEGER NOT NULL DEFAULT 0,
            pinned_at INTEGER NOT NULL DEFAULT 0,
            archived INTEGER NOT NULL DEFAULT 0, folder TEXT)''');
        batch.execute('''
          CREATE TABLE messages(
            id TEXT PRIMARY KEY, chat_id TEXT NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
            sender TEXT NOT NULL, body TEXT NOT NULL, created_at INTEGER NOT NULL,
            mine INTEGER NOT NULL DEFAULT 1, status TEXT NOT NULL DEFAULT 'pending',
            locked INTEGER NOT NULL DEFAULT 0, sender_pubkey TEXT,
            sender_id TEXT, sender_username TEXT, deleted INTEGER NOT NULL DEFAULT 0, deleted_by TEXT,
            media_path TEXT, media_name TEXT, media_type TEXT,
            media_size INTEGER NOT NULL DEFAULT 0, media_url TEXT, media_data TEXT,
            envelope_skm TEXT, envelope_dist TEXT, expires_at INTEGER,
            reply_to_id TEXT, reply_to_sender TEXT, reply_to_snippet TEXT,
            edited INTEGER NOT NULL DEFAULT 0, edited_ts INTEGER,
            starred INTEGER NOT NULL DEFAULT 0, pinned INTEGER NOT NULL DEFAULT 0,
            pinned_ts INTEGER NOT NULL DEFAULT 0,
            duration_ms INTEGER NOT NULL DEFAULT 0, peaks TEXT,
            media_key TEXT, media_iv TEXT, media_tag TEXT, media_hash TEXT,
            poll_json TEXT, thumb_path TEXT, media_chunks TEXT,
            sticker INTEGER NOT NULL DEFAULT 0,
            contact_json TEXT, event_json TEXT,
            view_once INTEGER NOT NULL DEFAULT 0,
            view_once_opened INTEGER NOT NULL DEFAULT 0,
            delivered_at INTEGER, read_at INTEGER)''');
        batch.execute(
          'CREATE INDEX idx_messages_chat ON messages(chat_id, created_at)',
        );
        // Durable outbox: message + outbox row commit in ONE transaction.
        batch.execute(
          '''
          CREATE TABLE outbox(
            message_id TEXT PRIMARY KEY, chat_id TEXT NOT NULL,
            attempts INTEGER NOT NULL DEFAULT 0, next_retry INTEGER NOT NULL DEFAULT 0)''',
        );
        batch.execute(
          'CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)',
        );
        batch.execute(
          'CREATE TABLE notified_alerts('
          'alert_id TEXT PRIMARY KEY, chat_id TEXT NOT NULL, '
          'at_ms INTEGER NOT NULL DEFAULT 0)',
        );
        for (final sql in signalTables) {
          batch.execute(sql);
        }
        await batch.commit(noResult: true);
        await _createGroupTables(db);
        await _createSlice6Tables(db);
        await _createPollTables(db);
        await _createHardeningIndexes(db);
        await _createMediaSyncTables(db);
        await _createCardTables(db);
        await _createHeldTable(db);
        await createPrivacyTables(db);
        await _createFeatureGapTables(db);
      },
    );
    return AppDatabase(db);
  }

  static Future<void> _createNotifiedAlerts(Database db) async {
    await db.execute(
      'CREATE TABLE IF NOT EXISTS notified_alerts('
      'alert_id TEXT PRIMARY KEY, chat_id TEXT NOT NULL, '
      'at_ms INTEGER NOT NULL DEFAULT 0)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_notified_alerts_chat '
      'ON notified_alerts(chat_id, at_ms)',
    );
  }

  /// Atomic persistent claim: true only for the FIRST caller
  /// (any isolate/process, ever) to alert for [alertId].
  /// INSERT OR IGNORE on the PK is the lock — concurrent
  /// pull/wake/resume/restart cannot both win. This is the
  /// never-re-notify-same-mid guarantee; in-memory seen-sets
  /// reset on every app open and were the repeat source.
  Future<bool> claimNotification(String alertId, String chatId) async {
    if (alertId.isEmpty) return true;
    final now = DateTime.now().millisecondsSinceEpoch;
    final rowId = await _db.insert('notified_alerts', {
      'alert_id': alertId,
      'chat_id': chatId,
      'at_ms': now,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    if (rowId != 0) {
      // Bounded: 90 days is far beyond any FCM TTL (7d) or
      // pull replay window.
      unawaitedPrune(now);
    }
    return rowId != 0;
  }

  void unawaitedPrune(int now) {
    _db
        .delete(
          'notified_alerts',
          where: 'at_ms > 0 AND at_ms < ?',
          whereArgs: [now - 90 * 86400000],
        )
        .then((_) {}, onError: (_) {});
  }

  /// Release a claim whose alert never displayed (plugin
  /// throw), so a later pull may alert once — still never twice.
  Future<void> releaseNotificationClaim(String alertId) => _db.delete(
    'notified_alerts',
    where: 'alert_id = ?',
    whereArgs: [alertId],
  );

  Future<bool> hasNotified(String alertId) async {
    final rows = await _db.query(
      'notified_alerts',
      columns: ['alert_id'],
      where: 'alert_id = ?',
      whereArgs: [alertId],
    );
    return rows.isNotEmpty;
  }

  Future<List<Chat>> chats() async {
    final rows = await _db.query(
      'chats',
      orderBy: '(pinned_at > 0) DESC, pinned_at DESC, last_at DESC, title ASC',
    );
    return rows.map(Chat.fromMap).toList();
  }

  Future<Chat?> chat(String id) async {
    final rows = await _db.query('chats', where: 'id = ?', whereArgs: [id]);
    return rows.isEmpty ? null : Chat.fromMap(rows.first);
  }

  /// Upsert a chat, PRESERVING local organization (pin/archive/
  /// folder) from the existing row: sync/group code rebuilds Chat
  /// objects from meta and must never silently unpin/unarchive a
  /// chat the user arranged. Organization changes go through
  /// [updateChatOrganization] only.
  Future<void> upsertChat(Chat chat) async {
    final existing = await this.chat(chat.id);
    final merged = existing == null
        ? chat
        : chat.copyWith(
            pinnedAt: existing.pinnedAt,
            archived: existing.archived,
            folder: existing.folder,
            clearFolder: existing.folder == null,
          );
    await _db.insert(
      'chats',
      merged.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> updateChatOrganization(
    String chatId, {
    int? pinnedAt,
    bool? archived,
    String? folder,
    bool clearFolder = false,
  }) async {
    final values = <String, Object?>{
      'pinned_at': ?pinnedAt,
      if (archived != null) 'archived': archived ? 1 : 0,
      if (clearFolder) 'folder': null else 'folder': ?folder,
    };
    if (values.isEmpty) return;
    await _db.update('chats', values, where: 'id = ?', whereArgs: [chatId]);
  }

  /// Latest [limit] messages, oldest-first for display. (Was
  /// ASC LIMIT: chats over the cap showed the oldest page and
  /// new messages never appeared.) Use [messagesPage] to page
  /// further back 30-50 at a time.
  Future<List<Message>> messages(String chatId, {int limit = 200}) async {
    final page = await messagesPage(chatId, limit: limit);
    return page.messages;
  }

  /// One page ending before ([beforeCreatedAt],[beforeId])
  /// (exclusive cursor; null = newest page). Returns messages
  /// oldest-first plus whether older history exists.
  Future<({List<Message> messages, bool hasMore})> messagesPage(
    String chatId, {
    int limit = 40,
    int? beforeCreatedAt,
    String? beforeId,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final capped = limit.clamp(1, 500);
    final where = StringBuffer(
      'chat_id = ? AND locked = 0 AND (expires_at IS NULL OR expires_at > ?)',
    );
    final args = <Object?>[chatId, now];
    if (beforeCreatedAt != null && beforeId != null) {
      where.write(' AND (created_at < ? OR (created_at = ? AND id < ?))');
      args.addAll([beforeCreatedAt, beforeCreatedAt, beforeId]);
    }
    final rows = await _db.query(
      'messages',
      where: where.toString(),
      whereArgs: args,
      orderBy: 'created_at DESC, id DESC',
      limit: capped + 1,
    );
    final hasMore = rows.length > capped;
    final page = rows.take(capped).toList().reversed;
    return (messages: page.map(Message.fromMap).toList(), hasMore: hasMore);
  }

  /// One query for every poll's votes in a chat (was N+1: one
  /// query per poll on every chat load).
  Future<Map<String, List<PollVote>>> pollVotesForChat(String chatId) async {
    final rows = await _db.query(
      'poll_votes',
      where: 'chat_id=?',
      whereArgs: [chatId],
      orderBy: 'ts DESC',
    );
    final out = <String, List<PollVote>>{};
    for (final r in rows) {
      final v = PollVote(
        chatId: r['chat_id']! as String,
        pollId: r['poll_id']! as String,
        byId: r['by_id']! as String,
        byName: (r['by_name'] as String?) ?? '',
        options: ((r['options'] as String?) ?? '')
            .split(',')
            .where((e) => e.isNotEmpty)
            .map((e) => int.tryParse(e) ?? -1)
            .where((e) => e >= 0)
            .toList(),
        ts: (r['ts'] as int?) ?? 0,
        voterPub: r['voter_pub'] as String?,
      );
      if (v.options.isEmpty) continue;
      (out[v.pollId] ??= []).add(v);
    }
    return out;
  }

  /// Batch ingest in ONE transaction (backfill/pull pages):
  /// dedupe by id, unread/preview move once per chat, not per row.
  Future<int> insertIncomingBatch(
    List<Message> messages, {
    bool countUnread = true,
  }) async {
    if (messages.isEmpty) return 0;
    var inserted = 0;
    await _db.transaction((txn) async {
      final byChat = <String, List<Message>>{};
      for (final m in messages) {
        final rowId = await txn.insert(
          'messages',
          m.toMap(),
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
        if (rowId == 0) continue;
        inserted++;
        (byChat[m.chatId] ??= []).add(m);
      }
      for (final entry in byChat.entries) {
        final readable = entry.value.where((m) => !m.locked).toList();
        if (readable.isEmpty) continue; // invisible until readable
        final newest = readable.reduce(
          (a, b) => a.createdAt >= b.createdAt ? a : b,
        );
        await txn.rawUpdate(
          'UPDATE chats SET '
          'last_message = CASE WHEN ? >= last_at THEN ? ELSE last_message END, '
          'last_at = MAX(last_at, ?), unread = unread + ? WHERE id = ?',
          [
            newest.createdAt,
            safeSnippet(newest),
            newest.createdAt,
            // Unread/badge count readable messages only: a
            // pending-decrypt row counts when it unlocks.
            countUnread ? entry.value.where((m) => !m.locked).length : 0,
            entry.key,
          ],
        );
      }
    });
    return inserted;
  }

  /// Messages by id in one query (reply chains, forwards).
  Future<Map<String, Message>> messagesByIds(List<String> ids) async {
    if (ids.isEmpty) return const {};
    final marks = List.filled(ids.length, '?').join(',');
    final rows = await _db.query(
      'messages',
      where: 'id IN ($marks)',
      whereArgs: ids,
    );
    return {for (final r in rows) r['id']! as String: Message.fromMap(r)};
  }

  /// Recent messages across chats for on-device smart search.
  /// Bounded; text never leaves the phone.
  Future<List<Message>> recentMessages({int limit = 2000}) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final rows = await _db.rawQuery(
      'SELECT m.* FROM messages m JOIN chats c ON c.id = m.chat_id '
      'WHERE m.deleted = 0 AND m.locked = 0 AND m.view_once = 0 '
      'AND c.locked_chat = 0 '
      'AND (m.expires_at IS NULL OR m.expires_at > ?) '
      'ORDER BY m.created_at DESC LIMIT ?',
      [now, limit],
    );
    return rows.map(Message.fromMap).toList();
  }

  /// Apply a checklist toggle (any member may tick a task).
  /// LWW by edited_ts so replayed side events cannot flip twice.
  Future<bool> applyChecklistBody(String id, String body, int ts) async {
    final rows = await _db.query(
      'messages',
      columns: ['edited_ts', 'deleted'],
      where: 'id=?',
      whereArgs: [id],
    );
    if (rows.isEmpty || rows.first['deleted'] == 1) return false;
    if (ts <= ((rows.first['edited_ts'] as int?) ?? 0)) return false;
    await _db.update(
      'messages',
      {'body': body, 'edited_ts': ts},
      where: 'id=?',
      whereArgs: [id],
    );
    return true;
  }

  static Future<void> _createHardeningIndexes(Database db) async {
    // Phase-4: every hot query path gets an index. IF NOT EXISTS
    // keeps the migration idempotent after process death.
    for (final sql in const [
      'CREATE INDEX IF NOT EXISTS idx_chats_last_at ON chats(last_at DESC)',
      'CREATE INDEX IF NOT EXISTS idx_messages_chat_pinned ON messages(chat_id, pinned, pinned_ts)',
      'CREATE INDEX IF NOT EXISTS idx_messages_starred ON messages(starred, created_at DESC)',
      'CREATE INDEX IF NOT EXISTS idx_messages_expires ON messages(expires_at) WHERE expires_at IS NOT NULL',
      'CREATE INDEX IF NOT EXISTS idx_messages_locked ON messages(locked, chat_id, created_at)',
      'CREATE INDEX IF NOT EXISTS idx_messages_reply ON messages(reply_to_id)',
      'CREATE INDEX IF NOT EXISTS idx_messages_sender ON messages(chat_id, sender_id, created_at)',
      'CREATE INDEX IF NOT EXISTS idx_outbox_due ON outbox(next_retry, chat_id)',
      'CREATE INDEX IF NOT EXISTS idx_side_outbox_due ON side_outbox(next_retry, chat_id)',
      'CREATE INDEX IF NOT EXISTS idx_members_pubkey ON members_seen(pubkey)',
      'CREATE INDEX IF NOT EXISTS idx_reactions_target ON reactions(chat_id, target_id, ts)',
      'CREATE INDEX IF NOT EXISTS idx_poll_votes_poll ON poll_votes(chat_id, poll_id, ts DESC)',
      'CREATE INDEX IF NOT EXISTS idx_signal_room_members_pub ON signal_room_members(pubkey)',
    ]) {
      try {
        await db.execute(sql);
      } catch (_) {
        // Table may not exist yet on a very old upgrade path;
        // onCreate/_create*Tables run first in practice, and a
        // missing index degrades speed, never correctness.
      }
    }
  }

  /// Disappearing-messages sweep: delete rows whose sender-set
  /// expiry has passed (and their outbox rows). Returns on-device
  /// media paths so the caller can delete the files. Messages
  /// sent before a timer was set have no expiry and never sweep.
  Future<List<String>> deleteExpired({int? nowMs}) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final paths = <String>[];
    await _db.transaction((txn) async {
      final rows = await txn.query(
        'messages',
        columns: ['id', 'chat_id', 'media_path', 'thumb_path'],
        where: 'expires_at IS NOT NULL AND expires_at <= ?',
        whereArgs: [now],
      );
      final chatIds = <String>{};
      for (final row in rows) {
        for (final key in ['media_path', 'thumb_path']) {
          final path = row[key];
          if (path is String && path.isNotEmpty) paths.add(path);
        }
        if (row['chat_id'] is String) chatIds.add(row['chat_id']! as String);
        await txn.delete(
          'outbox',
          where: 'message_id = ?',
          whereArgs: [row['id']],
        );
        await txn.delete(
          'media_transfers',
          where: 'message_id = ?',
          whereArgs: [row['id']],
        );
      }
      await txn.delete(
        'messages',
        where: 'expires_at IS NOT NULL AND expires_at <= ?',
        whereArgs: [now],
      );
      // Home snippet must not keep showing expired content.
      for (final chatId in chatIds) {
        final latest = await txn.query(
          'messages',
          where: 'chat_id = ? AND locked = 0',
          whereArgs: [chatId],
          orderBy: 'created_at DESC, id DESC',
          limit: 1,
        );
        await txn.update(
          'chats',
          {
            'last_message': latest.isEmpty
                ? ''
                : safeSnippet(Message.fromMap(latest.first)),
            if (latest.isNotEmpty) 'last_at': latest.first['created_at'] as int,
          },
          where: 'id = ?',
          whereArgs: [chatId],
        );
      }
    });
    return paths;
  }

  /// Optimistic send: message row + outbox row + chat preview, atomically.
  Future<void> insertOutgoing(Message message) async {
    await _db.transaction((txn) async {
      await txn.insert(
        'messages',
        message.toMap(),
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      await txn.insert('outbox', {
        'message_id': message.id,
        'chat_id': message.chatId,
        'attempts': 0,
        'next_retry': 0,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      await txn.rawUpdate(
        'UPDATE chats SET last_message = CASE WHEN ? >= last_at '
        'THEN ? ELSE last_message END, last_at = MAX(last_at, ?) '
        'WHERE id = ?',
        [
          message.createdAt,
          safeSnippet(message),
          message.createdAt,
          message.chatId,
        ],
      );
    });
  }

  /// Ingest one inbound message. Returns true only when it was
  /// newly filed (dedupe by message id across MQTT/server/Nostr
  /// copies); unread/preview move only for a genuinely new row.
  /// [countUnread] false when the chat is open on screen.
  Future<bool> insertIncoming(
    Message message, {
    bool countUnread = true,
  }) async {
    var inserted = false;
    await _db.transaction((txn) async {
      final rowId = await txn.insert(
        'messages',
        message.toMap(),
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      inserted = rowId != 0;
      if (!inserted || message.locked) return; // invisible until readable
      await txn.rawUpdate(
        'UPDATE chats SET '
        'last_message = CASE WHEN ? >= last_at THEN ? ELSE last_message END, '
        'last_at = MAX(last_at, ?), unread = unread + ? WHERE id = ?',
        [
          message.createdAt,
          safeSnippet(message),
          message.createdAt,
          // Pending-decrypt rows never count unread/badge;
          // unlockMessage counts them once readable.
          countUnread && !message.locked ? 1 : 0,
          message.chatId,
        ],
      );
    });
    return inserted;
  }

  Future<Message?> messageById(String id) async {
    final rows = await _db.query('messages', where: 'id = ?', whereArgs: [id]);
    return rows.isEmpty ? null : Message.fromMap(rows.first);
  }

  /// Insert a chat row only if absent — never wipe unread/preview
  /// of a chat we already have (sync discovers rooms repeatedly).
  Future<void> insertChatIfAbsent(Chat chat) => _db.insert(
    'chats',
    chat.toMap(),
    conflictAlgorithm: ConflictAlgorithm.ignore,
  );

  /// Read = never alert again for anything already in this
  /// chat: claim every filed incoming id in the same
  /// transaction that clears unread, so a queued wake/pull
  /// landing after the read cannot re-notify it.
  Future<void> markRead(String chatId) => _db.transaction((txn) async {
    await txn.update(
      'chats',
      {'unread': 0},
      where: 'id = ?',
      whereArgs: [chatId],
    );
    await txn.execute(
      'INSERT OR IGNORE INTO notified_alerts(alert_id, chat_id, at_ms) '
      'SELECT id, chat_id, created_at FROM messages '
      'WHERE chat_id = ? AND mine = 0',
      [chatId],
    );
  });

  Future<List<Map<String, Object?>>> pendingOutbox({
    int? dueBeforeMs,
    int limit = 50,
  }) => _db.query(
    'outbox',
    where: dueBeforeMs == null ? null : 'next_retry <= ?',
    whereArgs: dueBeforeMs == null ? null : [dueBeforeMs],
    orderBy: 'next_retry ASC',
    limit: limit,
  );

  Future<void> completeOutbox(String messageId) async {
    await _db.transaction((txn) async {
      await txn.delete(
        'outbox',
        where: 'message_id = ?',
        whereArgs: [messageId],
      );
      // Monotonic: a receipt may have beaten the outbox flush
      // (peer filed it via MQTT before server ack) — never
      // regress delivered/read back to sent.
      await txn.rawUpdate(
        "UPDATE messages SET status = 'sent' WHERE id = ? "
        "AND status IN ('pending','sending','failed')",
        [messageId],
      );
    });
  }

  /// Record a failed flush attempt with exponential backoff
  /// (5s, 10s, 20s … capped 5 min). Message stays pending.
  Future<void> failOutbox(String messageId, int nowMs) async {
    final rows = await _db.query(
      'outbox',
      where: 'message_id = ?',
      whereArgs: [messageId],
    );
    if (rows.isEmpty) return;
    final attempts = ((rows.first['attempts'] as int?) ?? 0) + 1;
    final backoffMs = attempts >= 7 ? 300000 : 5000 << (attempts - 1);
    await _db.update(
      'outbox',
      {'attempts': attempts, 'next_retry': nowMs + backoffMs},
      where: 'message_id = ?',
      whereArgs: [messageId],
    );
  }

  Future<String?> setting(String key) async {
    final rows = await _db.query(
      'settings',
      where: 'key = ?',
      whereArgs: [key],
    );
    return rows.isEmpty ? null : rows.first['value'] as String?;
  }

  Future<void> setSetting(String key, String? value) async {
    if (value == null) {
      await _db.delete('settings', where: 'key = ?', whereArgs: [key]);
    } else {
      await _db.insert('settings', {
        'key': key,
        'value': value,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
  }

  /// Badge count: muted and locked chats never badge.
  Future<int> totalUnread() async {
    final rows = await _db.rawQuery(
      'SELECT COALESCE(SUM(unread),0) AS n FROM chats '
      'WHERE muted = 0 AND locked_chat = 0 AND left_group = 0',
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  static Future<void> _createGroupTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS group_meta(
        chat_id TEXT PRIMARY KEY, meta_json TEXT NOT NULL,
        updated_at INTEGER NOT NULL DEFAULT 0)''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS members_seen(
        chat_id TEXT NOT NULL, member_id TEXT NOT NULL,
        name TEXT NOT NULL DEFAULT '', username TEXT, code TEXT,
        country TEXT NOT NULL DEFAULT '', pubkey TEXT,
        last_seen INTEGER NOT NULL DEFAULT 0,
        joined_at INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY(chat_id, member_id))''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS join_requests(
        chat_id TEXT NOT NULL, member_id TEXT NOT NULL,
        pubkey TEXT NOT NULL DEFAULT '', name TEXT NOT NULL DEFAULT '',
        code TEXT, country TEXT NOT NULL DEFAULT '',
        ts INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY(chat_id, member_id))''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS member_changes(
        id INTEGER PRIMARY KEY AUTOINCREMENT, chat_id TEXT NOT NULL,
        member_id TEXT NOT NULL, name TEXT NOT NULL DEFAULT '',
        kind TEXT NOT NULL, by_name TEXT NOT NULL DEFAULT '',
        at INTEGER NOT NULL DEFAULT 0)''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_member_changes_chat '
      'ON member_changes(chat_id, at DESC)',
    );
  }

  // ---- group info (slice 5) ----

  Future<Map<String, dynamic>?> groupMetaJson(String chatId) async {
    final rows = await _db.query(
      'group_meta',
      where: 'chat_id = ?',
      whereArgs: [chatId],
    );
    if (rows.isEmpty) return null;
    try {
      final decoded = jsonDecode(rows.first['meta_json']! as String);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> saveGroupMetaJson(String chatId, Map<String, dynamic> meta) =>
      _db.insert('group_meta', {
        'chat_id': chatId,
        'meta_json': jsonEncode(meta),
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      }, conflictAlgorithm: ConflictAlgorithm.replace);

  /// Room ids whose signed meta says `channel:true` (Phase 6).
  /// LIKE pre-filter in SQLite, then verify the parsed flag so a
  /// description merely mentioning the text cannot fake a channel.
  Future<Set<String>> channelRoomIds() async {
    final rows = await _db.query(
      'group_meta',
      columns: ['chat_id', 'meta_json'],
      where: "meta_json LIKE '%\"channel\":true%'",
    );
    final out = <String>{};
    for (final r in rows) {
      try {
        final decoded = jsonDecode(r['meta_json']! as String);
        if (decoded is Map && decoded['channel'] == true) {
          out.add(r['chat_id']! as String);
        }
      } catch (_) {}
    }
    return out;
  }

  /// Every event card across chats (Phase 6 Events screen).
  /// Locked chats are excluded (their contents stay behind the
  /// PIN), deleted/tombstoned cards never appear. Bounded.
  Future<List<Message>> eventMessages({int limit = 500}) async {
    final rows = await _db.rawQuery(
      'SELECT m.* FROM messages m JOIN chats c ON c.id = m.chat_id '
      'WHERE m.event_json IS NOT NULL AND m.deleted = 0 '
      'AND c.locked_chat = 0 '
      'ORDER BY m.created_at DESC LIMIT ?',
      [limit.clamp(1, 1000)],
    );
    return rows.map(Message.fromMap).where((m) => m.event != null).toList();
  }

  /// All RSVPs in one query (Events screen; avoids N+1).
  Future<List<EventRsvp>> allEventRsvps({int limit = 5000}) async {
    final rows = await _db.query(
      'event_rsvps',
      orderBy: 'ts DESC',
      limit: limit.clamp(1, 20000),
    );
    return rows
        .map(
          (r) => EventRsvp(
            chatId: r['chat_id']! as String,
            eventId: r['event_id']! as String,
            byId: r['by_id']! as String,
            byName: (r['by_name'] as String?) ?? '',
            response: r['response']! as String,
            ts: (r['ts'] as int?) ?? 0,
          ),
        )
        .where((r) => EventRsvp.choices.contains(r.response))
        .toList();
  }

  /// Record a sighting of a member (message sender, presence,
  /// join request, admin list). Newer sightings win; empty fields
  /// never blank known ones.
  /// [pubkeyTrusted] = the pubkey arrived in a SIGNED bundle /
  /// join request / envelope-author binding. Unsigned presence/
  /// profile sightings may never set or overwrite the pinned
  /// pubkey (impersonation via a spoofed presence object).
  Future<void> noteMemberSeen(
    String chatId, {
    required String memberId,
    String name = '',
    String? username,
    String? code,
    String country = '',
    String? pubkey,
    int? atMs,
    bool pubkeyTrusted = false,
  }) async {
    if (memberId.isEmpty) return;
    final at = atMs ?? DateTime.now().millisecondsSinceEpoch;
    final rows = await _db.query(
      'members_seen',
      where: 'chat_id = ? AND member_id = ?',
      whereArgs: [chatId, memberId],
    );
    final old = rows.isEmpty ? null : rows.first;
    if (old == null) {
      // Roster storage is bounded by the group cap: a 5,001st
      // distinct member sighting is not stored.
      final countRows = await _db.rawQuery(
        'SELECT COUNT(*) AS n FROM members_seen WHERE chat_id = ?',
        [chatId],
      );
      if (((countRows.first['n'] as int?) ?? 0) >= GroupCap.maxMembers) {
        return;
      }
    }
    String keep(String? next, Object? prev) =>
        (next != null && next.isNotEmpty) ? next : (prev as String? ?? '');
    final prevJoinedAt = (old?['joined_at'] as int?) ?? 0;
    // TOFU pin: first trusted pubkey wins; a conflicting trusted
    // pubkey for the same device id is rejected (kept old), and
    // a pubkey already pinned to ANOTHER device id in this chat
    // cannot be re-pinned here.
    var effectivePub = (old?['pubkey'] as String?) ?? '';
    if (pubkeyTrusted && pubkey != null && pubkey.isNotEmpty) {
      if (effectivePub.isEmpty) {
        final clash = await _db.query(
          'members_seen',
          columns: ['member_id'],
          where: 'chat_id = ? AND pubkey = ? AND member_id != ?',
          whereArgs: [chatId, pubkey, memberId],
          limit: 1,
        );
        if (clash.isEmpty) effectivePub = pubkey;
      }
      // else: conflict or same — pinned value stands either way.
    }
    await _db.insert('members_seen', {
      'chat_id': chatId,
      'member_id': memberId,
      'name': keep(name, old?['name']),
      'username': keep(username, old?['username']).isEmpty
          ? null
          : keep(username, old?['username']),
      'code': keep(code, old?['code']).isEmpty
          ? null
          : keep(code, old?['code']),
      'country': keep(country, old?['country']),
      'pubkey': effectivePub.isEmpty ? null : effectivePub,
      'last_seen': at > ((old?['last_seen'] as int?) ?? 0)
          ? at
          : old?['last_seen'],
      'joined_at': prevJoinedAt > 0 ? prevJoinedAt : at,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<Map<String, Object?>>> membersSeen(String chatId) =>
      _db.query('members_seen', where: 'chat_id = ?', whereArgs: [chatId]);

  /// Pinned device id for [pubkey] in [chatId] (members_seen pin,
  /// else the signed-bundle store), or null when unpinned.
  Future<String?> boundDeviceId(String chatId, String pubkey) async {
    final rows = await _db.query(
      'members_seen',
      columns: ['member_id'],
      where: 'chat_id = ? AND pubkey = ?',
      whereArgs: [chatId, pubkey],
      limit: 1,
    );
    if (rows.isNotEmpty) return rows.first['member_id'] as String?;
    try {
      final bundles = await _db.query(
        'signal_bundles',
        columns: ['device_id'],
        where: 'pubkey = ?',
        whereArgs: [pubkey],
        limit: 1,
      );
      final id = bundles.isEmpty ? null : bundles.first['device_id'];
      return id is String && id.isNotEmpty ? id : null;
    } catch (_) {
      return null;
    }
  }

  Future<String?> boundPubkey(String chatId, String memberId) async {
    final rows = await _db.query(
      'members_seen',
      columns: ['pubkey'],
      where: 'chat_id = ? AND member_id = ?',
      whereArgs: [chatId, memberId],
      limit: 1,
    );
    final pub = rows.isEmpty ? null : rows.first['pubkey'];
    return pub is String && pub.isNotEmpty ? pub : null;
  }

  /// Lazy roster page: SQL LIMIT/OFFSET + optional name/@user/code
  /// search, most-recently-seen first. Never loads 5,000 rows to
  /// render the first screen.
  Future<int> membersSeenCount(String chatId, {String query = ''}) async {
    final q = query.trim().toLowerCase();
    final like = '%$q%';
    final rows = await _db.rawQuery(
      q.isEmpty
          ? 'SELECT COUNT(*) AS c FROM members_seen WHERE chat_id = ?'
          : "SELECT COUNT(*) AS c FROM members_seen WHERE chat_id = ? AND "
                "(LOWER(name) LIKE ? OR LOWER(COALESCE(username,'')) LIKE ? "
                "OR LOWER(COALESCE(code,'')) LIKE ?)",
      q.isEmpty ? [chatId] : [chatId, like, like, like],
    );
    return (rows.first['c'] as int?) ?? 0;
  }

  Future<List<Map<String, Object?>>> membersSeenPage(
    String chatId, {
    int offset = 0,
    int limit = GroupCap.memberPageSize,
    String query = '',
  }) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) {
      return _db.query(
        'members_seen',
        where: 'chat_id = ?',
        whereArgs: [chatId],
        orderBy: 'last_seen DESC, name ASC',
        limit: limit,
        offset: offset,
      );
    }
    final like = '%$q%';
    return _db.query(
      'members_seen',
      where:
          "chat_id = ? AND (LOWER(name) LIKE ? OR "
          "LOWER(COALESCE(username, '')) LIKE ? OR "
          "LOWER(COALESCE(code, '')) LIKE ?)",
      whereArgs: [chatId, like, like, like],
      orderBy: 'last_seen DESC, name ASC',
      limit: limit,
      offset: offset,
    );
  }

  /// Distinct message senders in a chat (member derivation leg).
  Future<List<Map<String, Object?>>> messageSenders(String chatId) =>
      _db.rawQuery(
        'SELECT sender_id, sender, sender_pubkey, MAX(created_at) AS last_at '
        'FROM messages WHERE chat_id = ? AND sender_id IS NOT NULL '
        "AND sender_id != '' GROUP BY sender_id",
        [chatId],
      );

  Future<void> upsertJoinRequest(JoinRequest request) =>
      _db.insert('join_requests', {
        'chat_id': request.chatId,
        'member_id': request.memberId,
        'pubkey': request.pubkey,
        'name': request.name,
        'code': request.code,
        'country': request.country,
        'ts': request.ts,
      }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<List<JoinRequest>> joinRequests(String chatId) async {
    final rows = await _db.query(
      'join_requests',
      where: 'chat_id = ?',
      whereArgs: [chatId],
      orderBy: 'ts DESC',
    );
    return rows
        .map(
          (r) => JoinRequest(
            chatId: r['chat_id']! as String,
            memberId: r['member_id']! as String,
            pubkey: (r['pubkey'] as String?) ?? '',
            name: (r['name'] as String?) ?? '',
            code: r['code'] as String?,
            country: (r['country'] as String?) ?? '',
            ts: (r['ts'] as int?) ?? 0,
          ),
        )
        .toList();
  }

  Future<void> deleteJoinRequest(String chatId, String memberId) => _db.delete(
    'join_requests',
    where: 'chat_id = ? AND member_id = ?',
    whereArgs: [chatId, memberId],
  );

  Future<void> addMemberChange(MemberChange change) async {
    await _db.insert('member_changes', {
      'chat_id': change.chatId,
      'member_id': change.memberId,
      'name': change.name,
      'kind': change.kind,
      'by_name': change.byName,
      'at': change.at,
    });
    // Bound the log per group (newest 500 kept).
    await _db.rawDelete(
      'DELETE FROM member_changes WHERE chat_id = ? AND id NOT IN '
      '(SELECT id FROM member_changes WHERE chat_id = ? '
      'ORDER BY at DESC, id DESC LIMIT 500)',
      [change.chatId, change.chatId],
    );
  }

  Future<List<MemberChange>> memberChanges(
    String chatId, {
    int limit = 100,
  }) async {
    final rows = await _db.query(
      'member_changes',
      where: 'chat_id = ?',
      whereArgs: [chatId],
      orderBy: 'at DESC, id DESC',
      limit: limit,
    );
    return rows
        .map(
          (r) => MemberChange(
            chatId: r['chat_id']! as String,
            memberId: r['member_id']! as String,
            name: (r['name'] as String?) ?? '',
            kind: r['kind']! as String,
            byName: (r['by_name'] as String?) ?? '',
            at: (r['at'] as int?) ?? 0,
          ),
        )
        .toList();
  }

  /// Tombstone a message deleted for everyone: content scrubbed,
  /// placeholder kept (PWA scrubToTombstone).
  Future<void> tombstoneMessage(String messageId, String deletedBy) async {
    final existing = await messageById(messageId);
    await purgeFiles([existing?.mediaPath, existing?.thumbPath]);
    await _db.update(
      'messages',
      {
        'deleted': 1,
        'deleted_by': deletedBy,
        'body': '',
        'media_path': null,
        'media_name': null,
        'media_type': null,
        'media_size': 0,
        'media_url': null,
        'media_data': null,
        'media_key': null,
        'media_iv': null,
        'media_tag': null,
        'media_hash': null,
        'media_chunks': null,
        'thumb_path': null,
        'pinned': 0,
        'starred': 0,
        'sticker': 0,
        'contact_json': null,
        'event_json': null,
        'poll_json': null,
        'view_once_opened': 1,
        'reply_to_snippet': null,
        'envelope_skm': null,
        'envelope_dist': null,
      },
      where: 'id = ?',
      whereArgs: [messageId],
    );
  }

  Future<void> deleteMessageLocal(String messageId) async {
    final existing = await messageById(messageId);
    await purgeFiles([existing?.mediaPath, existing?.thumbPath]);
    await _db.transaction((txn) async {
      await txn.delete('messages', where: 'id = ?', whereArgs: [messageId]);
      await txn.delete(
        'outbox',
        where: 'message_id = ?',
        whereArgs: [messageId],
      );
    });
  }

  /// Clear chat history on this device only.
  Future<void> clearChatMessages(String chatId) async {
    final rows = await _db.query(
      'messages',
      columns: ['media_path', 'thumb_path'],
      where: 'chat_id = ?',
      whereArgs: [chatId],
    );
    await purgeFiles([
      for (final r in rows) ...[
        r['media_path'] as String?,
        r['thumb_path'] as String?,
      ],
    ]);
    await _db.transaction((txn) async {
      await txn.delete('messages', where: 'chat_id = ?', whereArgs: [chatId]);
      await txn.delete('outbox', where: 'chat_id = ?', whereArgs: [chatId]);
      await txn.update(
        'chats',
        {'last_message': '', 'unread': 0},
        where: 'id = ?',
        whereArgs: [chatId],
      );
    });
  }

  /// Delete a group locally (after leaving, or admin delete):
  /// chat, messages, meta, members, requests, changes, cursors.
  Future<void> deleteChatLocal(String chatId) async {
    final rows = await _db.query(
      'messages',
      columns: ['media_path', 'thumb_path'],
      where: 'chat_id = ?',
      whereArgs: [chatId],
    );
    await purgeFiles([
      for (final r in rows) ...[
        r['media_path'] as String?,
        r['thumb_path'] as String?,
      ],
    ]);
    await _db.transaction((txn) async {
      for (final table in [
        'messages',
        'outbox',
        'group_meta',
        'members_seen',
        'join_requests',
        'member_changes',
        'reactions',
        'side_outbox',
        'poll_votes',
        'receipts',
        'media_transfers',
        'event_rsvps',
        'held_messages',
        'reports',
        'scheduled_messages',
        'reminders',
      ]) {
        await txn.delete(table, where: 'chat_id = ?', whereArgs: [chatId]);
      }
      try {
        await txn.delete(
          'signal_room_members',
          where: 'room = ?',
          whereArgs: [chatId],
        );
        await txn.delete(
          'signal_room_keys',
          where: 'room = ?',
          whereArgs: [chatId],
        );
        await txn.delete(
          'signal_archive',
          where: 'room = ?',
          whereArgs: [chatId],
        );
        await txn.delete(
          'signal_dist_sent',
          where: 'room = ?',
          whereArgs: [chatId],
        );
        await txn.delete(
          'signal_known',
          where: 'room = ?',
          whereArgs: [chatId],
        );
      } catch (_) {}
      await txn.delete('chats', where: 'id = ?', whereArgs: [chatId]);
      await txn.delete(
        'settings',
        where: 'key = ?',
        whereArgs: ['sync_cursor:$chatId'],
      );
    });
  }

  Future<List<Message>> mediaMessages(String chatId) async {
    final rows = await _db.query(
      'messages',
      where:
          'chat_id = ? AND media_name IS NOT NULL AND deleted = 0 '
          'AND view_once = 0 AND locked = 0 '
          'AND (expires_at IS NULL OR expires_at > ?)',
      whereArgs: [chatId, DateTime.now().millisecondsSinceEpoch],
      orderBy: 'created_at DESC',
    );
    return rows.map(Message.fromMap).toList();
  }

  static Future<void> _createSlice6Tables(Database db) async {
    await db.execute('''CREATE TABLE IF NOT EXISTS reactions(
      chat_id TEXT NOT NULL, target_id TEXT NOT NULL, by_id TEXT NOT NULL,
      by_name TEXT NOT NULL DEFAULT '', emoji TEXT NOT NULL,
      ts INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY(chat_id, target_id, by_id))''');
    await db.execute('''CREATE TABLE IF NOT EXISTS side_outbox(
      id TEXT PRIMARY KEY, chat_id TEXT NOT NULL, channel TEXT NOT NULL,
      payload TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0,
      next_retry INTEGER NOT NULL DEFAULT 0)''');
  }

  Future<List<Reaction>> reactionsFor(String chatId) async {
    final rows = await _db.query(
      'reactions',
      where: 'chat_id = ?',
      whereArgs: [chatId],
      orderBy: 'ts ASC',
    );
    return rows
        .map(
          (r) => Reaction(
            chatId: r['chat_id']! as String,
            targetId: r['target_id']! as String,
            byId: r['by_id']! as String,
            byName: (r['by_name'] as String?) ?? '',
            emoji: r['emoji']! as String,
            ts: (r['ts'] as int?) ?? 0,
          ),
        )
        .toList();
  }

  Future<void> applyReaction(
    Reaction? r, {
    required String chatId,
    required String targetId,
    required String byId,
  }) async {
    if (r == null) {
      await _db.delete(
        'reactions',
        where: 'chat_id=? AND target_id=? AND by_id=?',
        whereArgs: [chatId, targetId, byId],
      );
      return;
    }
    await _db.insert('reactions', {
      'chat_id': r.chatId,
      'target_id': r.targetId,
      'by_id': r.byId,
      'by_name': r.byName,
      'emoji': r.emoji,
      'ts': r.ts,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    await _db.rawDelete(
      'DELETE FROM reactions WHERE chat_id=? AND target_id=? AND by_id NOT IN '
      '(SELECT by_id FROM reactions WHERE chat_id=? AND target_id=? ORDER BY ts DESC LIMIT 100)',
      [chatId, targetId, chatId, targetId],
    );
  }

  Future<void> setStarred(String id, bool starred) => _db.update(
    'messages',
    {'starred': starred ? 1 : 0},
    where: 'id = ?',
    whereArgs: [id],
  );

  Future<List<Message>> starredMessages() async {
    final rows = await _db.query(
      'messages',
      where:
          'starred = 1 AND deleted = 0 AND view_once = 0 AND locked = 0 '
          'AND (expires_at IS NULL OR expires_at > ?)',
      whereArgs: [DateTime.now().millisecondsSinceEpoch],
      orderBy: 'created_at DESC',
      limit: 200,
    );
    return rows.map(Message.fromMap).toList();
  }

  Future<List<Message>> pinnedMessages(String chatId) async {
    final rows = await _db.query(
      'messages',
      where:
          'chat_id=? AND pinned=1 AND deleted=0 AND view_once=0 '
          'AND (expires_at IS NULL OR expires_at > ?)',
      whereArgs: [chatId, DateTime.now().millisecondsSinceEpoch],
      orderBy: 'pinned_ts ASC',
    );
    return rows.map(Message.fromMap).toList();
  }

  static const maxPinned = 3;

  Future<bool> applyPin(String id, bool pinned, int ts) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final clamped = ts > now + 5 * 60 * 1000 ? now + 5 * 60 * 1000 : ts;
    final rows = await _db.query(
      'messages',
      columns: [
        'pinned_ts',
        'deleted',
        'chat_id',
        'pinned',
        'view_once',
        'expires_at',
      ],
      where: 'id=?',
      whereArgs: [id],
    );
    if (rows.isEmpty || rows.first['deleted'] == 1) return false;
    if (rows.first['view_once'] == 1) return false;
    final exp = rows.first['expires_at'];
    if (exp is int && exp <= now) return false;
    if (clamped < ((rows.first['pinned_ts'] as int?) ?? 0)) return false;
    if (pinned && rows.first['pinned'] != 1) {
      final count = await _db.rawQuery(
        'SELECT COUNT(*) AS n FROM messages WHERE chat_id=? AND pinned=1 AND deleted=0',
        [rows.first['chat_id']],
      );
      if (((count.first['n'] as int?) ?? 0) >= maxPinned) return false;
    }
    ts = clamped;
    await _db.update(
      'messages',
      {'pinned': pinned ? 1 : 0, 'pinned_ts': ts},
      where: 'id=?',
      whereArgs: [id],
    );
    return true;
  }

  Future<void> applyEdit(String id, String text, int ts) => _db.update(
    'messages',
    {'body': text, 'edited': 1, 'edited_ts': ts},
    where: 'id=?',
    whereArgs: [id],
  );

  Future<void> queueSideEvent(
    String id,
    String chatId,
    String channel,
    Map<String, dynamic> payload,
  ) => _db.insert('side_outbox', {
    'id': id,
    'chat_id': chatId,
    'channel': channel,
    'payload': jsonEncode(payload),
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<List<Map<String, Object?>>> pendingSideEvents({
    int? dueBeforeMs,
    int limit = 50,
  }) => _db.query(
    'side_outbox',
    where: dueBeforeMs == null ? null : 'next_retry <= ?',
    whereArgs: dueBeforeMs == null ? null : [dueBeforeMs],
    orderBy: 'next_retry ASC',
    limit: limit,
  );

  Future<void> completeSideEvent(String id) =>
      _db.delete('side_outbox', where: 'id=?', whereArgs: [id]);

  Future<void> failSideEvent(String id, int nowMs) async {
    final rows = await _db.query('side_outbox', where: 'id=?', whereArgs: [id]);
    if (rows.isEmpty) return;
    final attempts = ((rows.first['attempts'] as int?) ?? 0) + 1;
    await _db.update(
      'side_outbox',
      {
        'attempts': attempts,
        'next_retry': nowMs + (attempts >= 7 ? 300000 : 5000 << (attempts - 1)),
      },
      where: 'id=?',
      whereArgs: [id],
    );
  }

  static Future<void> _createPollTables(Database db) async {
    await db.execute('''CREATE TABLE IF NOT EXISTS poll_votes(
      chat_id TEXT NOT NULL, poll_id TEXT NOT NULL, by_id TEXT NOT NULL,
      by_name TEXT NOT NULL DEFAULT '', options TEXT NOT NULL DEFAULT '',
      ts INTEGER NOT NULL DEFAULT 0, voter_pub TEXT,
      PRIMARY KEY(chat_id, poll_id, by_id))''');
  }

  Future<List<PollVote>> pollVotes(String chatId, String pollId) async {
    final rows = await _db.query(
      'poll_votes',
      where: 'chat_id=? AND poll_id=?',
      whereArgs: [chatId, pollId],
      orderBy: 'ts DESC',
    );
    return rows
        .map(
          (r) => PollVote(
            chatId: r['chat_id']! as String,
            pollId: r['poll_id']! as String,
            byId: r['by_id']! as String,
            byName: (r['by_name'] as String?) ?? '',
            options: ((r['options'] as String?) ?? '')
                .split(',')
                .where((e) => e.isNotEmpty)
                .map((e) => int.tryParse(e) ?? -1)
                .where((e) => e >= 0)
                .toList(),
            ts: (r['ts'] as int?) ?? 0,
            voterPub: r['voter_pub'] as String?,
          ),
        )
        .where((v) => v.options.isNotEmpty)
        .toList();
  }

  Future<PollVote?> pollVote(String chatId, String pollId, String byId) async {
    final rows = await _db.query(
      'poll_votes',
      where: 'chat_id=? AND poll_id=? AND by_id=?',
      whereArgs: [chatId, pollId, byId],
    );
    if (rows.isEmpty) return null;
    final r = rows.first;
    final options = ((r['options'] as String?) ?? '')
        .split(',')
        .where((e) => e.isNotEmpty)
        .map((e) => int.tryParse(e) ?? -1)
        .where((e) => e >= 0)
        .toList();
    if (options.isEmpty) return null;
    return PollVote(
      chatId: chatId,
      pollId: pollId,
      byId: byId,
      byName: (r['by_name'] as String?) ?? '',
      options: options,
      ts: (r['ts'] as int?) ?? 0,
      voterPub: r['voter_pub'] as String?,
    );
  }

  Future<void> savePollVote(PollVote v) async {
    if (v.options.isEmpty) {
      await _db.delete(
        'poll_votes',
        where: 'chat_id=? AND poll_id=? AND by_id=?',
        whereArgs: [v.chatId, v.pollId, v.byId],
      );
      return;
    }
    await _db.insert('poll_votes', {
      'chat_id': v.chatId,
      'poll_id': v.pollId,
      'by_id': v.byId,
      'by_name': v.byName,
      'options': v.options.join(','),
      'ts': v.ts,
      'voter_pub': v.voterPub,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    // Bound: one ballot per voter, cap voters per poll.
    await _db.rawDelete(
      'DELETE FROM poll_votes WHERE chat_id=? AND poll_id=? AND by_id NOT IN '
      '(SELECT by_id FROM poll_votes WHERE chat_id=? AND poll_id=? ORDER BY ts DESC LIMIT 5000)',
      [v.chatId, v.pollId, v.chatId, v.pollId],
    );
  }

  Future<void> deletePollVotesByPub(
    String chatId,
    String pollId,
    String voterPub,
    String keepById,
  ) => _db.delete(
    'poll_votes',
    where: 'chat_id=? AND poll_id=? AND voter_pub=? AND by_id<>?',
    whereArgs: [chatId, pollId, voterPub, keepById],
  );

  Future<void> updatePoll(String messageId, PollData poll) => _db.update(
    'messages',
    {'poll_json': jsonEncode(poll.toJson()), 'body': poll.question},
    where: 'id=?',
    whereArgs: [messageId],
  );

  // ---- stickers / contact / event cards (v8) ----

  static Future<void> _createCardTables(Database db) async {
    await db.execute('''CREATE TABLE IF NOT EXISTS stickers(
      id TEXT PRIMARY KEY, path TEXT NOT NULL, pack TEXT NOT NULL DEFAULT '',
      favorite INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL DEFAULT 0,
      last_used_at INTEGER NOT NULL DEFAULT 0,
      use_count INTEGER NOT NULL DEFAULT 0,
      source TEXT NOT NULL DEFAULT 'created')''');
    await db.execute('''CREATE TABLE IF NOT EXISTS event_rsvps(
      chat_id TEXT NOT NULL, event_id TEXT NOT NULL, by_id TEXT NOT NULL,
      by_name TEXT NOT NULL DEFAULT '', response TEXT NOT NULL,
      ts INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY(chat_id, event_id, by_id))''');
  }

  Future<List<Sticker>> stickers() async {
    final rows = await _db.query(
      'stickers',
      orderBy: 'last_used_at DESC, created_at DESC',
    );
    return rows
        .map(
          (r) => Sticker(
            id: r['id']! as String,
            path: r['path']! as String,
            pack: (r['pack'] as String?) ?? '',
            favorite: ((r['favorite'] as int?) ?? 0) == 1,
            createdAt: (r['created_at'] as int?) ?? 0,
            lastUsedAt: (r['last_used_at'] as int?) ?? 0,
            useCount: (r['use_count'] as int?) ?? 0,
            source: (r['source'] as String?) ?? 'created',
          ),
        )
        .toList();
  }

  Future<void> saveSticker(Sticker st) => _db.insert('stickers', {
    'id': st.id,
    'path': st.path,
    'pack': st.pack,
    'favorite': st.favorite ? 1 : 0,
    'created_at': st.createdAt,
    'last_used_at': st.lastUsedAt,
    'use_count': st.useCount,
    'source': st.source,
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<void> setStickerFavorite(String id, bool favorite) => _db.update(
    'stickers',
    {'favorite': favorite ? 1 : 0},
    where: 'id=?',
    whereArgs: [id],
  );

  Future<void> touchSticker(String id, int nowMs) => _db.rawUpdate(
    'UPDATE stickers SET last_used_at=?, use_count=use_count+1 WHERE id=?',
    [nowMs, id],
  );

  Future<void> deleteStickerRow(String id) =>
      _db.delete('stickers', where: 'id=?', whereArgs: [id]);

  Future<List<EventRsvp>> eventRsvps(String chatId, String eventId) async {
    final rows = await _db.query(
      'event_rsvps',
      where: 'chat_id=? AND event_id=?',
      whereArgs: [chatId, eventId],
      orderBy: 'ts DESC',
    );
    return rows
        .map(
          (r) => EventRsvp(
            chatId: r['chat_id']! as String,
            eventId: r['event_id']! as String,
            byId: r['by_id']! as String,
            byName: (r['by_name'] as String?) ?? '',
            response: r['response']! as String,
            ts: (r['ts'] as int?) ?? 0,
          ),
        )
        .where((r) => EventRsvp.choices.contains(r.response))
        .toList();
  }

  Future<EventRsvp?> eventRsvp(
    String chatId,
    String eventId,
    String byId,
  ) async {
    final all = await eventRsvps(chatId, eventId);
    return all.where((r) => r.byId == byId).firstOrNull;
  }

  Future<void> saveEventRsvp(EventRsvp r) async {
    await _db.insert('event_rsvps', {
      'chat_id': r.chatId,
      'event_id': r.eventId,
      'by_id': r.byId,
      'by_name': r.byName,
      'response': r.response,
      'ts': r.ts,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    // Bound: one RSVP per person, cap per event (group cap).
    await _db.rawDelete(
      'DELETE FROM event_rsvps WHERE chat_id=? AND event_id=? AND by_id NOT IN '
      '(SELECT by_id FROM event_rsvps WHERE chat_id=? AND event_id=? '
      'ORDER BY ts DESC LIMIT 5000)',
      [r.chatId, r.eventId, r.chatId, r.eventId],
    );
  }

  Future<void> deleteEventRsvp(String chatId, String eventId, String byId) =>
      _db.delete(
        'event_rsvps',
        where: 'chat_id=? AND event_id=? AND by_id=?',
        whereArgs: [chatId, eventId, byId],
      );

  Future<void> updateEvent(
    String messageId,
    EventData event, {
    int? editedTs,
  }) => _db.update(
    'messages',
    {
      'event_json': jsonEncode(event.toJson()),
      'body': '📅 ${event.title}',
      if (editedTs != null) 'edited': 1,
      'edited_ts': ?editedTs,
    },
    where: 'id=?',
    whereArgs: [messageId],
  );
  static Future<void> _createHeldTable(Database db) async {
    await db.execute('''CREATE TABLE IF NOT EXISTS held_messages(
      id TEXT PRIMARY KEY, chat_id TEXT NOT NULL,
      sender_id TEXT, sender TEXT NOT NULL DEFAULT '',
      sender_pubkey TEXT, body TEXT NOT NULL DEFAULT '',
      media_name TEXT, reason TEXT NOT NULL DEFAULT '',
      created_at INTEGER NOT NULL DEFAULT 0,
      held_at INTEGER NOT NULL DEFAULT 0, payload_json TEXT)''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_held_chat '
      'ON held_messages(chat_id, held_at DESC)',
    );
  }

  /// Automod approve queue (this device): a held message is
  /// NOT in `messages`, so it never renders/notifies until a
  /// moderator approves it here. Bounded per group.
  Future<void> holdMessage(Message message, String reason) async {
    await _db.insert('held_messages', {
      'id': message.id,
      'chat_id': message.chatId,
      'sender_id': message.senderId,
      'sender': message.sender,
      'sender_pubkey': message.senderPubkey,
      'body': message.body,
      'media_name': message.mediaName,
      'reason': reason,
      'created_at': message.createdAt,
      'held_at': DateTime.now().millisecondsSinceEpoch,
      // Full payload: approving must restore media/poll/card/
      // expiry exactly, not a text-only shadow.
      'payload_json': jsonEncode(message.toMap()),
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    await _db.rawDelete(
      'DELETE FROM held_messages WHERE chat_id = ? AND id NOT IN '
      '(SELECT id FROM held_messages WHERE chat_id = ? '
      'ORDER BY held_at DESC LIMIT 200)',
      [message.chatId, message.chatId],
    );
  }

  Future<List<HeldMessage>> heldMessages(String chatId) async {
    final rows = await _db.query(
      'held_messages',
      where: 'chat_id = ?',
      whereArgs: [chatId],
      orderBy: 'held_at DESC',
    );
    return rows.map(HeldMessage.fromMap).toList();
  }

  Future<HeldMessage?> heldMessage(String id) async {
    final rows = await _db.query(
      'held_messages',
      where: 'id = ?',
      whereArgs: [id],
    );
    return rows.isEmpty ? null : HeldMessage.fromMap(rows.first);
  }

  Future<void> deleteHeldMessage(String id) =>
      _db.delete('held_messages', where: 'id = ?', whereArgs: [id]);

  /// Sender's recent message times in a chat (slow-mode /
  /// automod rate checks, sender- and receiver-side).
  Future<List<int>> senderMessageTimes(
    String chatId,
    String senderId, {
    int limit = 50,
  }) async {
    final rows = await _db.query(
      'messages',
      columns: ['created_at'],
      where: 'chat_id = ? AND sender_id = ? AND deleted = 0',
      whereArgs: [chatId, senderId],
      orderBy: 'created_at DESC',
      limit: limit,
    );
    return [for (final r in rows) (r['created_at'] as int?) ?? 0];
  }

  Future<void> close() => _db.close();

  // ---- feature gaps (DB v8): scheduled, reminders, search ----

  static Future<void> _createFeatureGapTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS scheduled_messages(
        id TEXT PRIMARY KEY, chat_id TEXT NOT NULL,
        body TEXT NOT NULL, send_at INTEGER NOT NULL,
        created_at INTEGER NOT NULL DEFAULT 0)''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_scheduled_due '
      'ON scheduled_messages(send_at)',
    );
    await db.execute('''
      CREATE TABLE IF NOT EXISTS reminders(
        id TEXT PRIMARY KEY, chat_id TEXT NOT NULL,
        message_id TEXT NOT NULL, snippet TEXT NOT NULL DEFAULT '',
        remind_at INTEGER NOT NULL, created_at INTEGER NOT NULL DEFAULT 0,
        done INTEGER NOT NULL DEFAULT 0)''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_reminders_due '
      'ON reminders(done, remind_at)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_messages_starred '
      'ON messages(starred, created_at DESC)',
    );
  }

  Future<void> insertScheduled(ScheduledMessage item) => _db.insert(
    'scheduled_messages',
    item.toMap(),
    conflictAlgorithm: ConflictAlgorithm.replace,
  );

  Future<List<ScheduledMessage>> scheduledFor(String chatId) async {
    final rows = await _db.query(
      'scheduled_messages',
      where: 'chat_id = ?',
      whereArgs: [chatId],
      orderBy: 'send_at ASC',
    );
    return rows.map(ScheduledMessage.fromMap).toList();
  }

  Future<List<ScheduledMessage>> dueScheduled(int nowMs) async {
    final rows = await _db.query(
      'scheduled_messages',
      where: 'send_at <= ?',
      whereArgs: [nowMs],
      orderBy: 'send_at ASC',
    );
    return rows.map(ScheduledMessage.fromMap).toList();
  }

  Future<void> deleteScheduled(String id) =>
      _db.delete('scheduled_messages', where: 'id = ?', whereArgs: [id]);

  /// Atomically claim due scheduled messages (select+delete in
  /// one transaction): two flush loops / restarts can never
  /// send the same scheduled message twice. Callers must use
  /// this instead of dueScheduled()+deleteScheduled().
  Future<List<ScheduledMessage>> claimDueScheduled(int nowMs) async {
    final claimed = <ScheduledMessage>[];
    await _db.transaction((txn) async {
      final rows = await txn.query(
        'scheduled_messages',
        where: 'send_at <= ?',
        whereArgs: [nowMs],
        orderBy: 'send_at ASC',
      );
      for (final row in rows) {
        final deleted = await txn.delete(
          'scheduled_messages',
          where: 'id = ?',
          whereArgs: [row['id']],
        );
        if (deleted == 1) claimed.add(ScheduledMessage.fromMap(row));
      }
    });
    return claimed;
  }

  Future<void> insertReminder(MessageReminder item) => _db.insert(
    'reminders',
    item.toMap(),
    conflictAlgorithm: ConflictAlgorithm.replace,
  );

  Future<List<MessageReminder>> pendingReminders() async {
    final rows = await _db.query(
      'reminders',
      where: 'done = 0',
      orderBy: 'remind_at ASC',
    );
    return rows.map(MessageReminder.fromMap).toList();
  }

  Future<List<MessageReminder>> dueReminders(int nowMs) async {
    final rows = await _db.query(
      'reminders',
      where: 'done = 0 AND remind_at <= ?',
      whereArgs: [nowMs],
      orderBy: 'remind_at ASC',
    );
    return rows.map(MessageReminder.fromMap).toList();
  }

  Future<void> completeReminder(String id) =>
      _db.update('reminders', {'done': 1}, where: 'id = ?', whereArgs: [id]);

  Future<void> deleteReminder(String id) =>
      _db.delete('reminders', where: 'id = ?', whereArgs: [id]);
}

/// One automod-held message awaiting moderator approval.
class HeldMessage {
  const HeldMessage({
    required this.id,
    required this.chatId,
    this.senderId,
    required this.sender,
    this.senderPubkey,
    required this.body,
    this.mediaName,
    required this.reason,
    required this.createdAt,
    required this.heldAt,
    this.payloadJson,
  });
  final String id;
  final String chatId;
  final String? senderId;
  final String sender;
  final String? senderPubkey;
  final String body;
  final String? mediaName;
  final String reason;
  final int createdAt;
  final int heldAt;
  final String? payloadJson;

  /// Full original message when the payload was stored.
  Message? get fullMessage {
    final raw = payloadJson;
    if (raw == null) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return Message.fromMap(
          decoded.map((k, v) => MapEntry('$k', v as Object?)),
        );
      }
    } catch (_) {}
    return null;
  }

  factory HeldMessage.fromMap(Map<String, Object?> m) => HeldMessage(
    id: m['id']! as String,
    chatId: m['chat_id']! as String,
    senderId: m['sender_id'] as String?,
    sender: (m['sender'] as String?) ?? '',
    senderPubkey: m['sender_pubkey'] as String?,
    body: (m['body'] as String?) ?? '',
    mediaName: m['media_name'] as String?,
    reason: (m['reason'] as String?) ?? '',
    createdAt: (m['created_at'] as int?) ?? 0,
    heldAt: (m['held_at'] as int?) ?? 0,
    payloadJson: m['payload_json'] as String?,
  );
}

extension AppDatabaseStorage on AppDatabase {
  Future<void> updateMessageMedia(Message m) => _db.update(
    'messages',
    {
      'media_path': m.mediaPath,
      'media_url': m.mediaUrl,
      'media_data': m.mediaData,
      'media_key': m.mediaKey,
      'media_iv': m.mediaIv,
      'media_tag': m.mediaTag,
      'media_hash': m.mediaHash,
      'media_chunks': m.mediaChunks,
      'thumb_path': m.thumbPath,
    },
    where: 'id = ?',
    whereArgs: [m.id],
  );

  /// Storage dashboard: message/media bytes held ON THIS PHONE.
  Future<List<({String chatId, int messages, int mediaBytes})>>
  storageByChat() async {
    final rows = await _db.rawQuery(
      'SELECT chat_id, COUNT(*) AS n, COALESCE(SUM(media_size),0) AS bytes '
      'FROM messages GROUP BY chat_id ORDER BY bytes DESC',
    );
    return rows
        .map(
          (r) => (
            chatId: r['chat_id']! as String,
            messages: (r['n'] as int?) ?? 0,
            mediaBytes: (r['bytes'] as int?) ?? 0,
          ),
        )
        .toList();
  }

  /// Storage clear: scrub EVERY media reference (path, thumb,
  /// delivery URL/data, keys, chunk manifest) so cleared media
  /// cannot silently re-download or leak via a stale thumb.
  Future<void> clearChatMedia(String chatId) async {
    final rows = await _db.query(
      'messages',
      columns: ['media_path', 'thumb_path'],
      where: 'chat_id = ?',
      whereArgs: [chatId],
    );
    await AppDatabase.purgeFiles([
      for (final r in rows) ...[
        r['media_path'] as String?,
        r['thumb_path'] as String?,
      ],
    ]);
    await _db.update(
      'messages',
      {
        'media_path': null,
        'thumb_path': null,
        'media_url': null,
        'media_data': null,
        'media_key': null,
        'media_iv': null,
        'media_tag': null,
        'media_hash': null,
        'media_chunks': null,
      },
      where: 'chat_id = ?',
      whereArgs: [chatId],
    );
  }
}

/// Signal (E2EE) tables. Records are the serialized libsignal
/// records, written durably (SQLite commit) before the store
/// future completes — see lib/data/crypto/signal_stores.dart.
/// The Signal identity private key is NOT here: it lives in the
/// platform keystore (flutter_secure_storage).
const signalTables = <String>[
  'CREATE TABLE IF NOT EXISTS signal_sessions(name TEXT NOT NULL, device_id INTEGER NOT NULL, record BLOB NOT NULL, PRIMARY KEY(name, device_id))',
  'CREATE TABLE IF NOT EXISTS signal_identities(name TEXT NOT NULL, device_id INTEGER NOT NULL, identity_key BLOB NOT NULL, PRIMARY KEY(name, device_id))',
  'CREATE TABLE IF NOT EXISTS signal_prekeys(id INTEGER PRIMARY KEY, record BLOB NOT NULL)',
  'CREATE TABLE IF NOT EXISTS signal_signed_prekeys(id INTEGER PRIMARY KEY, record BLOB NOT NULL)',
  'CREATE TABLE IF NOT EXISTS signal_kyber_prekeys(id INTEGER PRIMARY KEY, record BLOB NOT NULL)',
  'CREATE TABLE IF NOT EXISTS signal_kyber_used(kyber_id INTEGER NOT NULL, signed_id INTEGER NOT NULL, base_key BLOB NOT NULL, PRIMARY KEY(kyber_id, signed_id, base_key))',
  'CREATE TABLE IF NOT EXISTS signal_sender_keys(name TEXT NOT NULL, device_id INTEGER NOT NULL, dist TEXT NOT NULL, record BLOB NOT NULL, PRIMARY KEY(name, device_id, dist))',
  'CREATE TABLE IF NOT EXISTS signal_bundles(pubkey TEXT PRIMARY KEY, bundle TEXT NOT NULL, device_id TEXT, ev_ts INTEGER NOT NULL DEFAULT 0, seen_at INTEGER NOT NULL DEFAULT 0)',
  'CREATE TABLE IF NOT EXISTS signal_room_members(room TEXT NOT NULL, pubkey TEXT NOT NULL, last_seen INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(room, pubkey))',
  'CREATE TABLE IF NOT EXISTS signal_room_keys(room TEXT PRIMARY KEY, dist TEXT, dist_bytes BLOB, dist_ts INTEGER NOT NULL DEFAULT 0, prev_dist TEXT, prev_bytes BLOB, prev_ts INTEGER NOT NULL DEFAULT 0)',
  'CREATE TABLE IF NOT EXISTS signal_dist_sent(room TEXT NOT NULL, pubkey TEXT NOT NULL, dist TEXT NOT NULL, PRIMARY KEY(room, pubkey))',
  'CREATE TABLE IF NOT EXISTS signal_archive(room TEXT NOT NULL, dist TEXT NOT NULL, bytes BLOB, ts INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(room, dist))',
  'CREATE TABLE IF NOT EXISTS signal_known(room TEXT NOT NULL, pubkey TEXT NOT NULL, PRIMARY KEY(room, pubkey))',
];

extension AppDatabaseE2ee on AppDatabase {
  /// Locked v2 placeholders that still carry their ciphertext —
  /// retried when a sender key arrives / on boot.
  Future<List<Message>> lockedMessages({
    String? chatId,
    int limit = 100,
    int offset = 0,
  }) async {
    final rows = await _db.query(
      'messages',
      where: chatId == null
          ? 'locked = 1 AND envelope_skm IS NOT NULL'
          : 'locked = 1 AND envelope_skm IS NOT NULL AND chat_id = ?',
      whereArgs: chatId == null ? null : [chatId],
      // Stable order (id tiebreak) so offset pagination /
      // rotation across passes cannot skip or repeat rows
      // that share a timestamp.
      orderBy: 'created_at ASC, id ASC',
      limit: limit,
      offset: offset < 0 ? 0 : offset,
    );
    return rows.map(Message.fromMap).toList();
  }

  /// True pending count (lockedMessages pages at 100; a count
  /// taken from one page understates a >100 backlog).
  Future<int> lockedCount({String? chatId}) async {
    final rows = await _db.rawQuery(
      chatId == null
          ? 'SELECT COUNT(*) AS n FROM messages '
                'WHERE locked = 1 AND envelope_skm IS NOT NULL'
          : 'SELECT COUNT(*) AS n FROM messages '
                'WHERE locked = 1 AND envelope_skm IS NOT NULL '
                'AND chat_id = ?',
      chatId == null ? null : [chatId],
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  /// Distinct rooms holding pending rows (optionally only
  /// rows from one sender) — heal scheduling must see rooms
  /// beyond the first 100 pending rows too.
  Future<List<String>> lockedRooms({String? senderPubkey}) async {
    final rows = await _db.rawQuery(
      senderPubkey == null
          ? 'SELECT DISTINCT chat_id FROM messages '
                'WHERE locked = 1 AND envelope_skm IS NOT NULL'
          : 'SELECT DISTINCT chat_id FROM messages '
                'WHERE locked = 1 AND envelope_skm IS NOT NULL '
                'AND sender_pubkey = ?',
      senderPubkey == null ? null : [senderPubkey],
    );
    return [
      for (final r in rows)
        if (r['chat_id'] is String) r['chat_id'] as String,
    ];
  }

  /// A pending placeholder decrypted: replace content in place,
  /// clear the stored ciphertext, fix the chat preview if this
  /// was the latest message. [countUnread] counts it now that
  /// it is readable (pending rows never counted on filing);
  /// the caller passes false when the chat is open on screen.
  Future<void> unlockMessage(
    Message message, {
    bool countUnread = false,
  }) async {
    await _db.transaction((txn) async {
      // @username: the decrypted inner wins; an inner without
      // one (older media envelopes) must not erase the
      // username already filed on the placeholder.
      String? filedUsername;
      if (message.senderUsername == null) {
        final existing = await txn.query(
          'messages',
          columns: ['sender_username'],
          where: 'id = ?',
          whereArgs: [message.id],
          limit: 1,
        );
        final v = existing.isEmpty ? null : existing.first['sender_username'];
        filedUsername = v is String && v.isNotEmpty ? v : null;
      }
      await txn.update(
        'messages',
        {
          'sender': message.sender,
          'sender_id': message.senderId,
          'sender_username': message.senderUsername ?? filedUsername,
          'sender_pubkey': message.senderPubkey,
          'body': message.body,
          'expires_at': message.expiresAt,
          'media_chunks': message.mediaChunks,
          'thumb_path': null,
          'locked': 0,
          'envelope_skm': null,
          'envelope_dist': null,
          'media_name': message.mediaName,
          'media_type': message.mediaType,
          'media_size': message.mediaSize,
          'media_url': message.mediaUrl,
          'media_data': message.mediaData,
          'media_key': message.mediaKey,
          'media_iv': message.mediaIv,
          'media_tag': message.mediaTag,
          'media_hash': message.mediaHash,
          'reply_to_id': message.replyToId,
          'reply_to_sender': message.replyToSender,
          'reply_to_snippet': message.replyToSnippet,
          'duration_ms': message.durationMs,
          'view_once': message.viewOnce ? 1 : 0,
          'poll_json': message.poll == null
              ? null
              : jsonEncode(message.poll!.toJson()),
          'sticker': message.isSticker ? 1 : 0,
          'contact_json': message.contact == null
              ? null
              : jsonEncode(message.contact!.toJson()),
          'event_json': message.event == null
              ? null
              : jsonEncode(message.event!.toJson()),
          'peaks': message.peaks.isEmpty ? null : message.peaks.join(','),
        },
        where: 'id = ?',
        whereArgs: [message.id],
      );
      await txn.rawUpdate(
        'UPDATE chats SET last_message = ?, last_at = MAX(last_at, ?) WHERE id = ?',
        [AppDatabase.safeSnippet(message), message.createdAt, message.chatId],
      );
      if (countUnread) {
        await txn.rawUpdate(
          'UPDATE chats SET unread = unread + 1 WHERE id = ?',
          [message.chatId],
        );
      }
    });
  }

  /// Drop a pending-decrypt placeholder because a readable copy
  /// of the same message id arrived (sender re-encrypted after
  /// a key/identity change, possibly into the corrected DM
  /// room). Without this, id dedupe stranded the placeholder
  /// forever and the readable copy could never file. The old
  /// chat preview is recomputed from what remains.
  Future<void> removeLockedPlaceholder(String messageId) async {
    final existing = await messageById(messageId);
    if (existing == null || !existing.locked) return;
    await _db.transaction((txn) async {
      await txn.delete(
        'messages',
        where: 'id = ? AND locked = 1',
        whereArgs: [messageId],
      );
      final latest = await txn.query(
        'messages',
        where: 'chat_id = ? AND locked = 0',
        whereArgs: [existing.chatId],
        orderBy: 'created_at DESC, id DESC',
        limit: 1,
      );
      await txn.update(
        'chats',
        {
          'last_message': latest.isEmpty
              ? ''
              : AppDatabase.safeSnippet(Message.fromMap(latest.first)),
          'last_at': latest.isEmpty
              ? 0
              : (latest.first['created_at'] as int?) ?? 0,
        },
        where: 'id = ?',
        whereArgs: [existing.chatId],
      );
    });
  }
}

/// Worker 8 tables: receipts (delivered/read/played per peer),
/// resumable chunked transfers. Created on fresh install and on
/// upgrade to v8; IF NOT EXISTS so a partial upgrade heals.
Future<void> _createMediaSyncTables(Database db) async {
  await db.execute('''CREATE TABLE IF NOT EXISTS receipts(
    chat_id TEXT NOT NULL, message_id TEXT NOT NULL,
    by_id TEXT NOT NULL, kind TEXT NOT NULL,
    ts INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(chat_id, message_id, by_id, kind))''');
  await db.execute(
    'CREATE INDEX IF NOT EXISTS idx_receipts_msg '
    'ON receipts(message_id, kind)',
  );
  await db.execute('''CREATE TABLE IF NOT EXISTS media_transfers(
    message_id TEXT PRIMARY KEY, chat_id TEXT NOT NULL,
    kind TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'active',
    total_chunks INTEGER NOT NULL DEFAULT 0,
    done_chunks INTEGER NOT NULL DEFAULT 0,
    manifest TEXT, updated_at INTEGER NOT NULL DEFAULT 0)''');
  await db.execute(
    'CREATE INDEX IF NOT EXISTS idx_messages_page '
    'ON messages(chat_id, created_at DESC, id DESC)',
  );
}

/// One peer receipt. kind: delivered|read|played.
class Receipt {
  const Receipt({
    required this.chatId,
    required this.messageId,
    required this.byId,
    required this.kind,
    required this.ts,
  });
  final String chatId;
  final String messageId;
  final String byId;
  final String kind;
  final int ts;
}

/// Resumable chunked transfer row (upload or download).
class MediaTransfer {
  const MediaTransfer({
    required this.messageId,
    required this.chatId,
    required this.kind,
    required this.state,
    required this.totalChunks,
    required this.doneChunks,
    this.manifest,
    this.updatedAt = 0,
  });
  final String messageId;
  final String chatId;
  final String kind; // upload|download
  final String state; // active|paused|failed|done
  final int totalChunks;
  final int doneChunks;
  final String? manifest;
  final int updatedAt;
  double get progress =>
      totalChunks == 0 ? 0 : (doneChunks / totalChunks).clamp(0, 1);
}

extension AppDatabaseMediaSync on AppDatabase {
  /// Apply a peer receipt idempotently; advance my message tick
  /// monotonically (read/played > delivered > sent). Returns the
  /// new status when it advanced, else null.
  Future<MessageStatus?> applyReceipt(Receipt r) async {
    if (!const {'delivered', 'read', 'played'}.contains(r.kind)) return null;
    await _db.insert('receipts', {
      'chat_id': r.chatId,
      'message_id': r.messageId,
      'by_id': r.byId,
      'kind': r.kind,
      'ts': r.ts,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    final target = r.kind == 'delivered'
        ? MessageStatus.delivered
        : MessageStatus.read;
    final msg = await messageById(r.messageId);
    if (msg == null || !msg.mine) return null;
    if (target.rank <= msg.status.rank) {
      // Tick already there; still stamp first delivered/read time.
      final stamps = <String, Object?>{
        if (r.kind == 'delivered' && msg.deliveredAt == null)
          'delivered_at': r.ts,
        if (r.kind != 'delivered' && msg.readAt == null) 'read_at': r.ts,
        if (r.kind != 'delivered' && msg.deliveredAt == null)
          'delivered_at': r.ts,
      };
      if (stamps.isNotEmpty) {
        await _db.update(
          'messages',
          stamps,
          where: 'id = ?',
          whereArgs: [r.messageId],
        );
      }
      return null;
    }
    await _db.update(
      'messages',
      {
        'status': target.name,
        if (r.kind == 'delivered' && msg.deliveredAt == null)
          'delivered_at': r.ts,
        if (r.kind != 'delivered') ...{
          'read_at': r.ts,
          if (msg.deliveredAt == null) 'delivered_at': r.ts,
        },
      },
      where: 'id = ?',
      whereArgs: [r.messageId],
    );
    return target;
  }

  Future<List<Receipt>> receiptsFor(String messageId) async {
    final rows = await _db.query(
      'receipts',
      where: 'message_id = ?',
      whereArgs: [messageId],
      orderBy: 'ts ASC',
    );
    return rows
        .map(
          (r) => Receipt(
            chatId: r['chat_id']! as String,
            messageId: r['message_id']! as String,
            byId: r['by_id']! as String,
            kind: r['kind']! as String,
            ts: (r['ts'] as int?) ?? 0,
          ),
        )
        .toList();
  }

  /// Inbound message ids in a chat not yet read-receipted by me
  /// (tracked in settings cursor per chat by caller via ts).
  Future<List<Message>> inboundSince(String chatId, int afterTs) async {
    final rows = await _db.query(
      'messages',
      where: 'chat_id = ? AND mine = 0 AND locked = 0 AND created_at > ?',
      whereArgs: [chatId, afterTs],
      orderBy: 'created_at ASC',
      limit: 200,
    );
    return rows.map(Message.fromMap).toList();
  }

  Future<void> setMessageStatus(String id, MessageStatus status) async {
    final msg = await messageById(id);
    if (msg == null) return;
    // failed is a queue state, not a tick: allow pending->failed
    // and failed->pending (retry), never regress a real tick.
    final queueTransition = msg.status.isQueued && status.isQueued;
    if (status.rank < msg.status.rank && !queueTransition) {
      return;
    }
    await _db.update(
      'messages',
      {'status': status.name},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Manual retry of a queued/failed message: due now, attempts
  /// reset, tick back to pending clock.
  Future<void> retryOutbox(String messageId) async {
    await _db.update(
      'outbox',
      {'attempts': 0, 'next_retry': 0},
      where: 'message_id = ?',
      whereArgs: [messageId],
    );
    await setMessageStatus(messageId, MessageStatus.pending);
  }

  Future<void> saveTransfer(MediaTransfer t) => _db.insert('media_transfers', {
    'message_id': t.messageId,
    'chat_id': t.chatId,
    'kind': t.kind,
    'state': t.state,
    'total_chunks': t.totalChunks,
    'done_chunks': t.doneChunks,
    'manifest': t.manifest,
    'updated_at': DateTime.now().millisecondsSinceEpoch,
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<MediaTransfer?> transfer(String messageId) async {
    final rows = await _db.query(
      'media_transfers',
      where: 'message_id = ?',
      whereArgs: [messageId],
    );
    if (rows.isEmpty) return null;
    final r = rows.first;
    return MediaTransfer(
      messageId: r['message_id']! as String,
      chatId: r['chat_id']! as String,
      kind: r['kind']! as String,
      state: r['state']! as String,
      totalChunks: (r['total_chunks'] as int?) ?? 0,
      doneChunks: (r['done_chunks'] as int?) ?? 0,
      manifest: r['manifest'] as String?,
      updatedAt: (r['updated_at'] as int?) ?? 0,
    );
  }

  Future<List<MediaTransfer>> transfers() async {
    final rows = await _db.query('media_transfers', orderBy: 'updated_at DESC');
    final out = <MediaTransfer>[];
    for (final r in rows) {
      out.add((await transfer(r['message_id']! as String))!);
    }
    return out;
  }

  Future<void> deleteTransfer(String messageId) => _db.delete(
    'media_transfers',
    where: 'message_id = ?',
    whereArgs: [messageId],
  );

  Future<void> setThumbPath(String messageId, String thumbPath) => _db.update(
    'messages',
    {'thumb_path': thumbPath},
    where: 'id = ?',
    whereArgs: [messageId],
  );

  /// Newest messages across chats for the E2EE backup-sync
  /// section (budgeted by caller). Locked placeholders and
  /// inline media bytes are excluded by the caller.
  Future<List<Message>> recentMessages({int limit = 400}) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final rows = await _db.rawQuery(
      'SELECT m.* FROM messages m JOIN chats c ON c.id = m.chat_id '
      'WHERE m.locked = 0 AND m.deleted = 0 AND m.view_once = 0 '
      'AND c.locked_chat = 0 '
      'AND (m.expires_at IS NULL OR m.expires_at > ?) '
      'ORDER BY m.created_at DESC, m.id DESC LIMIT ?',
      [now, limit],
    );
    return rows.map(Message.fromMap).toList();
  }
}
