/// Phase 6 client contract models (docs/PHASE6.md).
///
/// Pure Dart, no I/O: these mirror the staged server module
/// (server/phase6/phase6.php) so native + web clients build
/// against one shape. No UI is wired yet — screens land only
/// with the server deploy, never as dead buttons.
library;

/// Strict channel cap: owner + admins + followers, exactly
/// like the 5,000-member group cap. Existing followers are
/// never locked out; joining a full channel is refused.
const phase6ChannelCap = 5000;
const phase6ChannelAdminsMax = 50;
const phase6CatalogMax = 100;

enum ChannelRole { owner, admin, follower }

enum PrivacyAudience { everyone, contacts, nobody }

/// Server privacy fields (privacy_settings.field).
const phase6PrivacyFields = [
  'last_seen',
  'online',
  'profile_photo',
  'bio',
  'status',
  'groups_add',
  'read_receipts',
  'channel_follows',
];

class ChannelSummary {
  const ChannelSummary({
    required this.handle,
    required this.name,
    this.description = '',
    this.visibility = 'public',
    required this.memberCount,
    this.myRole,
  });

  final String handle;
  final String name;
  final String description;
  final String visibility; // public | private
  final int memberCount;
  final ChannelRole? myRole;

  bool get isFull => memberCount >= phase6ChannelCap;
  bool get canPost => myRole == ChannelRole.owner || myRole == ChannelRole.admin;

  factory ChannelSummary.fromJson(Map<String, dynamic> j) => ChannelSummary(
    handle: j['handle'] as String? ?? '',
    name: j['name'] as String? ?? '',
    description: j['description'] as String? ?? '',
    visibility: j['visibility'] as String? ?? 'public',
    memberCount: (j['memberCount'] as num?)?.toInt() ?? 0,
    myRole: switch (j['myRole']) {
      'owner' => ChannelRole.owner,
      'admin' => ChannelRole.admin,
      'follower' => ChannelRole.follower,
      _ => null,
    },
  );
}

/// Channel handle rules — mirror xg_p6_handle_reason server-side.
/// Returns null when valid, else a reason code.
String? channelHandleReason(String raw) {
  final h = raw.trim().replaceFirst(RegExp(r'^@'), '').toLowerCase();
  if (h.isEmpty) return 'empty';
  if (h.length < 3) return 'too_short';
  if (h.length > 30) return 'too_long';
  if (!RegExp(r'^[a-z0-9._]+$').hasMatch(h)) return 'bad_chars';
  if (h.startsWith('.') || h.endsWith('.') || h.contains('..')) {
    return 'dot_edge';
  }
  const reserved = {
    'admin', 'xgroup', 'support', 'official', 'system', 'help',
    'staff', 'security', 'everyone', 'all', 'channel', 'channels',
    'explore', 'settings', 'profile', 'home', 'api', 'whatsapp',
    'telegram', 'meta', 'google', 'apple',
  };
  if (reserved.contains(h)) return 'reserved';
  return null;
}

class CatalogItem {
  const CatalogItem({
    required this.itemId,
    required this.name,
    this.description = '',
    this.priceLabel = '',
    this.imageRef = '',
  });

  final int itemId;
  final String name;
  final String description;

  /// Display label only ("Rs 499"). X Group has no payments,
  /// checkout, cart or orders — the server rejects
  /// payment-shaped fields outright.
  final String priceLabel;
  final String imageRef;

  factory CatalogItem.fromJson(Map<String, dynamic> j) => CatalogItem(
    itemId: (j['itemId'] as num?)?.toInt() ?? 0,
    name: j['name'] as String? ?? '',
    description: j['description'] as String? ?? '',
    priceLabel: j['priceLabel'] as String? ?? '',
    imageRef: j['imageRef'] as String? ?? '',
  );
}

class BusinessProfile {
  const BusinessProfile({
    required this.username,
    this.category = '',
    this.description = '',
    this.address = '',
    this.website = '',
    this.email = '',
    this.hours,
    this.greeting = '',
    this.awayMessage = '',
    this.catalog = const [],
  });

  final String username;
  final String category;
  final String description;
  final String address;
  final String website;
  final String email;

  /// {mon: [[open, close], ...], ...} "HH:MM", close may be
  /// "24:00"; overnight ranges are split across days.
  final Map<String, List<List<String>>>? hours;
  final String greeting;
  final String awayMessage;
  final List<CatalogItem> catalog;

  factory BusinessProfile.fromJson(Map<String, dynamic> j) {
    Map<String, List<List<String>>>? hours;
    final raw = j['hours'];
    if (raw is Map) {
      hours = {
        for (final e in raw.entries)
          e.key.toString(): [
            for (final r in (e.value as List? ?? const []))
              [for (final t in (r as List)) t.toString()],
          ],
      };
    }
    return BusinessProfile(
      username: j['username'] as String? ?? '',
      category: j['category'] as String? ?? '',
      description: j['description'] as String? ?? '',
      address: j['address'] as String? ?? '',
      website: j['website'] as String? ?? '',
      email: j['email'] as String? ?? '',
      hours: hours,
      greeting: j['greeting'] as String? ?? '',
      awayMessage: j['awayMessage'] as String? ?? '',
      catalog: [
        for (final i in (j['catalog'] as List? ?? const []))
          CatalogItem.fromJson((i as Map).cast<String, dynamic>()),
      ],
    );
  }

  /// Open-now check in local time. Returns null when hours are
  /// unset (unknown, not "closed").
  bool? isOpenAt(DateTime local) {
    final h = hours;
    if (h == null) return null;
    const days = ['mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun'];
    final ranges = h[days[local.weekday - 1]] ?? const [];
    final now = local.hour * 60 + local.minute;
    int mins(String t) {
      final p = t.split(':');
      return int.parse(p[0]) * 60 + int.parse(p[1]);
    }

    return ranges.any((r) => now >= mins(r[0]) && now < mins(r[1]));
  }
}

class PrivacySetting {
  const PrivacySetting({
    this.audience = PrivacyAudience.everyone,
    this.allow = const [],
    this.deny = const [],
  });

  final PrivacyAudience audience;
  final List<String> allow;
  final List<String> deny;

  factory PrivacySetting.fromJson(Map<String, dynamic> j) => PrivacySetting(
    audience: switch (j['audience']) {
      'contacts' => PrivacyAudience.contacts,
      'nobody' => PrivacyAudience.nobody,
      _ => PrivacyAudience.everyone,
    },
    allow: [for (final u in (j['allow'] as List? ?? const [])) u.toString()],
    deny: [for (final u in (j['deny'] as List? ?? const [])) u.toString()],
  );

  Map<String, dynamic> toJson(String field) => {
    'field': field,
    'audience': audience.name,
    'allow': allow,
    'deny': deny,
  };
}
