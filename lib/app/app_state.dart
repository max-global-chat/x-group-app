import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/ids.dart';
import '../data/api_client.dart';
import '../data/database.dart';
import '../data/identity_service.dart';
import '../data/group_meta.dart';
import '../data/group_service.dart';
import '../data/media_store.dart';
import '../data/models.dart';
import '../data/permission_service.dart';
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
    PermissionService? permissions,
    MediaStore? mediaStore,
    MqttTransport? mqtt,
    this.enableSync = true,
  }) : _mqttOverride = mqtt,
       permissions = permissions ?? PermissionService(),
       mediaStore = mediaStore ?? MediaStore() {
    groups = GroupService(
      db: db,
      api: api,
      identity: identity,
      profile: () => profile,
      mqtt: () => sync?.mqtt ?? _mqttOverride,
      onChanged: () => unawaited(reloadChats()),
    );
  }

  final AppDatabase db;
  final ApiClient api;
  final IdentityService identity;
  final NotificationService notifications;
  final PermissionService permissions;
  final MediaStore mediaStore;
  final MqttTransport? _mqttOverride;

  /// Tests construct AppState without network timers.
  final bool enableSync;

  SyncEngine? sync;

  /// Group meta/members/admins (slice 5), shared with SyncEngine.
  late final GroupService groups;
  List<Chat> chats = const [];
  Profile profile = const Profile(displayName: 'You');
  String? accountUsername;
  String? lastChatId;
  String? openChatId;
  bool showPreview = true;
  bool autoDownloadMedia = true;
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
    autoDownloadMedia = (await db.setting('auto_download_media')) != '0';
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
        mediaStore: mediaStore,
        autoDownloadMedia: autoDownloadMedia,
        groupService: groups,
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
    // Launcher badge always mirrors total unread.
    await notifications.setBadge(await db.totalUnread());
  }

  Future<bool> get needsPermissionFlow async =>
      PermissionFlow.shouldShow(await db.setting(PermissionFlow.doneKey));

  /// Mark done ONLY after the flow actually ran (v1 bug: flag was
  /// set before requesting, so a swallowed request never retried).
  Future<void> completePermissionFlow() =>
      db.setSetting(PermissionFlow.doneKey, '1');

  Future<void> setAutoDownloadMedia(bool value) async {
    autoDownloadMedia = value;
    sync?.autoDownloadMedia = value;
    await db.setSetting('auto_download_media', value ? '1' : '0');
    notifyListeners();
  }

  /// Attach a file: copy onto THIS phone first (user storage),
  /// then queue delivery. Server/Blossom carry only a copy.
  Future<Message> sendAttachment(
    Chat chat, {
    required String sourcePath,
    required String fileName,
    required String? mimeType,
    required int size,
    String caption = '',
  }) async {
    await _requireCanSend(chat);
    final id = Ids.newId('msg');
    final saved = await mediaStore.importFile(
      chatId: chat.id,
      messageId: id,
      sourcePath: sourcePath,
      fileName: fileName,
    );
    final message = Message(
      id: id,
      chatId: chat.id,
      sender: profile.displayName,
      senderId: identity.deviceId,
      senderPubkey: identity.publicKeyHex,
      body: caption.trim(),
      createdAt: DateTime.now().millisecondsSinceEpoch,
      status: chat.kind == ChatKind.saved
          ? MessageStatus.sent
          : MessageStatus.pending,
      expiresAt: chat.disappearMs > 0
          ? DateTime.now().millisecondsSinceEpoch + chat.disappearMs
          : null,
      mediaPath: saved.path,
      mediaName: fileName,
      mediaType: mimeType,
      mediaSize: size,
    );
    if (chat.kind == ChatKind.saved) {
      await db.insertIncoming(message, countUnread: false);
    } else {
      await db.insertOutgoing(message);
    }
    await reloadChats();
    unawaited(sync?.flushOutbox() ?? Future.value());
    return message;
  }

  Future<bool> downloadMedia(Message message) async {
    final ok = await sync?.downloadMedia(message) ?? false;
    await reloadChats();
    return ok;
  }

  Future<Chat> createGroup(String name) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final title = GroupMetaProtocol.cleanName(name);
    final chat = Chat(
      id: Ids.newGroupRoomId(),
      kind: ChatKind.group,
      title: title.isEmpty ? 'Group' : title,
      lastAt: now,
      createdBy: profile.displayName,
      createdAt: now,
    );
    await db.upsertChat(chat);
    // Creator is first admin; meta publishes retained so joiners
    // get name/admins on subscribe (PWA shape).
    await db.saveGroupMetaJson(chat.id, {
      'v': 1,
      'name': chat.title,
      'logo': '',
      'nameTs': now,
      'logoTs': now,
      'ts': now,
      'disappear': 0,
      'disappearTs': now,
      'disappearBy': identity.deviceId ?? '',
      'admins': [
        {'id': identity.deviceId ?? '', 'name': profile.displayName},
      ],
      'adminsTs': now,
      'adminsBy': identity.deviceId ?? '',
      'description': null,
      'descriptionTs': now,
      'safety': GroupSafety.empty().toJson(),
      'safetyTs': now,
      'safetyBy': identity.deviceId ?? '',
      'memberCount': 1,
      'memberCountTs': now,
      'memberCountBy': identity.deviceId ?? '',
      'e2ee': false,
      'e2eeTs': now,
    });
    await db.addMemberChange(
      MemberChange(
        chatId: chat.id,
        memberId: identity.deviceId ?? '',
        name: profile.displayName,
        kind: 'joined',
        at: now,
      ),
    );
    await reloadChats();
    unawaited(groups.publishMeta(chat.id));
    unawaited(sync?.syncNow() ?? Future.value());
    return chat;
  }

  /// Join a group from an invite link/id. Creates the local chat
  /// in 'checking' state; the retained meta (MQTT) resolves it to
  /// joined/waiting/declined. [resolveJoinCheck] is the timeout
  /// path when no meta ever arrives.
  Future<Chat> joinGroup(
    String roomId, {
    String? previewName,
    String? previewLogo,
  }) async {
    if (!RegExp(r'^gc-[a-z0-9]{10}$').hasMatch(roomId)) {
      throw ArgumentError('That invite link is not valid.');
    }
    final existing = await db.chat(roomId);
    if (existing != null && !existing.left) return existing;
    final now = DateTime.now().millisecondsSinceEpoch;
    final chat =
        (existing ??
                Chat(
                  id: roomId,
                  kind: ChatKind.group,
                  title: previewName ?? 'Group',
                  logo: (previewLogo == null || previewLogo.isEmpty)
                      ? null
                      : previewLogo,
                  lastAt: now,
                  createdAt: now,
                ))
            .copyWith(left: false, joinState: 'checking');
    await db.upsertChat(chat);
    await db.addMemberChange(
      MemberChange(
        chatId: roomId,
        memberId: identity.deviceId ?? '',
        name: profile.displayName,
        kind: 'joined',
        at: now,
      ),
    );
    await reloadChats();
    unawaited(sync?.syncNow() ?? Future.value());
    return chat;
  }

  /// No meta arrived within the join window: enter as joined
  /// (approval state unknown — if the group does require
  /// approval, the meta will still move this device to waiting
  /// when it lands; encrypted content stays locked regardless).
  Future<void> resolveJoinCheck(String roomId) async {
    final chat = await db.chat(roomId);
    if (chat == null || chat.joinState != 'checking') return;
    await db.upsertChat(chat.copyWith(joinState: 'joined'));
    await reloadChats();
    unawaited(sync?.syncNow() ?? Future.value());
  }

  /// Leave a group: stays in the list (WhatsApp-style) until
  /// deleted locally; no messages are sent or received after.
  Future<void> leaveGroup(Chat chat) async {
    await db.upsertChat(
      chat.copyWith(left: true, unread: 0, joinState: 'joined'),
    );
    await db.addMemberChange(
      MemberChange(
        chatId: chat.id,
        memberId: identity.deviceId ?? '',
        name: profile.displayName,
        kind: 'left',
        at: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    if (lastChatId == chat.id) {
      lastChatId = null;
      await db.setSetting('last_chat_id', null);
    }
    await reloadChats();
  }

  /// Delete a group from this phone only (after leaving, or an
  /// admin deleting their local copy). Other members keep theirs.
  Future<void> deleteGroupLocal(Chat chat) async {
    await mediaStore.clearChat(chat.id);
    await db.deleteChatLocal(chat.id);
    if (lastChatId == chat.id) {
      lastChatId = null;
      await db.setSetting('last_chat_id', null);
    }
    await reloadChats();
  }

  Future<void> clearChat(Chat chat) async {
    await mediaStore.clearChat(chat.id);
    await db.clearChatMedia(chat.id);
    await db.clearChatMessages(chat.id);
    await reloadChats();
  }

  Future<void> setChatMuted(Chat chat, bool muted) async {
    await db.upsertChat(chat.copyWith(muted: muted));
    await reloadChats();
  }

  Future<void> setChatFavorite(Chat chat, bool favorite) async {
    await db.upsertChat(chat.copyWith(favorite: favorite));
    await reloadChats();
  }

  Future<void> setMediaVisibility(Chat chat, String value) async {
    await db.upsertChat(chat.copyWith(mediaVisibility: value));
    await reloadChats();
  }

  Future<void> deleteMessageForMe(Message message) async {
    await db.deleteMessageLocal(message.id);
    await reloadChats();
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

  Future<void> _requireCanSend(Chat chat) async {
    if (chat.kind != ChatKind.group) return;
    final meta = await groups.metaFor(chat.id);
    final safety = GroupSafety.fromMeta(meta['safety']);
    if (safety.raw['announcement'] == true &&
        !groups.isAdmin(meta, identity.deviceId ?? '')) {
      throw StateError('Only group admins can send messages here.');
    }
  }

  Future<Message> sendText(Chat chat, String text) async {
    await _requireCanSend(chat);
    final message = Message(
      id: Ids.newId('msg'),
      chatId: chat.id,
      sender: profile.displayName,
      senderId: identity.deviceId,
      senderPubkey: identity.publicKeyHex,
      body: text.trim(),
      createdAt: DateTime.now().millisecondsSinceEpoch,
      expiresAt: chat.disappearMs > 0
          ? DateTime.now().millisecondsSinceEpoch + chat.disappearMs
          : null,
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
    // Flush now (server + MQTT race), encrypted v2; rows stay
    // held in the outbox while crypto is unavailable — never
    // plaintext.
    unawaited(sync?.flushOutbox() ?? Future.value());
    return message;
  }

  Future<void> openedChat(String chatId) async {
    openChatId = chatId;
    lastChatId = chatId;
    await db.setSetting('last_chat_id', chatId);
    await db.markRead(chatId);
    await notifications.cancelForChat(chatId);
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
