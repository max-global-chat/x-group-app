import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' as sqflite;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/group_meta.dart';
import 'package:x_group_app/data/group_service.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/scale_policy.dart';

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('GroupScale policy', () {
    test('cap is 100,000, almost-full at 90,000, counts clamp', () {
      expect(GroupScale.maxMembers, 100000);
      expect(GroupScale.isFull(99999), isFalse);
      expect(GroupScale.isFull(100000), isTrue);
      expect(GroupScale.isAlmostFull(90000), isTrue);
      expect(GroupScale.isAlmostFull(100000), isFalse);
      expect(GroupScale.clampMemberCount(250000), 100000);
      expect(GroupScale.clampMemberCount(-5), 0);
      expect(GroupScale.clampMemberCount(null), 0);
    });

    test('presence interval and rotation coalesce grow with size', () {
      expect(GroupScale.presenceIntervalMs(10), 60000);
      expect(GroupScale.presenceIntervalMs(100000), 30 * 60 * 1000);
      expect(GroupScale.joinRotateCoalesceMs(10), 5000);
      expect(GroupScale.joinRotateCoalesceMs(100000), 60 * 60 * 1000);
      // Monotonic: bigger group never means more frequent storms.
      var lastPresence = 0;
      var lastRotate = 0;
      for (final n in [0, 100, 1000, 5000, 20000, 100000]) {
        expect(
          GroupScale.presenceIntervalMs(n),
          greaterThanOrEqualTo(lastPresence),
        );
        expect(
          GroupScale.joinRotateCoalesceMs(n),
          greaterThanOrEqualTo(lastRotate),
        );
        lastPresence = GroupScale.presenceIntervalMs(n);
        lastRotate = GroupScale.joinRotateCoalesceMs(n);
      }
    });

    test('presence jitter is deterministic and spreads devices', () {
      const interval = 30 * 60 * 1000;
      final a = GroupScale.presenceJitterMs('gc-abcdefghij', 'u_1', interval);
      expect(GroupScale.presenceJitterMs('gc-abcdefghij', 'u_1', interval), a);
      final offsets = {
        for (var i = 0; i < 1000; i++)
          GroupScale.presenceJitterMs('gc-abcdefghij', 'u_$i', interval),
      };
      // 1000 devices land in many distinct slots, not one thundering herd.
      expect(offsets.length, greaterThan(900));
      expect(offsets.every((o) => o >= 0 && o < interval), isTrue);
    });

    test('rotation cost: lazy first batch is bounded at 100k', () {
      final cost = GroupScale.rotationCost(100000, activeMembers: 40000);
      expect(cost.eager, 100000);
      expect(cost.lazyFirstBatch, GroupScale.keyDistBatchSize);
      expect(GroupScale.rotationCost(50, activeMembers: 50).lazyFirstBatch, 50);
    });

    test('presence sampler drops excess, flags approximate counts', () {
      final sampler = PresenceSampler(perSecond: 20);
      var allowed = 0;
      for (var i = 0; i < 5000; i++) {
        if (sampler.allow(100000)) allowed++;
      }
      expect(allowed, 20);
      expect(sampler.sampledRecently(100000), isTrue);
      expect(sampler.sampledRecently(100000 + 31000), isFalse);
      // Next second gets a fresh budget.
      expect(sampler.allow(101000), isTrue);
    });

    test('keyreq answer rate limiter is a sliding window', () {
      final limiter = RateLimiter(maxEvents: 3, windowMs: 60000);
      expect(limiter.tryAcquire(0), isTrue);
      expect(limiter.tryAcquire(1000), isTrue);
      expect(limiter.tryAcquire(2000), isTrue);
      expect(limiter.tryAcquire(3000), isFalse);
      expect(limiter.tryAcquire(61000), isTrue);
    });
  });

  group('approval epoch grandfathering', () {
    test('pre-epoch members approved without enumeration; decline wins', () {
      final safety = GroupSafety.fromMeta({
        ...GroupSafety.empty().toJson(),
        'approveJoin': true,
        'approveSince': 100000,
        'approved': [
          ['u_new_approved', 200000],
        ],
        'declined': [
          ['u_old_declined', 200000],
        ],
      });
      expect(safety.stateFor('u_old', memberSinceMs: 50000), 'approved');
      expect(safety.stateFor('u_new', memberSinceMs: 150000), 'waiting');
      expect(safety.stateFor('u_unknown'), 'waiting');
      expect(safety.stateFor('u_new_approved'), 'approved');
      expect(
        safety.stateFor('u_old_declined', memberSinceMs: 50000),
        'declined',
      );
    });

    test('explicit decision lists stay meta-sized at any group size', () {
      final safety = GroupSafety.empty();
      for (var i = 0; i < 5000; i++) {
        safety.decide('u_$i', approve: true, nowMs: 1000 + i);
      }
      expect(safety.approved.length, GroupScale.maxExplicitDecisions);
      // Newest decisions are the ones kept.
      expect(safety.stateFor('u_4999'), 'approved');
    });
  });

  test('simulated 100k roster: paginated, searchable, fast', () async {
    final db = await AppDatabase.open(
      path: sqflite.inMemoryDatabasePath,
      singleInstance: false,
    );
    const room = 'gc-abcdefghij';
    await db.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Mega'),
    );
    // Bulk-insert a simulated 100,000-member roster directly
    // (noteMemberSeen per row would test the fixture, not the
    // pagination). Names zero-padded so name order is stable.
    final insertWatch = Stopwatch()..start();
    final batch = db.raw.batch();
    for (var i = 0; i < 100000; i++) {
      final n = i.toString().padLeft(6, '0');
      batch.insert('members_seen', {
        'chat_id': room,
        'member_id': 'u_$n',
        'name': 'Member $n',
        'username': 'member$n',
        'code': 'C${(i % 10000).toString().padLeft(4, '0')}',
        'country': 'IN',
        'pubkey': i.toRadixString(16).padLeft(64, '0'),
        'last_seen': 1700000000000 + i,
        'first_seen': 1600000000000 + i,
      });
    }
    await batch.commit(noResult: true);
    insertWatch.stop();

    expect(await db.membersSeenCount(room), 100000);

    final pageWatch = Stopwatch()..start();
    final first = await db.membersSeenPage(room, limit: 60);
    final middle = await db.membersSeenPage(room, limit: 60, offset: 50000);
    final last = await db.membersSeenPage(room, limit: 60, offset: 99940);
    pageWatch.stop();
    expect(first.length, 60);
    expect(first.first['name'], 'Member 000000');
    expect(middle.first['name'], 'Member 050000');
    expect(last.length, 60);
    expect(last.last['name'], 'Member 099999');
    // Indexed pages: three page fetches over 100k rows must be
    // nowhere near a full scan on any sane device/CI.
    expect(pageWatch.elapsedMilliseconds, lessThan(5000));

    // Search by name fragment, @username and code — indexed
    // local search, one page back, exact totals.
    final byName = await db.membersSeenPage(room, query: 'member 09999');
    expect(byName.length, 10);
    expect(await db.membersSeenCount(room, query: 'member099999'), 1);
    final byCode = await db.membersSeenPage(room, query: 'c9999');
    expect(byCode, isNotEmpty);
    // LIKE wildcards in the query are literal, not patterns.
    expect(await db.membersSeenCount(room, query: '%'), 0);
    expect(await db.membersSeenCount(room, query: 'member_000001'), 0);

    // Single-row lookups stay single-row.
    final bound = await db.memberIdForPubkey(
      room,
      (99999).toRadixString(16).padLeft(64, '0'),
    );
    expect(bound, 'u_099999');

    // Service page: me pinned first, total honest, hasMore true,
    // and only one page materialised.
    FlutterSecureStorage.setMockInitialValues({});
    final identity = IdentityService();
    await identity.ensureIdentity();
    final service = GroupService(
      db: db,
      api: ApiClient(),
      identity: identity,
      profile: () => const Profile(displayName: 'Asha', username: 'asha'),
      mqtt: () => null,
    );
    final page = await service.membersPage(room);
    expect(page.members.first.isMe, isTrue);
    expect(page.members.length, 61); // me + one 60-row page
    expect(page.total, 100001);
    expect(page.hasMore, isTrue);
    expect(await service.knownMemberCount(room), 100001);
    expect(await service.isFull(room), isTrue);

    // ignore: avoid_print
    print(
      '100k roster fixture insert ${insertWatch.elapsedMilliseconds}ms, '
      '3 pages ${pageWatch.elapsedMilliseconds}ms',
    );
    await db.close();
  });

  test('message history pages latest-first, then backwards', () async {
    final db = await AppDatabase.open(
      path: sqflite.inMemoryDatabasePath,
      singleInstance: false,
    );
    const room = 'gc-abcdefghij';
    await db.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Busy'),
    );
    for (var i = 0; i < 250; i++) {
      await db.insertIncoming(
        Message(
          id: 'm$i',
          chatId: room,
          sender: 'Bala',
          senderId: 'u_bala',
          body: 'msg $i',
          createdAt: 1700000000000 + i * 1000,
          mine: false,
          status: MessageStatus.sent,
        ),
        countUnread: false,
      );
    }
    final latest = await db.messages(room, limit: 100);
    expect(latest.length, 100);
    expect(latest.first.body, 'msg 150');
    expect(latest.last.body, 'msg 249');
    final older = await db.messages(
      room,
      limit: 100,
      beforeMs: latest.first.createdAt,
    );
    expect(older.first.body, 'msg 50');
    expect(older.last.body, 'msg 149');
    await db.close();
  });
}
