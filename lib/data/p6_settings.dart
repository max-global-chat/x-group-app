import 'dart:convert';

/// Phase-6 settings model: Privacy / Chats / Appearance /
/// Notifications / Storage & data.
///
/// One immutable value, persisted as a single JSON row in the
/// settings table (`p6_settings_v1`) so every isolate (UI,
/// closed-app wake) reads the same truth. Parsing is tolerant:
/// unknown/missing fields fall back to the defaults below, so an
/// older/newer build never crashes on this row.
///
/// Honesty rules baked into the defaults:
/// - Link previews are DISABLED by default and the app never
///   fetches a link to build a preview (that fetch would reveal
///   the reader's IP to the link's site).
/// - Camera effects are off by default; the camera is plain
///   until an effects pipeline actually ships.
/// - Audiences are enforced at publish time (presence/profile/
///   status/group-add), not merely stored. Where a broadcast
///   channel cannot exclude one person (group presence), the
///   restrictive choice wins: nothing is published there.
enum PrivacyAudience {
  everyone,
  contacts,
  contactsExcept,
  nobody;

  String get label => switch (this) {
    PrivacyAudience.everyone => 'Everyone',
    PrivacyAudience.contacts => 'My contacts',
    PrivacyAudience.contactsExcept => 'My contacts except…',
    PrivacyAudience.nobody => 'Nobody',
  };

  static PrivacyAudience parse(Object? raw, PrivacyAudience fallback) =>
      PrivacyAudience.values.where((a) => a.name == raw).firstOrNull ??
      fallback;

  /// May [isContact] (someone you have a 1-to-1 chat with) see
  /// this? Blocked people never can, whatever the audience.
  bool allows({
    required bool isContact,
    bool isExcepted = false,
    bool isBlocked = false,
  }) {
    if (isBlocked) return false;
    return switch (this) {
      PrivacyAudience.everyone => true,
      PrivacyAudience.contacts => isContact,
      PrivacyAudience.contactsExcept => isContact && !isExcepted,
      PrivacyAudience.nobody => false,
    };
  }

  /// May this be published into a room? Presence/profile ride
  /// per-room channels: a DM room reaches one known peer, a
  /// group room reaches every member (including people who are
  /// not your contacts), so contacts-only audiences publish in
  /// DM rooms only. That is the enforceable, honest mapping —
  /// there is no per-member filter on a broadcast channel.
  bool allowsRoom({
    required bool isDm,
    String? peerPubkey,
    Set<String> excepted = const {},
  }) => switch (this) {
    PrivacyAudience.everyone => true,
    PrivacyAudience.contacts => isDm,
    PrivacyAudience.contactsExcept =>
      isDm && (peerPubkey == null || !excepted.contains(peerPubkey)),
    PrivacyAudience.nobody => false,
  };
}

class P6Settings {
  const P6Settings({
    this.lastSeen = PrivacyAudience.everyone,
    this.profilePhoto = PrivacyAudience.everyone,
    this.about = PrivacyAudience.everyone,
    this.groups = PrivacyAudience.everyone,
    this.liveLocation = PrivacyAudience.contacts,
    this.exceptions = const {},
    this.statusSharing = true,
    this.cameraEffects = false,
    this.disableLinkPreviews = true,
    this.mediaVisibilityDefault = 'show',
    this.fontFamily = 'system',
    this.stickerSuggestions = true,
    this.showRecentMedia = true,
    this.keepArchived = true,
    this.backupFrequency = 'off',
    this.accent = 'marigold',
    this.highContrast = false,
    this.animations = 'on',
    this.appIcon = 'default',
    this.vibratePattern = 'default',
    this.ledColor = 'off',
    this.badge = true,
    this.highPriority = true,
    this.reactionNotifications = true,
    this.statusNotifications = false,
    this.messageTone = 'default',
    this.statusTone = 'default',
    this.uploadQuality = 'auto',
    this.autoDownloadMaxMbWifi = 0,
    this.autoDownloadMaxMbMobile = 25,
    this.autoDownloadMaxMbRoaming = 5,
    this.proxyEnabled = false,
    this.proxyHost = '',
    this.proxyPort = 0,
    this.cloudStorageEnabled = false,
    this.subscriptionsEnabled = false,
  });

  // ---- Privacy audiences ----
  final PrivacyAudience lastSeen;
  final PrivacyAudience profilePhoto;
  final PrivacyAudience about;

  /// Who can add me to a group.
  final PrivacyAudience groups;

  /// Who may see location I share from a chat.
  final PrivacyAudience liveLocation;

  /// Per-setting excluded contact pubkeys, keyed by setting id
  /// ('lastSeen' | 'profilePhoto' | 'about' | 'groups' |
  /// 'liveLocation'). Only consulted for contactsExcept.
  final Map<String, List<String>> exceptions;

  /// False = Status audience "Nobody": posting is refused and
  /// own status is not re-published to audience rooms.
  final bool statusSharing;
  final bool cameraEffects;
  final bool disableLinkPreviews;

  // ---- Chats ----
  final String mediaVisibilityDefault; // show | hide
  final String fontFamily; // system | rounded | serif | mono
  final bool stickerSuggestions;
  final bool showRecentMedia;

  /// True: archived chats stay archived on new messages.
  /// False: a new message unarchives the chat.
  final bool keepArchived;

  /// Account-backup auto-sync cadence:
  /// always | daily | weekly | monthly | off. Manual backup and
  /// sign-in restore are never blocked by this.
  final String backupFrequency;

  // ---- Appearance ----
  final String accent; // marigold | green | orange | plum | blue
  final bool highContrast;
  final String animations; // on | reduced | off

  /// Launcher icon background variant. The X Group logo itself
  /// is fixed and identical in every variant (standing rule) —
  /// only the adaptive-icon background colour changes.
  final String appIcon; // default | marigold | plum | dark

  // ---- Notifications ----
  final String vibratePattern; // default | short | long
  final String ledColor; // off | green | orange | blue | white
  final bool badge;
  final bool highPriority;
  final bool reactionNotifications;
  final bool statusNotifications;
  final String messageTone; // default | chime | pop
  final String statusTone; // default | chime | pop

  // ---- Storage & data ----
  final String uploadQuality; // auto | best | dataSaver

  /// Auto-download size caps per network, MB. 0 = no cap.
  /// Larger media waits for a tap (never silently dropped).
  final int autoDownloadMaxMbWifi;
  final int autoDownloadMaxMbMobile;
  final int autoDownloadMaxMbRoaming;

  /// Phase 7: optional HTTP proxy (restricted networks), off
  /// by default; cloud storage preference (encrypted identity
  /// backup only — chats/media stay device-first), off by
  /// default; subscriptions section opt-in, off, no payments.
  final bool proxyEnabled;
  final String proxyHost;
  final int proxyPort;
  final bool cloudStorageEnabled;
  final bool subscriptionsEnabled;

  static const defaults = P6Settings();
  static const storageKey = 'p6_settings_v1';

  Set<String> exceptedFor(String settingId) =>
      (exceptions[settingId] ?? const []).toSet();

  P6Settings copyWith({
    PrivacyAudience? lastSeen,
    PrivacyAudience? profilePhoto,
    PrivacyAudience? about,
    PrivacyAudience? groups,
    PrivacyAudience? liveLocation,
    Map<String, List<String>>? exceptions,
    bool? statusSharing,
    bool? cameraEffects,
    bool? disableLinkPreviews,
    String? mediaVisibilityDefault,
    String? fontFamily,
    bool? stickerSuggestions,
    bool? showRecentMedia,
    bool? keepArchived,
    String? backupFrequency,
    String? accent,
    bool? highContrast,
    String? animations,
    String? appIcon,
    String? vibratePattern,
    String? ledColor,
    bool? badge,
    bool? highPriority,
    bool? reactionNotifications,
    bool? statusNotifications,
    String? messageTone,
    String? statusTone,
    String? uploadQuality,
    int? autoDownloadMaxMbWifi,
    int? autoDownloadMaxMbMobile,
    int? autoDownloadMaxMbRoaming,
    bool? proxyEnabled,
    String? proxyHost,
    int? proxyPort,
    bool? cloudStorageEnabled,
    bool? subscriptionsEnabled,
  }) => P6Settings(
    lastSeen: lastSeen ?? this.lastSeen,
    profilePhoto: profilePhoto ?? this.profilePhoto,
    about: about ?? this.about,
    groups: groups ?? this.groups,
    liveLocation: liveLocation ?? this.liveLocation,
    exceptions: exceptions ?? this.exceptions,
    statusSharing: statusSharing ?? this.statusSharing,
    cameraEffects: cameraEffects ?? this.cameraEffects,
    disableLinkPreviews: disableLinkPreviews ?? this.disableLinkPreviews,
    mediaVisibilityDefault:
        mediaVisibilityDefault ?? this.mediaVisibilityDefault,
    fontFamily: fontFamily ?? this.fontFamily,
    stickerSuggestions: stickerSuggestions ?? this.stickerSuggestions,
    showRecentMedia: showRecentMedia ?? this.showRecentMedia,
    keepArchived: keepArchived ?? this.keepArchived,
    backupFrequency: backupFrequency ?? this.backupFrequency,
    accent: accent ?? this.accent,
    highContrast: highContrast ?? this.highContrast,
    animations: animations ?? this.animations,
    appIcon: appIcon ?? this.appIcon,
    vibratePattern: vibratePattern ?? this.vibratePattern,
    ledColor: ledColor ?? this.ledColor,
    badge: badge ?? this.badge,
    highPriority: highPriority ?? this.highPriority,
    reactionNotifications: reactionNotifications ?? this.reactionNotifications,
    statusNotifications: statusNotifications ?? this.statusNotifications,
    messageTone: messageTone ?? this.messageTone,
    statusTone: statusTone ?? this.statusTone,
    uploadQuality: uploadQuality ?? this.uploadQuality,
    autoDownloadMaxMbWifi: autoDownloadMaxMbWifi ?? this.autoDownloadMaxMbWifi,
    autoDownloadMaxMbMobile:
        autoDownloadMaxMbMobile ?? this.autoDownloadMaxMbMobile,
    autoDownloadMaxMbRoaming:
        autoDownloadMaxMbRoaming ?? this.autoDownloadMaxMbRoaming,
    proxyEnabled: proxyEnabled ?? this.proxyEnabled,
    proxyHost: proxyHost ?? this.proxyHost,
    proxyPort: proxyPort ?? this.proxyPort,
    cloudStorageEnabled: cloudStorageEnabled ?? this.cloudStorageEnabled,
    subscriptionsEnabled: subscriptionsEnabled ?? this.subscriptionsEnabled,
  );

  Map<String, dynamic> toJson() => {
    'v': 1,
    'lastSeen': lastSeen.name,
    'profilePhoto': profilePhoto.name,
    'about': about.name,
    'groups': groups.name,
    'liveLocation': liveLocation.name,
    'exceptions': exceptions,
    'statusSharing': statusSharing,
    'cameraEffects': cameraEffects,
    'disableLinkPreviews': disableLinkPreviews,
    'mediaVisibilityDefault': mediaVisibilityDefault,
    'fontFamily': fontFamily,
    'stickerSuggestions': stickerSuggestions,
    'showRecentMedia': showRecentMedia,
    'keepArchived': keepArchived,
    'backupFrequency': backupFrequency,
    'accent': accent,
    'highContrast': highContrast,
    'animations': animations,
    'appIcon': appIcon,
    'vibratePattern': vibratePattern,
    'ledColor': ledColor,
    'badge': badge,
    'highPriority': highPriority,
    'reactionNotifications': reactionNotifications,
    'statusNotifications': statusNotifications,
    'messageTone': messageTone,
    'statusTone': statusTone,
    'uploadQuality': uploadQuality,
    'autoDownloadMaxMbWifi': autoDownloadMaxMbWifi,
    'autoDownloadMaxMbMobile': autoDownloadMaxMbMobile,
    'autoDownloadMaxMbRoaming': autoDownloadMaxMbRoaming,
    'proxyEnabled': proxyEnabled,
    'proxyHost': proxyHost,
    'proxyPort': proxyPort,
    'cloudStorageEnabled': cloudStorageEnabled,
    'subscriptionsEnabled': subscriptionsEnabled,
  };

  String encode() => jsonEncode(toJson());

  static P6Settings decode(String? raw) {
    if (raw == null || raw.isEmpty) return defaults;
    try {
      final j = jsonDecode(raw);
      if (j is! Map<String, dynamic>) return defaults;
      return P6Settings.fromJson(j);
    } catch (_) {
      return defaults;
    }
  }

  factory P6Settings.fromJson(Map<String, dynamic> j) {
    String pick(String key, Set<String> allowed, String fallback) {
      final v = j[key];
      return v is String && allowed.contains(v) ? v : fallback;
    }

    bool flag(String key, bool fallback) =>
        j[key] is bool ? j[key] as bool : fallback;
    int cap(String key, int fallback) {
      final v = j[key];
      return v is num ? v.toInt().clamp(0, 2048) : fallback;
    }

    final exceptions = <String, List<String>>{};
    final rawEx = j['exceptions'];
    if (rawEx is Map) {
      for (final e in rawEx.entries) {
        if (e.key is String && e.value is List) {
          exceptions[e.key as String] = (e.value as List)
              .whereType<String>()
              .where((s) => s.isNotEmpty && s.length <= 128)
              .take(500)
              .toList();
        }
      }
    }
    return P6Settings(
      lastSeen: PrivacyAudience.parse(j['lastSeen'], defaults.lastSeen),
      profilePhoto: PrivacyAudience.parse(
        j['profilePhoto'],
        defaults.profilePhoto,
      ),
      about: PrivacyAudience.parse(j['about'], defaults.about),
      groups: PrivacyAudience.parse(j['groups'], defaults.groups),
      liveLocation: PrivacyAudience.parse(
        j['liveLocation'],
        defaults.liveLocation,
      ),
      exceptions: exceptions,
      statusSharing: flag('statusSharing', defaults.statusSharing),
      cameraEffects: flag('cameraEffects', defaults.cameraEffects),
      disableLinkPreviews: flag(
        'disableLinkPreviews',
        defaults.disableLinkPreviews,
      ),
      mediaVisibilityDefault: pick('mediaVisibilityDefault', const {
        'show',
        'hide',
      }, defaults.mediaVisibilityDefault),
      fontFamily: pick('fontFamily', const {
        'system',
        'rounded',
        'serif',
        'mono',
      }, defaults.fontFamily),
      stickerSuggestions: flag(
        'stickerSuggestions',
        defaults.stickerSuggestions,
      ),
      showRecentMedia: flag('showRecentMedia', defaults.showRecentMedia),
      keepArchived: flag('keepArchived', defaults.keepArchived),
      backupFrequency: pick('backupFrequency', const {
        'always',
        'daily',
        'weekly',
        'monthly',
        'off',
      }, defaults.backupFrequency),
      accent: pick('accent', const {
        'marigold',
        'green',
        'orange',
        'plum',
        'blue',
      }, defaults.accent),
      highContrast: flag('highContrast', defaults.highContrast),
      animations: pick('animations', const {
        'on',
        'reduced',
        'off',
      }, defaults.animations),
      appIcon: pick('appIcon', const {
        'default',
        'marigold',
        'plum',
        'dark',
      }, defaults.appIcon),
      vibratePattern: pick('vibratePattern', const {
        'default',
        'short',
        'long',
      }, defaults.vibratePattern),
      ledColor: pick('ledColor', const {
        'off',
        'green',
        'orange',
        'blue',
        'white',
      }, defaults.ledColor),
      badge: flag('badge', defaults.badge),
      highPriority: flag('highPriority', defaults.highPriority),
      reactionNotifications: flag(
        'reactionNotifications',
        defaults.reactionNotifications,
      ),
      statusNotifications: flag(
        'statusNotifications',
        defaults.statusNotifications,
      ),
      messageTone: pick('messageTone', const {
        'default',
        'chime',
        'pop',
      }, defaults.messageTone),
      statusTone: pick('statusTone', const {
        'default',
        'chime',
        'pop',
      }, defaults.statusTone),
      uploadQuality: pick('uploadQuality', const {
        'auto',
        'best',
        'dataSaver',
      }, defaults.uploadQuality),
      autoDownloadMaxMbWifi: cap(
        'autoDownloadMaxMbWifi',
        defaults.autoDownloadMaxMbWifi,
      ),
      autoDownloadMaxMbMobile: cap(
        'autoDownloadMaxMbMobile',
        defaults.autoDownloadMaxMbMobile,
      ),
      autoDownloadMaxMbRoaming: cap(
        'autoDownloadMaxMbRoaming',
        defaults.autoDownloadMaxMbRoaming,
      ),
      proxyEnabled: flag('proxyEnabled', false),
      proxyHost:
          j['proxyHost'] is String && (j['proxyHost'] as String).length <= 255
          ? j['proxyHost'] as String
          : '',
      proxyPort: j['proxyPort'] is num
          ? (j['proxyPort'] as num).toInt().clamp(0, 65535)
          : 0,
      // Migration: pre-Phase-7 rows with auto backup on were
      // already using encrypted cloud backup; preserve that.
      cloudStorageEnabled: j['cloudStorageEnabled'] is bool
          ? j['cloudStorageEnabled'] as bool
          : pick('backupFrequency', const {
                  'always',
                  'daily',
                  'weekly',
                  'monthly',
                  'off',
                }, defaults.backupFrequency) !=
                'off',
      subscriptionsEnabled: flag('subscriptionsEnabled', false),
    );
  }

  /// Photo upload target for the chosen quality. `best` still
  /// caps (a 50 MP original helps nobody on a phone screen);
  /// documents/files are always sent as-is.
  ({int maxDimension, int maxBytes}) get uploadPhotoTarget =>
      switch (uploadQuality) {
        'best' => (maxDimension: 2560, maxBytes: 2500000),
        'dataSaver' => (maxDimension: 1024, maxBytes: 300000),
        _ => (maxDimension: 1600, maxBytes: 900000),
      };

  /// Is an auto-download of [bytes] allowed on [network]
  /// ('wifi' | 'mobile' | 'roaming' | anything else = mobile
  /// rule, the conservative default)?
  bool autoDownloadSizeAllowed(int bytes, String network) {
    final capMb = switch (network) {
      'wifi' => autoDownloadMaxMbWifi,
      'roaming' => autoDownloadMaxMbRoaming,
      _ => autoDownloadMaxMbMobile,
    };
    return capMb == 0 || bytes <= capMb * 1024 * 1024;
  }

  /// Backup auto-sync due? [lastBackupMs] null = never backed
  /// up on this phone (due unless frequency is off).
  bool backupDue(int? lastBackupMs, int nowMs) {
    if (backupFrequency == 'off') return false;
    if (backupFrequency == 'always' || lastBackupMs == null) return true;
    final gap = switch (backupFrequency) {
      'daily' => 24 * 3600 * 1000,
      'weekly' => 7 * 24 * 3600 * 1000,
      _ => 30 * 24 * 3600 * 1000,
    };
    return nowMs - lastBackupMs >= gap;
  }
}

/// One privacy-checkup line: what was checked, whether it is in
/// the safer state, and plain copy. The UI renders these; the
/// evaluation is pure so it is unit-testable.
class PrivacyCheckItem {
  const PrivacyCheckItem(this.id, this.title, this.ok, this.detail);
  final String id;
  final String title;
  final bool ok;
  final String detail;
}

List<PrivacyCheckItem> privacyCheckup({
  required P6Settings p6,
  required bool appLockOn,
  required bool twoStepOn,
  required bool readReceiptsOn,
  required bool ghostMode,
  required bool findableInSearch,
  required int defaultDisappearMs,
  required int lockedChats,
}) => [
  PrivacyCheckItem(
    'appLock',
    'App lock',
    appLockOn,
    appLockOn
        ? 'PIN/biometric required to open X Group.'
        : 'Anyone holding your unlocked phone can open X Group.',
  ),
  PrivacyCheckItem(
    'twoStep',
    'Two-step verification',
    twoStepOn,
    twoStepOn
        ? 'A second check guards privacy changes.'
        : 'Add a PIN or authenticator as a second check.',
  ),
  PrivacyCheckItem(
    'lastSeen',
    'Last seen & online',
    p6.lastSeen != PrivacyAudience.everyone || ghostMode,
    'Visible to: ${ghostMode ? 'Nobody (ghost mode)' : p6.lastSeen.label}.',
  ),
  PrivacyCheckItem(
    'profilePhoto',
    'Profile photo',
    p6.profilePhoto != PrivacyAudience.everyone,
    'Visible to: ${p6.profilePhoto.label}.',
  ),
  PrivacyCheckItem(
    'about',
    'About',
    p6.about != PrivacyAudience.everyone,
    'Visible to: ${p6.about.label}.',
  ),
  PrivacyCheckItem(
    'groups',
    'Who can add you to groups',
    p6.groups != PrivacyAudience.everyone,
    'Allowed: ${p6.groups.label}.',
  ),
  PrivacyCheckItem(
    'status',
    'Status audience',
    !p6.statusSharing,
    p6.statusSharing
        ? 'Status goes to the audience you pick when posting.'
        : 'Status sharing is paused (Nobody).',
  ),
  PrivacyCheckItem(
    'receipts',
    'Read receipts',
    !readReceiptsOn || ghostMode,
    readReceiptsOn && !ghostMode
        ? 'Blue ticks are sent (and received).'
        : 'Blue ticks are off, both ways.',
  ),
  PrivacyCheckItem(
    'disappearing',
    'Default disappearing timer',
    defaultDisappearMs > 0,
    defaultDisappearMs > 0
        ? 'New chats disappear automatically.'
        : 'New chats keep messages until deleted.',
  ),
  // Mandatory discoverability: always listed, no opt-out, so
  // this is information, not an unsafe state to fix. The
  // findableInSearch argument is kept for call-site
  // compatibility and ignored.
  const PrivacyCheckItem(
    'findable',
    'People search (always on)',
    true,
    'Everyone on X Group can find you by name, @username or '
        'code. This cannot be turned off.',
  ),
  PrivacyCheckItem(
    'linkPreviews',
    'Link previews',
    p6.disableLinkPreviews,
    p6.disableLinkPreviews
        ? 'Links are never fetched for a preview.'
        : 'Previews stay off in this build either way; no link '
              'is fetched.',
  ),
  PrivacyCheckItem(
    'cameraEffects',
    'Camera effects',
    !p6.cameraEffects,
    p6.cameraEffects
        ? 'Allowed, but no effects ship yet — camera stays plain.'
        : 'Camera is plain; no effects processing.',
  ),
  PrivacyCheckItem(
    'lockedChats',
    'Locked chats',
    lockedChats > 0,
    lockedChats > 0
        ? '$lockedChats chat(s) behind your PIN.'
        : 'Long-press a chat to lock it behind your PIN.',
  ),
];

/// On-device network-usage counters (approximate: message/media
/// payload bytes counted where this phone sends/files them;
/// transport overhead and retries are not counted, and nothing
/// is reported anywhere). Reset is user-only.
class NetworkUsage {
  const NetworkUsage({
    this.sentBytes = 0,
    this.receivedBytes = 0,
    this.sentMediaBytes = 0,
    this.receivedMediaBytes = 0,
    this.sinceMs = 0,
  });
  final int sentBytes;
  final int receivedBytes;
  final int sentMediaBytes;
  final int receivedMediaBytes;
  final int sinceMs;

  static const storageKey = 'network_usage_v1';

  int get totalBytes => sentBytes + receivedBytes;

  NetworkUsage add({
    int sent = 0,
    int received = 0,
    int sentMedia = 0,
    int receivedMedia = 0,
    int? nowMs,
  }) => NetworkUsage(
    sentBytes: sentBytes + sent,
    receivedBytes: receivedBytes + received,
    sentMediaBytes: sentMediaBytes + sentMedia,
    receivedMediaBytes: receivedMediaBytes + receivedMedia,
    sinceMs: sinceMs == 0
        ? (nowMs ?? DateTime.now().millisecondsSinceEpoch)
        : sinceMs,
  );

  Map<String, dynamic> toJson() => {
    'sent': sentBytes,
    'received': receivedBytes,
    'sentMedia': sentMediaBytes,
    'receivedMedia': receivedMediaBytes,
    'since': sinceMs,
  };

  String encode() => jsonEncode(toJson());

  static NetworkUsage decode(String? raw) {
    if (raw == null || raw.isEmpty) return const NetworkUsage();
    try {
      final j = jsonDecode(raw);
      if (j is! Map) return const NetworkUsage();
      int n(String k) => j[k] is num ? (j[k] as num).toInt() : 0;
      return NetworkUsage(
        sentBytes: n('sent'),
        receivedBytes: n('received'),
        sentMediaBytes: n('sentMedia'),
        receivedMediaBytes: n('receivedMedia'),
        sinceMs: n('since'),
      );
    } catch (_) {
      return const NetworkUsage();
    }
  }
}
