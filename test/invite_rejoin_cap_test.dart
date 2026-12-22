import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/group_meta.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/features/group/group_info_screen.dart';

class _FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
  @override
  Future<void> cancelForChat(String chatId) async {}
}

const _room = 'gc-abc123xyz9';
const _peerPub =
    'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';

ApiClient _api(Future<http.Response> Function(http.Request)? handler) =>
    ApiClient(
      client: MockClient(handler ?? (_) async => http.Response('{}', 404)),
    );

Future<(AppDatabase, AppState, IdentityService)> _makeState([
  ApiClient? api,
]) async {
  FlutterSecureStorage.setMockInitialValues({});
  final db = await AppDatabase.open(
    path: inMemoryDatabasePath,
    singleInstance: false,
  );
  final identity = IdentityService();
  await identity.ensureIdentity();
  final state = AppState(
    db: db,
    api: api ?? _api(null),
    identity: identity,
    notifications: _FakeNotifications(),
    enableSync: false,
  );
  await state.bootstrap();
  return (db, state, identity);
}

Map<String, dynamic> _meta({
  int memberCount = 3,
  Map<String, dynamic>? safety,
}) => {
  'v': 1,
  'name': 'Cricket',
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
  'safety': safety ?? GroupSafety.empty().toJson(),
  'safetyTs': 1,
  'safetyBy': 'u_admin',
  'e2ee': true,
  'e2eeTs': 1,
};

Map<String, dynamic> _safety({
  bool approveJoin = false,
  List<List<dynamic>> approved = const [],
  List<List<dynamic>> declined = const [],
  List<List<dynamic>> removed = const [],
  List<List<dynamic>> banned = const [],
}) {
  final s = GroupSafety.empty();
  s.raw['approveJoin'] = approveJoin;
  s.raw['approveSince'] = approveJoin ? 1000 : 0;
  s.raw['approved'] = approved;
  s.raw['declined'] = declined;
  s.raw['removed'] = removed;
  s.raw['banned'] = banned;
  return s.toJson();
}

Future<void> _seed(
  AppDatabase db, {
  required String joinState,
  required Map<String, dynamic> meta,
  int createdAt = 2000,
  bool left = false,
}) async {
  await db.upsertChat(
    Chat(
      id: _room,
      kind: ChatKind.group,
      title: 'Cricket',
      joinState: joinState,
      createdAt: createdAt,
      left: left,
    ),
  );
  await db.saveGroupMetaJson(_room, meta);
}

Future<void> _close(AppState state, AppDatabase db) async {
  // Join any onChanged-triggered reload before closing the DB
  // under it (unhandled database_closed otherwise).
  await state.reloadChats();
  state.dispose();
  await db.close();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('5000 cap: approval is not an exemption', () {
    test('approved newcomer stops at full on applyMeta', () async {
      final (db, state, identity) = await _makeState();
      await _seed(
        db,
        joinState: 'checking',
        meta: _meta(
          memberCount: 5000,
          safety: _safety(
            approveJoin: true,
            approved: [
              [identity.deviceId, 1500],
            ],
          ),
        ),
      );
      await state.groups.applyMeta(_room, _meta(memberCount: 5000));
      expect((await db.chat(_room))!.joinState, 'full');
      await _close(state, db);
    });

    test('open-group newcomer stops at full on applyMeta', () async {
      final (db, state, _) = await _makeState();
      await _seed(db, joinState: 'checking', meta: _meta(memberCount: 5000));
      await state.groups.applyMeta(_room, _meta(memberCount: 5000));
      expect((await db.chat(_room))!.joinState, 'full');
      await _close(state, db);
    });

    test(
      'waiting newcomer in a full group resolves full, not waiting',
      () async {
        final (db, state, _) = await _makeState();
        await _seed(
          db,
          joinState: 'checking',
          meta: _meta(memberCount: 5000, safety: _safety(approveJoin: true)),
        );
        expect(await state.resolveJoinCheck(_room), 'full');
        state.dispose();
        await db.close();
      },
    );

    test('existing member never locked out by full meta', () async {
      final (db, state, identity) = await _makeState();
      await _seed(
        db,
        joinState: 'joined',
        meta: _meta(
          memberCount: 5000,
          safety: _safety(
            approveJoin: true,
            approved: [
              [identity.deviceId, 1500],
            ],
          ),
        ),
      );
      await state.groups.applyMeta(_room, _meta(memberCount: 5000));
      expect((await db.chat(_room))!.joinState, 'joined');
      await _close(state, db);
    });
  });

  group('rejoin stuck full/declined', () {
    test('full rejoin re-checks and joins when a seat opened', () async {
      final (db, state, _) = await _makeState();
      await _seed(db, joinState: 'full', meta: _meta(memberCount: 4999));
      final chat = await state.joinGroup(_room);
      expect(chat.joinState, 'checking');
      expect(await state.resolveJoinCheck(_room), 'joined');
      await _close(state, db);
    });

    test(
      'full rejoin re-checks instead of throwing on stale full meta',
      () async {
        final (db, state, _) = await _makeState();
        await _seed(db, joinState: 'full', meta: _meta(memberCount: 5000));
        final chat = await state.joinGroup(_room);
        expect(chat.joinState, 'checking');
        expect(await state.resolveJoinCheck(_room), 'full');
        state.dispose();
        await db.close();
      },
    );

    test('declined re-request after the retry window waits again', () async {
      final (db, state, identity) = await _makeState();
      final declinedAt =
          DateTime.now().millisecondsSinceEpoch -
          GroupSafety.declinedRetryAfterMs -
          60000;
      await _seed(
        db,
        joinState: 'declined',
        createdAt: declinedAt - 60000,
        meta: _meta(
          safety: _safety(
            approveJoin: true,
            declined: [
              [identity.deviceId, declinedAt],
            ],
          ),
        ),
      );
      final chat = await state.joinGroup(_room);
      expect(chat.joinState, 'checking');
      expect(chat.createdAt, greaterThan(declinedAt));
      expect(await state.resolveJoinCheck(_room), 'waiting');
      await _close(state, db);
    });

    test(
      'declined re-request inside the retry window stays declined',
      () async {
        final (db, state, identity) = await _makeState();
        final declinedAt = DateTime.now().millisecondsSinceEpoch - 60000;
        await _seed(
          db,
          joinState: 'declined',
          createdAt: declinedAt - 60000,
          meta: _meta(
            safety: _safety(
              approveJoin: true,
              declined: [
                [identity.deviceId, declinedAt],
              ],
            ),
          ),
        );
        await state.joinGroup(_room);
        expect(await state.resolveJoinCheck(_room), 'declined');
        state.dispose();
        await db.close();
      },
    );

    test('stateFor decline: fresh attempt after window is waiting', () {
      const t = 100000000;
      final safety = GroupSafety.fromMeta(
        _safety(
          approveJoin: true,
          declined: [
            ['u_a', t],
          ],
        ),
      );
      expect(safety.stateFor('u_a'), 'declined');
      expect(safety.stateFor('u_a', joinedAfterMs: t + 3600000), 'declined');
      expect(
        safety.stateFor(
          'u_a',
          joinedAfterMs: t + GroupSafety.declinedRetryAfterMs + 1,
        ),
        'waiting',
      );
    });

    test('removed rejoin joins and can send again', () async {
      final (db, state, identity) = await _makeState();
      final removedAt = DateTime.now().millisecondsSinceEpoch - 60000;
      await _seed(
        db,
        joinState: 'removed',
        createdAt: removedAt - 60000,
        meta: _meta(
          safety: _safety(
            removed: [
              [identity.deviceId, removedAt],
            ],
          ),
        ),
      );
      await state.joinGroup(_room);
      expect(await state.resolveJoinCheck(_room), 'joined');
      final chat = (await db.chat(_room))!;
      final sent = await state.sendText(chat, 'back again');
      expect(sent.body, 'back again');
      await _close(state, db);
    });

    test('legacy approved joinState re-checks to joined', () async {
      final (db, state, identity) = await _makeState();
      await _seed(
        db,
        joinState: 'approved',
        meta: _meta(
          safety: _safety(
            approveJoin: true,
            approved: [
              [identity.deviceId, 1500],
            ],
          ),
        ),
      );
      await state.joinGroup(_room);
      expect(await state.resolveJoinCheck(_room), 'joined');
      await _close(state, db);
    });

    test('banned rejoin still refused while the ban stands', () async {
      final (db, state, identity) = await _makeState();
      await _seed(
        db,
        joinState: 'banned',
        meta: _meta(
          safety: _safety(
            banned: [
              [identity.deviceId, 1500],
            ],
          ),
        ),
      );
      await expectLater(state.joinGroup(_room), throwsStateError);
      await _close(state, db);
    });
  });

  group('invitePersonToGroup full/left guard', () {
    const person = Person(pubkey: _peerPub, name: 'Zoya', username: 'zoya');

    test('full group: no invite DM is sent', () async {
      final (db, state, _) = await _makeState();
      await _seed(db, joinState: 'joined', meta: _meta(memberCount: 5000));
      final group = (await db.chat(_room))!;
      await expectLater(
        state.invitePersonToGroup(group, person),
        throwsStateError,
      );
      expect((await db.chats()).where((c) => c.kind == ChatKind.dm), isEmpty);
      await _close(state, db);
    });

    test('left group: no invite DM, even from a stale snapshot', () async {
      final (db, state, _) = await _makeState();
      await _seed(db, joinState: 'joined', meta: _meta(), left: true);
      // Caller still holds the pre-leave snapshot.
      const stale = Chat(
        id: _room,
        kind: ChatKind.group,
        title: 'Cricket',
        joinState: 'joined',
      );
      await expectLater(
        state.invitePersonToGroup(stale, person),
        throwsStateError,
      );
      expect((await db.chats()).where((c) => c.kind == ChatKind.dm), isEmpty);
      await _close(state, db);
    });

    test('joined, not full: invite DM carries the link', () async {
      final (db, state, _) = await _makeState();
      await _seed(db, joinState: 'joined', meta: _meta());
      final group = (await db.chat(_room))!;
      final dm = await state.invitePersonToGroup(group, person);
      final messages = await db.messages(dm.id);
      expect(messages.single.body, contains(_room));
      await _close(state, db);
    });
  });

  group('invite sheet search rules', () {
    test('2 characters is not a search; 3 after @ is', () {
      expect(inviteSearchReady(''), isFalse);
      expect(inviteSearchReady('zo'), isFalse);
      expect(inviteSearchReady('@zo'), isFalse);
      expect(inviteSearchReady('zoy'), isTrue);
      expect(inviteSearchReady('@zoy'), isTrue);
      expect(inviteSearchReady('  zoy '), isTrue);
    });

    test('candidates exclude self and existing members', () {
      final me = Person(pubkey: 'a' * 64, username: 'asha', code: 'AAAA');
      final memberByPub = Person(pubkey: 'b' * 64, username: 'bala');
      final memberByName = Person(pubkey: 'd' * 64, username: 'BALA');
      final memberByCode = Person(pubkey: 'e' * 64, code: 'wxyz');
      const zoya = Person(pubkey: _peerPub, username: 'zoya');
      final out = inviteCandidates(
        [me, memberByPub, memberByName, memberByCode, zoya],
        members: [
          GroupMember(
            id: 'u_bala',
            name: 'Bala',
            username: 'bala',
            code: 'WXYZ',
            pubkey: 'b' * 64,
          ),
        ],
        myPubkey: 'a' * 64,
        myUsername: 'asha',
        myCode: 'AAAA',
      );
      expect(out, [zoya]);
    });
  });

  testWidgets('invite sheet: 2-char hint, filters self/members, '
      'dismiss with pending debounce does not crash', (tester) async {
    late AppDatabase db;
    late AppState state;
    late Chat group;
    late IdentityService identity;
    await tester.runAsync(() async {
      FlutterSecureStorage.setMockInitialValues({});
      db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      identity = IdentityService();
      await identity.ensureIdentity();
      state = AppState(
        db: db,
        api: _api((request) async {
          if (request.url.path.endsWith('/people/search')) {
            return http.Response(
              jsonEncode({
                'ok': true,
                'people': [
                  {
                    'pubkey': identity.publicKeyHex,
                    'name': 'Asha',
                    'username': 'asha',
                  },
                  {
                    'pubkey': 'b' * 64,
                    'name': 'Bala',
                    'username': 'bala',
                    'code': 'WXYZ',
                  },
                  {
                    'pubkey': _peerPub,
                    'name': 'Zoya',
                    'username': 'zoya',
                    'code': 'ZOYA',
                  },
                ],
              }),
              200,
            );
          }
          return http.Response('{}', 404);
        }),
        identity: identity,
        notifications: _FakeNotifications(),
        enableSync: false,
      );
      await state.bootstrap();
      await state.setDisplayName('Asha');
      group = await state.createGroup('Family');
      await db.noteMemberSeen(
        group.id,
        memberId: 'u_bala',
        name: 'Bala',
        username: 'bala',
        code: 'WXYZ',
        pubkey: 'b' * 64,
        pubkeyTrusted: true,
      );
    });
    await tester.pumpWidget(
      MaterialApp(
        home: GroupInfoScreen(state: state, chat: group),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 400)),
    );
    await tester.pump();
    await tester.scrollUntilVisible(
      find.text('Add members'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Add members'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Invite a person'));
    await tester.pumpAndSettle();
    expect(find.text('Invite a person'), findsOneWidget);

    await tester.enterText(find.byType(TextField).last, 'zo');
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Type at least 3 characters to search.'), findsOneWidget);
    expect(find.textContaining('No one found'), findsNothing);

    await tester.enterText(find.byType(TextField).last, 'zoya');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    // Scope to the sheet: the member list behind it also
    // shows Bala (and me as You/Owner).
    Finder inSheet(String text) => find.descendant(
      of: find.byType(BottomSheet),
      matching: find.text(text),
    );
    expect(inSheet('Zoya'), findsOneWidget);
    expect(inSheet('Bala'), findsNothing);
    expect(inSheet('Asha'), findsNothing);

    // Dismiss while a debounce is pending: the timer must be
    // cancelled on dispose, not fire setState afterwards.
    await tester.enterText(find.byType(TextField).last, 'abc');
    await tester.tapAt(const Offset(400, 40));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Invite a person'), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      await _close(state, db);
    });
  });

  group('cold start ready flip', () {
    Future<(AppDatabase, AppState)> coldState(
      WidgetTester tester, {
      required ApiClient api,
      String? initialLink,
      Future<void> Function(AppDatabase, AppState)? seed,
    }) async {
      late AppDatabase db;
      late AppState state;
      const channel = MethodChannel('dev.xgroup.app/deep_link');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (call) async => call.method == 'getInitialLink' ? initialLink : null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      await tester.runAsync(() async {
        FlutterSecureStorage.setMockInitialValues({});
        db = await AppDatabase.open(
          path: inMemoryDatabasePath,
          singleInstance: false,
        );
        final identity = IdentityService();
        await identity.ensureIdentity();
        state = AppState(
          db: db,
          api: api,
          identity: identity,
          notifications: _FakeNotifications(),
          enableSync: false,
        );
        await state.bootstrap();
        await db.setSetting('permissions_flow_v2_done', '1');
        state.identitySetupDone = true;
        state.discoverabilityDisclaimerAcked = true;
        await seed?.call(db, state);
        // Bootstrap still running when the root first builds:
        // the init future queues the link / restore check with
        // the gates shut, then ready flips afterwards.
        state.ready = false;
      });
      return (db, state);
    }

    // DB/isolate futures created in the fake-async zone need
    // real time and fake-zone pumps interleaved to settle.
    Future<void> pumpReal(WidgetTester tester, [int times = 12]) async {
      for (var i = 0; i < times; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 60)),
        );
        await tester.pump(const Duration(milliseconds: 60));
      }
    }

    Future<void> flipReady(WidgetTester tester, AppState state) async {
      await tester.runAsync(() async {
        state.ready = true;
        await state.reloadChats();
      });
      await pumpReal(tester);
    }

    testWidgets('cold invite link opens after ready flips', (tester) async {
      final (db, state) = await coldState(
        tester,
        api: _api((request) async {
          if (request.url.path.endsWith('/groups/meta')) {
            return http.Response(
              jsonEncode({
                'ok': true,
                'name': 'Cricket',
                'logo': '',
                'memberCount': 3,
              }),
              200,
            );
          }
          return http.Response('{}', 404);
        }),
        initialLink: 'https://x-group.is-a.dev/#g=$_room',
      );
      await tester.pumpWidget(XGroupApp(state: state));
      await pumpReal(tester);
      expect(find.text('Join Now'), findsNothing);

      await flipReady(tester, state);
      expect(find.text('Cricket'), findsWidgets);
      expect(find.text('Join Now'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        state.dispose();
        await db.close();
      });
    });

    testWidgets('last chat restores after ready flips', (tester) async {
      final (db, state) = await coldState(
        tester,
        api: _api(null),
        seed: (db, state) async {
          await db.upsertChat(
            const Chat(
              id: _room,
              kind: ChatKind.group,
              title: 'RestoreMe',
              joinState: 'joined',
            ),
          );
          state.lastChatId = _room;
        },
      );
      await tester.pumpWidget(XGroupApp(state: state));
      await pumpReal(tester);
      expect(find.text('RestoreMe'), findsNothing);

      await flipReady(tester, state);
      expect(find.text('RestoreMe'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        state.dispose();
        await db.close();
      });
    });
  });
}
