import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/crypto/signal_crypto.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/group_meta.dart';
import 'package:x_group_app/data/group_service.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';

class FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
  @override
  Future<void> cancelForChat(String chatId) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  const room = 'gc-abcdefghij';

  group('GroupCap policy (strict 5,000)', () {
    test('clamp, full, almost-full boundaries', () {
      expect(GroupCap.maxMembers, 5000);
      expect(GroupCap.clampCount(4999), 4999);
      expect(GroupCap.clampCount(5000), 5000);
      expect(GroupCap.clampCount(100000), 5000);
      expect(GroupCap.clampCount(-5), 0);
      expect(GroupCap.clampCount(null), 0);
      expect(GroupCap.isFull(4999), isFalse);
      expect(GroupCap.isFull(5000), isTrue);
      expect(GroupCap.isAlmostFull(4500), isTrue);
      expect(GroupCap.isAlmostFull(5000), isFalse);
    });

    test('new joins blocked at cap, existing members never', () {
      expect(GroupCap.canJoin(4999, alreadyMember: false), isTrue);
      expect(GroupCap.canJoin(5000, alreadyMember: false), isFalse);
      expect(GroupCap.canJoin(5000, alreadyMember: true), isTrue);
    });

    test('silent join >100, smart notify >500', () {
      expect(GroupCap.silentJoin(100), isFalse);
      expect(GroupCap.silentJoin(101), isTrue);
      expect(GroupCap.smartNotifyApplies(500), isFalse);
      expect(GroupCap.smartNotifyApplies(501), isTrue);
    });

    test('@all/@admin admin-gated above 32', () {
      expect(
        GroupCap.mentionBlocked(
          'hi @all',
          knownCount: 32,
          isAdmin: false,
        ),
        isFalse,
      );
      expect(
        GroupCap.mentionBlocked(
          'hi @all',
          knownCount: 33,
          isAdmin: false,
        ),
        isTrue,
      );
      expect(
        GroupCap.mentionBlocked(
          '@admin please',
          knownCount: 5000,
          isAdmin: false,
        ),
        isTrue,
      );
      expect(
        GroupCap.mentionBlocked(
          'hi @all',
          knownCount: 5000,
          isAdmin: true,
        ),
        isFalse,
      );
      expect(
        GroupCap.mentionBlocked(
          'mail me@all.example',
          knownCount: 5000,
          isAdmin: false,
        ),
        isFalse,
      );
    });

    test('mentionsMe for smart notifications', () {
      expect(
        GroupCap.mentionsMe('hi @asha', username: 'asha'),
        isTrue,
      );
      expect(
        GroupCap.mentionsMe('hi everyone', username: 'asha'),
        isFalse,
      );
      expect(
        GroupCap.mentionsMe('@all look', username: 'asha'),
        isFalse,
      );
      expect(
        GroupCap.mentionsMe(
          '@all look',
          username: 'asha',
          senderIsAdmin: true,
        ),
        isTrue,
      );
    });

    test('sender-key fanout is bounded', () {
      final members = List.generate(5000, (i) => 'pub$i');
      final targets = SignalCrypto.fanoutTargets(members);
      expect(targets.length, SignalCrypto.fanoutLimit);
      expect(targets.first, 'pub0'); // most-recent first
    });
  });

  group('cap enforcement in services', () {
    late AppDatabase db;
    late IdentityService identity;
    late GroupService groups;
    late AppState state;

    Future<void> seedMeta(int memberCount, {String joinState = 'checking'}) async {
      await db.upsertChat(
        Chat(
          id: room,
          kind: ChatKind.group,
          title: 'Big group',
          joinState: joinState,
        ),
      );
      await db.saveGroupMetaJson(room, {
        'v': 1,
        'name': 'Big group',
        'logo': '',
        'nameTs': 1,
        'logoTs': 1,
        'ts': 1,
        'admins': [
          {'id': 'u_admin', 'name': 'Admin'},
        ],
        'adminsTs': 1,
        'adminsBy': 'u_admin',
        'memberCount': memberCount,
        'memberCountTs': 1,
        'memberCountBy': 'u_admin',
        'safety': GroupSafety.empty().toJson(),
        'safetyTs': 1,
        'safetyBy': 'u_admin',
        'e2ee': false,
        'e2eeTs': 1,
      });
    }

    setUp(() async {
      db = await AppDatabase.open(path: inMemoryDatabasePath);
      FlutterSecureStorage.setMockInitialValues({});
      identity = IdentityService();
      await identity.ensureIdentity();
      final api = ApiClient(
        client: MockClient((_) async => http.Response('{}', 404)),
      );
      state = AppState(
        db: db,
        api: api,
        identity: identity,
        notifications: FakeNotifications(),
        enableSync: false,
      );
      await state.bootstrap();
      groups = state.groups;
    });
    tearDown(() => db.close());

    test('new joiner refused at exactly 5,000 (resolveJoinCheck)', () async {
      await seedMeta(5000);
      await state.resolveJoinCheck(room);
      expect((await db.chat(room))!.joinState, 'full');
    });

    test('new joiner admitted at 4,999', () async {
      await seedMeta(4999);
      await state.resolveJoinCheck(room);
      expect((await db.chat(room))!.joinState, 'joined');
    });

    test('existing member never locked out by full meta', () async {
      await seedMeta(5000, joinState: 'joined');
      await groups.applyMeta(room, {
        'v': 1,
        'name': 'Big group',
        'logo': '',
        'nameTs': 2,
        'logoTs': 2,
        'ts': 2,
        'memberCount': 5000,
        'memberCountTs': 2,
        'memberCountBy': 'u_admin',
      });
      expect((await db.chat(room))!.joinState, 'joined');
      final data = await groups.load(room);
      expect(data.memberCount, 5000);
      expect(data.isFull, isTrue);
    });

    test('memberCount over cap is clamped, not stored raw', () async {
      await seedMeta(100000, joinState: 'joined');
      final data = await groups.load(room);
      expect(data.memberCount, 5000);
    });

    test('@all blocked for non-admin in large group, plain text ok', () async {
      await seedMeta(600, joinState: 'joined');
      final chat = (await db.chat(room))!;
      await expectLater(
        state.sendText(chat, 'hello @all'),
        throwsStateError,
      );
      final ok = await state.sendText(chat, 'hello everyone');
      expect(ok.body, 'hello everyone');
    });

    test('lazy roster page: 50 at a time + search', () async {
      await seedMeta(5000, joinState: 'joined');
      for (var i = 0; i < 120; i++) {
        await db.noteMemberSeen(
          room,
          memberId: 'u_$i',
          name: i == 77 ? 'Zoya' : 'Member $i',
          username: 'member$i',
          atMs: 1000 + i,
        );
      }
      final page1 = await groups.membersPage(room);
      expect(page1.page.length, 50);
      expect(page1.page.first.id, 'u_119'); // most recent first
      final page3 = await groups.membersPage(room, offset: 100);
      expect(page3.page.length, 20);
      final found = await groups.membersPage(room, query: 'zoya');
      expect(found.page.single.id, 'u_77');
    });
  });
}
