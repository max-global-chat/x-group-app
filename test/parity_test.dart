import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/stickers.dart';
import 'package:x_group_app/data/transport/envelope.dart';

class FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
  @override
  Future<void> cancelForChat(String chatId) async {}
}

Future<AppState> makeState(AppDatabase db) async {
  FlutterSecureStorage.setMockInitialValues({});
  final identity = IdentityService();
  await identity.ensureIdentity();
  final state = AppState(
    db: db,
    api: ApiClient(),
    identity: identity,
    notifications: FakeNotifications(),
    enableSync: false,
  );
  await state.bootstrap();
  return state;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('sticker pack ids match the web pack', () {
    expect(Stickers.pack.map((s) => s.id), [
      'smile',
      'heart',
      'star',
      'cat',
      'rocket',
      'coffee',
      'sun',
      'flower',
    ]);
  });

  test('envelope: sticker, GIF and forwardOf round-trip (web shapes)', () {
    const sticker = Message(
      id: 'm1',
      chatId: 'dm-x',
      sender: 'Asha',
      body: 'Sticker',
      createdAt: 1000,
      stickerId: 'cat',
    );
    final wire = Envelope.plainSticker(
      message: sticker,
      fromId: 'u_asha',
      name: 'Asha',
    );
    expect(wire['type'], 'sticker');
    expect(wire['stickerId'], 'cat');
    final inbound = Envelope.parseObject(
      wire,
      room: 'dm-x',
      myPubkey: 'a' * 64,
      myDeviceId: 'u_me',
    )!;
    expect(inbound.message.isSticker, isTrue);
    expect(inbound.message.stickerId, 'cat');

    // Web sends GIFs as type:'image' + fileType image/gif.
    final gif = Envelope.parseObject(
      {
        'v': 1,
        'id': 'm2',
        'type': 'image',
        'text': '',
        'fromId': 'u_bala',
        'name': 'Bala',
        'ts': 2000,
        'fileName': 'party.gif',
        'fileType': 'image/gif',
        'fileSize': 12345,
        'data': 'data:image/gif;base64,R0lGODlh',
        'forwardOf': {'id': 'm0', 'fromName': 'Chitra', 'count': 6},
      },
      room: 'dm-x',
      myPubkey: 'a' * 64,
      myDeviceId: 'u_me',
    )!;
    expect(gif.message.isGif, isTrue);
    expect(gif.message.isForwarded, isTrue);
    expect(gif.message.forwardFromName, 'Chitra');
    expect(gif.message.forwardCount, 6);

    // Explicit type:'gif' from other clients also files as GIF.
    final gif2 = Envelope.parseObject(
      {
        'v': 1,
        'id': 'm3',
        'type': 'gif',
        'fromId': 'u_bala',
        'name': 'Bala',
        'ts': 3000,
        'data': 'data:image/gif;base64,R0lGODlh',
      },
      room: 'dm-x',
      myPubkey: 'a' * 64,
      myDeviceId: 'u_me',
    )!;
    expect(gif2.message.isGif, isTrue);
    expect(gif2.message.body, 'GIF');
  });

  test('DM sticker send + forward chain + actions parity', () async {
    final db = await AppDatabase.open(
      path: inMemoryDatabasePath,
      singleInstance: false,
    );
    final state = await makeState(db);
    const dm = Chat(id: 'dm-peer', kind: ChatKind.dm, title: 'Bala');
    const group = Chat(id: 'gc-abcdefghij', kind: ChatKind.group, title: 'G');
    await db.upsertChat(dm);
    await db.upsertChat(group);
    await state.reloadChats();

    // Sticker in a DM (the superseding ask) and in a group.
    final sticker = await state.sendSticker(dm, 'rocket');
    expect(sticker.isSticker, isTrue);
    expect((await db.messages(dm.id)).single.stickerId, 'rocket');

    // Forward sticker DM -> group, then group -> DM: count grows,
    // attribution stays with the original sender.
    final fwd1 = await state.forwardMessage(group, sticker);
    expect(fwd1.isSticker, isTrue);
    expect(fwd1.forwardCount, 1);
    final fwd2 = await state.forwardMessage(dm, fwd1);
    expect(fwd2.forwardCount, 2);
    expect(fwd2.forwardFromName, fwd1.forwardFromName);

    // Text forward + reply/star/pin(multi, max 3)/reaction/edit.
    final text = await state.sendText(dm, 'hello');
    final fwdText = await state.forwardMessage(group, text);
    expect(fwdText.body, 'hello');
    expect(fwdText.isForwarded, isTrue);

    await state.toggleStar(text);
    expect((await db.messageById(text.id))!.starred, isTrue);

    await state.toggleReaction(dm, text, '❤️');
    final reactions = await db.reactionsFor(dm.id);
    expect(reactions.single.emoji, '❤️');
    await state.toggleReaction(dm, text, '❤️');
    expect(await db.reactionsFor(dm.id), isEmpty);

    final pins = <Message>[];
    for (var i = 0; i < 3; i++) {
      final m = await state.sendText(dm, 'pin $i');
      await state.togglePin(dm, m);
      pins.add(m);
    }
    expect(await db.pinnedMessages(dm.id), hasLength(3));
    final fourth = await state.sendText(dm, 'pin 4');
    await expectLater(state.togglePin(dm, fourth), throwsA(isA<StateError>()));
    await state.togglePin(dm, pins.first);
    expect(await db.pinnedMessages(dm.id), hasLength(2));

    await state.editMessage(dm, text, 'hello edited');
    final edited = await db.messageById(text.id);
    expect(edited!.body, 'hello edited');
    expect(edited.edited, isTrue);

    // Deleted/locked messages cannot be forwarded.
    await expectLater(
      state.forwardMessage(
        group,
        const Message(
          id: 'x',
          chatId: 'dm-peer',
          sender: 'Bala',
          body: '',
          createdAt: 1,
          deleted: true,
        ),
      ),
      throwsA(isA<StateError>()),
    );
    await db.close();
  });
}
