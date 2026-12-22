import 'dart:convert';

/// Privacy/Status domain models (worker6). Kept out of models.dart
/// so parallel UI/feature branches merge with minimal conflict.

/// What this device is willing to reveal right now. One value is
/// computed in AppState from the user's toggles and handed to
/// SyncEngine; every outbound awareness leg checks it, so ghost
/// mode cannot leak through one forgotten call site.
class PrivacyGate {
  const PrivacyGate({
    this.hidePresence = false,
    this.hideTyping = false,
    this.sendReadReceipts = true,
    this.sendDeliveredReceipts = true,
  });

  /// No presence/online publish (hide-online or ghost mode).
  final bool hidePresence;

  /// No typing publish (ghost mode).
  final bool hideTyping;

  /// Read receipts off (toggle off or ghost mode). Delivered
  /// receipts still flow, matching WhatsApp behaviour.
  final bool sendReadReceipts;
  final bool sendDeliveredReceipts;

  static const open = PrivacyGate();
  static const ghost = PrivacyGate(
    hidePresence: true,
    hideTyping: true,
    sendReadReceipts: false,
  );
}

class BlockedPerson {
  const BlockedPerson({
    required this.pubkey,
    this.deviceId,
    this.name = '',
    this.username,
    required this.blockedAt,
  });
  final String pubkey; // '' when only a device id is known
  final String? deviceId;
  final String name;
  final String? username;
  final int blockedAt;

  String get key => pubkey.isNotEmpty ? pubkey : 'dev:${deviceId ?? ''}';

  Map<String, Object?> toMap() => {
    'block_key': key,
    'pubkey': pubkey,
    'device_id': deviceId,
    'name': name,
    'username': username,
    'blocked_at': blockedAt,
  };

  factory BlockedPerson.fromMap(Map<String, Object?> m) => BlockedPerson(
    pubkey: (m['pubkey'] as String?) ?? '',
    deviceId: m['device_id'] as String?,
    name: (m['name'] as String?) ?? '',
    username: m['username'] as String?,
    blockedAt: (m['blocked_at'] as int?) ?? 0,
  );
}

/// A report filed on this device. There is no central moderation
/// server: the record stays here (audit + evidence the user can
/// share), blocking is enforced locally at once, and a group
/// report is also sent E2EE to the group so its admins see it.
class ReportRecord {
  const ReportRecord({
    required this.id,
    required this.chatId,
    this.targetPubkey,
    this.targetName = '',
    this.messageId,
    this.snippet = '',
    required this.reason,
    this.details = '',
    required this.createdAt,
    this.incoming = false,
  });
  final String id;
  final String chatId;
  final String? targetPubkey;
  final String targetName;
  final String? messageId;
  final String snippet;
  final String reason;
  final String details;
  final int createdAt;

  /// True when another member reported into a group I admin.
  final bool incoming;

  static const reasons = [
    'Spam',
    'Harassment or bullying',
    'Hate or threats',
    'Scam or fraud',
    'Inappropriate content',
    'Impersonation',
    'Other',
  ];

  Map<String, Object?> toMap() => {
    'id': id,
    'chat_id': chatId,
    'target_pubkey': targetPubkey,
    'target_name': targetName,
    'message_id': messageId,
    'snippet': snippet,
    'reason': reason,
    'details': details,
    'created_at': createdAt,
    'incoming': incoming ? 1 : 0,
  };

  factory ReportRecord.fromMap(Map<String, Object?> m) => ReportRecord(
    id: m['id']! as String,
    chatId: m['chat_id']! as String,
    targetPubkey: m['target_pubkey'] as String?,
    targetName: (m['target_name'] as String?) ?? '',
    messageId: m['message_id'] as String?,
    snippet: (m['snippet'] as String?) ?? '',
    reason: (m['reason'] as String?) ?? 'Other',
    details: (m['details'] as String?) ?? '',
    createdAt: (m['created_at'] as int?) ?? 0,
    incoming: ((m['incoming'] as int?) ?? 0) == 1,
  );

  String get shareText =>
      'X Group report\nChat: $chatId\nAbout: $targetName'
      '${targetPubkey != null ? ' ($targetPubkey)' : ''}\n'
      'Reason: $reason\n'
      '${details.isNotEmpty ? 'Details: $details\n' : ''}'
      '${snippet.isNotEmpty ? 'Message: $snippet\n' : ''}'
      'Filed: ${DateTime.fromMillisecondsSinceEpoch(createdAt)}';
}

/// Who a Status update goes to. Rooms are the delivery vehicle:
/// each selected DM/group room gets the update as a Signal-
/// encrypted side event, so only that room's members can read it.
enum StatusAudienceKind { contacts, groups, custom }

class StatusAudience {
  const StatusAudience({required this.kind, this.roomIds = const []});
  final StatusAudienceKind kind;

  /// Explicit rooms for [StatusAudienceKind.custom]; ignored for
  /// contacts/groups (resolved from the chat list at post time).
  final List<String> roomIds;

  String get label => switch (kind) {
    StatusAudienceKind.contacts => 'My contacts',
    StatusAudienceKind.groups => 'My groups',
    StatusAudienceKind.custom =>
      roomIds.isEmpty ? 'Only share with…' : 'Only ${roomIds.length} chats',
  };

  Map<String, dynamic> toJson() => {'kind': kind.name, 'rooms': roomIds};

  static StatusAudience fromJson(Object? raw) {
    if (raw is Map) {
      final kind = StatusAudienceKind.values
          .where((k) => k.name == raw['kind'])
          .firstOrNull;
      final rooms = raw['rooms'];
      return StatusAudience(
        kind: kind ?? StatusAudienceKind.contacts,
        roomIds: rooms is List
            ? rooms.whereType<String>().take(200).toList()
            : const [],
      );
    }
    return const StatusAudience(kind: StatusAudienceKind.contacts);
  }

  static StatusAudience decode(String? json) {
    if (json == null || json.isEmpty) return fromJson(null);
    try {
      return fromJson(jsonDecode(json));
    } catch (_) {
      return fromJson(null);
    }
  }
}

/// One 24h Status update (text card or photo), mine or received.
class StatusUpdate {
  const StatusUpdate({
    required this.id,
    required this.authorPubkey,
    required this.authorId,
    required this.authorName,
    this.kind = 'text', // text | image | video | audio
    this.body = '',
    this.bgColor = 0xFF075E54,
    this.theme = 0,
    this.mediaPath,
    this.mediaData,
    this.mediaUrl,
    this.mediaKey,
    this.mediaIv,
    this.mediaTag,
    this.mediaHash,
    this.durationMs = 0,
    required this.createdAt,
    required this.expiresAt,
    this.mine = false,
    this.viewedAt,
    this.audience = const StatusAudience(kind: StatusAudienceKind.contacts),
    this.roomId = '',
  });

  final String id;
  final String authorPubkey;
  final String authorId;
  final String authorName;
  final String kind;
  final String body;
  final int bgColor;

  /// Text theme: font/pattern index (see status_screen themes).
  final int theme;

  /// Hosted (video) media: Blossom ciphertext URL + AES-GCM
  /// material, carried only inside the Signal envelope.
  final String? mediaUrl;
  final String? mediaKey;
  final String? mediaIv;
  final String? mediaTag;
  final String? mediaHash;
  final int durationMs;

  /// Photo on this phone (mine: original pick copy; received:
  /// saved from the encrypted payload). [mediaData] is the
  /// delivery data URL, cleared once saved to [mediaPath].
  final String? mediaPath;
  final String? mediaData;
  final int createdAt;
  final int expiresAt;
  final bool mine;
  final int? viewedAt;
  final StatusAudience audience;

  /// Room a received update arrived through (view-receipt +
  /// reply routing); for mine, the first audience room.
  final String roomId;

  bool get isImage => kind == 'image';
  bool get isVideo => kind == 'video';
  bool get isAudio => kind == 'audio';
  bool get viewed => viewedAt != null;
  bool expiredAt(int nowMs) => nowMs >= expiresAt;

  static const lifetimeMs = 24 * 60 * 60 * 1000;

  /// Hard cap for a video status, enforced by the sender BEFORE
  /// the picked file is read into RAM and by receivers on the
  /// hosted download (ciphertext is this + the 16-byte GCM tag):
  /// a hostile/buggy sender must not OOM every viewer with a
  /// multi-hundred-MB "status".
  static const maxVideoBytes = 25 * 1024 * 1024;

  Map<String, Object?> toMap() => {
    'id': id,
    'author_pubkey': authorPubkey,
    'author_id': authorId,
    'author_name': authorName,
    'kind': kind,
    'body': body,
    'bg_color': bgColor,
    'theme': theme,
    'media_path': mediaPath,
    'media_data': mediaData,
    'media_url': mediaUrl,
    'media_key': mediaKey,
    'media_iv': mediaIv,
    'media_tag': mediaTag,
    'media_hash': mediaHash,
    'duration_ms': durationMs,
    'created_at': createdAt,
    'expires_at': expiresAt,
    'mine': mine ? 1 : 0,
    'viewed_at': viewedAt,
    'audience_json': jsonEncode(audience.toJson()),
    'room_id': roomId,
  };

  factory StatusUpdate.fromMap(Map<String, Object?> m) => StatusUpdate(
    id: m['id']! as String,
    authorPubkey: (m['author_pubkey'] as String?) ?? '',
    authorId: (m['author_id'] as String?) ?? '',
    authorName: (m['author_name'] as String?) ?? 'X Group user',
    kind: (m['kind'] as String?) ?? 'text',
    body: (m['body'] as String?) ?? '',
    bgColor: (m['bg_color'] as int?) ?? 0xFF075E54,
    theme: (m['theme'] as int?) ?? 0,
    mediaPath: m['media_path'] as String?,
    mediaData: m['media_data'] as String?,
    mediaUrl: m['media_url'] as String?,
    mediaKey: m['media_key'] as String?,
    mediaIv: m['media_iv'] as String?,
    mediaTag: m['media_tag'] as String?,
    mediaHash: m['media_hash'] as String?,
    durationMs: (m['duration_ms'] as int?) ?? 0,
    createdAt: (m['created_at'] as int?) ?? 0,
    expiresAt: (m['expires_at'] as int?) ?? 0,
    mine: ((m['mine'] as int?) ?? 0) == 1,
    viewedAt: m['viewed_at'] as int?,
    audience: StatusAudience.decode(m['audience_json'] as String?),
    roomId: (m['room_id'] as String?) ?? '',
  );

  StatusUpdate copyWith({
    String? mediaPath,
    bool clearMediaData = false,
    int? viewedAt,
  }) => StatusUpdate(
    id: id,
    authorPubkey: authorPubkey,
    authorId: authorId,
    authorName: authorName,
    kind: kind,
    body: body,
    bgColor: bgColor,
    theme: theme,
    mediaPath: mediaPath ?? this.mediaPath,
    mediaData: clearMediaData ? null : mediaData,
    mediaUrl: clearMediaData ? null : mediaUrl,
    mediaKey: clearMediaData ? null : mediaKey,
    mediaIv: clearMediaData ? null : mediaIv,
    mediaTag: clearMediaData ? null : mediaTag,
    mediaHash: clearMediaData ? null : mediaHash,
    durationMs: durationMs,
    createdAt: createdAt,
    expiresAt: expiresAt,
    mine: mine,
    viewedAt: viewedAt ?? this.viewedAt,
    audience: audience,
    roomId: roomId,
  );
}

class StatusView {
  const StatusView({
    required this.statusId,
    required this.viewerPubkey,
    required this.viewerName,
    required this.viewedAt,
  });
  final String statusId;
  final String viewerPubkey;
  final String viewerName;
  final int viewedAt;
}
