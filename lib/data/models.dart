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
  );

  Chat copyWith({
    String? title,
    String? lastMessage,
    int? lastAt,
    int? unread,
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
    muted: muted,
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
    this.mediaPath,
    this.mediaName,
    this.mediaType,
    this.mediaSize = 0,
    this.mediaUrl,
    this.mediaData,
    this.envelopeSkm,
    this.envelopeDist,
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
    'media_path': mediaPath,
    'media_name': mediaName,
    'media_type': mediaType,
    'media_size': mediaSize,
    'media_url': mediaUrl,
    'media_data': mediaData,
    'envelope_skm': envelopeSkm,
    'envelope_dist': envelopeDist,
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
    mediaPath: m['media_path'] as String?,
    mediaName: m['media_name'] as String?,
    mediaType: m['media_type'] as String?,
    mediaSize: (m['media_size'] as int?) ?? 0,
    mediaUrl: m['media_url'] as String?,
    mediaData: m['media_data'] as String?,
    envelopeSkm: m['envelope_skm'] as String?,
    envelopeDist: m['envelope_dist'] as String?,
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
    mediaPath: mediaPath ?? this.mediaPath,
    mediaName: mediaName,
    mediaType: mediaType,
    mediaSize: mediaSize,
    mediaUrl: clearDelivery ? null : (mediaUrl ?? this.mediaUrl),
    mediaData: clearDelivery ? null : (mediaData ?? this.mediaData),
    envelopeSkm: envelopeSkm,
    envelopeDist: envelopeDist,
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
