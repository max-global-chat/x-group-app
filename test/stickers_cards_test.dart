import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/media_store.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/sticker_service.dart';
import 'package:x_group_app/data/transport/envelope.dart';
import 'package:x_group_app/data/transport/sync_engine.dart';
import 'package:x_group_app/features/chat/attach_cards.dart';

class FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
  @override
  Future<void> cancelForChat(String chatId) async {}
}

Uint8List photoPng({int w = 900, int h = 600, bool transparent = false}) {
  final image = img.Image(width: w, height: h, numChannels: 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      if (transparent) {
        final inside =
            x > w ~/ 4 && x < 3 * w ~/ 4 && y > h ~/ 4 && y < 3 * h ~/ 4;
        image.setPixelRgba(x, y, 200, 40, 40, inside ? 255 : 0);
      } else {
        image.setPixelRgba(x, y, x * 255 ~/ w, y * 255 ~/ h, 128, 255);
      }
    }
  }
  return img.encodePng(image);
}

/// Build a zip with stored + deflated entries (test fixture).
Uint8List makeZip(List<(String, List<int>, bool deflate)> entries) {
  final out = BytesBuilder();
  final central = BytesBuilder();
  for (final (name, bytes, deflate) in entries) {
    final nameBytes = utf8.encode(name);
    final comp = deflate ? ZLibCodec(raw: true).encoder.convert(bytes) : bytes;
    final offset = out.length;
    void u16(BytesBuilder b, int v) => b.add([(v) & 0xff, (v >> 8) & 0xff]);
    void u32(BytesBuilder b, int v) =>
        b.add([v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff]);
    u32(out, 0x04034b50);
    u16(out, 20);
    u16(out, 0);
    u16(out, deflate ? 8 : 0);
    u16(out, 0);
    u16(out, 0);
    u32(out, 0); // crc (reader does not verify)
    u32(out, comp.length);
    u32(out, bytes.length);
    u16(out, nameBytes.length);
    u16(out, 0);
    out.add(nameBytes);
    out.add(comp);
    u32(central, 0x02014b50);
    u16(central, 20);
    u16(central, 20);
    u16(central, 0);
    u16(central, deflate ? 8 : 0);
    u16(central, 0);
    u16(central, 0);
    u32(central, 0);
    u32(central, comp.length);
    u32(central, bytes.length);
    u16(central, nameBytes.length);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0);
    u32(central, 0);
    u32(central, offset);
    central.add(nameBytes);
  }
  final centralBytes = central.toBytes();
  final centralOffset = out.length;
  out.add(centralBytes);
  void u16(int v) => out.add([v & 0xff, (v >> 8) & 0xff]);
  void u32(int v) =>
      out.add([v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff]);
  u32(0x06054b50);
  u16(0);
  u16(0);
  u16(entries.length);
  u16(entries.length);
  u32(centralBytes.length);
  u32(centralOffset);
  u16(0);
  return out.toBytes();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  const room = 'gc-abcdefghij';

  group('wire protocol (web-compatible)', () {
    test('sticker: type sticker + inline data under web cap', () {
      final webp = StickerMaker.make(photoPng())!;
      final m = Message(
        id: 'm1',
        chatId: room,
        sender: 'Me',
        body: '🧩 Sticker',
        createdAt: 1000,
        mediaName: 'sticker.webp',
        mediaType: 'image/webp',
        mediaSize: webp.length,
        isSticker: true,
      );
      final dataUrl = 'data:image/webp;base64,${base64Encode(webp)}';
      expect(dataUrl.length, lessThanOrEqualTo(120000));
      final obj = Envelope.plainMedia(
        message: m,
        fromId: 'u_me',
        name: 'Me',
        dataUrl: dataUrl,
      );
      expect(obj['type'], 'sticker');
      final inbound = Envelope.parseObject(
        obj,
        room: room,
        myPubkey: 'f' * 64,
        myDeviceId: 'u_other',
      )!;
      expect(inbound.message.isSticker, isTrue);
      expect(inbound.message.mediaData, dataUrl);
      expect(inbound.message.body, '🧩 Sticker');
    });

    test('web sticker without file fields still parses', () {
      final inbound = Envelope.parseObject(
        {
          'v': 1,
          'id': 'm2',
          'type': 'sticker',
          'stickerId': 'cat',
          'data': 'data:image/png;base64,iVBORw0KGgo=',
          'fromId': 'u_asha',
          'name': 'Asha',
          'ts': 1000,
        },
        room: room,
        myPubkey: 'f' * 64,
        myDeviceId: 'u_me',
      )!;
      expect(inbound.message.isSticker, isTrue);
      expect(inbound.message.mediaType, 'image/webp');
    });

    test('oversized sticker data is dropped, message kept', () {
      final inbound = Envelope.parseObject(
        {
          'v': 1,
          'id': 'm3',
          'type': 'sticker',
          'data': 'data:image/webp;base64,${'A' * 200000}',
          'fromId': 'u_asha',
          'name': 'Asha',
          'ts': 1000,
        },
        room: room,
        myPubkey: 'f' * 64,
        myDeviceId: 'u_me',
      )!;
      expect(inbound.message.mediaData, isNull);
    });

    test('contact: text fallback for web + card payload for native', () {
      final card = ContactCard(
        name: 'Asha Rao',
        username: 'asha',
        code: 'AB12',
        pubkey: 'a' * 64,
      );
      final m = Message(
        id: 'm4',
        chatId: room,
        sender: 'Me',
        body: card.fallbackText,
        createdAt: 1000,
        contact: card,
      );
      final obj = Envelope.plainContact(message: m, fromId: 'u_me', name: 'Me');
      // Web sanitizer drops unknown types: must stay type text.
      expect(obj['type'], 'text');
      expect(obj['text'], '👤 Asha Rao (@asha · AB12)');
      final inbound = Envelope.parseObject(
        obj,
        room: room,
        myPubkey: 'f' * 64,
        myDeviceId: 'u_other',
      )!;
      expect(inbound.message.contact!.username, 'asha');
      expect(inbound.message.contact!.pubkey, 'a' * 64);
    });

    test('hostile contact fields are stripped, text survives', () {
      final inbound = Envelope.parseObject(
        {
          'v': 1,
          'id': 'm5',
          'type': 'text',
          'text': '👤 Eve',
          'contact': {
            'name': 'Eve',
            'username': 'BAD NAME!!',
            'code': 'toolongcode',
            'pubkey': 'not-hex',
          },
          'fromId': 'u_eve',
          'name': 'Eve',
          'ts': 1000,
        },
        room: room,
        myPubkey: 'f' * 64,
        myDeviceId: 'u_me',
      )!;
      expect(inbound.message.contact!.username, isNull);
      expect(inbound.message.contact!.code, isNull);
      expect(inbound.message.contact!.pubkey, isNull);
    });

    test('event: exact web shape round-trips, caps applied', () {
      final when = DateTime.now().millisecondsSinceEpoch + 86400000;
      final m = Message(
        id: 'm6',
        chatId: room,
        sender: 'Me',
        body: '📅 Picnic',
        createdAt: 1000,
        event: EventData(
          title: 'Picnic',
          when: when,
          location: 'Lake park',
          description: 'Bring food',
        ),
      );
      final obj = Envelope.plainEvent(message: m, fromId: 'u_me', name: 'Me');
      expect(obj['type'], 'event');
      expect(obj['title'], 'Picnic');
      expect(obj['when'], when);
      expect(obj['location'], 'Lake park');
      expect(obj['cancelled'], false);
      final inbound = Envelope.parseObject(
        obj,
        room: room,
        myPubkey: 'f' * 64,
        myDeviceId: 'u_other',
      )!;
      expect(inbound.message.event!.title, 'Picnic');
      expect(inbound.message.body, '📅 Picnic');
      final hostile = EventData.fromWire({
        'title': 'x' * 300,
        'when': 99999999999999,
        'location': 'y' * 400,
        'description': 'z' * 900,
      })!;
      expect(hostile.title.length, 100);
      expect(hostile.location.length, 200);
      expect(hostile.description.length, 500);
      expect(hostile.when, 0);
    });
  });

  group('sticker maker', () {
    test('photo -> square webp under cap, transparent corners', () {
      final webp = StickerMaker.make(photoPng())!;
      expect(webp.length, lessThanOrEqualTo(StickerMaker.maxBytes));
      final decoded = img.decodeImage(webp)!;
      expect(decoded.width, decoded.height);
      expect(decoded.width, lessThanOrEqualTo(512));
      // Rounded frame: corner transparent, edge white outline.
      expect(decoded.getPixel(1, 1).a, lessThan(20));
      final edge = decoded.getPixel(decoded.width ~/ 2, 6);
      expect(edge.r, greaterThan(240));
      expect(edge.a, greaterThan(240));
    });

    test('transparent source gets dilated white outline', () {
      final webp = StickerMaker.make(photoPng(transparent: true))!;
      final decoded = img.decodeImage(webp)!;
      // Just outside the red square (starts at 25%): white halo.
      final halo = decoded.getPixel(
        (decoded.width * 0.125).round() - 4,
        decoded.height ~/ 2,
      );
      expect(halo.a, greaterThan(200));
      expect(halo.r, greaterThan(240));
      expect(halo.g, greaterThan(240));
      // Far corner stays transparent.
      expect(decoded.getPixel(2, 2).a, lessThan(20));
    });

    test('non-image returns null', () {
      expect(StickerMaker.make([1, 2, 3]), isNull);
    });
  });

  group('zip pack import', () {
    test('stored + deflated images, junk skipped, names sanitized', () {
      final zip = makeZip([
        ('pack/cat.png', photoPng(w: 200, h: 200), false),
        ('pack/dog.jpg', img.encodeJpg(img.Image(width: 50, height: 50)), true),
        ('pack/readme.txt', utf8.encode('hi'), false),
        ('../../evil.png', photoPng(w: 60, h: 60), false),
      ]);
      final images = StickerZip.images(zip);
      expect(images.length, 3);
      expect(images.map((e) => e.$1), contains('evil.png'));
      expect(images.every((e) => !e.$1.contains('/')), isTrue);
    });

    test('not a zip / no images throws readable error', () {
      expect(
        () => StickerZip.images(Uint8List.fromList([1, 2, 3])),
        throwsA(isA<FormatException>()),
      );
      final zip = makeZip([('a.txt', utf8.encode('x'), false)]);
      expect(() => StickerZip.images(zip), throwsA(isA<FormatException>()));
    });
  });

  group('library + cards end-to-end (saved chat, local)', () {
    late AppDatabase db;
    late Directory tmp;
    late AppState state;
    late Chat saved;

    setUp(() async {
      db = await AppDatabase.open(path: inMemoryDatabasePath);
      tmp = await Directory.systemTemp.createTemp('xg_stickers');
      FlutterSecureStorage.setMockInitialValues({});
      final identity = IdentityService();
      await identity.ensureIdentity();
      state = AppState(
        db: db,
        api: ApiClient(
          client: MockClient((_) async => http.Response('{}', 404)),
        ),
        identity: identity,
        notifications: FakeNotifications(),
        mediaStore: MediaStore(tmp),
        enableSync: false,
      );
      await state.bootstrap();
      saved = state.chats.firstWhere((c) => c.kind == ChatKind.saved);
    });
    tearDown(() async {
      await db.close();
      await tmp.delete(recursive: true);
    });

    test('create, favourite, send sticker; recent order', () async {
      final service = StickerService(db, tmp);
      final sticker = await service.createFromPhoto(photoPng());
      expect(await File(sticker.path).exists(), isTrue);
      await service.setFavorite(sticker, true);
      final all = await service.all();
      expect(all.single.favorite, isTrue);
      final message = await state.sendSticker(saved, all.single);
      expect(message.isSticker, isTrue);
      expect(message.mediaOnDevice, isTrue);
      final stored = await db.messageById(message.id);
      expect(stored!.isSticker, isTrue);
      expect((await service.all()).single.useCount, 1);
      await service.delete(all.single);
      expect(await service.all(), isEmpty);
      expect(await File(sticker.path).exists(), isFalse);
    });

    test('import zip pack into library', () async {
      final service = StickerService(db, tmp);
      final zip = makeZip([
        ('a.png', photoPng(w: 300, h: 200), true),
        ('b.png', photoPng(w: 200, h: 300), false),
      ]);
      final imported = await service.importZip(zip, pack: 'Cats');
      expect(imported.length, 2);
      expect(imported.every((s) => s.pack == 'Cats'), isTrue);
      expect((await service.all()).length, 2);
    });

    test('favourite a received sticker message', () async {
      final service = StickerService(db, tmp);
      final webp = StickerMaker.make(photoPng())!;
      final received = Message(
        id: 'm-recv',
        chatId: room,
        sender: 'Asha',
        body: '🧩 Sticker',
        createdAt: 1000,
        mine: false,
        mediaName: 'sticker.webp',
        mediaType: 'image/webp',
        mediaSize: webp.length,
        mediaData: 'data:image/webp;base64,${base64Encode(webp)}',
        isSticker: true,
      );
      final fav = await service.favouriteReceived(received);
      expect(fav.favorite, isTrue);
      expect(fav.source, 'received');
    });

    test('send contact + event, RSVP toggle, cancel', () async {
      final contact = await state.sendContact(
        saved,
        const ContactCard(name: 'Asha', username: 'asha', code: 'AB12'),
      );
      expect(contact.contact!.fallbackText, '👤 Asha (@asha · AB12)');
      final when = DateTime.now().millisecondsSinceEpoch + 86400000;
      final event = await state.sendEvent(
        saved,
        EventData(title: 'Picnic', when: when, location: 'Park'),
      );
      expect(event.event!.title, 'Picnic');
      await state.toggleRsvp(saved, event, 'going');
      var rsvps = await state.eventRsvps(event);
      expect(rsvps.single.response, 'going');
      await state.toggleRsvp(saved, event, 'maybe');
      rsvps = await state.eventRsvps(event);
      expect(rsvps.single.response, 'maybe');
      await state.toggleRsvp(saved, event, 'maybe'); // toggle off
      expect(await state.eventRsvps(event), isEmpty);
      await state.cancelEvent(saved, event);
      final stored = await db.messageById(event.id);
      expect(stored!.event!.cancelled, isTrue);
      // Past events rejected.
      await expectLater(
        state.sendEvent(saved, EventData(title: 'Old', when: 1000)),
        throwsArgumentError,
      );
    });

    test('tombstone scrubs card payloads', () async {
      final event = await state.sendEvent(
        saved,
        EventData(
          title: 'Secret picnic',
          when: DateTime.now().millisecondsSinceEpoch + 86400000,
        ),
      );
      await db.tombstoneMessage(event.id, 'Me');
      final stored = await db.messageById(event.id);
      expect(stored!.event, isNull);
      expect(stored.body, '');
    });
  });

  group('RSVP side-events via sync ingest (web rules)', () {
    late AppDatabase db;
    late SyncEngine engine;
    final when = DateTime.now().millisecondsSinceEpoch + 86400000;

    setUp(() async {
      db = await AppDatabase.open(path: inMemoryDatabasePath);
      FlutterSecureStorage.setMockInitialValues({});
      final identity = IdentityService();
      await identity.ensureIdentity();
      engine = SyncEngine(
        db: db,
        api: ApiClient(
          client: MockClient((_) async => http.Response('{}', 404)),
        ),
        identity: identity,
        notifications: FakeNotifications(),
        profile: () => const Profile(displayName: 'Me'),
      );
      await db.upsertChat(
        const Chat(id: room, kind: ChatKind.group, title: 'G'),
      );
      await db.insertIncoming(
        Message(
          id: 'ev1',
          chatId: room,
          sender: 'Asha',
          senderId: 'u_asha',
          body: '📅 Picnic',
          createdAt: 1000,
          mine: false,
          event: EventData(title: 'Picnic', when: when),
        ),
        countUnread: false,
      );
    });
    tearDown(() => db.close());

    Map<String, dynamic> rsvp(String by, String response, int ts) => {
      'kind': 'rsvp',
      'v': 1,
      'id': 'r_$by$ts',
      'eventId': 'ev1',
      'response': response,
      'remove': false,
      'byId': by,
      'byName': by,
      'ts': ts,
    };

    test('rsvp, move, remove, stale and late rejected', () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      await engine.ingestChannel(room, 'rsvps', rsvp('u_bob', 'going', now));
      await engine.ingestChannel(
        room,
        'rsvps',
        rsvp('u_bob', 'maybe', now + 10),
      );
      var rows = await db.eventRsvps(room, 'ev1');
      expect(rows.single.response, 'maybe');
      // Stale copy arriving late must not overwrite.
      await engine.ingestChannel(room, 'rsvps', rsvp('u_bob', 'going', now));
      rows = await db.eventRsvps(room, 'ev1');
      expect(rows.single.response, 'maybe');
      // Cast after the event starts: rejected by its own ts.
      await engine.ingestChannel(
        room,
        'rsvps',
        rsvp('u_cid', 'going', when + 1000),
      );
      expect((await db.eventRsvps(room, 'ev1')).length, 1);
      // Remove.
      await engine.ingestChannel(room, 'rsvps', {
        ...rsvp('u_bob', 'maybe', now + 20),
        'remove': true,
      });
      expect(await db.eventRsvps(room, 'ev1'), isEmpty);
    });

    test('cancel only by creator; rsvp after cancel rejected', () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      await engine.ingestChannel(room, 'rsvps', {
        'kind': 'event-cancel',
        'v': 1,
        'id': 'ec_1',
        'eventId': 'ev1',
        'byId': 'u_bob',
        'byName': 'Bob',
        'ts': now,
      });
      expect((await db.messageById('ev1'))!.event!.cancelled, isFalse);
      await engine.ingestChannel(room, 'rsvps', {
        'kind': 'event-cancel',
        'v': 1,
        'id': 'ec_2',
        'eventId': 'ev1',
        'byId': 'u_asha',
        'byName': 'Asha',
        'ts': now,
      });
      expect((await db.messageById('ev1'))!.event!.cancelled, isTrue);
      await engine.ingestChannel(
        room,
        'rsvps',
        rsvp('u_bob', 'going', now + 5000),
      );
      expect(await db.eventRsvps(room, 'ev1'), isEmpty);
    });

    test('event edit via edits channel, creator only', () async {
      await engine.ingestChannel(room, 'edits', {
        'kind': 'edit',
        'v': 1,
        'id': 'e_1',
        'targetId': 'ev1',
        'title': 'Big picnic',
        'when': when + 3600000,
        'location': 'Beach',
        'description': '',
        'byId': 'u_bob',
        'byName': 'Bob',
        'ts': DateTime.now().millisecondsSinceEpoch,
      });
      expect((await db.messageById('ev1'))!.event!.title, 'Picnic');
      await engine.ingestChannel(room, 'edits', {
        'kind': 'edit',
        'v': 1,
        'id': 'e_2',
        'targetId': 'ev1',
        'title': 'Big picnic',
        'when': when + 3600000,
        'location': 'Beach',
        'description': '',
        'byId': 'u_asha',
        'byName': 'Asha',
        'ts': DateTime.now().millisecondsSinceEpoch + 1000,
      });
      final edited = (await db.messageById('ev1'))!.event!;
      expect(edited.title, 'Big picnic');
      expect(edited.location, 'Beach');
    });
  });

  group('card widgets', () {
    testWidgets('event bubble RSVP + contact bubble render', (tester) async {
      late AppDatabase db;
      late AppState state;
      await tester.runAsync(() async {
        db = await AppDatabase.open(path: inMemoryDatabasePath);
        FlutterSecureStorage.setMockInitialValues({});
        final identity = IdentityService();
        await identity.ensureIdentity();
        state = AppState(
          db: db,
          api: ApiClient(
            client: MockClient((_) async => http.Response('{}', 404)),
          ),
          identity: identity,
          notifications: FakeNotifications(),
          enableSync: false,
        );
        await state.bootstrap();
      });
      const chat = Chat(id: room, kind: ChatKind.group, title: 'G');
      final when = DateTime.now().millisecondsSinceEpoch + 86400000;
      final event = Message(
        id: 'ev1',
        chatId: room,
        sender: 'Asha',
        body: '📅 Picnic',
        createdAt: 1000,
        mine: false,
        event: EventData(title: 'Picnic', when: when, location: 'Park'),
      );
      final contact = Message(
        id: 'c1',
        chatId: room,
        sender: 'Asha',
        body: '👤 Asha (@asha)',
        createdAt: 1000,
        mine: false,
        contact: const ContactCard(name: 'Asha', username: 'asha'),
      );
      var changed = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                EventBubble(
                  state: state,
                  chat: chat,
                  message: event,
                  rsvps: const [],
                  onChanged: () async => changed++,
                ),
                ContactBubble(state: state, message: contact),
              ],
            ),
          ),
        ),
      );
      expect(find.text('Picnic'), findsOneWidget);
      expect(find.textContaining('Going · 0'), findsOneWidget);
      expect(find.text('@asha'), findsOneWidget);
      expect(find.text('Tap to message'), findsOneWidget);
      await tester.tap(find.textContaining('Going · 0'));
      // Real SQLite IO needs the real async zone.
      final rsvps = await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        return db.eventRsvps(room, 'ev1');
      });
      expect(changed, 1);
      expect(rsvps!.single.response, 'going');
      await tester.runAsync(() => db.close());
    });
  });
}
