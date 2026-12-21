import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/fcm_service.dart';
import 'package:x_group_app/data/hardening.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/transport/envelope.dart';
import 'package:x_group_app/data/transport/sync_engine.dart';
import 'package:x_group_app/data/wake_service.dart';

class FakeNotifications extends NotificationService {
  final shown = <(String, String, String, bool)>[]; // id,title,body,actions
  final digests = <(String, List<String>)>[];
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
    shown.add((chatId, title, showPreview ? body : 'New message', actions));
  }

  @override
  Future<void> showDigest({
    required String chatId,
    required String title,
    required List<String> lines,
    int badgeCount = 0,
    bool actions = true,
  }) async {
    digests.add((chatId, lines));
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

class _Gateway implements MessagingGateway {
  _Gateway({this.status = 'notDetermined'});
  String? token = 'tok-1';
  String status;
  int permissionRequests = 0;
  final tokenStream = StreamController<String>.broadcast();
  @override
  Future<void> initialize() async {}
  @override
  void onBackground() {}
  @override
  Future<bool> isSupported() async => true;
  @override
  Future<String> authorizationStatus() async => status;
  @override
  Future<void> requestPermission() async {
    permissionRequests++;
    status = 'authorized';
  }

  @override
  Future<void> register() async {}
  @override
  Future<String?> getToken() async => token;
  @override
  // tokenStream models onTokenRefresh (legacy tokens);
  // onRegistered delivers FIDs and must not rotate the token.
  Stream<String> get onRegistered => const Stream.empty();
  @override
  Stream<String> get onTokenRefresh => tokenStream.stream;
  @override
  Stream<WakeEvent> get onWakeRoom => const Stream.empty();
  @override
  Future<WakeEvent?> initialWake() async => null;
}

/// Registration double: proof registrations fail (stale proof),
/// proof-less succeed with one full room.
class _ProofApi extends ApiClient {
  int calls = 0;
  Map<String, dynamic>? lastProof;
  bool failAll = false;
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
    lastProof = proof;
    if (failAll) {
      return const PushRegistrationResult(ok: false, error: 'offline');
    }
    if (proof != null) {
      return const PushRegistrationResult(
        ok: false,
        error: 'stale_proof: proof is not fresh',
      );
    }
    return PushRegistrationResult(
      ok: true,
      rooms: rooms.length,
      pubStored: false,
      fcmConfigured: true,
      fullRooms: rooms.isEmpty ? const [] : [rooms.first],
    );
  }

  @override
  Future<bool> unregisterPushToken(String token) async => true;
}

class _ClockApi extends _ProofApi {
  @override
  ClockSkew? get clockSkew => ClockSkew();
  @override
  int serverNowMs() => DateTime.now().millisecondsSinceEpoch + 10 * 60 * 1000;
}

class _SlowEngine extends SyncEngine {
  _SlowEngine({
    required super.db,
    required super.api,
    required super.identity,
    required super.notifications,
    required super.profile,
    this.delay = Duration.zero,
    this.alerts = 0,
  });
  final Duration delay;
  final int alerts;
  @override
  Future<int> wakeRoom(String room) async {
    // Filing posts its alert (and counts it) before the pull
    // as a whole finishes — that is the double-alert window.
    wakeAlertCount = alerts;
    await Future<void>.delayed(delay);
    return 0;
  }
}

Future<Map<String, dynamic>> signedPlain(
  IdentityService sender,
  String room,
  Message message,
) async {
  final event = await Envelope.signedEvent(
    secret: sender.secret,
    room: room,
    object: Envelope.plainText(
      message: message,
      fromId: sender.deviceId!,
      name: message.sender,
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

  test('fetchToken/tryInit/register never request permission', () async {
    final gw = _Gateway();
    final svc = FcmPushService(
      api: _ProofApi(),
      deviceId: () => 'dev1',
      onWake: (_) async {},
      rooms: () => (rooms: <String>[], muted: <String>[]),
      gateway: gw,
    );
    await svc.tryInit();
    await svc.register();
    await svc.fetchToken();
    expect(gw.permissionRequests, 0);
    expect(svc.authorizationStatus, 'notDetermined');
    // Explicit ask (flow/settings) is the only prompt path.
    await svc.requestPermission();
    expect(gw.permissionRequests, 1);
    expect(svc.authorizationStatus, 'authorized');
  });

  test('proof failure retries without proof; honest diagnostics', () async {
    final api = _ProofApi();
    final svc = FcmPushService(
      api: api,
      deviceId: () => 'dev1',
      onWake: (_) async {},
      rooms: () => (rooms: ['gc-abcdefghij'], muted: <String>[]),
      secret: () => List<int>.filled(32, 7),
      pubkey: () => 'a' * 64,
      gateway: _Gateway(status: 'authorized'),
    );
    await svc.tryInit();
    await Future<void>.delayed(Duration.zero);
    expect(api.calls, 2, reason: 'proof attempt + proof-less retry');
    expect(api.lastProof, isNull);
    expect(svc.serverRooms, 1, reason: 'server-confirmed count');
    expect(svc.serverFullRooms, 1);
    expect(svc.lastRegistrationOk, isFalse);
    expect(svc.lastRegistrationError, contains('first-contact'));
    expect(svc.lastProofError, contains('stale_proof'));
    expect(svc.nextRetryAt, isNotNull);
    final lines = svc.diagnosticsLines().join('\n');
    expect(lines, contains('Rooms confirmed by server: 1'));
    expect(lines, contains('full at 5,000'));
    expect(lines, isNot(contains('gc-abcdefghij')), reason: 'no room ids');
  });

  test('proof signs at server-adjusted time when offset known', () async {
    final recording = _RecordingClockApi();
    final svc = FcmPushService(
      api: recording,
      deviceId: () => 'dev1',
      onWake: (_) async {},
      rooms: () => (rooms: <String>[], muted: <String>[]),
      secret: () => List<int>.filled(32, 7),
      pubkey: () => 'a' * 64,
      gateway: _Gateway(status: 'authorized'),
    );
    await svc.tryInit();
    await Future<void>.delayed(Duration.zero);
    final created = recording.proofs.first?['created_at'] as int;
    final localSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    expect(created - localSec, inInclusiveRange(590, 610));
  });

  test('token rotation clears stale registration ok + retries', () async {
    final api = _ProofApi();
    final gw = _Gateway(status: 'authorized');
    final svc = FcmPushService(
      api: api,
      deviceId: () => 'dev1',
      onWake: (_) async {},
      rooms: () => (rooms: <String>[], muted: <String>[]),
      gateway: gw,
    );
    await svc.tryInit();
    await Future<void>.delayed(Duration.zero);
    expect(svc.lastRegistrationOk, isTrue);
    expect(svc.serverRooms, 0);
    api.failAll = true;
    gw.tokenStream.add('tok-2');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(svc.tokenPresent, isTrue);
    expect(svc.lastRegistrationOk, isFalse, reason: 'not stale true');
    expect(svc.serverRooms, isNull);
    expect(svc.nextRetryAt, isNotNull, reason: 'retry scheduled');
  });

  test('shade actions: 3 visible, mute 1h, none for home/saved', () {
    final actions = NotificationService.shadeActions('gc-abcdefghij');
    expect(actions.map((a) => a.id), [
      NotificationService.actionReply,
      NotificationService.actionMarkRead,
      NotificationService.actionMute1h,
    ]);
    expect(
      NotificationService.shadeActions(NotificationService.homePayload),
      isEmpty,
    );
    expect(NotificationService.shadeActions('saved'), isEmpty);
    expect(
      NotificationService.muteDurationFor(NotificationService.actionMute8h),
      const Duration(hours: 8),
    );
    expect(
      NotificationService.muteDurationFor(NotificationService.actionMute),
      isNull,
    );
  });

  test('applySoundVibrate drives real channel description', () {
    final n = NotificationService()
      ..applySoundVibrate(sound: false, vibrate: true);
    expect(n.activeChannelId, 'messages_v2_v');
    expect(n.channelDescription, contains('sound off'));
    expect(n.channelDescription, contains('vibrate on'));
  });

  test('grouped lines encode/decode: cap, expiry, garbage', () {
    final now = DateTime.now().millisecondsSinceEpoch;
    final lines = [
      for (var i = 0; i < 7; i++) ('Asha', 'msg $i', now + i),
      ('Old', 'stale', now - 90000000),
    ];
    final decoded = NotificationService.decodeLines(
      NotificationService.encodeLines(lines),
      nowMs: now + 10,
    );
    expect(decoded, hasLength(5));
    expect(decoded.last.$2, 'msg 6');
    expect(NotificationService.decodeLines('not json'), isEmpty);
    expect(NotificationService.decodeLines(null), isEmpty);
  });

  group('wake + actions', () {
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
    });
    tearDown(() => db.close());

    SyncEngine engine() => SyncEngine(
      db: db,
      api: api,
      identity: me,
      notifications: notif,
      profile: () => const Profile(displayName: 'Me'),
    );

    test('locked chat pull-failure fallback: generic, no actions', () async {
      await db.upsertChat(
        const Chat(
          id: room,
          kind: ChatKind.group,
          title: 'Secret Family',
          lockedChat: true,
        ),
      );
      api.fail = true;
      final result = await handlePushWake(
        db: db,
        api: api,
        identity: me,
        notifications: notif,
        room: room,
        syncOverride: engine(),
      );
      expect(result.outcome, 'pull-failed-generic');
      expect(notif.shown.single.$2, 'X Group');
      expect(notif.shown.single.$3, 'New message');
      expect(notif.shown.single.$4, isFalse, reason: 'no shade actions');
      expect(result.describe(), isNot(contains(room)));
    });

    test('invalid room alerts to Home payload, no actions', () async {
      final result = await handlePushWake(
        db: db,
        api: api,
        identity: me,
        notifications: notif,
        room: 'bogus',
        syncOverride: engine(),
      );
      expect(result.outcome, 'invalid-room');
      expect(notif.shown.single.$1, NotificationService.homePayload);
      expect(notif.shown.single.$4, isFalse);
    });

    test('stale lastPullOk reset: no-pull wake still generics', () async {
      await db.upsertChat(
        const Chat(id: room, kind: ChatKind.group, title: 'Family'),
      );
      final eng = _SlowEngine(
        db: db,
        api: api,
        identity: me,
        notifications: notif,
        profile: () => const Profile(displayName: 'Me'),
      )..lastPullOk = true;
      final result = await handlePushWake(
        db: db,
        api: api,
        identity: me,
        notifications: notif,
        room: room,
        syncOverride: eng,
      );
      expect(result.outcome, 'pull-failed-generic');
      expect(notif.shown, hasLength(1));
    });

    test('budget timeout after filing alert: no double generic', () async {
      await db.upsertChat(
        const Chat(id: room, kind: ChatKind.group, title: 'Family'),
      );
      final eng = _SlowEngine(
        db: db,
        api: api,
        identity: me,
        notifications: notif,
        profile: () => const Profile(displayName: 'Me'),
        delay: const Duration(milliseconds: 300),
        alerts: 1,
      );
      final result = await handlePushWake(
        db: db,
        api: api,
        identity: me,
        notifications: notif,
        room: room,
        syncOverride: eng,
        budget: const Duration(milliseconds: 50),
      );
      expect(result.outcome, 'notified');
      expect(notif.shown, isEmpty, reason: 'filing alert already posted');
    });

    test('digest setting honoured in wake isolate, flushed', () async {
      await db.setSetting('digest_notifications', '1');
      await db.upsertChat(
        const Chat(id: room, kind: ChatKind.group, title: 'Family'),
      );
      final now = DateTime.now().millisecondsSinceEpoch;
      api.events = [
        for (var i = 0; i < 2; i++)
          await signedPlain(
            sender,
            room,
            Message(
              id: 'dg-$i',
              chatId: room,
              sender: 'Asha',
              body: 'burst $i',
              createdAt: now + i,
            ),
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
      expect(result.outcome, 'notified');
      // Pull coalescing keeps the latest message; the wake
      // flush posts it now instead of leaving a 60s digest
      // timer to die with the isolate.
      expect(notif.shown.length + notif.digests.length, 1);
      expect(notif.shown.single.$3, contains('burst 1'));
    });

    test('smart toggle keys read in wake (mentions-only off)', () async {
      await db.setSetting('mentions_only_large_groups', '0');
      await db.upsertChat(
        const Chat(id: room, kind: ChatKind.group, title: 'Family'),
      );
      final eng = engine();
      await handlePushWake(
        db: db,
        api: api,
        identity: me,
        notifications: notif,
        room: room,
        syncOverride: eng,
      );
      expect(eng.mentionsOnlyLargeGroups, isFalse);
    });

    test('locked chat shade actions refused', () async {
      await db.upsertChat(
        const Chat(
          id: room,
          kind: ChatKind.group,
          title: 'Secret',
          lockedChat: true,
          unread: 2,
        ),
      );
      for (final action in [
        NotificationService.actionReply,
        NotificationService.actionMarkRead,
        NotificationService.actionMute1h,
      ]) {
        final r = await handleNotificationAction(
          db: db,
          api: api,
          identity: me,
          notifications: notif,
          actionId: action,
          chatId: room,
          input: 'hi',
          syncOverride: engine(),
        );
        expect(r, 'locked-chat');
      }
      expect(await db.messages(room), isEmpty);
      expect((await db.chat(room))!.unread, 2);
      expect((await db.chat(room))!.muted, isFalse);
    });

    test('unknown chat reply queues, never lost', () async {
      const dm = 'dm-aaaaaaaaaaaaaaaaaaaaaaaa-bbbbbbbbbbbbbbbbbbbbbbbb';
      final r = await handleNotificationAction(
        db: db,
        api: api,
        identity: me,
        notifications: notif,
        actionId: NotificationService.actionReply,
        chatId: dm,
        input: 'first reply',
        syncOverride: engine(),
      );
      expect(r, anyOf('reply-queued', 'reply-sent'));
      expect(await db.chat(dm), isNotNull);
      expect((await db.messages(dm)).single.body, 'first reply');
    });

    test('unknown chat mark-read/mute honest; invalid id refused', () async {
      var r = await handleNotificationAction(
        db: db,
        api: api,
        identity: me,
        notifications: notif,
        actionId: NotificationService.actionMarkRead,
        chatId: room,
      );
      expect(r, 'unknown-chat-read-cleared');
      r = await handleNotificationAction(
        db: db,
        api: api,
        identity: me,
        notifications: notif,
        actionId: NotificationService.actionMute1h,
        chatId: room,
      );
      expect(r, 'muted');
      expect((await db.chat(room))!.muted, isTrue);
      final until = int.parse((await db.setting(muteUntilKey(room)))!);
      final delta = until - DateTime.now().millisecondsSinceEpoch;
      expect(delta, inInclusiveRange(3500000, 3600000));
      r = await handleNotificationAction(
        db: db,
        api: api,
        identity: me,
        notifications: notif,
        actionId: NotificationService.actionReply,
        chatId: NotificationService.homePayload,
        input: 'hi',
      );
      expect(r, 'unknown-chat');
    });

    test('timed mute expiry heals in wake path', () async {
      await db.upsertChat(
        const Chat(
          id: room,
          kind: ChatKind.group,
          title: 'Family',
          muted: true,
        ),
      );
      await db.setSetting(
        muteUntilKey(room),
        '${DateTime.now().millisecondsSinceEpoch - 1000}',
      );
      final chat = await db.chat(room);
      expect(await isMutedNow(db, chat!), isFalse);
      expect((await db.chat(room))!.muted, isFalse);
      // Always-mute (no expiry) stays muted.
      await db.upsertChat(chat.copyWith(muted: true));
      expect(await isMutedNow(db, (await db.chat(room))!), isTrue);
    });

    test('mute 8h / always via action handler', () async {
      await db.upsertChat(
        const Chat(id: room, kind: ChatKind.group, title: 'Family'),
      );
      var r = await handleNotificationAction(
        db: db,
        api: api,
        identity: me,
        notifications: notif,
        actionId: NotificationService.actionMute8h,
        chatId: room,
      );
      expect(r, 'muted');
      final until = int.parse((await db.setting(muteUntilKey(room)))!);
      final delta = until - DateTime.now().millisecondsSinceEpoch;
      expect(delta, inInclusiveRange(8 * 3600000 - 60000, 8 * 3600000));
      r = await handleNotificationAction(
        db: db,
        api: api,
        identity: me,
        notifications: notif,
        actionId: NotificationService.actionMute,
        chatId: room,
      );
      expect(r, 'muted');
      expect(await db.setting(muteUntilKey(room)), isNull);
    });

    test('grouped lines persist via DB settings across isolates', () async {
      final n1 = NotificationService();
      wireLineStore(db, n1);
      await n1.saveLines!(room, [('Family · Asha', 'hello', 123)]);
      // Fresh isolate: new service instance, same DB.
      final n2 = NotificationService();
      wireLineStore(db, n2);
      final loaded = await n2.loadLines!(room);
      // 123 is >24h old relative to now: dropped honestly.
      expect(loaded, isEmpty);
      final now = DateTime.now().millisecondsSinceEpoch;
      await n1.saveLines!(room, [('Family · Asha', 'hello', now)]);
      expect((await n2.loadLines!(room)).single.$2, 'hello');
      await n2.saveLines!(room, const []);
      expect(await db.setting('notif_lines:$room'), isNull);
    });
  });
}

class _RecordingClockApi extends _ClockApi {
  final proofs = <Map<String, dynamic>?>[];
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
    proofs.add(proof);
    return super.registerPushToken(
      token,
      deviceId,
      rooms: rooms,
      muted: muted,
      pubkey: pubkey,
      proof: proof,
      platform: platform,
    );
  }
}
