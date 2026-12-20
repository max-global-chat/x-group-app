/// Device-first relay policy (phase 3).
///
/// The server is a RELAY ONLY: it holds an encrypted envelope /
/// media chunk just long enough for the recipient's phone to
/// download, decrypt and store it on the device, then the client
/// ACKs and the server copy is purged (see docs/DEVICE-FIRST.md).
/// Nothing here weakens E2EE: the server — and the Super Admin
/// dashboard — can never read message content. Admin/moderation
/// acts on metadata only (accounts, groups, reports, counts).
library;

enum NetworkKind { wifi, mobile, roaming, offline, unknown }

enum MediaKind { photo, audio, video, document }

/// Map platform connectivity names (connectivity_plus style) to a
/// kind, for app_state to wire when/if it observes them. Unknown
/// names stay unknown — never guessed as Wi-Fi.
NetworkKind networkKindFromNames(Iterable<String> names) {
  final set = names.map((n) => n.toLowerCase()).toSet();
  if (set.contains('wifi') || set.contains('ethernet')) {
    return NetworkKind.wifi;
  }
  if (set.contains('mobile') || set.contains('cellular')) {
    return NetworkKind.mobile;
  }
  if (set.contains('none') || set.contains('offline')) {
    return NetworkKind.offline;
  }
  return NetworkKind.unknown;
}

MediaKind mediaKindOf({String? mimeType, String? fileName}) {
  final mime = (mimeType ?? '').toLowerCase();
  if (mime.startsWith('image/')) return MediaKind.photo;
  if (mime.startsWith('audio/')) return MediaKind.audio;
  if (mime.startsWith('video/')) return MediaKind.video;
  final name = (fileName ?? '').toLowerCase();
  if (RegExp(r'\.(png|jpe?g|gif|webp|bmp|heic)$').hasMatch(name)) {
    return MediaKind.photo;
  }
  if (RegExp(r'\.(mp3|m4a|aac|ogg|opus|wav|amr)$').hasMatch(name)) {
    return MediaKind.audio;
  }
  if (RegExp(r'\.(mp4|mov|mkv|webm|3gp)$').hasMatch(name)) {
    return MediaKind.video;
  }
  return MediaKind.document;
}

/// Auto-download + Save-to-Gallery settings.
///
/// Defaults (user decision): auto-download ON for photos and
/// audio on BOTH Wi-Fi and mobile data; Save to Gallery ON
/// (Android MediaStore album "X Group"). OFF for gallery means
/// media stays in private app storage only. Every cell is
/// configurable per network x media type.
class DeviceFirstSettings {
  const DeviceFirstSettings({
    this.saveToGallery = true,
    this.wifi = const {
      MediaKind.photo: true,
      MediaKind.audio: true,
      MediaKind.video: true,
      MediaKind.document: false,
    },
    this.mobile = const {
      MediaKind.photo: true,
      MediaKind.audio: true,
      MediaKind.video: false,
      MediaKind.document: false,
    },
  });

  final bool saveToGallery;
  final Map<MediaKind, bool> wifi;
  final Map<MediaKind, bool> mobile;

  static const defaults = DeviceFirstSettings();

  bool shouldAutoDownload(MediaKind kind, NetworkKind network) {
    // Roaming never auto-downloads (surprise-bill guard); the
    // user can still tap to download. No connectivity plugin is
    // bundled, so unknown is honest: it follows the MOBILE rule
    // (never the Wi-Fi rule) until app_state wires a real kind.
    return switch (network) {
      NetworkKind.wifi => wifi[kind] ?? false,
      NetworkKind.mobile || NetworkKind.unknown => mobile[kind] ?? false,
      NetworkKind.roaming || NetworkKind.offline => false,
    };
  }

  DeviceFirstSettings copyWith({
    bool? saveToGallery,
    NetworkKind? network,
    MediaKind? kind,
    bool? value,
  }) {
    var nextWifi = wifi;
    var nextMobile = mobile;
    if (network != null && kind != null && value != null) {
      if (network == NetworkKind.wifi) {
        nextWifi = {...wifi, kind: value};
      } else {
        nextMobile = {...mobile, kind: value};
      }
    }
    return DeviceFirstSettings(
      saveToGallery: saveToGallery ?? this.saveToGallery,
      wifi: nextWifi,
      mobile: nextMobile,
    );
  }

  Map<String, dynamic> toJson() => {
    'saveToGallery': saveToGallery,
    'wifi': {for (final e in wifi.entries) e.key.name: e.value},
    'mobile': {for (final e in mobile.entries) e.key.name: e.value},
  };

  factory DeviceFirstSettings.fromJson(Map<String, dynamic>? json) {
    if (json == null) return defaults;
    Map<MediaKind, bool> parse(Object? raw, Map<MediaKind, bool> fallback) {
      if (raw is! Map) return fallback;
      return {
        for (final kind in MediaKind.values)
          kind: raw[kind.name] is bool
              ? raw[kind.name] as bool
              : fallback[kind]!,
      };
    }

    return DeviceFirstSettings(
      saveToGallery: json['saveToGallery'] is bool
          ? json['saveToGallery'] as bool
          : true,
      wifi: parse(json['wifi'], defaults.wifi),
      mobile: parse(json['mobile'], defaults.mobile),
    );
  }
}

/// Adaptive image quality for 4G/3G: smaller WebP caps on slower
/// links so a photo still arrives quickly on weak data. Caps are
/// hard byte ceilings — the encoder steps quality/dimensions
/// down until the result fits (never rejects the photo).
class AdaptiveQuality {
  const AdaptiveQuality({
    required this.label,
    required this.maxDimension,
    required this.maxBytes,
    required this.webpQuality,
  });
  final String label;
  final int maxDimension;
  final int maxBytes;
  final int webpQuality;

  static const wifi = AdaptiveQuality(
    label: 'Wi-Fi',
    maxDimension: 1600,
    maxBytes: 900000,
    webpQuality: 82,
  );
  static const fourG = AdaptiveQuality(
    label: '4G',
    maxDimension: 1280,
    maxBytes: 500000,
    webpQuality: 76,
  );
  static const threeG = AdaptiveQuality(
    label: '3G',
    maxDimension: 800,
    maxBytes: 200000,
    webpQuality: 68,
  );
  static const twoG = AdaptiveQuality(
    label: '2G',
    maxDimension: 480,
    maxBytes: 80000,
    webpQuality: 58,
  );

  /// [downlinkMbps] from the platform when known; otherwise the
  /// network kind decides (mobile defaults to the 4G profile).
  static AdaptiveQuality forNetwork(
    NetworkKind network, {
    double? downlinkMbps,
  }) {
    if (downlinkMbps != null) {
      if (downlinkMbps >= 10) return wifi;
      if (downlinkMbps >= 2) return fourG;
      if (downlinkMbps >= 0.4) return threeG;
      return twoG;
    }
    return switch (network) {
      NetworkKind.wifi => wifi,
      NetworkKind.mobile || NetworkKind.unknown => fourG,
      NetworkKind.roaming => threeG,
      NetworkKind.offline => twoG,
    };
  }
}

/// Relay retention. The server copy is purged on ACK; these TTLs
/// are the backstop for devices that never come back. Group TTL
/// is admin-configurable 24–72h; DM 72h; status 24h; media
/// chunks follow their message.
abstract final class RelayTtl {
  static const minGroupHours = 24;
  static const maxGroupHours = 72;
  static const defaultGroupHours = 48;
  static const dmHours = 72;
  static const statusHours = 24;

  static int clampGroupHours(int hours) =>
      hours.clamp(minGroupHours, maxGroupHours);
}

/// ACK payload: "these envelopes are stored on my device, purge
/// your copies". Ids only — never content. Capped + deduped.
Map<String, dynamic> ackPayload({
  required String room,
  required Iterable<String> messageIds,
  required String deviceId,
  String? pubkey,
}) {
  final ids = <String>{};
  for (final id in messageIds) {
    if (id.isNotEmpty && id.length <= 128) ids.add(id);
    if (ids.length >= 200) break;
  }
  return {
    'room': room,
    'messageIds': ids.toList(),
    'deviceId': deviceId,
    'storedOnDevice': true,
    if (pubkey != null && pubkey.isNotEmpty) 'pubkey': pubkey,
  };
}

/// Strict group cap — unchanged, enforced client + server.
const int maxGroupMembers = 5000;

/// Explore categories. Adding one is a list entry + i18n key.
const exploreCategories = <String>[
  'all',
  'community',
  'education',
  'sports',
  'music',
  'tech',
  'business',
  'local',
  'fun',
];

/// Monetization hooks — OFF by default, explore-only, and NO
/// payments are enabled anywhere. Verified/featured/sponsor
/// badges render only when the owner explicitly turns hooks on
/// server-side; until then every flag is ignored by the UI.
class MonetizationHooks {
  const MonetizationHooks({this.enabled = false});
  final bool enabled;
  bool get paymentsEnabled => false; // never, in this phase
  factory MonetizationHooks.fromJson(Map<String, dynamic>? json) =>
      MonetizationHooks(enabled: json?['enabled'] == true);
}

class ExploreGroup {
  const ExploreGroup({
    required this.room,
    required this.name,
    this.description = '',
    this.category = 'community',
    this.memberCount = 0,
    this.isPublic = true,
    this.slug,
    this.logo = '',
    this.verified = false,
    this.featured = false,
    this.sponsored = false,
  });
  final String room;
  final String name;
  final String description;
  final String category;
  final int memberCount;

  /// Private groups are hidden from explore entirely.
  final bool isPublic;
  final String? slug;
  final String logo;
  final bool verified;
  final bool featured;
  final bool sponsored;

  bool get isFull => memberCount >= maxGroupMembers;

  String get inviteUrl => slug != null && slug!.isNotEmpty
      ? 'https://x-group.is-a.dev/join/$slug'
      : 'https://x-group.is-a.dev/#g=$room';

  /// QR payload is exactly the invite link (preview page shows
  /// name/logo/member count, then Join Now).
  String get qrPayload => inviteUrl;

  List<String> badges(MonetizationHooks hooks) {
    if (!hooks.enabled) return const [];
    return [
      if (verified) 'verified',
      if (featured) 'featured',
      if (sponsored) 'sponsored',
    ];
  }

  factory ExploreGroup.fromJson(Map<String, dynamic> json) => ExploreGroup(
    room: (json['room'] as String?) ?? '',
    name: (json['name'] as String?) ?? 'Group',
    description: (json['description'] as String?) ?? '',
    category: (json['category'] as String?) ?? 'community',
    memberCount: (json['memberCount'] as num?)?.toInt() ?? 0,
    isPublic: json['visibility'] != 'private' && json['isPublic'] != false,
    slug: json['slug'] as String?,
    logo: (json['logo'] as String?) ?? '',
    verified: json['verified'] == true,
    featured: json['featured'] == true,
    sponsored: json['sponsored'] == true,
  );
}

/// Invite slug: lowercase words/digits/hyphens, 3–40 chars.
bool isValidInviteSlug(String slug) =>
    RegExp(r'^[a-z0-9](?:[a-z0-9-]{1,38}[a-z0-9])?$').hasMatch(slug);

/// Extensible i18n: one JSON file per locale in assets/i18n/
/// (en.json, hi.json, …). Adding a language = add the file +
/// list it here; missing keys fall back to English, then the key.
abstract final class I18n {
  static const supportedLocales = ['en', 'hi'];
  static String assetFor(String locale) =>
      'assets/i18n/${supportedLocales.contains(locale) ? locale : 'en'}.json';
}

class I18nCatalog {
  const I18nCatalog(this.locale, this.strings, [this.fallback = const {}]);
  final String locale;
  final Map<String, String> strings;
  final Map<String, String> fallback;

  String t(String key, {Map<String, String> vars = const {}}) {
    var text = strings[key] ?? fallback[key] ?? key;
    vars.forEach((k, v) => text = text.replaceAll('{$k}', v));
    return text;
  }

  factory I18nCatalog.fromJson(
    String locale,
    Map<String, dynamic> json, [
    Map<String, dynamic> fallbackJson = const {},
  ]) => I18nCatalog(
    locale,
    json.map((k, v) => MapEntry(k, '$v')),
    fallbackJson.map((k, v) => MapEntry(k, '$v')),
  );
}

/// Super Admin stats (metadata only — never E2EE content).
class OwnerAdminStats {
  const OwnerAdminStats({
    this.dau = 0,
    this.mau = 0,
    this.groups = 0,
    this.publicGroups = 0,
    this.relayMessages = 0,
    this.relayChunks = 0,
    this.diskBytes = 0,
    this.openReports = 0,
    this.monetization = const MonetizationHooks(),
  });
  final int dau;
  final int mau;
  final int groups;
  final int publicGroups;
  final int relayMessages;
  final int relayChunks;
  final int diskBytes;
  final int openReports;
  final MonetizationHooks monetization;

  factory OwnerAdminStats.fromJson(Map<String, dynamic> json) {
    int n(String key) => (json[key] as num?)?.toInt() ?? 0;
    return OwnerAdminStats(
      dau: n('dau'),
      mau: n('mau'),
      groups: n('groups'),
      publicGroups: n('publicGroups'),
      relayMessages: n('relayMessages'),
      relayChunks: n('relayChunks'),
      diskBytes: n('diskBytes'),
      openReports: n('openReports'),
      monetization: MonetizationHooks.fromJson(
        json['monetization'] is Map<String, dynamic>
            ? json['monetization'] as Map<String, dynamic>
            : null,
      ),
    );
  }
}
