import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/fcm_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/wake_service.dart';

class CountingNotifications extends NotificationService {
  int shown = 0;
  @override
  Future<void> init() async {}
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
  }) async {
    shown++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('claim: concurrent callers, exactly one wins', () async {
    final db = await AppDatabase.open(path: inMemoryDatabasePath);
    final results = await Future.wait([
      for (var i = 0; i < 20; i++) db.claimNotification('m1', 'dm-x'),
    ]);
    expect(results.where((r) => r).length, 1);
    expect(await db.claimNotification('m1', 'dm-x'), isFalse);
    expect(await db.claimNotification('m2', 'dm-x'), isTrue);
  });

  test('claim survives restart (reopen same file)', () async {
    final dir = await Directory.systemTemp.createTemp('xg_notif');
    final path = '${dir.path}/x.db';
    var db = await AppDatabase.open(path: path, singleInstance: false);
    expect(await db.claimNotification('m-restart', 'dm-x'), isTrue);
    await db.raw.close();
    db = await AppDatabase.open(path: path, singleInstance: false);
    expect(await db.claimNotification('m-restart', 'dm-x'), isFalse);
    await db.raw.close();
    await dir.delete(recursive: true);
  });

  test('markRead claims filed ids: queued wake cannot re-notify', () async {
    final db = await AppDatabase.open(path: inMemoryDatabasePath);
    await db.insertChatIfAbsent(
      const Chat(id: 'dm-x', kind: ChatKind.dm, title: 'X', unread: 1),
    );
    await db.insertIncoming(
      const Message(
        id: 'm-read',
        chatId: 'dm-x',
        sender: 'X',
        body: 'hi',
        createdAt: 1000,
        mine: false,
      ),
    );
    await db.markRead('dm-x');
    expect((await db.chat('dm-x'))!.unread, 0);
    expect(await db.claimNotification('m-read', 'dm-x'), isFalse);
    expect(await db.hasNotified('m-read'), isTrue);
  });

  test(
    'showMessageOnce: same mid never shows twice across instances',
    () async {
      final db = await AppDatabase.open(path: inMemoryDatabasePath);
      // Two service instances = two app opens / isolates.
      for (var open = 0; open < 3; open++) {
        final n = CountingNotifications();
        wireLineStore(db, n);
        final shown = await n.showMessageOnce(
          alertId: 'm-once',
          chatId: 'dm-x',
          title: 'X',
          body: 'hi',
        );
        expect(shown, open == 0);
        expect(n.shown, open == 0 ? 1 : 0);
      }
    },
  );

  test(
    'badge summary count persists: reopen does not re-post same count',
    () async {
      final db = await AppDatabase.open(path: inMemoryDatabasePath);
      final first = NotificationService();
      wireLineStore(db, first);
      await first.setBadge(3);
      expect(await db.setting('badge_summary_count'), '3');
      // Fresh instance (app reopen): same count is a no-op and
      // must not rewrite/re-post; a changed count updates.
      final second = NotificationService();
      wireLineStore(db, second);
      await second.setBadge(3);
      expect(await db.setting('badge_summary_count'), '3');
      await second.setBadge(0);
      expect(await db.setting('badge_summary_count'), '0');
    },
  );

  test('FCM tap vs arrival are distinguished; floor flag parsed', () {
    final arrival = WakeEvent.fromData({
      'room': 'dm-x',
      'mid': 'm1',
      'floor': '1',
    });
    expect(arrival.opened, isFalse);
    expect(arrival.floor, isTrue);
    final tap = WakeEvent.fromData({'room': 'dm-x', 'mid': 'm1'}, opened: true);
    expect(tap.opened, isTrue);
    expect(tap.floor, isFalse);
  });

  test('fcm floor tag matches server sha256(room)[:32]', () async {
    expect(
      await NotificationService.fcmFloorTag('dm-x'),
      '0aab62d68cfb107c5b80b1c782645b2b',
    );
  });
}
