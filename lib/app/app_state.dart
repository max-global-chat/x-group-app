import 'package:flutter/foundation.dart';

import '../core/ids.dart';
import '../data/api_client.dart';
import '../data/database.dart';
import '../data/identity_service.dart';
import '../data/models.dart';
import '../data/notification_service.dart';

/// Single source of truth wiring: UI reads from here, repositories/DB
/// underneath. Unidirectional: actions mutate DB, then reload + notify.
class AppState extends ChangeNotifier {
  AppState({
    required this.db,
    required this.api,
    required this.identity,
    required this.notifications,
  });

  final AppDatabase db;
  final ApiClient api;
  final IdentityService identity;
  final NotificationService notifications;

  List<Chat> chats = const [];
  Profile profile = const Profile(displayName: 'You');
  String? accountUsername;
  String? lastChatId;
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
    return chat;
  }

  Future<Chat> openDm(Person person) async {
    final id = 'dm-${person.pubkey}';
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
    );
    await db.insertOutgoing(message);
    await reloadChats();
    // Transport (MQTT/Nostr/server publish + E2EE envelope) is the next
    // slice; the durable outbox row already guarantees no silent loss.
    return message;
  }

  Future<void> openedChat(String chatId) async {
    lastChatId = chatId;
    await db.setSetting('last_chat_id', chatId);
    await db.markRead(chatId);
    await reloadChats();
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
