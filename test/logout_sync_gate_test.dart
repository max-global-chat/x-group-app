import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/fcm_service.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/wake_service.dart';
import 'package:x_group_app/data/transport/envelope.dart';
import 'package:x_group_app/data/transport/mqtt_transport.dart';
import 'package:x_group_app/data/transport/secp256k1.dart';
import 'package:x_group_app/data/transport/sync_engine.dart';

class FakeNotifications extends NotificationService {
  final shown = <String>[];
  final cancelled = <String>[];
  final badges = <int>[];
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
  }) async => shown.add(chatId);
  @override
  Future<void> cancelForChat(String chatId) async => cancelled.add(chatId);
  @override
  Future<void> setBadge(int count) async => badges.add(count);
}

class FakeMqtt implements MqttTransport {
  final controller =
      StreamController<(String, String, Map<String, dynamic>)>.broadcast();
  final published = <(String, String)>[];
  @override
  Stream<(String, String, Map<String, dynamic>)> get inbound =>
      controller.stream;
  @override
  bool get connected => false;
  @override
  Future<void> connect(List<String> rooms) async {}
  @override
  Future<void> subscribeRooms(List<String> rooms) async {}
  @override
  Future<bool> publish(
    String room,
    Map<String, dynamic> object, {
    String channel = 'messages',
    bool retain = false,
  }) async {
    published.add((room, channel));
    return true;
  }

  @override
  Future<bool> publishChannel(
    String room,
    String channel,
    Map<String, dynamic> object,
  ) => publish(room, object, channel: channel);
  @override
  Future<void> subscribeInbox(String myPub24) async {}
  @override
  Future<bool> publishTopic(String topic, Map<String, dynamic> object) async =>
      true;
  @override
  set onConnected(void Function()? callback) {}
  @override
  Future<void> dispose() => controller.close();
}

/// Decrypts only the ids in [inners]; throws for [throwIds]
/// (a poison placeholder), null (still pending) otherwise.
class FakeCrypto implements CryptoService {
  final inners = <String, Map<String, dynamic>>{};
  final throwIds = <String>{};
  int decryptCalls = 0;
  @override
  bool get isReady => true;
  @override
  bool get isSignalBacked => false;
  @override
  Future<bool> init() async => true;
  @override
  Future<bool> publishBundle(String room) async => true;
  @override
  Future<String> ingestBundle(String room, Map<String, dynamic> event) async =>
      'ok';
  @override
  Future<String> ingestKeyDist(
    String room,
    Map<String, dynamic> object, {
    String? authorPubkey,
  }) async => 'ok';
  @override
  Future<String> ingestKeyReq(String room, Map<String, dynamic> event) async =>
      'ok';
  @override
  Future<bool> requestKeys(
    String room,
    String senderPub, {
    String? dist,
  }) async => true;
  @override
  Future<Map<String, dynamic>?> encryptObject(
    String room,
    Map<String, dynamic> object,
  ) async => null;
  @override
  Future<Map<String, dynamic>?> decryptEnvelope(
    String room,
    Map<String, dynamic> envelope,
  ) async {
    decryptCalls++;
    final id = envelope['id'];
    if (throwIds.contains(id)) throw StateError('poison envelope');
    return inners[id];
  }

  @override
  Future<List<String>> knownMembers(String room) async => const [];
  @override
  Future<void> purgeRoomMember(
    String room, {
    String? pubkey,
    String? deviceId,
  }) async {}
}

Future<(AppDatabase, IdentityService)> makeDbIdentity() async {
  FlutterSecureStorage.setMockInitialValues({});
  final db = await AppDatabase.open(
    path: inMemoryDatabasePath,
    singleInstance: false,
  );
  final identity = IdentityService();
  await identity.ensureIdentity();
  return (db, identity);
}

SyncEngine makeEngine(
  AppDatabase db,
  IdentityService identity,
  FakeNotifications notif, {
  ApiClient? api,
  FakeCrypto? crypto,
  FakeMqtt? mqtt,
}) => SyncEngine(
  db: db,
  api:
      api ??
      ApiClient(
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({'ok': true, 'messages': [], 'next': 0}),
            200,
          ),
        ),
      ),
  identity: identity,
  notifications: notif,
  profile: () => const Profile(displayName: 'Bala', username: 'bala1'),
  mqtt: mqtt ?? FakeMqtt(),
  crypto: crypto ?? FakeCrypto(),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('sender @username survives copyWith and media envelope', () {
    const message = Message(
      id: 'm1',
      chatId: 'gc-abcdefghij',
      sender: 'Asha',
      senderUsername: 'asha1',
      body: 'photo',
      createdAt: 1700000000000,
      mine: false,
      mediaName: 'a.jpg',
      mediaType: 'image/jpeg',
      mediaSize: 10,
    );
    expect(message.copyWith(mediaPath: '/tmp/a.jpg').senderUsername, 'asha1');
    expect(message.copyWith(senderUsername: 'asha2').senderUsername, 'asha2');

    final object = Envelope.plainMedia(
      message: message,
      fromId: 'dev1',
      name: 'Asha',
      username: 'asha1',
      dataUrl: 'data:image/jpeg;base64,AAAA',
    );
    expect(object['username'], 'asha1');
    final inbound = Envelope.parseObject(
      object,
      room: 'gc-abcdefghij',
      myPubkey: 'a' * 64,
      myDeviceId: 'me',
      authorPubkey: 'b' * 64,
    );
    expect(inbound!.message.senderUsername, 'asha1');
    expect(inbound.senderUsername, 'asha1');
  });

  test('poison wire shapes degrade, never throw', () {
    final inbound = Envelope.parseObject(
      {
        'id': 'm-poison',
        'type': 'image',
        'text': 42,
        'name': {'x': 1},
        'username': 123,
        'fromId': ['dev'],
        'fileName': {'bad': true},
        'fileType': 7,
        'fileSize': 'big',
        'ts': 'now',
      },
      room: 'gc-abcdefghij',
      myPubkey: 'a' * 64,
      myDeviceId: 'me',
      authorPubkey: 'b' * 64,
    );
    expect(inbound, isNotNull);
    expect(inbound!.message.senderUsername, isNull);
    expect(inbound.message.mediaName, 'file');

    final locked = Envelope.parseObject(
      {
        'v': 2,
        'enc': 1,
        'id': 'm-locked',
        'from': 'b' * 64,
        'dist': {'bad': true},
        'skm': 99,
        'fromId': 5,
        'username': '@asha1',
        'room': 'gc-abcdefghij',
        'ts': 1700000000000,
      },
      room: 'gc-abcdefghij',
      myPubkey: 'a' * 64,
      myDeviceId: 'me',
    );
    expect(locked!.message.locked, isTrue);
    expect(locked.message.envelopeSkm, isNull);
    expect(locked.message.senderUsername, 'asha1');
  });

  test('unlockMessage writes and preserves sender @username', () async {
    final (db, _) = await makeDbIdentity();
    const room = 'gc-abcdefghij';
    await db.upsertChat(const Chat(id: room, kind: ChatKind.group, title: 'F'));
    await db.insertIncoming(
      const Message(
        id: 'm1',
        chatId: room,
        sender: 'X Group user',
        senderUsername: 'asha1',
        body: Message.pendingBody,
        createdAt: 1000,
        mine: false,
        locked: true,
        envelopeSkm: 'AAAA',
      ),
      countUnread: false,
    );
    // Inner without a username (older media envelope) must not
    // erase the filed one.
    await db.unlockMessage(
      const Message(
        id: 'm1',
        chatId: room,
        sender: 'Asha',
        body: 'hello',
        createdAt: 1000,
        mine: false,
      ),
    );
    expect((await db.messageById('m1'))!.senderUsername, 'asha1');
    await db.close();
  });

  test('pullRoom isolates a poison event and advances cursor', () async {
    final (db, identity) = await makeDbIdentity();
    const room = 'gc-abcdefghij';
    await db.upsertChat(const Chat(id: room, kind: ChatKind.group, title: 'F'));
    final senderSecret = Secp256k1.generateSecret();
    final senderPub = Secp256k1.publicKeyHex(senderSecret);
    Map<String, dynamic> envelope(String id) => {
      'v': 2,
      'enc': 1,
      'id': id,
      'from': senderPub,
      'dist': 'dist-1',
      'room': room,
      'skm': 'AAAA',
      'ts': DateTime.now().millisecondsSinceEpoch,
      'push': 1,
    };
    final poison = await Envelope.signedEvent(
      secret: senderSecret,
      room: room,
      object: envelope('msg-poison'),
    );
    final good = await Envelope.signedEvent(
      secret: senderSecret,
      room: room,
      object: envelope('msg-good'),
    );
    var pulls = 0;
    final api = ApiClient(
      client: MockClient((request) async {
        if (request.url.path.endsWith('/messages') && request.method == 'GET') {
          pulls++;
          final since = int.parse(request.url.queryParameters['since']!);
          return http.Response(
            jsonEncode({
              'ok': true,
              'messages': since >= 42 ? [] : [poison.toJson(), good.toJson()],
              'next': 42,
            }),
            200,
          );
        }
        return http.Response('{"ok":true}', 200);
      }),
    );
    final crypto = FakeCrypto()
      ..throwIds.add('msg-poison')
      ..inners['msg-good'] = {
        'v': 1,
        'id': 'msg-good',
        'type': 'text',
        'text': 'after poison',
        'name': 'Asha',
        'username': 'asha1',
        'fromId': 'dev-asha',
        'ts': DateTime.now().millisecondsSinceEpoch,
        '_room': room,
      };
    final notif = FakeNotifications();
    final engine = makeEngine(db, identity, notif, api: api, crypto: crypto);

    expect(await engine.pullRoom(room), isTrue);
    final filed = await db.messageById('msg-good');
    expect(filed, isNotNull, reason: 'good event after poison still files');
    expect(filed!.body, 'after poison');
    expect(filed.senderUsername, 'asha1');
    expect(await db.setting('sync_cursor:$room'), '42');
    expect(engine.lastPullOk, isTrue);

    // Cursor moved past the poison: a second pull does not
    // reprocess (or re-throw on) it.
    final callsBefore = crypto.decryptCalls;
    await engine.pullRoom(room);
    expect(pulls, 2);
    expect(crypto.decryptCalls, callsBefore);
    await engine.dispose();
    await db.close();
  });

  test('pending backlog over 100 still heals the newest rows', () async {
    final (db, identity) = await makeDbIdentity();
    const room = 'gc-abcdefghij';
    await db.upsertChat(const Chat(id: room, kind: ChatKind.group, title: 'F'));
    final senderPub = Secp256k1.publicKeyHex(Secp256k1.generateSecret());
    for (var i = 0; i < 105; i++) {
      await db.insertIncoming(
        Message(
          id: 'msg-$i',
          chatId: room,
          sender: 'X Group user',
          body: Message.pendingBody,
          createdAt: 1700000000000 + i,
          mine: false,
          locked: true,
          senderPubkey: senderPub,
          envelopeSkm: 'AAAA',
          envelopeDist: 'dist-1',
        ),
        countUnread: false,
      );
    }
    expect(await db.lockedCount(chatId: room), 105);
    final crypto = FakeCrypto()
      ..inners['msg-104'] = {
        'v': 1,
        'id': 'msg-104',
        'type': 'text',
        'text': 'newest unlocked',
        'name': 'Asha',
        'username': 'asha1',
        'fromId': 'dev-asha',
        'ts': 1700000000104,
        '_room': room,
      };
    final engine = makeEngine(
      db,
      identity,
      FakeNotifications(),
      crypto: crypto,
    );
    await engine.retryLocked(room: room);
    final newest = await db.messageById('msg-104');
    expect(newest!.locked, isFalse);
    expect(newest.body, 'newest unlocked');
    expect(newest.senderUsername, 'asha1');
    expect(await db.lockedCount(chatId: room), 104);
    await engine.dispose();
    await db.close();
  });

  test('signed-out gate stops sync, wake, ingest and publish', () async {
    final (db, identity) = await makeDbIdentity();
    const room = 'gc-abcdefghij';
    await db.upsertChat(const Chat(id: room, kind: ChatKind.group, title: 'F'));
    await db.setSetting('signed_out', '1');
    await db.setSetting('signed_out_explicit', '1');
    var apiCalls = 0;
    final api = ApiClient(
      client: MockClient((_) async {
        apiCalls++;
        return http.Response(
          jsonEncode({'ok': true, 'messages': [], 'next': 0}),
          200,
        );
      }),
    );
    final notif = FakeNotifications();
    final mqtt = FakeMqtt();
    final engine = makeEngine(db, identity, notif, api: api, mqtt: mqtt);

    // Fresh isolate (wake/shade) reading the DB gate.
    expect(await engine.pullRoom(room), isFalse);
    expect(engine.lastPullOk, isTrue, reason: 'no generic wake fallback');
    expect(await engine.wakeRoom(room), 0);
    await engine.syncNow();
    await engine.flushOutbox();
    await engine.healRoom(room);
    await engine.retryLocked(room: room);
    await engine.ingestObject(room, {
      'v': 1,
      'id': 'm1',
      'type': 'text',
      'text': 'hi',
      'name': 'Asha',
      'fromId': 'dev1',
      'ts': DateTime.now().millisecondsSinceEpoch,
    });
    expect(
      await engine.publishChannelBoth(room, 'presence', {'id': 'me'}),
      isFalse,
    );
    expect(apiCalls, 0, reason: 'no server pull/publish while signed out');
    expect(mqtt.published, isEmpty);
    expect(notif.shown, isEmpty);
    expect(await db.messages(room), isEmpty);

    // Re-login lifts the gate; sync runs again.
    await db.setSetting('signed_out', null);
    await db.setSetting('signed_out_explicit', null);
    await engine.resumeAfterSignIn();
    expect(engine.signedOutGate, isFalse);
    expect(apiCalls, greaterThan(0), reason: 'sync resumed after sign-in');

    // Logout in the live process gates immediately.
    await engine.stopForSignOut();
    expect(engine.signedOutGate, isTrue);
    final callsBefore = apiCalls;
    await engine.syncNow();
    expect(apiCalls, callsBefore);
    await engine.dispose();
    await db.close();
  });

  test('logout cancels alerts, unregisters push, blocks reply; '
      'email login clears signed-out', () async {
    final (db, identity) = await makeDbIdentity();
    final paths = <String>[];
    final api = ApiClient(
      client: MockClient((request) async {
        paths.add(request.url.path);
        if (request.url.path.endsWith('/auth/v2/login')) {
          return http.Response(
            jsonEncode({
              'ok': true,
              'username': 'iam_x',
              'email': 'a@example.com',
              'token': 'a' * 64,
              'refreshToken': 'b' * 64,
            }),
            200,
          );
        }
        return http.Response('{"ok":true}', 200);
      }),
    );
    final notif = FakeNotifications();
    final state = AppState(
      db: db,
      api: api,
      identity: identity,
      notifications: notif,
      enableSync: false,
    );
    await state.bootstrap();
    await state.markIdentitySetupDone();
    const room = 'gc-abcdefghij';
    await db.upsertChat(
      const Chat(id: room, kind: ChatKind.group, title: 'Family'),
    );
    await state.reloadChats();
    state.accountUsername = 'iam_x';
    state.push = FcmPushService(
      api: api,
      deviceId: () => identity.deviceId ?? '',
      onWake: (_) async {},
    )..token = 'push-token-1';

    await state.signOut();
    expect(state.signedOut, isTrue);
    expect(state.signedOutExplicit, isTrue);
    expect(state.needsIdentitySetup, isTrue);
    expect(await db.setting('signed_out_explicit'), '1');
    expect(notif.cancelled, contains(room));
    expect(notif.badges, contains(0));
    expect(
      paths.any((p) => p.endsWith('/push/unregister-device')),
      isTrue,
      reason: 'push target unregistered best-effort on logout',
    );
    expect(state.push!.registeredRooms, isEmpty);

    // Shade reply / tap-open / send / resume do nothing.
    await state.handleNotificationActionForeground(
      NotificationService.actionReply,
      room,
      'hello from shade',
    );
    expect(await db.messages(room), isEmpty);
    await state.openedChat(room);
    expect(state.openChatId, isNull);
    state.onAppResumed();
    await expectLater(
      state.sendText(state.chats.firstWhere((c) => c.id == room), 'hi'),
      throwsStateError,
    );

    // Email login clears the gate (and would resume sync).
    final outcome = await state.signInIdentifier(
      'a@example.com',
      'Correct-Horse-9',
    );
    expect(outcome, contains('Signed in'));
    expect(state.signedOut, isFalse);
    expect(state.signedOutExplicit, isFalse);
    expect(await db.setting('signed_out'), isNull);
    expect(await db.setting('signed_out_explicit'), isNull);
    expect(state.needsIdentitySetup, isFalse);
    state.dispose();
    await db.close();
  });

  test('bootstrap while signed out does not start sync or FCM', () async {
    final (db, identity) = await makeDbIdentity();
    await db.setSetting('identity_setup_done', '1');
    await db.setSetting('username', 'iam_x');
    await db.setSetting('signed_out', '1');
    await db.setSetting('signed_out_explicit', '1');
    final notif = FakeNotifications();
    final state = AppState(
      db: db,
      api: ApiClient(
        client: MockClient((_) async => http.Response('{"ok":true}', 200)),
      ),
      identity: identity,
      notifications: notif,
      enableSync: true,
    );
    await state.bootstrap();
    expect(state.signedOutExplicit, isTrue);
    expect(state.needsIdentitySetup, isTrue);
    expect(state.sync, isNotNull);
    expect(state.sync!.signedOutGate, isTrue);
    expect(state.push!.configured, isFalse, reason: 'FCM never initialised');
    expect(notif.badges, contains(0));
    state.dispose();
    await db.close();
  });

  test('wake + shade action signed-out gate: silent, no pull', () async {
    final (db, identity) = await makeDbIdentity();
    const room = 'gc-abcdefghij';
    await db.upsertChat(const Chat(id: room, kind: ChatKind.group, title: 'F'));
    await db.setSetting('signed_out', '1');
    await db.setSetting('signed_out_explicit', '1');
    var apiCalls = 0;
    final api = ApiClient(
      client: MockClient((_) async {
        apiCalls++;
        return http.Response('{"ok":true}', 200);
      }),
    );
    final notif = FakeNotifications();
    final wake = await handlePushWake(
      db: db,
      api: api,
      identity: identity,
      notifications: notif,
      room: room,
      messageId: 'm1',
    );
    expect(wake.outcome, 'signed-out');
    expect(wake.filed, 0);
    expect(
      await handleNotificationAction(
        db: db,
        api: api,
        identity: identity,
        notifications: notif,
        actionId: NotificationService.actionReply,
        chatId: room,
        input: 'hello',
      ),
      'signed-out',
    );
    expect(apiCalls, 0);
    expect(notif.shown, isEmpty);
    expect(await db.messages(room), isEmpty);
    await db.close();
  });

  test('api_client poison field types degrade, never throw', () async {
    final auth = AuthResult.fromJson({
      'username': 42,
      'token': ['x'],
      'hasRecoveryCode': 'yes',
      'bundleUpdatedAt': 'soon',
      'email': {'bad': true},
      'suggestions': 'nope',
    }, 'fallback1');
    expect(auth.username, 'fallback1');
    expect(auth.token, '');
    expect(auth.hasRecoveryCode, isNull);
    expect(auth.bundleUpdatedAt, isNull);
    expect(auth.email, isNull);
    expect(auth.usernameSuggestions, isEmpty);

    final api = ApiClient(
      client: MockClient((request) async {
        final path = request.url.path;
        if (path.endsWith('/usernames/check')) {
          return http.Response('{"available":"yes"}', 200);
        }
        if (path.endsWith('/messages') && request.method == 'POST') {
          return http.Response('{"ok":true,"id":"7"}', 200);
        }
        if (path.endsWith('/messages')) {
          return http.Response(
            '{"ok":true,"next":"9","messages":[{"id":5},{"id":"m1"}]}',
            200,
          );
        }
        if (path.endsWith('/push/register-device')) {
          return http.Response(
            '{"ok":true,"rooms":"3","fullRooms":"x","targetKind":7}',
            200,
          );
        }
        if (path.endsWith('/explore')) {
          return http.Response(
            '{"ok":true,"groups":[],"monetization":"off"}',
            200,
          );
        }
        if (path.contains('/invite/')) {
          return http.Response('{"ok":true,"group":"nope"}', 200);
        }
        if (path.endsWith('/auth/v2/availability')) {
          return http.Response(
            '{"usernameAvailable":"yes","usernameReason":3,'
            '"suggestions":"x","emailFormatValid":1}',
            200,
          );
        }
        return http.Response(
          '{"error":5,"message":{"x":1},"retryAfterSec":"30",'
          '"suggestions":"x"}',
          500,
        );
      }),
    );
    expect(await api.usernameAvailable('someone1'), isNull);
    expect(await api.publishMessage(room: 'gc-abcdefghij', event: const {}), 0);
    final (events, next) = await api.pullMessages(
      room: 'gc-abcdefghij',
      since: 0,
    );
    expect(events.map((e) => e['id']), ['m1']);
    expect(next, 0);
    final push = await api.registerPushToken('tok', 'dev1');
    expect(push.rooms, isNull);
    expect(push.fullRooms, isEmpty);
    expect(push.targetKind, isNull);
    expect((await api.exploreGroups()).groups, isEmpty);
    expect(await api.invitePreview('valid-slug-1'), isNull);
    final avail = await api.checkAvailability(username: 'someone1');
    expect(avail.usernameAvailable, isNull);
    expect(avail.usernameReason, isNull);
    expect(avail.suggestions, isEmpty);
    expect(avail.emailFormatValid, isNull);
    await expectLater(
      api.health(),
      completion(isFalse),
      reason: 'poison error body still maps to ApiException',
    );
  });
}
