import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/core/ids.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/models.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('group room id shape matches web app', () {
    expect(Ids.newGroupRoomId(), matches(RegExp(r'^gc-[a-z0-9]{10}$')));
    expect(Ids.newId('msg'), startsWith('msg-'));
  });

  test('person display name falls back to username', () {
    const p = Person(pubkey: 'ab', username: 'sahil1', code: 'S0EF');
    expect(p.displayName, 'sahil1');
  });

  test(
    'outbox: message + preview commit together, complete marks sent',
    () async {
      final db = await AppDatabase.open(path: inMemoryDatabasePath);
      const chat = Chat(id: 'gc-test12345', kind: ChatKind.group, title: 'T');
      await db.upsertChat(chat);
      const msg = Message(
        id: 'msg-1',
        chatId: 'gc-test12345',
        sender: 'You',
        body: 'hello',
        createdAt: 1000,
      );
      await db.insertOutgoing(msg);
      expect((await db.messages(chat.id)).single.body, 'hello');
      expect((await db.chat(chat.id))!.lastMessage, 'hello');
      expect(await db.pendingOutbox(), hasLength(1));
      await db.completeOutbox('msg-1');
      expect(await db.pendingOutbox(), isEmpty);
      expect((await db.messages(chat.id)).single.status, MessageStatus.sent);
      await db.close();
    },
  );

  test('settings persist last chat + unread counts', () async {
    final db = await AppDatabase.open(path: inMemoryDatabasePath);
    await db.upsertChat(
      const Chat(id: 'dm-x', kind: ChatKind.dm, title: 'Sahil'),
    );
    await db.setSetting('last_chat_id', 'dm-x');
    expect(await db.setting('last_chat_id'), 'dm-x');
    await db.insertIncoming(
      const Message(
        id: 'm2',
        chatId: 'dm-x',
        sender: 'Sahil',
        body: 'hi',
        createdAt: 2000,
        mine: false,
        status: MessageStatus.sent,
      ),
    );
    expect(await db.totalUnread(), 1);
    await db.markRead('dm-x');
    expect(await db.totalUnread(), 0);
    await db.close();
  });
}
