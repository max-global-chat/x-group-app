import 'dart:convert';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'group_meta.dart';
import 'models.dart';

/// Local-first SQLite store. Chats/messages live on the phone until the
/// user deletes them; the server is delivery/backfill, not the archive.
class AppDatabase {
  AppDatabase(this._db);
  final Database _db;

  static const _version = 8;

  /// Raw handle for the Signal stores (same SQLite file, own tables).
  Database get raw => _db;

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
        // Idempotent column adds: a partially-applied earlier
        // upgrade (process death mid-migration) must not wedge
        // every later open with "duplicate column".
        Future<void> addColumn(String table, String column) async {
          final rows = await db.rawQuery('PRAGMA table_info($table)');
          final name = column.split(' ').first;
          if (rows.any((r) => r['name'] == name)) return;
          await db.execute('ALTER TABLE $table ADD COLUMN $column');
        }

        if (oldVersion < 2) {
          await addColumn('messages', 'locked INTEGER NOT NULL DEFAULT 0');
          await addColumn('messages', 'sender_pubkey TEXT');
        }
        if (oldVersion < 3) {
          for (final col in [
            'media_path TEXT',
            'media_name TEXT',
            'media_type TEXT',
            'media_size INTEGER NOT NULL DEFAULT 0',
            'media_url TEXT',
            'media_data TEXT',
          ]) {
            await addColumn('messages', col);
          }
        }
        if (oldVersion < 4) {
          for (final col in [
            'description TEXT',
            'logo TEXT',
            'created_by TEXT',
            'created_at INTEGER NOT NULL DEFAULT 0',
            'disappear_ms INTEGER NOT NULL DEFAULT 0',
            'favorite INTEGER NOT NULL DEFAULT 0',
            "media_visibility TEXT NOT NULL DEFAULT 'default'",
            'left_group INTEGER NOT NULL DEFAULT 0',
            "join_state TEXT NOT NULL DEFAULT 'joined'",
          ]) {
            await addColumn('chats', col);
          }
          for (final col in [
            'sender_id TEXT',
            'deleted INTEGER NOT NULL DEFAULT 0',
            'deleted_by TEXT',
          ]) {
            await addColumn('messages', col);
          }
          await _createGroupTables(db);
        }
        if (oldVersion < 5) {
          // v4 existed in two shapes (E2EE-only and group-info-only
          // test builds); add whichever half is missing, idempotently.
          for (final col in [
            'description TEXT',
            'logo TEXT',
            'created_by TEXT',
            'created_at INTEGER NOT NULL DEFAULT 0',
            'disappear_ms INTEGER NOT NULL DEFAULT 0',
            'favorite INTEGER NOT NULL DEFAULT 0',
            "media_visibility TEXT NOT NULL DEFAULT 'default'",
            'left_group INTEGER NOT NULL DEFAULT 0',
            "join_state TEXT NOT NULL DEFAULT 'joined'",
          ]) {
            await addColumn('chats', col);
          }
          for (final col in [
            'sender_id TEXT',
            'deleted INTEGER NOT NULL DEFAULT 0',
            'deleted_by TEXT',
            'envelope_skm TEXT',
            'envelope_dist TEXT',
            'expires_at INTEGER',
          ]) {
            await addColumn('messages', col);
          }
          await _createGroupTables(db);
          for (final sql in signalTables) {
            await db.execute(sql);
          }
        }
        if (oldVersion < 7) {
          await addColumn('messages', 'poll_json TEXT');
          await _createPollTables(db);
        }
        if (oldVersion < 8) {
          await addColumn('messages', 'sticker INTEGER NOT NULL DEFAULT 0');
          await addColumn('messages', 'contact_json TEXT');
          await addColumn('messages', 'event_json TEXT');
          await _createCardTables(db);
        }
        if (oldVersion < 6) {
          for (final col in [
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
          ]) {
            await addColumn('messages', col);
          }
          await _createSlice6Tables(db);
        }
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
            left_group INTEGER NOT NULL DEFAULT 0,
            join_state TEXT NOT NULL DEFAULT 'joined')''');
        batch.execute('''
          CREATE TABLE messages(
            id TEXT PRIMARY KEY, chat_id TEXT NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
            sender TEXT NOT NULL, body TEXT NOT NULL, created_at INTEGER NOT NULL,
            mine INTEGER NOT NULL DEFAULT 1, status TEXT NOT NULL DEFAULT 'pending',
            locked INTEGER NOT NULL DEFAULT 0, sender_pubkey TEXT,
            sender_id TEXT, deleted INTEGER NOT NULL DEFAULT 0, deleted_by TEXT,
            media_path TEXT, media_name TEXT, media_type TEXT,
            media_size INTEGER NOT NULL DEFAULT 0, media_url TEXT, media_data TEXT,
            envelope_skm TEXT, envelope_dist TEXT, expires_at INTEGER,
            reply_to_id TEXT, reply_to_sender TEXT, reply_to_snippet TEXT,
            edited INTEGER NOT NULL DEFAULT 0, edited_ts INTEGER,
            starred INTEGER NOT NULL DEFAULT 0, pinned INTEGER NOT NULL DEFAULT 0,
            pinned_ts INTEGER NOT NULL DEFAULT 0,
            duration_ms INTEGER NOT NULL DEFAULT 0, peaks TEXT,
            media_key TEXT, media_iv TEXT, media_tag TEXT, media_hash TEXT,
            poll_json TEXT, sticker INTEGER NOT NULL DEFAULT 0,
            contact_json TEXT, event_json TEXT)''');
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
        for (final sql in signalTables) {
          batch.execute(sql);
        }
        await batch.commit(noResult: true);
        await _createGroupTables(db);
        await _createSlice6Tables(db);
        await _createPollTables(db);
        await _createCardTables(db);
      },
    );
    return AppDatabase(db);
  }

  Future<List<Chat>> chats() async {
    final rows = await _db.query('chats', orderBy: 'last_at DESC, title ASC');
    return rows.map(Chat.fromMap).toList();
  }

  Future<Chat?> chat(String id) async {
    final rows = await _db.query('chats', where: 'id = ?', whereArgs: [id]);
    return rows.isEmpty ? null : Chat.fromMap(rows.first);
  }

  Future<void> upsertChat(Chat chat) => _db.insert(
    'chats',
    chat.toMap(),
    conflictAlgorithm: ConflictAlgorithm.replace,
  );

  Future<List<Message>> messages(String chatId, {int limit = 200}) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final rows = await _db.query(
      'messages',
      where: 'chat_id = ? AND (expires_at IS NULL OR expires_at > ?)',
      whereArgs: [chatId, now],
      orderBy: 'created_at ASC',
      limit: limit,
    );
    return rows.map(Message.fromMap).toList();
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
        columns: ['id', 'media_path'],
        where: 'expires_at IS NOT NULL AND expires_at <= ?',
        whereArgs: [now],
      );
      for (final row in rows) {
        final path = row['media_path'];
        if (path is String && path.isNotEmpty) paths.add(path);
        await txn.delete(
          'outbox',
          where: 'message_id = ?',
          whereArgs: [row['id']],
        );
      }
      await txn.delete(
        'messages',
        where: 'expires_at IS NOT NULL AND expires_at <= ?',
        whereArgs: [now],
      );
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
      await txn.update(
        'chats',
        {'last_message': message.body, 'last_at': message.createdAt},
        where: 'id = ?',
        whereArgs: [message.chatId],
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
      if (!inserted) return;
      await txn.rawUpdate(
        'UPDATE chats SET last_message = ?, last_at = MAX(last_at, ?), '
        'unread = unread + ? WHERE id = ?',
        [
          message.locked ? 'Locked message' : message.body,
          message.createdAt,
          countUnread ? 1 : 0,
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

  Future<void> markRead(String chatId) =>
      _db.update('chats', {'unread': 0}, where: 'id = ?', whereArgs: [chatId]);

  Future<List<Map<String, Object?>>> pendingOutbox() =>
      _db.query('outbox', orderBy: 'next_retry ASC');

  Future<void> completeOutbox(String messageId) async {
    await _db.transaction((txn) async {
      await txn.delete(
        'outbox',
        where: 'message_id = ?',
        whereArgs: [messageId],
      );
      await txn.update(
        'messages',
        {'status': MessageStatus.sent.name},
        where: 'id = ?',
        whereArgs: [messageId],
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

  Future<int> totalUnread() async {
    final rows = await _db.rawQuery(
      'SELECT COALESCE(SUM(unread),0) AS n FROM chats',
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

  /// Record a sighting of a member (message sender, presence,
  /// join request, admin list). Newer sightings win; empty fields
  /// never blank known ones.
  Future<void> noteMemberSeen(
    String chatId, {
    required String memberId,
    String name = '',
    String? username,
    String? code,
    String country = '',
    String? pubkey,
    int? atMs,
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
      'pubkey': keep(pubkey, old?['pubkey']).isEmpty
          ? null
          : keep(pubkey, old?['pubkey']),
      'last_seen': at > ((old?['last_seen'] as int?) ?? 0)
          ? at
          : old?['last_seen'],
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<Map<String, Object?>>> membersSeen(String chatId) =>
      _db.query('members_seen', where: 'chat_id = ?', whereArgs: [chatId]);

  /// Lazy roster page: SQL LIMIT/OFFSET + optional name/@user/code
  /// search, most-recently-seen first. Never loads 5,000 rows to
  /// render the first screen.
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
  Future<void> tombstoneMessage(String messageId, String deletedBy) =>
      _db.update(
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
          'pinned': 0,
          'starred': 0,
          'sticker': 0,
          'contact_json': null,
          'event_json': null,
          'poll_json': null,
        },
        where: 'id = ?',
        whereArgs: [messageId],
      );

  Future<void> deleteMessageLocal(String messageId) async {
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
        'event_rsvps',
      ]) {
        await txn.delete(table, where: 'chat_id = ?', whereArgs: [chatId]);
      }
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
      where: 'chat_id = ? AND media_name IS NOT NULL AND deleted = 0',
      whereArgs: [chatId],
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
      where: 'starred = 1 AND deleted = 0',
      orderBy: 'created_at DESC',
      limit: 200,
    );
    return rows.map(Message.fromMap).toList();
  }

  Future<List<Message>> pinnedMessages(String chatId) async {
    final rows = await _db.query(
      'messages',
      where: 'chat_id=? AND pinned=1 AND deleted=0',
      whereArgs: [chatId],
      orderBy: 'pinned_ts ASC',
    );
    return rows.map(Message.fromMap).toList();
  }

  Future<bool> applyPin(String id, bool pinned, int ts) async {
    final rows = await _db.query(
      'messages',
      columns: ['pinned_ts', 'deleted'],
      where: 'id=?',
      whereArgs: [id],
    );
    if (rows.isEmpty || rows.first['deleted'] == 1) return false;
    if (ts < ((rows.first['pinned_ts'] as int?) ?? 0)) return false;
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

  Future<List<Map<String, Object?>>> pendingSideEvents() =>
      _db.query('side_outbox', orderBy: 'next_retry ASC');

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
    final all = await pollVotes(chatId, pollId);
    return all.where((v) => v.byId == byId).firstOrNull;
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

  Future<void> close() => _db.close();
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

  Future<void> clearChatMedia(String chatId) => _db.update(
    'messages',
    {'media_path': null},
    where: 'chat_id = ?',
    whereArgs: [chatId],
  );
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
  }) async {
    final rows = await _db.query(
      'messages',
      where: chatId == null
          ? 'locked = 1 AND envelope_skm IS NOT NULL'
          : 'locked = 1 AND envelope_skm IS NOT NULL AND chat_id = ?',
      whereArgs: chatId == null ? null : [chatId],
      orderBy: 'created_at ASC',
      limit: limit,
    );
    return rows.map(Message.fromMap).toList();
  }

  /// A locked placeholder decrypted: replace content in place,
  /// clear the stored ciphertext, fix the chat preview if this
  /// was the latest message.
  Future<void> unlockMessage(Message message) async {
    await _db.transaction((txn) async {
      await txn.update(
        'messages',
        {
          'sender': message.sender,
          'body': message.body,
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
        'UPDATE chats SET last_message = ? WHERE id = ? AND last_at <= ?',
        [message.body, message.chatId, message.createdAt],
      );
    });
  }
}
