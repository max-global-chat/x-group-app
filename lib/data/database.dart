import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'models.dart';

/// Local-first SQLite store. Chats/messages live on the phone until the
/// user deletes them; the server is delivery/backfill, not the archive.
class AppDatabase {
  AppDatabase(this._db);
  final Database _db;

  static const _version = 1;

  static Future<AppDatabase> open({String? path}) async {
    final dbPath = path ?? p.join(await getDatabasesPath(), 'x_group.db');
    final db = await openDatabase(
      dbPath,
      version: _version,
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
        batch.execute(
          '''
          CREATE TABLE messages(
            id TEXT PRIMARY KEY, chat_id TEXT NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
            sender TEXT NOT NULL, body TEXT NOT NULL, created_at INTEGER NOT NULL,
            mine INTEGER NOT NULL DEFAULT 1, status TEXT NOT NULL DEFAULT 'pending')''',
        );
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

  Future<void> insertIncoming(Message message) async {
    await _db.transaction((txn) async {
      await txn.insert(
        'messages',
        message.toMap(),
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      await txn.rawUpdate(
        'UPDATE chats SET last_message = ?, last_at = ?, unread = unread + 1 WHERE id = ?',
        [message.body, message.createdAt, message.chatId],
      );
    });
  }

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
