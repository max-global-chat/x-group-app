import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/fcm_service.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/transport/sync_engine.dart';
import 'package:x_group_app/data/wake_service.dart';

/// Regression suite for the 21 Dec closed-app wake root cause:
/// firebase_messaging 17 register()/onRegistered deliver a
/// Firebase Installation ID (FID), getToken()/onTokenRefresh a
/// legacy registration token. Conflating them left the FID as
/// the only server row, sent as message.token, while
/// diagnostics said "token yes, registered yes" and every
/// closed-app wake died. Plus: explicit register must force a
/// server registration (wiped/dead-deleted row heal), a queued
/// wake retry landing after read must not re-alert, permission
/// denial must be named in the wake outcome, and the wake
/// isolate must never mint an identity.

class _Api extends ApiClient {
  final registrations = <(String, String)>[]; // (value, kind)
  final unregistered = <String>[];

  /// Echo the stored kind like the staged server; null models
  /// an old server that does not know targetKind.
  bool echoKind = true;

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
    registrations.add((token, targetKind));
    return PushRegistrationResult(
      ok: true,
      rooms: rooms.length,
      proofVerified: true,
      pubStored: true,
      fcmConfigured: true,
      targetKind: echoKind ? targetKind : null,
    );
  }

  @override
  Future<bool> unregisterPushToken(String token) async {
    unregistered.add(token);
    return true;
  }
}

class _Gateway implements MessagingGateway {
  _Gateway({this.token});
  String? token;
  final fidStream = StreamController<String>.broadcast();
  final tokenStream = StreamController<String>.broadcast();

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
  Future<String?> getToken() async => token;
  @override
  Stream<String> get onRegistered => fidStream.stream;
  @override
  Stream<String> get onTokenRefresh => tokenStream.stream;
  @override
  Stream<WakeEvent> get onWakeRoom => const Stream.empty();
  @override
  Future<WakeEvent?> initialWake() async => null;
}

FcmPushService _svc(_Api api, _Gateway gw) => FcmPushService(
  api: api,
  deviceId: () => 'dev1',
  onWake: (_) async {},
  rooms: () => (rooms: <String>[], muted: <String>[]),
  gateway: gw,
);

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 30));

class _FakeSecureStorage extends FlutterSecureStorage {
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

class _FakeNotifications extends NotificationService {
  _FakeNotifications({this.enabled = true});
  final bool enabled;
  final shown = <String>[];
  @override
  Future<void> init() async {}
  @override
  Future<bool> areEnabled() async => enabled;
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
    shown.add(chatId);
  }
}

class _FailApi extends ApiClient {
  @override
  Future<(List<Map<String, dynamic>>, int)> pullMessages({
    required String room,
    required int since,
    int limit = 100,
    String? pubkey,
  }) async => throw ApiException('offline');
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('FID arriving after the token never replaces it', () async {
    final api = _Api();
    final gw = _Gateway(token: 'legacy-token-value');
    final svc = _svc(api, gw);
    await svc.tryInit();
    await _settle();
    expect(svc.targetKind, 'token');
    // The register() callback races getToken and lands late —
    // exactly the order that used to unregister the real token
    // and leave only the FID row server-side.
    gw.fidStream.add('fid-value-1234567890');
    await _settle();
    expect(svc.token, 'legacy-token-value');
    expect(svc.targetKind, 'token');
    expect(api.unregistered, isEmpty);
    expect(api.registrations.last, ('legacy-token-value', 'token'));
    expect(svc.lastRegistrationOk, isTrue);
    expect(svc.serverTargetKind, 'token');
  });

  test('token arriving after an FID replaces it, typed', () async {
    final api = _Api();
    final gw = _Gateway(token: null);
    final svc = _svc(api, gw);
    await svc.tryInit();
    gw.fidStream.add('fid-value-1234567890');
    await _settle();
    expect(svc.targetKind, 'fid');
    expect(api.registrations.last, ('fid-value-1234567890', 'fid'));
    gw.tokenStream.add('legacy-token-value');
    await _settle();
    expect(svc.token, 'legacy-token-value');
    expect(svc.targetKind, 'token');
    expect(api.unregistered, ['fid-value-1234567890']);
    expect(api.registrations.last, ('legacy-token-value', 'token'));
  });

  test('FID-only target registers as fid; diagnostics exact', () async {
    final api = _Api();
    final gw = _Gateway(token: null);
    final svc = _svc(api, gw);
    await svc.tryInit();
    gw.fidStream.add('fid-value-1234567890');
    await _settle();
    expect(svc.lastRegistrationOk, isTrue);
    expect(svc.lastTokenError, isNull);
    final lines = svc.diagnosticsLines();
    expect(lines, contains('FCM target on this phone: yes (fid)'));
    expect(lines, contains('Server target kind: fid'));
  });

  test('FID on an old server is a partial failure, retrying', () async {
    final api = _Api()..echoKind = false;
    final gw = _Gateway(token: null);
    final svc = _svc(api, gw);
    await svc.tryInit();
    gw.fidStream.add('fid-value-1234567890');
    await _settle();
    expect(svc.lastRegistrationOk, isFalse);
    expect(
      svc.lastRegistrationError,
      contains('did not confirm FID target storage'),
    );
    expect(svc.nextRetryAt, isNotNull);
    expect(
      svc.diagnosticsLines(),
      contains('Server target kind: unknown — old server, update pending'),
    );
  });

  test('explicit register forces; refresh stays deduped', () async {
    final api = _Api();
    final gw = _Gateway(token: 'legacy-token-value');
    final svc = _svc(api, gw);
    await svc.tryInit();
    await _settle();
    final afterInit = api.registrations.length;
    expect(afterInit, greaterThan(0));
    // Chat-list churn path: deduped, no API hit.
    await svc.refreshRegistration();
    expect(api.registrations.length, afterInit);
    // Diagnostics refresh / permission flow / restore path:
    // must hit the server even though nothing changed locally,
    // or a wiped/dead-deleted server row never heals.
    await svc.register();
    expect(api.registrations.length, afterInit + 1);
  });

  group('wake repeats + permission + identity', () {
    late AppDatabase db;
    late IdentityService me;
    const room = 'gc-abcdefghij';

    setUp(() async {
      db = await AppDatabase.open(
        path: inMemoryDatabasePath,
        singleInstance: false,
      );
      me = IdentityService(_FakeSecureStorage());
      await me.ensureIdentity();
      await db.upsertChat(
        const Chat(id: room, kind: ChatKind.group, title: 'Family'),
      );
    });
    tearDown(() => db.close());

    SyncEngine engine(NotificationService notif) => SyncEngine(
      db: db,
      api: _FailApi(),
      identity: me,
      notifications: notif,
      profile: () => const Profile(displayName: 'Me'),
    );

    test('queued wake after read does not re-alert on pull fail', () async {
      await db.insertIncoming(
        Message(
          id: 'msg-read-1',
          chatId: room,
          sender: 'Asha',
          body: 'hi',
          createdAt: DateTime.now().millisecondsSinceEpoch,
          mine: false,
          status: MessageStatus.sent,
        ),
        countUnread: false,
      );
      final notif = _FakeNotifications();
      final result = await handlePushWake(
        db: db,
        api: _FailApi(),
        identity: me,
        notifications: notif,
        room: room,
        messageId: 'msg-read-1',
        syncOverride: engine(notif),
      );
      expect(result.outcome, 'already-read');
      expect(notif.shown, isEmpty);
    });

    test('unknown message id still generics on pull fail', () async {
      final notif = _FakeNotifications();
      final result = await handlePushWake(
        db: db,
        api: _FailApi(),
        identity: me,
        notifications: notif,
        room: room,
        messageId: 'msg-new-1',
        syncOverride: engine(notif),
      );
      expect(result.outcome, 'pull-failed-generic');
      expect(notif.shown, [room]);
    });

    test('permission denied is the named wake outcome', () async {
      final notif = _FakeNotifications(enabled: false);
      final result = await handlePushWake(
        db: db,
        api: _FailApi(),
        identity: me,
        notifications: notif,
        room: room,
        messageId: 'msg-new-2',
        syncOverride: engine(notif),
      );
      expect(result.outcome, 'permission-denied');
      expect(result.describe(), contains('permission-denied'));
    });

    test('wake isolate never mints an identity', () async {
      final storage = _FakeSecureStorage();
      final nobody = IdentityService(storage);
      final notif = _FakeNotifications();
      final result = await handlePushWake(
        db: db,
        api: _FailApi(),
        identity: nobody,
        notifications: notif,
        room: room,
        syncOverride: SyncEngine(
          db: db,
          api: _FailApi(),
          identity: nobody,
          notifications: notif,
          profile: () => const Profile(displayName: 'Me'),
        ),
      );
      expect(result.outcome, 'error');
      expect(notif.shown, [room], reason: 'generic alert still posts');
      expect(storage.map, isEmpty, reason: 'no identity was created');
      expect(await nobody.hasStoredIdentity(), isFalse);
    });
  });
}
