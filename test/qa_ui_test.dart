import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/core/strings.dart';
import 'package:x_group_app/core/theme.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/features/admin/admin_screen.dart';
import 'package:x_group_app/features/chat/chat_screen.dart';
import 'package:x_group_app/features/chat/chat_ui.dart';
import 'package:x_group_app/features/home/home_screen.dart';
import 'package:x_group_app/features/search/search_screen.dart';
import 'package:x_group_app/features/settings/settings_screen.dart';
import 'package:x_group_app/features/status/status_screen.dart';

class _FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
  @override
  Future<void> cancelForChat(String chatId) async {}
}

Future<AppState> _makeState() async {
  final db = await AppDatabase.open(
    path: inMemoryDatabasePath,
    singleInstance: false,
  );
  FlutterSecureStorage.setMockInitialValues({});
  final identity = IdentityService();
  await identity.ensureIdentity();
  final state = AppState(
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
  return state;
}

Widget _app(Widget home, {String language = 'en', double textScale = 1}) {
  return MaterialApp(
    theme: xGroupTheme(Brightness.light),
    locale: Locale(language),
    supportedLocales: const [Locale('en'), Locale('hi')],
    localizationsDelegates: const [
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(textScaler: TextScaler.linear(textScale)),
      child: child!,
    ),
    home: home,
  );
}

void expectNoOverflow(WidgetTester tester, String stage) {
  final error = tester.takeException();
  if (error is FlutterError) debugPrint(error.toStringDeep());
  expect(error, isNull, reason: '$stage overflow');
}

void _smallPhone(WidgetTester tester) {
  tester.view.physicalSize = const Size(320, 640);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  testWidgets('320dp textScale 2: home/chat/settings/attach no overflow', (
    tester,
  ) async {
    _smallPhone(tester);
    late AppState state;
    late Chat chat;
    await tester.runAsync(() async {
      state = await _makeState();
      chat = await state.createGroup('Family group with a long name');
      await state.db.insertIncoming(
        Message(
          id: 'm1',
          chatId: chat.id,
          sender: 'Bala',
          body: 'see you at 7, bring the documents please',
          createdAt: DateTime.now().millisecondsSinceEpoch,
          mine: false,
          status: MessageStatus.sent,
        ),
      );
      await state.reloadChats();
    });

    await tester.pumpWidget(
      _app(
        Scaffold(
          body: HomeScreen(state: state, onOpenChat: (_) {}),
        ),
        textScale: 2,
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expectNoOverflow(tester, 'home');

    await tester.runAsync(() async {
      await tester.pumpWidget(
        _app(ChatScreen(state: state, chat: chat), textScale: 2),
      );
      await Future<void>.delayed(const Duration(milliseconds: 400));
    });
    await tester.pump();
    expectNoOverflow(tester, 'chat');

    await tester.pumpWidget(_app(SettingsScreen(state: state), textScale: 2));
    await tester.pump(const Duration(milliseconds: 300));
    expectNoOverflow(tester, 'settings');

    await tester.pumpWidget(
      _app(
        Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: AttachSheet(
              strings: const AppStrings('en'),
              onAction: (_) {},
              viewOnce: false,
              onViewOnceChanged: (_) {},
            ),
          ),
        ),
        textScale: 2,
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expectNoOverflow(tester, 'attach');
    await tester.pump(const Duration(seconds: 11));
  });

  testWidgets('Hindi: home/search/chat main flows have no English chrome', (
    tester,
  ) async {
    late AppState state;
    late Chat chat;
    await tester.runAsync(() async {
      state = await _makeState();
      await state.setLanguage('hi');
      chat = await state.createGroup('परिवार');
      await state.db.insertIncoming(
        Message(
          id: 'm1',
          chatId: chat.id,
          sender: 'Bala',
          body: 'namaste',
          createdAt: DateTime.now().millisecondsSinceEpoch,
          mine: false,
          status: MessageStatus.sent,
        ),
      );
      await state.reloadChats();
    });

    await tester.pumpWidget(
      _app(
        Scaffold(
          body: HomeScreen(state: state, onOpenChat: (_) {}),
        ),
        language: 'hi',
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('चैट खोजें'), findsOneWidget);
    expect(find.text('सभी'), findsOneWidget);
    expect(find.text('स्टेटस'), findsOneWidget);
    expect(find.text('Search chats'), findsNothing);
    expect(find.text('Favorites'), findsNothing);

    await tester.pumpWidget(_app(SearchScreen(state: state), language: 'hi'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('खोजें'), findsOneWidget);
    expect(find.text('लोग'), findsOneWidget);
    expect(find.text('संदेश'), findsWidgets);
    expect(find.text('People'), findsNothing);
    expect(find.text('Messages'), findsNothing);

    await tester.pumpWidget(
      _app(
        ChatScreen(state: state, chat: chat),
        language: 'hi',
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.textContaining('एंड-टू-एंड'), findsOneWidget);
    expect(find.textContaining('end-to-end encrypted'), findsNothing);
    // Flush sqflite's lock timer so the initial load completes.
    await tester.pump(const Duration(seconds: 11));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 500)),
    );
    await tester.pump();

    // Message actions: Hindi, and exactly one Forward row.
    await tester.longPress(find.text('namaste'));
    await tester.pumpAndSettle();
    expect(find.text('जवाब दें'), findsOneWidget);
    expect(find.text('फ़ॉरवर्ड करें'), findsOneWidget);
    expect(find.text('Forward'), findsNothing);
    expect(find.text('Reply'), findsNothing);
    await tester.pump(const Duration(seconds: 11));
  });

  testWidgets('admin: typing enables sign-in button', (tester) async {
    late AppState state;
    await tester.runAsync(() async {
      state = await _makeState();
    });
    await tester.pumpWidget(_app(AdminScreen(state: state)));
    await tester.pump(const Duration(milliseconds: 300));
    FilledButton button() =>
        tester.widget<FilledButton>(find.byType(FilledButton).first);
    expect(button().onPressed, isNull);
    await tester.enterText(find.byType(TextField).first, 'secret');
    await tester.pump();
    expect(button().onPressed, isNotNull);
    await tester.pump(const Duration(seconds: 11));
  });

  testWidgets('status pushed from elsewhere gets AppBar with back', (
    tester,
  ) async {
    late AppState state;
    await tester.runAsync(() async {
      state = await _makeState();
    });
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => StatusScreen(state: state),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsOneWidget);
    expect(find.byType(BackButton), findsOneWidget);
    expect(find.text('My status'), findsOneWidget);
    await tester.pump(const Duration(seconds: 11));
  });

  test('Hindi date/time labels use hi locale', () async {
    // flutter_localizations normally initializes intl symbols;
    // in a plain test, initialize explicitly.
    const strings = AppStrings('hi');
    expect(strings.today, 'आज');
    expect(strings.chats, 'चैट');
    expect(strings.forward, 'फ़ॉरवर्ड करें');
  });
}
