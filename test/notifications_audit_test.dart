import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/fcm_service.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/transport/envelope.dart';
import 'package:x_group_app/data/transport/nostr_event.dart';
import 'package:x_group_app/data/transport/sync_engine.dart';
import 'package:x_group_app/data/wake_service.dart';

class FakeNotifications extends NotificationService {
  final shown = <(String, String, String, int)>[];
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
    shown.add((chatId, title, showPreview ? body : 'New message', badgeCount));
  }
}

class FakeSecureStorage extends FlutterSecureStorage {
  final map = <String, String>{};
  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => map[key];
  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null) {
      map.remove(key);
    } else {
      map[key] = value;
    }
  }
}

/// Server pull double: serves preset signed events, or fails.
class FakePullApi extends ApiClient {
  List<Map<String, dynamic>> events = [];
  bool fail = false;
  @override
  Future<(List<Map<String, dynamic>>, int)> pullMessages({
    required String room,
    required int since,
    int limit = 100,
    String? pubkey,
  }) async {
    if (fail) throw ApiException('offline');
    final page = events.skip(since).take(limit).toList();
    return (page, since + page.length);
  }
}

Future<Map<String, dynamic>> signedPlain(
  IdentityService sender,
  String room,
  Message message,
  String name,
) async {
  final event = await Envelope.signedEvent(
    secret: sender.secret,
    room: room,
    object: Envelope.plainText(
      message: message,
      fromId: sender.deviceId!,
      name: name,
    ),
  );
  return event.toJson();
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('notification id is stable and per-chat', () {
    expect(
      NotificationService.idForChat('gc-abcdefghij'),
      NotificationService.idForChat('gc-abcdefghij'),
    );
    expect(
      NotificationService.idForChat('gc-abcdefghij'),
      isNot(NotificationService.idForChat('gc-abcdefghik')),
    );
    expect(NotificationService.idForChat('saved'), greaterThan(0));
  });

  test('channel variants honour sound/vibrate toggles', () {
    expect(
      NotificationService.channelIdFor(sound: true, vibrate: true),
      'messages_v2',
    );
    expect(
      NotificationService.channelIdFor(sound: false, vibrate: false),
      isNot('messages_v2'),
    );
  });

  test('notification body labels media/poll/locked/disappearing', () {
    Message m({String body = '', bool locked = false, int? expiresAt}) =>
        Message(
          id: 'x',
          chatId: 'gc-abcdefghij',
          sender: 'A',
          body: body,
          createdAt: 1,
          locked: locked,
          expiresAt: expiresAt,
          mediaName: body.isEmpty ? 'photo.jpg' : null,
          mediaType: 'image/jpeg',
        );
    expect(SyncEngine.notificationBody(m(body: 'hi')), 'hi');
    expect(SyncEngine.notificationBody(m()), '📷 Photo');
    expect(
      SyncEngine.notificationBody(m(body: 'hi', locked: true)),
      'Receiving message…',
    );
    expect(
      SyncEngine.notificationBody(m(body: 'secret', expiresAt: 999)),
      'New message',
    );
    expect(
      SyncEngine.notificationBody(m(body: 'cap'), viewOnce: true),
      contains('View-once'),
    );
  });

  test('system traffic files silently, no unread or alert', () async {
    final db = await AppDatabase.open(
      path: inMemoryDatabasePath,
      singleInstance: false,
    );
    final identity = IdentityService(FakeSecureStorage());
    await identity.ensureIdentity();
    final notif = FakeNotifications();
    final engine = SyncEngine(
      db: db,
      api: FakePullApi(),
      identity: identity,
      notifications: notif,
      profile: () => const Profile(displayName: 'Me'),
    );
    const room = 'gc-abcdefghij';
    await db.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Family'),
    );
    await engine.ingestObject(room, {
      'v': 1,
      'id': 'sys-1',
      'type': 'location-update',
      'text': '',
      'fromId': 'u_other',
      'name': 'Asha',
      'ts': DateTime.now().millisecondsSinceEpoch,
      '_room': room,
    });
    expect(await db.totalUnread(), 0);
    expect(notif.shown, isEmpty);
    await db.close();
  });

  group('simulated closed-app wake', () {
    late AppDatabase db;
    late IdentityService me;
    late IdentityService sender;
    late FakeNotifications notif;
    late FakePullApi api;
    const room = 'gc-abcdefghij';

    setUp(() async {
      db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      me = IdentityService(FakeSecureStorage());
      await me.ensureIdentity();
      sender = IdentityService(FakeSecureStorage());
      await sender.ensureIdentity();
      notif = FakeNotifications();
      api = FakePullApi();
      await db.upsertChat(
        const Chat(id: room, kind: ChatKind.group, title: 'Family'),
      );
    });
    tearDown(() => db.close());

    SyncEngine engine() => SyncEngine(
      db: db,
      api: api,
      identity: me,
      notifications: notif,
      profile: () => const Profile(displayName: 'Me'),
    );

    test('pulls, files, previews with badge; duplicate wake dedupes', () async {
      api.events = [
        await signedPlain(
          sender,
          room,
          Message(
            id: 'wake-1',
            chatId: room,
            sender: 'Asha',
            body: 'closed-app hello',
            createdAt: DateTime.now().millisecondsSinceEpoch,
          ),
          'Asha',
        ),
      ];
      final first = await handlePushWake(
        db: db,
        api: api,
        identity: me,
        notifications: notif,
        room: room,
        messageId: 'wake-1',
        syncOverride: engine(),
      );
      expect(first.outcome, 'notified');
      expect(first.filed, 1);
      expect(notif.shown.single.$2, 'Family · Asha');
      expect(notif.shown.single.$3, 'closed-app hello');
      expect(notif.shown.single.$4, 1, reason: 'badge = total unread');
      expect(await db.setting('last_wake_result'), contains('notified'));

      // Same wake again (FCM redelivery / collapse): no 2nd alert.
      final second = await handlePushWake(
        db: db,
        api: api,
        identity: me,
        notifications: notif,
        room: room,
        messageId: 'wake-1',
        syncOverride: engine(),
      );
      expect(second.outcome, 'already-read');
      expect(notif.shown, hasLength(1));
      expect(await db.totalUnread(), 1);
    });

    test('muted chat never alerts on wake', () async {
      await db.upsertChat(
        const Chat(
          id: room,
          kind: ChatKind.group,
          title: 'Family',
          muted: true,
        ),
      );
      api.events = [
        await signedPlain(
          sender,
          room,
          Message(
            id: 'wake-muted',
            chatId: room,
            sender: 'Asha',
            body: 'quiet',
            createdAt: DateTime.now().millisecondsSinceEpoch,
          ),
          'Asha',
        ),
      ];
      final result = await handlePushWake(
        db: db,
        api: api,
        identity: me,
        notifications: notif,
        room: room,
        syncOverride: engine(),
      );
      expect(result.outcome, 'muted');
      expect(notif.shown, isEmpty);
    });

    test(
      'preview off shows generic, pull failure falls back generic',
      () async {
        await db.setSetting('show_preview', '0');
        api.events = [
          await signedPlain(
            sender,
            room,
            Message(
              id: 'wake-2',
              chatId: room,
              sender: 'Asha',
              body: 'hidden text',
              createdAt: DateTime.now().millisecondsSinceEpoch,
            ),
            'Asha',
          ),
        ];
        final eng = engine()..showPreview = false;
        await handlePushWake(
          db: db,
          api: api,
          identity: me,
          notifications: notif,
          room: room,
          syncOverride: eng,
        );
        expect(notif.shown.single.$3, 'New message');

        api.fail = true;
        final failed = await handlePushWake(
          db: db,
          api: api,
          identity: me,
          notifications: notif,
          room: room,
          syncOverride: engine(),
        );
        expect(failed.outcome, 'pull-failed-generic');
        expect(notif.shown.last.$1, room, reason: 'tap opens exact chat');
        expect(notif.shown.last.$3, 'New message');
      },
    );

    test('burst pull coalesces to one alert, latest message', () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      api.events = [
        for (var i = 0; i < 5; i++)
          await signedPlain(
            sender,
            room,
            Message(
              id: 'burst-$i',
              chatId: room,
              sender: 'Asha',
              body: 'msg $i',
              createdAt: now + i,
            ),
            'Asha',
          ),
      ];
      final result = await handlePushWake(
        db: db,
        api: api,
        identity: me,
        notifications: notif,
        room: room,
        syncOverride: engine(),
      );
      expect(result.filed, 5);
      expect(notif.shown, hasLength(1));
      expect(notif.shown.single.$3, 'msg 4');
      expect(notif.shown.single.$4, 5);
    });
  });

  test('registration: no saved room, muted subset kept, pubkey in '
      'dedupe key, proof-less result retries', () async {
    final api = _RegApi();
    final gw = _RegGateway();
    var pub = 'a' * 64;
    final svc = FcmPushService(
      api: api,
      deviceId: () => 'dev1',
      onWake: (_) async {},
      rooms: () => (
        rooms: ['gc-abcdefghij', 'dm-${'1' * 24}-${'2' * 24}', 'saved'],
        muted: ['gc-abcdefghij'],
      ),
      pubkey: () => pub,
      gateway: gw,
      tokenTimeout: const Duration(seconds: 2),
    );
    await svc.tryInit();
    await Future<void>.delayed(Duration.zero);
    expect(api.lastRooms, isNot(contains('saved')));
    expect(api.lastRooms, contains('gc-abcdefghij'));
    expect(api.lastMuted, ['gc-abcdefghij']);
    expect(svc.lastRegistrationOk, isTrue);
    final calls = api.calls;
    await svc.refreshRegistration();
    expect(api.calls, calls, reason: 'unchanged interest deduped');

    // Identity restore: same token/rooms, new pubkey must
    // re-register or first-contact DMs wake the old identity.
    pub = 'b' * 64;
    await svc.refreshRegistration();
    expect(api.calls, calls + 1);

    // Server stored no pubkey: partial failure, not cached.
    api.pubStored = false;
    pub = 'c' * 64;
    await svc.refreshRegistration();
    expect(svc.lastRegistrationOk, isFalse);
    expect(svc.lastRegistrationError, contains('pubkey'));
    final calls2 = api.calls;
    await svc.refreshRegistration();
    expect(api.calls, calls2 + 1, reason: 'retries until proof stored');
  });

  test('wake event parses room/mid, ignores content fields', () {
    final wake = WakeEvent.fromData({
      'room': 'gc-abcdefghij',
      'mid': 'm1',
      'kind': 'wake',
      'text': 'must never be shown',
    });
    expect(wake.room, 'gc-abcdefghij');
    expect(wake.messageId, 'm1');
    expect(jsonEncode({'room': wake.room}), isNot(contains('shown')));
  });

  test('sound/vibrate dedupe window', () {
    expect(NotificationService.shouldAlert(null, 1000), isTrue);
    expect(NotificationService.shouldAlert(1000, 2000), isFalse);
    expect(
      NotificationService.shouldAlert(
        1000,
        1000 + NotificationService.alertDedupeMs,
      ),
      isTrue,
    );
    expect(
      NotificationService.summaryId,
      isNot(NotificationService.idForChat('gc-abcdefghij')),
    );
  });

  test('smart large-group policy: mentions/@all/admin only', () {
    bool alert({
      int members = 600,
      bool mentioned = false,
      bool admin = false,
    }) => SyncEngine.smartAlert(
      isGroup: true,
      memberCount: members,
      mentioned: mentioned,
      fromAdmin: admin,
    );
    expect(alert(), isFalse);
    expect(alert(mentioned: true), isTrue);
    expect(alert(admin: true), isTrue);
    expect(alert(members: 499), isTrue);
    expect(
      SyncEngine.smartAlert(
        isGroup: false,
        memberCount: 5000,
        mentioned: false,
        fromAdmin: false,
      ),
      isTrue,
    );
    expect(
      SyncEngine.isMention(body: 'hi @sahil2 look', username: 'sahil2'),
      isTrue,
    );
    expect(SyncEngine.isMention(body: '@all meeting'), isTrue);
    expect(SyncEngine.isMention(body: 'hello everyone'), isFalse);
    expect(
      SyncEngine.isMention(
        body: 'thanks',
        displayName: 'Sahil',
        replyToSender: 'Sahil',
      ),
      isTrue,
    );
  });

  test('notification actions: mark-read, mute, reply queues', () async {
    final db = await AppDatabase.open(
      path: inMemoryDatabasePath,
      singleInstance: false,
    );
    final identity = IdentityService(FakeSecureStorage());
    await identity.ensureIdentity();
    final notif = FakeNotifications();
    const room = 'gc-abcdefghij';
    await db.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Family', unread: 3),
    );
    final api = FakePullApi();
    var result = await handleNotificationAction(
      db: db,
      api: api,
      identity: identity,
      notifications: notif,
      actionId: NotificationService.actionMarkRead,
      chatId: room,
    );
    expect(result, 'marked-read');
    expect((await db.chat(room))!.unread, 0);

    result = await handleNotificationAction(
      db: db,
      api: api,
      identity: identity,
      notifications: notif,
      actionId: NotificationService.actionMute,
      chatId: room,
    );
    expect(result, 'muted');
    expect((await db.chat(room))!.muted, isTrue);

    // Reply with no transports: durable outbox, never lost.
    final engine = SyncEngine(
      db: db,
      api: api,
      identity: identity,
      notifications: notif,
      profile: () => const Profile(displayName: 'Me'),
    );
    result = await handleNotificationAction(
      db: db,
      api: api,
      identity: identity,
      notifications: notif,
      actionId: NotificationService.actionReply,
      chatId: room,
      input: '  on my way  ',
      syncOverride: engine,
    );
    expect(result, anyOf('reply-queued', 'reply-sent'));
    final msgs = await db.messages(room);
    expect(msgs.single.body, 'on my way');
    expect(msgs.single.mine, isTrue);
    await db.close();
  });

  test('rooms helper accepts only real rooms', () {
    expect(Rooms.isValid('saved'), isFalse);
    expect(Rooms.isValid('gc-abcdefghij'), isTrue);
  });
}

class _RegApi extends ApiClient {
  List<String>? lastRooms;
  List<String>? lastMuted;
  int calls = 0;
  bool pubStored = true;
  @override
  Future<PushRegistrationResult> registerPushToken(
    String token,
    String deviceId, {
    List<String> rooms = const [],
    List<String> muted = const [],
    String? pubkey,
    Map<String, dynamic>? proof,
    String platform = 'android',
    String targetKind = 'token',
  }) async {
    calls++;
    lastRooms = rooms;
    lastMuted = muted;
    return PushRegistrationResult(
      ok: true,
      rooms: rooms.length,
      proofVerified: pubStored,
      pubStored: pubStored,
      fcmConfigured: true,
    );
  }
}

class _RegGateway implements MessagingGateway {
  @override
  Future<void> initialize() async {}
  @override
  void onBackground() {}
  @override
  Future<bool> isSupported() async => true;
  @override
  Future<String> authorizationStatus() async => 'authorized';
  @override
  Future<void> requestPermission() async {}
  @override
  Future<void> register() async {}
  @override
  Future<String?> getToken() async => 'tok-reg';
  @override
  Stream<String> get onRegistered => const Stream.empty();
  @override
  Stream<String> get onTokenRefresh => const Stream.empty();
  @override
  Stream<WakeEvent> get onWakeRoom => const Stream.empty();
  @override
  Future<WakeEvent?> initialWake() async => null;
}
