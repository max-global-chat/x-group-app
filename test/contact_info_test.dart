import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/features/chat/chat_screen.dart';
import 'package:x_group_app/features/chat/contact_info_screen.dart';
import 'package:x_group_app/features/group/group_info_screen.dart';

class _FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
  @override
  Future<void> cancelForChat(String chatId) async {}
}

const _peerPub =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

Future<(AppDatabase, AppState)> _state(WidgetTester tester) async {
  late AppDatabase db;
  late AppState state;
  await tester.runAsync(() async {
    db = await AppDatabase.open(
      path: inMemoryDatabasePath,
      singleInstance: false,
    );
    FlutterSecureStorage.setMockInitialValues({});
    final identity = IdentityService();
    await identity.ensureIdentity();
    state = AppState(
      db: db,
      api: ApiClient(
        client: MockClient(
          (request) async => http.Response(jsonEncode({'ok': true}), 200),
        ),
      ),
      identity: identity,
      notifications: _FakeNotifications(),
      enableSync: false,
    );
    await state.bootstrap();
    await state.setDisplayName('Asha');
  });
  return (db, state);
}

Future<void> _settle(WidgetTester tester) async {
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 500)),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> _scrollTo(
  WidgetTester tester,
  String text, {
  bool up = false,
}) async {
  for (var i = 0; i < 30 && find.text(text).evaluate().isEmpty; i++) {
    await tester.drag(
      find.byType(CustomScrollView),
      Offset(0, up ? 350 : -350),
    );
    await tester.pump(const Duration(milliseconds: 120));
  }
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  testWidgets('DM contact info is full-screen with real controls', (
    tester,
  ) async {
    final (db, state) = await _state(tester);
    late Chat dm;
    late Chat group;
    await tester.runAsync(() async {
      group = await state.createGroup('Family');
      await db.noteMemberSeen(
        group.id,
        memberId: 'u_bala',
        name: 'Bala',
        username: 'bala',
        code: 'WXYZ',
        pubkey: _peerPub,
        pubkeyTrusted: true,
      );
      dm = await state.openDm(
        const Person(
          pubkey: _peerPub,
          name: 'Bala',
          username: 'bala',
          code: 'WXYZ',
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: ContactInfoScreen(
            state: state,
            chat: dm,
            bio: 'Hello there',
            verified: true,
            businessLabel: 'Business Account',
          ),
        ),
      );
    });
    await _settle(tester);

    // Header: name, verified, @username/code, Share/Search.
    expect(find.text('Bala'), findsWidgets);
    expect(find.byIcon(Icons.verified), findsOneWidget);
    expect(find.textContaining('@bala'), findsWidgets);
    expect(find.text('Share'), findsOneWidget);
    expect(find.text('Search'), findsOneWidget);
    expect(find.text('Hello there'), findsOneWidget);
    expect(find.text('Add to contacts'), findsOneWidget);

    await _scrollTo(tester, 'Notifications');
    await _scrollTo(tester, 'Media visibility');
    expect(find.text('Media visibility'), findsOneWidget);
    await _scrollTo(tester, 'Encryption');
    await tester.tap(find.text('Encryption'));
    await _settle(tester);
    expect(find.text('Safety number'), findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await _settle(tester);

    await _scrollTo(tester, 'Disappearing messages');
    await _scrollTo(tester, 'Chat lock');
    expect(find.text('Chat lock'), findsOneWidget);
    await _scrollTo(tester, 'Transcripts');
    await _scrollTo(tester, 'Translate messages');
    expect(find.text('Translate messages'), findsOneWidget);

    // Groups in common comes from the real roster.
    await _scrollTo(tester, '1 group(s) in common');
    expect(find.text('Family'), findsOneWidget);
    await _scrollTo(tester, 'Create group with Bala');
    await _scrollTo(tester, 'Add to groups');
    expect(find.text('Add to groups'), findsOneWidget);
    await _scrollTo(tester, 'Add to list');
    expect(find.text('Add to list'), findsOneWidget);
    await _scrollTo(tester, 'Report business');
    await _scrollTo(tester, 'Block business');
    expect(find.text('Block business'), findsOneWidget);

    // Notifications switch really mutes the chat.
    await _scrollTo(tester, 'Notifications', up: true);
    final tile = tester.widget<SwitchListTile>(
      find.ancestor(
        of: find.text('Notifications'),
        matching: find.byType(SwitchListTile),
      ),
    );
    tile.onChanged!(false);
    await _settle(tester);
    await tester.runAsync(() async {
      expect((await db.chat(dm.id))!.muted, isTrue);
      await db.close();
    });
    await tester.pump(const Duration(seconds: 11));
  });

  testWidgets('group sender name tap opens member profile; '
      'group info has Members/Settings tabs, no Call', (tester) async {
    final (db, state) = await _state(tester);
    late Chat group;
    await tester.runAsync(() async {
      group = await state.createGroup('Family');
      await db.noteMemberSeen(
        group.id,
        memberId: 'u_bala',
        name: 'Bala',
        username: 'bala',
        code: 'WXYZ',
        pubkey: _peerPub,
        pubkeyTrusted: true,
      );
      await db.insertIncoming(
        Message(
          id: 'm1',
          chatId: group.id,
          sender: 'Bala',
          body: 'hello group',
          createdAt: DateTime.now().millisecondsSinceEpoch,
          mine: false,
          senderPubkey: _peerPub,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: ChatScreen(state: state, chat: group),
        ),
      );
    });
    await _settle(tester);
    expect(find.text('hello group'), findsOneWidget);
    await tester.tap(find.text('Bala').first);
    for (
      var i = 0;
      i < 20 && find.byType(ContactInfoScreen).evaluate().isEmpty;
      i++
    ) {
      await _settle(tester);
    }
    expect(find.byType(ContactInfoScreen), findsOneWidget);
    expect(find.textContaining('@bala'), findsWidgets);

    // Back, then header tap -> group info, Members/Settings.
    await tester.pageBack();
    await _settle(tester);
    await tester.tap(find.text('Family').first);
    for (var i = 0; i < 20 && find.text('Members').evaluate().isEmpty; i++) {
      await _settle(tester);
    }
    expect(find.byType(GroupInfoScreen), findsOneWidget);
    expect(find.text('Members'), findsOneWidget);
    expect(find.text('Settings'), findsOneWidget);
    expect(find.text('Status'), findsOneWidget);
    expect(find.text('Share'), findsOneWidget);
    expect(find.text('Search'), findsOneWidget);
    expect(find.text('Call'), findsNothing);
    await tester.runAsync(() => db.close());
    await tester.pump(const Duration(seconds: 11));
  });
}
