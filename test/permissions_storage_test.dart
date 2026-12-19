import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/media_store.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/permission_service.dart';
import 'package:x_group_app/data/transport/envelope.dart';

class FakeGateway implements PermissionGateway {
  final Map<AppPermission, PermissionState> states = {};
  final List<AppPermission> requested = [];
  @override
  Future<PermissionState> status(AppPermission p) async =>
      states[p] ?? PermissionState.denied;
  @override
  Future<PermissionState> request(AppPermission p) async {
    requested.add(p);
    return states[p] = PermissionState.granted;
  }

  @override
  Future<bool> openSettings() async => true;
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('permission flow: shows until completed, first-open order', () {
    expect(PermissionFlow.shouldShow(null), isTrue);
    expect(PermissionFlow.shouldShow('0'), isTrue);
    expect(PermissionFlow.shouldShow('1'), isFalse);
    expect(PermissionFlow.firstOpen.first, AppPermission.notifications);
    // Camera/mic/location are first-use only, never first-open.
    expect(PermissionFlow.firstOpen, isNot(contains(AppPermission.camera)));
    expect(PermissionFlow.firstOpen, isNot(contains(AppPermission.microphone)));
    expect(PermissionFlow.firstOpen, isNot(contains(AppPermission.location)));
  });

  test('requestFirstOpen asks each once, denial does not block', () async {
    final fake = FakeGateway()
      ..states[AppPermission.photos] = PermissionState.permanentlyDenied;
    // Permanently denied still returns a state; sequence completes.
    final service = PermissionService(fake);
    final results = await service.requestFirstOpen();
    expect(fake.requested, PermissionFlow.firstOpen);
    expect(results[AppPermission.notifications], PermissionState.granted);
  });

  test('media store: import, usage, clear — all on device', () async {
    final tmp = await Directory.systemTemp.createTemp('xg-media-');
    addTearDown(() => tmp.delete(recursive: true));
    final store = MediaStore(tmp);
    final src = File('${tmp.path}/photo.jpg')..writeAsBytesSync([1, 2, 3, 4]);
    final saved = await store.importFile(
      chatId: 'gc-abcdefghij',
      messageId: 'msg-1',
      sourcePath: src.path,
      fileName: 'photo.jpg',
    );
    expect(await saved.exists(), isTrue);
    final usage = await store.usage();
    expect(usage.totalBytes, 4);
    expect(usage.perChat['gc-abcdefghij'], 4);
    expect(await store.clearChat('gc-abcdefghij'), 4);
    expect((await store.usage()).totalBytes, 0);
    expect(MediaStore.formatBytes(1536), '1.5 KB');
    expect(MediaStore.safeName('../evil/name?.png'), isNot(contains('/')));
  });

  test('db v3: media fields round-trip + storage dashboard', () async {
    final db = await AppDatabase.open(
      path: inMemoryDatabasePath,
      singleInstance: false,
    );
    await db.upsertChat(
      const Chat(id: 'gc-abcdefghij', kind: ChatKind.group, title: 'T'),
    );
    await db.insertOutgoing(
      const Message(
        id: 'msg-m',
        chatId: 'gc-abcdefghij',
        sender: 'You',
        body: '',
        createdAt: 1000,
        mediaPath: '/phone/media/photo.jpg',
        mediaName: 'photo.jpg',
        mediaType: 'image/jpeg',
        mediaSize: 4096,
      ),
    );
    final m = (await db.messages('gc-abcdefghij')).single;
    expect(m.hasMedia, isTrue);
    expect(m.isImage, isTrue);
    expect(m.mediaOnDevice, isTrue);
    final rows = await db.storageByChat();
    expect(rows.single.mediaBytes, 4096);
    await db.clearChatMedia('gc-abcdefghij');
    expect((await db.messages('gc-abcdefghij')).single.mediaPath, isNull);
    await db.close();
  });

  test('envelope: media object PWA-shaped, inbound parses media', () {
    const message = Message(
      id: 'msg-m',
      chatId: 'gc-abcdefghij',
      sender: 'You',
      body: 'hi',
      createdAt: 1000,
      mediaName: 'photo.jpg',
      mediaType: 'image/jpeg',
      mediaSize: 10,
    );
    final object = Envelope.plainMedia(
      message: message,
      fromId: 'u_1',
      name: 'You',
      dataUrl: 'data:image/jpeg;base64,AQID',
    );
    expect(object['type'], 'image');
    expect(object['fileName'], 'photo.jpg');
    final inbound = Envelope.parseObject(
      {...object, 'fromId': 'u_2'},
      room: 'gc-abcdefghij',
      myPubkey: 'a' * 64,
      myDeviceId: 'u_1',
    );
    expect(inbound!.message.hasMedia, isTrue);
    expect(inbound.message.mediaData, contains('base64'));
    expect(inbound.message.body, 'hi');
  });
}
