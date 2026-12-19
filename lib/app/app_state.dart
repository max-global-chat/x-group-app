import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../core/ids.dart';
import '../core/strings.dart';
import '../data/account_service.dart';
import '../data/auth/google_auth.dart';
import '../data/auth/profile_photo.dart';
import '../data/auth/session_store.dart';
import '../data/api_client.dart';
import '../data/crypto/signal_crypto.dart';
import '../data/database.dart';
import '../data/identity_service.dart';
import '../data/group_meta.dart';
import '../data/group_service.dart';
import '../data/media_store.dart';
import '../data/models.dart';
import '../data/permission_service.dart';
import '../data/notification_service.dart';
import '../data/fcm_service.dart';
import '../data/transport/mqtt_transport.dart';
import '../data/transport/nostr_transport.dart';
import '../data/transport/transports_config.dart';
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
    SessionStore? sessionStore,
    GoogleSignInGateway? googleGateway,
    MqttTransport? mqtt,
    this.enableSync = true,
  }) : _mqttOverride = mqtt,
       permissions = permissions ?? PermissionService(),
       mediaStore = mediaStore ?? MediaStore(),
       sessionStore = sessionStore ?? SessionStore(),
       googleGateway = googleGateway ?? const UnconfiguredGoogleGateway() {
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
  final SessionStore sessionStore;
  final GoogleSignInGateway googleGateway;
  final MqttTransport? _mqttOverride;

  /// Tests construct AppState without network timers.
  final bool enableSync;

  SyncEngine? sync;

  /// Group meta/members/admins (slice 5), shared with SyncEngine.
  late final GroupService groups;
  List<Chat> chats = const [];
  Profile profile = const Profile(displayName: 'You');

  /// Username entered but not yet claimed on the server (offline
  /// or taken). Persisted IMMEDIATELY on entry and always
  /// prefilled — the user never has to type it again (19 Dec bug:
  /// only a server-confirmed name was saved, so returning to
  /// Profile showed a blank field).
  String? usernamePending;
  String usernameStatus = 'none'; // none|saved|pending|taken
  String? get effectiveUsername => profile.username ?? usernamePending;
  String? accountUsername;
  String? lastChatId;
  String? openChatId;
  bool showPreview = true;
  bool autoDownloadMedia = true;

  /// Settings parity (slice 7), persisted on-device.
  String themeMode = 'system'; // system|light|dark
  String language = 'en'; // en|hi
  double textScale = 1.0; // accessibility, 0.85–1.4
  AppStrings get strings => AppStrings(language);
  bool notifSound = true;
  bool notifVibrate = true;
  bool directoryFindable = false;
  bool hideOnline = false;
  bool enterSend = true;
  bool? hasRecoveryCode;
  String? lastBackupAt;
  SignalCrypto? _crypto;
  SignalCrypto get crypto =>
      _crypto ??= SignalCrypto(db: db, identity: identity)
        ..onIdentityChanged = (pub) {
          unawaited(
            db.setSetting(
              'identity_changed:$pub',
              '${DateTime.now().millisecondsSinceEpoch}',
            ),
          );
          notifyListeners();
        };
  String? _accountPassword; // session memory only
  List<int>? _bundleKey;
  Map<String, dynamic>? _recoveryWrap;
  Map<String, dynamic>? _googleWrap;
  bool googleWrapEnabled = false;
  String? accountEmail;
  bool? emailVerified;
  String? accountStatus;
  String? deleteAfter;
  bool? hasPassword;
  bool photoUpdating = false;
  bool _recoveryBlocked = false;
  bool ready = false;

  /// Slice 6 awareness: room -> (id -> (name, expiryMs)).
  final Map<String, Map<String, (String, int)>> _typers = {};
  final Map<String, Map<String, int>> _online = {};
  FcmPushService? push;

  List<String> typingNames(String room) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final map = _typers[room] ?? const {};
    return map.values
        .where((v) => v.$2 > now)
        .map((v) => v.$1)
        .take(3)
        .toList();
  }

  int onlineCount(String room) {
    final now = DateTime.now().millisecondsSinceEpoch;
    return (_online[room] ?? const {}).values
        .where((t) => now - t < 90000)
        .length;
  }

  bool get pushConfigured => push?.configured ?? false;
  String get pushStatus =>
      push?.transportName ??
      'Local only — closed-app push needs the Firebase project';

  Future<void> bootstrap() async {
    await identity.ensureIdentity();
    profile = Profile(
      displayName: await db.setting('display_name') ?? 'You',
      username: await db.setting('username'),
      code: await db.setting('code'),
      photo: await db.setting('profile_photo'),
      bio: await db.setting('profile_bio'),
    );
    usernamePending = await db.setting('username_pending');
    usernameStatus =
        await db.setting('username_status') ??
        (profile.username != null
            ? 'saved'
            : usernamePending != null
            ? 'pending'
            : 'none');
    themeMode = await db.setting('theme_mode') ?? 'system';
    language = await db.setting('language') ?? 'en';
    textScale = double.tryParse(await db.setting('text_scale') ?? '') ?? 1.0;
    notifSound = (await db.setting('notif_sound')) != '0';
    notifVibrate = (await db.setting('notif_vibrate')) != '0';
    directoryFindable = (await db.setting('directory_findable')) == '1';
    hideOnline = (await db.setting('hide_online')) == '1';
    enterSend = (await db.setting('enter_send')) != '0';
    lastBackupAt = await db.setting('last_backup_at');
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
    // Claim a saved-but-pending username in the background.
    if (usernamePending != null && usernameStatus == 'pending') {
      unawaited(claimUsername(usernamePending!).then((_) {}, onError: (_) {}));
    }
    if (enableSync) {
      // Persistent session: rotate the stored refresh token.
      // Failure (offline/expired) never blocks chat or identity.
      unawaited(restoreSession().then((_) {}, onError: (_) {}));
      sync = SyncEngine(
        db: db,
        api: api,
        identity: identity,
        notifications: notifications,
        profile: () => profile,
        mqtt:
            _mqttOverride ??
            MqttClientTransport(clientId: identity.deviceId ?? 'device'),
        nostr: NostrRelayTransport(secret: () => identity.secret),
        onChanged: () => unawaited(reloadChats()),
        openChatId: () => openChatId,
        showPreview: showPreview,
        mediaStore: mediaStore,
        autoDownloadMedia: autoDownloadMedia,
        groupService: groups,
        crypto: crypto,
      );
      sync!.onTyping = (room, id, name) {
        (_typers[room] ??= {})[id] = (
          name,
          DateTime.now().millisecondsSinceEpoch + 4000,
        );
        notifyListeners();
      };
      sync!.onPresence = (room, id, name) {
        (_online[room] ??= {})[id] = DateTime.now().millisecondsSinceEpoch;
        notifyListeners();
      };
      // transports.json: broker list for the NEXT MQTT connect
      // (relay list is applied inside the relay transport).
      unawaited(
        TransportsConfig.fetch().then((merged) {
          final mqtt = sync?.mqtt;
          if (merged != null && mqtt is MqttClientTransport) {
            // Healthy brokers first; down ones already removed by
            // the merge. Keep the two proven fallbacks at the end
            // if the file somehow dropped them while healthy here.
            mqtt.brokers = merged.brokers;
          }
        }),
      );
      unawaited(sync!.start());
      // FCM scaffold: live only when google-services.json exists;
      // wake = pull ciphertext, decrypt on-device, notify locally.
      push = FcmPushService(
        api: api,
        deviceId: () => identity.deviceId ?? '',
        // Room interest for wake targeting: joined chats wake,
        // muted chats are excluded server-side too.
        rooms: () => (
          rooms: chats
              .where((c) => !c.left && c.joinState == 'joined')
              .map((c) => c.id)
              .where((id) => id.startsWith('gc-') || id.startsWith('dm-'))
              .toList(),
          muted: chats.where((c) => c.muted).map((c) => c.id).toList(),
        ),
        secret: () => identity.secret,
        pubkey: () => identity.publicKeyHex ?? '',
        onWake: (room) async {
          if (room != null) await sync?.healRoom(room);
          await sync?.syncNow();
          await reloadChats();
        },
      );
      unawaited(push!.tryInit().then((_) => notifyListeners()));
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
    // Room interest may have changed (join/leave/mute): refresh
    // the FCM registration — deduped inside, no-op when unchanged
    // or Firebase is not configured.
    unawaited(push?.refreshRegistration() ?? Future.value());
    // Launcher badge always mirrors total unread.
    await notifications.setBadge(await db.totalUnread());
  }

  Future<bool> get needsPermissionFlow async =>
      PermissionFlow.shouldShow(await db.setting(PermissionFlow.doneKey));

  /// Mark done ONLY after the flow actually ran (v1 bug: flag was
  /// set before requesting, so a swallowed request never retried).
  Future<void> completePermissionFlow() async {
    await db.setSetting(PermissionFlow.doneKey, '1');
    // Permission just granted: (re)register for closed-app push now.
    unawaited(push?.register() ?? Future.value());
  }

  /// Plain diagnostics for Settings: is push registered, for which
  /// identity/rooms. Explains the common mismatch: messages sent
  /// to a different identity/@username cannot wake this phone
  /// until sign-in restores that identity here.
  String get pushDiagnostics {
    final p = push;
    final who = effectiveUsername != null
        ? '@$effectiveUsername ($usernameStatus)'
        : 'no @username yet';
    if (p == null) {
      return 'Push: not started. This phone identity: $who. '
          'Messages sent to a different @username/identity will '
          'not wake this phone.';
    }
    return 'Firebase configured: ${p.configured ? 'yes' : 'no'}\n'
        'FCM token on this phone: ${p.tokenPresent ? 'yes' : 'no'}'
        '${p.lastTokenError != null ? '\nToken error: ${p.lastTokenError}' : ''}\n'
        'Push supported: ${p.supported ?? 'unknown'}, '
        'permission: ${p.authorizationStatus ?? 'unknown'}, '
        'token attempts: ${p.tokenAttempts}\n'
        'Registered with server: '
        '${p.lastRegistrationOk == null
            ? 'not yet'
            : p.lastRegistrationOk!
            ? 'yes'
            : 'no — retrying automatically'}'
        '${p.lastRegistrationError != null ? ' (${p.lastRegistrationError})' : ''}\n'
        'Rooms registered: ${p.registeredRooms.length}'
        '${p.registeredRooms.isEmpty ? '' : ' (${p.registeredRooms.join(', ')})'}\n'
        'This phone identity: ${profile.displayName}, $who, '
        'ID ${identity.fingerprint}\n'
        '${sync?.cryptoDiagnostics ?? 'E2EE: sync not started'}\n'
        'Note: messages sent to a different @username/identity '
        'will not wake this phone. Sign in (Account & recovery) '
        'to restore that identity here.';
  }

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
    Message? replyTo,
    int durationMs = 0,
    List<int> peaks = const [],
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
      durationMs: durationMs,
      peaks: peaks,
      replyToId: replyTo?.id,
      replyToSender: replyTo?.sender,
      replyToSnippet: replyTo == null ? null : snippetOf(replyTo),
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
    if (existing != null) {
      unawaited(sync?.healRoom(id) ?? Future.value());
      return existing;
    }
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
    unawaited(sync?.healRoom(id) ?? Future.value());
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

  Future<Message> sendText(Chat chat, String text, {Message? replyTo}) async {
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
      replyToId: replyTo?.id,
      replyToSender: replyTo?.sender,
      replyToSnippet: replyTo == null ? null : snippetOf(replyTo),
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
    // Opening a chat heals E2EE: bundle announce + keyreq for any
    // locked messages + pull (PWA onRoomSwitch parity).
    unawaited(sync?.healRoom(chatId) ?? Future.value());
  }

  void closedChat(String chatId) {
    if (openChatId == chatId) openChatId = null;
  }

  Future<void> setDisplayName(String name) async {
    profile = Profile(
      displayName: name.trim(),
      username: profile.username,
      code: profile.code,
      photo: profile.photo,
      bio: profile.bio,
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

  static String snippetOf(Message m) {
    final text = m.deleted
        ? 'This message was deleted'
        : m.body.isNotEmpty
        ? m.body
        : m.isVoice
        ? '🎤 Voice note'
        : m.hasMedia
        ? '📎 ${m.mediaName ?? 'File'}'
        : 'Message';
    return text.length > 240 ? text.substring(0, 240) : text;
  }

  Future<List<Reaction>> reactions(String chatId) => db.reactionsFor(chatId);
  Future<List<Message>> pinned(String chatId) => db.pinnedMessages(chatId);
  Future<List<Message>> starred() => db.starredMessages();

  void notifyTyping(String chatId) =>
      unawaited(sync?.publishTyping(chatId) ?? Future.value());

  /// Toggle my reaction (PWA toggleReaction semantics).
  Future<void> toggleReaction(Chat chat, Message message, String emoji) async {
    final mine = (await db.reactionsFor(chat.id))
        .where((r) => r.targetId == message.id && r.byId == identity.deviceId)
        .firstOrNull;
    final event = {
      'kind': 'reaction',
      'v': 1,
      'id': 'r_${Ids.newId('x').substring(2)}',
      'targetId': message.id,
      'emoji': (mine?.emoji == emoji) ? null : emoji,
      'byId': identity.deviceId ?? '',
      'byName': profile.displayName,
      'ts': DateTime.now().millisecondsSinceEpoch,
    };
    if (sync != null) {
      await sync!.sendSideEvent(chat.id, 'reactions', event);
    } else {
      await db.applyReaction(
        event['emoji'] == null
            ? null
            : Reaction(
                chatId: chat.id,
                targetId: message.id,
                byId: identity.deviceId ?? '',
                byName: profile.displayName,
                emoji: emoji,
                ts: event['ts'] as int,
              ),
        chatId: chat.id,
        targetId: message.id,
        byId: identity.deviceId ?? '',
      );
    }
    notifyListeners();
  }

  Future<void> editMessage(Chat chat, Message message, String text) async {
    final trimmed = text.trim();
    if (!message.mine || message.hasMedia || trimmed.isEmpty) return;
    if (DateTime.now().millisecondsSinceEpoch - message.createdAt >
        15 * 60 * 1000) {
      throw StateError('Messages can be edited for 15 minutes.');
    }
    final event = {
      'kind': 'edit',
      'v': 1,
      'id': 'e_${Ids.newId('x').substring(2)}',
      'targetId': message.id,
      'text': trimmed,
      'byId': identity.deviceId ?? '',
      'byName': profile.displayName,
      'ts': DateTime.now().millisecondsSinceEpoch,
    };
    if (sync != null) {
      await sync!.sendSideEvent(chat.id, 'edits', event);
    } else {
      await db.applyEdit(message.id, trimmed, event['ts'] as int);
    }
    notifyListeners();
  }

  Future<void> toggleStar(Message message) async {
    await db.setStarred(message.id, !message.starred);
    notifyListeners();
  }

  /// Shared pin, max 3 per chat on send (WhatsApp/PWA PIN_MAX).
  Future<void> togglePin(Chat chat, Message message) async {
    if (!message.pinned && (await db.pinnedMessages(chat.id)).length >= 3) {
      throw StateError('Only 3 messages can be pinned. Unpin one first.');
    }
    final event = {
      'kind': message.pinned ? 'unpin' : 'pin',
      'v': 1,
      'id': 'p_${Ids.newId('x').substring(2)}',
      'targetId': message.id,
      'byId': identity.deviceId ?? '',
      'byName': profile.displayName,
      'ts': DateTime.now().millisecondsSinceEpoch,
    };
    if (sync != null) {
      await sync!.sendSideEvent(chat.id, 'pins', event);
    } else {
      await db.applyPin(message.id, !message.pinned, event['ts'] as int);
    }
    notifyListeners();
  }

  // ---- settings parity ----
  Future<void> setThemeMode(String value) async {
    themeMode = value;
    await db.setSetting('theme_mode', value);
    notifyListeners();
  }

  Future<void> setLanguage(String value) async {
    language = value == 'hi' ? 'hi' : 'en';
    await db.setSetting('language', language);
    notifyListeners();
  }

  Future<void> setTextScale(double value) async {
    textScale = value.clamp(0.85, 1.4);
    await db.setSetting('text_scale', '$textScale');
    notifyListeners();
  }

  Future<void> setNotifSound(bool v) async {
    notifSound = v;
    notifications.sound = v;
    await db.setSetting('notif_sound', v ? '1' : '0');
    notifyListeners();
  }

  Future<void> setNotifVibrate(bool v) async {
    notifVibrate = v;
    notifications.vibrate = v;
    await db.setSetting('notif_vibrate', v ? '1' : '0');
    notifyListeners();
  }

  Future<void> setPrivacy({bool? findable, bool? hideOnlineValue}) async {
    if (findable != null) {
      directoryFindable = findable;
      await db.setSetting('directory_findable', findable ? '1' : '0');
    }
    if (hideOnlineValue != null) {
      hideOnline = hideOnlineValue;
      await db.setSetting('hide_online', hideOnlineValue ? '1' : '0');
    }
    notifyListeners();
  }

  Future<void> setEnterSend(bool v) async {
    enterSend = v;
    await db.setSetting('enter_send', v ? '1' : '0');
    notifyListeners();
  }

  Future<void> setProfilePhoto(String? dataUrl) async {
    if (dataUrl != null &&
        (dataUrl.length > 400000 || !dataUrl.startsWith('data:image/'))) {
      throw ArgumentError('That photo is too large.');
    }
    profile = Profile(
      displayName: profile.displayName,
      username: profile.username,
      code: profile.code,
      photo: dataUrl,
      bio: profile.bio,
    );
    await db.setSetting('profile_photo', dataUrl);
    notifyListeners();
  }

  Future<void> _persistUsername(String? pending, String status) async {
    usernamePending = pending;
    usernameStatus = status;
    await db.setSetting('username_pending', pending);
    await db.setSetting('username_status', status);
    notifyListeners();
  }

  /// Claim/change @username with signed proof (PWA flow).
  /// The entered name is saved on this phone FIRST (pending), so
  /// returning to Profile always shows it prefilled — saved,
  /// pending (offline) or taken — never blank, never re-asked.
  Future<String> claimUsername(String raw) async {
    final reason = Usernames.validate(raw);
    if (reason != null) {
      throw ArgumentError(switch (reason) {
        'reserved' => 'That username is reserved.',
        'too_short' => 'Username needs at least 3 characters.',
        'too_long' => 'Username can be at most 20 characters.',
        _ => 'Use lowercase letters, digits, dots and underscores.',
      });
    }
    final username = Usernames.normalize(raw);
    if (profile.username == username) {
      await _persistUsername(null, 'saved');
      return username;
    }
    // Save immediately, before any network call.
    await _persistUsername(username, 'pending');
    final available = await api.usernameAvailable(username);
    if (available == false) {
      await _persistUsername(username, 'taken');
      throw StateError(strings.usernameTaken(username));
    }
    final change = profile.username != null;
    final proof = await NostrEvent.sign(
      secret: identity.secret,
      kind: 1,
      tags: const [
        ['c', 'username'],
      ],
      content: jsonEncode({
        'action': change ? 'username-change' : 'username-claim',
        'username': change ? profile.username : username,
        if (change) 'newUsername': username,
        'ts': DateTime.now().millisecondsSinceEpoch,
      }),
    );
    try {
      await api.claimUsername(
        username: username,
        proof: proof.toJson(),
        change: change,
      );
    } on ApiException catch (e) {
      if (e.statusCode == 409) {
        await _persistUsername(username, 'taken');
        throw StateError(strings.usernameTaken(username));
      }
      // Offline/server error: stays saved as pending, retried on
      // next open. Never silently lost, never re-asked.
      await _persistUsername(username, 'pending');
      throw StateError(strings.usernamePending(username));
    }
    profile = Profile(
      displayName: profile.displayName,
      username: username,
      code: profile.code,
      photo: profile.photo,
      bio: profile.bio,
    );
    await db.setSetting('username', username);
    await _persistUsername(null, 'saved');
    return username;
  }

  // ---- polls ----
  Future<Message> sendPoll(
    Chat chat, {
    required String question,
    required List<String> options,
    bool allowMultiple = true,
    String voterVis = 'everyone',
    int endAt = 0,
  }) async {
    await _requireCanSend(chat);
    final poll = PollData.fromWire({
      'question': question,
      'options': options,
      'allowMultiple': allowMultiple,
      'voterVis': voterVis,
      'endAt': endAt,
    });
    if (poll == null) {
      throw ArgumentError('A poll needs a question and 2–12 options.');
    }
    final seen = <String>{};
    for (final o in poll.options) {
      if (!seen.add(o.toLowerCase())) {
        throw ArgumentError('Poll options must be different.');
      }
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final message = Message(
      id: Ids.newId('msg'),
      chatId: chat.id,
      sender: profile.displayName,
      senderId: identity.deviceId,
      senderPubkey: identity.publicKeyHex,
      body: poll.question,
      createdAt: now,
      expiresAt: chat.disappearMs > 0 ? now + chat.disappearMs : null,
      status: chat.kind == ChatKind.saved
          ? MessageStatus.sent
          : MessageStatus.pending,
      poll: poll,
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

  Future<List<PollVote>> pollVotes(Message poll) =>
      db.pollVotes(poll.chatId, poll.id);

  Future<String> _myVoteKey(Message poll) async {
    if (!(poll.poll?.anonymous ?? false)) return identity.deviceId ?? '';
    final key = 'poll_anon:${poll.id}';
    var token = await db.setting(key);
    if (token == null || token.isEmpty) {
      token = 'anon-${Ids.newId('x').substring(2)}';
      await db.setSetting(key, token);
    }
    return token;
  }

  Future<bool> myVotedFor(Message poll, int optionIdx) async {
    final mine = await db.pollVote(
      poll.chatId,
      poll.id,
      await _myVoteKey(poll),
    );
    return mine?.options.contains(optionIdx) ?? false;
  }

  Future<void> toggleVote(Chat chat, Message poll, int optionIdx) async {
    if (poll.poll == null ||
        poll.poll!.endedAtTime(DateTime.now().millisecondsSinceEpoch)) {
      return;
    }
    final key = await _myVoteKey(poll);
    final mine = await db.pollVote(chat.id, poll.id, key);
    final has = mine?.options.contains(optionIdx) ?? false;
    final event = {
      'kind': 'vote',
      'v': 1,
      'id': 'v_${Ids.newId('x').substring(2)}',
      'pollId': poll.id,
      'optionIdx': optionIdx,
      'remove': has,
      'byId': key,
      'anonToken': poll.poll!.anonymous,
      'byName': poll.poll!.anonymous ? 'Anonymous' : profile.displayName,
      'ts': DateTime.now().millisecondsSinceEpoch,
    };
    if (sync != null) {
      await sync!.sendSideEvent(chat.id, 'votes', event);
    } else {
      // Local-only (saved/tests): apply through the same rules.
      final options = has
          ? (mine!.options.where((o) => o != optionIdx).toList())
          : poll.poll!.allowMultiple
          ? ({...?mine?.options, optionIdx}.toList()..sort())
          : [optionIdx];
      await db.savePollVote(
        PollVote(
          chatId: chat.id,
          pollId: poll.id,
          byId: key,
          byName: event['byName'] as String,
          options: options,
          ts: event['ts'] as int,
        ),
      );
    }
    notifyListeners();
  }

  Future<void> endPoll(Chat chat, Message poll) async {
    if (!poll.mine || poll.poll == null) return;
    final event = {
      'kind': 'poll-end',
      'v': 1,
      'id': 'pe_${Ids.newId('x').substring(2)}',
      'pollId': poll.id,
      'byId': identity.deviceId ?? '',
      'byName': profile.displayName,
      'ts': DateTime.now().millisecondsSinceEpoch,
    };
    if (sync != null) {
      await sync!.sendSideEvent(chat.id, 'votes', event);
    } else {
      await db.updatePoll(
        poll.id,
        poll.poll!.copyWith(ended: true, endedTs: event['ts'] as int),
      );
    }
    notifyListeners();
  }

  // ---- safety numbers / identity change ----
  Future<String?> safetyNumber(Chat chat) async {
    final peer = chat.peerPubkey;
    if (peer == null || peer.isEmpty) return null;
    return crypto.safetyNumber(peer);
  }

  Future<bool> identityChangedFor(Chat chat) async {
    final peer = chat.peerPubkey;
    if (peer == null) return false;
    return await db.setting('identity_changed:$peer') != null;
  }

  Future<void> confirmIdentity(Chat chat) async {
    final peer = chat.peerPubkey;
    if (peer != null) await db.setSetting('identity_changed:$peer', null);
    notifyListeners();
  }

  // ---- account & recovery ----
  Future<Map<String, dynamic>> _buildBundle() async {
    await identity.ensureIdentity();
    final signal = await crypto.exportSignalIdentity();
    if (signal == null) {
      throw StateError('Encryption is not ready yet. Try again in a moment.');
    }
    final groups = <Map<String, dynamic>>[];
    final dms = <Map<String, dynamic>>[];
    for (final c in await db.chats()) {
      if (c.kind == ChatKind.group && !c.left) {
        groups.add({
          'id': c.id,
          'name': c.title,
          'logo': c.logo ?? '',
          'joinedAt': c.createdAt,
        });
      } else if (c.kind == ChatKind.dm && c.peerPubkey != null) {
        dms.add({
          'peerPub': c.peerPubkey,
          'roomId': c.id,
          'name': c.title,
          'logo': '',
          'code': c.code ?? '',
          'country': '',
          'joinedAt': c.lastAt,
          if (c.username != null) 'username': c.username,
        });
      }
    }
    return {
      'kind': 'x-group-recovery',
      'v': 1,
      'exportedAt': DateTime.now().millisecondsSinceEpoch,
      'identity': {
        'v': 2,
        'kind': 'x-group-identity',
        'app': 'X Group',
        'nostrSk': identity.secretHex,
        'signal': signal,
        'profile': {
          'name': profile.displayName,
          if (profile.username != null) 'username': profile.username,
          'deviceId': identity.deviceId,
          if (profile.photo != null) 'photo': profile.photo,
          if (profile.bio != null) 'bio': profile.bio,
          if (profile.code != null)
            'code': {'code': profile.code, 'seq': 1, 'provisional': false},
        },
      },
      'groups': groups.take(100).toList(),
      'dms': dms.take(200).toList(),
      'settings': {
        'gc_theme': themeMode == 'dark' ? 'dark' : 'light',
        'gc_notif_v1': showPreview ? '1' : '0',
        'gc_enter_send_v1': enterSend ? '1' : '0',
        'gc_auto_download_v1': autoDownloadMedia ? '1' : '0',
        'gc_directory_findable_v1': directoryFindable ? '1' : '0',
        'gc_hide_online_v1': hideOnline ? '1' : '0',
      },
    };
  }

  Future<String> _encryptBundle(
    String password, {
    String? recoveryCode,
    Map<String, dynamic>? plain,
  }) async {
    final bundle = plain ?? await _buildBundle();
    final enc = await RecoveryCrypto.encryptEnvelope(
      jsonEncode(bundle),
      password: password,
      recoveryCode: recoveryCode,
      existingKey: _bundleKey,
      existingRecoveryWrap: _recoveryWrap,
      existingGoogleWrap: _googleWrap,
    );
    _bundleKey = enc.bundleKey;
    _recoveryWrap = enc.recoveryWrap;
    _googleWrap = enc.googleWrap;
    return enc.envelope;
  }

  Future<void> _applyBundle(Map<String, dynamic> bundle) async {
    if (bundle['kind'] != 'x-group-recovery') {
      throw const FormatException('bad bundle');
    }
    final id = bundle['identity'];
    if (id is! Map) throw const FormatException('bad bundle');
    final prof = id['profile'] is Map ? id['profile'] as Map : const {};
    final okIdentity = await identity.importIdentity(
      nostrSkHex: (id['nostrSk'] as String?) ?? '',
      deviceId: prof['deviceId'] as String?,
    );
    if (!okIdentity) throw const FormatException('bad identity');
    final signal = id['signal'];
    if (signal is Map) {
      final ok = await crypto.importSignalIdentity(
        Map<String, dynamic>.from(signal),
      );
      if (!ok) throw const FormatException('bad signal identity');
    }
    profile = Profile(
      displayName: (prof['name'] as String?)?.trim().isNotEmpty == true
          ? (prof['name'] as String).trim()
          : profile.displayName,
      username: (prof['username'] as String?) ?? profile.username,
      code: prof['code'] is Map
          ? (prof['code'] as Map)['code'] as String?
          : profile.code,
      photo: (prof['photo'] as String?) ?? profile.photo,
      bio: (prof['bio'] as String?) ?? profile.bio,
    );
    await db.setSetting('display_name', profile.displayName);
    await db.setSetting('username', profile.username);
    usernamePending = null;
    usernameStatus = profile.username != null ? 'saved' : 'none';
    await db.setSetting('username_pending', null);
    await db.setSetting('username_status', usernameStatus);
    await db.setSetting('code', profile.code);
    await db.setSetting('profile_photo', profile.photo);
    await db.setSetting('profile_bio', profile.bio);
    final now = DateTime.now().millisecondsSinceEpoch;
    final groups = bundle['groups'];
    if (groups is List) {
      for (final g in groups.take(100)) {
        if (g is Map &&
            g['id'] is String &&
            RegExp(r'^gc-[a-z0-9]{10}$').hasMatch(g['id'] as String)) {
          await db.insertChatIfAbsent(
            Chat(
              id: g['id'] as String,
              kind: ChatKind.group,
              title: (g['name'] as String?) ?? 'Group',
              logo: (g['logo'] as String?)?.isEmpty == true
                  ? null
                  : g['logo'] as String?,
              lastAt: now,
              createdAt: (g['joinedAt'] as num?)?.toInt() ?? now,
            ),
          );
        }
      }
    }
    final dms = bundle['dms'];
    if (dms is List) {
      for (final d in dms.take(200)) {
        if (d is Map &&
            d['peerPub'] is String &&
            RegExp(r'^[0-9a-f]{64}$').hasMatch(d['peerPub'] as String) &&
            d['roomId'] is String) {
          await db.insertChatIfAbsent(
            Chat(
              id: d['roomId'] as String,
              kind: ChatKind.dm,
              title: (d['name'] as String?) ?? 'X Group user',
              username: d['username'] as String?,
              code: (d['code'] as String?)?.isEmpty == true
                  ? null
                  : d['code'] as String?,
              peerPubkey: d['peerPub'] as String,
              lastAt: now,
            ),
          );
        }
      }
    }
    await reloadChats();
    unawaited(sync?.syncNow() ?? Future.value());
  }

  Future<void> _backupNow() async {
    if (_accountPassword == null || _recoveryBlocked) return;
    final envelope = await _encryptBundle(_accountPassword!);
    await api.uploadBundle(envelope);
    lastBackupAt = '${DateTime.now().millisecondsSinceEpoch}';
    await db.setSetting('last_backup_at', lastBackupAt);
  }

  /// Sign in + restore identity/groups/DMs from encrypted bundle.
  /// Returns a plain-language outcome for the UI.
  Future<String> signIn(String username, String password) async {
    final result = await api.login(
      username.trim(),
      password,
      deviceId: identity.deviceId,
      pubkey: identity.publicKeyHex,
    );
    accountUsername = result.username;
    hasRecoveryCode = result.hasRecoveryCode;
    await db.setSetting('account_username', result.username);
    final bundleText = result.bundle;
    if (bundleText is String && bundleText.isNotEmpty) {
      try {
        final dec = await RecoveryCrypto.decryptEnvelope(
          bundleText,
          password,
          'password',
        );
        _bundleKey = dec.bundleKey;
        _recoveryWrap = dec.recoveryWrap;
        _googleWrap = dec.googleWrap;
        _googleWrap = dec.googleWrap;
        final plain = jsonDecode(dec.plainText) as Map<String, dynamic>;
        await _applyBundle(plain);
        _accountPassword = password;
        _recoveryBlocked = false;
        notifyListeners();
        return 'Identity restored on this phone.';
      } catch (_) {
        _recoveryBlocked = true;
        notifyListeners();
        return 'Signed in, but the saved backup could not be opened with this password. Nothing was changed.';
      }
    }
    _accountPassword = password;
    _recoveryBlocked = false;
    try {
      await _backupNow();
    } catch (_) {}
    notifyListeners();
    return 'Signed in. Your identity is backed up (encrypted).';
  }

  /// Create account; returns the one-time recovery code to show.
  Future<String> createAccount(String username, String password) async {
    if (password.length < 8) {
      throw ArgumentError('Password needs at least 8 characters.');
    }
    final code = RecoveryCrypto.generateRecoveryCode();
    final envelope = await _encryptBundle(password, recoveryCode: code);
    final result = await api.register(
      username.trim(),
      password,
      bundle: envelope,
      recoveryCode: code,
      deviceId: identity.deviceId,
      pubkey: identity.publicKeyHex,
    );
    accountUsername = result.username;
    hasRecoveryCode = true;
    _accountPassword = password;
    _recoveryBlocked = false;
    await db.setSetting('account_username', result.username);
    notifyListeners();
    return code;
  }

  Future<void> signOut() async {
    await api.logout();
    await sessionStore.clear();
    accountUsername = null;
    accountEmail = null;
    emailVerified = null;
    _accountPassword = null;
    _bundleKey = null;
    _recoveryWrap = null;
    _googleWrap = null;
    await db.setSetting('account_username', null);
    notifyListeners();
  }

  Future<void> changeAccountPassword(String current, String next) async {
    if (next.length < 8) {
      throw ArgumentError('Password needs at least 8 characters.');
    }
    final envelope = await _encryptBundle(next);
    await api.changePassword(
      currentPassword: current,
      newPassword: next,
      bundle: envelope,
    );
    _accountPassword = next;
    notifyListeners();
  }

  /// Regenerate recovery code; returns it for one-time display.
  Future<String> regenerateRecoveryCode() async {
    final password = _accountPassword;
    if (password == null) {
      throw StateError('Sign in again to create a new recovery code.');
    }
    final code = RecoveryCrypto.generateRecoveryCode();
    final envelope = await _encryptBundle(password, recoveryCode: code);
    await api.setRecoveryCode(code, bundle: envelope);
    hasRecoveryCode = true;
    notifyListeners();
    return code;
  }

  /// Forgot password: code opens bundle on-device, re-wrap under
  /// new password, server revokes old sessions.
  Future<String> forgotPassword(
    String username,
    String recoveryCode,
    String newPassword,
  ) async {
    if (newPassword.length < 8) {
      throw ArgumentError('Password needs at least 8 characters.');
    }
    final step1 = await api.forgotBundle(username.trim(), recoveryCode);
    Map<String, dynamic>? plain;
    final bundleText = step1.bundle;
    if (bundleText is String && bundleText.isNotEmpty) {
      final dec = await RecoveryCrypto.decryptEnvelope(
        bundleText,
        recoveryCode,
        'recovery',
      );
      _bundleKey = dec.bundleKey;
      _recoveryWrap = dec.recoveryWrap;
      _googleWrap = dec.googleWrap;
      plain = jsonDecode(dec.plainText) as Map<String, dynamic>;
    }
    final envelope = plain == null
        ? null
        : await _encryptBundle(newPassword, plain: plain);
    final result = await api.forgotReset(
      username: username.trim(),
      recoveryCode: recoveryCode,
      newPassword: newPassword,
      bundle: envelope,
      deviceId: identity.deviceId,
      pubkey: identity.publicKeyHex,
    );
    accountUsername = result.username;
    hasRecoveryCode = true;
    _accountPassword = newPassword;
    _recoveryBlocked = false;
    await db.setSetting('account_username', result.username);
    if (plain != null) await _applyBundle(plain);
    notifyListeners();
    return 'Password reset. Identity restored on this phone.';
  }

  Future<void> deleteAccount() async {
    await api.deleteAccount();
    await sessionStore.clear();
    accountUsername = null;
    _accountPassword = null;
    _bundleKey = null;
    _recoveryWrap = null;
    _googleWrap = null;
    await db.setSetting('account_username', null);
    notifyListeners();
  }

  // ---- auth phase 2 ----

  Future<void> setBio(String bio) async {
    final clean = bio.trim();
    if (clean.length > 160) {
      throw ArgumentError('Bio is 160 characters max.');
    }
    profile = Profile(
      displayName: profile.displayName,
      username: profile.username,
      code: profile.code,
      photo: profile.photo,
      bio: clean.isEmpty ? null : clean,
    );
    await db.setSetting('profile_bio', profile.bio);
    notifyListeners();
  }

  Future<bool> get onboardingDone async =>
      (await db.setting('onboarding_done')) == '1';

  Future<void> markOnboardingDone() => db.setSetting('onboarding_done', '1');

  /// Shared tail for v2 sign-in/register/Google/refresh results.
  /// CRITICAL E2EE rule: auth never replaces identity by itself.
  /// The bundle is applied only when it decrypts on this device
  /// (password, recovery code, or opt-in Google wrap). A bundle
  /// that cannot be opened leaves the current identity untouched
  /// and blocks auto-backup so it is never overwritten.
  Future<String> _applyAuthResult(
    AuthResult result, {
    String? password,
    String? googleSecret,
  }) async {
    accountUsername = result.username.isEmpty
        ? accountUsername
        : result.username;
    accountEmail = result.email ?? accountEmail;
    emailVerified = result.emailVerified ?? emailVerified;
    accountStatus = result.accountStatus;
    deleteAfter = result.deleteAfter;
    googleWrapEnabled = result.googleWrapEnabled;
    hasPassword = result.hasPassword ?? hasPassword;
    hasRecoveryCode = result.hasRecoveryCode ?? hasRecoveryCode;
    if (accountUsername != null) {
      await db.setSetting('account_username', accountUsername);
    }
    if (result.refreshToken != null && result.refreshToken!.isNotEmpty) {
      await sessionStore.save(
        refreshToken: result.refreshToken!,
        username: accountUsername,
      );
    }
    final bundleText = result.bundle;
    if (bundleText is String && bundleText.isNotEmpty) {
      final attempts = <(String, String)>[
        if (password != null) (password, 'password'),
        if (googleSecret != null && googleSecret.isNotEmpty)
          (googleSecret, 'google'),
      ];
      for (final (secret, which) in attempts) {
        try {
          final dec = await RecoveryCrypto.decryptEnvelope(
            bundleText,
            secret,
            which,
          );
          _bundleKey = dec.bundleKey;
          _recoveryWrap = dec.recoveryWrap;
          _googleWrap = dec.googleWrap;
          final plain = jsonDecode(dec.plainText) as Map<String, dynamic>;
          await _applyBundle(plain);
          if (password != null) _accountPassword = password;
          _recoveryBlocked = false;
          notifyListeners();
          return 'Identity restored on this phone.';
        } catch (_) {
          // Try the next wrap; never partially apply.
        }
      }
      _recoveryBlocked = true;
      notifyListeners();
      return result.bundlePasswordStale
          ? 'Signed in. Your password was reset by email, so the '
                'saved backup needs your recovery code (or Google '
                'recovery) to open. Nothing on this phone changed.'
          : 'Signed in, but the saved backup could not be opened. '
                'Nothing on this phone changed.';
    }
    if (password != null) _accountPassword = password;
    _recoveryBlocked = false;
    notifyListeners();
    return 'Signed in.';
  }

  /// Username-or-email sign-in (v2), falling back to the legacy
  /// username login while the staged server module is not yet
  /// deployed (404). Email identifiers need the v2 server.
  Future<String> signInIdentifier(String identifier, String password) async {
    try {
      final result = await api.loginV2(
        identifier.trim(),
        password,
        deviceId: identity.deviceId,
        deviceLabel: 'This phone',
        pubkey: identity.publicKeyHex,
      );
      return _applyAuthResult(result, password: password);
    } on ApiException catch (e) {
      if (e.statusCode == 404 && !identifier.contains('@')) {
        return signIn(identifier, password);
      }
      rethrow;
    }
  }

  /// Create account with email + verification code. Returns the
  /// one-time recovery code and whether a verification email was
  /// sent (false on the legacy fallback before server deploy).
  Future<({String recoveryCode, bool verificationSent})> createAccountWithEmail(
    String username,
    String email,
    String password,
  ) async {
    if (password.length < 8) {
      throw ArgumentError('Password needs at least 8 characters.');
    }
    final code = RecoveryCrypto.generateRecoveryCode();
    final envelope = await _encryptBundle(password, recoveryCode: code);
    try {
      final result = await api.registerV2(
        username: username.trim(),
        email: email.trim(),
        password: password,
        bundle: envelope,
        recoveryCode: code,
        deviceId: identity.deviceId,
        deviceLabel: 'This phone',
        pubkey: identity.publicKeyHex,
      );
      await _applyAuthResult(result, password: password);
      hasRecoveryCode = true;
      return (recoveryCode: code, verificationSent: true);
    } on ApiException catch (e) {
      if (e.statusCode != 404) rethrow;
      // Staged server not deployed yet: create the legacy account
      // so signup still works; email verification starts once
      // auth_phase2 is deployed (docs/AUTH.md deploy order).
      final result = await api.register(
        username.trim(),
        password,
        bundle: envelope,
        recoveryCode: code,
        deviceId: identity.deviceId,
        pubkey: identity.publicKeyHex,
      );
      accountUsername = result.username;
      accountEmail = email.trim();
      hasRecoveryCode = true;
      _accountPassword = password;
      _recoveryBlocked = false;
      await db.setSetting('account_username', result.username);
      notifyListeners();
      return (recoveryCode: code, verificationSent: false);
    }
  }

  /// Google primary sign-in. Throws a friendly setup message
  /// until the owner supplies OAuth client IDs (docs/AUTH.md).
  Future<String> signInWithGoogle({String? username}) async {
    final identity0 = await googleGateway.signIn();
    final result = await api.googleLogin(
      identity0.idToken,
      username: username,
      deviceId: identity.deviceId,
      deviceLabel: 'This phone',
      pubkey: identity.publicKeyHex,
    );
    if (result.needsUsername) {
      throw StateError('Pick a username to finish creating your account.');
    }
    return _applyAuthResult(result, googleSecret: result.googleSecret);
  }

  /// Rotate the stored refresh token on boot. Identity is NOT
  /// touched here — this only restores the account session.
  Future<bool> restoreSession() async {
    final refresh = await sessionStore.refreshToken();
    if (refresh == null || refresh.isEmpty) return false;
    try {
      final result = await api.refreshSession(refresh);
      await _applyAuthResult(result);
      return true;
    } on ApiException catch (e) {
      if (e.statusCode == 401 || e.statusCode == 404) {
        await sessionStore.clear();
      }
      return false;
    }
  }

  /// Opt-in Google recovery wrap. Requires a signed-in session
  /// with the bundle key in memory (sign in with password first
  /// on this phone). See docs/AUTH.md for the trade-off copy the
  /// UI must show before calling this.
  Future<void> enableGoogleRecovery() async {
    final password = _accountPassword;
    if (password == null || _bundleKey == null) {
      throw StateError(
        'Sign in with your password on this phone first, then '
        'turn on Google recovery.',
      );
    }
    final secret = await api.enableGoogleWrap();
    if (secret.isEmpty) {
      throw StateError('Google recovery could not be enabled.');
    }
    final bundle = await _buildBundle();
    final enc = await RecoveryCrypto.encryptEnvelope(
      jsonEncode(bundle),
      password: password,
      existingKey: _bundleKey,
      existingRecoveryWrap: _recoveryWrap,
      googleSecret: secret,
    );
    _googleWrap = enc.googleWrap;
    await api.uploadBundle(enc.envelope);
    googleWrapEnabled = true;
    notifyListeners();
  }

  Future<void> disableGoogleRecovery() async {
    final password = _accountPassword;
    if (password == null || _bundleKey == null) {
      throw StateError('Sign in with your password first.');
    }
    await api.disableGoogleWrap();
    _googleWrap = null;
    final envelope = await _encryptBundle(password);
    await api.uploadBundle(envelope);
    googleWrapEnabled = false;
    notifyListeners();
  }

  /// DP change (phase 5): square-crop WebP 512, optimistic
  /// initials while processing/uploading, 5/hour rate limit
  /// persisted on-device (server enforces too when signed in).
  /// Failure restores the previous photo — never a blank DP.
  Future<void> setProfilePhotoBytes(List<int> bytes) async {
    final limiter = PhotoChangeRateLimiter.decode(
      await db.setting('photo_change_history'),
    );
    if (!limiter.canChange()) {
      final retry = limiter.retryIn();
      throw StateError(
        'Too many photo changes. Try again in '
        '${retry == null ? 'an hour' : '${retry.inMinutes + 1} minutes'}.',
      );
    }
    final previous = profile.photo;
    photoUpdating = true;
    // Optimistic: initials show immediately.
    profile = Profile(
      displayName: profile.displayName,
      username: profile.username,
      code: profile.code,
      photo: null,
      bio: profile.bio,
    );
    notifyListeners();
    try {
      final processed = ProfilePhotoProcessor.process(bytes, size: 512);
      if (processed == null) {
        throw StateError('That file is not a photo we can read.');
      }
      await setProfilePhoto(processed.dataUrl);
      limiter.record();
      await db.setSetting('photo_change_history', limiter.encode());
      if (accountUsername != null) {
        try {
          await api.uploadProfilePhoto(processed.dataUrl);
        } on ApiException catch (e) {
          if (e.statusCode == 429) rethrow;
          // Offline/old server: local DP stands, syncs later.
        }
      }
    } catch (_) {
      await setProfilePhoto(previous);
      rethrow;
    } finally {
      photoUpdating = false;
      notifyListeners();
    }
  }

  /// Change account @username (phase 5): server keeps the old
  /// handle as a 30-day alias and enforces a 14-day cooldown.
  /// Also claims the new name in the @username registry when
  /// possible; identity/chats are untouched either way.
  Future<String> changeAccountUsername(String newUsername) async {
    final result = await api.changeUsername(newUsername.trim());
    final username = (result['username'] as String?) ?? newUsername.trim();
    accountUsername = username;
    await db.setSetting('account_username', username);
    try {
      await claimUsername(username);
    } catch (_) {
      // Registry claim stays pending/saved on-device (19 Dec rule).
    }
    notifyListeners();
    return username;
  }
}
