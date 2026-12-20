import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/feature_gaps.dart';
import 'package:x_group_app/data/group_meta.dart';
import 'package:x_group_app/data/group_roles.dart';
import 'package:x_group_app/data/group_service.dart';
import 'package:x_group_app/data/hardening.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/media_store.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/transport/blossom_client.dart';
import 'package:x_group_app/data/transport/envelope.dart';

const room = 'gc-abcdefghij';
Message msg(
  String id, {
  String body = 'hi',
  String? senderId = 'dev-a',
  String? senderPubkey,
  bool viewOnce = false,
  int? expiresAt,
  String? mediaName,
  int at = 0,
}) => Message(
  id: id,
  chatId: room,
  sender: 'A',
  senderId: senderId,
  senderPubkey: senderPubkey,
  body: body,
  createdAt: at == 0 ? DateTime.now().millisecondsSinceEpoch : at,
  mine: false,
  viewOnce: viewOnce,
  expiresAt: expiresAt,
  mediaName: mediaName,
  mediaType: mediaName == null ? null : 'image/jpeg',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('envelope', () {
    test('mine never from fromId; viewOnce 1 and true', () {
      for (final v in [1, true]) {
        final inbound = Envelope.parseObject(
          {
            'v': 1,
            'id': 'm1',
            'type': 'image',
            'text': 'secret caption',
            'fromId': 'my-device',
            'name': 'Impostor',
            'ts': DateTime.now().millisecondsSinceEpoch,
            'fileName': 'x.jpg',
            'fileType': 'image/jpeg',
            'viewOnce': v,
          },
          room: room,
          myPubkey: 'a' * 64,
          myDeviceId: 'my-device',
          authorPubkey: 'b' * 64,
        )!;
        expect(inbound.message.mine, isFalse);
        expect(inbound.ownEcho, isFalse);
        expect(inbound.message.viewOnce, isTrue);
        expect(inbound.viewOnce, isTrue);
      }
    });

    test(
      'web checklist/location/expense parse; location-update suppressed',
      () {
        Map<String, dynamic> base(String type) => {
          'v': 1,
          'id': 'm-$type',
          'type': type,
          'fromId': 'dev-a',
          'name': 'A',
          'ts': DateTime.now().millisecondsSinceEpoch,
        };
        final checklist = Envelope.parseObject(
          {
            ...base('checklist'),
            'items': [
              {'text': 'Milk', 'done': true},
              {'text': 'Eggs', 'done': false},
            ],
          },
          room: room,
          myPubkey: '',
          myDeviceId: 'me',
        )!;
        expect(checklist.message.body, contains('- [x] Milk'));
        final loc = Envelope.parseObject(
          {...base('location'), 'label': 'Home', 'lat': 1.5, 'lng': 2.5},
          room: room,
          myPubkey: '',
          myDeviceId: 'me',
        )!;
        expect(loc.message.body, contains('📍 Home'));
        final exp = Envelope.parseObject(
          {...base('expense'), 'title': 'Tea', 'amount': 50, 'currency': 'INR'},
          room: room,
          myPubkey: '',
          myDeviceId: 'me',
        )!;
        expect(exp.message.body, contains('INR 50'));
        expect(
          Envelope.parseObject(
            base('location-update'),
            room: room,
            myPubkey: '',
            myDeviceId: 'me',
          ),
          isNull,
        );
      },
    );

    test('hosted video type + inline cap constants', () {
      final m = Message(
        id: 'v1',
        chatId: room,
        sender: 'Me',
        body: '',
        createdAt: 1,
        mediaName: 'v.mp4',
        mediaType: 'video/mp4',
        mediaSize: 999999,
      );
      final hosted = Envelope.plainMedia(
        message: m,
        fromId: 'me',
        name: 'Me',
        url: 'https://example.com/v.mp4',
      );
      expect(hosted['type'], 'hosted-video');
      expect(Envelope.inlineMediaMaxBytes, 180 * 1024);
    });
  });

  group('hardening/media guards', () {
    test('noncanonical IP URLs rejected', () {
      for (final url in [
        'https://127.0.0.1/x',
        'https://0x7f000001/x',
        'https://2130706433/x',
        'https://0177.0.0.1/x',
        'https://127.1/x',
        'https://localhost./x',
        'https://example.com./x',
      ]) {
        expect(mediaUrlAllowed(url), isFalse, reason: url);
      }
      expect(mediaUrlAllowed('https://blossom.example.com/x'), isTrue);
    });

    test('view-once never forwards; safeName dot reject', () {
      expect(forwardGuard(msg('a', viewOnce: true)).allowed, isFalse);
      expect(isForwardable(msg('a', viewOnce: true)), isFalse);
      expect(MediaStore.safeName('..'), 'file');
      expect(MediaStore.safeName('.hidden.jpg'), 'hidden.jpg');
      expect(MediaStore.safeName('...'), 'file');
    });

    test('image dimension precheck', () {
      // PNG IHDR 100000x100000
      final png = <int>[
        0x89,
        0x50,
        0x4E,
        0x47,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        1,
        0x86,
        0xA0,
        0,
        1,
        0x86,
        0xA0,
      ];
      expect(imageDimensions(png)?.width, 100000);
      expect(imageDimensionsSafe(png), isFalse);
    });

    test('blossom redirect to private + streamed cap', () async {
      final redirect = BlossomClient(
        client: MockClient((req) async {
          return http.Response(
            '',
            302,
            headers: {'location': 'https://127.0.0.1/secret'},
          );
        }),
      );
      expect(await redirect.download('https://blossom.example.com/x'), isNull);
      final big = BlossomClient(
        client: MockClient(
          (req) async => http.Response.bytes(List.filled(10000, 1), 200),
        ),
      );
      expect(
        await big.download('https://blossom.example.com/x', maxBytes: 100),
        isNull,
      );
    });
  });

  group('group meta/roles', () {
    test('invite expiry parsed and enforced', () {
      final past = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 10;
      expect(
        GroupMetaProtocol.parseInvite(
          'https://x-group.is-a.dev/#g=$room&exp=$past',
        ),
        isNull,
      );
      final future = past + 100000;
      expect(
        GroupMetaProtocol.parseInvite(
          'https://x-group.is-a.dev/#g=$room&exp=$future',
        ),
        room,
      );
    });

    test('unban tombstone latest-wins across stale merge', () {
      final now = DateTime.now().millisecondsSinceEpoch;
      final stale = GroupSafety.empty()..setBanned('u1', now - 1000);
      final fresh = GroupSafety.fromMeta(jsonDecode(jsonEncode(stale.toJson())))
        ..clearBanned('u1', nowMs: now);
      fresh.mergeDecisionsFrom(stale);
      expect(fresh.isBanned('u1'), isFalse);
      // Re-ban after unban wins again.
      fresh.setBanned('u1', now + 1000);
      expect(fresh.isBanned('u1'), isTrue);
    });

    test('grandfather by approve epoch', () {
      final safety = GroupSafety.empty();
      safety.setApproveJoin(true, 200000);
      expect(safety.stateFor('old', joinedAfterMs: 100000), 'approved');
      expect(safety.stateFor('new', joinedAfterMs: 300000), 'waiting');
    });

    test('promotion rank, perms subset, ownerless, legacy admins', () {
      const co = RoleEntry(id: 'co', name: 'Co', role: GroupRole.coAdmin);
      const member = RoleEntry(id: 'm', name: 'M', role: GroupRole.member);
      expect(
        GroupRoles.canSetRole(
          actor: co,
          target: member,
          nextRole: GroupRole.owner,
          bootstrap: false,
          targetIsActor: false,
        ),
        isFalse,
      );
      const owner = RoleEntry(id: 'o', name: 'O', role: GroupRole.owner);
      expect(
        validateRoleTransition(
          before: const [owner],
          after: const [],
          actorId: 'o',
        ),
        isFalse,
      );
      const limited = RoleEntry(
        id: 'co',
        name: 'Co',
        role: GroupRole.coAdmin,
        perms: [GroupPerm.manageRoles],
      );
      expect(
        validateRoleTransition(
          before: const [owner, limited],
          after: const [
            owner,
            limited,
            RoleEntry(
              id: 'm',
              name: 'M',
              role: GroupRole.moderator,
              perms: [GroupPerm.banMembers],
            ),
          ],
          actorId: 'co',
        ),
        isFalse,
      );
      expect(
        validateAdminTransition(
          before: const [AdminEntry(id: 'o', name: 'O')],
          after: const [],
          actorId: 'o',
        ),
        isFalse,
      );
      expect(
        validateAdminTransition(
          before: const [
            AdminEntry(id: 'o', name: 'O'),
            AdminEntry(id: 'a', name: 'A'),
          ],
          after: const [AdminEntry(id: 'a', name: 'A')],
          actorId: 'a',
        ),
        isFalse,
      );
    });
  });

  group('database', () {
    late AppDatabase db;
    setUp(() async {
      db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      await db.upsertChat(
        const Chat(id: room, kind: ChatKind.group, title: 'G'),
      );
    });
    tearDown(() => db.close());

    test('unsigned presence cannot overwrite pin; conflict rejected', () async {
      await db.noteMemberSeen(
        room,
        memberId: 'dev-a',
        pubkey: 'a' * 64,
        pubkeyTrusted: true,
      );
      await db.noteMemberSeen(room, memberId: 'dev-a', pubkey: 'b' * 64);
      expect(await db.boundPubkey(room, 'dev-a'), 'a' * 64);
      await db.noteMemberSeen(
        room,
        memberId: 'dev-a',
        pubkey: 'b' * 64,
        pubkeyTrusted: true,
      );
      expect(await db.boundPubkey(room, 'dev-a'), 'a' * 64);
      await db.noteMemberSeen(
        room,
        memberId: 'dev-b',
        pubkey: 'a' * 64,
        pubkeyTrusted: true,
      );
      expect(await db.boundPubkey(room, 'dev-b'), isNull);
    });

    test('safe snippet, badge excludes muted/locked, media filters', () async {
      await db.insertIncoming(
        msg('vo', body: 'caption', viewOnce: true, mediaName: 'x.jpg'),
      );
      expect((await db.chat(room))!.lastMessage, 'View-once photo');
      expect((await db.mediaMessages(room)), isEmpty);
      await db.upsertChat(
        const Chat(
          id: 'gc-muted1234',
          kind: ChatKind.group,
          title: 'M',
          unread: 5,
          muted: true,
        ),
      );
      await db.upsertChat(
        const Chat(
          id: 'gc-locked123',
          kind: ChatKind.group,
          title: 'L',
          unread: 7,
          lockedChat: true,
        ),
      );
      // room chat unread 1 from insert; muted/locked excluded.
      expect(await db.totalUnread(), 1);
    });

    test('held full payload + scheduled claim idempotent + pin max', () async {
      final held = msg(
        'h1',
        body: 'cap',
        mediaName: 'x.jpg',
        expiresAt: DateTime.now().millisecondsSinceEpoch + 999999,
      );
      await db.holdMessage(held, 'keyword');
      final stored = (await db.heldMessages(room)).single;
      expect(stored.fullMessage?.mediaName, 'x.jpg');
      expect(stored.fullMessage?.expiresAt, held.expiresAt);

      await db.insertScheduled(
        ScheduledMessage(
          id: 's1',
          chatId: room,
          body: 'later',
          sendAt: 1,
          createdAt: 0,
        ),
      );
      expect((await db.claimDueScheduled(10)).length, 1);
      expect((await db.claimDueScheduled(10)), isEmpty);

      for (var i = 0; i < 4; i++) {
        await db.insertIncoming(msg('p$i', body: 'pin $i'));
        final ok = await db.applyPin(
          'p$i',
          true,
          DateTime.now().millisecondsSinceEpoch,
        );
        expect(ok, i < 3);
      }
    });
  });

  group('receiver moderation', () {
    test(
      'banned/unapproved/spoofed/keyword-filename blocked or held',
      () async {
        FlutterSecureStorage.setMockInitialValues({});
        final identity = IdentityService();
        await identity.ensureIdentity();
        final db = await AppDatabase.open(
          path: inMemoryDatabasePath,
          singleInstance: false,
        );
        addTearDown(db.close);
        await db.upsertChat(
          const Chat(id: room, kind: ChatKind.group, title: 'G'),
        );
        final now = DateTime.now().millisecondsSinceEpoch;
        final safety = GroupSafety.empty()
          ..setApproveJoin(true, now - 10000)
          ..setBanned('banned-dev', now - 1000)
          ..setKeywords(['evil']);
        safety.raw['automod'] = const AutomodConfig(enabled: true).toJson();
        await db.saveGroupMetaJson(room, {
          'name': 'G',
          'admins': [
            {'id': identity.deviceId, 'name': 'Me'},
          ],
          'roles': [
            {'id': identity.deviceId, 'name': 'Me', 'role': 'owner'},
          ],
          'safety': safety.toJson(),
          'memberCount': 3,
        });
        final service = GroupService(
          db: db,
          api: ApiClient(
            client: MockClient((_) async => http.Response('{}', 200)),
          ),
          identity: identity,
          profile: () => const Profile(displayName: 'Me'),
          mqtt: () => null,
        );
        expect(
          (await service.evaluateInbound(
            room,
            msg('1', senderId: 'banned-dev'),
          )).verdict,
          AutomodVerdict.block,
        );
        expect(
          (await service.evaluateInbound(
            room,
            msg('2', senderId: 'waiting-dev'),
          )).verdict,
          AutomodVerdict.block,
        );
        // Approved sender, keyword only in filename -> held.
        final meta = await db.groupMetaJson(room);
        final sf = GroupSafety.fromMeta(meta!['safety'])
          ..decide('dev-a', approve: true, nowMs: now);
        meta['safety'] = sf.toJson();
        await db.saveGroupMetaJson(room, meta);
        expect(
          (await service.evaluateInbound(
            room,
            msg('3', body: 'ok', mediaName: 'evil.jpg'),
          )).verdict,
          AutomodVerdict.hold,
        );
        // Spoofed fromId against pin.
        await db.noteMemberSeen(
          room,
          memberId: 'dev-a',
          pubkey: 'a' * 64,
          pubkeyTrusted: true,
        );
        expect(
          (await service.evaluateInbound(
            room,
            msg('4', senderPubkey: 'b' * 64),
          )).verdict,
          AutomodVerdict.block,
        );
      },
    );
  });
}
