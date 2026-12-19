enum ChatKind { group, dm, saved }

enum MessageStatus { pending, sending, sent, failed }

class Chat {
  const Chat({
    required this.id,
    required this.kind,
    required this.title,
    this.username,
    this.code,
    this.peerPubkey,
    this.lastMessage = '',
    this.lastAt = 0,
    this.unread = 0,
    this.muted = false,
    this.description,
    this.logo,
    this.createdBy,
    this.createdAt = 0,
    this.disappearMs = 0,
    this.favorite = false,
    this.mediaVisibility = 'default',
    this.left = false,
    this.joinState = 'joined',
  });

  final String id;
  final ChatKind kind;
  final String title;
  final String? username;
  final String? code;
  final String? peerPubkey;
  final String lastMessage;
  final int lastAt;
  final int unread;
  final bool muted;

  /// Group-info fields (DB v4). [logo] is a data URL (<=200k chars,
  /// PWA shape) or null; [description] is the plain text of the
  /// meta description object; [joinState] is joined|waiting|declined
  /// for approveJoin groups; [left] hides the chat after leaving
  /// until it is deleted locally or rejoined.
  final String? description;
  final String? logo;
  final String? createdBy;
  final int createdAt;
  final int disappearMs;
  final bool favorite;
  final String mediaVisibility; // default|show|hide (this device)
  final bool left;
  final String joinState;

  Map<String, Object?> toMap() => {
    'id': id,
    'kind': kind.name,
    'title': title,
    'username': username,
    'code': code,
    'peer_pubkey': peerPubkey,
    'last_message': lastMessage,
    'last_at': lastAt,
    'unread': unread,
    'muted': muted ? 1 : 0,
    'description': description,
    'logo': logo,
    'created_by': createdBy,
    'created_at': createdAt,
    'disappear_ms': disappearMs,
    'favorite': favorite ? 1 : 0,
    'media_visibility': mediaVisibility,
    'left_group': left ? 1 : 0,
    'join_state': joinState,
  };

  factory Chat.fromMap(Map<String, Object?> m) => Chat(
    id: m['id']! as String,
    kind: ChatKind.values.byName(m['kind']! as String),
    title: m['title']! as String,
    username: m['username'] as String?,
    code: m['code'] as String?,
    peerPubkey: m['peer_pubkey'] as String?,
    lastMessage: (m['last_message'] as String?) ?? '',
    lastAt: (m['last_at'] as int?) ?? 0,
    unread: (m['unread'] as int?) ?? 0,
    muted: ((m['muted'] as int?) ?? 0) == 1,
    description: m['description'] as String?,
    logo: m['logo'] as String?,
    createdBy: m['created_by'] as String?,
    createdAt: (m['created_at'] as int?) ?? 0,
    disappearMs: (m['disappear_ms'] as int?) ?? 0,
    favorite: ((m['favorite'] as int?) ?? 0) == 1,
    mediaVisibility: (m['media_visibility'] as String?) ?? 'default',
    left: ((m['left_group'] as int?) ?? 0) == 1,
    joinState: (m['join_state'] as String?) ?? 'joined',
  );

  Chat copyWith({
    String? title,
    String? lastMessage,
    int? lastAt,
    int? unread,
    bool? muted,
    String? description,
    String? logo,
    bool clearLogo = false,
    bool clearDescription = false,
    String? createdBy,
    int? createdAt,
    int? disappearMs,
    bool? favorite,
    String? mediaVisibility,
    bool? left,
    String? joinState,
  }) => Chat(
    id: id,
    kind: kind,
    title: title ?? this.title,
    username: username,
    code: code,
    peerPubkey: peerPubkey,
    lastMessage: lastMessage ?? this.lastMessage,
    lastAt: lastAt ?? this.lastAt,
    unread: unread ?? this.unread,
    muted: muted ?? this.muted,
    description: clearDescription ? null : (description ?? this.description),
    logo: clearLogo ? null : (logo ?? this.logo),
    createdBy: createdBy ?? this.createdBy,
    createdAt: createdAt ?? this.createdAt,
    disappearMs: disappearMs ?? this.disappearMs,
    favorite: favorite ?? this.favorite,
    mediaVisibility: mediaVisibility ?? this.mediaVisibility,
    left: left ?? this.left,
    joinState: joinState ?? this.joinState,
  );
}

class Message {
  const Message({
    required this.id,
    required this.chatId,
    required this.sender,
    required this.body,
    required this.createdAt,
    this.mine = true,
    this.status = MessageStatus.pending,
    this.locked = false,
    this.senderPubkey,
    this.senderId,
    this.deleted = false,
    this.deletedBy,
    this.mediaPath,
    this.mediaName,
    this.mediaType,
    this.mediaSize = 0,
    this.mediaUrl,
    this.mediaData,
    this.envelopeSkm,
    this.envelopeDist,
    this.expiresAt,
  });

  final String id; // client UUID = idempotency key
  final String chatId;
  final String sender;
  final String body;
  final int createdAt;
  final bool mine;
  final MessageStatus status;

  /// True for an inbound v2 (Signal) envelope not yet decrypted
  /// (sender key missing) — filed as a placeholder, never dropped.
  /// [envelopeSkm]/[envelopeDist] keep the ciphertext so it can be
  /// retried when the key arrives; cleared on unlock.
  final bool locked;
  final String? envelopeSkm;
  final String? envelopeDist;
  final String? senderPubkey;

  /// Sender device id (PWA fromId) — author identity for
  /// delete-for-everyone; null for legacy rows.
  final String? senderId;

  /// Disappearing-messages expiry (ms epoch), set by the sender
  /// when the chat timer was on at send time (PWA expiresAt).
  /// Null = never expires. Swept locally; never retroactive.
  final int? expiresAt;

  /// Deleted-for-everyone tombstone: body/media are scrubbed.
  final bool deleted;
  final String? deletedBy;

  /// On-device media (WhatsApp-style): [mediaPath] is the file on
  /// THIS phone; [mediaUrl]/[mediaData] are only the delivery copy
  /// until downloaded, then cleared. Server never archives media.
  final String? mediaPath;
  final String? mediaName;
  final String? mediaType;
  final int mediaSize;
  final String? mediaUrl;
  final String? mediaData;

  bool get hasMedia => mediaName != null;
  bool get mediaOnDevice => mediaPath != null;
  bool get isImage =>
      (mediaType?.startsWith('image/') ?? false) ||
      RegExp(
        r'\.(png|jpe?g|gif|webp|bmp)$',
        caseSensitive: false,
      ).hasMatch(mediaName ?? '');

  Map<String, Object?> toMap() => {
    'id': id,
    'chat_id': chatId,
    'sender': sender,
    'body': body,
    'created_at': createdAt,
    'mine': mine ? 1 : 0,
    'status': status.name,
    'locked': locked ? 1 : 0,
    'sender_pubkey': senderPubkey,
    'sender_id': senderId,
    'deleted': deleted ? 1 : 0,
    'deleted_by': deletedBy,
    'media_path': mediaPath,
    'media_name': mediaName,
    'media_type': mediaType,
    'media_size': mediaSize,
    'media_url': mediaUrl,
    'media_data': mediaData,
    'envelope_skm': envelopeSkm,
    'envelope_dist': envelopeDist,
    'expires_at': expiresAt,
  };

  factory Message.fromMap(Map<String, Object?> m) => Message(
    id: m['id']! as String,
    chatId: m['chat_id']! as String,
    sender: m['sender']! as String,
    body: m['body']! as String,
    createdAt: m['created_at']! as int,
    mine: ((m['mine'] as int?) ?? 1) == 1,
    status: MessageStatus.values.byName((m['status'] as String?) ?? 'pending'),
    locked: ((m['locked'] as int?) ?? 0) == 1,
    senderPubkey: m['sender_pubkey'] as String?,
    senderId: m['sender_id'] as String?,
    deleted: ((m['deleted'] as int?) ?? 0) == 1,
    deletedBy: m['deleted_by'] as String?,
    mediaPath: m['media_path'] as String?,
    mediaName: m['media_name'] as String?,
    mediaType: m['media_type'] as String?,
    mediaSize: (m['media_size'] as int?) ?? 0,
    mediaUrl: m['media_url'] as String?,
    mediaData: m['media_data'] as String?,
    envelopeSkm: m['envelope_skm'] as String?,
    envelopeDist: m['envelope_dist'] as String?,
    expiresAt: m['expires_at'] as int?,
  );

  Message copyWith({
    String? mediaPath,
    String? mediaUrl,
    String? mediaData,
    bool clearDelivery = false,
  }) => Message(
    id: id,
    chatId: chatId,
    sender: sender,
    body: body,
    createdAt: createdAt,
    mine: mine,
    status: status,
    locked: locked,
    senderPubkey: senderPubkey,
    senderId: senderId,
    deleted: deleted,
    deletedBy: deletedBy,
    mediaPath: mediaPath ?? this.mediaPath,
    mediaName: mediaName,
    mediaType: mediaType,
    mediaSize: mediaSize,
    mediaUrl: clearDelivery ? null : (mediaUrl ?? this.mediaUrl),
    mediaData: clearDelivery ? null : (mediaData ?? this.mediaData),
    envelopeSkm: envelopeSkm,
    envelopeDist: envelopeDist,
    expiresAt: expiresAt,
  );
}

class Person {
  const Person({
    required this.pubkey,
    this.name,
    this.username,
    this.code,
    this.country = '',
  });

  final String pubkey;
  final String? name;
  final String? username;
  final String? code;
  final String country;

  String get displayName =>
      (name != null && name!.isNotEmpty) ? name! : (username ?? 'X Group user');

  factory Person.fromJson(Map<String, dynamic> j) => Person(
    pubkey: (j['pubkey'] as String?) ?? '',
    name: j['name'] as String?,
    username: j['username'] as String?,
    code: j['code'] as String?,
    country: (j['country'] as String?) ?? '',
  );
}

class Profile {
  const Profile({required this.displayName, this.username, this.code});
  final String displayName;
  final String? username;
  final String? code;
}
