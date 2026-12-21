import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite/sqflite.dart' as sqflite;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/group_meta.dart';
import 'package:x_group_app/data/group_service.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/transport/mqtt_transport.dart';
import 'package:x_group_app/data/transport/nostr_event.dart';
import 'package:x_group_app/features/group/group_info_screen.dart';

class FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
  @override
  Future<void> cancelForChat(String chatId) async {}
}

class FakeMqtt implements MqttTransport {
  final controller =
      StreamController<(String, String, Map<String, dynamic>)>.broadcast();
  final published = <(String, String, Map<String, dynamic>, bool)>[];
  @override
  Stream<(String, String, Map<String, dynamic>)> get inbound =>
      controller.stream;
  @override
  bool get connected => true;
  @override
  Future<void> connect(List<String> rooms) async {}
  @override
  Future<void> subscribeRooms(List<String> rooms) async {}
  @override
  Future<bool> publish(
    String room,
    Map<String, dynamic> object, {
    String channel = 'messages',
    bool retain = false,
  }) async {
    published.add((room, channel, object, retain));
    return true;
  }

  @override
  Future<bool> publishChannel(
    String room,
    String channel,
    Map<String, dynamic> object,
  ) => publish(room, object, channel: channel);
  @override
  Future<void> subscribeInbox(String myPub24) async {}
  @override
  Future<bool> publishTopic(String topic, Map<String, dynamic> object) async {
    final slash = topic.lastIndexOf('/');
    return publish(
      topic.substring(0, slash),
      object,
      channel: topic.substring(slash + 1),
    );
  }

  @override
  set onConnected(void Function()? callback) {}

  @override
  Future<void> dispose() => controller.close();
}

Future<IdentityService> makeIdentity() async {
  FlutterSecureStorage.setMockInitialValues({});
  final identity = IdentityService();
  await identity.ensureIdentity();
  return identity;
}

ApiClient fakeApi() => ApiClient(
  client: MockClient((request) async {
    if (request.url.path.endsWith('/groups/meta')) {
      if (request.method == 'GET') {
        return http.Response(
          jsonEncode({
            'ok': true,
            'room': request.url.queryParameters['room'],
            'name': 'Preview Group',
            'logo': '',
            'updated_at': 1,
          }),
          200,
        );
      }
      return http.Response('{"ok":true}', 200);
    }
    return http.Response('{"ok":false}', 404);
  }),
);

Future<(AppDatabase, IdentityService, GroupService, FakeMqtt)> makeService({
  String name = 'Asha',
}) async {
  final db = await AppDatabase.open(
    path: inMemoryDatabasePath,
    singleInstance: false,
  );
  final identity = await makeIdentity();
  final mqtt = FakeMqtt();
  final service = GroupService(
    db: db,
    api: fakeApi(),
    identity: identity,
    profile: () => Profile(displayName: name, username: 'asha', code: 'ABCD'),
    mqtt: () => mqtt,
  );
  return (db, identity, service, mqtt);
}

Map<String, dynamic> baseMeta({
  required String name,
  required int now,
  List<Map<String, String>> admins = const [],
  String adminsBy = '',
  int disappear = 0,
  String disappearBy = '',
  Map<String, dynamic>? safety,
  String safetyBy = '',
}) => {
  'v': 1,
  'name': name,
  'logo': '',
  'nameTs': now,
  'logoTs': now,
  'ts': now,
  'disappear': disappear,
  'disappearTs': now,
  'disappearBy': disappearBy,
  'admins': admins,
  'adminsTs': now,
  'adminsBy': adminsBy,
  'description': null,
  'descriptionTs': now,
  'safety': safety ?? GroupSafety.empty().toJson(),
  'safetyTs': now,
  'safetyBy': safetyBy,
  'memberCount': 0,
  'memberCountTs': now,
  'memberCountBy': adminsBy,
  'e2ee': false,
  'e2eeTs': now,
};

Future<Map<String, dynamic>> signedMeta(
  Map<String, dynamic> meta, {
  required IdentityService signer,
  required String room,
}) async {
  final wire = Map<String, dynamic>.from(meta);
  wire['_actorEv'] = await GroupMetaProtocol.signActor(
    secret: signer.secret,
    roomId: room,
    deviceId: signer.deviceId!,
    meta: wire,
  );
  return wire;
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('invite parsing accepts links, rejects junk and glued ids', () {
    expect(
      GroupMetaProtocol.parseInvite(
        'https://x-group.is-a.dev/#g=gc-abc123xyz9',
      ),
      'gc-abc123xyz9',
    );
    expect(GroupMetaProtocol.parseInvite('gc-abc123xyz9'), 'gc-abc123xyz9');
    expect(
      GroupMetaProtocol.parseInvite('xgroup://join?g=gc-abc123xyz9'),
      'gc-abc123xyz9',
    );
    expect(
      GroupMetaProtocol.parseInvite(
        'Join us! https://x-group.is-a.dev/#g=gc-abc123xyz9 please',
      ),
      'gc-abc123xyz9',
    );
    expect(GroupMetaProtocol.parseInvite('hello gc-abc123xyz9'), isNull);
    expect(GroupMetaProtocol.parseInvite('gc-abc123xyz99'), isNull);
    expect(GroupMetaProtocol.parseInvite('gc-ABC123XYZ9'), isNull);
    expect(GroupMetaProtocol.parseInvite(''), isNull);
    expect(
      GroupMetaProtocol.inviteLink('gc-abc123xyz9'),
      'https://x-group.is-a.dev/#g=gc-abc123xyz9',
    );
  });

  test('stableStringify sorts keys like the PWA', () {
    expect(
      GroupMetaProtocol.stableStringify({
        'b': 1,
        'a': [
          true,
          null,
          {'d': 'x', 'c': 2},
        ],
      }),
      '{"a":[true,null,{"c":2,"d":"x"}],"b":1}',
    );
  });

  test('actor proof binds value: tampering fails verification', () async {
    final signer = await makeIdentity();
    const room = 'gc-abcdefghij';
    final now = DateTime.now().millisecondsSinceEpoch;
    final meta = baseMeta(
      name: 'Family',
      now: now,
      admins: [
        {'id': signer.deviceId!, 'name': 'Asha'},
      ],
      adminsBy: signer.deviceId!,
    );
    final wire = await signedMeta(meta, signer: signer, room: room);
    Future<bool> verify(Map<String, dynamic> m, {bool bound = true}) =>
        GroupMetaProtocol.verifyActor(
          m,
          actorId: signer.deviceId!,
          clockField: 'adminsTs',
          roomId: room,
          requireBound: bound,
          boundDeviceId: (pub) =>
              pub == signer.publicKeyHex ? signer.deviceId! : '',
        );
    expect(await verify(wire), isTrue);
    // Replay the proof with a forged admin list at the same clock.
    final forged = Map<String, dynamic>.from(wire)
      ..['admins'] = [
        {'id': 'u_attacker', 'name': 'Attacker'},
      ];
    expect(await verify(forged), isFalse);
    // Unbound key cannot act as an existing admin.
    expect(
      await GroupMetaProtocol.verifyActor(
        wire,
        actorId: signer.deviceId!,
        clockField: 'adminsTs',
        roomId: room,
        requireBound: true,
        boundDeviceId: (_) => '',
      ),
      isFalse,
    );
  });

  test('safety decisions: latest wins, tie keeps approval', () {
    final safety = GroupSafety.empty()..setApproveJoin(true, 1000);
    expect(safety.stateFor('u_a'), 'waiting');
    safety.decide('u_a', approve: true, nowMs: 2000);
    expect(safety.stateFor('u_a'), 'approved');
    safety.decide('u_a', approve: false, nowMs: 3000);
    expect(safety.stateFor('u_a'), 'declined');
    safety.decide('u_a', approve: true, nowMs: 3000);
    expect(safety.stateFor('u_a'), 'approved');
    // Unknown safety fields survive a round trip.
    final raw = GroupSafety.fromMeta({
      'approveJoin': true,
      'approveSince': 5,
      'slowSec': 30,
      'approved': [
        ['u_b', 10, 'a' * 64],
      ],
      'declined': [],
    });
    expect(raw.raw['slowSec'], 30);
    expect(raw.decisionFor('u_b').pub, 'a' * 64);
  });

  test('delete eligibility: author/admin within 2 days', () {
    const now = 10000000000;
    bool can(bool mine, bool admin, int ageMs) =>
        GroupMetaProtocol.canDeleteForEveryone(
          mine: mine,
          iAmAdmin: admin,
          messageAtMs: now - ageMs,
          nowMs: now,
        );
    expect(can(true, false, 1000), isTrue);
    expect(can(false, true, 1000), isTrue);
    expect(can(false, false, 1000), isFalse);
    expect(can(true, false, 3 * 24 * 60 * 60 * 1000), isFalse);
  });

  test('applyMeta: clocks, bootstrap admin, forged admin rejected', () async {
    final (db, me, service, _) = await makeService();
    final peer = await makeIdentity();
    const room = 'gc-abcdefghij';
    await db.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Old'),
    );
    final now = DateTime.now().millisecondsSinceEpoch;

    // Bootstrap: peer claims first admin with a valid proof.
    var meta = baseMeta(
      name: 'Family',
      now: now,
      admins: [
        {'id': peer.deviceId!, 'name': 'Bala'},
      ],
      adminsBy: peer.deviceId!,
    );
    meta['description'] = {
      'text': 'Our family group',
      'by': peer.deviceId,
      'byName': 'Bala',
      'at': now,
      'ts': now,
    };
    await service.applyMeta(
      room,
      await signedMeta(meta, signer: peer, room: room),
    );
    var chat = await db.chat(room);
    expect(chat!.title, 'Family');
    expect(chat.description, 'Our family group');
    expect(service.adminsOf(await service.metaFor(room)).single.name, 'Bala');

    // Stale name clock must not revert the name.
    final stale = baseMeta(name: 'Stale Name', now: now - 100000);
    stale['ts'] = now + 1000;
    stale['nameTs'] = now - 100000;
    await service.applyMeta(room, stale);
    expect((await db.chat(room))!.title, 'Family');

    // Forged admin change: I am not an admin, proof is mine.
    final forged = baseMeta(
      name: 'Family',
      now: now + 2000,
      admins: [
        {'id': me.deviceId!, 'name': 'Asha'},
      ],
      adminsBy: me.deviceId!,
    );
    await service.applyMeta(
      room,
      await signedMeta(forged, signer: me, room: room),
    );
    expect(
      service.adminsOf(await service.metaFor(room)).single.id,
      peer.deviceId,
    );

    // Real admin (bound via members_seen) sets the timer.
    await db.noteMemberSeen(
      room,
      memberId: peer.deviceId!,
      name: 'Bala',
      pubkey: peer.publicKeyHex,
      pubkeyTrusted: true,
    );
    final timerMeta = baseMeta(
      name: 'Family',
      now: now + 3000,
      admins: [
        {'id': peer.deviceId!, 'name': 'Bala'},
      ],
      adminsBy: peer.deviceId!,
      disappear: 604800000,
      disappearBy: peer.deviceId!,
    );
    await service.applyMeta(
      room,
      await signedMeta(timerMeta, signer: peer, room: room),
    );
    chat = await db.chat(room);
    expect(chat!.disappearMs, 604800000);

    // Invalid timer value is ignored.
    final badTimer = baseMeta(
      name: 'Family',
      now: now + 4000,
      admins: [
        {'id': peer.deviceId!, 'name': 'Bala'},
      ],
      adminsBy: peer.deviceId!,
      disappear: 12345,
      disappearBy: peer.deviceId!,
    );
    await service.applyMeta(
      room,
      await signedMeta(badTimer, signer: peer, room: room),
    );
    expect((await db.chat(room))!.disappearMs, 604800000);
    await db.close();
  });

  test('approveJoin: join request ingest, approve, waiting state', () async {
    final (db, me, service, mqtt) = await makeService();
    final joiner = await makeIdentity();
    const room = 'gc-abcdefghij';
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Family'),
    );
    // I am admin; turn approval on (grandfathers seen members).
    await db.saveGroupMetaJson(
      room,
      baseMeta(
        name: 'Family',
        now: now,
        admins: [
          {'id': me.deviceId!, 'name': 'Asha'},
        ],
        adminsBy: me.deviceId!,
      ),
    );
    await service.members(room);
    await service.setApproveJoin(room, true);
    expect(
      mqtt.published.where((p) => p.$2 == 'meta' && p.$4).isNotEmpty,
      isTrue,
      reason: 'meta published retained',
    );
    final publishedMeta = mqtt.published.lastWhere((p) => p.$2 == 'meta').$3;
    expect(publishedMeta['_actorEv'], isNotNull);
    expect(GroupSafety.fromMeta(publishedMeta['safety']).approveJoin, isTrue);

    // Joiner publishes a signed request; ingest stores it.
    final content = {
      'type': 'joinreq',
      'room': room,
      'from': joiner.publicKeyHex,
      'deviceId': joiner.deviceId,
      'name': 'Bala',
      'code': 'WXYZ',
      'country': 'IN',
      'ts': now,
    };
    final event = await NostrEvent.sign(
      secret: joiner.secret,
      kind: 1,
      tags: [
        ['g', room],
        ['c', 'joinreq'],
      ],
      content: jsonEncode(content),
      createdAtSeconds: now ~/ 1000,
    );
    expect(await service.ingestJoinRequest(room, event.toJson()), isTrue);
    var data = await service.load(room);
    expect(data.pending.single.name, 'Bala');
    expect(data.pending.single.code, 'WXYZ');

    await service.decideJoinRequest(room, data.pending.single, approve: true);
    data = await service.load(room);
    expect(data.pending, isEmpty);
    expect(data.safety.stateFor(joiner.deviceId!), 'approved');
    expect(data.safety.decisionFor(joiner.deviceId!).pub, joiner.publicKeyHex);
    expect(data.changes.first.kind, 'approved');
    await db.close();
  });

  test('members derived: you first, admins, senders, seen', () async {
    final (db, me, service, _) = await makeService();
    const room = 'gc-abcdefghij';
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Family'),
    );
    await db.saveGroupMetaJson(
      room,
      baseMeta(
        name: 'Family',
        now: now,
        admins: [
          {'id': 'u_bala', 'name': 'Bala'},
        ],
        adminsBy: 'u_bala',
      ),
    );
    await db.noteMemberSeen(
      room,
      memberId: 'u_bala',
      name: 'Bala',
      username: 'bala',
      code: 'WXYZ',
      country: 'IN',
    );
    await db.insertIncoming(
      Message(
        id: 'm1',
        chatId: room,
        sender: 'Chitra',
        senderId: 'u_chitra',
        body: 'hi',
        createdAt: now,
        mine: false,
        status: MessageStatus.sent,
      ),
      countUnread: false,
    );
    final members = await service.members(room);
    expect(members.first.isMe, isTrue);
    expect(members.first.id, me.deviceId);
    expect(members[1].name, 'Bala');
    expect(members[1].isAdmin, isTrue);
    expect(members[1].username, 'bala');
    expect(members.map((m) => m.name), contains('Chitra'));
    await db.close();
  });

  test('delete for everyone: local tombstone + signed ingest', () async {
    final (db, me, service, mqtt) = await makeService();
    const room = 'gc-abcdefghij';
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Family'),
    );
    await db.saveGroupMetaJson(
      room,
      baseMeta(
        name: 'Family',
        now: now,
        admins: [
          {'id': me.deviceId!, 'name': 'Asha'},
        ],
        adminsBy: me.deviceId!,
      ),
    );
    const message = Message(
      id: 'm-other',
      chatId: room,
      sender: 'Bala',
      senderId: 'u_bala',
      body: 'spam',
      createdAt: 0,
      mine: false,
      status: MessageStatus.sent,
    );
    // Fresh copy so the 2-day window passes.
    final fresh = Message(
      id: message.id,
      chatId: room,
      sender: message.sender,
      senderId: message.senderId,
      body: message.body,
      createdAt: now,
      mine: false,
      status: MessageStatus.sent,
    );
    await db.insertIncoming(fresh, countUnread: false);
    await service.deleteForEveryone(room, fresh);
    final tombstone = await db.messageById('m-other');
    expect(tombstone!.deleted, isTrue);
    expect(tombstone.body, isEmpty);
    final deleteEvent = mqtt.published.lastWhere((p) => p.$2 == 'deletes').$3;
    expect(deleteEvent['kind'], 'delete');
    expect(deleteEvent['proof'], isNotNull);

    // A non-admin, non-author delete is rejected on ingest.
    final stranger = await makeIdentity();
    const target = Message(
      id: 'm-keep',
      chatId: room,
      sender: 'Bala',
      senderId: 'u_bala',
      body: 'keep me',
      createdAt: 0,
      mine: false,
      status: MessageStatus.sent,
    );
    await db.insertIncoming(
      Message(
        id: target.id,
        chatId: room,
        sender: target.sender,
        senderId: target.senderId,
        body: target.body,
        createdAt: now,
        mine: false,
        status: MessageStatus.sent,
      ),
      countUnread: false,
    );
    final applied = await service.ingestDelete(room, {
      'kind': 'delete',
      'v': 1,
      'id': 'd_x',
      'targetId': 'm-keep',
      'byId': stranger.deviceId,
      'byName': 'Stranger',
      'ts': now,
    });
    expect(applied, isFalse);
    expect((await db.messageById('m-keep'))!.deleted, isFalse);
    await db.close();
  });

  test('DB v4: fresh schema + v3 upgrade keeps data', () async {
    final dir = await Directory.systemTemp.createTemp('xg_v4_test');
    final path = '${dir.path}/old.db';
    // Build a v3 database exactly as the previous release did.
    final old = await sqflite.openDatabase(
      path,
      version: 3,
      onCreate: (db, _) async {
        await db.execute(
          'CREATE TABLE chats(id TEXT PRIMARY KEY, kind TEXT NOT NULL, '
          'title TEXT NOT NULL, username TEXT, code TEXT, peer_pubkey TEXT, '
          "last_message TEXT NOT NULL DEFAULT '', "
          'last_at INTEGER NOT NULL DEFAULT 0, '
          'unread INTEGER NOT NULL DEFAULT 0, '
          'muted INTEGER NOT NULL DEFAULT 0)',
        );
        await db.execute(
          'CREATE TABLE messages(id TEXT PRIMARY KEY, chat_id TEXT NOT NULL, '
          'sender TEXT NOT NULL, body TEXT NOT NULL, '
          'created_at INTEGER NOT NULL, mine INTEGER NOT NULL DEFAULT 1, '
          "status TEXT NOT NULL DEFAULT 'pending', "
          'locked INTEGER NOT NULL DEFAULT 0, sender_pubkey TEXT, '
          'media_path TEXT, media_name TEXT, media_type TEXT, '
          'media_size INTEGER NOT NULL DEFAULT 0, media_url TEXT, '
          'media_data TEXT)',
        );
        await db.execute(
          'CREATE TABLE outbox(message_id TEXT PRIMARY KEY, '
          'chat_id TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, '
          'next_retry INTEGER NOT NULL DEFAULT 0)',
        );
        await db.execute(
          'CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)',
        );
        await db.insert('chats', {
          'id': 'gc-abcdefghij',
          'kind': 'group',
          'title': 'Legacy Group',
        });
        await db.insert('messages', {
          'id': 'm-old',
          'chat_id': 'gc-abcdefghij',
          'sender': 'Bala',
          'body': 'old message',
          'created_at': 123,
          'mine': 0,
          'status': 'sent',
        });
      },
    );
    await old.close();

    final db = await AppDatabase.open(path: path, singleInstance: false);
    final chat = await db.chat('gc-abcdefghij');
    expect(chat!.title, 'Legacy Group');
    expect(chat.joinState, 'joined');
    expect(chat.disappearMs, 0);
    expect((await db.messages(chat.id)).single.body, 'old message');
    // New tables work after upgrade.
    await db.noteMemberSeen(chat.id, memberId: 'u_bala', name: 'Bala');
    expect(await db.membersSeen(chat.id), hasLength(1));
    await db.saveGroupMetaJson(chat.id, {'name': 'Legacy Group'});
    expect((await db.groupMetaJson(chat.id))!['name'], 'Legacy Group');
    await db.deleteChatLocal(chat.id);
    expect(await db.chat(chat.id), isNull);
    expect(await db.messages(chat.id), isEmpty);
    await db.close();
    await dir.delete(recursive: true);
  });

  testWidgets('group info: header, tabs, you first, admin chip, pending', (
    tester,
  ) async {
    // Real SQLite I/O does not complete under fake-async; do all
    // setup + first load inside runAsync.
    late AppDatabase db;
    late AppState state;
    late Chat chat;
    await tester.runAsync(() async {
      db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      final identity = await makeIdentity();
      state = AppState(
        db: db,
        api: fakeApi(),
        identity: identity,
        notifications: FakeNotifications(),
        enableSync: false,
      );
      await state.bootstrap();
      await state.setDisplayName('Asha');
      chat = await state.createGroup('Family');
      await db.noteMemberSeen(
        chat.id,
        memberId: 'u_bala',
        name: 'Bala',
        username: 'bala',
        code: 'WXYZ',
        country: 'IN',
      );
      await tester.pumpWidget(
        MaterialApp(
          home: GroupInfoScreen(state: state, chat: chat),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await tester.pumpAndSettle();

    expect(find.text('Family'), findsWidgets);
    expect(find.text('Share'), findsOneWidget);
    expect(find.text('Search'), findsOneWidget);
    expect(find.text('Members'), findsOneWidget);
    expect(find.text('Media'), findsNothing); // no Media tab
    expect(find.text('Settings'), findsOneWidget);
    expect(find.text('Add group description'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Bala'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('You'), findsOneWidget);
    expect(find.text('Owner'), findsOneWidget);
    expect(find.text('Bala'), findsOneWidget);
    expect(find.textContaining('@bala'), findsOneWidget);
    expect(find.text('Add members'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('View member changes'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('View member changes'), findsOneWidget);

    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Invite link'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Approve new members'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Approve new members'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Leave group'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Leave group'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.textContaining('Group created by Asha'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.textContaining('Group created by Asha'), findsOneWidget);

    // Members/Settings tabs only: Media + Disappearing live
    // in Settings now.
    await tester.scrollUntilVisible(
      find.text('Disappearing messages'),
      -200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Disappearing messages'), findsOneWidget);
    expect(find.text('Media'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Encryption'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Encryption'), findsOneWidget);
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await db.close();
    });
  });

  test('merge: disappearing timer sweeps expired only', () async {
    final (db, me, service, mqtt) = await makeService();
    const room = 'gc-abcdefghij';
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Family'),
    );
    await db.insertIncoming(
      Message(
        id: 'm-expired',
        chatId: room,
        sender: 'Bala',
        body: 'gone',
        createdAt: now - 90000000,
        expiresAt: now - 1000,
        mine: false,
        status: MessageStatus.sent,
      ),
      countUnread: false,
    );
    await db.insertIncoming(
      Message(
        id: 'm-forever',
        chatId: room,
        sender: 'Bala',
        body: 'stay',
        createdAt: now - 90000000,
        mine: false,
        status: MessageStatus.sent,
      ),
      countUnread: false,
    );
    // Expired rows are hidden even before the sweep runs.
    expect((await db.messages(room)).map((m) => m.id), ['m-forever']);
    await db.deleteExpired(nowMs: now);
    expect(await db.messageById('m-expired'), isNull);
    expect(await db.messageById('m-forever'), isNotNull);
    await db.close();
  });

  test('merge: E2EE room delete encrypts, plaintext rejected', () async {
    final (db, me, service, mqtt) = await makeService();
    const room = 'gc-abcdefghij';
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Family'),
    );
    final meta = baseMeta(
      name: 'Family',
      now: now,
      admins: [
        {'id': me.deviceId!, 'name': 'Asha'},
      ],
      adminsBy: me.deviceId!,
    );
    meta['e2ee'] = true;
    await db.saveGroupMetaJson(room, meta);
    final fresh = Message(
      id: 'm-spam',
      chatId: room,
      sender: 'Bala',
      senderId: 'u_bala',
      body: 'spam',
      createdAt: now,
      mine: false,
      status: MessageStatus.sent,
    );
    await db.insertIncoming(fresh, countUnread: false);
    // Plaintext delete into an E2EE room: rejected.
    final plainApplied = await service.ingestDelete(room, {
      'kind': 'delete',
      'v': 1,
      'id': 'd_plain',
      'targetId': 'm-spam',
      'byId': me.deviceId,
      'byName': 'Asha',
      'ts': now,
    });
    expect(plainApplied, isFalse);
    expect((await db.messageById('m-spam'))!.deleted, isFalse);
    // Outgoing delete rides as a v2 envelope when crypto is wired.
    service.encryptSideEvent = (r, obj) async => {
      'v': 2,
      'enc': 1,
      'id': obj['id'],
      'from': me.publicKeyHex,
      'room': r,
      'skm': 'ciphertext',
      'ts': now,
      'push': 0,
    };
    await service.deleteForEveryone(room, fresh);
    final wire = mqtt.published.lastWhere((p) => p.$2 == 'deletes').$3;
    expect(wire['v'], 2);
    expect(wire['enc'], 1);
    expect(wire['kind'], isNull, reason: 'no plaintext kind on wire');
    await db.close();
  });
}
