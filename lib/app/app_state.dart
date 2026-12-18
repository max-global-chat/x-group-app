import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/ids.dart';
import '../data/api_client.dart';
import '../data/database.dart';
import '../data/identity_service.dart';
import '../data/models.dart';
import '../data/notification_service.dart';
import '../data/transport/mqtt_transport.dart';
import '../data/transport/nostr_event.dart';
import '../data/transport/sync_engine.dart';

/// Single source of truth wiring: UI reads from here, repositories/DB
/// underneath. Unidirectional: actions mutate DB, then reload + notify.
/// SyncEngine (server publish/pull + MQTT) runs underneath and calls
/// back through onChanged when inbound/outbox state moves.
class AppState extends ChangeNotifier {
  AppState({
    required this.db,
    required this.api,
    required this.identity,
    required this.notifications,
    MqttTransport? mqtt,
    this.enableSync = true,
  }) : _mqttOverride = mqtt;

  final AppDatabase db;
  final ApiClient api;
  final IdentityService identity;
  final NotificationService notifications;
  final MqttTransport? _mqttOverride;

  /// Tests construct AppState without network timers.
  final bool enableSync;

  SyncEngine? sync;
  List<Chat> chats = const [];
  Profile profile = const Profile(displayName: 'You');
  String? accountUsername;
  String? lastChatId;
  String? openChatId;
  bool showPreview = true;
  bool ready = false;

  Future<void> bootstrap() async {
    await identity.ensureIdentity();
    profile = Profile(
      displayName: await db.setting('display_name') ?? 'You',
      username: await db.setting('username'),
      code: await db.setting('code'),
    );
    accountUsername = await db.setting('account_username');
    lastChatId = await db.setting('last_chat_id');
    showPreview = (await db.setting('show_preview')) != '0';
    if (await db.chat('saved') == null) {
      await db.upsertChat(
        const Chat(id: 'saved', kind: ChatKind.saved, title: 'Saved messages'),
      );
    }
    await reloadChats();
    ready = true;
    notifyListeners();
    if (enableSync) {
      sync = SyncEngine(
        db: db,
        api: api,
        identity: identity,
        notifications: notifications,
        profile: () => profile,
        mqtt:
            _mqttOverride ??
            MqttClientTransport(clientId: identity.deviceId ?? 'device'),
        onChanged: () => unawaited(reloadChats()),
        openChatId: () => openChatId,
        showPreview: showPreview,
      );
      unawaited(sync!.start());
    }
  }

  @override
  void dispose() {
    unawaited(sync?.dispose() ?? Future.value());
    super.dispose();
  }

  Future<void> reloadChats() async {
    chats = await db.chats();
    notifyListeners();
  }

  Future<Chat> createGroup(String name) async {
    final chat = Chat(
      id: Ids.newGroupRoomId(),
      kind: ChatKind.group,
      title: name.trim(),
      lastAt: DateTime.now().millisecondsSinceEpoch,
    );
    await db.upsertChat(chat);
    await reloadChats();
    unawaited(sync?.syncNow() ?? Future.value());
    return chat;
  }

  Future<Chat> openDm(Person person) async {
    final myPub = identity.publicKeyHex ?? await identity.ensureIdentity();
    final id = Rooms.dmRoomId(myPub, person.pubkey);
    if (id == null) {
      throw ArgumentError('Cannot open a DM with that identity.');
    }
    final existing = await db.chat(id);
    if (existing != null) return existing;
    final chat = Chat(
      id: id,
      kind: ChatKind.dm,
      title: person.displayName,
      username: person.username,
      code: person.code,
      peerPubkey: person.pubkey,
      lastAt: DateTime.now().millisecondsSinceEpoch,
    );
    await db.upsertChat(chat);
    await reloadChats();
    unawaited(sync?.syncNow() ?? Future.value());
    return chat;
  }

  Future<List<Message>> messages(String chatId) => db.messages(chatId);

  Future<Message> sendText(Chat chat, String text) async {
    final message = Message(
      id: Ids.newId('msg'),
      chatId: chat.id,
      sender: profile.displayName,
      body: text.trim(),
      createdAt: DateTime.now().millisecondsSinceEpoch,
      status: chat.kind == ChatKind.saved
          ? MessageStatus.sent
          : MessageStatus.pending,
    );
    if (chat.kind == ChatKind.saved) {
      await db.insertIncoming(message, countUnread: false);
    } else {
      await db.insertOutgoing(message);
    }
    await reloadChats();
    // Flush now (server + MQTT race); DM rows stay held in the
    // outbox until Signal E2EE lands — never plaintext.
    unawaited(sync?.flushOutbox() ?? Future.value());
    return message;
  }

  Future<void> openedChat(String chatId) async {
    openChatId = chatId;
    lastChatId = chatId;
    await db.setSetting('last_chat_id', chatId);
    await db.markRead(chatId);
    await reloadChats();
    unawaited(sync?.pullRoom(chatId) ?? Future.value());
  }

  void closedChat(String chatId) {
    if (openChatId == chatId) openChatId = null;
  }

  Future<void> setDisplayName(String name) async {
    profile = Profile(
      displayName: name.trim(),
      username: profile.username,
      code: profile.code,
    );
    await db.setSetting('display_name', profile.displayName);
    notifyListeners();
  }

  Future<void> setShowPreview(bool value) async {
    showPreview = value;
    sync?.showPreview = value;
    await db.setSetting('show_preview', value ? '1' : '0');
    notifyListeners();
  }

  Future<AuthResult> signIn(String username, String password) async {
    final result = await api.login(username, password);
    accountUsername = result.username;
    await db.setSetting('account_username', result.username);
    notifyListeners();
    return result;
  }

  Future<void> signOut() async {
    await api.logout();
    accountUsername = null;
    await db.setSetting('account_username', null);
    notifyListeners();
  }
}
