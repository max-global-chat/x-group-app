import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'models.dart';

/// Local-first SQLite store. Chats/messages live on the phone until the
/// user deletes them; the server is delivery/backfill, not the archive.
class AppDatabase {
  AppDatabase(this._db);
  final Database _db;

  static const _version = 4;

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
        if (oldVersion < 4) {
          await db.execute('ALTER TABLE messages ADD COLUMN envelope_skm TEXT');
          await db.execute(
            'ALTER TABLE messages ADD COLUMN envelope_dist TEXT',
          );
          for (final sql in signalTables) {
            await db.execute(sql);
          }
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
            await db.execute('ALTER TABLE messages ADD COLUMN $col');
          }
        }
        if (oldVersion < 2) {
          await db.execute(
            'ALTER TABLE messages ADD COLUMN locked INTEGER NOT NULL DEFAULT 0',
          );
          await db.execute(
            'ALTER TABLE messages ADD COLUMN sender_pubkey TEXT',
          );
        }
      },
      onCreate: (db, _) async {
        final batch = db.batch();
        batch.execute(
          '''
          CREATE TABLE chats(
            id TEXT PRIMARY KEY, kind TEXT NOT NULL, title TEXT NOT NULL,
            username TEXT, code TEXT, peer_pubkey TEXT,
            last_message TEXT NOT NULL DEFAULT '', last_at INTEGER NOT NULL DEFAULT 0,
            unread INTEGER NOT NULL DEFAULT 0, muted INTEGER NOT NULL DEFAULT 0)''',
        );
        batch.execute('''
          CREATE TABLE messages(
            id TEXT PRIMARY KEY, chat_id TEXT NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
            sender TEXT NOT NULL, body TEXT NOT NULL, created_at INTEGER NOT NULL,
            mine INTEGER NOT NULL DEFAULT 1, status TEXT NOT NULL DEFAULT 'pending',
            locked INTEGER NOT NULL DEFAULT 0, sender_pubkey TEXT,
            media_path TEXT, media_name TEXT, media_type TEXT,
            media_size INTEGER NOT NULL DEFAULT 0, media_url TEXT, media_data TEXT,
            envelope_skm TEXT, envelope_dist TEXT)''');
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
    final rows = await _db.query(
      'messages',
      where: 'chat_id = ?',
      whereArgs: [chatId],
      orderBy: 'created_at ASC',
      limit: limit,
    );
    return rows.map(Message.fromMap).toList();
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

  Future<void> close() => _db.close();
}

extension AppDatabaseStorage on AppDatabase {
  Future<void> updateMessageMedia(Message m) => _db.update(
    'messages',
    {
      'media_path': m.mediaPath,
      'media_url': m.mediaUrl,
      'media_data': m.mediaData,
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
