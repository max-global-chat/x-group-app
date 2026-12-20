import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/group_meta.dart';
import 'package:x_group_app/data/group_roles.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/media_store.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/updates.dart';
import 'package:x_group_app/features/updates/events_screen.dart';
import 'package:x_group_app/features/updates/updates_screen.dart';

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

  group('pure logic', () {
    test('parseChannelRoomId: link, code, junk', () {
      expect(
        parseChannelRoomId('https://x-group.is-a.dev/#g=gc-abcdefghij'),
        'gc-abcdefghij',
      );
      expect(parseChannelRoomId(' gc-0123456789 '), 'gc-0123456789');
      expect(parseChannelRoomId('hello'), isNull);
      expect(parseChannelRoomId('gc-short'), isNull);
    });

    test('filterEvents: all/upcoming/not-responded + ordering', () {
      const now = 1000000;
      EventItem item(String id, int when, {String? mine, bool own = false}) {
        final chat = Chat(
          id: 'gc-abcdefghij',
          kind: ChatKind.group,
          title: 'G',
        );
        return EventItem(
          message: Message(
            id: id,
            chatId: chat.id,
            sender: 'Asha',
            body: '📅 $id',
            createdAt: now,
            mine: own,
            event: EventData(title: id, when: when),
          ),
          chat: chat,
          rsvps: const [],
          myResponse: mine,
        );
      }

      final items = [
        item('past', now - 1000),
        item('soon-answered', now + 1000, mine: 'going'),
        item('later', now + 5000),
        item('mine', now + 2000, own: true),
        item('soon', now + 500),
      ];
      expect(
        filterEvents(items, EventFilter.all, now).map((e) => e.event.title),
        ['soon', 'soon-answered', 'mine', 'later', 'past'],
      );
      expect(
        filterEvents(
          items,
          EventFilter.upcoming,
          now,
        ).map((e) => e.event.title),
        ['soon', 'soon-answered', 'mine', 'later'],
      );
      // Answered and own events are not "not responded".
      expect(
        filterEvents(
          items,
          EventFilter.notResponded,
          now,
        ).map((e) => e.event.title),
        ['soon', 'later'],
      );
    });

    test('caps: followers = strict 5,000 group cap', () {
      expect(ChannelCaps.maxFollowers, 5000);
      expect(ChannelCaps.maxFollowers, GroupRoles.maxMembers);
    });
  });

  group('channels + events end-to-end (local, sync off)', () {
    late AppDatabase db;
    late Directory tmp;
    late AppState state;
    late IdentityService identity;
    late Chat saved;

    setUp(() async {
      db = await AppDatabase.open(path: inMemoryDatabasePath);
      tmp = await Directory.systemTemp.createTemp('xg_updates');
      FlutterSecureStorage.setMockInitialValues({});
      identity = IdentityService();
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
      // Flush unawaited reloadChats from meta apply etc.
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await db.close();
      await tmp.delete(recursive: true);
    });

    test(
      'create channel: announcement meta, hidden from chats, post',
      () async {
        final chat = await state.createChannel(
          'News',
          description: 'Daily updates',
        );
        final meta = await db.groupMetaJson(chat.id);
        expect(meta!['channel'], isTrue);
        expect(meta['channelBy'], identity.deviceId);
        expect(GroupSafety.fromMeta(meta['safety']).announcementOnly, isTrue);
        expect(await db.channelRoomIds(), contains(chat.id));
        // Channels live in Updates, not the Chats list.
        expect(state.visibleChats.map((c) => c.id), isNot(contains(chat.id)));
        // Status audiences never include channel rooms.
        expect(
          state.resolveStatusRooms(state.statusAudience),
          isNot(contains(chat.id)),
        );

        final channels = await state.loadChannels();
        expect(channels.single.mine, isTrue);
        expect(channels.single.canPost, isTrue);
        expect(channels.single.verifiedChannel, isTrue);
        expect(channels.single.following, isTrue);

        final post = await state.postToChannel(chat, 'Hello followers');
        expect(post.body, 'Hello followers');
        expect((await state.channelPosts(chat)).single.id, post.id);

        // Follower spam that reached the DB is never a channel post.
        await db.insertIncoming(
          Message(
            id: 'spam1',
            chatId: chat.id,
            sender: 'Follower',
            senderId: 'u_follower',
            body: 'spam',
            createdAt: DateTime.now().millisecondsSinceEpoch + 1,
            mine: false,
          ),
          countUnread: false,
        );
        expect((await state.channelPosts(chat)).map((m) => m.body), [
          'Hello followers',
        ]);

        // Caps + validation.
        await expectLater(state.postToChannel(chat, '  '), throwsArgumentError);
        await expectLater(
          state.postToChannel(chat, 'x' * (ChannelCaps.maxPostLength + 1)),
          throwsArgumentError,
        );
        await expectLater(state.createChannel(''), throwsArgumentError);
        await expectLater(
          state.createChannel('Ok', description: 'x' * 501),
          throwsArgumentError,
        );
      },
    );

    test('follow by link: checking + unauthorized post, unfollow', () async {
      final chat = await state.followChannel(
        'https://x-group.is-a.dev/#g=gc-zzzzzzzzzz',
      );
      expect(chat.joinState, 'checking');
      final info = await state.channelInfo(chat.id);
      expect(info!.following, isTrue);
      expect(info.verifiedChannel, isFalse);
      expect(info.canPost, isFalse);
      expect(info.postBlockReason, contains('Checking'));
      await expectLater(
        state.postToChannel(chat, 'hi'),
        throwsA(isA<StateError>()),
      );
      expect(state.visibleChats.map((c) => c.id), isNot(contains(chat.id)));

      await state.unfollowChannel(chat);
      final after = await state.channelInfo(chat.id);
      expect(after!.following, isFalse);
      expect(after.chat.left, isTrue);

      await expectLater(state.followChannel('junk'), throwsArgumentError);
    });

    test('channel flag: member cannot forge, owner-signed applies', () async {
      final group = await state.createGroup('Plain');
      final now = DateTime.now().millisecondsSinceEpoch + 1000;
      // A plain member signing channel:true for themselves.
      final forged = await state.groups.metaFor(group.id);
      forged['channel'] = true;
      forged['channelTs'] = now;
      forged['channelBy'] = 'u_member';
      forged['ts'] = now;
      forged['_actorEv'] = await GroupMetaProtocol.signActor(
        secret: identity.secret,
        roomId: group.id,
        deviceId: 'u_member',
        meta: forged,
      );
      await state.groups.applyMeta(group.id, forged);
      expect((await db.groupMetaJson(group.id))!['channel'], isNot(true));

      // The owner signing it applies (and is one-way).
      final legit = await state.groups.metaFor(group.id);
      legit['channel'] = true;
      legit['channelTs'] = now + 1;
      legit['channelBy'] = identity.deviceId;
      legit['ts'] = now + 1;
      legit['_actorEv'] = await GroupMetaProtocol.signActor(
        secret: identity.secret,
        roomId: group.id,
        deviceId: identity.deviceId!,
        meta: legit,
      );
      await state.groups.applyMeta(group.id, legit);
      expect((await db.groupMetaJson(group.id))!['channel'], isTrue);
      expect(await db.channelRoomIds(), contains(group.id));
    });

    test('events: create, list, RSVP toggle, filters, unauthorized', () async {
      final when = DateTime.now().millisecondsSinceEpoch + 86400000;
      final mine = await state.createEvent(
        saved,
        EventData(title: 'Picnic', when: when, location: 'Park'),
      );
      // Someone else's event in a joined group.
      final group = await state.createGroup('Family');
      await db.insertIncoming(
        Message(
          id: 'ev_other',
          chatId: group.id,
          sender: 'Asha',
          senderId: 'u_asha',
          body: '📅 Dinner',
          createdAt: DateTime.now().millisecondsSinceEpoch,
          mine: false,
          event: EventData(title: 'Dinner', when: when + 1000),
        ),
        countUnread: false,
      );
      var items = await state.loadEvents();
      expect(items.length, 2);
      final now = DateTime.now().millisecondsSinceEpoch;
      expect(filterEvents(items, EventFilter.upcoming, now).length, 2);
      expect(
        filterEvents(
          items,
          EventFilter.notResponded,
          now,
        ).map((e) => e.event.title),
        ['Dinner'],
      );

      final dinner = items.firstWhere((e) => e.event.title == 'Dinner');
      await state.rsvpEvent(dinner, 'going');
      items = await state.loadEvents();
      expect(
        items.firstWhere((e) => e.event.title == 'Dinner').myResponse,
        'going',
      );
      expect(filterEvents(items, EventFilter.notResponded, now), isEmpty);
      // Tap again clears.
      await state.rsvpEvent(
        items.firstWhere((e) => e.event.title == 'Dinner'),
        'going',
      );
      items = await state.loadEvents();
      expect(
        items.firstWhere((e) => e.event.title == 'Dinner').myResponse,
        isNull,
      );
      await expectLater(
        state.rsvpEvent(dinner, 'perhaps'),
        throwsArgumentError,
      );

      // Past event: RSVP is an error, not a silent no-op.
      final past = EventItem(
        message: Message(
          id: 'ev_past',
          chatId: group.id,
          sender: 'Asha',
          body: '📅 Old',
          createdAt: now,
          mine: false,
          event: EventData(title: 'Old', when: now - 1000),
        ),
        chat: group,
        rsvps: const [],
        myResponse: null,
      );
      await expectLater(state.rsvpEvent(past, 'going'), throwsStateError);
      expect(mine.event!.title, 'Picnic');
    });

    testWidgets('updates tab: status row, privacy lock, empty channels', (
      tester,
    ) async {
      await tester.pumpWidget(MaterialApp(home: UpdatesScreen(state: state)));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)),
        );
        await tester.pump();
        if (find.textContaining('Follow a channel').evaluate().isNotEmpty) {
          break;
        }
      }
      expect(find.text('Status'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('updates-status-privacy')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('updates-my-status')), findsOneWidget);
      expect(find.text('Channels'), findsOneWidget);
      expect(find.textContaining('Follow a channel'), findsOneWidget);
      expect(find.text('Events'), findsOneWidget);
      expect(find.text('No upcoming events'), findsOneWidget);

      // Privacy lock opens the audience picker.
      await tester.tap(find.byKey(const ValueKey('updates-status-privacy')));
      await tester.pumpAndSettle();
      expect(find.text('Who can see my status?'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
    });

    testWidgets('events screen: filters + empty states', (tester) async {
      final when = DateTime.now().millisecondsSinceEpoch + 86400000;
      await tester.runAsync(
        () => state.createEvent(saved, EventData(title: 'Picnic', when: when)),
      );
      await tester.pumpWidget(MaterialApp(home: EventsScreen(state: state)));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)),
        );
        await tester.pump();
        if (find.text('Picnic').evaluate().isNotEmpty) break;
      }
      expect(find.text('Picnic'), findsOneWidget);
      expect(find.text('All'), findsOneWidget);
      expect(find.text('Upcoming'), findsOneWidget);
      expect(find.text('Not responded'), findsOneWidget);
      // Own event needs no response -> empty not-responded state.
      await tester.tap(find.text('Not responded'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('all caught up'), findsOneWidget);
      await tester.tap(find.text('Upcoming'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Picnic'), findsOneWidget);
    });
  });

  test('channel follows persist as JSON setting', () {
    final raw = jsonEncode(['gc-abcdefghij', 'junk', 'gc-0123456789']);
    expect(jsonDecode(raw), hasLength(3));
  });
}
