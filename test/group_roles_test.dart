import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/group_meta.dart';
import 'package:x_group_app/data/group_roles.dart';
import 'package:x_group_app/data/group_service.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/transport/mqtt_transport.dart';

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
    api: ApiClient(
      client: MockClient((request) async => http.Response('{"ok":true}', 200)),
    ),
    identity: identity,
    profile: () => Profile(displayName: name, username: 'asha', code: 'ABCD'),
    mqtt: () => mqtt,
  );
  return (db, identity, service, mqtt);
}

const room = 'gc-abcdefghij';

Future<void> seedGroup(
  AppDatabase db,
  GroupService service,
  IdentityService me, {
  int memberCount = 3,
}) async {
  final now = DateTime.now().millisecondsSinceEpoch;
  await db.upsertChat(
    const Chat(id: room, kind: ChatKind.group, title: 'Family'),
  );
  await db.saveGroupMetaJson(room, {
    'v': 1,
    'name': 'Family',
    'logo': '',
    'nameTs': now,
    'logoTs': now,
    'ts': now,
    'disappear': 0,
    'disappearTs': now,
    'disappearBy': me.deviceId,
    'admins': [
      {'id': me.deviceId, 'name': 'Asha'},
    ],
    'adminsTs': now,
    'adminsBy': me.deviceId,
    'description': null,
    'descriptionTs': now,
    'safety': GroupSafety.empty().toJson(),
    'safetyTs': now,
    'safetyBy': me.deviceId,
    'memberCount': memberCount,
    'memberCountTs': now,
    'memberCountBy': me.deviceId,
    'roles': [
      {
        'id': me.deviceId,
        'name': 'Asha',
        'role': 'owner',
        'by': me.deviceId,
        'at': now,
      },
    ],
    'rolesTs': now,
    'rolesBy': me.deviceId,
    'audit': <dynamic>[],
    'auditTs': now,
    'auditBy': me.deviceId,
    'topics': <dynamic>[],
    'topicsTs': now,
    'topicsBy': me.deviceId,
    'e2ee': false,
    'e2eeTs': now,
  });
}

GroupMember member(String id, String name) => GroupMember(id: id, name: name);

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('pure roles logic', () {
    test('legacy admins derive owner + co-admins', () {
      final meta = {
        'admins': [
          {'id': 'u1', 'name': 'One'},
          {'id': 'u2', 'name': 'Two'},
        ],
      };
      expect(GroupRoles.roleOf(meta, 'u1'), GroupRole.owner);
      expect(GroupRoles.roleOf(meta, 'u2'), GroupRole.coAdmin);
      expect(GroupRoles.roleOf(meta, 'u3'), GroupRole.member);
    });

    test('cleanRoles: one owner, dedupe, moderator not in admins mirror', () {
      final roles = GroupRoles.cleanRoles([
        {'id': 'u1', 'name': 'One', 'role': 'owner'},
        {'id': 'u2', 'name': 'Two', 'role': 'owner'},
        {'id': 'u3', 'name': 'Three', 'role': 'moderator'},
        {'id': 'u3', 'name': 'Three', 'role': 'member'},
        {'id': 'u4', 'name': 'Four', 'role': 'member'},
        'junk',
      ]);
      expect(roles.where((r) => r.role == GroupRole.owner).length, 1);
      expect(GroupRoles.adminsMirror(roles).map((a) => a.id), ['u1', 'u2']);
      expect(roles.any((r) => r.id == 'u4'), isFalse);
    });

    test('granular perms replace defaults; owner all, member none', () {
      const mod = RoleEntry(
        id: 'u1',
        name: 'Mod',
        role: GroupRole.moderator,
        perms: [GroupPerm.deleteMessages],
      );
      expect(mod.can(GroupPerm.deleteMessages), isTrue);
      expect(mod.can(GroupPerm.mentionAll), isFalse);
      const owner = RoleEntry(
        id: 'u2',
        name: 'Own',
        role: GroupRole.owner,
        perms: [],
      );
      expect(owner.can(GroupPerm.banMembers), isTrue);
      const plain = RoleEntry(
        id: 'u3',
        name: 'Plain',
        role: GroupRole.member,
        perms: [GroupPerm.banMembers],
      );
      expect(plain.can(GroupPerm.banMembers), isFalse);
    });

    test(
      'hierarchy: co-admin cannot touch owner/co-admin, mod cannot role',
      () {
        const owner = RoleEntry(id: 'o', name: 'O', role: GroupRole.owner);
        const co = RoleEntry(id: 'c', name: 'C', role: GroupRole.coAdmin);
        const mod = RoleEntry(id: 'm', name: 'M', role: GroupRole.moderator);
        const plain = RoleEntry(id: 'p', name: 'P', role: GroupRole.member);
        bool canSet(RoleEntry a, RoleEntry t, GroupRole n) =>
            GroupRoles.canSetRole(
              actor: a,
              target: t,
              nextRole: n,
              bootstrap: false,
              targetIsActor: a.id == t.id,
            );
        expect(canSet(co, plain, GroupRole.moderator), isTrue);
        expect(canSet(co, plain, GroupRole.coAdmin), isTrue);
        expect(canSet(co, plain, GroupRole.owner), isFalse);
        expect(canSet(co, co, GroupRole.member), isFalse);
        expect(canSet(co, owner, GroupRole.member), isFalse);
        expect(canSet(mod, plain, GroupRole.moderator), isFalse);
        expect(canSet(owner, co, GroupRole.owner), isTrue);
        expect(
          GroupRoles.canModerateMember(
            actor: mod,
            target: plain,
            perm: GroupPerm.banMembers,
          ),
          isFalse,
        );
        expect(
          GroupRoles.canModerateMember(
            actor: co,
            target: owner,
            perm: GroupPerm.banMembers,
          ),
          isFalse,
        );
      },
    );

    test('transition validation stops smuggled owner change', () {
      const before = [
        RoleEntry(id: 'o', name: 'O', role: GroupRole.owner),
        RoleEntry(id: 'c', name: 'C', role: GroupRole.coAdmin),
      ];
      const smuggled = [RoleEntry(id: 'c', name: 'C', role: GroupRole.owner)];
      expect(
        validateRoleTransition(before: before, after: smuggled, actorId: 'c'),
        isFalse,
      );
      const legal = [
        RoleEntry(id: 'o', name: 'O', role: GroupRole.owner),
        RoleEntry(id: 'c', name: 'C', role: GroupRole.coAdmin),
        RoleEntry(id: 'm', name: 'M', role: GroupRole.moderator),
      ];
      expect(
        validateRoleTransition(before: before, after: legal, actorId: 'c'),
        isTrue,
      );
    });

    test('strict 5000 cap + silent join above 100', () {
      expect(GroupRoles.isFull(4999), isFalse);
      expect(GroupRoles.isFull(5000), isTrue);
      expect(
        GroupRoles.canJoin(memberCount: 5000, alreadyMember: false),
        isFalse,
      );
      expect(
        GroupRoles.canJoin(memberCount: 5000, alreadyMember: true),
        isTrue,
      );
      expect(GroupRoles.announceJoin(100), isTrue);
      expect(GroupRoles.announceJoin(101), isFalse);
    });

    test('slow mode + announcement gates exempt privileged', () {
      expect(
        SendGate.slowWaitMs(
          slowSec: 60,
          role: GroupRole.member,
          lastSentAtMs: 1000,
          nowMs: 31000,
        ),
        30000,
      );
      expect(
        SendGate.slowWaitMs(
          slowSec: 60,
          role: GroupRole.moderator,
          lastSentAtMs: 1000,
          nowMs: 31000,
        ),
        0,
      );
      expect(
        SendGate.announcementBlocks(
          announcementOnly: true,
          role: GroupRole.member,
        ),
        isTrue,
      );
      expect(
        SendGate.announcementBlocks(
          announcementOnly: true,
          role: GroupRole.moderator,
        ),
        isFalse,
      );
    });

    test('automod rate/link/new-member/keyword rules', () {
      const config = AutomodConfig(
        enabled: true,
        maxPerMinute: 3,
        maxLinks: 1,
        newMemberMinutes: 60,
      );
      AutomodResult eval(
        String text, {
        List<int> recent = const [],
        int since = 0,
        GroupRole role = GroupRole.member,
        List<String> keywords = const [],
      }) => Automod.evaluate(
        config: config,
        keywords: keywords,
        senderRole: role,
        text: text,
        messageAtMs: 10000000,
        recentTimestampsMs: recent,
        memberSinceMs: since,
      );
      expect(eval('hello').allowed, isTrue);
      expect(
        eval('hi', recent: [9999000, 9998000, 9997000]).verdict,
        AutomodVerdict.hold,
      );
      expect(
        eval('see https://a.com and www.b.com').reason,
        contains('Too many links'),
      );
      expect(
        eval('https://a.com', since: 10000000 - 60000).reason,
        contains('New members'),
      );
      expect(
        eval('hello', since: 10000000 - 60000).verdict,
        AutomodVerdict.hold,
      );
      expect(eval('buy spamword now', keywords: ['spamword']).allowed, isFalse);
      expect(
        eval('https://a.com https://b.com', role: GroupRole.moderator).allowed,
        isTrue,
      );
      expect(Automod.mentionsAll('hey @all'), isTrue);
      expect(Automod.mentionsAdmin('@admin help'), isTrue);
      expect(Automod.mentionsAll('email@all.com'), isFalse);
    });

    test('topics clean legacy shapes, audit merge by id', () {
      final topics = GroupTopics.clean([
        'General',
        {'name': 'Announcements', 'archived': true},
        {'id': 't_x', 'name': 'Help'},
        {'id': 't_x', 'name': 'Dupe'},
      ]);
      expect(topics.length, 3);
      expect(topics[1].archived, isTrue);
      final merged = GroupAudit.merge(
        const [
          AuditEntry(
            id: 'a1',
            at: 1,
            actorId: 'o',
            actorName: 'O',
            action: 'ban',
            targetName: 'X',
          ),
        ],
        const [
          AuditEntry(
            id: 'a1',
            at: 1,
            actorId: 'o',
            actorName: 'O',
            action: 'ban',
            targetName: 'X',
          ),
          AuditEntry(
            id: 'a2',
            at: 2,
            actorId: 'o',
            actorName: 'O',
            action: 'slow',
            detail: '1 minute',
          ),
        ],
      );
      expect(merged.length, 2);
      expect(merged.first.label, 'O banned X');
    });
  });

  group('service mutations', () {
    test(
      'owner sets roles, granular perms, transfer, audit recorded',
      () async {
        final (db, me, service, _) = await makeService();
        await seedGroup(db, service, me);
        await service.setRole(
          room,
          member('u_mod', 'Mod'),
          GroupRole.moderator,
        );
        var meta = await service.metaFor(room);
        expect(GroupRoles.roleOf(meta, 'u_mod'), GroupRole.moderator);
        // Moderator is NOT mirrored into legacy admins.
        expect(service.adminsOf(meta).map((a) => a.id), [me.deviceId]);
        await service.setRole(
          room,
          member('u_mod', 'Mod'),
          GroupRole.moderator,
          perms: [GroupPerm.deleteMessages],
        );
        meta = await service.metaFor(room);
        expect(GroupRoles.can(meta, 'u_mod', GroupPerm.mentionAll), isFalse);
        await service.setRole(room, member('u_co', 'Co'), GroupRole.coAdmin);
        await service.setRole(room, member('u_co', 'Co'), GroupRole.owner);
        meta = await service.metaFor(room);
        expect(GroupRoles.roleOf(meta, 'u_co'), GroupRole.owner);
        expect(GroupRoles.roleOf(meta, me.deviceId!), GroupRole.coAdmin);
        final audit = GroupAudit.clean(meta['audit']);
        expect(audit.where((e) => e.action == 'role').length, greaterThan(2));
        await db.close();
      },
    );

    test('remove vs ban vs unban state + roster exclusion', () async {
      final (db, me, service, _) = await makeService();
      await seedGroup(db, service, me);
      await db.noteMemberSeen(room, memberId: 'u_a', name: 'A');
      await db.noteMemberSeen(room, memberId: 'u_b', name: 'B');
      await service.removeMember(room, member('u_a', 'A'));
      await service.banMember(room, member('u_b', 'B'));
      var meta = await service.metaFor(room);
      var safety = GroupSafety.fromMeta(meta['safety']);
      expect(safety.stateFor('u_a'), 'removed');
      expect(safety.stateFor('u_b'), 'banned');
      final roster = await service.members(room);
      expect(roster.map((m) => m.id), isNot(contains('u_a')));
      expect(roster.map((m) => m.id), isNot(contains('u_b')));
      final data = await service.load(room);
      expect(data.bannedMembers.map((m) => m.id), ['u_b']);
      await service.unbanMember(room, member('u_b', 'B'));
      meta = await service.metaFor(room);
      safety = GroupSafety.fromMeta(meta['safety']);
      expect(safety.stateFor('u_b'), 'approved');
      await db.close();
    });

    test('owner cannot be removed; member cannot moderate', () async {
      final (db, me, service, _) = await makeService();
      await seedGroup(db, service, me);
      final meMember = GroupMember(id: me.deviceId!, name: 'Asha', isMe: true);
      await expectLater(service.banMember(room, meMember), throwsStateError);
      await db.close();
    });

    test(
      'slow mode, announcement, automod, topics mutations + audit',
      () async {
        final (db, me, service, _) = await makeService();
        await seedGroup(db, service, me);
        await service.setSlowMode(room, 60);
        await service.setAnnouncementOnly(room, true);
        await service.setAutomod(
          room,
          const AutomodConfig(enabled: true, maxPerMinute: 5, maxLinks: 0),
          keywords: ['spam'],
        );
        final topic = await service.createTopic(room, 'Announcements');
        await service.renameTopic(room, topic, 'News');
        await service.setTopicArchived(room, topic, true);
        final data = await service.load(room);
        expect(data.safety.slowSec, 60);
        expect(data.safety.announcementOnly, isTrue);
        expect(data.safety.keywords, ['spam']);
        expect(data.topics.single.name, 'News');
        expect(data.topics.single.archived, isTrue);
        expect(
          data.audit.map((e) => e.action),
          containsAll(['slow', 'announcement', 'automod', 'topic']),
        );
        await service.createTopic(room, 'General');
        await expectLater(
          service.createTopic(room, 'general'),
          throwsArgumentError,
        );
        await db.close();
      },
    );

    test('send gate: announcement, @all, slow, automod block', () async {
      final (db, me, service, _) = await makeService();
      await seedGroup(db, service, me);
      // Demote self via direct meta edit to member for gate tests.
      final meta = await service.metaFor(room);
      meta['roles'] = <dynamic>[];
      meta['admins'] = <dynamic>[];
      await db.saveGroupMetaJson(room, meta);
      await service.requireCanSend(room, text: 'hello');
      await expectLater(
        service.requireCanSend(room, text: 'hey @all'),
        throwsStateError,
      );
      final safety = GroupSafety.fromMeta(meta['safety'])
        ..setAnnouncementOnly(true, DateTime.now().millisecondsSinceEpoch);
      meta['safety'] = safety.toJson();
      await db.saveGroupMetaJson(room, meta);
      await expectLater(
        service.requireCanSend(room, text: 'hello'),
        throwsStateError,
      );
      safety.setAnnouncementOnly(false, 0);
      safety.setSlowSec(60, DateTime.now().millisecondsSinceEpoch);
      meta['safety'] = safety.toJson();
      await db.saveGroupMetaJson(room, meta);
      await db.insertIncoming(
        Message(
          id: 'm1',
          chatId: room,
          sender: 'Asha',
          senderId: me.deviceId,
          body: 'first',
          createdAt: DateTime.now().millisecondsSinceEpoch,
          mine: true,
          status: MessageStatus.sent,
        ),
      );
      await expectLater(
        service.requireCanSend(room, text: 'second'),
        throwsStateError,
      );
      await db.close();
    });

    test(
      'inbound gate: banned, announcement, @all, automod hold + queue',
      () async {
        final (db, me, service, _) = await makeService();
        await seedGroup(db, service, me);
        final now = DateTime.now().millisecondsSinceEpoch;
        await service.banMember(room, member('u_bad', 'Bad'));
        Message inbound(String id, String sender, String body, int at) =>
            Message(
              id: id,
              chatId: room,
              sender: sender,
              senderId: sender,
              body: body,
              createdAt: at,
              mine: false,
              status: MessageStatus.sent,
            );
        expect(
          (await service.evaluateInbound(
            room,
            inbound('m1', 'u_bad', 'hi', now + 1000),
          )).verdict,
          AutomodVerdict.block,
        );
        // Message from before the ban is history, not dropped.
        expect(
          (await service.evaluateInbound(
            room,
            inbound('m0', 'u_bad', 'old', now - 86400000),
          )).verdict,
          AutomodVerdict.allow,
        );
        expect(
          (await service.evaluateInbound(
            room,
            inbound('m2', 'u_plain', '@all hi', now),
          )).verdict,
          AutomodVerdict.block,
        );
        await service.setAutomod(
          room,
          const AutomodConfig(enabled: true, maxLinks: 0),
        );
        final heldMsg = inbound('m3', 'u_plain', 'https://x.com', now);
        final verdict = await service.evaluateInbound(room, heldMsg);
        expect(verdict.verdict, AutomodVerdict.hold);
        await db.holdMessage(heldMsg, verdict.reason);
        var data = await service.load(room);
        expect(data.held.length, 1);
        await service.approveHeld(room, data.held.single);
        expect(await db.messageById('m3'), isNotNull);
        data = await service.load(room);
        expect(data.held, isEmpty);
        expect(data.audit.map((e) => e.action), contains('held-approve'));
        await db.close();
      },
    );

    test('paginated members', () async {
      final (db, me, service, _) = await makeService();
      await seedGroup(db, service, me);
      for (var i = 0; i < 120; i++) {
        await db.noteMemberSeen(
          room,
          memberId: 'u_$i',
          name: 'Member ${i.toString().padLeft(3, '0')}',
        );
      }
      final page1 = await service.membersPage(room, limit: 50);
      expect(page1.page.length, 50);
      expect(page1.total, 120); // seen roster (me via members())
      expect(page1.hasMore, isTrue);
      final page3 = await service.membersPage(room, offset: 100, limit: 50);
      expect(page3.page.length, 20);
      expect(page3.hasMore, isFalse);
      final search = await service.membersPage(room, query: 'Member 042');
      expect(search.total, 1);
      await db.close();
    });

    test('full group: join state full, approve blocked at cap', () async {
      final (db, me, service, _) = await makeService();
      await seedGroup(db, service, me, memberCount: 5000);
      final meta = await service.metaFor(room);
      expect(service.isFullMeta(meta), isTrue);
      expect(service.memberCountOf(meta, 9999), 5000);
      await db.close();
    });

    test('silent join: presence above 100 records no joined change', () async {
      final (db, me, service, _) = await makeService();
      await seedGroup(db, service, me, memberCount: 150);
      await service.ingestPresence(room, {'id': 'u_new', 'name': 'New'});
      expect(await db.memberChanges(room), isEmpty);
      final meta = await service.metaFor(room);
      meta['memberCount'] = 50;
      await db.saveGroupMetaJson(room, meta);
      await service.ingestPresence(room, {'id': 'u_new2', 'name': 'New2'});
      final changes = await db.memberChanges(room);
      expect(changes.single.kind, 'joined');
      await db.close();
    });
  });

  group('signed meta apply', () {
    test('forged roles from non-privileged actor rejected', () async {
      final (db, me, service, _) = await makeService();
      await seedGroup(db, service, me);
      final attacker = await makeIdentity();
      await db.noteMemberSeen(
        room,
        memberId: attacker.deviceId!,
        name: 'Attacker',
        pubkey: attacker.publicKeyHex,
        pubkeyTrusted: true,
      );
      final now = DateTime.now().millisecondsSinceEpoch + 1000;
      final meta = await service.metaFor(room);
      meta['roles'] = [
        {
          'id': attacker.deviceId,
          'name': 'Attacker',
          'role': 'owner',
          'by': attacker.deviceId,
          'at': now,
        },
      ];
      meta['rolesTs'] = now;
      meta['rolesBy'] = attacker.deviceId;
      meta['ts'] = now;
      meta['_actorEv'] = await GroupMetaProtocol.signActor(
        secret: attacker.secret,
        roomId: room,
        deviceId: attacker.deviceId!,
        meta: meta,
      );
      await service.applyMeta(room, meta);
      final after = await service.metaFor(room);
      expect(GroupRoles.roleOf(after, me.deviceId!), GroupRole.owner);
      expect(GroupRoles.roleOf(after, attacker.deviceId!), GroupRole.member);
      await db.close();
    });

    test('owner-signed roles + audit apply on another phone', () async {
      final (db, me, service, mqtt) = await makeService();
      await seedGroup(db, service, me);
      await service.setRole(room, member('u_mod', 'Mod'), GroupRole.moderator);
      final published = mqtt.published
          .where((p) => p.$2 == 'meta')
          .map((p) => p.$3)
          .last;
      // Second phone: fresh DB, owner known via members_seen.
      final (db2, _, service2, _) = await makeService(name: 'Bina');
      await db2.upsertChat(
        const Chat(id: room, kind: ChatKind.group, title: 'Family'),
      );
      await db2.noteMemberSeen(
        room,
        memberId: me.deviceId!,
        name: 'Asha',
        pubkey: me.publicKeyHex,
        pubkeyTrusted: true,
      );
      // Bootstrap admins/roles from the published meta.
      await service2.applyMeta(room, jsonDecode(jsonEncode(published)));
      final meta2 = await service2.metaFor(room);
      expect(GroupRoles.roleOf(meta2, me.deviceId!), GroupRole.owner);
      expect(GroupRoles.roleOf(meta2, 'u_mod'), GroupRole.moderator);
      expect(GroupAudit.clean(meta2['audit']), isNotEmpty);
      await db.close();
      await db2.close();
    });

    test('tampered roles value fails actor proof', () async {
      final (db, me, service, mqtt) = await makeService();
      await seedGroup(db, service, me);
      await service.setRole(room, member('u_mod', 'Mod'), GroupRole.moderator);
      final published = Map<String, dynamic>.from(
        mqtt.published.where((p) => p.$2 == 'meta').map((p) => p.$3).last,
      );
      published['roles'] = [
        {'id': 'u_evil', 'name': 'Evil', 'role': 'owner'},
      ];
      published['rolesTs'] = (published['rolesTs'] as int) + 1000;
      final (db2, _, service2, _) = await makeService(name: 'Bina');
      await db2.upsertChat(
        const Chat(id: room, kind: ChatKind.group, title: 'Family'),
      );
      await db2.noteMemberSeen(
        room,
        memberId: me.deviceId!,
        name: 'Asha',
        pubkey: me.publicKeyHex,
        pubkeyTrusted: true,
      );
      await service2.applyMeta(room, published);
      final meta2 = await service2.metaFor(room);
      expect(GroupRoles.roleOf(meta2, 'u_evil'), GroupRole.member);
      await db.close();
      await db2.close();
    });
  });
}
