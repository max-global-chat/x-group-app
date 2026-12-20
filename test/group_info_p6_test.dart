import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/core/strings.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/features/chat/chat_screen.dart';
import 'package:x_group_app/features/group/group_info_screen.dart';

class _FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
  @override
  Future<void> cancelForChat(String chatId) async {}
}

ApiClient _fakeApi() => ApiClient(
  client: MockClient((request) async {
    if (request.url.path.endsWith('/groups/meta')) {
      return http.Response(jsonEncode({'ok': true}), 200);
    }
    return http.Response('{"ok":false}', 404);
  }),
);

Future<(AppDatabase, AppState, Chat)> _setup(
  WidgetTester tester, {
  bool leave = false,
}) async {
  late AppDatabase db;
  late AppState state;
  late Chat chat;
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
      api: _fakeApi(),
      identity: identity,
      notifications: _FakeNotifications(),
      enableSync: false,
    );
    await state.bootstrap();
    await state.setDisplayName('Asha');
    chat = await state.createGroup('Family');
    await state.groups.setDescription(chat.id, 'Our family group');
    if (leave) await state.leaveGroup(chat);
    await tester.pumpWidget(
      MaterialApp(
        home: GroupInfoScreen(state: state, chat: chat),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 600));
  });
  for (var i = 0; i < 20 && find.text('Members').evaluate().isEmpty; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
  }
  await tester.pumpAndSettle();
  return (db, state, chat);
}

/// Let pending real-DB loads finish and expire SnackBar timers
/// so fake-async teardown does not hang / flag pending timers.
Future<void> _finish(WidgetTester tester) async {
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 400)),
  );
  await tester.pump(const Duration(seconds: 11));
}

Future<void> _tapSwitch(WidgetTester tester, String label) async {
  final finder = find.descendant(
    of: find.ancestor(
      of: find.text(label),
      matching: find.byType(SwitchListTile),
    ),
    matching: find.byType(Switch),
  );
  if (finder.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      find.text(label),
      200,
      scrollable: find.byType(Scrollable).first,
    );
  }
  // Gesture taps land under the collapsing header in tests;
  // invoking onChanged exercises the same wiring.
  final sw = tester.widget<Switch>(finder);
  sw.onChanged!(!sw.value);
}

Future<void> _scrollTo(WidgetTester tester, String text) async {
  await tester.scrollUntilVisible(
    find.text(text),
    200,
    scrollable: find.byType(Scrollable).first,
  );
  // NestedScrollView leaves the row under the tab bar; nudge
  // the list down so taps land on the row, not the header.
  if (tester.getCenter(find.text(text)).dy < 140) {
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 140));
  }
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('Hindi strings for the new group-info rows', () {
    const hi = AppStrings('hi');
    expect(hi.memberCapLabel(3), '3/5,000 सदस्य');
    expect(hi.addToList, isNot('Add to list'));
    expect(hi.restrictedChat, isNot('Restricted chat'));
    expect(hi.createSimilarGroup, isNot('Create similar group'));
    expect(const AppStrings('en').memberCapLabel(5000), '5000/5,000 members');
  });

  testWidgets('header X/5000, pills, overflow, lists sheet is real', (
    tester,
  ) async {
    final (db, state, chat) = await _setup(tester);
    expect(find.textContaining('1/5,000 members'), findsWidgets);
    expect(find.text('Status'), findsOneWidget);
    expect(find.text('Share'), findsOneWidget);
    expect(find.text('Search'), findsOneWidget);
    expect(find.text('Add to list'), findsOneWidget);

    // Add to list: create a real Home list and file the group.
    await tester.tap(find.text('Add to list'));
    await tester.pumpAndSettle();
    expect(find.text('No lists yet'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, 'Family list');
    await tester.ensureVisible(find.text('Create'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Create'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump(const Duration(milliseconds: 600));
    expect(
      state.chats.firstWhere((c) => c.id == chat.id).folder,
      'Family list',
    );
    await _finish(tester);
  });

  testWidgets('overflow menu items', (tester) async {
    final (_, _, _) = await _setup(tester);
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    for (final label in [
      'Add members',
      'Edit group name',
      'Edit group description',
      'Create similar group',
      'Export chat',
    ]) {
      expect(find.text(label), findsWidgets, reason: label);
    }
    await tester.tap(find.text('Edit group description').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await _finish(tester);
  });

  testWidgets('settings rows wire real services', (tester) async {
    final (db, state, chat) = await _setup(tester);
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();

    // Notifications toggle mutes for real.
    await _scrollTo(tester, 'Notifications');
    await _tapSwitch(tester, 'Notifications');
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump(const Duration(milliseconds: 600));
    expect(state.chats.firstWhere((c) => c.id == chat.id).muted, isTrue);

    // Media visibility gallery toggle persists show/hide.
    await _scrollTo(tester, 'Media visibility');
    final gallerySwitch = find.descendant(
      of: find.ancestor(
        of: find.text('Media visibility'),
        matching: find.byType(SwitchListTile),
      ),
      matching: find.byType(Switch),
    );
    final wasOn = tester.widget<Switch>(gallerySwitch).value;
    await _tapSwitch(tester, 'Media visibility');
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump(const Duration(milliseconds: 600));
    expect(
      state.chats.firstWhere((c) => c.id == chat.id).mediaVisibility,
      wasOn ? 'hide' : 'show',
    );

    // Encryption row explains honestly.
    await _scrollTo(tester, 'Encryption');
    await tester.pump(const Duration(seconds: 11));
    tester
        .widget<ListTile>(
          find.ancestor(
            of: find.text('Encryption'),
            matching: find.byType(ListTile),
          ),
        )
        .onTap!();
    await tester.pumpAndSettle();
    expect(find.textContaining('end-to-end'), findsWidgets);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();

    // Chat lock without a PIN explains instead of faking.
    await _scrollTo(tester, 'Chat lock');
    await _tapSwitch(tester, 'Chat lock');
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.textContaining('Set an app PIN first'), findsWidgets);
    expect(state.chats.firstWhere((c) => c.id == chat.id).lockedChat, isFalse);

    // Translate toggle persists per chat.
    await _scrollTo(tester, 'Translate messages');
    await _tapSwitch(tester, 'Translate messages');
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump(const Duration(milliseconds: 600));
    expect(
      await tester.runAsync(() => state.chatTranslateEnabled(chat.id)),
      isTrue,
    );

    // Restricted chat (announcement only) as owner.
    await _scrollTo(tester, 'Restricted chat');
    await _tapSwitch(tester, 'Restricted chat');
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 400)),
    );
    await tester.pump(const Duration(milliseconds: 600));
    final data = await tester.runAsync(() => state.groups.load(chat.id));
    expect(data!.safety.announcementOnly, isTrue);

    // Favorites + export/clear/leave/report rows exist.
    for (final label in [
      'Add to Favorites',
      'Create similar group',
      'Export chat',
      'Clear chat',
      'Leave group',
      'Report group',
    ]) {
      await _scrollTo(tester, label);
      expect(find.text(label), findsOneWidget, reason: label);
    }
    await _finish(tester);
  });

  testWidgets('create similar group copies description, opens new group', (
    tester,
  ) async {
    final (db, state, chat) = await _setup(tester);
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create similar group'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Members are not added'), findsOneWidget);
    await tester.tap(find.text('Create'));
    // UI-started async DB work needs fake-zone pumps interleaved
    // with real-async waits to drain.
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pump(const Duration(milliseconds: 100));
      if (find.byType(ChatScreen).evaluate().isNotEmpty) break;
    }
    await tester.pump(const Duration(milliseconds: 800));
    // Similar group opens its chat; go back to group info.
    if (find.byType(ChatScreen).evaluate().isNotEmpty) {
      await tester.tap(find.byIcon(Icons.arrow_back).first);
      await tester.pump(const Duration(milliseconds: 800));
    }
    final groups = state.chats.where((c) => c.kind == ChatKind.group).toList();
    expect(groups, hasLength(2));
    final created = groups.firstWhere((c) => c.id != chat.id);
    final data = await tester.runAsync(() => state.groups.load(created.id));
    expect(data!.description?.text, 'Our family group');
    expect(data.memberCount, 1);
    await _finish(tester);
  });

  testWidgets('left group: banner, edit disabled, delete offered', (
    tester,
  ) async {
    final (_, _, _) = await _setup(tester, leave: true);
    expect(find.text('You left this group.'), findsWidgets);
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    final editTile = tester.widget<ListTile>(
      find.ancestor(
        of: find.text('Edit group name'),
        matching: find.byType(ListTile),
      ),
    );
    expect(editTile.enabled, isFalse);
    await _scrollTo(tester, 'Delete group');
    expect(find.text('Delete group'), findsOneWidget);
    await _finish(tester);
  });
}
