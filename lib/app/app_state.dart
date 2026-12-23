import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../core/ids.dart';
import '../core/strings.dart';
import '../data/account/account_prefs.dart';
import '../data/account_service.dart';
import '../data/auth/auth_models.dart';
import '../data/auth/google_auth.dart';
import '../data/auth/google_sign_in_gateway.dart';
import '../data/auth/profile_photo.dart';
import '../data/auth/session_store.dart';
import '../data/api_client.dart';
import '../data/crypto/signal_crypto.dart';
import '../data/database.dart';
import '../data/feature_gaps.dart';
import '../data/translator.dart';
import '../data/device_first.dart';
import '../data/discoverability.dart';
import '../data/identity_service.dart';
import '../data/group_meta.dart';
import '../data/group_roles.dart';
import '../data/group_service.dart';
import '../data/hardening.dart';
import '../data/image_compressor.dart';
import '../data/media_store.dart';
import '../data/sticker_service.dart';
import '../data/updates.dart';
import '../data/models.dart';
import '../data/permission_service.dart';
import '../data/notification_service.dart';
import '../data/p6_settings.dart';
import '../data/proxy_config.dart';
import '../data/settings_reset_code.dart';
import 'package:flutter/services.dart' show MethodChannel;
import '../data/privacy/app_lock_service.dart';
import '../data/privacy/privacy_database.dart';
import '../data/privacy/privacy_models.dart';
import '../data/privacy/two_step_service.dart';
import '../data/fcm_service.dart';
import '../data/wake_service.dart' show wireLineStore, muteUntilKey;
import '../data/transport/mqtt_transport.dart';
import '../data/transport/nostr_transport.dart';
import '../data/transport/transports_config.dart';
import '../data/transport/blossom_client.dart';
import '../data/transport/media_crypto.dart';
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
    AppLockService? appLock,
    TwoStepService? twoStep,
    SettingsResetCodeService? settingsResetCode,
    this.enableSync = true,
  }) : _mqttOverride = mqtt,
       permissions = permissions ?? PermissionService(),
       mediaStore = mediaStore ?? MediaStore(),
       appLock = appLock ?? AppLockService(),
       twoStep = twoStep ?? TwoStepService(),
       settingsResetCode = settingsResetCode ?? SettingsResetCodeService(),
       sessionStore = sessionStore ?? SessionStore(),
       googleGateway = googleGateway ?? PluginGoogleGateway() {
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

  /// App lock (PIN + biometric) and two-step verification for
  /// account actions. Secrets live in the platform keystore.
  final AppLockService appLock;
  final TwoStepService twoStep;

  /// 4-digit code that resets settings only (never identity,
  /// account, chats or E2EE keys). See settings_reset_code.dart.
  final SettingsResetCodeService settingsResetCode;
  bool settingsResetCodeSet = false;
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
  bool smartLargeGroups = true;
  bool autoDownloadMedia = true;
  bool lowRamMode = false;

  /// Notification digest mode (batch bursts per chat).
  bool digestNotifications = false;

  /// Auto-download/download failures by chat for banners.
  final Map<String, List<({Message message, String reason})>> downloadFailures =
      {};

  /// Device-first settings: auto-download per network/type
  /// (photos+audio ON on Wi-Fi and mobile by default) and
  /// Save-to-Gallery (ON by default, album "X Group").
  DeviceFirstSettings deviceFirst = DeviceFirstSettings.defaults;

  /// Settings parity (slice 7), persisted on-device.
  String themeMode = 'system'; // system|light|dark
  String chatWallpaper = 'doodle'; // doodle|plain|marigold
  String language = 'en'; // system|en|hi|mr|gu|ta|bn|te|kn|ml|pa|ur
  double textScale = 1.0; // accessibility, 0.85–1.4

  /// Resolved UI language: 'system' follows the phone locale
  /// (Hindi phones get Hindi, everything else English — the two
  /// shipped translations; never a guessed third language).
  String get effectiveLanguage {
    if (language != 'system') {
      return supportedLanguageCodes.contains(language) ? language : 'en';
    }
    final sys = PlatformDispatcher.instance.locale.languageCode;
    return supportedLanguageCodes.contains(sys) ? sys : 'en';
  }

  AppStrings get strings => AppStrings(effectiveLanguage);

  /// Phase-6 settings (privacy audiences, chats, appearance,
  /// notifications, storage). Persisted as one JSON row; see
  /// p6_settings.dart for defaults and honesty rules.
  P6Settings p6 = P6Settings.defaults;
  bool notifSound = true;
  bool notifVibrate = true;

  /// Mandatory discoverability: every identity is listed in
  /// people search. Always true — there is no opt-out, and no
  /// code path (toggle, reset, backup/restore, migration) may
  /// turn it off. A getter, not a field, so it cannot drift.
  bool get directoryFindable => true;

  /// One-time disclaimer acknowledgement (see
  /// discoverability.dart). New users ack in ID setup;
  /// existing users get the one-time notice on open.
  bool discoverabilityDisclaimerAcked = false;

  /// A username *draft* (usernamePending, saved on every
  /// keystroke so it is never re-asked) is NOT an existing
  /// identity. Counting it here made the one-time disclaimer
  /// gate replace the setup screen after the first character
  /// was typed, so a full username could never be entered.
  /// Only a confirmed @username counts.
  bool get _hasExistingIdentity =>
      identitySetupDone ||
      profile.username != null ||
      accountUsername != null ||
      chats.any((c) => c.kind != ChatKind.saved);

  /// Existing users who predate mandatory discoverability see
  /// the disclaimer once; brand-new users ack inside setup.
  bool get needsDiscoverabilityNotice =>
      ready &&
      DiscoverabilityDisclaimer.needsOneTimeNotice(
        acknowledged: discoverabilityDisclaimerAcked,
        hasExistingIdentity: _hasExistingIdentity,
      );
  bool hideOnline = false;

  /// Privacy (worker6): ghost mode hides online + typing + read
  /// receipts together; each can also be set on its own.
  bool ghostMode = false;
  bool hideTyping = false;
  bool readReceipts = true;
  int defaultDisappearMs = 0;
  StatusAudience statusAudience = const StatusAudience(
    kind: StatusAudienceKind.contacts,
  );
  List<StatusUpdate> statusUpdates = const [];
  List<BlockedPerson> blocked = const [];

  PrivacyGate get privacyGate => PrivacyGate(
    hidePresence:
        ghostMode || hideOnline || p6.lastSeen == PrivacyAudience.nobody,
    hideTyping: ghostMode || hideTyping,
    sendReadReceipts: readReceipts && !ghostMode,
  );

  /// Reciprocity: hide my last-seen/online, stop seeing theirs.
  bool get _hidePresenceBothWays =>
      ghostMode || hideOnline || p6.lastSeen == PrivacyAudience.nobody;

  /// Phase 6 channels: rooms whose signed meta says
  /// `channel:true`, plus rooms this phone chose to follow by
  /// link (meta may not have arrived yet). Channels live in the
  /// Updates tab, never in the Chats list.
  Set<String> channelIds = const {};
  Set<String> channelFollows = const {};
  bool isChannelRoom(String id) =>
      channelIds.contains(id) || channelFollows.contains(id);

  /// Locked chats and channels never appear in the main list.
  // Cached views of [chats]: Home reads these several times per
  // build and every notify rebuilds Home, so re-filtering the
  // whole list per read was pure waste. [chats] is replaced (never
  // mutated) by reloadChats, so identity is a sound cache key.
  List<Chat>? _visibleCacheFor;
  List<Chat> _visibleCache = const [];
  List<Chat> get visibleChats {
    if (!identical(_visibleCacheFor, chats)) {
      _visibleCacheFor = chats;
      _visibleCache = chats
          .where((c) => !c.lockedChat && !isChannelRoom(c.id))
          .toList(growable: false);
    }
    return _visibleCache;
  }

  List<Chat>? _lockedCacheFor;
  List<Chat> _lockedCache = const [];
  List<Chat> get lockedChats {
    if (!identical(_lockedCacheFor, chats)) {
      _lockedCacheFor = chats;
      _lockedCache = chats.where((c) => c.lockedChat).toList(growable: false);
    }
    return _lockedCache;
  }

  bool enterSend = true;
  bool mentionsOnlyLargeGroups = true;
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
  Map<String, dynamic>? _passwordWrap;
  Map<String, dynamic>? _recoveryWrap;
  Map<String, dynamic>? _googleWrap;

  /// Google identity awaiting a username (needsUsername flow).
  /// Memory only, never persisted; cleared on success/sign-out
  /// so confirming the username needs no second account picker.
  GoogleIdentity? _pendingGoogle;
  bool googleWrapEnabled = false;
  String? accountEmail;
  bool? emailVerified;
  String? accountStatus;
  String? deleteAfter;
  bool? hasPassword;
  bool photoUpdating = false;

  /// Phase 6 account prefs (security notifications, scam
  /// alerts, business/creator kind). Local-first; server sync
  /// pending is flagged honestly, never fake-synced.
  AccountPrefs accountPrefs = const AccountPrefs();
  AccountPrefsStore get _accountPrefsStore =>
      AccountPrefsStore(get: db.setting, set: db.setSetting);

  Future<void> setAccountPrefs(AccountPrefs prefs) async {
    accountPrefs = await _accountPrefsStore.saveAndSync(
      prefs,
      api: api,
      signedIn: accountUsername != null,
    );
    notifyListeners();
  }

  bool _recoveryBlocked = false;
  bool ready = false;

  /// Bootstrap failure (e.g. corrupt stored identity): the root
  /// shows an error screen with Retry instead of a stuck splash.
  String? bootstrapError;
  Future<void>? _bootstrapping;

  /// Existing chats/account/profile traces exist but no identity
  /// key could be found. Root must offer sign-in/restore first;
  /// a new identity is created only after explicit confirmation.
  bool identityRestoreRequired = false;
  bool _explicitFreshIdentity = false;

  Future<void> createFreshIdentityAfterRestorePrompt() async {
    _explicitFreshIdentity = true;
    identityRestoreRequired = false;
    await bootstrap();
  }

  Future<void> resumeAfterIdentityRestore() async {
    if (await identity.hasStoredIdentity()) {
      identityRestoreRequired = false;
      await bootstrap();
    }
  }

  Future<void> _persistProfileSnapshot() async {
    if (profile.displayName == 'You' &&
        profile.username == null &&
        usernamePending == null &&
        profile.code == null &&
        accountUsername == null) {
      return;
    }
    try {
      await identity.writeProfileSnapshot({
        'displayName': profile.displayName,
        'username': profile.username,
        'usernamePending': usernamePending,
        'usernameStatus': usernameStatus,
        'code': profile.code,
        'photo': profile.photo,
        'bio': profile.bio,
        'accountUsername': accountUsername,
      });
    } catch (_) {
      // SQLite remains primary; mirror failure must not break use.
    }
  }

  /// True when the saved backup could not be opened: auto-backup
  /// and password/recovery changes are refused so the backup is
  /// never overwritten by a state that cannot read it.
  bool get recoveryBlocked => _recoveryBlocked;

  /// Username whose bundle key is in memory. Auto-backup only
  /// runs for that account — switching accounts must never
  /// upload this device's bundle over another account's backup.
  String? _bundleAccount;

  /// Warnings from the last bundle restore (caps, identity
  /// change) for honest UI copy.
  List<String> lastBundleWarnings = const [];

  /// First-open ID setup finished/skipped on this device.
  bool identitySetupDone = false;

  /// Explicit Logout: back to Welcome (chats stay on phone;
  /// re-login with same Google/email restores the account).
  bool signedOut = false;

  /// Only an explicit Logout tap in this build may send an
  /// existing user back to Welcome. A legacy signed_out flag
  /// (pre-marker builds / update artefacts) must never log
  /// out a signed-in user on update (22 Dec 2026).
  bool signedOutExplicit = false;

  /// The one logout gate every surface checks: only an
  /// explicit Logout stops sync/FCM/notifications/actions.
  bool get _explicitlySignedOut => signedOut && signedOutExplicit;

  bool _pushInitStarted = false;

  /// Cancel every shade alert + badge (logout / cold start
  /// while signed out): no tap/reply target may survive, and
  /// the summary must not resurrect from unread counts.
  Future<void> _cancelAllNotifications() async {
    for (final chat in chats) {
      try {
        await notifications.cancelForChat(chat.id);
      } catch (_) {}
    }
    _lastBadge = 0;
    try {
      await notifications.setBadge(0);
    } catch (_) {}
  }

  /// A successful sign-in (Google, email/username, register,
  /// email reset) clears the explicit-logout gate and resumes
  /// what logout stopped: sync, FCM registration, directory
  /// publish, feature ticker. Idempotent when not signed out.
  Future<void> _clearSignedOutAndResume() async {
    final was = _explicitlySignedOut;
    signedOut = false;
    signedOutExplicit = false;
    await db.setSetting('signed_out', null);
    await db.setSetting('signed_out_explicit', null);
    if (!enableSync || !ready) return;
    if (sync != null) unawaited(sync!.resumeAfterSignIn());
    if (push != null && !_pushInitStarted) {
      _pushInitStarted = true;
      unawaited(
        push!.tryInit().then((_) {
          notifyListeners();
          if (was) unawaited(push!.register());
        }),
      );
    } else if (push != null && was) {
      unawaited(push!.register());
    }
    if (was) {
      _queueDirectoryPublish();
      startFeatureGapTicker();
    }
  }

  /// Directory publish state: pending|published|pending-server.
  /// Never 'off': listing is mandatory, so the only honest
  /// states are published or not-yet-published.
  String directoryPublishState = 'pending';
  bool _directoryPublishInFlight = false;
  bool _directoryPublishQueued = false;

  /// Persisted avatar colour choice (onboarding picker).
  int avatarColorIndex = 0;

  /// Notifications denied after the first-open flow (home banner).
  bool notificationsDenied = false;

  /// A saved username draft does not finish setup: typing the
  /// first character must never swap the setup form (and its
  /// inline disclaimer ack) for another gate mid-entry. The
  /// draft is prefilled here until Create/Skip is tapped.
  bool get needsIdentitySetup =>
      ready &&
      ((signedOut && signedOutExplicit) ||
          (!identitySetupDone &&
              profile.username == null &&
              accountUsername == null &&
              chats.where((c) => c.kind != ChatKind.saved).isEmpty));

  bool get showIdentityBanner =>
      ready && effectiveUsername == null && accountUsername == null;

  /// Slice 6 awareness: room -> (id -> (name, expiryMs)).
  final Map<String, Map<String, (String, int)>> _typers = {};
  final Map<String, Map<String, int>> _online = {};
  final Map<String, int> _lastSeenAt = {}; // room -> last presence ts

  /// Chunked transfer progress by message id (UI progress bars).
  final Map<String, MediaTransfer> transfers = {};
  Timer? _backupTimer;
  Timer? _backupDebounce;
  FcmPushService? push;
  String? lastWakeResult;

  List<String> typingNames(String room) {
    // Reciprocal: hide my typing, don't see theirs.
    if (ghostMode || hideTyping) return const [];
    final now = DateTime.now().millisecondsSinceEpoch;
    final map = _typers[room] ?? const {};
    return map.values
        .where((v) => v.$2 > now)
        .map((v) => v.$1)
        .take(3)
        .toList();
  }

  /// Presence badge data for Home: online count in a group,
  /// peer-online for a DM (presence seen in last 90s). Data
  /// only — rendering is Home's job; stale presence expires
  /// by the same 90s window everywhere.
  ({int online, bool peerOnline}) presenceBadge(Chat chat) {
    final count = onlineCount(chat.id);
    return (online: count, peerOnline: chat.kind == ChatKind.dm && count > 0);
  }

  int onlineCount(String room) {
    if (_hidePresenceBothWays) return 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    return (_online[room] ?? const {}).values
        .where((t) => now - t < 90000)
        .length;
  }

  bool isMemberOnline(String room, String memberId) {
    final at = _online[room]?[memberId];
    return at != null && DateTime.now().millisecondsSinceEpoch - at < 90000;
  }

  /// Presence badge for home/header: DM = peer seen recently in
  /// the DM room; group = anyone online. Hidden when the user
  /// hides their own online status (reciprocity, WhatsApp rule).
  bool chatOnline(Chat chat) {
    if (_hidePresenceBothWays || chat.kind == ChatKind.saved) return false;
    return onlineCount(chat.id) > 0;
  }

  String? presenceLabel(Chat chat) {
    if (_hidePresenceBothWays || chat.kind == ChatKind.saved) return null;
    final typing = typingNames(chat.id);
    if (typing.isNotEmpty) return '${typing.join(', ')} typing…';
    if (chat.kind == ChatKind.group) {
      final n = onlineCount(chat.id);
      return n > 0 ? '$n online' : null;
    }
    if (chatOnline(chat)) return 'online';
    final seen = _lastSeenAt[chat.id];
    if (seen == null) return null;
    final mins = (DateTime.now().millisecondsSinceEpoch - seen) ~/ 60000;
    if (mins < 1) return 'last seen just now';
    if (mins < 60) return 'last seen $mins min ago';
    final hours = mins ~/ 60;
    if (hours < 24) return 'last seen $hours h ago';
    return 'last seen ${hours ~/ 24} d ago';
  }

  bool get pushConfigured => push?.configured ?? false;
  String get pushStatus =>
      push?.transportName ??
      'Local only — closed-app push needs the Firebase project';

  /// Single-flight bootstrap with an honest error state.
  /// A corrupt identity NEVER gets overwritten (IdentityService
  /// throws); the root offers Retry + recovery guidance.
  Future<void> bootstrap() {
    if (ready) return Future.value();
    return _bootstrapping ??= () async {
      try {
        bootstrapError = null;
        await _bootstrapInner();
      } catch (e) {
        bootstrapError = e is StateError
            ? e.message
            : 'X Group could not start on this phone. '
                  'Your chats and identity were not changed. '
                  'Restart the app and try again.';
        ready = false;
        notifyListeners();
      } finally {
        _bootstrapping = null;
      }
    }();
  }

  Future<void> _bootstrapInner() async {
    api.refreshHandler = _refreshAccessToken;
    notifications.onAction = (actionId, chatId, input) {
      unawaited(handleNotificationActionForeground(actionId, chatId, input));
    };
    // Identity preservation gate: if this phone shows evidence
    // of an existing user (profile/account/chats) but the key is
    // missing, STOP and offer restore. Never silently generate
    // a replacement ID on update/partial-clear.
    final traceSettings = await Future.wait([
      db.setting('display_name'),
      db.setting('username'),
      db.setting('username_pending'),
      db.setting('code'),
      db.setting('account_username'),
      db.setting('identity_setup_done'),
      db.setting('language'),
    ]);
    final existingChats = await db.chats();
    final hasExistingTraces =
        (traceSettings[0] != null &&
            traceSettings[0]!.isNotEmpty &&
            traceSettings[0] != 'You') ||
        traceSettings[1] != null ||
        traceSettings[2] != null ||
        traceSettings[3] != null ||
        traceSettings[4] != null ||
        traceSettings[5] == '1' ||
        existingChats.any((c) => c.kind != ChatKind.saved);
    language = traceSettings[6] ?? language;
    if (hasExistingTraces &&
        !_explicitFreshIdentity &&
        !await identity.hasStoredIdentity()) {
      identityRestoreRequired = true;
      ready = false;
      notifyListeners();
      return;
    }
    identityRestoreRequired = false;
    await identity.ensureIdentity(
      allowCreate: !hasExistingTraces || _explicitFreshIdentity,
    );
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
    // Repair a profile lost from SQLite from the secure mirror
    // beside the identity. Real DB values always win.
    final snapshot = await identity.readProfileSnapshot();
    if (snapshot != null) {
      String? snap(String key) {
        final v = snapshot[key];
        return v is String && v.isNotEmpty ? v : null;
      }

      final repairedName =
          profile.displayName == 'You' && snap('displayName') != null
          ? snap('displayName')!
          : profile.displayName;
      final repairedUsername = profile.username ?? snap('username');
      usernamePending ??= snap('usernamePending');
      if (profile.username == null && repairedUsername != null) {
        usernameStatus = snap('usernameStatus') ?? 'saved';
      } else if (usernamePending != null && usernameStatus == 'none') {
        usernameStatus = snap('usernameStatus') ?? 'pending';
      }
      profile = Profile(
        displayName: repairedName,
        username: repairedUsername,
        code: profile.code ?? snap('code'),
        photo: profile.photo ?? snap('photo'),
        bio: profile.bio ?? snap('bio'),
      );
      accountUsername ??= snap('accountUsername');
      if (repairedName != 'You') {
        await db.setSetting('display_name', repairedName);
      }
      if (profile.username != null) {
        await db.setSetting('username', profile.username);
      }
      if (usernamePending != null) {
        await db.setSetting('username_pending', usernamePending);
      }
      await db.setSetting('username_status', usernameStatus);
      if (profile.code != null) await db.setSetting('code', profile.code);
      if (profile.photo != null) {
        await db.setSetting('profile_photo', profile.photo);
      }
      if (profile.bio != null) await db.setSetting('profile_bio', profile.bio);
      if (accountUsername != null) {
        await db.setSetting('account_username', accountUsername);
      }
    }
    themeMode = await db.setting('theme_mode') ?? 'system';
    chatWallpaper = await db.setting('chat_wallpaper') ?? 'doodle';
    language = await db.setting('language') ?? 'en';
    textScale = double.tryParse(await db.setting('text_scale') ?? '') ?? 1.0;
    notifSound = (await db.setting('notif_sound')) != '0';
    notifVibrate = (await db.setting('notif_vibrate')) != '0';
    // Push toggles into the notification service on load (a
    // restart used to silently re-enable sound+vibrate) and
    // persist grouped shade lines across isolates, foreground
    // included — same wiring the wake isolate does.
    notifications.applySoundVibrate(sound: notifSound, vibrate: notifVibrate);
    p6 = P6Settings.decode(await db.setting(P6Settings.storageKey));
    _applyP6ToServices();
    wireLineStore(db, notifications);
    // Mandatory discoverability migration: a stored opt-out
    // ('0', or never set) is forced on, and a stale 'off'
    // publish state becomes 'pending' so the listing is
    // (re)published on this open.
    if (await db.setting(DiscoverabilityDisclaimer.findableSettingKey) != '1') {
      await db.setSetting(DiscoverabilityDisclaimer.findableSettingKey, '1');
    }
    final storedPublishState = await db.setting(
      DiscoverabilityDisclaimer.publishStateSettingKey,
    );
    directoryPublishState =
        storedPublishState == 'published' ||
            storedPublishState == 'pending-server'
        ? storedPublishState!
        : 'pending';
    if (storedPublishState != directoryPublishState) {
      await db.setSetting(
        DiscoverabilityDisclaimer.publishStateSettingKey,
        directoryPublishState,
      );
    }
    discoverabilityDisclaimerAcked =
        (await db.setting(DiscoverabilityDisclaimer.ackSettingKey)) == '1';
    identitySetupDone = (await db.setting('identity_setup_done')) == '1';
    signedOut = (await db.setting('signed_out')) == '1';
    signedOutExplicit = (await db.setting('signed_out_explicit')) == '1';
    if (signedOut && !signedOutExplicit) {
      // Heal legacy flag: existing identity/session wins.
      signedOut = false;
      await db.setSetting('signed_out', null);
    }
    avatarColorIndex =
        (int.tryParse(await db.setting('avatar_color') ?? '') ?? 0).clamp(0, 5);
    accountEmail = await db.setting('account_email');
    accountPrefs = await _accountPrefsStore.load();
    try {
      notificationsDenied =
          (await db.setting(PermissionFlow.doneKey)) == '1' &&
          !(await permissions.status(AppPermission.notifications)).usable;
    } catch (_) {
      notificationsDenied = false;
    }
    if (profile.code == null ||
        !RegExp(r'^[0-9A-Z]{4}$').hasMatch(profile.code!)) {
      profile = Profile(
        displayName: profile.displayName,
        username: profile.username,
        code: generateProfileCode(),
        photo: profile.photo,
        bio: profile.bio,
      );
      await db.setSetting('code', profile.code);
    }
    await _persistProfileSnapshot();
    hideOnline = (await db.setting('hide_online')) == '1';
    ghostMode = (await db.setting('ghost_mode')) == '1';
    hideTyping = (await db.setting('hide_typing')) == '1';
    readReceipts = (await db.setting('read_receipts')) != '0';
    defaultDisappearMs =
        int.tryParse(await db.setting('default_disappear_ms') ?? '') ?? 0;
    statusAudience = StatusAudience.decode(await db.setting('status_audience'));
    settingsResetCodeSet = await settingsResetCode.isSet;
    await appLock.load();
    await twoStep.load();
    await SecureWindow.setSecure(appLock.enabled);
    // Status expiry cleanup on every open (24h life).
    for (final path in await db.deleteExpiredStatus()) {
      try {
        await mediaStore.deleteFile(path);
      } catch (_) {}
    }
    enterSend = (await db.setting('enter_send')) != '0';
    mentionsOnlyLargeGroups =
        (await db.setting('mentions_only_large_groups')) != '0';
    lastBackupAt = await db.setting('last_backup_at');
    accountUsername ??= await db.setting('account_username');
    lastChatId = await db.setting('last_chat_id');
    showPreview = (await db.setting('show_preview')) != '0';
    smartLargeGroups = (await db.setting('smart_large_groups')) != '0';
    autoDownloadMedia = (await db.setting('auto_download_media')) != '0';
    lowRamMode = (await db.setting('low_ram_mode')) == '1';
    digestNotifications = (await db.setting('digest_notifications')) == '1';
    try {
      final raw = await db.setting('device_first_settings');
      deviceFirst = DeviceFirstSettings.fromJson(
        raw == null ? null : jsonDecode(raw) as Map<String, dynamic>,
      );
    } catch (_) {
      deviceFirst = DeviceFirstSettings.defaults;
    }
    if (await db.chat('saved') == null) {
      await db.upsertChat(
        const Chat(id: 'saved', kind: ChatKind.saved, title: 'Saved messages'),
      );
    }
    await reloadChats();
    ready = true;
    notifyListeners();
    // Ticker only in the real app: tests (enableSync: false)
    // drive processDueFeatureGaps manually, and a periodic
    // timer would hang widget-test pumpAndSettle.
    if (enableSync && !_explicitlySignedOut) startFeatureGapTicker();
    // Claim a saved-but-pending username in the background.
    if (!_explicitlySignedOut &&
        usernamePending != null &&
        usernameStatus == 'pending') {
      unawaited(claimUsername(usernamePending!).then((_) {}, onError: (_) {}));
    }
    if (enableSync) {
      if (_explicitlySignedOut) {
        // Cold start after Logout: Welcome only. No directory
        // publish, no session restore, no sync/FCM start
        // (below), and no shade alert survives to tap/reply.
        unawaited(_cancelAllNotifications());
      } else {
        // Mandatory discoverability: (re)publish the people-
        // search listing on every open, so migrated/opted-out
        // and stale listings heal without any user action.
        _queueDirectoryPublish();
        // Persistent session: rotate the stored refresh token.
        // Failure (offline/expired) never blocks chat or identity.
        unawaited(restoreSession().then((_) {}, onError: (_) {}));
      }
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
        mentionsOnlyLargeGroups: mentionsOnlyLargeGroups,
        deviceFirst: deviceFirst,
        groupService: groups,
        crypto: crypto,
        privacyGate: () => privacyGate,
        p6: p6,
      );
      sync!.digestNotifications = digestNotifications;
      sync!.onDownloadFailed = (message, reason) {
        final list = downloadFailures[message.chatId] ??= [];
        list.removeWhere((f) => f.message.id == message.id);
        list.add((message: message, reason: reason));
        notifyListeners();
      };
      sync!.onTransfer = (t) {
        transfers[t.messageId] = t;
        // Chunk progress can fire many times a second; coalesce.
        notifyEphemeral();
      };
      unawaited(
        db.transfers().then((rows) {
          for (final t in rows) {
            transfers[t.messageId] = t;
          }
          notifyListeners();
        }),
      );
      sync!.onTyping = (room, id, name) {
        final now = DateTime.now().millisecondsSinceEpoch;
        final roomTypers = _typers[room] ??= {};
        roomTypers[id] = (name, now + 4000);
        // Bound the map: expired typers are never read again.
        if (roomTypers.length > 64) {
          roomTypers.removeWhere((_, v) => v.$2 <= now);
        }
        // Every typer in a big group re-notifies every ~2s; a
        // full-app rebuild per packet is the "overloaded phone"
        // feel. Coalesce to a few rebuilds a second (leading edge
        // is immediate, so "typing…" still appears at once).
        notifyEphemeral();
      };
      sync!.onPresence = (room, id, name) {
        final now = DateTime.now().millisecondsSinceEpoch;
        final roomOnline = _online[room] ??= {};
        roomOnline[id] = now;
        _lastSeenAt[room] = now;
        // Presence heartbeats from hundreds of members must not
        // rebuild the whole app per packet, and stale entries
        // must not accumulate forever.
        if (roomOnline.length > 256) {
          roomOnline.removeWhere((_, t) => now - t >= 90000);
        }
        notifyEphemeral();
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
      sync!.lowRam = LowRamPolicy(enabled: lowRamMode);
      unawaited(_explicitlySignedOut ? sync!.stopForSignOut() : sync!.start());
      // FCM scaffold: live only when google-services.json exists;
      // wake = pull ciphertext, decrypt on-device, notify locally.
      push = FcmPushService(
        api: api,
        deviceId: () => identity.deviceId ?? '',
        // Room interest for wake targeting: joined chats wake,
        // muted chats are excluded server-side too.
        // ALL joined groups + DMs wake; 'checking' groups too
        // (user just joined — messages before meta resolves
        // must still alert). Waiting/declined/left never wake.
        // Muted chats stay in rooms + muted list: the server
        // excludes them, and unmuting is one re-register.
        // Signed out: no room interest and no pubkey proof,
        // so an FCM token rotation behind Welcome can never
        // re-register this phone for wakes.
        rooms: () => _explicitlySignedOut
            ? (rooms: const <String>[], muted: const <String>[])
            : (
                rooms: chats
                    .where(
                      (c) =>
                          !c.left &&
                          (c.joinState == 'joined' ||
                              c.joinState == 'checking'),
                    )
                    .map((c) => c.id)
                    .where(Rooms.isValid)
                    .toList(),
                muted: chats
                    .where((c) => c.muted && !c.left)
                    .map((c) => c.id)
                    .where(Rooms.isValid)
                    .toList(),
              ),
        secret: () => identity.secret,
        pubkey: () => _explicitlySignedOut ? '' : (identity.publicKeyHex ?? ''),
        onWake: (wake) async {
          if (_explicitlySignedOut) return;
          final room = wake.room;
          // Shade tap: the FCM floor already alerted for this
          // mid — claim it so the pull below cannot re-alert,
          // clear the floor, and open the exact chat (which
          // marks read + cancels local alert). Without this
          // the tap landed on Home unread and the same
          // notification kept returning on every open.
          if (wake.opened && room != null && Rooms.isValid(room)) {
            final mid = wake.messageId;
            if (mid != null && mid.isNotEmpty) {
              await db.claimNotification(mid, room);
            }
            await notifications.cancelFcmFloor(room);
          }
          var filed = 0;
          if (room != null && Rooms.isValid(room)) {
            filed = await sync?.wakeRoom(room) ?? 0;
          }
          await sync?.syncNow();
          await reloadChats();
          await db.setSetting(
            'last_wake_result',
            '${DateTime.now().toLocal().hour.toString().padLeft(2, '0')}:'
                '${DateTime.now().toLocal().minute.toString().padLeft(2, '0')} '
                '${filed > 0 ? 'notified' : 'already-read'}'
                '${filed > 0 ? ', $filed new' : ''} (foreground)',
          );
          lastWakeResult = await db.setting('last_wake_result');
          notifyListeners();
          if (wake.opened && room != null && Rooms.isValid(room)) {
            notifications.onTapChat?.call(room);
          }
        },
      );
      if (!_explicitlySignedOut) {
        _pushInitStarted = true;
        unawaited(push!.tryInit().then((_) => notifyListeners()));
      }
    }
  }

  bool _disposed = false;

  /// Coalescing window for ephemeral signals (presence, typing,
  /// transfer progress). These arrive per-packet from the network
  /// — in a large group that is many per second — and each one
  /// used to rebuild the whole app (root AnimatedBuilder + Home +
  /// open chat's DB reload). Leading edge notifies immediately;
  /// further signals inside the window collapse into ONE trailing
  /// notify, so the UI still settles on the latest state.
  static const ephemeralNotifyWindow = Duration(milliseconds: 250);
  Timer? _ephemeralTimer;
  int _lastEphemeralNotifyAt = 0;

  void notifyEphemeral() {
    if (_disposed) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final since = now - _lastEphemeralNotifyAt;
    if (since >= ephemeralNotifyWindow.inMilliseconds) {
      _ephemeralTimer?.cancel();
      _ephemeralTimer = null;
      _lastEphemeralNotifyAt = now;
      super.notifyListeners();
      return;
    }
    _ephemeralTimer ??= Timer(
      Duration(milliseconds: ephemeralNotifyWindow.inMilliseconds - since),
      () {
        _ephemeralTimer = null;
        if (_disposed) return;
        _lastEphemeralNotifyAt = DateTime.now().millisecondsSinceEpoch;
        super.notifyListeners();
      },
    );
  }

  @override
  void notifyListeners() {
    if (_disposed) return;
    // A real change rebuilds everything anyway; a pending
    // ephemeral trailing notify would be a redundant rebuild.
    _ephemeralTimer?.cancel();
    _ephemeralTimer = null;
    _lastEphemeralNotifyAt = DateTime.now().millisecondsSinceEpoch;
    super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _ephemeralTimer?.cancel();
    _backupTimer?.cancel();
    _backupDebounce?.cancel();
    _gapTimer?.cancel();
    unawaited(sync?.dispose() ?? Future.value());
    super.dispose();
  }

  static Set<String> _decodeIdSet(String? raw) {
    if (raw == null || raw.isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .whereType<String>()
            .where((id) => RegExp(r'^gc-[a-z0-9]{10}$').hasMatch(id))
            .take(ChannelCaps.maxChannelsPerPhone)
            .toSet();
      }
    } catch (_) {}
    return const {};
  }

  Future<void>? _reloadInFlight;
  bool _reloadDirty = false;
  int? _lastBadge;

  /// Reload the chat list + side state and notify.
  ///
  /// Single-flight with a dirty flag: sync calls this per inbound
  /// message/profile/meta event, and a burst (group history sync,
  /// presence/profile fan-in) used to queue that many full
  /// reloads — 7 sequential DB queries + a whole-app rebuild
  /// each — back to back. Now concurrent callers share one run,
  /// and at most one extra run happens if a caller arrived while
  /// a run was in flight (so a write-then-reload caller still
  /// sees its own write: the rerun reads after it).
  Future<void> reloadChats() {
    if (_reloadInFlight != null) {
      _reloadDirty = true;
      return _reloadInFlight!;
    }
    return _reloadInFlight = () async {
      try {
        do {
          _reloadDirty = false;
          await _reloadChatsOnce();
        } while (_reloadDirty && !_disposed);
      } finally {
        _reloadInFlight = null;
      }
    }();
  }

  Future<void> _reloadChatsOnce() async {
    // Sequential on purpose: sqflite serializes on one connection
    // lock anyway, so "parallel" queries only queue on that lock
    // (and wedge it under fake-async in widget tests). The win is
    // the single-flight above, not query parallelism.
    chats = await db.chats();
    lastWakeResult = await db.setting('last_wake_result');
    statusUpdates = await db.activeStatus();
    blocked = await db.blockedPeople();
    channelIds = await db.channelRoomIds();
    channelFollows = _decodeIdSet(await db.setting('channel_follows'));
    notifyListeners();
    // Room interest may have changed (join/leave/mute): refresh
    // the FCM registration — deduped inside, no-op when unchanged
    // or Firebase is not configured.
    if (!_explicitlySignedOut) {
      unawaited(push?.refreshRegistration() ?? Future.value());
    }
    // Launcher badge mirrors total unread — computed from the
    // list just loaded (same predicate as db.totalUnread: muted,
    // locked and left chats excluded) instead of a 7th query,
    // and only pushed to the platform when it actually changes.
    var badge = 0;
    if (!_explicitlySignedOut) {
      for (final c in chats) {
        if (!c.muted && !c.lockedChat && !c.left) badge += c.unread;
      }
    }
    if (badge != _lastBadge) {
      _lastBadge = badge;
      await notifications.setBadge(badge);
    }
    scheduleBackupSync();
  }

  Future<bool> get needsPermissionFlow async =>
      PermissionFlow.shouldShow(await db.setting(PermissionFlow.doneKey));

  /// Mark done ONLY after the flow actually ran (v1 bug: flag was
  /// set before requesting, so a swallowed request never retried).
  Future<void> completePermissionFlow([
    Map<AppPermission, PermissionState>? results,
  ]) async {
    await db.setSetting(PermissionFlow.doneKey, '1');
    if (results != null) {
      notificationsDenied =
          !(results[AppPermission.notifications]?.usable ?? false);
    }
    notifyListeners();
    // Permission just granted: (re)register for closed-app push now.
    if (!_explicitlySignedOut) {
      _pushInitStarted = true;
      unawaited(push?.register() ?? Future.value());
    }
  }

  /// 4-char display code (unambiguous alphabet), generated once
  /// and persisted — part of the one-tap ID.
  static String generateProfileCode([Random? rng]) {
    const chars = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
    final r = rng ?? Random.secure();
    return List.generate(4, (_) => chars[r.nextInt(chars.length)]).join();
  }

  Future<String> ensureProfileCode() async {
    if (profile.code != null &&
        RegExp(r'^[0-9A-Z]{4}$').hasMatch(profile.code!)) {
      return profile.code!;
    }
    final code = generateProfileCode();
    profile = Profile(
      displayName: profile.displayName,
      username: profile.username,
      code: code,
      photo: profile.photo,
      bio: profile.bio,
    );
    await db.setSetting('code', code);
    await _persistProfileSnapshot();
    notifyListeners();
    return code;
  }

  Future<void> markIdentitySetupDone() async {
    identitySetupDone = true;
    await _clearSignedOutAndResume();
    await db.setSetting('identity_setup_done', '1');
    await _persistProfileSnapshot();
    notifyListeners();
    _queueDirectoryPublish();
  }

  /// Persist the one-time discoverability disclaimer
  /// acknowledgement. Idempotent; also (re)publishes the
  /// listing, since ack is an identity milestone.
  Future<void> acknowledgeDiscoverabilityDisclaimer() async {
    if (!discoverabilityDisclaimerAcked) {
      discoverabilityDisclaimerAcked = true;
      await db.setSetting(DiscoverabilityDisclaimer.ackSettingKey, '1');
    }
    notifyListeners();
    _queueDirectoryPublish();
  }

  Future<void> setAvatarColorIndex(int index) async {
    avatarColorIndex = index.clamp(0, 5);
    await db.setSetting('avatar_color', '$avatarColorIndex');
    notifyListeners();
  }

  /// Persist a username draft exactly as typed (even invalid)
  /// so it is always prefilled and never re-asked.
  Future<void> saveUsernameDraft(String raw) async {
    final draft = Usernames.normalize(raw);
    if (draft.isEmpty) {
      // Clearing the field clears the draft too, so a stale
      // one-character draft is never resurrected as prefill.
      // A confirmed @username is untouched.
      if (usernamePending != null) {
        await _persistUsername(
          null,
          profile.username != null ? 'saved' : 'none',
        );
      }
      return;
    }
    final valid = Usernames.validate(draft) == null;
    await _persistUsername(draft, valid ? 'pending' : 'invalid');
  }

  /// Chat drafts persist per chat on this device.
  Future<String?> draftFor(String chatId) => db.setting('draft:$chatId');
  Future<void> saveDraft(String chatId, String text) =>
      db.setSetting('draft:$chatId', text.trim().isEmpty ? null : text);
  Future<void> clearDraft(String chatId) =>
      db.setSetting('draft:$chatId', null);

  /// Persisted sign-in lockout (survives restart).
  Future<LockoutState> loadLockout() async =>
      LockoutState.decode(await db.setting('auth_lockout'));
  Future<void> saveLockout(LockoutState lockout) => db.setSetting(
    'auth_lockout',
    lockout.failedAttempts == 0 && !lockout.isLocked()
        ? null
        : lockout.encode(),
  );

  /// 401 refresh: rotate stored refresh token once. Never
  /// touches identity/bundle (session-only apply).
  Future<bool> _refreshAccessToken() async {
    final refresh = await sessionStore.refreshToken();
    if (refresh == null || refresh.isEmpty) return false;
    try {
      final result = await api.refreshSession(refresh);
      await _applyAuthResult(result, sessionOnly: true);
      return api.token != null;
    } catch (_) {
      return false;
    }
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
    final groups = chats
        .where((c) => c.kind == ChatKind.group && !c.left)
        .length;
    final dms = chats.where((c) => c.kind == ChatKind.dm && !c.left).length;
    final mutedCount = chats.where((c) => c.muted && !c.left).length;
    return 'Chain: token → server registration → wake → '
        'pull/decrypt → alert\n'
        'Firebase configured: ${p.configured ? 'yes' : 'no'}\n'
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
        'Server Firebase configured: '
        '${p.serverFcmConfigured == null
            ? 'unknown'
            : p.serverFcmConfigured!
            ? 'yes'
            : 'NO — server cannot send wakes'}\n'
        'Identity proof stored (first-contact DM wake): '
        '${p.pubStored == null
            ? 'unknown'
            : p.pubStored!
            ? 'yes'
            : 'NO — new DMs cannot wake this phone'}\n'
        'Rooms registered: ${p.registeredRooms.length} '
        '($groups groups, $dms DMs on this phone; '
        '${p.registeredMuted.length} muted excluded, '
        '$mutedCount muted here)\n'
        'Last wake: ${lastWakeResult ?? 'none yet — close the app and have someone message you'}\n'
        'This phone identity: ${profile.displayName}, $who\n'
        '${sync?.cryptoDiagnostics ?? 'E2EE: sync not started'}\n'
        'Note: messages sent to a different @username/identity '
        'will not wake this phone. Sign in '
        'to restore that identity here.';
  }

  /// Notification actions while the app process is alive.
  /// Background actions use the same semantics via
  /// wake_service.handleNotificationAction.
  Future<void> handleNotificationActionForeground(
    String actionId,
    String chatId,
    String? input,
  ) async {
    if (_explicitlySignedOut) {
      // Logout: shade Reply/Mark-read/Mute do nothing (the
      // alert is cancelled so it cannot be acted on again).
      try {
        await notifications.cancelForChat(chatId);
        await notifications.setBadge(0);
      } catch (_) {}
      return;
    }
    final chat = await db.chat(chatId);
    if (chat == null) return;
    // Locked chat (or app locked): no shade action may
    // mark-read, mute or reply — same refusal as the
    // background handler; the generic alert stays until the
    // user unlocks in the app.
    if (chat.lockedChat || appLock.locked) return;
    switch (actionId) {
      case NotificationService.actionMarkRead:
        await db.markRead(chatId);
        await notifications.cancelForChat(chatId);
        await reloadChats();
      case NotificationService.actionMute:
      case NotificationService.actionMute1h:
      case NotificationService.actionMute8h:
        await setChatMuted(chat, true);
        final duration = NotificationService.muteDurationFor(actionId);
        await db.setSetting(
          muteUntilKey(chatId),
          duration == null
              ? null
              : '${DateTime.now().millisecondsSinceEpoch + duration.inMilliseconds}',
        );
        await notifications.cancelForChat(chatId);
      case NotificationService.actionReply:
        final text = input?.trim() ?? '';
        if (text.isEmpty) return;
        await db.markRead(chatId);
        await notifications.cancelForChat(chatId);
        await sendText(chat, text);
        await reloadChats();
    }
    await notifications.setBadge(await db.totalUnread());
  }

  Future<void> setDigestNotifications(bool value) async {
    digestNotifications = value;
    sync?.digestNotifications = value;
    await db.setSetting('digest_notifications', value ? '1' : '0');
    notifyListeners();
  }

  /// Per-chat auto-download override: default|always|never.
  void dismissDownloadFailures(String chatId) {
    downloadFailures.remove(chatId);
    notifyListeners();
  }

  Future<void> retryDownloadFailures(String chatId) async {
    final failures = [...(downloadFailures[chatId] ?? const [])];
    downloadFailures.remove(chatId);
    notifyListeners();
    for (final f in failures) {
      final fresh = await db.messageById(f.message.id) ?? f.message;
      await downloadMedia(fresh);
    }
  }

  /// Per-chat gallery media (newest first).
  Future<List<Message>> chatGallery(String chatId) => db.mediaMessages(chatId);

  Future<void> setAutoDownloadMedia(bool value) async {
    autoDownloadMedia = value;
    sync?.autoDownloadMedia = value;
    await db.setSetting('auto_download_media', value ? '1' : '0');
    notifyListeners();
  }

  Future<void> setDeviceFirst(DeviceFirstSettings value) async {
    deviceFirst = value;
    sync?.deviceFirst = value;
    await db.setSetting('device_first_settings', jsonEncode(value.toJson()));
    notifyListeners();
  }

  Future<void> setSaveToGallery(bool value) =>
      setDeviceFirst(deviceFirst.copyWith(saveToGallery: value));

  Future<void> setAutoDownloadCell(
    NetworkKind network,
    MediaKind kind,
    bool value,
  ) => setDeviceFirst(
    deviceFirst.copyWith(network: network, kind: kind, value: value),
  );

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
    bool isSticker = false,
    bool viewOnce = false,
  }) async {
    await _requireCanSend(chat);
    if (viewOnce &&
        !(mimeType?.startsWith('image/') == true ||
            mimeType?.startsWith('video/') == true)) {
      throw ArgumentError('View once works for photos and videos.');
    }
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
      isSticker: isSticker,
      viewOnce: viewOnce && chat.kind != ChatKind.saved,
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
    unawaited(ensureThumbnail(message));
    unawaited(sync?.flushOutbox() ?? Future.value());
    scheduleBackupSync();
    return message;
  }

  /// Lazy thumbnail generation (once, cached on disk + DB).
  final Set<String> _thumbInFlight = {};
  Future<void> ensureThumbnail(Message message) async {
    if (!message.isImage ||
        message.mediaPath == null ||
        message.thumbPath != null ||
        !_thumbInFlight.add(message.id)) {
      return;
    }
    try {
      final thumb = await mediaStore.thumbnailFor(
        chatId: message.chatId,
        messageId: message.id,
        sourcePath: message.mediaPath!,
      );
      if (thumb != null) {
        await db.setThumbPath(message.id, thumb.path);
        notifyListeners();
      }
    } catch (_) {
      // Thumbnail is best-effort (DB may close during shutdown).
    } finally {
      _thumbInFlight.remove(message.id);
    }
  }

  Future<bool> downloadMedia(Message message) async {
    final ok = await sync?.downloadMedia(message) ?? false;
    if (ok) {
      downloadFailures[message.chatId]?.removeWhere(
        (f) => f.message.id == message.id,
      );
    }
    await reloadChats();
    return ok;
  }

  Future<Chat> createGroup(
    String name, {
    String description = '',
    bool channel = false,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final title = GroupMetaProtocol.cleanName(name);
    if (title.isEmpty) {
      throw ArgumentError('Give the group a name (up to 40 characters).');
    }
    final cleanDescription =
        description.trim().length > ChannelCaps.maxDescriptionLength
        ? description.trim().substring(0, ChannelCaps.maxDescriptionLength)
        : description.trim();
    final chat = Chat(
      id: Ids.newGroupRoomId(),
      kind: ChatKind.group,
      title: title,
      description: cleanDescription.isEmpty ? null : cleanDescription,
      lastAt: now,
      createdBy: profile.displayName,
      createdAt: now,
      disappearMs: channel ? 0 : defaultDisappearMs,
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
      'description': cleanDescription.isEmpty
          ? null
          : {
              'text': cleanDescription,
              'by': identity.deviceId ?? '',
              'byName': profile.displayName,
              'at': now,
              'ts': now,
            },
      'descriptionTs': now,
      // A channel is announcement-only from its first meta, so
      // there is never a window where followers can post.
      'safety': (GroupSafety.empty()..setAnnouncementOnly(channel, now))
          .toJson(),
      'channel': channel,
      'channelTs': channel ? now : 0,
      'channelBy': channel ? (identity.deviceId ?? '') : '',
      'safetyTs': now,
      'safetyBy': identity.deviceId ?? '',
      'memberCount': 1,
      'memberCountTs': now,
      'memberCountBy': identity.deviceId ?? '',
      'roles': [
        {
          'id': identity.deviceId ?? '',
          'name': profile.displayName,
          'role': 'owner',
          'by': identity.deviceId ?? '',
          'at': now,
        },
      ],
      'rolesTs': now,
      'rolesBy': identity.deviceId ?? '',
      'audit': [
        {
          'id': 'a_create_$now',
          'at': now,
          'actor': identity.deviceId ?? '',
          'actorName': profile.displayName,
          'action': 'role',
          'target': identity.deviceId ?? '',
          'targetName': profile.displayName,
          'detail': 'Owner',
        },
      ],
      'auditTs': now,
      'auditBy': identity.deviceId ?? '',
      'topics': <dynamic>[],
      'topicsTs': now,
      'topicsBy': identity.deviceId ?? '',
      // Native-created groups are E2EE from the first meta.
      'e2ee': true,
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
    // Already in (or a request/check is in flight): nothing to
    // redo. Terminal non-member states (full/declined/removed/
    // banned) must NOT return as-is — that left people stuck
    // forever when a seat opened, the decline retry window
    // passed, or an admin unbanned them. They fall through to
    // a fresh 'checking' attempt below.
    // 'approved' is a legacy joinState written by an old
    // _refreshJoinState bug; re-checking settles it to
    // joined/full instead of leaving it unrecognised.
    const rejoinStates = {'full', 'declined', 'removed', 'banned', 'approved'};
    final rejoining =
        existing != null &&
        !existing.left &&
        rejoinStates.contains(existing.joinState);
    if (existing != null && !existing.left && !rejoining) return existing;
    // Strict cap + ban, when this phone already knows the meta
    // (rejoin / previously seen). Unknown groups resolve via
    // retained meta after joining ('full'/'banned' states).
    final knownMeta = await db.groupMetaJson(roomId);
    if (knownMeta != null) {
      final safety = GroupSafety.fromMeta(knownMeta['safety']);
      if (safety.isBanned(identity.deviceId ?? '')) {
        throw StateError('You were banned from this group.');
      }
      final alreadyMember = existing != null && existing.joinState == 'joined';
      // A rejoin re-check enters 'checking' even when the local
      // meta still says full: that meta may be stale (a seat
      // may have opened), and resolveJoinCheck/sync settle it
      // fail-closed to 'full' again if it really is full.
      // First joins / rejoins after leaving keep the refusal.
      if (!rejoining &&
          !GroupRoles.canJoin(
            memberCount: groups.memberCountOf(knownMeta),
            alreadyMember: alreadyMember,
          )) {
        throw StateError(
          'This group is full '
          '(${GroupRoles.maxMembers} members).',
        );
      }
    }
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
            // createdAt is the (re)join-attempt epoch the safety
            // resolver compares removal/decline/grandfather
            // timestamps against. A rejoin that kept the old
            // epoch stayed 'removed'/'declined' forever.
            .copyWith(left: false, joinState: 'checking', createdAt: now);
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

  /// Fail-closed join resolution. Only retained group meta can
  /// move 'checking' to joined/waiting/declined/full/banned/
  /// removed. No meta = stay 'checking' (composer disabled by
  /// _requireCanSend) with a Retry affordance — never silently
  /// auto-join a group that might need approval or be full.
  /// Returns the resulting join state.
  Future<String> resolveJoinCheck(String roomId) async {
    final chat = await db.chat(roomId);
    if (chat == null) return 'missing';
    if (chat.joinState != 'checking') return chat.joinState;
    final meta = await db.groupMetaJson(roomId);
    if (meta == null) {
      unawaited(sync?.syncNow() ?? Future.value());
      return 'checking';
    }
    // One resolver (GroupService): privileged/approved/
    // grandfathered/full/banned/removed/waiting semantics
    // must not drift between the join screen and here.
    final resolved = await groups.resolveJoinState(roomId, metaLoaded: true);
    if (resolved != chat.joinState) {
      await db.upsertChat(chat.copyWith(joinState: resolved));
      await reloadChats();
    }
    if (resolved == 'joined') {
      unawaited(sync?.syncNow() ?? Future.value());
    }
    if (resolved == 'waiting') {
      // Meta was already local (no applyMeta to trigger the
      // publish): admins only see a request we actually send.
      // Throttled inside publishJoinRequest.
      unawaited(groups.publishJoinRequest(roomId));
    }
    return resolved;
  }

  /// Retry a stuck join check: nudge sync (retained meta), wait
  /// briefly, resolve again. Still fail-closed.
  Future<String> retryJoinCheck(String roomId) async {
    unawaited(sync?.syncNow() ?? Future.value());
    await Future<void>.delayed(const Duration(seconds: 2));
    return resolveJoinCheck(roomId);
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
    // A manual mute is "always" and unmute ends any timed
    // mute; the shade timed-mute path re-sets mute_until
    // after calling this.
    await db.setSetting(muteUntilKey(chat.id), null);
    await reloadChats();
  }

  Future<void> setChatFavorite(Chat chat, bool favorite) async {
    await db.upsertChat(chat.copyWith(favorite: favorite));
    await reloadChats();
  }

  Future<void> setMediaVisibility(Chat chat, String value) async {
    final fresh = await db.chat(chat.id) ?? chat;
    await db.upsertChat(fresh.copyWith(mediaVisibility: value));
    await reloadChats();
  }

  /// Per-chat gallery + auto-download overrides (this device).
  Future<void> setChatAutoDownload(Chat chat, String value) async {
    if (!const {'default', 'always', 'never'}.contains(value)) return;
    final fresh = await db.chat(chat.id) ?? chat;
    await db.upsertChat(fresh.copyWith(autoDownload: value));
    await reloadChats();
  }

  Future<int> pendingForChat(String chatId) => db.pendingOutboxFor(chatId);

  Future<void> retryOutbox() async {
    await sync?.flushOutbox();
    await reloadChats();
  }

  Future<void> deleteMessageForMe(Message message) async {
    await db.deleteMessageLocal(message.id);
    await reloadChats();
  }

  Future<Chat> openDm(Person person) async {
    final myPub = identity.publicKeyHex ?? await identity.ensureIdentity();
    if (person.pubkey == myPub) {
      throw ArgumentError('That is you. Use Saved messages for notes.');
    }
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
      disappearMs: defaultDisappearMs,
      blocked: await db.isBlocked(pubkey: person.pubkey),
    );
    await db.upsertChat(chat);
    await reloadChats();
    unawaited(sync?.healRoom(id) ?? Future.value());
    return chat;
  }

  Future<List<Message>> messages(String chatId) => db.messages(chatId);

  /// Chat history page (30-50): newest first call, then pass
  /// the oldest loaded message as cursor for older pages.
  Future<({List<Message> messages, bool hasMore})> messagesPage(
    String chatId, {
    int limit = 40,
    Message? before,
  }) => db.messagesPage(
    chatId,
    limit: limit.clamp(30, 50),
    beforeCreatedAt: before?.createdAt,
    beforeId: before?.id,
  );

  /// Tap a clock/failed tick: retry the durable outbox now.
  Future<void> retryMessage(Message message) async {
    await db.retryOutbox(message.id);
    await reloadChats();
    unawaited(sync?.flushOutbox() ?? Future.value());
  }

  Future<void> pauseTransfer(Message message) async {
    await sync?.pauseTransfer(message.id);
    notifyListeners();
  }

  Future<void> resumeTransfer(Message message) async {
    unawaited(sync?.resumeTransfer(message) ?? Future.value());
  }

  /// Voice note played on this phone -> played receipt (blue
  /// ticks + 'played' for the sender). Idempotent server-side
  /// by receipt primary key; local guard in VoicePlayer.
  void noteVoicePlayed(Message message) {
    if (message.mine) return;
    unawaited(
      sync?.sendReceipt(message.chatId, message.id, 'played') ?? Future.value(),
    );
  }

  Future<void> _requireCanSend(Chat chat, {String text = ''}) async {
    if (_explicitlySignedOut) {
      throw StateError('You are signed out. Sign in to message.');
    }
    final fresh = await db.chat(chat.id) ?? chat;
    if (fresh.blocked) {
      throw StateError('You blocked this person. Unblock to message them.');
    }
    if (chat.kind != ChatKind.group) return;
    if (fresh.left) {
      throw StateError('You left this group. Rejoin to message.');
    }
    // Fail-closed: until group meta confirms membership the
    // composer is disabled — no messages into a group that may
    // need approval, be full, or have removed/banned you.
    switch (fresh.joinState) {
      case 'checking':
        throw StateError(
          'Checking this group… you can send messages once the '
          'group confirms you. Tap Retry on the join screen if this '
          'does not clear.',
        );
      case 'waiting':
        throw StateError('Waiting for an admin to approve you.');
      case 'declined':
        throw StateError('An admin declined your join request.');
      case 'full':
        throw StateError('This group is full (5,000 members).');
      case 'banned':
        throw StateError('You were banned from this group.');
      case 'removed':
        throw StateError('You were removed from this group.');
    }
    await groups.requireCanSend(chat.id, text: text);
  }

  /// Honest add-members: there is no server roster to add
  /// someone silently — send them the invite link in a DM and
  /// they tap Join Now. Returns the DM chat.
  Future<Chat> invitePersonToGroup(Chat group, Person person) async {
    if (group.kind != ChatKind.group) {
      throw ArgumentError('Pick a group to invite to.');
    }
    // Fresh state, not the caller's snapshot: the group may
    // have filled up, or I may have left/been removed, while
    // the invite sheet was open. Inviting into a full group
    // sends a link that cannot admit anyone; inviting after
    // leaving hands out a group I am no longer in.
    final fresh = await db.chat(group.id);
    if (fresh == null) {
      throw StateError('Group not found on this phone.');
    }
    if (fresh.left) {
      throw StateError('You left this group. Rejoin before inviting people.');
    }
    if (fresh.joinState != 'joined') {
      throw StateError(switch (fresh.joinState) {
        'full' => 'This group is full (${GroupRoles.maxMembers} members).',
        'waiting' || 'checking' =>
          'You are not in this group yet. Invites open once you are in.',
        'declined' => 'Your request to join was declined.',
        'removed' => 'You were removed from this group.',
        'banned' => 'You were banned from this group.',
        _ => 'You cannot invite people to this group right now.',
      });
    }
    final meta = await db.groupMetaJson(group.id);
    if (meta != null &&
        groups.isFullMeta(meta, (await groups.members(group.id)).length)) {
      throw StateError(
        'This group is full (${GroupRoles.maxMembers} members) — '
        'the invite link will not admit anyone new until '
        'someone leaves.',
      );
    }
    final dm = await openDm(person);
    await sendText(
      dm,
      'Join the ${fresh.title} group on X Group\n'
      '${GroupMetaProtocol.inviteLink(group.id)}',
    );
    return dm;
  }

  Future<Message> sendText(Chat chat, String text, {Message? replyTo}) async {
    await _requireCanSend(chat, text: text);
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

  /// App resumed: heal timers do not run while backgrounded,
  /// so a pending ("Receiving message…") row must re-ask and
  /// re-arm its backoff now, not at the next 60s bundle cycle.
  void onAppResumed() {
    if (!ready || _explicitlySignedOut) return;
    unawaited(sync?.resumeHeal() ?? Future.value());
    unawaited(sync?.syncNow() ?? Future.value());
  }

  Future<void> openedChat(String chatId) async {
    if (_explicitlySignedOut) return;
    openChatId = chatId;
    lastChatId = chatId;
    await db.setSetting('last_chat_id', chatId);
    await db.markRead(chatId);
    await notifications.cancelForChat(chatId);
    await reloadChats();
    // Opening a chat heals E2EE: bundle announce + keyreq for any
    // locked messages + pull (PWA onRoomSwitch parity).
    unawaited(sync?.healRoom(chatId) ?? Future.value());
    unawaited(sync?.markChatReadReceipts(chatId) ?? Future.value());
    sync?.cancelDigest(chatId);
    scheduleBackupSync();
  }

  void closedChat(String chatId) {
    if (openChatId == chatId) openChatId = null;
  }

  Future<void> setDisplayName(String name) async {
    final clean = GroupMetaProtocol.cleanCtl(name, 30).trim();
    if (clean.isEmpty) {
      throw ArgumentError('Enter your name.');
    }
    profile = Profile(
      displayName: clean,
      username: profile.username,
      code: profile.code,
      photo: profile.photo,
      bio: profile.bio,
    );
    await db.setSetting('display_name', profile.displayName);
    await _persistProfileSnapshot();
    notifyListeners();
    // The directory listing carries the display name.
    _queueDirectoryPublish();
  }

  Future<void> setSmartLargeGroups(bool value) async {
    smartLargeGroups = value;
    await db.setSetting('smart_large_groups', value ? '1' : '0');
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
        : m.isSticker
        ? '🧩 Sticker'
        : m.isContact
        ? m.contact!.fallbackText
        : m.isEvent
        ? '📅 ${m.event!.title}'
        : m.body.isNotEmpty
        ? spoilerSafeText(m.body)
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

  /// Lock screen unlocked: rebuild root (overlay above routes).
  void appUnlocked() => notifyListeners();

  void notifyTyping(String chatId) {
    if (_explicitlySignedOut || privacyGate.hideTyping) return;
    unawaited(sync?.publishTyping(chatId) ?? Future.value());
  }

  // ---- feature gaps: organization, scheduled, reminders,
  // forward, local search (docs/FEATURE-GAPS.md) ----

  Timer? _gapTimer;

  /// Start the 30s on-device ticker that sends due scheduled
  /// messages and fires due reminders. Also runs once immediately
  /// so anything that came due while the app was closed goes out
  /// on open — the honest local-first limit: nothing is held on a
  /// server, so a phone that is off cannot send (by design).
  void startFeatureGapTicker() {
    if (_explicitlySignedOut) return;
    _gapTimer?.cancel();
    unawaited(processDueFeatureGaps());
    _gapTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => unawaited(processDueFeatureGaps()),
    );
  }

  Future<void> setChatPinned(Chat chat, bool pinned) async {
    await db.updateChatOrganization(
      chat.id,
      pinnedAt: pinned ? DateTime.now().millisecondsSinceEpoch : 0,
    );
    await reloadChats();
  }

  Future<void> setChatArchived(Chat chat, bool archived) async {
    await db.updateChatOrganization(chat.id, archived: archived);
    await reloadChats();
  }

  Future<void> setChatFolder(Chat chat, String? folder) async {
    final name = folder?.trim();
    await db.updateChatOrganization(
      chat.id,
      folder: (name == null || name.isEmpty) ? null : name,
      clearFolder: name == null || name.isEmpty,
    );
    await reloadChats();
  }

  Future<ScheduledMessage> scheduleMessage(
    Chat chat,
    String text,
    int sendAtMs,
  ) async {
    final body = text.trim();
    if (body.isEmpty) throw StateError('Write a message first.');
    final error = validateSchedule(
      sendAtMs,
      DateTime.now().millisecondsSinceEpoch,
    );
    if (error != null) throw StateError(error);
    final item = ScheduledMessage(
      id: Ids.newId('sched'),
      chatId: chat.id,
      body: body,
      sendAt: sendAtMs,
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );
    await db.insertScheduled(item);
    notifyListeners();
    return item;
  }

  Future<List<ScheduledMessage>> scheduledFor(String chatId) =>
      db.scheduledFor(chatId);

  Future<void> cancelScheduled(String id) async {
    await db.deleteScheduled(id);
    notifyListeners();
  }

  Future<MessageReminder> remindAbout(Message message, int remindAtMs) async {
    if (remindAtMs <= DateTime.now().millisecondsSinceEpoch) {
      throw StateError('Pick a future time for the reminder.');
    }
    final item = MessageReminder(
      id: Ids.newId('rem'),
      chatId: message.chatId,
      messageId: message.id,
      snippet: snippetOf(message),
      remindAt: remindAtMs,
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );
    await db.insertReminder(item);
    notifyListeners();
    return item;
  }

  Future<List<MessageReminder>> pendingReminders() => db.pendingReminders();

  Future<void> cancelReminder(String id) async {
    await db.deleteReminder(id);
    notifyListeners();
  }

  bool _processingGaps = false;

  /// Send due scheduled messages through the normal E2EE path and
  /// fire due reminders into Saved messages + a local notification.
  /// Claim-then-send (delete first) so a crash cannot double-send;
  /// on a send refusal the item is re-queued 15 minutes later.
  Future<void> processDueFeatureGaps({int? nowMs}) async {
    // Logout: never claim (claim deletes) scheduled rows or
    // fire reminders; they wait for re-login.
    if (_explicitlySignedOut) return;
    // A call during a run (bootstrap tick vs a just-due item)
    // must not be dropped or double-claim: wait, then run.
    while (_processingGaps) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    _processingGaps = true;
    try {
      final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
      // Atomic claim (select+delete in one transaction): two
      // flush loops / a restart mid-run can never double-send.
      for (final item in await db.claimDueScheduled(now)) {
        final chat = await db.chat(item.chatId);
        if (chat == null) {
          // Chat not on this device yet (restore in flight):
          // put the claim back for a later run instead of
          // dropping the message silently.
          await db.insertScheduled(item);
          continue;
        }
        if (chat.left) continue;
        try {
          await sendText(chat, item.body);
        } catch (_) {
          await db.insertScheduled(
            ScheduledMessage(
              id: item.id,
              chatId: item.chatId,
              body: item.body,
              sendAt: now + 15 * 60 * 1000,
              createdAt: item.createdAt,
            ),
          );
        }
      }
      for (final item in await db.dueReminders(now)) {
        final saved = await db.chat('saved');
        if (saved != null) {
          await sendText(saved, '⏰ Reminder: ${item.snippet}');
        }
        await db.completeReminder(item.id);
        try {
          await notifications.showMessageOnce(
            alertId: 'reminder:${item.id}',
            chatId: 'saved',
            title: 'Reminder',
            body: item.snippet,
            showPreview: showPreview,
          );
        } catch (_) {
          // Notification permission off: the Saved note still lands.
        }
      }
    } finally {
      _processingGaps = false;
    }
  }

  /// Forward [messages] to each chat in [targets] through the
  /// normal encrypted send path. Media already on this phone is
  /// re-sent as a fresh encrypted attachment; media not downloaded
  /// forwards as caption/filename text (keys never leave the
  /// original chat). Returns how many messages were forwarded.
  Future<int> forwardMessages(
    List<Message> messages,
    List<Chat> targets,
  ) async {
    final forwardable = messages.where(isForwardable).toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    var sent = 0;
    for (final target in targets) {
      for (final m in forwardable) {
        if (m.mediaPath != null && m.mediaName != null) {
          await sendAttachment(
            target,
            sourcePath: m.mediaPath!,
            fileName: m.mediaName!,
            mimeType: m.mediaType,
            size: m.mediaSize,
            caption: m.body,
            durationMs: m.durationMs,
            peaks: m.peaks,
          );
          sent++;
        } else {
          final text = forwardFallbackText(m);
          if (text.isEmpty) continue;
          await sendText(target, text);
          sent++;
        }
      }
    }
    await reloadChats();
    return sent;
  }

  /// Local-only message search (query never leaves the phone).
  Future<List<({Message message, String chatTitle})>> searchMessages(
    String query, {
    MessageSearchKind kind = MessageSearchKind.all,
    String? chatId,
  }) => db.searchMessages(query, kind: kind, chatId: chatId);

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

  Future<void> setChatWallpaper(String value) async {
    chatWallpaper = switch (value) {
      'plain' || 'marigold' => value,
      _ => 'doodle',
    };
    await db.setSetting('chat_wallpaper', chatWallpaper);
    notifyListeners();
  }

  Future<void> setLanguage(String value) async {
    language = value == 'system' || supportedLanguageCodes.contains(value)
        ? value
        : 'en';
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

  // ---- phase-6 settings ----
  void _applyP6ToServices() {
    notifications.applyPreferences(
      vibratePattern: p6.vibratePattern,
      ledColor: p6.ledColor,
      badge: p6.badge,
      highPriority: p6.highPriority,
      messageTone: p6.messageTone,
      statusTone: p6.statusTone,
    );
    sync?.p6 = p6;
    installProxy(
      ProxyConfig(
        enabled: p6.proxyEnabled,
        host: p6.proxyHost,
        port: p6.proxyPort,
      ),
    );
  }

  /// Persist + apply a phase-6 settings change everywhere it is
  /// enforced (notifications, sync audiences/rules, backup
  /// cadence, badge). One write, one notify.
  Future<void> updateP6(P6Settings next) async {
    p6 = next;
    await db.setSetting(P6Settings.storageKey, next.encode());
    _applyP6ToServices();
    // Badge toggle takes effect immediately, not next message.
    await notifications.setBadge(await db.totalUnread());
    notifyListeners();
  }

  static const _iconChannel = MethodChannel('dev.xgroup.app/app_icon');

  /// Launcher icon variant (background colour only — the logo
  /// is fixed). Returns false when the platform cannot switch
  /// (iOS/test/web): the choice is still saved and the UI says
  /// so honestly instead of pretending it applied.
  Future<bool> setAppIcon(String icon) async {
    await updateP6(p6.copyWith(appIcon: icon));
    try {
      final ok = await _iconChannel.invokeMethod<bool>('setIcon', {
        'icon': icon,
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<NetworkUsage> networkUsage() async =>
      NetworkUsage.decode(await db.setting(NetworkUsage.storageKey));

  Future<void> resetNetworkUsage() async {
    await db.setSetting(
      NetworkUsage.storageKey,
      NetworkUsage(sinceMs: DateTime.now().millisecondsSinceEpoch).encode(),
    );
    notifyListeners();
  }

  /// Export chat history as a portable JSON file body (Chats >
  /// Export / Transfer). Text + media *references* only: media
  /// bytes stay on this phone (an export with every photo would
  /// be gigabytes and a privacy hazard). View-once and locked
  /// (undecrypted) messages are never exported; disappearing
  /// messages export with their expiry so import keeps it.
  /// The file is NOT encrypted — the UI warns before sharing.
  Future<String> exportChatHistory({String? chatId}) async {
    final all = await db.chats();
    final selected = all
        .where((c) => chatId == null || c.id == chatId)
        .where((c) => c.kind != ChatKind.saved || chatId != null)
        .take(300)
        .toList();
    final chatsJson = <Map<String, dynamic>>[];
    var messageCount = 0;
    for (final c in selected) {
      final messages = await db.messages(c.id, limit: 5000);
      final rows = <Map<String, dynamic>>[];
      for (final m in messages) {
        if (m.viewOnce || m.locked) continue;
        if (messageCount >= 20000) break;
        messageCount++;
        rows.add({
          'id': m.id,
          'sender': m.sender,
          'senderId': ?m.senderId,
          'senderPubkey': ?m.senderPubkey,
          'body': m.deleted ? '' : m.body,
          'createdAt': m.createdAt,
          'mine': m.mine,
          'deleted': m.deleted,
          'mediaName': ?m.mediaName,
          'mediaType': ?m.mediaType,
          'mediaSize': m.mediaSize,
          'durationMs': m.durationMs,
          'starred': m.starred,
          'pinned': m.pinned,
          'expiresAt': ?m.expiresAt,
          'isSticker': m.isSticker,
          'replyToId': ?m.replyToId,
        });
      }
      chatsJson.add({
        'id': c.id,
        'kind': c.kind.name,
        'title': c.title,
        'username': ?c.username,
        'peerPubkey': ?c.peerPubkey,
        'disappearMs': c.disappearMs,
        'archived': c.archived,
        'favorite': c.favorite,
        'messages': rows,
      });
    }
    return const JsonEncoder.withIndent('  ').convert({
      'kind': 'x-group-chat-export',
      'v': 1,
      'exportedAt': DateTime.now().millisecondsSinceEpoch,
      'note':
          'Plaintext export from X Group. Media files are not '
          'included. Keep this file private.',
      'chats': chatsJson,
    });
  }

  /// Import a chat-history export (this app's format). Merge by
  /// message id: existing messages/chats are never overwritten
  /// or deleted, unread counts are untouched, and malformed or
  /// oversized entries are skipped with a count. Returns
  /// (chatsTouched, messagesAdded, skipped).
  Future<({int chats, int messages, int skipped})> importChatHistory(
    String raw,
  ) async {
    if (raw.length > 32 * 1024 * 1024) {
      throw const FormatException('That export file is too large.');
    }
    final decoded = jsonDecode(raw);
    if (decoded is! Map ||
        decoded['kind'] != 'x-group-chat-export' ||
        decoded['v'] != 1 ||
        decoded['chats'] is! List) {
      throw const FormatException('That is not an X Group chat export file.');
    }
    var chatsTouched = 0;
    var added = 0;
    var skipped = 0;
    for (final entry in (decoded['chats'] as List).take(300)) {
      if (entry is! Map) {
        skipped++;
        continue;
      }
      final id = entry['id'];
      final kind = entry['kind'];
      if (id is! String ||
          id.isEmpty ||
          id.length > 128 ||
          kind is! String ||
          !const {'group', 'dm', 'saved'}.contains(kind)) {
        skipped++;
        continue;
      }
      if (await db.chat(id) == null) {
        await db.insertChatIfAbsent(
          Chat(
            id: id,
            kind: ChatKind.values.byName(kind),
            title: ((entry['title'] as String?) ?? 'Chat').trim().isEmpty
                ? 'Chat'
                : (entry['title'] as String).substring(
                    0,
                    (entry['title'] as String).length.clamp(0, 80),
                  ),
            username: entry['username'] as String?,
            peerPubkey: entry['peerPubkey'] as String?,
            disappearMs: entry['disappearMs'] is num
                ? (entry['disappearMs'] as num).toInt()
                : 0,
            archived: entry['archived'] == true,
            favorite: entry['favorite'] == true,
          ),
        );
      }
      chatsTouched++;
      final messages = entry['messages'];
      if (messages is! List) continue;
      for (final row in messages.take(5000)) {
        if (added + skipped >= 20000) break;
        if (row is! Map) {
          skipped++;
          continue;
        }
        final mid = row['id'];
        final createdAt = row['createdAt'];
        if (mid is! String ||
            mid.isEmpty ||
            mid.length > 128 ||
            createdAt is! num) {
          skipped++;
          continue;
        }
        final body = row['body'] is String ? row['body'] as String : '';
        final inserted = await db.insertIncoming(
          Message(
            id: mid,
            chatId: id,
            sender: ((row['sender'] as String?) ?? 'Someone').substring(
              0,
              ((row['sender'] as String?) ?? 'Someone').length.clamp(0, 80),
            ),
            senderId: row['senderId'] as String?,
            senderPubkey: row['senderPubkey'] as String?,
            body: body.length > 10000 ? body.substring(0, 10000) : body,
            createdAt: createdAt.toInt(),
            mine: row['mine'] == true,
            status: MessageStatus.sent,
            deleted: row['deleted'] == true,
            mediaName: row['mediaName'] as String?,
            mediaType: row['mediaType'] as String?,
            mediaSize: row['mediaSize'] is num
                ? (row['mediaSize'] as num).toInt()
                : 0,
            durationMs: row['durationMs'] is num
                ? (row['durationMs'] as num).toInt()
                : 0,
            starred: row['starred'] == true,
            pinned: row['pinned'] == true,
            expiresAt: row['expiresAt'] is num
                ? (row['expiresAt'] as num).toInt()
                : null,
            isSticker: row['isSticker'] == true,
            replyToId: row['replyToId'] as String?,
          ),
          countUnread: false,
        );
        if (inserted) {
          added++;
        } else {
          skipped++; // already here — merge, never duplicate
        }
      }
    }
    await reloadChats();
    return (chats: chatsTouched, messages: added, skipped: skipped);
  }

  /// Clear every chat's history on this phone (Chats > Chat
  /// history). Chats/groups/identity stay; messages and their
  /// media files go. Saved messages are kept unless asked.
  Future<int> clearAllChatHistory({bool includeSaved = false}) async {
    var cleared = 0;
    for (final c in await db.chats()) {
      if (c.kind == ChatKind.saved && !includeSaved) continue;
      await db.clearChatMessages(c.id);
      cleared++;
    }
    await reloadChats();
    return cleared;
  }

  Future<void> setPrivacy({
    bool? findable,
    bool? hideOnlineValue,
    bool? ghost,
    bool? hideTypingValue,
    bool? readReceiptsValue,
  }) async {
    if (findable != null) {
      // Mandatory discoverability: `findable` is accepted for
      // call-site compatibility but ignored — false cannot opt
      // out. The stored flag is forced on and the listing is
      // (re)published.
      await db.setSetting(DiscoverabilityDisclaimer.findableSettingKey, '1');
      if (directoryPublishState == 'off') {
        directoryPublishState = 'pending';
        await db.setSetting(
          DiscoverabilityDisclaimer.publishStateSettingKey,
          directoryPublishState,
        );
      }
      notifyListeners();
      _queueDirectoryPublish();
    }
    if (hideOnlineValue != null) {
      hideOnline = hideOnlineValue;
      await db.setSetting('hide_online', hideOnlineValue ? '1' : '0');
    }
    if (ghost != null) {
      ghostMode = ghost;
      await db.setSetting('ghost_mode', ghost ? '1' : '0');
    }
    if (hideTypingValue != null) {
      hideTyping = hideTypingValue;
      await db.setSetting('hide_typing', hideTypingValue ? '1' : '0');
    }
    if (readReceiptsValue != null) {
      readReceipts = readReceiptsValue;
      await db.setSetting('read_receipts', readReceiptsValue ? '1' : '0');
    }
    notifyListeners();
  }

  /// Queue a directory publish, coalescing bursts (open +
  /// identity + ack can all fire together). A request made
  /// while one is in flight re-runs once afterwards, so a
  /// profile change mid-flight is never lost.
  void _queueDirectoryPublish() {
    if (_explicitlySignedOut) return;
    if (_directoryPublishInFlight) {
      _directoryPublishQueued = true;
      return;
    }
    unawaited(_publishDirectory());
  }

  /// Publish the directory profile with a signed proof.
  /// Listing is mandatory: this only ever publishes, never
  /// removes. No server route yet -> 'pending-server'
  /// (honest), retried on next open/identity change; never
  /// shown as live.
  Future<void> _publishDirectory() async {
    if (_directoryPublishInFlight) {
      _directoryPublishQueued = true;
      return;
    }
    _directoryPublishInFlight = true;
    try {
      await _publishDirectoryOnce();
    } finally {
      _directoryPublishInFlight = false;
      if (_directoryPublishQueued) {
        _directoryPublishQueued = false;
        _queueDirectoryPublish();
      }
    }
  }

  Future<void> _publishDirectoryOnce() async {
    if (_explicitlySignedOut) return;
    const want = true; // mandatory — see directoryFindable
    try {
      await identity.ensureIdentity();
      final proof = await NostrEvent.sign(
        secret: identity.secret,
        kind: 1,
        tags: const [
          ['c', 'directory'],
        ],
        content: jsonEncode({
          'action': 'directory-publish',
          'findable': want,
          'name': profile.displayName,
          'username': effectiveUsername,
          'code': profile.code,
          'ts': DateTime.now().millisecondsSinceEpoch,
        }),
      );
      final ok = await api.publishDirectory(
        findable: want,
        proof: proof.toJson(),
        profile: {
          'name': profile.displayName,
          'username': effectiveUsername,
          'code': profile.code,
          'pubkey': identity.publicKeyHex,
          'findable': want,
        },
      );
      directoryPublishState = ok ? 'published' : 'pending-server';
    } catch (_) {
      // Keep a previously confirmed listing as published (the
      // server copy still exists); anything else is pending.
      if (directoryPublishState != 'published') {
        directoryPublishState = 'pending';
      }
    }
    await db.setSetting(
      DiscoverabilityDisclaimer.publishStateSettingKey,
      directoryPublishState,
    );
    notifyListeners();
  }

  Future<void> setMentionsOnlyLargeGroups(bool v) async {
    mentionsOnlyLargeGroups = v;
    sync?.mentionsOnlyLargeGroups = v;
    await db.setSetting('mentions_only_large_groups', v ? '1' : '0');
    notifyListeners();
  }

  Future<void> setDefaultDisappear(int ms) async {
    if (!const {0, 86400000, 604800000, 7776000000}.contains(ms)) return;
    defaultDisappearMs = ms;
    await db.setSetting('default_disappear_ms', '$ms');
    notifyListeners();
  }

  // ---- locked chats / block / report ----
  Future<void> setChatLocked(Chat chat, bool locked) async {
    if (locked && !appLock.hasPin) {
      throw StateError('Set an app PIN first (Settings > Privacy).');
    }
    await db.setChatLocked(chat.id, locked);
    if (locked && lastChatId == chat.id) {
      lastChatId = null;
      await db.setSetting('last_chat_id', null);
    }
    await reloadChats();
  }

  Future<void> blockChat(Chat chat) async {
    await db.blockPerson(
      BlockedPerson(
        pubkey: chat.peerPubkey ?? '',
        name: chat.title,
        username: chat.username,
        blockedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    await reloadChats();
  }

  Future<void> blockPerson({
    String? pubkey,
    String? deviceId,
    String name = '',
    String? username,
  }) async {
    await db.blockPerson(
      BlockedPerson(
        pubkey: pubkey ?? '',
        deviceId: deviceId,
        name: name,
        username: username,
        blockedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    await reloadChats();
  }

  Future<void> unblock(BlockedPerson person) async {
    await db.unblockPerson(person);
    await reloadChats();
  }

  bool isBlockedChat(Chat chat) =>
      chat.blocked ||
      blocked.any((b) => b.pubkey.isNotEmpty && b.pubkey == chat.peerPubkey);

  /// File a report: stored on this device, optional block, and
  /// for a group also sent E2EE into the group so admins see it.
  /// There is no central moderation server to send it to.
  Future<ReportRecord> report({
    required Chat chat,
    required String reason,
    String details = '',
    Message? message,
    bool alsoBlock = false,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final record = ReportRecord(
      id: Ids.newId('report'),
      chatId: chat.id,
      targetPubkey: message?.senderPubkey ?? chat.peerPubkey,
      targetName: message?.sender ?? chat.title,
      messageId: message?.id,
      snippet: message == null ? '' : snippetOf(message),
      reason: ReportRecord.reasons.contains(reason) ? reason : 'Other',
      details: details.trim(),
      createdAt: now,
    );
    await db.saveReport(record);
    if (chat.kind == ChatKind.group && sync != null) {
      await sync!.sendSideEvent(chat.id, 'reports', {
        'kind': 'report',
        'v': 1,
        'id': 'rp_${record.id}',
        'reportId': record.id,
        'targetPub': record.targetPubkey ?? '',
        'targetName': record.targetName,
        'messageId': record.messageId ?? '',
        'snippet': record.snippet,
        'reason': record.reason,
        'details': record.details,
        'byId': identity.deviceId ?? '',
        'byName': profile.displayName,
        'ts': now,
      });
    }
    if (alsoBlock) {
      await blockPerson(
        pubkey: record.targetPubkey,
        deviceId: message?.senderId,
        name: record.targetName,
        username: chat.kind == ChatKind.dm ? chat.username : null,
      );
    }
    notifyListeners();
    return record;
  }

  Future<List<ReportRecord>> reports() => db.reports();

  /// Disappearing timer for a DM (groups use group meta/admin).
  /// Applied locally at once and sent E2EE so the peer's phone
  /// applies the same timer to new messages.
  Future<void> setDmDisappear(Chat chat, int ms) async {
    if (!const {0, 86400000, 604800000, 7776000000}.contains(ms)) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.setSetting('disappear_ts:${chat.id}', '$now');
    final fresh = await db.chat(chat.id) ?? chat;
    await db.upsertChat(fresh.copyWith(disappearMs: ms));
    if (sync != null && chat.kind == ChatKind.dm) {
      await sync!.sendSideEvent(chat.id, 'privacy', {
        'kind': 'disappear',
        'v': 1,
        'id': 'dp_${chat.id}_$now',
        'ms': ms,
        'byId': identity.deviceId ?? '',
        'byName': profile.displayName,
        'ts': now,
      });
    }
    await reloadChats();
  }

  /// Receiver opened a view-once item: scrub this copy, tell the
  /// sender (opened receipt), delete the file.
  Future<void> consumeViewOnce(Message message) async {
    final path = await db.scrubViewOnce(message.id);
    if (path != null) {
      try {
        await mediaStore.deleteFile(path);
      } catch (_) {}
    }
    unawaited(
      sync?.sendViewOnceOpened(message.chatId, message.id) ?? Future.value(),
    );
    notifyListeners();
  }

  // ---- status ----
  List<String> resolveStatusRooms(StatusAudience audience) {
    // Status audience "Nobody" (Privacy): no rooms, posting
    // refused with an honest message in postStatus.
    if (!p6.statusSharing) return const [];
    final joined = chats.where(
      (c) =>
          !c.left &&
          c.joinState == 'joined' &&
          !c.blocked &&
          !isChannelRoom(c.id),
    );
    return switch (audience.kind) {
      StatusAudienceKind.contacts =>
        joined.where((c) => c.kind == ChatKind.dm).map((c) => c.id).toList(),
      StatusAudienceKind.groups =>
        joined.where((c) => c.kind == ChatKind.group).map((c) => c.id).toList(),
      StatusAudienceKind.custom =>
        audience.roomIds.where((id) => joined.any((c) => c.id == id)).toList(),
    };
  }

  Future<void> setStatusAudience(StatusAudience audience) async {
    statusAudience = audience;
    await db.setSetting('status_audience', jsonEncode(audience.toJson()));
    notifyListeners();
  }

  /// Post a 24h status. [mediaData] is a compressed image data
  /// URL; it travels only inside each room's Signal envelope.
  Future<StatusUpdate> postStatus({
    String text = '',
    int bgColor = 0xFF075E54,
    int theme = 0,
    String kind = 'text',
    String? mediaData,
    String? mediaPath,
    List<int>? mediaBytes,
    int durationMs = 0,
    StatusAudience? audience,
  }) async {
    final aud = audience ?? statusAudience;
    final rooms = resolveStatusRooms(aud);
    if (rooms.isEmpty) {
      throw StateError(
        !p6.statusSharing
            ? 'Status sharing is paused (Privacy > Status: Nobody). '
                  'Turn it back on to post.'
            : aud.kind == StatusAudienceKind.groups
            ? 'Join a group first, or pick another audience.'
            : 'No chats to share with yet. Message someone first, '
                  'or pick another audience.',
      );
    }
    if (kind == 'text' && text.trim().isEmpty) {
      throw ArgumentError('Write something or add a photo.');
    }
    if (mediaData != null && mediaData.length > 900000) {
      throw ArgumentError('That file is too large for Status.');
    }
    // Video: AES-GCM encrypt, upload ciphertext to Blossom; the
    // key travels only inside each room's Signal envelope.
    String? mediaUrl;
    EncryptedMedia? enc;
    if (kind == 'video') {
      if (mediaBytes == null || mediaBytes.isEmpty) {
        throw ArgumentError('Pick a video first.');
      }
      if (mediaBytes.length > StatusUpdate.maxVideoBytes) {
        throw ArgumentError('Video status is limited to 25 MB.');
      }
      enc = await MediaCrypto.encrypt(mediaBytes);
      mediaUrl = await BlossomClient().uploadBytes(
        bytes: enc.bytes,
        secret: identity.secret,
        contentType: 'application/octet-stream',
      );
      if (mediaUrl == null) {
        throw StateError(
          'Video upload failed. Check your connection and retry.',
        );
      }
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final status = StatusUpdate(
      id: Ids.newId('status'),
      authorPubkey: identity.publicKeyHex ?? '',
      authorId: identity.deviceId ?? '',
      authorName: profile.displayName,
      kind: kind,
      body: text.trim().length > 700
          ? text.trim().substring(0, 700)
          : text.trim(),
      bgColor: bgColor,
      theme: theme.clamp(0, 7),
      mediaPath: mediaPath,
      mediaData: mediaData,
      mediaUrl: mediaUrl,
      mediaKey: enc?.keyB64,
      mediaIv: enc?.ivB64,
      mediaTag: enc?.tagB64,
      mediaHash: enc?.hashHex,
      durationMs: durationMs,
      createdAt: now,
      expiresAt: now + StatusUpdate.lifetimeMs,
      mine: true,
      audience: StatusAudience(kind: aud.kind, roomIds: rooms),
      roomId: rooms.first,
    );
    await db.saveStatus(status);
    await setStatusAudience(aud);
    if (sync != null) {
      for (final room in rooms) {
        await sync!.sendSideEvent(
          room,
          'status',
          sync!.statusEventFor(status, room),
        );
      }
    }
    await reloadChats();
    return status;
  }

  Future<void> deleteStatus(StatusUpdate status) async {
    await db.deleteStatus(status.id);
    if (status.mediaPath != null) {
      try {
        await mediaStore.deleteFile(status.mediaPath!);
      } catch (_) {}
    }
    await reloadChats();
  }

  /// Mark viewed + (unless ghost/receipts off) tell the author.
  Future<void> viewStatus(StatusUpdate status) async {
    if (status.mine || status.viewed) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.markStatusViewed(status.id, now);
    if (sync != null && privacyGate.sendReadReceipts) {
      await sync!.sendSideEvent(status.roomId, 'status', {
        'kind': 'status-view',
        'v': 1,
        'id': 'sv_${status.id}',
        'statusId': status.id,
        'viewerPub': identity.publicKeyHex ?? '',
        'byId': identity.deviceId ?? '',
        'byName': profile.displayName,
        'ts': now,
      });
    }
    await reloadChats();
  }

  Future<List<StatusView>> statusViews(StatusUpdate status) =>
      db.statusViews(status.id);

  /// Reply to a status: a normal E2EE DM to its author quoting it.
  Future<Chat> replyToStatus(StatusUpdate status, String text) async {
    final chat = await openDm(
      Person(pubkey: status.authorPubkey, name: status.authorName),
    );
    final quote = status.body.isNotEmpty
        ? status.body
        : status.isImage
        ? '📷 Photo status'
        : 'Status';
    await sendText(chat, '↩ Status: $quote\n${text.trim()}');
    return chat;
  }

  /// Ghost mode (privacy gate): no presence/typing/read receipts.
  Future<void> setGhostMode(bool v) =>
      setPrivacy(ghost: v, hideOnlineValue: v ? true : null);

  /// On-device translation (never a server — see translator.dart).
  TranslationResult translateMessage(String text) =>
      OnDeviceTranslator.translate(text);

  /// Per-chat auto-translate (this device only, Group info >
  /// Settings). When on, incoming text bubbles show the
  /// on-device translation under the original.
  Future<bool> chatTranslateEnabled(String chatId) async =>
      (await db.setting('translate_chat:$chatId')) == '1';

  Future<void> setChatTranslate(Chat chat, bool enabled) async {
    await db.setSetting('translate_chat:${chat.id}', enabled ? '1' : null);
    notifyListeners();
  }

  Future<void> setEnterSend(bool v) async {
    enterSend = v;
    await db.setSetting('enter_send', v ? '1' : '0');
    notifyListeners();
  }

  /// Confirm the account password for a sensitive local action
  /// (viewing/changing the settings reset code). Only works
  /// when the password is in session memory from sign-in;
  /// otherwise the UI falls back to app PIN / biometric.
  bool confirmAccountPassword(String password) =>
      _accountPassword != null && password == _accountPassword;

  Future<void> setSettingsResetCode(String code) async {
    await settingsResetCode.setCode(code);
    settingsResetCodeSet = true;
    notifyListeners();
  }

  /// Reset SETTINGS ONLY to defaults: appearance, language,
  /// notifications, privacy audiences/toggles, chats behaviour,
  /// storage/gallery/auto-download, proxy/cloud/subscriptions.
  /// Identity, username, account, chats, groups, media, app
  /// lock, two-step, recovery code and E2EE keys are untouched.
  /// Mandatory discoverability and its disclaimer ack are also
  /// preserved: reset can never opt out or re-show the notice.
  Future<void> resetSettingsToDefaults() async {
    themeMode = 'system';
    chatWallpaper = 'doodle';
    language = 'en';
    textScale = 1.0;
    notifSound = true;
    notifVibrate = true;
    showPreview = true;
    smartLargeGroups = true;
    autoDownloadMedia = true;
    lowRamMode = false;
    digestNotifications = false;
    enterSend = true;
    mentionsOnlyLargeGroups = true;
    if (directoryPublishState == 'off') {
      directoryPublishState = 'pending';
    }
    hideOnline = false;
    ghostMode = false;
    hideTyping = false;
    readReceipts = true;
    defaultDisappearMs = 0;
    statusAudience = const StatusAudience(kind: StatusAudienceKind.contacts);
    deviceFirst = DeviceFirstSettings.defaults;
    p6 = P6Settings.defaults;
    const keys = [
      'theme_mode',
      'chat_wallpaper',
      'language',
      'text_scale',
      'notif_sound',
      'notif_vibrate',
      'show_preview',
      'smart_large_groups',
      'auto_download_media',
      'low_ram_mode',
      'digest_notifications',
      'enter_send',
      'mentions_only_large_groups',
      'hide_online',
      'ghost_mode',
      'hide_typing',
      'read_receipts',
      'default_disappear_ms',
      'status_audience',
    ];
    for (final key in keys) {
      await db.setSetting(key, null);
    }
    await db.setSetting(DiscoverabilityDisclaimer.findableSettingKey, '1');
    await db.setSetting(
      DiscoverabilityDisclaimer.publishStateSettingKey,
      directoryPublishState,
    );
    await db.setSetting(
      'device_first_settings',
      jsonEncode(deviceFirst.toJson()),
    );
    await db.setSetting(P6Settings.storageKey, p6.encode());
    notifications.applySoundVibrate(sound: true, vibrate: true);
    sync?.showPreview = true;
    sync?.autoDownloadMedia = true;
    sync?.deviceFirst = deviceFirst;
    sync?.digestNotifications = false;
    sync?.mentionsOnlyLargeGroups = true;
    sync?.lowRam = const LowRamPolicy(enabled: false);
    _applyP6ToServices();
    await notifications.setBadge(await db.totalUnread());
    notifyListeners();
    _queueDirectoryPublish();
  }

  /// Avatar scopes with a change currently publishing
  /// (optimistic UI spinner over initials/photo).
  final Set<String> pendingAvatars = {};

  Future<List<int>> _avatarStamps(String scope) async {
    final raw = await db.setting('avatar_changes:$scope') ?? '';
    return raw.split(',').map(int.tryParse).whereType<int>().toList();
  }

  /// Throws StateError with wait time when over 5/hour.
  Future<void> _checkAvatarRate(String scope) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final stamps = await _avatarStamps(scope);
    if (!AvatarRateLimit.canChange(stamps, now)) {
      final wait = AvatarRateLimit.retryAfterMinutes(stamps, now);
      throw StateError(
        'Photo can be changed ${AvatarRateLimit.maxPerHour} times '
        'an hour. Try again in $wait min.',
      );
    }
  }

  Future<void> _recordAvatarChange(String scope) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final stamps = AvatarRateLimit.prune(await _avatarStamps(scope), now)
      ..add(now);
    await db.setSetting('avatar_changes:$scope', stamps.join(','));
  }

  Future<void> setProfilePhoto(String? dataUrl, {bool checkRate = true}) async {
    if (dataUrl != null &&
        (dataUrl.length > 400000 || !dataUrl.startsWith('data:image/'))) {
      throw ArgumentError('That photo is too large.');
    }
    if (dataUrl != null && checkRate) await _checkAvatarRate('profile');
    // Optimistic: local profile updates immediately; initials
    // show until the WebP decodes (GroupAvatar).
    pendingAvatars.add('profile');
    notifyListeners();
    try {
      if (dataUrl != null && checkRate) {
        await _recordAvatarChange('profile');
      }
      profile = Profile(
        displayName: profile.displayName,
        username: profile.username,
        code: profile.code,
        photo: dataUrl,
        bio: profile.bio,
      );
      await db.setSetting('profile_photo', dataUrl);
      await _persistProfileSnapshot();
      scheduleBackupSync();
    } finally {
      pendingAvatars.remove('profile');
      notifyListeners();
    }
  }

  /// Group logo: rate-limited 5/hr, optimistic local meta,
  /// silent update — retained meta + share preview only, never
  /// a chat notice or push (no push spam).
  Future<void> setGroupLogo(Chat chat, String dataUrl) async {
    if (dataUrl.isNotEmpty) await _checkAvatarRate('group:${chat.id}');
    pendingAvatars.add(chat.id);
    notifyListeners();
    try {
      await groups.setLogo(chat.id, dataUrl);
      if (dataUrl.isNotEmpty) await _recordAvatarChange('group:${chat.id}');
      await reloadChats();
    } finally {
      pendingAvatars.remove(chat.id);
      notifyListeners();
    }
  }

  Future<void> _persistUsername(String? pending, String status) async {
    usernamePending = pending;
    usernameStatus = status;
    await db.setSetting('username_pending', pending);
    await db.setSetting('username_status', status);
    await _persistProfileSnapshot();
    notifyListeners();
  }

  /// Claim/change @username with signed proof (PWA flow).
  /// The entered name is saved on this phone FIRST (pending), so
  /// returning to Profile always shows it prefilled — saved,
  /// pending (offline) or taken — never blank, never re-asked.
  Future<String>? _claimInFlight;
  String? _claimInFlightName;
  bool get usernameClaiming => _claimInFlight != null;

  /// Single-flight wrapper: double-taps / bootstrap retry +
  /// manual save for the same name share one claim.
  Future<String> claimUsername(String raw) {
    final name = Usernames.normalize(raw);
    final inFlight = _claimInFlight;
    if (inFlight != null) {
      if (_claimInFlightName == name) return inFlight;
      return inFlight.then(
        (_) => claimUsername(raw),
        onError: (_) => claimUsername(raw),
      );
    }
    final future = _claimUsernameInner(raw);
    _claimInFlight = future;
    _claimInFlightName = name;
    notifyListeners();
    return future.whenComplete(() {
      if (identical(_claimInFlight, future)) {
        _claimInFlight = null;
        _claimInFlightName = null;
        notifyListeners();
      }
    });
  }

  Future<String> _claimUsernameInner(String raw) async {
    final reason = Usernames.validate(raw);
    if (reason != null) {
      // Invalid drafts persist too — prefilled with inline
      // guidance next time, never silently dropped.
      await saveUsernameDraft(raw);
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
      _queueDirectoryPublish();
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
    _queueDirectoryPublish();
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
    int quizCorrect = -1,
    String? quizExplanation,
  }) async {
    await _requireCanSend(chat);
    final poll = PollData.fromWire({
      'question': question,
      'options': options,
      'allowMultiple': allowMultiple,
      'voterVis': voterVis,
      'endAt': endAt,
      if (quizCorrect >= 0) 'quizCorrect': quizCorrect,
      if (quizExplanation != null && quizExplanation.trim().isNotEmpty)
        'quizExplanation': quizExplanation.trim(),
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

  /// All poll votes in a chat, one query (chat load N+1 fix).
  Future<Map<String, List<PollVote>>> pollVotesForChat(String chatId) =>
      db.pollVotesForChat(chatId);

  Future<void> setLowRamMode(bool value) async {
    lowRamMode = value;
    sync?.lowRam = LowRamPolicy(enabled: value);
    await db.setSetting('low_ram_mode', value ? '1' : '0');
    notifyListeners();
  }

  /// Forward with guardrails + watermark. Media forwards as a
  /// fresh attachment from the on-device copy; text carries the
  /// watermark note. Locked/deleted/disappearing/poll refused.
  Future<Message> forwardMessage(Chat target, Message source) async {
    final guard = forwardGuard(source);
    if (!guard.allowed) throw StateError(guard.reason);
    if (source.hasMedia && source.mediaPath != null) {
      return sendAttachment(
        target,
        sourcePath: source.mediaPath!,
        fileName: source.mediaName ?? 'file',
        mimeType: source.mediaType,
        size: source.mediaSize,
      );
    }
    return sendText(
      target,
      forwardedBody(source, nameSender: target.kind == ChatKind.group),
    );
  }

  /// Send a checklist/task message (markdown task lines).
  Future<Message> sendChecklist(Chat chat, List<String> tasks) async {
    final items = [
      for (final t in tasks.map((e) => e.trim()).where((e) => e.isNotEmpty))
        ChecklistItem(text: t, done: false),
    ];
    if (items.isEmpty) throw ArgumentError('Add at least one task.');
    return sendText(chat, renderChecklist(items));
  }

  /// Tick/untick a checklist task (any member; side event).
  Future<void> toggleChecklist(Chat chat, Message message, int index) async {
    final next = toggleChecklistItem(message.body, index);
    if (next == null) return;
    final event = {
      'kind': 'checklist-toggle',
      'v': 1,
      'id': 'c_${Ids.newId('x').substring(2)}',
      'targetId': message.id,
      'index': index,
      'body': next,
      'byId': identity.deviceId ?? '',
      'byName': profile.displayName,
      'ts': DateTime.now().millisecondsSinceEpoch,
    };
    if (sync != null) {
      await sync!.sendSideEvent(chat.id, 'checklists', event);
    } else {
      await db.applyChecklistBody(message.id, next, event['ts'] as int);
    }
    notifyListeners();
  }

  /// Catch-up digest for a chat since [sinceMs].
  Future<CatchUpDigest> catchUp(String chatId, int sinceMs) async {
    final msgs = await db.messages(chatId, limit: 500);
    return catchUpDigest(
      msgs,
      sinceMs: sinceMs,
      nowMs: DateTime.now().millisecondsSinceEpoch,
      myUsername: profile.username,
      myName: profile.displayName,
    );
  }

  /// On-device smart search (filters: from:/has:/is:/before:/after:).
  Future<List<Message>> smartSearchMessages(String query) async {
    final recent = await db.recentMessages(limit: lowRamMode ? 500 : 2000);
    return smartSearch(recent, query);
  }

  /// Reply chain for a message (oldest first), one batch query.
  Future<List<Message>> replyChainFor(Message message) async {
    final msgs = await db.messages(message.chatId, limit: 500);
    return replyChain(message, {for (final m in msgs) m.id: m});
  }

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

  // ---- stickers / contact / event cards ----

  StickerService? _stickers;
  StickerService get stickers => _stickers ??= StickerService(db);

  /// Send a library sticker through the existing encrypted media
  /// pipeline (inline data URL, type:'sticker' — web renders it
  /// as a sticker, older native as an image).
  Future<Message> sendSticker(Chat chat, Sticker sticker) async {
    final size = await File(sticker.path).length();
    final message = await sendAttachment(
      chat,
      sourcePath: sticker.path,
      fileName: 'sticker.webp',
      mimeType: 'image/webp',
      size: size,
      isSticker: true,
      caption: '🧩 Sticker',
    );
    await db.touchSticker(sticker.id, DateTime.now().millisecondsSinceEpoch);
    notifyListeners();
    return message;
  }

  Future<Message> _sendCard(
    Chat chat, {
    required String body,
    ContactCard? contact,
    EventData? event,
  }) async {
    await _requireCanSend(chat);
    final now = DateTime.now().millisecondsSinceEpoch;
    final message = Message(
      id: Ids.newId('msg'),
      chatId: chat.id,
      sender: profile.displayName,
      senderId: identity.deviceId,
      senderPubkey: identity.publicKeyHex,
      body: body,
      createdAt: now,
      expiresAt: chat.disappearMs > 0 ? now + chat.disappearMs : null,
      status: chat.kind == ChatKind.saved
          ? MessageStatus.sent
          : MessageStatus.pending,
      contact: contact,
      event: event,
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

  Future<Message> sendContact(Chat chat, ContactCard card) async {
    final clean = ContactCard.fromWire(card.toJson());
    if (clean == null) {
      throw ArgumentError('Add a name for the contact card.');
    }
    return _sendCard(chat, body: clean.fallbackText, contact: clean);
  }

  Future<Message> sendEvent(Chat chat, EventData event) async {
    final clean = EventData.fromWire(event.toJson());
    if (clean == null || clean.when <= DateTime.now().millisecondsSinceEpoch) {
      throw ArgumentError('Add an event title and a future date/time.');
    }
    return _sendCard(chat, body: '📅 ${clean.title}', event: clean);
  }

  /// Tap a contact card: open the DM. Pubkey cards open directly;
  /// manual cards resolve by exact @username/code search.
  Future<Chat> openContact(ContactCard card) async {
    if (card.pubkey != null) {
      return openDm(
        Person(
          pubkey: card.pubkey!,
          name: card.name,
          username: card.username,
          code: card.code,
          country: card.country,
        ),
      );
    }
    final query = card.username != null ? '@${card.username}' : card.code ?? '';
    if (query.isEmpty) {
      throw StateError(
        'This card has no @username or code, so there is nobody to message.',
      );
    }
    final results = await api.searchPeople(query);
    final match = results.where((person) {
      if (card.username != null) return person.username == card.username;
      return person.code?.toUpperCase() == card.code;
    }).firstOrNull;
    if (match == null || match.pubkey.isEmpty) {
      throw StateError('Could not find $query on X Group.');
    }
    return openDm(match);
  }

  Future<List<EventRsvp>> eventRsvps(Message event) =>
      db.eventRsvps(event.chatId, event.id);

  /// Toggle my RSVP (tap same response again removes it — web
  /// semantics), E2EE side-event on the rsvps channel.
  Future<void> toggleRsvp(Chat chat, Message event, String response) async {
    if (event.event == null ||
        event.event!.closedAt(DateTime.now().millisecondsSinceEpoch)) {
      return;
    }
    final mine = await db.eventRsvp(chat.id, event.id, identity.deviceId ?? '');
    final sideEvent = {
      'kind': 'rsvp',
      'v': 1,
      'id': 'r_${Ids.newId('x').substring(2)}',
      'eventId': event.id,
      'response': response,
      'remove': mine?.response == response,
      'byId': identity.deviceId ?? '',
      'byName': profile.displayName,
      'ts': DateTime.now().millisecondsSinceEpoch,
    };
    if (sync != null) {
      await sync!.sendSideEvent(chat.id, 'rsvps', sideEvent);
    } else if (sideEvent['remove'] == true) {
      await db.deleteEventRsvp(chat.id, event.id, identity.deviceId ?? '');
    } else {
      await db.saveEventRsvp(
        EventRsvp(
          chatId: chat.id,
          eventId: event.id,
          byId: identity.deviceId ?? '',
          byName: profile.displayName,
          response: response,
          ts: sideEvent['ts'] as int,
        ),
      );
    }
    notifyListeners();
  }

  Future<void> cancelEvent(Chat chat, Message event) async {
    if (!event.mine || event.event == null || event.event!.cancelled) return;
    final sideEvent = {
      'kind': 'event-cancel',
      'v': 1,
      'id': 'ec_${Ids.newId('x').substring(2)}',
      'eventId': event.id,
      'byId': identity.deviceId ?? '',
      'byName': profile.displayName,
      'ts': DateTime.now().millisecondsSinceEpoch,
    };
    if (sync != null) {
      await sync!.sendSideEvent(chat.id, 'rsvps', sideEvent);
    } else {
      await db.updateEvent(
        event.id,
        event.event!.copyWith(
          cancelled: true,
          cancelledTs: sideEvent['ts'] as int,
        ),
      );
    }
    notifyListeners();
  }

  // ---- channels (Phase 6, Updates tab) ----
  // A channel is an announcement-only E2EE group room; see
  // lib/data/updates.dart for the honest architecture note.

  Future<void> _saveChannelFollows() => db.setSetting(
    'channel_follows',
    jsonEncode(channelFollows.toList()..sort()),
  );

  Future<ChannelInfo> _channelInfo(Chat chat) async {
    final meta = await db.groupMetaJson(chat.id) ?? const <String, dynamic>{};
    return ChannelInfo(
      chat: chat,
      following: channelFollows.contains(chat.id),
      verifiedChannel: meta['channel'] == true,
      myRole: GroupRoles.roleOf(meta, identity.deviceId ?? ''),
      followerCount: groups.memberCountOf(meta),
      announcementOnly: GroupSafety.fromMeta(meta['safety']).announcementOnly,
    );
  }

  /// Channels this phone owns or follows, newest activity first.
  Future<List<ChannelInfo>> loadChannels() async {
    await reloadChats();
    final rooms =
        chats
            .where((c) => c.kind == ChatKind.group && isChannelRoom(c.id))
            .toList()
          ..sort((a, b) => b.lastAt.compareTo(a.lastAt));
    return [for (final chat in rooms) await _channelInfo(chat)];
  }

  Future<ChannelInfo?> channelInfo(String roomId) async {
    final chat = await db.chat(roomId);
    if (chat == null) return null;
    return _channelInfo(chat);
  }

  Future<Chat> createChannel(String name, {String description = ''}) async {
    final title = GroupMetaProtocol.cleanName(name);
    if (title.isEmpty) {
      throw ArgumentError(
        'Give the channel a name (up to ${ChannelCaps.maxNameLength} characters).',
      );
    }
    if (description.trim().length > ChannelCaps.maxDescriptionLength) {
      throw ArgumentError(
        'Channel description is limited to '
        '${ChannelCaps.maxDescriptionLength} characters.',
      );
    }
    if (channelFollows.length >= ChannelCaps.maxChannelsPerPhone) {
      throw StateError(
        'You already follow ${ChannelCaps.maxChannelsPerPhone} channels '
        'on this phone. Unfollow one first.',
      );
    }
    final chat = await createGroup(
      title,
      description: description,
      channel: true,
    );
    channelFollows = {...channelFollows, chat.id};
    await _saveChannelFollows();
    await reloadChats();
    return chat;
  }

  /// Follow by invite link/code. Fail-closed like group join:
  /// the room stays 'checking' until signed meta confirms
  /// membership (and the channel flag); a full channel
  /// (5,000 followers) refuses new follows.
  Future<Chat> followChannel(String input) async {
    final roomId = parseChannelRoomId(input);
    if (roomId == null) {
      throw ArgumentError('Paste a channel invite link or code (gc-…).');
    }
    final existing = await db.chat(roomId);
    final alreadyIn =
        existing != null && !existing.left && existing.joinState == 'joined';
    if (!alreadyIn &&
        !channelFollows.contains(roomId) &&
        channelFollows.length >= ChannelCaps.maxChannelsPerPhone) {
      throw StateError(
        'You already follow ${ChannelCaps.maxChannelsPerPhone} channels '
        'on this phone. Unfollow one first.',
      );
    }
    // joinGroup enforces ban + the 5,000 cap when meta is known.
    final chat = await joinGroup(roomId, previewName: 'Channel');
    channelFollows = {...channelFollows, roomId};
    await _saveChannelFollows();
    await resolveJoinCheck(roomId);
    await reloadChats();
    return await db.chat(roomId) ?? chat;
  }

  /// Unfollow = leave the room. Posts already on this phone
  /// stay until the channel is deleted locally (WhatsApp-style
  /// leave); no new posts arrive.
  Future<void> unfollowChannel(Chat chat) async {
    channelFollows = {...channelFollows}..remove(chat.id);
    await _saveChannelFollows();
    await leaveGroup(chat);
    await reloadChats();
  }

  /// Channel feed: privileged authors only. A follower message
  /// that somehow reached this phone (modified client) is
  /// never shown as a channel post.
  Future<List<Message>> channelPosts(Chat chat) async {
    final meta = await db.groupMetaJson(chat.id) ?? const <String, dynamic>{};
    final messages = await db.messages(
      chat.id,
      limit: ChannelCaps.feedPageSize,
    );
    return messages.where((m) {
      if (m.deleted || m.locked) return false;
      if (m.mine) return true;
      final senderId = m.senderId ?? '';
      return senderId.isNotEmpty &&
          GroupRoles.roleOf(meta, senderId).isPrivileged;
    }).toList();
  }

  Future<Message> postToChannel(Chat chat, String text) async {
    final clean = text.trim();
    if (clean.isEmpty) {
      throw ArgumentError('Write something to post.');
    }
    if (clean.length > ChannelCaps.maxPostLength) {
      throw ArgumentError(
        'Channel posts are limited to ${ChannelCaps.maxPostLength} characters.',
      );
    }
    final info = await _channelInfo(await db.chat(chat.id) ?? chat);
    if (!info.canPost) {
      throw StateError(
        info.postBlockReason ??
            'Only the channel owner and admins can post here.',
      );
    }
    // sendText re-checks the announcement gate in GroupService.
    return sendText(info.chat, clean);
  }

  Future<void> markChannelRead(Chat chat) async {
    await db.markRead(chat.id);
    await notifications.cancelForChat(chat.id);
    await reloadChats();
  }

  // ---- events (Phase 6, Updates tab) ----

  /// Every event card on this phone with its RSVPs, across
  /// chats (locked chats excluded in the DB query).
  Future<List<EventItem>> loadEvents() async {
    await reloadChats();
    final messages = await db.eventMessages();
    final rsvps = await db.allEventRsvps();
    final byEvent = <String, List<EventRsvp>>{};
    for (final r in rsvps) {
      (byEvent['${r.chatId}|${r.eventId}'] ??= []).add(r);
    }
    final chatById = {for (final c in chats) c.id: c};
    final myId = identity.deviceId ?? '';
    final items = <EventItem>[];
    for (final message in messages) {
      final chat = chatById[message.chatId];
      if (chat == null) continue;
      final list = byEvent['${message.chatId}|${message.id}'] ?? const [];
      items.add(
        EventItem(
          message: message,
          chat: chat,
          rsvps: list,
          myResponse: list
              .where((r) => r.byId == myId)
              .map((r) => r.response)
              .firstOrNull,
        ),
      );
    }
    return items;
  }

  /// Create an event in a chat I belong to (group, DM or Saved
  /// messages). Delivery/RSVP ride the existing E2EE card +
  /// rsvps side-event transport.
  Future<Message> createEvent(Chat chat, EventData event) async {
    final fresh = await db.chat(chat.id) ?? chat;
    if (fresh.left) {
      throw StateError('You left this chat. Rejoin to create an event.');
    }
    if (fresh.blocked) {
      throw StateError('You blocked this person. Unblock first.');
    }
    if (fresh.kind == ChatKind.group && fresh.joinState != 'joined') {
      throw StateError('You are not a confirmed member of this group yet.');
    }
    return sendEvent(fresh, event);
  }

  /// RSVP from the Events screen: same toggle semantics as the
  /// chat card, but unauthorized/closed states are errors the
  /// UI can show instead of silent no-ops.
  Future<void> rsvpEvent(EventItem item, String response) async {
    if (!EventRsvp.choices.contains(response)) {
      throw ArgumentError('Choose Going, Maybe or Not going.');
    }
    final reason = item.rsvpBlockReason(DateTime.now().millisecondsSinceEpoch);
    if (reason != null) throw StateError(reason);
    await toggleRsvp(item.chat, item.message, response);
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
      // Multi-device sync section: inside this password-wrapped
      // E2EE bundle ONLY. The server stores opaque ciphertext;
      // there is no plaintext server history. See
      // _buildSyncSection/_applySyncSection.
      'sync': await _buildSyncSection(),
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
      if (groups.length > 100 || dms.length > 200)
        'capsWarning':
            'Backup keeps the first 100 groups and 200 DMs; '
            'the rest stay on this phone only.',
      'settings': {
        'gc_theme': themeMode == 'dark' ? 'dark' : 'light',
        'gc_notif_v1': showPreview ? '1' : '0',
        'gc_enter_send_v1': enterSend ? '1' : '0',
        'gc_auto_download_v1': autoDownloadMedia ? '1' : '0',
        'gc_directory_findable_v1': '1',
        'discoverability_disclaimer_ack_v1': discoverabilityDisclaimerAcked
            ? '1'
            : '0',
        'gc_hide_online_v1': hideOnline ? '1' : '0',
        'language': language,
        'chat_wallpaper': chatWallpaper,
        'theme_mode': themeMode,
        'ghost_mode': ghostMode ? '1' : '0',
        'hide_typing': hideTyping ? '1' : '0',
        'read_receipts': readReceipts ? '1' : '0',
        'notif_sound': notifSound ? '1' : '0',
        'notif_vibrate': notifVibrate ? '1' : '0',
        'avatar_color': '$avatarColorIndex',
        'p6_settings': p6.encode(),
      },
    };
  }

  /// Budgeted sync payload: newest messages across chats
  /// (union-merged on the other device), chat metadata, read
  /// cursors, reactions for synced messages. Media BYTES never
  /// sync here — hosted ciphertext refs + keys (inside the
  /// encrypted bundle) let the other device fetch+decrypt;
  /// inline media data is excluded. Cap keeps the whole bundle
  /// under the client decrypt cap (~1.2MB ciphertext).
  static const _syncBudgetChars = 520000;

  Future<Map<String, dynamic>> _buildSyncSection() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final chats = <Map<String, dynamic>>[];
    final readCursors = <String, int>{};
    for (final c in await db.chats()) {
      if (c.kind == ChatKind.saved || c.left) continue;
      chats.add({
        'id': c.id,
        'kind': c.kind.name,
        'title': c.title,
        'username': ?c.username,
        'code': ?c.code,
        'peerPubkey': ?c.peerPubkey,
        'muted': c.muted,
        'favorite': c.favorite,
        'disappearMs': c.disappearMs,
        'lastAt': c.lastAt,
        'lockedChat': c.lockedChat,
        'archived': c.archived,
        'pinnedAt': c.pinnedAt,
        'folder': ?c.folder,
        'blocked': c.blocked,
      });
      final cursor =
          int.tryParse(await db.setting('read_cursor:${c.id}') ?? '') ?? 0;
      if (cursor > 0) readCursors[c.id] = cursor;
    }
    final messages = <Map<String, dynamic>>[];
    var used = 0;
    for (final m in await db.recentMessages(limit: 600)) {
      if (m.chatId == 'saved') continue;
      // View-once never syncs to another device.
      if (m.viewOnce) continue;
      final entry = <String, dynamic>{
        'id': m.id,
        'chatId': m.chatId,
        'sender': m.sender,
        'senderId': ?m.senderId,
        'senderPubkey': ?m.senderPubkey,
        'body': m.body,
        'createdAt': m.createdAt,
        'mine': m.mine,
        'status': m.status.name,
        'mediaName': ?m.mediaName,
        'mediaType': ?m.mediaType,
        'mediaSize': m.mediaSize,
        'mediaUrl': ?m.mediaUrl,
        'mediaKey': ?m.mediaKey,
        'mediaIv': ?m.mediaIv,
        'mediaTag': ?m.mediaTag,
        'mediaHash': ?m.mediaHash,
        'mediaChunks': ?m.mediaChunks,
        'durationMs': m.durationMs,
        'peaks': m.peaks,
        'replyToId': ?m.replyToId,
        'replyToSender': ?m.replyToSender,
        'replyToSnippet': ?m.replyToSnippet,
        'edited': m.edited,
        'starred': m.starred,
        'pinned': m.pinned,
        'expiresAt': ?m.expiresAt,
        'poll': ?m.poll?.toJson(),
      };
      final cost = jsonEncode(entry).length;
      if (used + cost > _syncBudgetChars) continue;
      used += cost;
      messages.add(entry);
    }
    messages.sort(
      (a, b) => (a['createdAt'] as int).compareTo(b['createdAt'] as int),
    );
    final syncedIds = messages.map((m) => m['id'] as String).toSet();
    final reactions = <Map<String, dynamic>>[];
    for (final c in await db.chats()) {
      for (final r in await db.reactionsFor(c.id)) {
        if (!syncedIds.contains(r.targetId)) continue;
        reactions.add({
          'chatId': r.chatId,
          'targetId': r.targetId,
          'byId': r.byId,
          'byName': r.byName,
          'emoji': r.emoji,
          'ts': r.ts,
        });
        if (reactions.length >= 500) break;
      }
    }
    return {
      'v': 1,
      'rev': now,
      'deviceId': identity.deviceId ?? '',
      'chats': chats.take(300).toList(),
      'messages': messages,
      'reactions': reactions,
      'readCursors': readCursors,
    };
  }

  /// Union-merge a sync section from another device: chats by
  /// id (never wipe local), messages by id (tick/star/pin only
  /// advance), reactions by primary key, read cursors by max.
  /// Returns true when anything changed.
  Future<bool> _applySyncSection(Object? raw) async {
    if (raw is! Map || raw['v'] != 1) return false;
    final rev = raw['rev'] is num ? (raw['rev'] as num).toInt() : 0;
    final localRev = int.tryParse(await db.setting('sync_rev') ?? '') ?? 0;
    var changed = false;
    final chats = raw['chats'];
    if (chats is List) {
      for (final entry in chats.take(300)) {
        if (entry is! Map) continue;
        final id = entry['id'];
        if (id is! String || !Rooms.isValid(id)) continue;
        final kind = entry['kind'] == 'dm' ? ChatKind.dm : ChatKind.group;
        await db.insertChatIfAbsent(
          Chat(
            id: id,
            kind: kind,
            title: (entry['title'] as String?) ?? 'Chat',
            username: entry['username'] as String?,
            code: entry['code'] as String?,
            peerPubkey: entry['peerPubkey'] as String?,
            lastAt: (entry['lastAt'] as num?)?.toInt() ?? 0,
            muted: entry['muted'] == true,
            favorite: entry['favorite'] == true,
            disappearMs: (entry['disappearMs'] as num?)?.toInt() ?? 0,
          ),
        );
        // Organization round-trips inside the encrypted bundle:
        // locked/archived/pinned/folder/blocked.
        final pinnedAt = (entry['pinnedAt'] as num?)?.toInt() ?? 0;
        if (pinnedAt > 0 ||
            entry['archived'] == true ||
            entry['folder'] is String) {
          await db.updateChatOrganization(
            id,
            pinnedAt: pinnedAt > 0 ? pinnedAt : null,
            archived: entry['archived'] == true ? true : null,
            folder: entry['folder'] is String
                ? entry['folder'] as String
                : null,
          );
        }
        if (entry['lockedChat'] == true) {
          await db.setChatLocked(id, true);
        }
        if (entry['blocked'] == true && entry['peerPubkey'] is String) {
          await db.blockPerson(
            BlockedPerson(
              pubkey: entry['peerPubkey'] as String,
              name: (entry['title'] as String?) ?? 'X Group user',
              username: entry['username'] as String?,
              blockedAt: DateTime.now().millisecondsSinceEpoch,
            ),
          );
        }
      }
    }
    final messages = raw['messages'];
    if (messages is List) {
      for (final entry in messages.take(1000)) {
        if (entry is! Map) continue;
        final id = entry['id'];
        final chatId = entry['chatId'];
        if (id is! String || id.isEmpty || id.length > 128) continue;
        if (chatId is! String || !Rooms.isValid(chatId)) continue;
        if (entry['viewOnce'] == true) continue;
        if (await db.chat(chatId) == null) continue;
        final status = MessageStatus.values.firstWhere(
          (v) => v.name == entry['status'],
          orElse: () => MessageStatus.sent,
        );
        final existing = await db.messageById(id);
        if (existing != null) {
          await db.setMessageStatus(id, status);
          if (entry['starred'] == true && !existing.starred) {
            await db.setStarred(id, true);
            changed = true;
          }
          if (entry['pinned'] == true && !existing.pinned) {
            await db.applyPin(
              id,
              true,
              (entry['createdAt'] as num?)?.toInt() ?? 0,
            );
            changed = true;
          }
          continue;
        }
        final peaksRaw = entry['peaks'];
        final syncMessage = Message(
          id: id,
          chatId: chatId,
          sender: (entry['sender'] as String?) ?? 'X Group user',
          senderId: entry['senderId'] as String?,
          senderPubkey: entry['senderPubkey'] as String?,
          body: (entry['body'] as String?) ?? '',
          createdAt: (entry['createdAt'] as num?)?.toInt() ?? 0,
          mine: entry['mine'] == true,
          status: status,
          mediaName: entry['mediaName'] as String?,
          mediaType: entry['mediaType'] as String?,
          mediaSize: (entry['mediaSize'] as num?)?.toInt() ?? 0,
          mediaUrl: entry['mediaUrl'] as String?,
          mediaKey: entry['mediaKey'] as String?,
          mediaIv: entry['mediaIv'] as String?,
          mediaTag: entry['mediaTag'] as String?,
          mediaHash: entry['mediaHash'] as String?,
          mediaChunks: entry['mediaChunks'] as String?,
          durationMs: (entry['durationMs'] as num?)?.toInt() ?? 0,
          peaks: peaksRaw is List
              ? peaksRaw
                    .whereType<num>()
                    .map((e) => e.round().clamp(0, 100))
                    .toList()
              : const [],
          replyToId: entry['replyToId'] as String?,
          replyToSender: entry['replyToSender'] as String?,
          replyToSnippet: entry['replyToSnippet'] as String?,
          edited: entry['edited'] == true,
          starred: entry['starred'] == true,
          pinned: entry['pinned'] == true,
          expiresAt: (entry['expiresAt'] as num?)?.toInt(),
          poll: entry['poll'] is Map
              ? PollData.fromWire(entry['poll'] as Map)
              : null,
        );
        // My still-queued message from another device joins
        // this device's outbox (same id: transports dedupe).
        final inserted =
            syncMessage.mine &&
                syncMessage.status.isQueued &&
                syncMessage.mediaName == null
            ? await () async {
                await db.insertOutgoing(syncMessage);
                return true;
              }()
            : await db.insertIncoming(syncMessage, countUnread: false);
        changed = inserted || changed;
      }
    }
    final reactions = raw['reactions'];
    if (reactions is List) {
      for (final entry in reactions.take(500)) {
        if (entry is! Map) continue;
        final chatId = entry['chatId'];
        final targetId = entry['targetId'];
        final byId = entry['byId'];
        final emoji = entry['emoji'];
        if (chatId is! String ||
            targetId is! String ||
            byId is! String ||
            emoji is! String ||
            emoji.isEmpty) {
          continue;
        }
        await db.applyReaction(
          Reaction(
            chatId: chatId,
            targetId: targetId,
            byId: byId,
            byName: (entry['byName'] as String?) ?? 'Someone',
            emoji: emoji.length > 8 ? emoji.substring(0, 8) : emoji,
            ts: (entry['ts'] as num?)?.toInt() ?? 0,
          ),
          chatId: chatId,
          targetId: targetId,
          byId: byId,
        );
      }
    }
    final cursors = raw['readCursors'];
    if (cursors is Map) {
      for (final e in cursors.entries) {
        if (e.key is! String || e.value is! num) continue;
        final key = 'read_cursor:${e.key}';
        final local = int.tryParse(await db.setting(key) ?? '') ?? 0;
        final remote = (e.value as num).toInt();
        if (remote > local) await db.setSetting(key, '$remote');
      }
    }
    if (rev > localRev) await db.setSetting('sync_rev', '$rev');
    if (changed) await reloadChats();
    return changed;
  }

  /// Debounced auto-backup while signed in (was: bundle only
  /// written at sign-in, so other devices restored stale state).
  /// Cloud storage / backup auto-sync is OFF (the default):
  /// periodic backup pull/push must not run. Explicit manual
  /// and Google sign-in/restore backups are unaffected — they
  /// call _backupNow(explicit: true) or upload directly.
  bool get _cloudBackupOff =>
      !p6.cloudStorageEnabled || p6.backupFrequency == 'off';

  void scheduleBackupSync() {
    if (_cloudBackupOff) return;
    // Backup frequency (Chats settings): auto-sync only when
    // due. Sign-in restore and manual backup are unaffected.
    if (!p6.backupDue(
      int.tryParse(lastBackupAt ?? ''),
      DateTime.now().millisecondsSinceEpoch,
    )) {
      return;
    }
    if (!_canAutoBackup) return;
    // reloadChats calls this after every reload; resetting the
    // 8s timer each time meant a busy sync postponed the backup
    // forever and churned timers. First schedule stands.
    if (_backupDebounce?.isActive ?? false) return;
    _backupDebounce = Timer(const Duration(seconds: 8), () {
      unawaited(_backupNow().catchError((_) {}));
    });
  }

  /// Periodic multi-device pull while signed in: re-login
  /// fetches the opaque bundle, merge its sync section only
  /// (identity is never re-applied), then push local state.
  void _startBackupSyncLoop() {
    if (_backupTimer?.isActive ?? false) return;
    _backupTimer = Timer.periodic(const Duration(minutes: 5), (_) {
      unawaited(pullBackupSync().catchError((_) => false));
    });
  }

  /// Pull the opaque bundle with the access token (refreshing
  /// once on 401 via ApiClient) — NO password re-login every
  /// 5 minutes. The password is only used locally to decrypt.
  Future<bool> pullBackupSync() async {
    // Periodic path only (5-min loop): honour cloud/backup OFF.
    // Sign-in/Google restore fetch the bundle on their own
    // explicit paths and are not gated here.
    if (_cloudBackupOff) return false;
    final password = _accountPassword;
    if (accountUsername == null ||
        password == null ||
        _recoveryBlocked ||
        _bundleAccount != accountUsername) {
      return false;
    }
    if (api.sessionNeedsRefresh) await _refreshAccessToken();
    final bundleText = await api.fetchBundle();
    var changed = false;
    if (bundleText != null && bundleText.isNotEmpty) {
      final dec = await RecoveryCrypto.decryptEnvelope(
        bundleText,
        password,
        'password',
      );
      _bundleKey = dec.bundleKey;
      _passwordWrap = dec.passwordWrap;
      _recoveryWrap = dec.recoveryWrap;
      _googleWrap = dec.googleWrap;
      final plain = jsonDecode(dec.plainText) as Map<String, dynamic>;
      changed = await _applySyncSection(plain['sync']);
    }
    await _backupNow();
    return changed;
  }

  void _clearBundleSecrets() {
    _accountPassword = null;
    _bundleKey = null;
    _passwordWrap = null;
    _recoveryWrap = null;
    _googleWrap = null;
    _bundleAccount = null;
  }

  /// Auto-backup may run when this device holds the bundle key
  /// for the signed-in account and at least one wrap can be
  /// (re)written: the password, or the Google wrap that Google
  /// sign-in enables by default. Never while recovery-blocked —
  /// a backup this device cannot open is never overwritten.
  bool get _canAutoBackup =>
      !_recoveryBlocked &&
      _bundleAccount != null &&
      _bundleAccount == accountUsername &&
      (_accountPassword != null || (_bundleKey != null && _googleWrap != null));

  /// Local signed-out state, always applied (even offline):
  /// account fields, session, bundle secrets, timers, token.
  Future<void> _clearLocalAccount({bool keepDeleteAfter = false}) async {
    _pendingGoogle = null;
    _clearBundleSecrets();
    _recoveryBlocked = false;
    _backupTimer?.cancel();
    _backupDebounce?.cancel();
    accountUsername = null;
    accountEmail = null;
    emailVerified = null;
    accountStatus = null;
    hasPassword = null;
    hasRecoveryCode = null;
    googleWrapEnabled = false;
    if (!keepDeleteAfter) deleteAfter = null;
    api.token = null;
    api.tokenExpiresAtMs = null;
    await sessionStore.clear();
    await db.setSetting('account_username', null);
    await db.setSetting('account_email', null);
    notifyListeners();
  }

  /// After register/Google-create: the account username becomes
  /// the profile @username claim (pending offline, never lost).
  Future<void> _adoptAccountUsername(String username) async {
    final u = Usernames.normalize(username);
    if (u.isEmpty) return;
    if (profile.username == u) {
      _queueDirectoryPublish();
      return;
    }
    await _persistUsername(u, 'pending');
    unawaited(claimUsername(u).then((_) {}, onError: (_) {}));
  }

  /// [password] null = Google-only session: the existing
  /// password wrap (if any) is preserved, never dropped, and
  /// the google/recovery wraps carry the envelope.
  Future<String> _encryptBundle(
    String? password, {
    String? recoveryCode,
    Map<String, dynamic>? plain,
  }) async {
    final bundle = plain ?? await _buildBundle();
    final enc = await RecoveryCrypto.encryptEnvelope(
      jsonEncode(bundle),
      password: password,
      recoveryCode: recoveryCode,
      existingKey: _bundleKey,
      existingPasswordWrap: _passwordWrap,
      existingRecoveryWrap: _recoveryWrap,
      existingGoogleWrap: _googleWrap,
    );
    _bundleKey = enc.bundleKey;
    _passwordWrap = enc.passwordWrap;
    _recoveryWrap = enc.recoveryWrap;
    _googleWrap = enc.googleWrap;
    return enc.envelope;
  }

  /// Validate-before-mutate, atomic-ish bundle restore.
  /// Everything is shape-checked first; on any failure the
  /// previous identity/profile are restored and nothing else
  /// was written. Returns honest warnings (different identity,
  /// caps) for the UI. Chats are insert-if-absent only.
  Future<List<String>> _applyBundle(Map<String, dynamic> bundle) async {
    if (bundle['kind'] != 'x-group-recovery') {
      throw const FormatException('bad bundle');
    }
    final id = bundle['identity'];
    if (id is! Map) throw const FormatException('bad bundle');
    final prof = id['profile'] is Map ? id['profile'] as Map : const {};
    final nostrSk = id['nostrSk'];
    if (nostrSk is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(nostrSk)) {
      throw const FormatException('bad identity');
    }
    final signal = id['signal'];
    if (signal != null && signal is! Map) {
      throw const FormatException('bad signal identity');
    }
    final groupsRaw = bundle['groups'];
    final dmsRaw = bundle['dms'];
    if (groupsRaw != null && groupsRaw is! List) {
      throw const FormatException('bad bundle');
    }
    if (dmsRaw != null && dmsRaw is! List) {
      throw const FormatException('bad bundle');
    }
    final warnings = <String>[];
    if (bundle['capsWarning'] is String) {
      warnings.add(bundle['capsWarning'] as String);
    }
    if (groupsRaw is List && groupsRaw.length > 100) {
      warnings.add('Only the first 100 groups were restored.');
    }
    if (dmsRaw is List && dmsRaw.length > 200) {
      warnings.add('Only the first 200 DMs were restored.');
    }
    // Snapshot for rollback.
    final oldProfile = profile;
    final oldPending = usernamePending;
    final oldStatus = usernameStatus;
    String? oldSecretHex;
    try {
      oldSecretHex = identity.secretHex;
    } catch (_) {}
    final oldDeviceId = identity.deviceId;
    final oldPub = identity.publicKeyHex;
    try {
      final okIdentity = await identity.importIdentity(
        nostrSkHex: nostrSk,
        deviceId: prof['deviceId'] as String?,
      );
      if (!okIdentity) throw const FormatException('bad identity');
      if (oldPub != null && identity.publicKeyHex != oldPub) {
        warnings.add(
          'This backup belongs to a different identity than the '
          'one on this phone. That identity is now active here; '
          'close and reopen the app so sync restarts cleanly.',
        );
      }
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
      await _persistProfileSnapshot();
      await _applyBundleSettings(bundle['settings']);
      final now = DateTime.now().millisecondsSinceEpoch;
      if (groupsRaw is List) {
        for (final g in groupsRaw.take(100)) {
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
      if (dmsRaw is List) {
        for (final d in dmsRaw.take(200)) {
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
      await _applySyncSection(bundle['sync']);
    } catch (_) {
      // Roll back identity + profile; chats only ever inserted
      // if absent, so nothing local was destroyed.
      if (oldSecretHex != null) {
        await identity.importIdentity(
          nostrSkHex: oldSecretHex,
          deviceId: oldDeviceId,
        );
      }
      profile = oldProfile;
      usernamePending = oldPending;
      usernameStatus = oldStatus;
      await db.setSetting('display_name', profile.displayName);
      await db.setSetting('username', profile.username);
      await db.setSetting('username_pending', usernamePending);
      await db.setSetting('username_status', usernameStatus);
      await db.setSetting('code', profile.code);
      await db.setSetting('profile_photo', profile.photo);
      await db.setSetting('profile_bio', profile.bio);
      rethrow;
    }
    lastBundleWarnings = warnings;
    await reloadChats();
    // Restored identity is listed in people search at once.
    _queueDirectoryPublish();
    unawaited(sync?.syncNow() ?? Future.value());
    unawaited(push?.register() ?? Future.value());
    return warnings;
  }

  Future<void> _applyBundleSettings(Object? raw) async {
    // Mandatory discoverability survives restore even when the
    // backup predates it or recorded an opt-out: force the
    // flag on and mark the listing for (re)publish. A restored
    // disclaimer ack is honoured; a missing/'0' ack never
    // clears a local acknowledgement.
    await db.setSetting(DiscoverabilityDisclaimer.findableSettingKey, '1');
    if (directoryPublishState == 'off') {
      directoryPublishState = 'pending';
    }
    await db.setSetting(
      DiscoverabilityDisclaimer.publishStateSettingKey,
      directoryPublishState,
    );
    if (raw is! Map) return;
    if (raw['discoverability_disclaimer_ack_v1'] == '1' &&
        !discoverabilityDisclaimerAcked) {
      discoverabilityDisclaimerAcked = true;
      await db.setSetting(DiscoverabilityDisclaimer.ackSettingKey, '1');
    }
    bool? flag(String k) => raw[k] == '1'
        ? true
        : raw[k] == '0'
        ? false
        : null;
    final theme = raw['theme_mode'];
    if (theme == 'light' || theme == 'dark' || theme == 'system') {
      themeMode = theme as String;
      await db.setSetting('theme_mode', themeMode);
    } else if (raw['gc_theme'] == 'dark' || raw['gc_theme'] == 'light') {
      themeMode = raw['gc_theme'] as String;
      await db.setSetting('theme_mode', themeMode);
    }
    final lang = raw['language'];
    if (lang == 'en' || lang == 'hi' || lang == 'system') {
      language = lang == 'system' || supportedLanguageCodes.contains(lang)
          ? lang as String
          : 'en';
      await db.setSetting('language', language);
    }
    final wallpaper = raw['chat_wallpaper'];
    if (wallpaper == 'doodle' ||
        wallpaper == 'plain' ||
        wallpaper == 'marigold') {
      chatWallpaper = wallpaper as String;
      await db.setSetting('chat_wallpaper', chatWallpaper);
    }
    Future<void> applyFlag(
      String bundleKey,
      String settingKey,
      void Function(bool) set,
    ) async {
      final v = flag(bundleKey);
      if (v == null) return;
      set(v);
      await db.setSetting(settingKey, v ? '1' : '0');
    }

    await applyFlag('gc_notif_v1', 'show_preview', (v) => showPreview = v);
    await applyFlag('gc_enter_send_v1', 'enter_send', (v) => enterSend = v);
    await applyFlag(
      'gc_auto_download_v1',
      'auto_download_media',
      (v) => autoDownloadMedia = v,
    );
    // gc_directory_findable_v1 is deliberately not applied:
    // a backup recorded under the old opt-out cannot hide a
    // restored identity. Forced on above.
    await applyFlag('gc_hide_online_v1', 'hide_online', (v) => hideOnline = v);
    await applyFlag('ghost_mode', 'ghost_mode', (v) => ghostMode = v);
    await applyFlag('hide_typing', 'hide_typing', (v) => hideTyping = v);
    await applyFlag('read_receipts', 'read_receipts', (v) => readReceipts = v);
    await applyFlag('notif_sound', 'notif_sound', (v) => notifSound = v);
    await applyFlag('notif_vibrate', 'notif_vibrate', (v) => notifVibrate = v);
    final p6Raw = raw['p6_settings'];
    if (p6Raw is String && p6Raw.isNotEmpty) {
      p6 = P6Settings.decode(p6Raw);
      await db.setSetting(P6Settings.storageKey, p6.encode());
      _applyP6ToServices();
    }
    final color = int.tryParse('${raw['avatar_color'] ?? ''}');
    if (color != null) {
      avatarColorIndex = color.clamp(0, 5);
      await db.setSetting('avatar_color', '$avatarColorIndex');
    }
  }

  /// [explicit] = a manual/Google/sign-in backup the user just
  /// asked for: it runs even when cloud/backup auto-sync is
  /// OFF. Periodic/debounced callers leave it false and are
  /// gated by _cloudBackupOff.
  Future<void> _backupNow({bool explicit = false}) async {
    if (!explicit && _cloudBackupOff) return;
    if (!_canAutoBackup) return;
    _startBackupSyncLoop();
    final envelope = await _encryptBundle(_accountPassword);
    try {
      await api.uploadBundleV2(envelope);
    } on ApiException catch (e) {
      if (e.statusCode != 404 && e.statusCode != 405) rethrow;
      await api.uploadBundle(envelope); // pre-v2 server
    }
    lastBackupAt = '${DateTime.now().millisecondsSinceEpoch}';
    await db.setSetting('last_backup_at', lastBackupAt);
  }

  /// Sign in + restore identity/groups/DMs from encrypted bundle.
  /// Returns a plain-language outcome for the UI.
  Future<String> signIn(String username, String password) async {
    final outcome = await _signInLegacy(username, password);
    await _clearSignedOutAndResume();
    return outcome;
  }

  Future<String> _signInLegacy(String username, String password) async {
    final result = await api.login(
      username.trim(),
      password,
      deviceId: identity.deviceId,
      pubkey: identity.publicKeyHex,
    );
    if (accountUsername != null && accountUsername != result.username) {
      _clearBundleSecrets();
    }
    accountUsername = result.username;
    hasRecoveryCode = result.hasRecoveryCode;
    await db.setSetting('account_username', result.username);
    _queueDirectoryPublish();
    final bundleText = result.bundle;
    if (bundleText is String && bundleText.isNotEmpty) {
      try {
        final dec = await RecoveryCrypto.decryptEnvelope(
          bundleText,
          password,
          'password',
        );
        final plain = jsonDecode(dec.plainText) as Map<String, dynamic>;
        final warnings = await _applyBundle(plain);
        _bundleKey = dec.bundleKey;
        _passwordWrap = dec.passwordWrap;
        _recoveryWrap = dec.recoveryWrap;
        _googleWrap = dec.googleWrap;
        _accountPassword = password;
        _bundleAccount = result.username;
        _recoveryBlocked = false;
        notifyListeners();
        return ['Identity restored on this phone.', ...warnings].join(' ');
      } catch (_) {
        _clearBundleSecrets();
        _recoveryBlocked = true;
        notifyListeners();
        return 'Signed in, but the saved backup could not be opened with this password. Nothing was changed.';
      }
    }
    _accountPassword = password;
    _bundleAccount = result.username;
    _recoveryBlocked = false;
    try {
      await _backupNow(explicit: true);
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
    hasPassword = true;
    _accountPassword = password;
    _bundleAccount = result.username;
    _recoveryBlocked = false;
    await db.setSetting('account_username', result.username);
    await _clearSignedOutAndResume();
    await _adoptAccountUsername(result.username);
    notifyListeners();
    return code;
  }

  /// Sign out v2 first, legacy fallback; local state ALWAYS
  /// clears, even offline (finally). Logout stops the whole
  /// live surface first — sync, FCM, shade alerts/actions —
  /// so nothing can pull, publish or notify behind Welcome;
  /// chats/identity stay on the phone for re-login.
  Future<void> signOut() async {
    // Gate FIRST (memory + DB): timers, wakes and shade
    // actions racing the awaits below all see signed-out.
    signedOut = true;
    signedOutExplicit = true;
    try {
      await db.setSetting('signed_out', '1');
      await db.setSetting('signed_out_explicit', '1');
    } catch (_) {
      // In-memory gate holds for this process; the finally
      // below retries the persisted flags.
    }
    _gapTimer?.cancel();
    _gapTimer = null;
    try {
      await sync?.stopForSignOut();
    } catch (_) {}
    await _cancelAllNotifications();
    // Unregister this phone's push target best-effort, while
    // the session token still exists. Failure (offline) is
    // not fatal: the wake gate above drops any queued wake,
    // and re-login re-registers.
    final pushToken = push?.token;
    if (pushToken != null && pushToken.isNotEmpty) {
      try {
        await api.unregisterPushToken(pushToken);
      } catch (_) {}
    }
    if (push != null) {
      push!.registeredRooms = const [];
      push!.registeredMuted = const [];
      push!.lastRegistrationOk = null;
    }
    _pushInitStarted = false;
    try {
      try {
        await api.logoutV2();
      } on ApiException catch (e) {
        if (e.statusCode == 404 || e.statusCode == 405) {
          await api.logout();
        } else if (e.statusCode != 401) {
          rethrow;
        }
      }
    } finally {
      await _clearLocalAccount();
      signedOut = true;
      signedOutExplicit = true;
      await db.setSetting('signed_out', '1');
      await db.setSetting('signed_out_explicit', '1');
      notifyListeners();
    }
  }

  /// Change (or, for Google-only accounts, set) the password.
  /// Refused while recovery-blocked: rewrapping would destroy
  /// a backup this device cannot open. Returns a one-time
  /// recovery code when one had to be created (Google-only
  /// with no bundle key yet), else null.
  Future<String?> changeAccountPassword(String current, String next) async {
    if (_recoveryBlocked) {
      throw StateError(
        'Your saved backup could not be opened on this phone, '
        'so the password cannot be changed here. Sign in with '
        'your recovery code first — nothing was changed.',
      );
    }
    if (next.length < 8) {
      throw ArgumentError('Password needs at least 8 characters.');
    }
    final googleOnly = hasPassword == false;
    String? newRecoveryCode;
    String? envelope;
    if (_bundleKey != null || _bundleAccount == accountUsername) {
      envelope = await _encryptBundle(next);
    } else {
      // No bundle key on this device (Google-only): create the
      // backup under the new password + a fresh recovery code.
      newRecoveryCode = RecoveryCrypto.generateRecoveryCode();
      envelope = await _encryptBundle(next, recoveryCode: newRecoveryCode);
    }
    try {
      await api.changePasswordV2(
        currentPassword: googleOnly ? '' : current,
        newPassword: next,
        bundle: envelope,
      );
    } on ApiException catch (e) {
      if ((e.statusCode == 404 || e.statusCode == 405) && !googleOnly) {
        await api.changePassword(
          currentPassword: current,
          newPassword: next,
          bundle: envelope,
        );
      } else {
        rethrow;
      }
    }
    _accountPassword = next;
    _bundleAccount = accountUsername;
    hasPassword = true;
    if (newRecoveryCode != null) hasRecoveryCode = true;
    notifyListeners();
    return newRecoveryCode;
  }

  /// Regenerate recovery code; returns it for one-time display.
  Future<String> regenerateRecoveryCode() async {
    if (_recoveryBlocked) {
      throw StateError(
        'Your saved backup could not be opened on this phone, '
        'so a new recovery code cannot be created here. '
        'Nothing was changed.',
      );
    }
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
    // Secrets from the decrypted bundle are only kept after the
    // reset succeeds (below); a failed reset clears them.
    Map<String, dynamic>? plain;
    final bundleText = step1.bundle;
    if (bundleText is String && bundleText.isNotEmpty) {
      final dec = await RecoveryCrypto.decryptEnvelope(
        bundleText,
        recoveryCode,
        'recovery',
      );
      _bundleKey = dec.bundleKey;
      _passwordWrap = dec.passwordWrap;
      _recoveryWrap = dec.recoveryWrap;
      _googleWrap = dec.googleWrap;
      plain = jsonDecode(dec.plainText) as Map<String, dynamic>;
    }
    final envelope = plain == null
        ? null
        : await _encryptBundle(newPassword, plain: plain);
    final AuthResult result;
    try {
      result = await api.forgotReset(
        username: username.trim(),
        recoveryCode: recoveryCode,
        newPassword: newPassword,
        bundle: envelope,
        deviceId: identity.deviceId,
        pubkey: identity.publicKeyHex,
      );
    } catch (_) {
      _clearBundleSecrets();
      rethrow;
    }
    accountUsername = result.username;
    hasRecoveryCode = true;
    hasPassword = true;
    _accountPassword = newPassword;
    _bundleAccount = result.username;
    _recoveryBlocked = false;
    await db.setSetting('account_username', result.username);
    var warnings = const <String>[];
    if (plain != null) warnings = await _applyBundle(plain);
    await _clearSignedOutAndResume();
    notifyListeners();
    return [
      'Password reset. Identity restored on this phone.',
      ...warnings,
    ].join(' ');
  }

  /// Delete = v2 7-day grace + password ONLY. Never the legacy
  /// immediate delete, and never without the password. Local
  /// session clears; chats/identity on this phone stay.
  /// Returns the delete-after timestamp for honest UI copy.
  Future<String?> deleteAccount(String password) async {
    if (password.isEmpty && hasPassword != false) {
      throw ArgumentError('Enter your password to delete the account.');
    }
    final String? after;
    try {
      after = await api.scheduleDeletion(password);
    } on ApiException catch (e) {
      if (e.statusCode == 404 || e.statusCode == 405) {
        throw StateError(
          'Account deletion needs the server update, which is '
          'not deployed yet. Your account was NOT deleted.',
        );
      }
      rethrow;
    }
    deleteAfter = after;
    await _clearLocalAccount(keepDeleteAfter: true);
    return after;
  }

  Future<void> deactivateAccount(String password) async {
    if (password.isEmpty && hasPassword != false) {
      throw ArgumentError('Enter your password to deactivate.');
    }
    try {
      await api.deactivateAccount(password);
    } on ApiException catch (e) {
      if (e.statusCode == 404 || e.statusCode == 405) {
        throw StateError(
          'Deactivation needs the server update, which is not '
          'deployed yet. Your account was NOT deactivated.',
        );
      }
      rethrow;
    }
    await _clearLocalAccount();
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
    await _persistProfileSnapshot();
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
    bool sessionOnly = false,
  }) async {
    final outcome = await _applyAuthResultInner(
      result,
      password: password,
      googleSecret: googleSecret,
      sessionOnly: sessionOnly,
    );
    // A real sign-in (email/username, Google, register, email
    // reset) ends an explicit logout and resumes sync/FCM.
    // Session refresh/restore alone never does.
    if (!sessionOnly) await _clearSignedOutAndResume();
    return outcome;
  }

  Future<String> _applyAuthResultInner(
    AuthResult result, {
    String? password,
    String? googleSecret,
    bool sessionOnly = false,
  }) async {
    final previousAccount = accountUsername;
    final switched =
        previousAccount != null &&
        result.username.isNotEmpty &&
        previousAccount != result.username;
    if (switched) _clearBundleSecrets();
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
    if (accountEmail != null) {
      await db.setSetting('account_email', accountEmail);
    }
    if (result.refreshToken != null && result.refreshToken!.isNotEmpty) {
      await sessionStore.save(
        refreshToken: result.refreshToken!,
        username: accountUsername,
      );
    }
    if (sessionOnly) {
      // Refresh/restore: session only. Never apply the bundle,
      // never poison recovery state, never set a password.
      notifyListeners();
      return 'Signed in.';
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
          final plain = jsonDecode(dec.plainText) as Map<String, dynamic>;
          final warnings = await _applyBundle(plain);
          _bundleKey = dec.bundleKey;
          _passwordWrap = dec.passwordWrap;
          _recoveryWrap = dec.recoveryWrap;
          _googleWrap = dec.googleWrap;
          if (password != null) _accountPassword = password;
          _bundleAccount = accountUsername;
          _recoveryBlocked = false;
          notifyListeners();
          return ['Identity restored on this phone.', ...warnings].join(' ');
        } catch (_) {
          // Try the next wrap; never partially apply.
        }
      }
      // Bundle exists but cannot be opened with these secrets.
      // If this device already holds the key for THIS account
      // (e.g. password sign-in, then Google sign-in to enable
      // Google backup), keep it — nothing is blocked and the
      // wrap can now be added. Otherwise block backup and do
      // NOT keep the password as if it opened it.
      if (_bundleKey != null && _bundleAccount == accountUsername) {
        if (password != null) _accountPassword = password;
        _recoveryBlocked = false;
        notifyListeners();
        return 'Signed in.';
      }
      _clearBundleSecrets();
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
    _bundleAccount = accountUsername;
    _recoveryBlocked = false;
    notifyListeners();
    return 'Signed in.';
  }

  /// Apply an email-reset result as a real sign-in (session +
  /// bundle handling), instead of discarding it.
  Future<String> applyEmailResetResult(AuthResult result, String newPassword) =>
      _applyAuthResult(result, password: newPassword);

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
      hasPassword = true;
      _bundleAccount = result.username;
      await _adoptAccountUsername(result.username);
      // Only claim a verification email when the server says so.
      return (
        recoveryCode: code,
        verificationSent: result.verificationSent ?? false,
      );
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
      emailVerified = false;
      hasRecoveryCode = true;
      hasPassword = true;
      _accountPassword = password;
      _bundleAccount = result.username;
      _recoveryBlocked = false;
      await db.setSetting('account_username', result.username);
      await db.setSetting('account_email', accountEmail);
      await _clearSignedOutAndResume();
      await _adoptAccountUsername(result.username);
      notifyListeners();
      return (recoveryCode: code, verificationSent: false);
    }
  }

  /// Google primary sign-in: one-tap account picker -> ID token
  /// -> server JWKS verification ([ApiClient.googleLogin]).
  ///
  /// First time the unique username is auto-generated from the
  /// Google display name / email local part and claimed
  /// silently (server suggestion first, numeric suffixes on
  /// collision) — the user is never asked for a name or
  /// username and lands straight in chats.
  ///
  /// Google sign-in enables Google backup (google-wrap) BY
  /// DEFAULT and auto-backs-up right after login, so deleting /
  /// reinstalling the app and signing in with Google restores
  /// the identity. The trade-off copy
  /// ([GoogleAuthConfig.backupTradeoffEn]) is shown before the
  /// tap; it can be turned off in Account settings. A backup
  /// this device cannot open is never overwritten to do this.
  Future<String> signInWithGoogle({String? username}) async {
    var wanted = username == null ? null : Usernames.normalize(username);
    // Confirming a username reuses the pending picker result;
    // a fresh tap (no username) always shows the picker.
    final google = (wanted != null && _pendingGoogle != null)
        ? _pendingGoogle!
        : await googleGateway.signIn();
    _pendingGoogle = google;
    // Google asks for NOTHING else (21 Dec): a first sign-in
    // auto-claims the server-suggested unique username (or a
    // locally generated one on an old server), retrying the
    // next suggestion if one was just taken. No name/username
    // prompt ever reaches the UI; both stay editable in
    // Settings afterwards.
    final tried = <String>{};
    late AuthResult result;
    while (true) {
      try {
        result = await api.googleLogin(
          google.idToken,
          username: wanted,
          deviceId: identity.deviceId,
          deviceLabel: 'This phone',
          pubkey: identity.publicKeyHex,
        );
      } on ApiException catch (e) {
        if (e.code != 'username_taken' && e.code != 'bad_username') {
          rethrow;
        }
        if (wanted != null) tried.add(wanted);
        final needed = await _googleUsernameNeeded(
          google,
          serverSuggestions: e.suggestions,
        );
        wanted = needed.suggestions.firstWhere(
          (u) => !tried.contains(u),
          orElse: () => '',
        );
        if (wanted.isEmpty) rethrow;
        continue;
      }
      if (!result.needsUsername) break;
      final needed = await _googleUsernameNeeded(
        google,
        serverSuggestions: [
          if (result.suggestedUsername != null &&
              result.suggestedUsername!.isNotEmpty)
            result.suggestedUsername!,
          ...result.usernameSuggestions,
        ],
      );
      wanted = needed.suggestions.firstWhere(
        (u) => !tried.contains(u),
        orElse: () => needed.suggestedUsername,
      );
      tried.add(wanted);
    }
    _pendingGoogle = null;
    final outcome = await _applyAuthResult(
      result,
      googleSecret: result.googleSecret,
    );
    if (result.username.isNotEmpty) {
      await _adoptAccountUsername(result.username);
    }
    // Auto display name from Google (never asked); a restored
    // or user-chosen name always wins. Editable in Settings.
    final googleName = google.displayName?.trim() ?? '';
    if (googleName.isNotEmpty &&
        (profile.displayName.trim().isEmpty || profile.displayName == 'You')) {
      try {
        await setDisplayName(googleName);
      } catch (_) {}
    }
    await ensureProfileCode();
    await markIdentitySetupDone();
    // Default-on Google backup + immediate auto-backup. Failure
    // never fails the sign-in; it is reported honestly instead.
    String? backupNote;
    try {
      final on = await _ensureGoogleWrapAndBackup();
      backupNote = on
          ? 'Google backup is on — reinstalling and signing in '
                'with Google restores your identity.'
          : _recoveryBlocked
          ? 'Google backup could not be turned on because your '
                'saved backup could not be opened here. Sign in '
                'with your password or recovery code once to '
                'turn it on.'
          : 'Google backup could not be turned on yet. You can '
                'turn it on in Account settings.';
    } catch (_) {
      backupNote =
          'Google backup could not be turned on yet. You can '
          'turn it on in Account settings.';
    }
    return '$outcome $backupNote';
  }

  Future<GoogleUsernameNeeded> _googleUsernameNeeded(
    GoogleIdentity google, {
    List<String> serverSuggestions = const [],
  }) async {
    // Server suggestions are DB-checked; keep the valid,
    // [a-z0-9_] ones in order. Fall back to local generation +
    // availability probing when the server sent none (old
    // server / offline availability).
    final fromServer = <String>[];
    for (final raw in serverSuggestions) {
      final u = Usernames.normalize(raw);
      if (RegExp(r'^[a-z0-9_]{3,20}$').hasMatch(u) &&
          Usernames.validate(u) == null &&
          !fromServer.contains(u)) {
        fromServer.add(u);
      }
    }
    if (fromServer.isNotEmpty) {
      return GoogleUsernameNeeded(
        suggestedUsername: fromServer.first,
        suggestions: fromServer.take(5).toList(),
        displayName: google.displayName,
        email: google.email,
      );
    }
    final suggestions = await GoogleUsernameGenerator.uniqueSuggestions(
      displayName: google.displayName,
      email: google.email,
      isAvailable: (candidate) async {
        final r = await api.checkAvailability(username: candidate);
        return r.usernameAvailable;
      },
    );
    final list = suggestions.isEmpty
        ? GoogleUsernameGenerator.candidates(
            displayName: google.displayName,
            email: google.email,
            count: 4,
          )
        : suggestions;
    return GoogleUsernameNeeded(
      suggestedUsername: list.first,
      suggestions: list,
      displayName: google.displayName,
      email: google.email,
    );
  }

  /// Turn the google wrap on (if not already) and upload a fresh
  /// encrypted backup now. Works for Google-only accounts (no
  /// password: envelope carries google/recovery wraps and
  /// preserves any existing password wrap). Returns false when
  /// it cannot be done safely (recovery-blocked / no session);
  /// throws only on server/network failure, with the two-phase
  /// enable rolled back so the server pepper never stays
  /// pending without a bundle carrying the wrap.
  Future<bool> _ensureGoogleWrapAndBackup() async {
    if (_recoveryBlocked ||
        accountUsername == null ||
        _bundleAccount != accountUsername) {
      return false;
    }
    if (googleWrapEnabled && _googleWrap != null && _bundleKey != null) {
      await _backupNow(explicit: true);
      return true;
    }
    final secret = await api.enableGoogleWrap();
    if (secret.isEmpty) return false;
    final bundle = await _buildBundle();
    final enc = await RecoveryCrypto.encryptEnvelope(
      jsonEncode(bundle),
      password: _accountPassword,
      existingKey: _bundleKey,
      existingPasswordWrap: _passwordWrap,
      existingRecoveryWrap: _recoveryWrap,
      googleSecret: secret,
    );
    final prevKey = _bundleKey;
    final prevPasswordWrap = _passwordWrap;
    final prevRecoveryWrap = _recoveryWrap;
    final prevGoogleWrap = _googleWrap;
    _bundleKey = enc.bundleKey;
    _passwordWrap = enc.passwordWrap;
    _recoveryWrap = enc.recoveryWrap;
    _googleWrap = enc.googleWrap;
    try {
      // Two-phase: server pepper stays pending until this
      // bundle (carrying the google wrap) lands.
      await api.uploadBundleV2(enc.envelope);
    } catch (_) {
      _bundleKey = prevKey;
      _passwordWrap = prevPasswordWrap;
      _recoveryWrap = prevRecoveryWrap;
      _googleWrap = prevGoogleWrap;
      try {
        await api.disableGoogleWrap();
      } catch (_) {}
      rethrow;
    }
    googleWrapEnabled = true;
    lastBackupAt = '${DateTime.now().millisecondsSinceEpoch}';
    await db.setSetting('last_backup_at', lastBackupAt);
    _startBackupSyncLoop();
    notifyListeners();
    return true;
  }

  /// Rotate the stored refresh token on boot. Identity is NOT
  /// touched here — this only restores the account session.
  Future<bool> restoreSession() async {
    final refresh = await sessionStore.refreshToken();
    if (refresh == null || refresh.isEmpty) return false;
    try {
      final result = await api.refreshSession(refresh);
      await _applyAuthResult(result, sessionOnly: true);
      return true;
    } on ApiException catch (e) {
      if (e.statusCode == 401) {
        // Session is dead: clear account state too, not just
        // the stored token.
        await _clearLocalAccount();
      } else if (e.statusCode == 404) {
        await sessionStore.clear();
      }
      return false;
    }
  }

  /// Turn Google backup on from Account settings. Google
  /// sign-in already enables it by default; this covers
  /// password-created accounts. Requires the bundle key in
  /// memory (sign in on this phone first). See docs/AUTH.md for
  /// the trade-off copy the UI shows before calling this.
  Future<void> enableGoogleRecovery() async {
    if (_recoveryBlocked) {
      throw StateError('Open your saved backup first (recovery code).');
    }
    if (_bundleKey == null || _bundleAccount != accountUsername) {
      throw StateError(
        'Sign in on this phone first, then turn on Google '
        'backup.',
      );
    }
    final bool on;
    try {
      on = await _ensureGoogleWrapAndBackup();
    } catch (_) {
      throw StateError('Google backup could not be finished. It stays off.');
    }
    if (!on) {
      throw StateError('Google backup could not be enabled.');
    }
  }

  Future<void> disableGoogleRecovery() async {
    if (_bundleKey == null || _bundleAccount != accountUsername) {
      throw StateError('Sign in on this phone first.');
    }
    if (_passwordWrap == null && _recoveryWrap == null) {
      // Google-only backup: removing the google wrap would make
      // the backup unopenable forever. Refuse, with the way out.
      throw StateError(
        'Set a password and save a recovery code first — '
        'Google backup is currently the only way to open your '
        'backup, so turning it off would lock it forever.',
      );
    }
    await api.disableGoogleWrap();
    final prevGoogleWrap = _googleWrap;
    _googleWrap = null;
    try {
      final envelope = await _encryptBundle(_accountPassword);
      try {
        await api.uploadBundleV2(envelope);
      } on ApiException catch (e) {
        if (e.statusCode != 404 && e.statusCode != 405) rethrow;
        await api.uploadBundle(envelope);
      }
    } catch (_) {
      _googleWrap = prevGoogleWrap;
      rethrow;
    }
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
      final processed = await ProfilePhotoProcessor.processAsync(
        bytes,
        size: 512,
      );
      if (processed == null) {
        throw StateError('That file is not a photo we can read.');
      }
      await setProfilePhoto(processed.dataUrl, checkRate: false);
      limiter.record();
      await db.setSetting('photo_change_history', limiter.encode());
      // DP audience: the server copy is directory-visible, so
      // only an Everyone audience uploads it. Contacts/Nobody
      // DPs travel only inside encrypted rooms (publishProfile
      // enforces the same audience per room).
      if (accountUsername != null &&
          p6.profilePhoto == PrivacyAudience.everyone) {
        try {
          await api.uploadProfilePhoto(processed.dataUrl);
        } on ApiException catch (e) {
          if (e.statusCode == 429) rethrow;
          // Offline/old server: local DP stands, syncs later.
        }
      }
    } catch (_) {
      await setProfilePhoto(previous, checkRate: false);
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
