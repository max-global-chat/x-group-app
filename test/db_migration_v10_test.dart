import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/data/database.dart';

/// v7 -> v11: one idempotent ensure-all migration. A v7-shaped
/// database (pre stickers/privacy/media/gaps columns, plus the
/// obsolete duplicate tables) must converge to the integrated
/// schema with its chats/messages intact, and reopening must be
/// a no-op.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('v7 database migrates to v11, data survives, idempotent', () async {
    final dir = await Directory.systemTemp.createTemp('xg_mig');
    final path = '${dir.path}/x_group.db';
    // Build a v7-shaped DB directly.
    final old = await openDatabase(
      path,
      version: 7,
      onCreate: (db, _) async {
        await db.execute(
          'CREATE TABLE chats(id TEXT PRIMARY KEY, kind TEXT NOT NULL, '
          'title TEXT NOT NULL, username TEXT, code TEXT, peer_pubkey TEXT, '
          "last_message TEXT NOT NULL DEFAULT '', "
          'last_at INTEGER NOT NULL DEFAULT 0, '
          'unread INTEGER NOT NULL DEFAULT 0, '
          'muted INTEGER NOT NULL DEFAULT 0, description TEXT, logo TEXT, '
          'created_by TEXT, created_at INTEGER NOT NULL DEFAULT 0, '
          'disappear_ms INTEGER NOT NULL DEFAULT 0, '
          'favorite INTEGER NOT NULL DEFAULT 0, '
          "media_visibility TEXT NOT NULL DEFAULT 'default', "
          'left_group INTEGER NOT NULL DEFAULT 0, '
          "join_state TEXT NOT NULL DEFAULT 'joined')",
        );
        await db.execute(
          'CREATE TABLE messages(id TEXT PRIMARY KEY, chat_id TEXT NOT NULL, '
          'sender TEXT NOT NULL, body TEXT NOT NULL, '
          'created_at INTEGER NOT NULL, mine INTEGER NOT NULL DEFAULT 1, '
          "status TEXT NOT NULL DEFAULT 'pending', "
          'locked INTEGER NOT NULL DEFAULT 0, sender_pubkey TEXT, '
          'sender_id TEXT, deleted INTEGER NOT NULL DEFAULT 0, '
          'deleted_by TEXT, media_path TEXT, media_name TEXT, '
          'media_type TEXT, media_size INTEGER NOT NULL DEFAULT 0, '
          'media_url TEXT, media_data TEXT, envelope_skm TEXT, '
          'envelope_dist TEXT, expires_at INTEGER, reply_to_id TEXT, '
          'reply_to_sender TEXT, reply_to_snippet TEXT, '
          'edited INTEGER NOT NULL DEFAULT 0, edited_ts INTEGER, '
          'starred INTEGER NOT NULL DEFAULT 0, '
          'pinned INTEGER NOT NULL DEFAULT 0, '
          'pinned_ts INTEGER NOT NULL DEFAULT 0, '
          'duration_ms INTEGER NOT NULL DEFAULT 0, peaks TEXT, '
          'media_key TEXT, media_iv TEXT, media_tag TEXT, media_hash TEXT, '
          'poll_json TEXT)',
        );
        await db.execute(
          'CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)',
        );
        await db.execute(
          'CREATE TABLE message_receipts(message_id TEXT, kind TEXT)',
        );
        await db.execute('CREATE TABLE status_posts(id TEXT)');
        await db.insert('chats', {
          'id': 'gc-keepme0000',
          'kind': 'group',
          'title': 'Keep Me',
          'last_message': 'hello',
          'last_at': 123,
        });
        await db.insert('messages', {
          'id': 'm1',
          'chat_id': 'gc-keepme0000',
          'sender': 'Sahil',
          'body': 'hello',
          'created_at': 123,
          'mine': 0,
          'status': 'read',
        });
      },
    );
    await old.close();

    expect(AppDatabase.schemaVersion, 11);
    final db = await AppDatabase.open(path: path, singleInstance: false);
    final chats = await db.chats();
    expect(chats.single.title, 'Keep Me');
    final messages = await db.messages('gc-keepme0000');
    expect(messages.single.body, 'hello');

    final tables = await db.raw.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table'",
    );
    final names = tables.map((r) => r['name']).toSet();
    for (final t in [
      'receipts',
      'media_transfers',
      'stickers',
      'event_rsvps',
      'held_messages',
      'blocked_people',
      'reports',
      'status_updates',
      'status_views',
      'scheduled_messages',
      'reminders',
      'poll_votes',
      'reactions',
      'members_seen',
      'group_meta',
    ]) {
      expect(names, contains(t), reason: 'missing table $t');
    }
    expect(names, isNot(contains('message_receipts')));
    expect(names, isNot(contains('status_posts')));

    final chatCols = await db.raw.rawQuery('PRAGMA table_info(chats)');
    final chatNames = chatCols.map((r) => r['name']).toSet();
    for (final c in [
      'auto_download',
      'locked_chat',
      'blocked',
      'pinned_at',
      'archived',
      'folder',
    ]) {
      expect(chatNames, contains(c), reason: 'missing chats.$c');
    }
    final msgCols = await db.raw.rawQuery('PRAGMA table_info(messages)');
    final msgNames = msgCols.map((r) => r['name']).toSet();
    for (final c in [
      'thumb_path',
      'media_chunks',
      'sticker',
      'contact_json',
      'event_json',
      'view_once',
      'delivered_at',
      'read_at',
      'sender_username',
    ]) {
      expect(msgNames, contains(c), reason: 'missing messages.$c');
    }
    await db.raw.close();

    // Reopen: already v11, must not crash or lose data.
    final again = await AppDatabase.open(path: path, singleInstance: false);
    expect((await again.chats()).single.title, 'Keep Me');
    await again.raw.close();
    await dir.delete(recursive: true);
  });
}
