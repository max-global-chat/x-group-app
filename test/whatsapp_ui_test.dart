import 'dart:convert';

import 'package:flutter/material.dart';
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
import 'package:x_group_app/features/chat/chat_screen.dart';
import 'package:x_group_app/features/chat/chat_ui.dart';
import 'package:x_group_app/features/home/home_screen.dart';

class _FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
  @override
  Future<void> cancelForChat(String chatId) async {}
}

Widget _wrap(Widget child, {Brightness brightness = Brightness.dark}) {
  return MaterialApp(
    theme: xGroupTheme(brightness),
    home: Scaffold(body: child),
  );
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  testWidgets('attach sheet: 4-column order, taps, recent strip', (
    tester,
  ) async {
    final tapped = <AttachAction>[];
    String? recent;
    await tester.pumpWidget(
      _wrap(
        Align(
          alignment: Alignment.bottomCenter,
          child: AttachSheet(
            strings: const AppStrings('en'),
            onAction: tapped.add,
            recentMediaPaths: const ['/nope/photo.jpg'],
            onRecentMedia: (path) => recent = path,
          ),
        ),
      ),
    );
    for (final label in [
      'Gallery',
      'Camera',
      'Location',
      'Contact',
      'Document',
      'Poll',
      'Event',
      'Stickers',
    ]) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    // First row left-to-right, second row below it.
    final gallery = tester.getTopLeft(
      find.byKey(const ValueKey('attach-gallery')),
    );
    final contact = tester.getTopLeft(
      find.byKey(const ValueKey('attach-contact')),
    );
    final document = tester.getTopLeft(
      find.byKey(const ValueKey('attach-document')),
    );
    expect(contact.dx, greaterThan(gallery.dx));
    expect(document.dy, greaterThan(gallery.dy));
    expect(document.dx, gallery.dx);

    await tester.tap(find.byKey(const ValueKey('attach-poll')));
    await tester.tap(find.byKey(const ValueKey('attach-recent-0')));
    expect(tapped, [AttachAction.poll]);
    expect(recent, '/nope/photo.jpg');
    expect(find.text('Recent media'), findsOneWidget);
  });

  testWidgets('attach sheet labels localize to Hindi', (tester) async {
    await tester.pumpWidget(
      _wrap(AttachSheet(strings: const AppStrings('hi'), onAction: (_) {})),
    );
    expect(find.text('गैलरी'), findsOneWidget);
    expect(find.text('स्टिकर'), findsOneWidget);
    expect(find.text('दस्तावेज़'), findsOneWidget);
  });

  testWidgets('composer: pill with emoji/attach/camera, mic then send', (
    tester,
  ) async {
    final controller = TextEditingController();
    var mic = 0, send = 0, attach = 0, emoji = 0, camera = 0;
    Widget composer(bool empty) => _wrap(
      Align(
        alignment: Alignment.bottomCenter,
        child: ChatComposer(
          controller: controller,
          empty: empty,
          strings: const AppStrings('en'),
          onEmoji: () => emoji++,
          onAttach: () => attach++,
          onCamera: () => camera++,
          onMic: () => mic++,
          onSend: () => send++,
        ),
      ),
    );
    await tester.pumpWidget(composer(true));
    expect(find.text('Message'), findsOneWidget);
    expect(find.byKey(const ValueKey('composer-camera')), findsOneWidget);
    expect(find.byKey(const ValueKey('composer-mic')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('composer-mic')));
    await tester.tap(find.byKey(const ValueKey('composer-emoji')));
    await tester.tap(find.byKey(const ValueKey('composer-attach')));
    await tester.tap(find.byKey(const ValueKey('composer-camera')));
    expect((mic, emoji, attach, camera), (1, 1, 1, 1));

    await tester.pumpWidget(composer(false));
    expect(find.byKey(const ValueKey('composer-camera')), findsNothing);
    expect(find.byKey(const ValueKey('composer-send')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('composer-send')));
    expect(send, 1);
    controller.dispose();
  });

  testWidgets('ticks: ladder sent/delivered/read, clock while pending', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(
        const Row(
          children: [
            MessageTicks(status: MessageStatus.sent),
            MessageTicks(status: MessageStatus.delivered),
            MessageTicks(status: MessageStatus.read),
            MessageTicks(status: MessageStatus.pending),
            MessageTicks(status: MessageStatus.failed),
          ],
        ),
      ),
    );
    final sent = tester.widget<Icon>(find.byKey(const ValueKey('ticks-sent')));
    expect(sent.icon, Icons.done);
    expect(sent.color, isNot(XColors.tickBlue));
    final delivered = tester.widget<Icon>(
      find.byKey(const ValueKey('ticks-delivered')),
    );
    expect(delivered.icon, Icons.done_all);
    expect(delivered.color, isNot(XColors.tickBlue));
    final read = tester.widget<Icon>(find.byKey(const ValueKey('ticks-read')));
    expect(read.icon, Icons.done_all);
    expect(read.color, XColors.tickBlue);
    expect(find.byKey(const ValueKey('ticks-pending')), findsOneWidget);
    expect(find.byKey(const ValueKey('ticks-failed')), findsOneWidget);
  });

  testWidgets('wallpaper: doodle/marigold paint, plain does not', (
    tester,
  ) async {
    for (final (wallpaper, paints) in [
      (ChatWallpaper.doodle, true),
      (ChatWallpaper.marigold, true),
      (ChatWallpaper.plain, false),
    ]) {
      await tester.pumpWidget(
        _wrap(
          ChatWallpaperBackground(
            wallpaper: wallpaper,
            child: const SizedBox.expand(),
          ),
        ),
      );
      expect(
        find.descendant(
          of: find.byType(ChatWallpaperBackground),
          matching: find.byType(CustomPaint),
        ),
        paints ? findsWidgets : findsNothing,
        reason: wallpaper.name,
      );
    }
    expect(ChatWallpaper.parse('plain'), ChatWallpaper.plain);
    expect(ChatWallpaper.parse('bogus'), ChatWallpaper.doodle);
    expect(ChatWallpaper.parse(null), ChatWallpaper.doodle);
  });

  testWidgets('attach sheet lists every wired action', (tester) async {
    AttachAction? picked;
    await tester.pumpWidget(
      MaterialApp(
        theme: xGroupTheme(Brightness.dark),
        home: Scaffold(
          body: AttachSheet(
            strings: const AppStrings('en'),
            onAction: (a) => picked = a,
          ),
        ),
      ),
    );
    for (final action in AttachAction.values) {
      expect(find.byKey(ValueKey('attach-${action.name}')), findsOneWidget);
    }
    await tester.tap(find.byKey(const ValueKey('attach-stickers')));
    expect(picked, AttachAction.stickers);
  });

  testWidgets('chat screen: composer, attach sheet, real sticker picker', (
    tester,
  ) async {
    late AppState state;
    late Chat chat;
    await tester.runAsync(() async {
      final db = await AppDatabase.open(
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
      chat = await state.createGroup('Family');
      await tester.pumpWidget(
        MaterialApp(
          theme: xGroupTheme(Brightness.dark),
          home: ChatScreen(state: state, chat: chat),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await tester.pumpAndSettle();
    expect(find.text('Family'), findsOneWidget);
    expect(find.byKey(const ValueKey('composer-mic')), findsOneWidget);
    expect(find.byKey(const ValueKey('composer-camera')), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('composer-field')),
      'hello',
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('composer-send')), findsOneWidget);
    expect(find.byKey(const ValueKey('composer-camera')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('composer-attach')));
    await tester.pumpAndSettle();
    expect(find.text('Gallery'), findsOneWidget);
    expect(find.text('Stickers'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('attach-stickers')));
    await tester.pumpAndSettle();
    // Real picker (no placeholder): Recent/Favourites/My stickers.
    expect(find.text('Recent'), findsOneWidget);
    expect(find.text('Favourites'), findsOneWidget);
    expect(find.text('My stickers'), findsOneWidget);
    // Flush sqflite's lock timer (fake-async) before teardown.
    await tester.pump(const Duration(seconds: 11));
  });

  testWidgets('home: search pill, rows, unread badge', (tester) async {
    late AppState state;
    await tester.runAsync(() async {
      final db = await AppDatabase.open(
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
            (request) async => http.Response('{"ok":true}', 200),
          ),
        ),
        identity: identity,
        notifications: _FakeNotifications(),
        enableSync: false,
      );
      await state.bootstrap();
      final chat = await state.createGroup('Family');
      await db.insertIncoming(
        Message(
          id: 'm1',
          chatId: chat.id,
          sender: 'Bala',
          body: 'see you at 7',
          createdAt: DateTime.now().millisecondsSinceEpoch,
          mine: false,
          status: MessageStatus.sent,
        ),
      );
      await state.reloadChats();
      await tester.pumpWidget(
        MaterialApp(
          theme: xGroupTheme(Brightness.dark),
          home: Scaffold(
            body: HomeScreen(state: state, onOpenChat: (_) {}),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home-search')), findsOneWidget);
    expect(find.text('Search chats'), findsOneWidget);
    expect(find.text('Family'), findsOneWidget);
    expect(find.text('see you at 7'), findsOneWidget);
    expect(find.byType(Badge), findsWidgets);
  });

  testWidgets('golden: dark chat chrome (wallpaper, composer, sheet)', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = TextEditingController();
    await tester.pumpWidget(
      MaterialApp(
        theme: xGroupTheme(Brightness.dark),
        home: Scaffold(
          body: ChatWallpaperBackground(
            wallpaper: ChatWallpaper.doodle,
            child: Column(
              children: [
                const ChatPill(label: 'Today'),
                Align(
                  alignment: Alignment.centerRight,
                  child: Container(
                    margin: const EdgeInsets.symmetric(horizontal: 10),
                    padding: const EdgeInsets.fromLTRB(9, 6, 7, 5),
                    decoration: const BoxDecoration(
                      color: XColors.bubbleMineDark,
                      borderRadius: BorderRadius.only(
                        topLeft: Radius.circular(8),
                        topRight: Radius.circular(8),
                        bottomLeft: Radius.circular(8),
                        bottomRight: Radius.circular(2),
                      ),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          'See you at 7  ',
                          style: TextStyle(color: Color(0xFFE9EDEF)),
                        ),
                        Text(
                          '9:06 pm ',
                          style: TextStyle(
                            fontSize: 11,
                            color: Color(0xFFB7C5CD),
                          ),
                        ),
                        MessageTicks(status: MessageStatus.sent),
                      ],
                    ),
                  ),
                ),
                const Spacer(),
                ChatComposer(
                  controller: controller,
                  empty: true,
                  strings: const AppStrings('en'),
                  onEmoji: () {},
                  onAttach: () {},
                  onCamera: () {},
                  onMic: () {},
                  onSend: () {},
                ),
                AttachSheet(strings: const AppStrings('en'), onAction: (_) {}),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(Scaffold),
      matchesGoldenFile('goldens/whatsapp_ui_dark.png'),
    );
    controller.dispose();
  });
}
