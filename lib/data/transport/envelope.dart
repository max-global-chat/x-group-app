import 'dart:convert';

import '../models.dart';
import 'chunked_media.dart';
import 'nostr_event.dart';

/// Wire envelope codec — byte-compatible with the PWA.
///
/// Plain (v1) message object, as built by PWA sendMessage:
/// {v:1, id, type:'text', text, fromId, name, code, country, ts,
///  _room, pending:true}
/// It travels as MQTT payload on `<room>/messages` and as the
/// content of a signed kind-1 event on Nostr/server.
///
/// Encrypted (v2) envelope: {v:2, enc:1, id, from, dist, room,
/// skm, ts, push} where skm is a Signal SenderKeyMessage.
/// SyncEngine decrypts via SignalCrypto; parseObject alone files
/// a pending placeholder (ciphertext kept for retry, shown only
/// as "Receiving message…") instead of dropping the message.
abstract final class Envelope {
  /// Sender-set disappearing expiry: accept only a plausible
  /// window after the message ts (timers are 24h/7d/90d; allow
  /// clock skew, reject absurd/hostile values).
  static int? _validExpiresAt(Object? raw, Object? ts) {
    if (raw is! num || ts is! num) return null;
    final exp = raw.toInt();
    final sent = ts.toInt();
    if (exp <= sent) return null;
    if (exp - sent > 91 * 24 * 60 * 60 * 1000) return null;
    return exp;
  }

  static String? _cleanB64(Object? v, int maxLen) =>
      v is String &&
          v.isNotEmpty &&
          v.length <= maxLen &&
          RegExp(r'^[A-Za-z0-9+/=]+$').hasMatch(v)
      ? v
      : null;

  /// Safe string field from a wire object: a poison event with
  /// a number/map where a string belongs must degrade to null,
  /// never throw and wedge the whole pull behind it.
  static String? _str(Object? v, {int max = 4096}) =>
      v is String && v.isNotEmpty
      ? (v.length > max ? v.substring(0, max) : v)
      : null;

  static String? _username(Object? v) {
    final u = _str(v, max: 64)?.trim();
    if (u == null || u.isEmpty) return null;
    return u.startsWith('@') ? u.substring(1) : u;
  }

  /// Inline media data URL, bounded to the WEB caps so a native
  /// inline send is never dropped by web receivers: stickers
  /// <=120k chars, other inline media ~180KB (~240k data-url
  /// chars). Larger media must ride hosted/chunked, not inline.
  static const inlineMediaMaxChars = 245760;
  static const inlineMediaMaxBytes = 180 * 1024;
  static String? _cleanMediaData(Object? v, {required bool sticker}) {
    if (v is! String || !v.startsWith('data:')) return null;
    if (v.length > (sticker ? 130000 : inlineMediaMaxChars)) return null;
    return v;
  }

  /// Sender clock clamp: far-future stamps would pin a message
  /// atop the chat / evade slow-mode ordering forever; absurd
  /// past stamps are junk. Genuine old backfill is untouched.
  static int _clampTs(Object? ts) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (ts is! num || !ts.isFinite) return now;
    final v = ts.toInt();
    if (v > now + 5 * 60 * 1000) return now;
    if (v < 946684800000) return now; // before 2000: junk clock
    return v;
  }

  static List<int> _cleanPeaks(Object? v) {
    if (v is! List) return const [];
    return v
        .take(64)
        .whereType<num>()
        .map((e) => e.round().clamp(0, 100))
        .toList();
  }

  static String? _replyField(Map raw, String key) {
    final r = raw['replyTo'];
    if (r is! Map) return null;
    final v = r[key];
    if (v is! String || v.isEmpty) return null;
    final max = key == 'snippet'
        ? 240
        : key == 'sender'
        ? 60
        : 128;
    return v.length > max ? v.substring(0, max) : v;
  }

  static Map<String, dynamic> plainText({
    required Message message,
    required String fromId,
    required String name,
    String? code,
    String country = '',
    String? username,
  }) => {
    'v': 1,
    'id': message.id,
    'type': 'text',
    'username': ?username,
    'text': message.body,
    'fromId': fromId,
    'name': name,
    'code': code ?? '',
    'country': country,
    'ts': message.createdAt,
    '_room': message.chatId,
    'expiresAt': ?message.expiresAt,
    if (message.replyToId != null)
      'replyTo': {
        'id': message.replyToId,
        'sender': message.replyToSender ?? '',
        'snippet': message.replyToSnippet ?? '',
      },
  };

  /// Media object, PWA-shaped: small files inline as data URL,
  /// larger hosted (Blossom URL). Delivery copy only — receivers
  /// save to their own phone storage.
  static Map<String, dynamic> plainMedia({
    required Message message,
    required String fromId,
    required String name,
    String? code,
    String? dataUrl,
    String? url,
    String? mediaKey,
    String? mediaIv,
    String? mediaTag,
    String? mediaHash,
    Map<String, dynamic>? chunks,
    String? username,
  }) => {
    'v': 1,
    'id': message.id,
    'type': message.isSticker
        ? 'sticker'
        : message.isVoice
        ? 'audio'
        : message.isImage
        ? 'image'
        : (message.mediaType?.startsWith('video/') ?? false)
        // Web shape: hosted (URL) video is 'hosted-video';
        // inline data-url video stays 'video'.
        ? (url != null ? 'hosted-video' : 'video')
        : 'file',
    'username': ?username,
    'text': message.body,
    'fromId': fromId,
    'name': name,
    'code': code ?? '',
    'country': '',
    'ts': message.createdAt,
    '_room': message.chatId,
    'fileName': message.mediaName ?? 'file',
    'fileType': message.mediaType ?? 'application/octet-stream',
    'fileSize': message.mediaSize,
    if (message.isSticker) 'stickerId': message.mediaName,
    'data': ?dataUrl,
    'url': ?url,
    // Hosted-media AES-256-GCM material (PWA fields); this object
    // is Signal-encrypted before leaving the phone.
    'mediaKey': ?mediaKey,
    'mediaIv': ?mediaIv,
    'mediaTag': ?mediaTag,
    'mediaHash': ?mediaHash,
    // Chunked large file: manifest inside this Signal-encrypted
    // object only; hosts hold per-chunk ciphertext.
    'chunks': ?chunks,
    if (message.durationMs > 0) 'duration': message.durationMs / 1000,
    if (message.peaks.isNotEmpty) 'peaks': message.peaks,
    if (message.replyToId != null)
      'replyTo': {
        'id': message.replyToId,
        'sender': message.replyToSender ?? '',
        'snippet': message.replyToSnippet ?? '',
      },
    'expiresAt': ?message.expiresAt,
    if (message.viewOnce) 'viewOnce': 1,
  };

  /// Poll object, PWA createPoll shape.
  static Map<String, dynamic> plainPoll({
    required Message message,
    required String fromId,
    required String name,
    String? code,
    String? username,
  }) => {
    'v': 1,
    'id': message.id,
    'type': 'poll',
    'username': ?username,
    ...message.poll!.toJson(),
    'fromId': fromId,
    'name': name,
    'code': code ?? '',
    'country': '',
    'ts': message.createdAt,
    '_room': message.chatId,
    'expiresAt': ?message.expiresAt,
  };

  /// Contact card: type:'text' + readable fallback + `contact`
  /// payload. The web sanitizer drops unknown types, so a
  /// type:'contact' message would vanish there; this shape shows
  /// the fallback text on web and the card on native.
  static Map<String, dynamic> plainContact({
    required Message message,
    required String fromId,
    required String name,
    String? code,
    String? username,
  }) => {
    'v': 1,
    'id': message.id,
    'type': 'text',
    'username': ?username,
    'text': message.contact!.fallbackText,
    'contact': message.contact!.toJson(),
    'fromId': fromId,
    'name': name,
    'code': code ?? '',
    'country': '',
    'ts': message.createdAt,
    '_room': message.chatId,
    'expiresAt': ?message.expiresAt,
  };

  /// Event card: exact web type:'event' shape, plus a text
  /// fallback older native builds show instead of "Message".
  static Map<String, dynamic> plainEvent({
    required Message message,
    required String fromId,
    required String name,
    String? code,
    String? username,
  }) => {
    'v': 1,
    'id': message.id,
    'type': 'event',
    'username': ?username,
    'text': message.body,
    ...message.event!.toJson(),
    'fromId': fromId,
    'name': name,
    'code': code ?? '',
    'country': '',
    'ts': message.createdAt,
    '_room': message.chatId,
    'expiresAt': ?message.expiresAt,
  };

  static Future<NostrEvent> signedEvent({
    required List<int> secret,
    required String room,
    required Map<String, dynamic> object,
  }) {
    final isV2 = object['v'] == 2;
    final type = object['type'] is String ? object['type'] as String : null;
    final pushWorthy = isV2
        ? object['push'] != 0
        : !const {
            'location-update',
            'p2p-signal',
            'group-note',
            'notice',
          }.contains(type);
    // NIP-40 expiry (PWA buildNostrMessageEvent): relay/server
    // copies expire after one retention window (30d) or the
    // message's own disappearing timer, whichever is sooner;
    // the on-device copy is kept indefinitely. Notices exempt.
    final tags = <List<String>>[
      ['g', room],
      ['c', 'messages'],
      ['push', pushWorthy ? '1' : '0'],
    ];
    if (type != 'notice') {
      const ttlMs = 30 * 24 * 60 * 60 * 1000;
      int? expMs;
      final expiresAt = object['expiresAt'];
      final ts = object['ts'];
      if (expiresAt is num) expMs = expiresAt.toInt();
      if (ts is num) {
        final ttlExp = ts.toInt() + ttlMs;
        expMs = expMs == null ? ttlExp : (expMs < ttlExp ? expMs : ttlExp);
      }
      if (expMs != null) tags.add(['expiration', '${expMs ~/ 1000}']);
    }
    return NostrEvent.sign(
      secret: secret,
      kind: 1,
      tags: tags,
      content: jsonEncode(object),
    );
  }

  /// Parse an inner object (MQTT payload or event content).
  /// Returns null for anything that is not a message we file.
  static Inbound? parseObject(
    Object? raw, {
    required String room,
    required String myPubkey,
    required String myDeviceId,
    String? authorPubkey,
  }) {
    if (raw is! Map) return null;
    final id = raw['id'];
    if (id is! String || id.isEmpty || id.length > 128) return null;

    if (raw['v'] == 2) {
      // Signal envelope. Sender binding: envelope from must equal
      // the signed event author when we have one (server enforces
      // the same); MQTT copies are unsigned, so trust is weaker —
      // placeholder only, no content shown either way.
      final from = raw['from'];
      if (raw['enc'] != 1 || from is! String) return null;
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(from)) return null;
      if (authorPubkey != null && authorPubkey != from) return null;
      if (raw['room'] != null && raw['room'] != room) return null;
      final ts = raw['ts'];
      return Inbound(
        message: Message(
          id: id,
          chatId: room,
          sender: 'X Group user',
          body: Message.pendingBody,
          createdAt: _clampTs(ts),
          mine: from == myPubkey,
          status: MessageStatus.sent,
          locked: true,
          senderPubkey: from,
          envelopeSkm: _str(raw['skm'], max: 262144),
          envelopeDist: _str(raw['dist'], max: 512),
          senderId: _str(raw['fromId'], max: 128),
          senderUsername: _username(raw['username']),
        ),
        ownEcho: from == myPubkey,
        pushWorthy: raw['push'] != 0,
      );
    }

    final type = raw['type'];
    if (type is! String || type.isEmpty) return null;
    // Live-location ticks / p2p signalling are transport noise,
    // never chat history: filing them spams the chat + unread.
    if (type == 'location-update' || type == 'p2p-signal') return null;
    // Only text is rendered natively in this slice; other v1 types
    // (media, polls…) file as a labelled placeholder so history
    // and unread stay truthful instead of silently vanishing.
    final fromId = _str(raw['fromId'], max: 128) ?? '';
    final name = _str(raw['name'], max: 120)?.trim();
    final ts = raw['ts'];
    final text = raw['text'] is String ? raw['text'] as String : '';
    final isMedia = const {
      'sticker',
      'image',
      'video',
      'hosted-video',
      'audio',
      'file',
      'document',
    }.contains(type);
    final contact = ContactCard.fromWire(raw['contact']);
    final event = type == 'event' ? EventData.fromWire(raw) : null;
    String clean(Object? v, int max) {
      final s = v is String ? v.trim() : '';
      return s.length > max ? s.substring(0, max) : s;
    }

    final body = switch (type) {
      'text' => contact?.fallbackText ?? text,
      'sticker' => '🧩 Sticker',
      // Web card types native has no card model for yet: file a
      // readable, bounded summary instead of generic 'Message'.
      'checklist' => () {
        final items = raw['items'];
        if (text.isNotEmpty) return text;
        if (items is List) {
          final lines = [
            for (final i in items.take(50))
              if (i is Map)
                '- [${i['done'] == true ? 'x' : ' '}] ${clean(i['text'] ?? i['title'], 200)}'
              else if (i is String)
                '- [ ] ${clean(i, 200)}',
          ].where((l) => l.trim().length > 6).toList();
          if (lines.isNotEmpty) return lines.join('\n');
        }
        return '☑️ Checklist';
      }(),
      'location' => () {
        final label = clean(raw['label'] ?? raw['name'] ?? text, 120);
        final lat = raw['lat'] is num ? (raw['lat'] as num).toDouble() : null;
        final lng = raw['lng'] is num
            ? (raw['lng'] as num).toDouble()
            : raw['lon'] is num
            ? (raw['lon'] as num).toDouble()
            : null;
        final coords =
            lat != null && lng != null && lat.abs() <= 90 && lng.abs() <= 180
            ? ' (${lat.toStringAsFixed(5)}, ${lng.toStringAsFixed(5)})'
            : '';
        return '📍 ${label.isEmpty ? 'Location' : label}$coords';
      }(),
      'expense' => () {
        final title = clean(raw['title'] ?? text, 120);
        final amount = raw['amount'] is num
            ? (raw['amount'] as num).toString()
            : clean(raw['amount'], 32);
        final currency = clean(raw['currency'], 8);
        final money = amount.isEmpty
            ? ''
            : ' — ${currency.isEmpty ? '' : '$currency '}$amount';
        return '💸 ${title.isEmpty ? 'Expense' : title}$money';
      }(),
      'event' =>
        event == null
            ? (text.isNotEmpty ? text : '📅 Event')
            : '📅 ${event.title}',
      'image' => text.isNotEmpty ? text : '📷 Photo',
      'video' || 'hosted-video' => text.isNotEmpty ? text : '🎬 Video',
      'audio' => '🎤 Voice note',
      'file' ||
      'file-offer' ||
      'document' => text.isNotEmpty ? text : '📎 ${raw['fileName'] ?? 'File'}',
      'poll' => _str(raw['question'], max: 500) ?? '📊 Poll',
      'notice' => text,
      _ => text.isNotEmpty ? text : 'Message',
    };
    if (type == 'text' && body.isEmpty) return null;
    if (type == 'poll' && PollData.fromWire(raw) == null) return null;
    if (type == 'event' && event == null && text.isEmpty) return null;
    // Mine is NEVER decided by the unauthenticated fromId: an
    // impersonator copying my device id must not file as me (or
    // suppress unread/notify as an own echo). Only the signed /
    // envelope author key counts. Decrypted inners pass the
    // envelope `from` as authorPubkey (SyncEngine).
    final own =
        authorPubkey != null && myPubkey.isNotEmpty && authorPubkey == myPubkey;
    return Inbound(
      message: Message(
        id: id,
        chatId: room,
        sender: (name != null && name.isNotEmpty) ? name : 'X Group user',
        body: body,
        createdAt: _clampTs(ts),
        mine: own,
        status: MessageStatus.sent,
        senderPubkey: authorPubkey,
        senderId: fromId.isEmpty ? null : fromId,
        senderUsername: _username(raw['username']),
        mediaName: isMedia
            ? (_str(raw['fileName'], max: 255) ??
                  (type == 'sticker' ? 'sticker.webp' : 'file'))
            : null,
        mediaType: isMedia
            ? (_str(raw['fileType'], max: 128) ??
                  (type == 'sticker' ? 'image/webp' : null))
            : null,
        mediaSize: isMedia && raw['fileSize'] is num
            ? (raw['fileSize'] as num).toInt().clamp(0, 2 * 1024 * 1024 * 1024)
            : 0,
        mediaUrl:
            isMedia &&
                raw['url'] is String &&
                (raw['url'] as String).startsWith('https://') &&
                (raw['url'] as String).length <= 2048
            ? raw['url'] as String
            : null,
        mediaData: isMedia
            ? _cleanMediaData(raw['data'], sticker: type == 'sticker')
            : null,
        mediaKey: isMedia ? _cleanB64(raw['mediaKey'], 44) : null,
        mediaIv: isMedia ? _cleanB64(raw['mediaIv'], 16) : null,
        mediaTag: isMedia ? _cleanB64(raw['mediaTag'], 24) : null,
        mediaHash:
            isMedia &&
                raw['mediaHash'] is String &&
                RegExp(r'^[0-9a-f]{64}$').hasMatch(raw['mediaHash'] as String)
            ? raw['mediaHash'] as String
            : null,
        mediaChunks: isMedia && raw['chunks'] != null
            ? ChunkManifest.fromJson(raw['chunks'])?.encode()
            : null,
        durationMs: raw['duration'] is num
            ? ((raw['duration'] as num) * 1000).round().clamp(0, 3600000)
            : 0,
        peaks: _cleanPeaks(raw['peaks']),
        replyToId: _replyField(raw, 'id'),
        replyToSender: _replyField(raw, 'sender'),
        replyToSnippet: _replyField(raw, 'snippet'),
        expiresAt: _validExpiresAt(raw['expiresAt'], ts),
        viewOnce: (raw['viewOnce'] == 1 || raw['viewOnce'] == true) && isMedia,
        poll: type == 'poll' ? PollData.fromWire(raw) : null,
        isSticker: type == 'sticker',
        contact: contact,
        event: event,
      ),
      ownEcho: own,
      senderUsername: _username(raw['username']),
      senderCode: _str(raw['code'], max: 16),
      senderCountry: _str(raw['country'], max: 8) ?? '',
      // System traffic files silently: no unread, no alert
      // (mirrors the signed push flag the server honours).
      pushWorthy: !const {
        'location-update',
        'p2p-signal',
        'group-note',
        'notice',
      }.contains(type),
      viewOnce: (raw['viewOnce'] == 1 || raw['viewOnce'] == true) && isMedia,
    );
  }

  /// Parse + verify a signed event from server/Nostr pull.
  static Future<Inbound?> parseEvent(
    Map<String, dynamic> raw, {
    required String room,
    required String myPubkey,
    required String myDeviceId,
  }) async {
    final event = NostrEvent.tryParse(raw);
    if (event == null || event.kind != 1) return null;
    if (event.tag('c') != 'messages') return null;
    if (event.tag('g') != room) return null;
    if (!await event.verify()) return null;
    Object? content;
    try {
      content = jsonDecode(event.content);
    } catch (_) {
      return null;
    }
    return parseObject(
      content,
      room: room,
      myPubkey: myPubkey,
      myDeviceId: myDeviceId,
      authorPubkey: event.pubkey,
    );
  }
}

class Inbound {
  const Inbound({
    required this.message,
    required this.ownEcho,
    this.senderUsername,
    this.senderCode,
    this.senderCountry = '',
    this.pushWorthy = true,
    this.viewOnce = false,
  });
  final Message message;
  final String? senderUsername;
  final String? senderCode;
  final String senderCountry;

  /// My own message coming back on a transport — confirm the
  /// outbox row, never count unread or notify.
  final bool ownEcho;

  /// False for system traffic (location/p2p/group-note/notice):
  /// filed for history, never unread, never an alert.
  final bool pushWorthy;

  /// View-once media: notification is label-only, never caption.
  final bool viewOnce;
}
