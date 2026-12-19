import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/feature_gaps.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/translator.dart';

class _FakeNotifications extends NotificationService {
  final shown = <String>[];
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
  @override
  Future<void> cancelForChat(String chatId) async {}
  @override
  Future<void> showMessage({
    required String chatId,
    required String title,
    required String body,
    bool showPreview = true,
    int badgeCount = 0,
  }) async {
    shown.add('$title: $body');
  }
}

Future<AppState> _makeState(AppDatabase db) async {
  FlutterSecureStorage.setMockInitialValues({});
  final identity = IdentityService();
  await identity.ensureIdentity();
  final state = AppState(
    db: db,
    api: ApiClient(client: MockClient((_) async => http.Response('{}', 404))),
    identity: identity,
    notifications: _FakeNotifications(),
    enableSync: false,
  );
  await state.bootstrap();
  return state;
}

Chat _chat(
  String id, {
  ChatKind kind = ChatKind.group,
  int lastAt = 0,
  int unread = 0,
  bool favorite = false,
  int pinnedAt = 0,
  bool archived = false,
  String? folder,
}) => Chat(
  id: id,
  kind: kind,
  title: id,
  lastAt: lastAt,
  unread: unread,
  favorite: favorite,
  pinnedAt: pinnedAt,
  archived: archived,
  folder: folder,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('chat organization (pin/archive/folders/filters)', () {
    final chats = [
      _chat('g1', lastAt: 10),
      _chat('d1', kind: ChatKind.dm, lastAt: 20, unread: 2),
      _chat('g2', lastAt: 30, favorite: true, folder: 'Family'),
      _chat('old', lastAt: 40, archived: true),
      _chat('pin', kind: ChatKind.dm, lastAt: 5, pinnedAt: 100),
    ];

    test('archived hides from All, shows in Archived', () {
      expect(filterChats(chats).map((c) => c.id), isNot(contains('old')));
      expect(filterChats(chats, filter: ChatFilter.archived).map((c) => c.id), [
        'old',
      ]);
    });

    test('unread/groups/dms/favorites/folder filters', () {
      expect(filterChats(chats, filter: ChatFilter.unread).single.id, 'd1');
      expect(
        filterChats(chats, filter: ChatFilter.groups).map((c) => c.id),
        containsAll(['g1', 'g2']),
      );
      expect(
        filterChats(chats, filter: ChatFilter.dms).map((c) => c.id),
        containsAll(['d1', 'pin']),
      );
      expect(filterChats(chats, filter: ChatFilter.favorites).single.id, 'g2');
      expect(filterChats(chats, folder: 'Family').single.id, 'g2');
      expect(chatFolders(chats), ['Family']);
    });

    test('pinned sorts first regardless of activity', () {
      final sorted = [...chats]..sort(compareChatsForHome);
      expect(sorted.first.id, 'pin');
    });

    test('upsertChat never wipes pin/archive/folder', () async {
      final db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      await db.upsertChat(_chat('gc-aaaaaaaaaa'));
      await db.updateChatOrganization(
        'gc-aaaaaaaaaa',
        pinnedAt: 123,
        archived: true,
        folder: 'Work',
      );
      // Sync/group code rebuilds a bare Chat from meta:
      await db.upsertChat(_chat('gc-aaaaaaaaaa').copyWith(title: 'Renamed'));
      final row = await db.chat('gc-aaaaaaaaaa');
      expect(row!.title, 'Renamed');
      expect(row.pinnedAt, 123);
      expect(row.archived, isTrue);
      expect(row.folder, 'Work');
      await db.close();
    });
  });

  group('scheduled messages + reminders (on-device only)', () {
    test('validateSchedule bounds', () {
      const now = 1000000000000;
      expect(validateSchedule(now + 30 * 1000, now), isNotNull);
      expect(validateSchedule(now + 60 * 60 * 1000, now), isNull);
      expect(validateSchedule(now + 400 * 24 * 60 * 60 * 1000, now), isNotNull);
    });

    test('due scheduled sends via normal path, future stays queued', () async {
      final db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      final state = await _makeState(db);
      final saved = (await db.chat('saved'))!;
      final now = DateTime.now().millisecondsSinceEpoch;
      await state.scheduleMessage(saved, 'later note', now + 3600000);
      await db.insertScheduled(
        ScheduledMessage(
          id: 'sched-due',
          chatId: 'saved',
          body: 'due note',
          sendAt: now - 1000,
          createdAt: now,
        ),
      );
      await state.processDueFeatureGaps(nowMs: now);
      final bodies = (await db.messages('saved')).map((m) => m.body);
      expect(bodies, contains('due note'));
      expect(bodies, isNot(contains('later note')));
      expect(await state.scheduledFor('saved'), hasLength(1));
      // Second run must not double-send the claimed item.
      await state.processDueFeatureGaps(nowMs: now);
      expect(
        (await db.messages('saved')).where((m) => m.body == 'due note'),
        hasLength(1),
      );
      state.dispose();
      await db.close();
    });

    test('due reminder lands in Saved + local notification', () async {
      final db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      final state = await _makeState(db);
      final now = DateTime.now().millisecondsSinceEpoch;
      await db.insertReminder(
        MessageReminder(
          id: 'rem-1',
          chatId: 'saved',
          messageId: 'm1',
          snippet: 'pay the bill',
          remindAt: now - 1000,
          createdAt: now,
        ),
      );
      await state.processDueFeatureGaps(nowMs: now);
      expect(
        (await db.messages('saved')).map((m) => m.body),
        contains('⏰ Reminder: pay the bill'),
      );
      expect(await state.pendingReminders(), isEmpty);
      expect(
        (state.notifications as _FakeNotifications).shown,
        contains('Reminder: pay the bill'),
      );
      state.dispose();
      await db.close();
    });

    test('scheduleMessage rejects past/empty', () async {
      final db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      final state = await _makeState(db);
      final saved = (await db.chat('saved'))!;
      await expectLater(
        state.scheduleMessage(saved, 'x', 1000),
        throwsStateError,
      );
      await expectLater(
        state.scheduleMessage(
          saved,
          '  ',
          DateTime.now().millisecondsSinceEpoch + 3600000,
        ),
        throwsStateError,
      );
      state.dispose();
      await db.close();
    });
  });

  group('local message search', () {
    test('query + media/links/starred filters, locked excluded', () async {
      final db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      await db.upsertChat(_chat('gc-bbbbbbbbbb'));
      Future<void> add(Message m) => db.insertIncoming(m, countUnread: false);
      await add(
        const Message(
          id: 'm1',
          chatId: 'gc-bbbbbbbbbb',
          sender: 'Asha',
          body: 'meet at the park',
          createdAt: 1000,
          mine: false,
        ),
      );
      await add(
        const Message(
          id: 'm2',
          chatId: 'gc-bbbbbbbbbb',
          sender: 'Asha',
          body: 'see https://example.org/park',
          createdAt: 2000,
          mine: false,
          starred: true,
        ),
      );
      await add(
        const Message(
          id: 'm3',
          chatId: 'gc-bbbbbbbbbb',
          sender: 'Ravi',
          body: '',
          createdAt: 3000,
          mine: false,
          mediaName: 'park-photo.jpg',
          mediaType: 'image/jpeg',
        ),
      );
      await add(
        const Message(
          id: 'm4',
          chatId: 'gc-bbbbbbbbbb',
          sender: 'Ravi',
          body: 'park secret',
          createdAt: 4000,
          mine: false,
          locked: true,
        ),
      );
      final all = await db.searchMessages('park');
      expect(all.map((r) => r.$1.id), ['m3', 'm2', 'm1']);
      expect(all.first.$2, 'gc-bbbbbbbbbb'); // chat title joined
      expect(
        (await db.searchMessages(
          'park',
          kind: MessageSearchKind.links,
        )).single.$1.id,
        'm2',
      );
      expect(
        (await db.searchMessages(
          '',
          kind: MessageSearchKind.starred,
        )).single.$1.id,
        'm2',
      );
      expect(
        (await db.searchMessages(
          '',
          kind: MessageSearchKind.media,
        )).single.$1.id,
        'm3',
      );
      // LIKE wildcards in the query are literal, not patterns.
      expect(await db.searchMessages('%'), isEmpty);
      await db.close();
    });
  });

  group('forward', () {
    test('forwardable + fallback text rules', () {
      const text = Message(
        id: 'a',
        chatId: 'c',
        sender: 'A',
        body: 'hello',
        createdAt: 1,
      );
      const locked = Message(
        id: 'b',
        chatId: 'c',
        sender: 'A',
        body: 'x',
        createdAt: 1,
        locked: true,
      );
      const file = Message(
        id: 'd',
        chatId: 'c',
        sender: 'A',
        body: '',
        createdAt: 1,
        mediaName: 'report.pdf',
      );
      expect(isForwardable(text), isTrue);
      expect(isForwardable(locked), isFalse);
      expect(forwardFallbackText(file), contains('report.pdf'));
    });

    test('multi-message forward to multiple chats', () async {
      final db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      final state = await _makeState(db);
      await db.upsertChat(_chat('gc-cccccccccc'));
      await db.upsertChat(_chat('gc-dddddddddd'));
      await state.reloadChats();
      const msgs = [
        Message(
          id: 'f1',
          chatId: 'saved',
          sender: 'You',
          body: 'one',
          createdAt: 1000,
        ),
        Message(
          id: 'f2',
          chatId: 'saved',
          sender: 'You',
          body: 'two',
          createdAt: 2000,
        ),
      ];
      final targets = state.chats.where((c) => c.id.startsWith('gc-')).toList();
      final sent = await state.forwardMessages(msgs, targets);
      expect(sent, 4);
      for (final t in targets) {
        expect((await db.messages(t.id)).map((m) => m.body), ['one', 'two']);
        // Queued in the durable outbox for the encrypted send path.
        expect(
          (await db.pendingOutbox()).where((r) => r['chat_id'] == t.id),
          hasLength(2),
        );
      }
      state.dispose();
      await db.close();
    });
  });

  group('status 24h privacy', () {
    test('audience rooms: contacts/groups/all/only-me', () {
      final chats = [
        _chat('dm-1', kind: ChatKind.dm),
        _chat('gc-aaaaaaaaaa'),
        _chat('saved', kind: ChatKind.saved),
        _chat('gc-bbbbbbbbbb').copyWith(left: true),
      ];
      expect(
        statusAudienceRooms(chats, StatusAudience.contacts).map((c) => c.id),
        ['dm-1'],
      );
      expect(
        statusAudienceRooms(chats, StatusAudience.groups).map((c) => c.id),
        ['gc-aaaaaaaaaa'],
      );
      expect(statusAudienceRooms(chats, StatusAudience.all).map((c) => c.id), [
        'dm-1',
        'gc-aaaaaaaaaa',
      ]);
      expect(statusAudienceRooms(chats, StatusAudience.onlyMe), isEmpty);
    });

    test('wire validation rejects expired/over-24h/oversized', () {
      const now = 1000000000000;
      Map<String, dynamic> wire({
        int ts = now,
        int expiresAt = now + statusLifetimeMs,
        String text = 'hello',
      }) => {
        'id': 'status-1',
        'byId': 'dev-1',
        'byName': 'Asha',
        'text': text,
        'ts': ts,
        'expiresAt': expiresAt,
        'audience': 'contacts',
      };
      expect(StatusPost.fromWire(wire(), nowMs: now), isNotNull);
      expect(StatusPost.fromWire(wire(expiresAt: now - 1), nowMs: now), isNull);
      expect(
        StatusPost.fromWire(
          wire(expiresAt: now + 2 * statusLifetimeMs),
          nowMs: now,
        ),
        isNull,
      );
      expect(StatusPost.fromWire(wire(text: 'x' * 701), nowMs: now), isNull);
    });

    test('expired statuses swept on read; only-me posts locally', () async {
      final db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      final state = await _makeState(db);
      final post = await state.postStatus(
        'my day',
        audience: StatusAudience.onlyMe,
      );
      expect(post.expiresAt - post.createdAt, statusLifetimeMs);
      expect(await state.statuses(), hasLength(1));
      await db.upsertStatus(
        StatusPost(
          id: 'status-old',
          authorId: 'dev-2',
          authorName: 'Ravi',
          text: 'old',
          createdAt: 1000,
          expiresAt: 2000,
        ),
      );
      final live = await state.statuses();
      expect(live.map((p) => p.id), [post.id]);
      state.dispose();
      await db.close();
    });
  });

  group('on-device translation', () {
    test('english to hindi phrase + words', () {
      final r = OnDeviceTranslator.translate('Good morning friend');
      expect(r.fromHindi, isFalse);
      expect(r.text, contains('सुप्रभात'));
      expect(r.text, contains('दोस्त'));
      expect(r.coverage, 1);
    });
    test('hindi to english', () {
      final r = OnDeviceTranslator.translate('नमस्ते दोस्त');
      expect(r.fromHindi, isTrue);
      expect(r.text, 'hello friend');
    });
    test('unknown words pass through, coverage honest', () {
      final r = OnDeviceTranslator.translate('hello zxqwv');
      expect(r.text, contains('zxqwv'));
      expect(r.coverage, lessThan(1));
    });
  });

  group('ghost mode + quiz + strict cap', () {
    test('ghost hides typing/online reciprocally and persists', () async {
      final db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      final state = await _makeState(db);
      await state.setGhostMode(true);
      expect(state.ghostMode, isTrue);
      expect(state.hideOnline, isTrue);
      expect(state.typingNames('gc-aaaaaaaaaa'), isEmpty);
      expect(state.onlineCount('gc-aaaaaaaaaa'), 0);
      expect(await db.setting('ghost_mode'), '1');
      state.dispose();
      await db.close();
    });

    test('quiz poll wire: single-answer, correct index validated', () {
      final quiz = PollData.fromWire({
        'question': 'Capital of India?',
        'options': ['Delhi', 'Mumbai'],
        'allowMultiple': true,
        'quizCorrect': 0,
        'quizExplanation': 'New Delhi is the capital.',
      })!;
      expect(quiz.isQuiz, isTrue);
      expect(quiz.allowMultiple, isFalse);
      expect(quiz.toJson()['quizCorrect'], 0);
      final bogus = PollData.fromWire({
        'question': 'Q?',
        'options': ['A', 'B'],
        'quizCorrect': 9,
      })!;
      expect(bogus.isQuiz, isFalse);
    });

    test('strict 5000 cap rules', () {
      expect(GroupCap.isFull(4999), isFalse);
      expect(GroupCap.isFull(5000), isTrue);
      expect(GroupCap.canJoin(5000, alreadyMember: false), isFalse);
      expect(GroupCap.canJoin(5000, alreadyMember: true), isTrue);
      expect(GroupCap.canJoin(4999, alreadyMember: false), isTrue);
    });

    test('joinGroup refuses a known-full group', () async {
      final db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      final state = await _makeState(db);
      await db.saveGroupMetaJson('gc-zzzzzzzzzz', {'memberCount': 5000});
      await expectLater(state.joinGroup('gc-zzzzzzzzzz'), throwsStateError);
      state.dispose();
      await db.close();
    });
  });
}
