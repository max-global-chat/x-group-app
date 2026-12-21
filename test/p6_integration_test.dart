import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
import 'package:x_group_app/features/privacy/privacy_settings_screen.dart';
import 'package:x_group_app/features/settings/settings_screen.dart';
import 'package:x_group_app/features/chat/chat_screen.dart';
import 'package:x_group_app/features/updates/updates_screen.dart';

class _FakeNotifications extends NotificationService {
  final shown = <String>[];
  final reactions = <String>[];
  final statuses = <String>[];
  int? badge;
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async => badge = count;
  @override
  Future<void> cancelForChat(String chatId) async {}
  @override
  Future<void> showMessage({
    required String chatId,
    required String title,
    required String body,
    bool showPreview = true,
    int badgeCount = 0,
    int? whenMs,
    int chatUnread = 0,
    bool actions = true,
  }) async => shown.add('$title: $body');
  @override
  Future<void> showReactionAlert({
    required String chatId,
    required String title,
    required String body,
    bool showPreview = true,
    int badgeCount = 0,
  }) async => reactions.add('$title: $body');
  @override
  Future<void> showStatusAlert({
    required String chatId,
    required String title,
    required String body,
    bool showPreview = true,
    int badgeCount = 0,
  }) async => statuses.add('$title: $body');
}

Future<AppDatabase> _db() =>
    AppDatabase.open(path: inMemoryDatabasePath, singleInstance: false);

Future<AppState> _state(AppDatabase db, {_FakeNotifications? notif}) async {
  FlutterSecureStorage.setMockInitialValues({});
  final identity = IdentityService();
  await identity.ensureIdentity();
  final state = AppState(
    db: db,
    api: ApiClient(client: MockClient((_) async => http.Response('{}', 404))),
    identity: identity,
    notifications: notif ?? _FakeNotifications(),
    enableSync: false,
  );
  await state.bootstrap();
  return state;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  // Updates screen resolves the documents dir on init.
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (call) async => '/tmp',
      );

  testWidgets('settings navigation is unified, no duplicate hub tiles', (
    tester,
  ) async {
    late AppDatabase db;
    late AppState state;
    await tester.runAsync(() async {
      db = await _db();
      state = await _state(db);
    });
    tester.view.physicalSize = const Size(900, 6000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: SettingsScreen(state: state)));
    await tester.pump();
    for (final label in [
      'Account',
      'Privacy',
      'Chats',
      'Notifications',
      'Appearance',
      'Updates',
    ]) {
      await tester.scrollUntilVisible(find.text(label), 300);
      await tester.pump();
      expect(find.text(label), findsWidgets, reason: label);
    }
    // Phase 7: Business tools live in bottom Tools tab +
    // Account > Business Platform only, not a Settings tile.
    expect(find.text('Business & creator tools'), findsNothing);
    expect(find.text('Account, devices & email'), findsNothing);
    expect(find.text('Profile, bio & invite link'), findsNothing);
    // Updates tile opens the Updates screen (status/channels).
    await tester.scrollUntilVisible(find.text('Updates'), -300);
    await tester.tap(find.text('Updates').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(UpdatesScreen), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => db.close());
  });

  testWidgets('privacy Locked chats tile is tappable (PIN hint, not dead)', (
    tester,
  ) async {
    late AppDatabase db;
    late AppState state;
    await tester.runAsync(() async {
      db = await _db();
      state = await _state(db);
    });
    tester.view.physicalSize = const Size(900, 6000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(home: PrivacySettingsScreen(state: state)),
    );
    // Let the screen's async _load (reports/biometrics) finish
    // so it cannot race the db.close() at the end under load.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 500)),
    );
    await tester.pump();
    await tester.scrollUntilVisible(find.text('Locked chats'), 300);
    await tester.pump();
    await tester.tap(find.text('Locked chats').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    // No PIN set: honest hint instead of a dead tile.
    expect(find.textContaining('Set an app PIN first'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => db.close());
  });

  testWidgets('scam alert banner shows in DM, dismissible', (tester) async {
    late AppDatabase db;
    late AppState state;
    const chat = Chat(id: 'dm-scam', kind: ChatKind.dm, title: 'Stranger');
    await tester.runAsync(() async {
      db = await _db();
      state = await _state(db);
      await db.upsertChat(chat);
      await db.insertIncoming(
        const Message(
          id: 'm1',
          chatId: 'dm-scam',
          sender: 'Stranger',
          body: 'Please send your verification code now',
          createdAt: 1000,
          mine: false,
          status: MessageStatus.sent,
        ),
        countUnread: false,
      );
      await state.reloadChats();
    });
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: ChatScreen(state: state, chat: chat),
        ),
      );
      await Future<void>.delayed(const Duration(seconds: 2));
    });
    await tester.pump();
    expect(find.textContaining('Scam alert'), findsOneWidget);
    expect(
      find.textContaining('Never share a verification code'),
      findsOneWidget,
    );
    await tester.tap(find.text('Dismiss'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Scam alert'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => db.close());
  });
}
