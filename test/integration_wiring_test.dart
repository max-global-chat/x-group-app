import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/device_first.dart';
import 'package:x_group_app/data/feature_gaps.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/transport/sync_engine.dart';
import 'package:x_group_app/data/wake_service.dart';

class _FakeNotifications extends NotificationService {
  @override
  Future<void> init() async {}
  @override
  Future<void> setBadge(int count) async {}
  @override
  Future<void> cancelForChat(String chatId) async {}
}

Future<(AppState, _FakeNotifications)> _makeState(
  AppDatabase db, {
  Map<String, String> settings = const {},
}) async {
  FlutterSecureStorage.setMockInitialValues({});
  for (final e in settings.entries) {
    await db.setSetting(e.key, e.value);
  }
  final identity = IdentityService();
  await identity.ensureIdentity();
  final notifications = _FakeNotifications();
  final state = AppState(
    db: db,
    api: ApiClient(client: MockClient((_) async => http.Response('{}', 404))),
    identity: identity,
    notifications: notifications,
    enableSync: false,
  );
  await state.bootstrap();
  return (state, notifications);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('mention matching is word-boundary', () {
    expect(SyncEngine.isMention(body: '@allow this', username: 'x'), isFalse);
    expect(SyncEngine.isMention(body: '@all meeting'), isTrue);
    expect(
      SyncEngine.isMention(body: 'hi @sahil2', username: 'sahil'),
      isFalse,
    );
    expect(SyncEngine.isMention(body: 'hi @sahil!', username: 'sahil'), isTrue);
    expect(
      SyncEngine.isMention(body: 'mail a@sahil', username: 'sahil'),
      isFalse,
    );
    expect(SyncEngine.isMention(body: '@everyone now'), isTrue);
  });

  test('ackPayload carries the signed proof when present', () {
    final payload = ackPayload(
      room: 'gc-abcdefghij',
      messageIds: ['m1'],
      deviceId: 'd1',
      pubkey: 'p',
      proof: {'kind': 1},
    );
    expect(payload['proof'], {'kind': 1});
    final unsigned = ackPayload(
      room: 'gc-abcdefghij',
      messageIds: ['m1'],
      deviceId: 'd1',
    );
    expect(unsigned.containsKey('proof'), isFalse);
  });

  test(
    'load applies sound/vibrate, wires line store, diag leaks no room',
    () async {
      final db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      await db.upsertChat(
        const Chat(
          id: 'gc-abcdefghij',
          kind: ChatKind.group,
          title: 'Secret Room',
        ),
      );
      final (state, notifications) = await _makeState(
        db,
        settings: {'notif_sound': '0', 'notif_vibrate': '1'},
      );
      expect(notifications.sound, isFalse);
      expect(notifications.vibrate, isTrue);
      expect(notifications.loadLines, isNotNull);
      expect(notifications.saveLines, isNotNull);
      await notifications.saveLines!('gc-abcdefghij', [
        ('T', 'B', DateTime.now().millisecondsSinceEpoch),
      ]);
      final lines = await notifications.loadLines!('gc-abcdefghij');
      expect(lines.single.$2, 'B');
      final diag = state.pushDiagnostics;
      expect(diag, isNot(contains('gc-abcdefghij')));
      expect(diag, isNot(contains(state.identity.fingerprint)));
      await db.close();
    },
  );

  test('drafts persist via app_state get/save/clear', () async {
    final db = await AppDatabase.open(
      path: inMemoryDatabasePath,
      singleInstance: false,
    );
    final (state, _) = await _makeState(db);
    await state.saveDraft('gc-abcdefghij', 'half typed');
    expect(await state.draftFor('gc-abcdefghij'), 'half typed');
    await state.saveDraft('gc-abcdefghij', '   ');
    expect(await state.draftFor('gc-abcdefghij'), isNull);
    await state.saveDraft('gc-abcdefghij', 'again');
    await state.clearDraft('gc-abcdefghij');
    expect(await state.draftFor('gc-abcdefghij'), isNull);
    await db.close();
  });

  test(
    'foreground shade actions refuse locked chats; timed mute works',
    () async {
      final db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      final (state, _) = await _makeState(db);
      await db.upsertChat(
        const Chat(
          id: 'gc-lockedlock',
          kind: ChatKind.group,
          title: 'Locked',
          unread: 3,
          lockedChat: true,
        ),
      );
      await state.handleNotificationActionForeground(
        NotificationService.actionMarkRead,
        'gc-lockedlock',
        null,
      );
      expect((await db.chat('gc-lockedlock'))!.unread, 3);
      await state.handleNotificationActionForeground(
        NotificationService.actionReply,
        'gc-lockedlock',
        'hello',
      );
      expect(await db.messages('gc-lockedlock'), isEmpty);

      await db.upsertChat(
        const Chat(id: 'gc-abcdefghij', kind: ChatKind.group, title: 'Open'),
      );
      await state.handleNotificationActionForeground(
        NotificationService.actionMute1h,
        'gc-abcdefghij',
        null,
      );
      expect((await db.chat('gc-abcdefghij'))!.muted, isTrue);
      final until = int.parse(
        (await db.setting(muteUntilKey('gc-abcdefghij')))!,
      );
      expect(until, greaterThan(DateTime.now().millisecondsSinceEpoch));
      // Manual unmute clears the timed mute.
      await state.setChatMuted((await db.chat('gc-abcdefghij'))!, false);
      expect(await db.setting(muteUntilKey('gc-abcdefghij')), isNull);
      await db.close();
    },
  );

  test('scheduled claim: missing chat re-queued, saved sends once', () async {
    final db = await AppDatabase.open(
      path: inMemoryDatabasePath,
      singleInstance: false,
    );
    final (state, _) = await _makeState(db);
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.insertScheduled(
      ScheduledMessage(
        id: 'sched-missing',
        chatId: 'gc-notherenow',
        body: 'later',
        sendAt: now - 1000,
        createdAt: now,
      ),
    );
    await db.insertScheduled(
      ScheduledMessage(
        id: 'sched-saved',
        chatId: 'saved',
        body: 'note to self',
        sendAt: now - 1000,
        createdAt: now,
      ),
    );
    await state.processDueFeatureGaps(nowMs: now);
    await state.processDueFeatureGaps(nowMs: now);
    expect((await db.scheduledFor('gc-notherenow')).length, 1);
    expect(await db.scheduledFor('saved'), isEmpty);
    final saved = await db.messages('saved');
    expect(saved.where((m) => m.body == 'note to self').length, 1);
    await db.close();
  });
}
