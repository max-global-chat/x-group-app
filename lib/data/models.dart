import 'dart:convert';

enum ChatKind { group, dm, saved }

/// Tick ladder (monotonic, never regresses): pending (clock,
/// in durable outbox) -> sending -> sent (one tick, a transport
/// confirmed) -> delivered (double tick, peer device filed it)
/// -> read (double blue tick, peer opened the chat; for voice
/// notes a 'played' receipt also lands here). failed = outbox
/// exhausted its backoff ladder; tap to retry.
enum MessageStatus { pending, sending, sent, delivered, read, failed }

extension MessageStatusRank on MessageStatus {
  int get rank => switch (this) {
    MessageStatus.pending => 0,
    MessageStatus.sending => 1,
    MessageStatus.failed => 1,
    MessageStatus.sent => 2,
    MessageStatus.delivered => 3,
    MessageStatus.read => 4,
  };
  bool get isQueued =>
      this == MessageStatus.pending ||
      this == MessageStatus.sending ||
      this == MessageStatus.failed;
}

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
    this.autoDownload = 'default',
    this.left = false,
    this.joinState = 'joined',
    this.lockedChat = false,
    this.blocked = false,
    this.pinnedAt = 0,
    this.archived = false,
    this.folder,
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
  final String autoDownload; // default|always|never (per-chat override)
  final bool left;
  final String joinState;

  /// Locked-chats folder (this device only): hidden from the
  /// main list + search, generic notifications, PIN/biometric
  /// to open the folder. [blocked] mirrors blocked_people for a
  /// DM peer so send/receive gates are one row read.
  final bool lockedChat;
  final bool blocked;

  /// Local-only organization (DB v8, feature-gaps): pin-to-top
  /// timestamp (0 = unpinned), archive flag, custom folder name.
  /// Never synced — how YOU arrange your list is nobody's business.
  final int pinnedAt;
  final bool archived;
  final String? folder;
  bool get pinnedChat => pinnedAt > 0;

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
    'auto_download': autoDownload,
    'left_group': left ? 1 : 0,
    'join_state': joinState,
    'locked_chat': lockedChat ? 1 : 0,
    'blocked': blocked ? 1 : 0,
    'pinned_at': pinnedAt,
    'archived': archived ? 1 : 0,
    'folder': folder,
  };

  factory Chat.fromMap(Map<String, Object?> m) => Chat(
    id: m['id']! as String,
    kind: ChatKind.values.byName(m['kind']! as String),
    title: m['title']! as String,
    username: m['username'] as String?,
    code: m['code'] as String?,
    peerPubkey: m['peer_pubkey'] as String?,
    // Legacy pending-decrypt previews must never resurface:
    // an undecryptable row reads as still arriving, everywhere.
    lastMessage: switch ((m['last_message'] as String?) ?? '') {
      '🔒 Locked message' || 'Locked message' || 'Receiving message…' => '',
      final v => v,
    },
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
    autoDownload: (m['auto_download'] as String?) ?? 'default',
    left: ((m['left_group'] as int?) ?? 0) == 1,
    joinState: (m['join_state'] as String?) ?? 'joined',
    lockedChat: ((m['locked_chat'] as int?) ?? 0) == 1,
    blocked: ((m['blocked'] as int?) ?? 0) == 1,
    pinnedAt: (m['pinned_at'] as int?) ?? 0,
    archived: ((m['archived'] as int?) ?? 0) == 1,
    folder: m['folder'] as String?,
  );

  Chat copyWith({
    String? title,
    String? username,
    String? code,
    String? peerPubkey,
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
    String? autoDownload,
    bool? left,
    String? joinState,
    bool? lockedChat,
    bool? blocked,
    int? pinnedAt,
    bool? archived,
    String? folder,
    bool clearFolder = false,
  }) => Chat(
    id: id,
    kind: kind,
    title: title ?? this.title,
    username: username ?? this.username,
    code: code ?? this.code,
    peerPubkey: peerPubkey ?? this.peerPubkey,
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
    autoDownload: autoDownload ?? this.autoDownload,
    left: left ?? this.left,
    joinState: joinState ?? this.joinState,
    lockedChat: lockedChat ?? this.lockedChat,
    blocked: blocked ?? this.blocked,
    pinnedAt: pinnedAt ?? this.pinnedAt,
    archived: archived ?? this.archived,
    folder: clearFolder ? null : (folder ?? this.folder),
  );
}

class Message {
  /// Neutral label for an inbound envelope whose sender key has
  /// not arrived yet. This is the ONLY wording any surface
  /// (chat, home preview, search, notification) may show for a
  /// pending-decrypt row while it auto-heals in the background.
  static const pendingBody = ''; // invisible until readable (23 Dec)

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
    this.senderUsername,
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
    this.replyToId,
    this.replyToSender,
    this.replyToSnippet,
    this.edited = false,
    this.editedTs,
    this.starred = false,
    this.pinned = false,
    this.durationMs = 0,
    this.peaks = const [],
    this.mediaKey,
    this.mediaIv,
    this.mediaTag,
    this.mediaHash,
    this.thumbPath,
    this.mediaChunks,
    this.poll,
    this.isSticker = false,
    this.contact,
    this.event,
    this.viewOnce = false,
    this.viewOnceOpened = false,
    this.deliveredAt,
    this.readAt,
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
  final String? senderUsername;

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

  /// Reply quote (PWA replyTo {id,sender,snippet}), edited flag,
  /// personal star, shared pin, voice duration/waveform peaks
  /// (40 values 4..100, PWA shape).
  final String? replyToId;
  final String? replyToSender;
  final String? replyToSnippet;
  final bool edited;
  final int? editedTs;
  final bool starred;
  final bool pinned;
  final int durationMs;
  final List<int> peaks;

  /// Hosted-media AES-256-GCM material (PWA mediaKey/mediaIv/
  /// mediaTag/mediaHash). Travels ONLY inside the E2EE envelope;
  /// cleared from SQLite once the plaintext is on this phone.
  final String? mediaKey;
  final String? mediaIv;
  final String? mediaTag;
  final String? mediaHash;

  /// On-device lazy thumbnail (images): generated once, decoded
  /// instead of the full camera file while scrolling.
  final String? thumbPath;

  /// Chunked large-file manifest JSON (see chunked_media.dart):
  /// per-chunk url/key/iv/tag/hash. Travels ONLY inside the
  /// Signal envelope; cleared with the delivery copy on download.
  final String? mediaChunks;
  final PollData? poll;

  /// View-once media: receiver may open it once, then the copy
  /// on their phone is scrubbed; the sender's copy is scrubbed
  /// once delivery is confirmed and [viewOnceOpened] flips when
  /// the receiver's opened-receipt arrives. Honest limit: a
  /// modified client / another camera can still capture it.
  final bool viewOnce;
  final bool viewOnceOpened;

  /// Receipts for MY messages (null = not yet / receipts off on
  /// the other side). Group receipts keep the latest reporter;
  /// per-person detail lives in receipts.
  final int? deliveredAt;
  final int? readAt;
  bool get isPoll => poll != null;

  /// Sticker: media image rendered large/transparent (web
  /// type:'sticker'); [contact]/[event] are card payloads.
  final bool isSticker;
  final ContactCard? contact;
  final EventData? event;
  bool get isContact => contact != null;
  bool get isEvent => event != null;
  bool get isVoice =>
      (mediaType?.startsWith('audio/') ?? false) || durationMs > 0;

  bool get hasMedia => mediaName != null;
  bool get mediaOnDevice => mediaPath != null;
  bool get isGif =>
      mediaType == 'image/gif' ||
      (mediaName?.toLowerCase().endsWith('.gif') ?? false);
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
    'sender_username': senderUsername,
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
    'reply_to_id': replyToId,
    'reply_to_sender': replyToSender,
    'reply_to_snippet': replyToSnippet,
    'edited': edited ? 1 : 0,
    'edited_ts': editedTs,
    'starred': starred ? 1 : 0,
    'pinned': pinned ? 1 : 0,
    'duration_ms': durationMs,
    'peaks': peaks.isEmpty ? null : peaks.join(','),
    'media_key': mediaKey,
    'media_iv': mediaIv,
    'media_tag': mediaTag,
    'media_hash': mediaHash,
    'poll_json': poll == null ? null : jsonEncode(poll!.toJson()),
    'thumb_path': thumbPath,
    'media_chunks': mediaChunks,
    'sticker': isSticker ? 1 : 0,
    'contact_json': contact == null ? null : jsonEncode(contact!.toJson()),
    'event_json': event == null ? null : jsonEncode(event!.toJson()),
    'view_once': viewOnce ? 1 : 0,
    'view_once_opened': viewOnceOpened ? 1 : 0,
    'delivered_at': deliveredAt,
    'read_at': readAt,
  };

  factory Message.fromMap(Map<String, Object?> m) => Message(
    id: m['id']! as String,
    chatId: m['chat_id']! as String,
    sender: m['sender']! as String,
    // Rows filed by older builds carry a locked label as body;
    // normalize on read so no surface can ever show it again.
    body: ((m['locked'] as int?) ?? 0) == 1
        ? pendingBody
        : m['body']! as String,
    createdAt: m['created_at']! as int,
    mine: ((m['mine'] as int?) ?? 1) == 1,
    status: MessageStatus.values.firstWhere(
      (v) => v.name == m['status'],
      orElse: () => MessageStatus.pending,
    ),
    locked: ((m['locked'] as int?) ?? 0) == 1,
    senderPubkey: m['sender_pubkey'] as String?,
    senderId: m['sender_id'] as String?,
    senderUsername: m['sender_username'] as String?,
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
    replyToId: m['reply_to_id'] as String?,
    replyToSender: m['reply_to_sender'] as String?,
    replyToSnippet: m['reply_to_snippet'] as String?,
    edited: ((m['edited'] as int?) ?? 0) == 1,
    editedTs: m['edited_ts'] as int?,
    starred: ((m['starred'] as int?) ?? 0) == 1,
    pinned: ((m['pinned'] as int?) ?? 0) == 1,
    durationMs: (m['duration_ms'] as int?) ?? 0,
    peaks: ((m['peaks'] as String?) ?? '')
        .split(',')
        .where((e) => e.isNotEmpty)
        .map((e) => int.tryParse(e) ?? 0)
        .toList(),
    mediaKey: m['media_key'] as String?,
    mediaIv: m['media_iv'] as String?,
    mediaTag: m['media_tag'] as String?,
    mediaHash: m['media_hash'] as String?,
    poll: PollData.fromStored(m['poll_json'] as String?),
    thumbPath: m['thumb_path'] as String?,
    mediaChunks: m['media_chunks'] as String?,
    isSticker: ((m['sticker'] as int?) ?? 0) == 1,
    contact: ContactCard.fromStored(m['contact_json'] as String?),
    event: EventData.fromStored(m['event_json'] as String?),
    viewOnce: ((m['view_once'] as int?) ?? 0) == 1,
    viewOnceOpened: ((m['view_once_opened'] as int?) ?? 0) == 1,
    deliveredAt: m['delivered_at'] as int?,
    readAt: m['read_at'] as int?,
  );

  Message copyWith({
    MessageStatus? status,
    String? thumbPath,
    String? mediaChunks,
    String? mediaPath,
    String? mediaUrl,
    String? mediaData,
    bool clearDelivery = false,
    String? body,
    bool? starred,
    bool? pinned,
    bool? edited,
    int? editedTs,
    PollData? poll,
    String? sender,
    String? senderUsername,
    EventData? event,
    bool? viewOnceOpened,
    int? deliveredAt,
    int? readAt,
  }) => Message(
    id: id,
    chatId: chatId,
    sender: sender ?? this.sender,
    body: body ?? this.body,
    createdAt: createdAt,
    mine: mine,
    status: status ?? this.status,
    locked: locked,
    senderPubkey: senderPubkey,
    senderId: senderId,
    // Never drop the @username on a copy (media download,
    // thumbnail, status flips all copyWith + re-store).
    senderUsername: senderUsername ?? this.senderUsername,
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
    replyToId: replyToId,
    replyToSender: replyToSender,
    replyToSnippet: replyToSnippet,
    edited: edited ?? this.edited,
    editedTs: editedTs ?? this.editedTs,
    starred: starred ?? this.starred,
    pinned: pinned ?? this.pinned,
    durationMs: durationMs,
    peaks: peaks,
    mediaKey: clearDelivery ? null : mediaKey,
    mediaIv: clearDelivery ? null : mediaIv,
    mediaTag: clearDelivery ? null : mediaTag,
    mediaHash: clearDelivery ? null : mediaHash,
    thumbPath: thumbPath ?? this.thumbPath,
    mediaChunks: clearDelivery ? null : (mediaChunks ?? this.mediaChunks),
    poll: poll ?? this.poll,
    isSticker: isSticker,
    contact: contact,
    event: event ?? this.event,
    viewOnce: viewOnce,
    viewOnceOpened: viewOnceOpened ?? this.viewOnceOpened,
    deliveredAt: deliveredAt ?? this.deliveredAt,
    readAt: readAt ?? this.readAt,
  );
}

/// One reaction on a message (PWA reactions[targetId][byId]).
class Reaction {
  const Reaction({
    required this.chatId,
    required this.targetId,
    required this.byId,
    required this.byName,
    required this.emoji,
    required this.ts,
  });
  final String chatId;
  final String targetId;
  final String byId;
  final String byName;
  final String emoji;
  final int ts;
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
  const Profile({
    required this.displayName,
    this.username,
    this.code,
    this.photo,
    this.bio,
  });
  final String displayName;
  final String? username;
  final String? code;

  /// Data URL (<=30k chars, PWA shape) or null.
  final String? photo;

  /// Short profile bio (<=160 chars, phase-2 onboarding).
  final String? bio;
}

/// Poll payload, PWA wire shape (type:'poll'). Validation mirrors
/// the PWA sanitizer: question <=255, 2-12 options <=100 each.
class PollData {
  const PollData({
    required this.question,
    required this.options,
    this.allowMultiple = true,
    this.voterVis = 'everyone',
    this.endAt = 0,
    this.ended = false,
    this.endedTs = 0,
    this.quizCorrect = -1,
    this.quizExplanation,
  });
  final String question;
  final List<String> options;
  final bool allowMultiple;

  /// everyone | onlyme | nobody (legacy hideVoters/anonymous
  /// mirrors are derived on the wire).
  final String voterVis;
  final int endAt;
  final bool ended;
  final int endedTs;

  /// Quiz mode: index of the correct option, -1 = normal poll.
  /// Single-answer by definition; the answer reveals after you
  /// vote or the poll ends. Wire fields are additive — older
  /// clients see a normal poll.
  final int quizCorrect;
  final String? quizExplanation;
  bool get isQuiz => quizCorrect >= 0 && quizCorrect < options.length;

  bool get anonymous => voterVis == 'nobody';
  bool get hideVoters => voterVis != 'everyone';
  bool endedAtTime(int nowMs) => ended || (endAt > 0 && nowMs >= endAt);

  bool canViewVotes({required bool isCreator}) => switch (voterVis) {
    'everyone' => true,
    'onlyme' => isCreator,
    _ => false,
  };

  PollData copyWith({String? question, bool? ended, int? endedTs}) => PollData(
    question: question ?? this.question,
    options: options,
    allowMultiple: allowMultiple,
    voterVis: voterVis,
    endAt: endAt,
    ended: ended ?? this.ended,
    endedTs: endedTs ?? this.endedTs,
    quizCorrect: quizCorrect,
    quizExplanation: quizExplanation,
  );

  Map<String, dynamic> toJson() => {
    'question': question,
    'options': options,
    'allowMultiple': allowMultiple,
    'hideVoters': hideVoters,
    'anonymous': anonymous,
    'voterVis': voterVis,
    'endAt': endAt,
    'ended': ended,
    if (endedTs > 0) 'endedTs': endedTs,
    if (isQuiz) 'quizCorrect': quizCorrect,
    if (isQuiz && quizExplanation != null) 'quizExplanation': quizExplanation,
  };

  static PollData? fromWire(Map raw) {
    final q = raw['question'];
    final opts = raw['options'];
    if (q is! String || q.trim().isEmpty || opts is! List) return null;
    final options = <String>[];
    for (final o in opts.take(12)) {
      if (o is! String || o.trim().isEmpty) return null;
      options.add(
        o.trim().length > 100 ? o.trim().substring(0, 100) : o.trim(),
      );
    }
    if (options.length < 2) return null;
    var vis = raw['voterVis'];
    if (vis != 'everyone' && vis != 'onlyme' && vis != 'nobody') {
      vis = raw['anonymous'] == true
          ? 'nobody'
          : raw['hideVoters'] == true
          ? 'hidden'
          : 'everyone';
    }
    final endAt = raw['endAt'] is num ? (raw['endAt'] as num).toInt() : 0;
    final quizRaw = raw['quizCorrect'];
    final quizCorrect =
        quizRaw is num &&
            quizRaw.toInt() >= 0 &&
            quizRaw.toInt() < options.length
        ? quizRaw.toInt()
        : -1;
    final quizExplanation = raw['quizExplanation'];
    return PollData(
      question: q.trim().length > 255 ? q.trim().substring(0, 255) : q.trim(),
      options: options,
      allowMultiple: quizCorrect >= 0 ? false : raw['allowMultiple'] != false,
      voterVis: vis as String,
      endAt: endAt < 0 ? 0 : endAt,
      ended: raw['ended'] == true,
      endedTs: raw['endedTs'] is num ? (raw['endedTs'] as num).toInt() : 0,
      quizCorrect: quizCorrect,
      quizExplanation: quizCorrect >= 0 && quizExplanation is String
          ? (quizExplanation.length > 500
                ? quizExplanation.substring(0, 500)
                : quizExplanation)
          : null,
    );
  }

  static PollData? fromStored(String? json) {
    if (json == null || json.isEmpty) return null;
    try {
      final decoded = jsonDecode(json);
      return decoded is Map ? fromWire(decoded) : null;
    } catch (_) {
      return null;
    }
  }
}

/// One voter's ballot on a poll (PWA pollVotes[pollId][byId]).
class PollVote {
  const PollVote({
    required this.chatId,
    required this.pollId,
    required this.byId,
    required this.byName,
    required this.options,
    required this.ts,
    this.voterPub,
  });
  final String chatId;
  final String pollId;
  final String byId;
  final String byName;
  final List<int> options;
  final int ts;
  final String? voterPub;
}

String _cleanCardText(Object? v, int max) {
  if (v is! String) return '';
  final t = v.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ').trim();
  return t.length > max ? t.substring(0, max) : t;
}

/// Contact card payload. Wire: rides inside a type:'text' object
/// as `contact:{...}` with a readable text fallback, so the web
/// app (whose sanitizer drops unknown types/fields) still shows
/// "👤 Name (@user · CODE)" instead of dropping the message.
/// Native renders the card; tap opens DM/profile.
class ContactCard {
  const ContactCard({
    required this.name,
    this.username,
    this.code,
    this.pubkey,
    this.country = '',
  });
  final String name;
  final String? username;
  final String? code;

  /// 64-hex Nostr pubkey when known (picked from X Group people);
  /// absent for a manually typed card — resolved by search.
  final String? pubkey;
  final String country;

  String get fallbackText =>
      '👤 $name'
      '${username != null ? ' (@$username' : ''}'
      '${code != null ? '${username != null ? ' · ' : ' ('}$code' : ''}'
      '${username != null || code != null ? ')' : ''}';

  Map<String, dynamic> toJson() => {
    'name': name,
    'username': ?username,
    'code': ?code,
    'pubkey': ?pubkey,
    if (country.isNotEmpty) 'country': country,
  };

  static ContactCard? fromWire(Object? raw) {
    if (raw is! Map) return null;
    final name = _cleanCardText(raw['name'], 60);
    if (name.isEmpty) return null;
    var username = _cleanCardText(raw['username'], 20).toLowerCase();
    if (username.startsWith('@')) username = username.substring(1);
    if (!RegExp(r'^[a-z0-9._]{3,20}$').hasMatch(username)) username = '';
    var code = _cleanCardText(raw['code'], 8).toUpperCase();
    if (!RegExp(r'^[A-Z0-9]{4}$').hasMatch(code)) code = '';
    final pub = raw['pubkey'];
    final country = _cleanCardText(raw['country'], 2).toUpperCase();
    if (username.isEmpty && code.isEmpty && pub is! String) {
      // A name-only card cannot be acted on; still render it.
    }
    return ContactCard(
      name: name,
      username: username.isEmpty ? null : username,
      code: code.isEmpty ? null : code,
      pubkey: pub is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(pub)
          ? pub
          : null,
      country: RegExp(r'^[A-Z]{2}$').hasMatch(country) ? country : '',
    );
  }

  static ContactCard? fromStored(String? json) {
    if (json == null || json.isEmpty) return null;
    try {
      return fromWire(jsonDecode(json));
    } catch (_) {
      return null;
    }
  }
}

/// Event card payload — exact web wire shape (type:'event'):
/// {title, when (ms epoch), location, description, cancelled}.
/// Caps mirror the web (100/200/500).
class EventData {
  const EventData({
    required this.title,
    required this.when,
    this.location = '',
    this.description = '',
    this.cancelled = false,
    this.cancelledTs = 0,
  });
  final String title;
  final int when;
  final String location;
  final String description;
  final bool cancelled;
  final int cancelledTs;

  bool closedAt(int nowMs) => cancelled || (when > 0 && nowMs >= when);

  EventData copyWith({
    String? title,
    int? when,
    String? location,
    String? description,
    bool? cancelled,
    int? cancelledTs,
  }) => EventData(
    title: title ?? this.title,
    when: when ?? this.when,
    location: location ?? this.location,
    description: description ?? this.description,
    cancelled: cancelled ?? this.cancelled,
    cancelledTs: cancelledTs ?? this.cancelledTs,
  );

  Map<String, dynamic> toJson() => {
    'title': title,
    'when': when,
    'location': location,
    'description': description,
    'cancelled': cancelled,
    if (cancelledTs > 0) 'cancelledTs': cancelledTs,
  };

  static EventData? fromWire(Map raw) {
    final title = _cleanCardText(raw['title'], 100);
    if (title.isEmpty) return null;
    var when = raw['when'] is num ? (raw['when'] as num).toInt() : 0;
    // Bound: not absurdly past/future (web: now + 10 years).
    final now = DateTime.now().millisecondsSinceEpoch;
    if (when < 0 || when > now + 10 * 365 * 86400000) when = 0;
    return EventData(
      title: title,
      when: when,
      location: _cleanCardText(raw['location'], 200),
      description: _cleanCardText(raw['description'], 500),
      cancelled: raw['cancelled'] == true,
      cancelledTs: raw['cancelledTs'] is num
          ? (raw['cancelledTs'] as num).toInt()
          : 0,
    );
  }

  static EventData? fromStored(String? json) {
    if (json == null || json.isEmpty) return null;
    try {
      final decoded = jsonDecode(json);
      return decoded is Map ? fromWire(decoded) : null;
    } catch (_) {
      return null;
    }
  }
}

/// One person's RSVP (web rsvps channel): going|maybe|notgoing.
class EventRsvp {
  const EventRsvp({
    required this.chatId,
    required this.eventId,
    required this.byId,
    required this.byName,
    required this.response,
    required this.ts,
  });
  final String chatId;
  final String eventId;
  final String byId;
  final String byName;
  final String response;
  final int ts;
  static const choices = ['going', 'maybe', 'notgoing'];
}

/// A sticker saved on this phone (file in app storage).
class Sticker {
  const Sticker({
    required this.id,
    required this.path,
    this.pack = '',
    this.favorite = false,
    this.createdAt = 0,
    this.lastUsedAt = 0,
    this.useCount = 0,
    this.source = 'created', // created|imported|received
  });
  final String id;
  final String path;
  final String pack;
  final bool favorite;
  final int createdAt;
  final int lastUsedAt;
  final int useCount;
  final String source;
}
