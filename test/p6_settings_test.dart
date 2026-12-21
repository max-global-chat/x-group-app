import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/app/app_state.dart';
import 'package:x_group_app/core/theme.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/device_first.dart';
import 'package:x_group_app/data/identity_service.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/notification_service.dart';
import 'package:x_group_app/data/p6_settings.dart';
import 'package:x_group_app/data/transport/envelope.dart';
import 'package:x_group_app/data/transport/mqtt_transport.dart';
import 'package:x_group_app/data/transport/sync_engine.dart';
import 'package:x_group_app/features/privacy/privacy_settings_screen.dart';
import 'package:x_group_app/features/settings/settings_screen.dart';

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

class _FakeMqtt implements MqttTransport {
  final controller =
      StreamController<(String, String, Map<String, dynamic>)>.broadcast();
  final published = <(String, String, Map<String, dynamic>)>[];
  @override
  Stream<(String, String, Map<String, dynamic>)> get inbound =>
      controller.stream;
  @override
  bool get connected => true;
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
    published.add((room, channel, object));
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
  Future<bool> publishTopic(String topic, Map<String, dynamic> object) async {
    final slash = topic.lastIndexOf('/');
    return publish(
      topic.substring(0, slash),
      object,
      channel: topic.substring(slash + 1),
    );
  }

  @override
  set onConnected(void Function()? callback) {}
  @override
  Future<void> dispose() => controller.close();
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

  group('P6Settings model', () {
    test('defaults are the honest/safer ones', () {
      const p6 = P6Settings.defaults;
      expect(p6.disableLinkPreviews, isTrue);
      expect(p6.cameraEffects, isFalse);
      expect(p6.keepArchived, isTrue);
      expect(p6.liveLocation, PrivacyAudience.contacts);
      expect(p6.badge, isTrue);
      expect(p6.statusNotifications, isFalse);
    });

    test('round-trips and tolerates junk', () {
      final p6 = P6Settings.defaults.copyWith(
        lastSeen: PrivacyAudience.contactsExcept,
        exceptions: const {
          'lastSeen': ['abc'],
        },
        accent: 'plum',
        autoDownloadMaxMbMobile: 10,
      );
      final back = P6Settings.decode(p6.encode());
      expect(back.lastSeen, PrivacyAudience.contactsExcept);
      expect(back.exceptedFor('lastSeen'), {'abc'});
      expect(back.accent, 'plum');
      expect(back.autoDownloadMaxMbMobile, 10);
      expect(P6Settings.decode('not json').accent, 'marigold');
      expect(P6Settings.decode(null).badge, isTrue);
      final junk = P6Settings.fromJson({
        'accent': 'neon',
        'autoDownloadMaxMbWifi': -5,
        'exceptions': {
          'x': [1, 'ok'],
        },
      });
      expect(junk.accent, 'marigold');
      expect(junk.autoDownloadMaxMbWifi, 0);
      expect(junk.exceptedFor('x'), {'ok'});
    });

    test('audience allows / allowsRoom', () {
      expect(PrivacyAudience.contacts.allows(isContact: false), isFalse);
      expect(
        PrivacyAudience.contactsExcept.allows(
          isContact: true,
          isExcepted: true,
        ),
        isFalse,
      );
      expect(
        PrivacyAudience.everyone.allows(isContact: false, isBlocked: true),
        isFalse,
        reason: 'blocked never sees, whatever the audience',
      );
      // Contacts-only never rides a group broadcast.
      expect(PrivacyAudience.contacts.allowsRoom(isDm: false), isFalse);
      expect(PrivacyAudience.contacts.allowsRoom(isDm: true), isTrue);
      expect(
        PrivacyAudience.contactsExcept.allowsRoom(
          isDm: true,
          peerPubkey: 'p1',
          excepted: {'p1'},
        ),
        isFalse,
      );
      expect(PrivacyAudience.nobody.allowsRoom(isDm: true), isFalse);
    });

    test('auto-download caps + upload quality + backup due', () {
      const p6 = P6Settings.defaults;
      expect(p6.autoDownloadSizeAllowed(100 * 1024 * 1024, 'wifi'), isTrue);
      expect(p6.autoDownloadSizeAllowed(26 * 1024 * 1024, 'mobile'), isFalse);
      expect(p6.autoDownloadSizeAllowed(4 * 1024 * 1024, 'roaming'), isTrue);
      expect(p6.autoDownloadSizeAllowed(6 * 1024 * 1024, 'roaming'), isFalse);
      expect(
        p6.copyWith(uploadQuality: 'best').uploadPhotoTarget.maxDimension,
        2560,
      );
      expect(
        p6.copyWith(uploadQuality: 'dataSaver').uploadPhotoTarget.maxBytes,
        300000,
      );
      const now = 100 * 24 * 3600 * 1000;
      expect(p6.copyWith(backupFrequency: 'off').backupDue(null, now), isFalse);
      expect(
        p6.copyWith(backupFrequency: 'daily').backupDue(now, now),
        isFalse,
      );
      expect(
        p6
            .copyWith(backupFrequency: 'daily')
            .backupDue(now - 25 * 3600 * 1000, now),
        isTrue,
      );
    });

    test('privacy checkup marks safer state', () {
      final items = privacyCheckup(
        p6: P6Settings.defaults.copyWith(
          lastSeen: PrivacyAudience.nobody,
          profilePhoto: PrivacyAudience.contacts,
        ),
        appLockOn: true,
        twoStepOn: false,
        readReceiptsOn: true,
        ghostMode: false,
        findableInSearch: false,
        defaultDisappearMs: 0,
        lockedChats: 2,
      );
      final byId = {for (final i in items) i.id: i};
      expect(byId['appLock']!.ok, isTrue);
      expect(byId['twoStep']!.ok, isFalse);
      expect(byId['lastSeen']!.ok, isTrue);
      expect(byId['profilePhoto']!.ok, isTrue);
      expect(byId['linkPreviews']!.ok, isTrue);
      expect(byId['cameraEffects']!.ok, isTrue);
      expect(byId['lockedChats']!.ok, isTrue);
    });

    test('network usage counters', () {
      final usage = const NetworkUsage()
          .add(sent: 10, sentMedia: 8, received: 5, nowMs: 123)
          .add(sent: 1);
      expect(usage.sentBytes, 11);
      expect(usage.sinceMs, 123);
      expect(NetworkUsage.decode(usage.encode()).receivedBytes, 5);
      expect(NetworkUsage.decode('junk').totalBytes, 0);
    });
  });

  group('device-first roaming', () {
    test('roaming defaults off, configurable, persisted', () {
      const s = DeviceFirstSettings.defaults;
      expect(
        s.shouldAutoDownload(MediaKind.photo, NetworkKind.roaming),
        isFalse,
      );
      final on = s.copyWith(
        network: NetworkKind.roaming,
        kind: MediaKind.photo,
        value: true,
      );
      expect(
        on.shouldAutoDownload(MediaKind.photo, NetworkKind.roaming),
        isTrue,
      );
      expect(
        on.shouldAutoDownload(MediaKind.video, NetworkKind.roaming),
        isFalse,
      );
      final back = DeviceFirstSettings.fromJson(on.toJson());
      expect(
        back.shouldAutoDownload(MediaKind.photo, NetworkKind.roaming),
        isTrue,
      );
      // Old JSON without roaming still parses with defaults.
      final old = DeviceFirstSettings.fromJson({'saveToGallery': false});
      expect(
        old.shouldAutoDownload(MediaKind.photo, NetworkKind.roaming),
        isFalse,
      );
    });
  });

  group('notification channels', () {
    test('legacy ids kept for defaults, variants encode prefs', () {
      expect(
        NotificationService.channelIdFor(sound: true, vibrate: true),
        'messages_v2',
      );
      expect(
        NotificationService.channelIdFor(sound: false, vibrate: false),
        'messages_v2_q',
      );
      final variant = NotificationService.channelIdFor(
        sound: true,
        vibrate: true,
        tone: 'chime',
        pattern: 'long',
        led: 'green',
        badge: false,
        highPriority: false,
      );
      expect(variant, contains('chime'));
      expect(variant, contains('long'));
      expect(variant, contains('ledgreen'));
      expect(variant, contains('nobadge'));
      expect(variant, contains('normal'));
    });

    test('applyPreferences drives description', () {
      final n = NotificationService()
        ..applySoundVibrate(sound: true, vibrate: false)
        ..applyPreferences(
          vibratePattern: 'short',
          ledColor: 'blue',
          badge: false,
          highPriority: false,
          messageTone: 'pop',
          statusTone: 'chime',
        );
      expect(n.channelDescription, contains('LED blue'));
      expect(n.channelDescription, contains('badge off'));
      expect(n.channelDescription, contains('default importance'));
    });
  });

  group('theme', () {
    test('accent / contrast / font apply', () {
      final t = xGroupTheme(
        Brightness.light,
        accent: 'blue',
        highContrast: true,
        fontFamily: 'mono',
        animations: false,
      );
      expect(t.textTheme.bodyMedium?.fontFamily, 'monospace');
      expect(t.scaffoldBackgroundColor, Colors.white);
      expect(t.colorScheme.onSurface, Colors.black);
      expect(accentColor('marigold', dark: false), XColors.marigold);
    });
  });

  group('AppState phase-6', () {
    test('updateP6 persists, applies to notifications, reloads', () async {
      final db = await _db();
      final notif = _FakeNotifications();
      final state = await _state(db, notif: notif);
      await state.updateP6(
        state.p6.copyWith(
          lastSeen: PrivacyAudience.nobody,
          badge: false,
          ledColor: 'green',
          messageTone: 'chime',
        ),
      );
      expect(notif.badgeEnabled, isFalse);
      expect(notif.ledColor, 'green');
      expect(notif.messageTone, 'chime');
      // Reciprocity + gate.
      expect(state.privacyGate.hidePresence, isTrue);
      // Persisted row decodes to the same choices.
      final raw = await db.setting(P6Settings.storageKey);
      expect(P6Settings.decode(raw).lastSeen, PrivacyAudience.nobody);
      // Fresh state on same DB loads them at bootstrap.
      final state2 = await _state(db);
      expect(state2.p6.badge, isFalse);
      expect(state2.p6.messageTone, 'chime');
      await db.close();
    });

    test('language system resolves, en/hi stick', () async {
      final db = await _db();
      final state = await _state(db);
      await state.setLanguage('system');
      expect(state.language, 'system');
      expect(const {'en', 'hi'}.contains(state.effectiveLanguage), isTrue);
      await state.setLanguage('hi');
      expect(state.effectiveLanguage, 'hi');
      await state.setLanguage('xx');
      expect(state.language, 'en');
      await db.close();
    });

    test('status Nobody refuses posting', () async {
      final db = await _db();
      final state = await _state(db);
      await state.updateP6(state.p6.copyWith(statusSharing: false));
      expect(state.resolveStatusRooms(state.statusAudience), isEmpty);
      await expectLater(
        state.postStatus(text: 'hello'),
        throwsA(isA<StateError>()),
      );
      await db.close();
    });

    test('export excludes view-once/locked, import merges', () async {
      final db = await _db();
      final state = await _state(db);
      const room = 'gc-exportroom1';
      await db.upsertChat(
        const Chat(id: room, kind: ChatKind.group, title: 'Family'),
      );
      await db.insertIncoming(
        const Message(
          id: 'm1',
          chatId: room,
          sender: 'Asha',
          body: 'hello',
          createdAt: 1000,
          mine: false,
        ),
        countUnread: false,
      );
      await db.insertIncoming(
        const Message(
          id: 'm2',
          chatId: room,
          sender: 'Asha',
          body: 'secret',
          createdAt: 2000,
          mine: false,
          viewOnce: true,
        ),
        countUnread: false,
      );
      await state.reloadChats();
      final exported = await state.exportChatHistory();
      expect(exported, contains('hello'));
      expect(exported, isNot(contains('secret')));
      final decoded = jsonDecode(exported) as Map<String, dynamic>;
      expect(decoded['kind'], 'x-group-chat-export');

      // Import into a fresh DB, then again (merge, no dupes).
      final db2 = await _db();
      final state2 = await _state(db2);
      final first = await state2.importChatHistory(exported);
      expect(first.messages, 1);
      expect((await db2.messages(room)).single.body, 'hello');
      final second = await state2.importChatHistory(exported);
      expect(second.messages, 0);
      expect(await db2.messages(room), hasLength(1));
      await expectLater(
        state2.importChatHistory('{"kind":"nope"}'),
        throwsA(isA<FormatException>()),
      );
      await db.close();
      await db2.close();
    });

    test('clear all history keeps chats + saved', () async {
      final db = await _db();
      final state = await _state(db);
      const room = 'gc-clearroom12';
      await db.upsertChat(
        const Chat(id: room, kind: ChatKind.group, title: 'Family'),
      );
      await db.insertIncoming(
        const Message(
          id: 'm1',
          chatId: room,
          sender: 'Asha',
          body: 'hello',
          createdAt: 1000,
          mine: false,
        ),
        countUnread: false,
      );
      await db.insertIncoming(
        const Message(
          id: 's1',
          chatId: 'saved',
          sender: 'You',
          body: 'note',
          createdAt: 1000,
        ),
        countUnread: false,
      );
      final cleared = await state.clearAllChatHistory();
      expect(cleared, greaterThanOrEqualTo(1));
      expect(await db.messages(room), isEmpty);
      expect(await db.chat(room), isNotNull);
      expect(await db.messages('saved'), hasLength(1));
      await db.close();
    });
  });

  group('SyncEngine enforcement', () {
    Future<(AppDatabase, SyncEngine, _FakeNotifications, _FakeMqtt)>
    engine() async {
      FlutterSecureStorage.setMockInitialValues({});
      final db = await _db();
      final identity = IdentityService();
      await identity.ensureIdentity();
      final notif = _FakeNotifications();
      final mqtt = _FakeMqtt();
      final sync = SyncEngine(
        db: db,
        api: ApiClient(
          client: MockClient((_) async => http.Response('{}', 404)),
        ),
        identity: identity,
        notifications: notif,
        profile: () => const Profile(
          displayName: 'Me',
          code: 'ABCD',
          photo:
              'data:image/jpeg;base64,'
              'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg==',
          bio: 'hello bio',
        ),
        mqtt: mqtt,
      );
      return (db, sync, notif, mqtt);
    }

    Map<String, dynamic> text(String room, String id, String body) =>
        Envelope.plainText(
          message: Message(
            id: id,
            chatId: room,
            sender: 'Asha',
            body: body,
            createdAt: DateTime.now().millisecondsSinceEpoch,
            mine: false,
          ),
          fromId: 'peer-device',
          name: 'Asha',
        );

    test('groups audience Nobody: unknown group not created', () async {
      final (db, sync, _, _) = await engine();
      sync.p6 = P6Settings.defaults.copyWith(groups: PrivacyAudience.nobody);
      const room = 'gc-unknown123';
      await sync.ingestChannel(
        room,
        'messages',
        text(room, 'g1', 'added you'),
        authorPubkey: 'a' * 64,
      );
      expect(await db.chat(room), isNull);
      expect(await db.messages(room), isEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });

    test('groups audience Everyone: unknown group files', () async {
      final (db, sync, _, _) = await engine();
      const room = 'gc-unknown567';
      await sync.ingestChannel(
        room,
        'messages',
        text(room, 'g1', 'hi'),
        authorPubkey: 'a' * 64,
      );
      expect(await db.chat(room), isNotNull);
      expect(await db.messages(room), hasLength(1));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });

    test('keep archived on/off', () async {
      final (db, sync, _, _) = await engine();
      const room = 'gc-archived12';
      await db.upsertChat(
        const Chat(
          id: room,
          kind: ChatKind.group,
          title: 'Old',
          archived: true,
          createdAt: 1000,
        ),
      );
      await sync.ingestChannel(
        room,
        'messages',
        text(room, 'a1', 'new'),
        authorPubkey: 'b' * 64,
      );
      expect((await db.chat(room))!.archived, isTrue);
      sync.p6 = P6Settings.defaults.copyWith(keepArchived: false);
      await sync.ingestChannel(
        room,
        'messages',
        text(room, 'a2', 'newer'),
        authorPubkey: 'b' * 64,
      );
      expect(await db.messages(room), hasLength(2));
      expect((await db.chat(room))!.archived, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });

    test('profile DP/about audiences gate publish', () async {
      final (db, sync, _, mqtt) = await engine();
      const room = 'gc-profiler12';
      const chat = Chat(id: room, kind: ChatKind.group, title: 'G');
      sync.p6 = P6Settings.defaults.copyWith(
        profilePhoto: PrivacyAudience.contacts,
        about: PrivacyAudience.nobody,
      );
      await sync.publishProfile(room, chat: chat);
      final sent = mqtt.published
          .where((p) => p.$2 == 'profile')
          .map((p) => p.$3)
          .toList();
      expect(sent, isNotEmpty);
      expect(sent.last.containsKey('photo'), isFalse);
      expect(sent.last.containsKey('bio'), isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });

    test('reaction to my message alerts when enabled', () async {
      final (db, sync, notif, _) = await engine();
      const room = 'gc-reactroom1';
      await db.upsertChat(
        const Chat(id: room, kind: ChatKind.group, title: 'Family'),
      );
      await db.insertIncoming(
        const Message(
          id: 'mine1',
          chatId: room,
          sender: 'Me',
          body: 'my message',
          createdAt: 1000,
        ),
        countUnread: false,
      );
      await sync.ingestChannel(room, 'reactions', {
        'kind': 'reaction',
        'v': 1,
        'id': 'r1',
        'targetId': 'mine1',
        'emoji': '❤️',
        'byId': 'peer-device',
        'byName': 'Asha',
        'ts': DateTime.now().millisecondsSinceEpoch,
      }, authorPubkey: 'c' * 64);
      expect(notif.reactions, hasLength(1));
      expect(notif.reactions.single, contains('Asha'));
      // Disabled: no second alert.
      sync.p6 = P6Settings.defaults.copyWith(reactionNotifications: false);
      await sync.ingestChannel(room, 'reactions', {
        'kind': 'reaction',
        'v': 1,
        'id': 'r2',
        'targetId': 'mine1',
        'emoji': '👍',
        'byId': 'peer-device',
        'byName': 'Asha',
        'ts': DateTime.now().millisecondsSinceEpoch,
      }, authorPubkey: 'c' * 64);
      expect(notif.reactions, hasLength(1));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
  });

  group('settings UI smoke', () {
    testWidgets('settings + privacy render phase-6 controls', (tester) async {
      late AppDatabase db;
      late AppState state;
      await tester.runAsync(() async {
        db = await _db();
        state = await _state(db);
      });
      await tester.pumpWidget(MaterialApp(home: SettingsScreen(state: state)));
      await tester.pump();
      // Settings is a lazy ListView: lower sections may not be
      // built yet on a short/CI surface (profile/account tiles
      // wrap differently), so scroll each into view instead of
      // assuming one pump builds the whole list.
      for (final label in ['Privacy', 'Chats', 'Notifications', 'Appearance']) {
        await tester.scrollUntilVisible(
          find.text(label).first,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        expect(find.text(label), findsWidgets, reason: label);
      }
      await tester.pumpWidget(
        MaterialApp(home: PrivacySettingsScreen(state: state)),
      );
      await tester.pump();
      expect(find.text('Privacy checkup'), findsOneWidget);
      expect(find.text('App lock'), findsWidgets);
      await tester.scrollUntilVisible(
        find.text('Findable in people search'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Findable in people search'), findsOneWidget);
      expect(find.text('Always on'), findsOneWidget);
      await tester.runAsync(() => db.close());
    });
  });
}
