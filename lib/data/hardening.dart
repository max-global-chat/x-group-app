import 'dart:async';
import 'dart:convert';

import 'models.dart';

/// Phase-4 hardening primitives (Worker11). Pure, unit-tested logic
/// shared by sync/API/media/UI so the rules live in ONE place.
/// The server remains the authority for authz/cap; client checks
/// here are defence-in-depth (fail fast, never send junk), never a
/// substitute for server enforcement.

// ---------------------------------------------------------------- logs
/// Sanitise anything headed for a log/diagnostic: bearer tokens,
/// long hex (pubkeys/hashes/token hashes), base64 blobs and
/// emails are redacted; output is single-line and capped. Message
/// bodies must never be logged at all — this is the last line.
String sanitizedLog(Object? value, {int maxLen = 240}) {
  var s = '$value'.replaceAll(RegExp(r'[\r\n\t]+'), ' ');
  s = s.replaceAll(
    RegExp(r'(Bearer\s+)[A-Za-z0-9._\-]+', caseSensitive: false),
    r'$1<redacted>',
  );
  s = s.replaceAll(
    RegExp(
      r'\b(token|password|secret|authorization|cookie|api[_-]?key)\b\s*[:=]\s*\S+',
      caseSensitive: false,
    ),
    r'$1=<redacted>',
  );
  s = s.replaceAll(RegExp(r'\b[0-9a-fA-F]{32,}\b'), '<hex>');
  s = s.replaceAll(RegExp(r'[A-Za-z0-9+/]{40,}={0,2}'), '<b64>');
  s = s.replaceAll(RegExp(r'[\w.+-]+@[\w-]+\.[\w.]+'), '<email>');
  if (s.length > maxLen) s = '${s.substring(0, maxLen)}…';
  return s;
}

// ------------------------------------------------------- clock / token
/// Server-clock offset estimate. Device clocks drift (and users
/// set them wrong); signed proofs and token expiry must use
/// server-adjusted time, clamped so a hostile/broken health
/// response cannot shift us by hours.
class ClockSkew {
  ClockSkew({this.maxSkewMs = 5 * 60 * 1000});

  /// Auth UI: warn when the phone clock is far off server time.
  static const warnThreshold = Duration(minutes: 5);
  factory ClockSkew.fromServerTime(int serverEpochSec, [DateTime? now]) {
    final localMs = (now ?? DateTime.now()).millisecondsSinceEpoch;
    return ClockSkew()..observe(serverEpochSec * 1000, localMs, first: true);
  }

  Duration get offset => Duration(milliseconds: _rawOffsetMs);
  bool get needsWarning => offset.abs() > warnThreshold;
  DateTime serverNow([DateTime? now]) => (now ?? DateTime.now()).add(offset);
  String get warning =>
      'Your phone clock looks off by '
      '${offset.abs().inMinutes} minutes. Sign-in codes and '
      'sessions use server time — set date & time to automatic '
      'if sign-in keeps failing.';
  final int maxSkewMs;
  int _offsetMs = 0;
  int _rawOffsetMs = 0;
  int get offsetMs => _offsetMs;

  /// Feed a server epoch-ms sample taken at local [localMs].
  /// Median-ish: first sample wins, later samples move halfway
  /// (one bad sample cannot yank the clock).
  void observe(int serverMs, int localMs, {bool first = false}) {
    var next = serverMs - localMs;
    _rawOffsetMs = first ? next : ((_rawOffsetMs + next) ~/ 2);
    if (next > maxSkewMs) next = maxSkewMs;
    if (next < -maxSkewMs) next = -maxSkewMs;
    _offsetMs = first ? next : ((_offsetMs + next) ~/ 2);
  }

  int adjustedNow(int localMs) => localMs + _offsetMs;
  bool get isLarge => _offsetMs.abs() > 60 * 1000;
}

/// Token refresh decision with skew + safety margin: refresh
/// BEFORE expiry (never ride a token into a 401 mid-send), but
/// not so early that every open mints a session.
bool tokenNeedsRefresh({
  required int? expiresAtMs,
  required int localNowMs,
  int offsetMs = 0,
  int marginMs = 24 * 60 * 60 * 1000,
}) {
  if (expiresAtMs == null) return false; // unknown: server 401 path
  return localNowMs + offsetMs >= expiresAtMs - marginMs;
}

// ------------------------------------------------------------ batching
/// Bounded-concurrency map: the fanout N+1/serial fix. Rooms,
/// recipients and outbox rows are processed [concurrency] at a
/// time instead of one-by-one (slow) or all-at-once (socket/RAM
/// storm on a 5,000-member group / 100-room account).
Future<List<R>> runBatched<T, R>(
  List<T> items,
  int concurrency,
  Future<R> Function(T item) task,
) async {
  if (items.isEmpty) return const [];
  final width = concurrency < 1 ? 1 : concurrency;
  final results = List<R?>.filled(items.length, null);
  var next = 0;
  Future<void> worker() async {
    while (next < items.length) {
      final i = next++;
      results[i] = await task(items[i]);
    }
  }

  await Future.wait([
    for (var w = 0; w < width && w < items.length; w++) worker(),
  ]);
  return results.cast<R>();
}

/// Split into fixed-size chunks (batch publish/pull/delete).
List<List<T>> chunked<T>(List<T> items, int size) {
  if (size < 1) throw ArgumentError('chunk size must be >= 1');
  return [
    for (var i = 0; i < items.length; i += size)
      items.sublist(i, i + size > items.length ? items.length : i + size),
  ];
}

/// Dedupe by id, first copy wins, order preserved (the same
/// envelope arrives via server + MQTT + relays).
List<T> dedupeById<T>(Iterable<T> items, String Function(T) idOf) {
  final seen = <String>{};
  return [
    for (final it in items)
      if (seen.add(idOf(it))) it,
  ];
}

/// Cursor guard: a cursor only ever moves forward, and only to a
/// value the server actually returned. A regressed/hostile `next`
/// must not rewind sync into a full re-pull (or skip history).
int advanceCursor(int current, int? serverNext) {
  if (serverNext == null || serverNext <= current) return current;
  return serverNext;
}

/// Stable idempotency key for a publish retry: same message =
/// same key across retries/restarts, different message/chat =
/// different key. Server dedupes on (room, message_id); this is
/// the client-side twin for batch endpoints.
String idempotencyKey(String chatId, String messageId) =>
    'xg1:${chatId.length}:$chatId:$messageId';

// ------------------------------------------------------------- low RAM
/// Low-RAM mode policy. Auto-suggested under memory pressure or
/// toggled in Settings; every knob shrinks work, never features:
/// smaller pages, fewer parallel rooms, slower background timers,
/// no speculative media prefetch, smaller image cache.
class LowRamPolicy {
  const LowRamPolicy({required this.enabled});
  final bool enabled;
  int get messagePageSize => enabled ? 60 : 200;
  int get pullPageSize => enabled ? 50 : 100;
  int get roomConcurrency => enabled ? 2 : 4;
  int get outboxBatch => enabled ? 10 : 50;
  Duration get syncInterval => Duration(seconds: enabled ? 45 : 15);
  Duration get bundleInterval => Duration(seconds: enabled ? 180 : 60);
  int get imageCacheBytes => enabled ? 16 << 20 : 64 << 20;
  bool get prefetchMedia => !enabled;

  /// Heuristic entry point (device RAM / free storage unknown on
  /// some platforms -> stay normal rather than degrade silently).
  static bool suggest({int? totalRamMb, int? chatCount}) {
    if (totalRamMb != null && totalRamMb <= 2048) return true;
    if (chatCount != null && chatCount > 300) return true;
    return false;
  }
}

// ------------------------------------------------------------ media
/// Magic-byte MIME sniffing. Declared type / file extension are
/// attacker-controlled; the bytes decide. Returns null when the
/// head matches nothing known (generic file).
String? sniffMime(List<int> head) {
  bool starts(List<int> sig, [int at = 0]) {
    if (head.length < at + sig.length) return false;
    for (var i = 0; i < sig.length; i++) {
      if (head[at + i] != sig[i]) return false;
    }
    return true;
  }

  if (starts([0xFF, 0xD8, 0xFF])) return 'image/jpeg';
  if (starts([0x89, 0x50, 0x4E, 0x47])) return 'image/png';
  if (starts(utf8.encode('GIF8'))) return 'image/gif';
  if (starts(utf8.encode('RIFF')) && starts(utf8.encode('WEBP'), 8)) {
    return 'image/webp';
  }
  if (starts(utf8.encode('%PDF'))) return 'application/pdf';
  if (starts([0x50, 0x4B, 0x03, 0x04])) return 'application/zip';
  if (starts(utf8.encode('ID3')) || starts([0xFF, 0xFB])) {
    return 'audio/mpeg';
  }
  if (starts(utf8.encode('OggS'))) return 'audio/ogg';
  if (starts(utf8.encode('ftyp'), 4)) return 'video/mp4';
  if (starts([0x1A, 0x45, 0xDF, 0xA3])) return 'video/webm';
  if (starts([0x4D, 0x5A])) return 'application/x-msdownload'; // MZ exe
  if (starts([0x7F, 0x45, 0x4C, 0x46])) return 'application/x-elf';
  if (starts(utf8.encode('#!'))) return 'text/x-shellscript';
  return null;
}

/// Header-only image dimensions (PNG/GIF/JPEG/WebP) so a crafted
/// decompression bomb is rejected BEFORE a full decode allocates
/// width*height pixels. Null = unknown format (caller caps bytes).
({int width, int height})? imageDimensions(List<int> b) {
  int be32(int o) => o + 4 <= b.length
      ? (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3]
      : 0;
  int be16(int o) => o + 2 <= b.length ? (b[o] << 8) | b[o + 1] : 0;
  int le16(int o) => o + 2 <= b.length ? b[o] | (b[o + 1] << 8) : 0;
  int le24(int o) =>
      o + 3 <= b.length ? b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) : 0;
  if (b.length >= 24 && b[0] == 0x89 && b[1] == 0x50) {
    return (width: be32(16), height: be32(20)); // PNG IHDR
  }
  if (b.length >= 10 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) {
    return (width: le16(6), height: le16(8)); // GIF
  }
  if (b.length >= 30 &&
      String.fromCharCodes(b.take(4)) == 'RIFF' &&
      String.fromCharCodes(b.skip(8).take(4)) == 'WEBP') {
    final kind = String.fromCharCodes(b.skip(12).take(4));
    if (kind == 'VP8X') {
      return (width: le24(24) + 1, height: le24(27) + 1);
    }
    if (kind == 'VP8L' && b.length >= 25) {
      final v = b[21] | (b[22] << 8) | (b[23] << 16) | (b[24] << 24);
      return (width: (v & 0x3FFF) + 1, height: ((v >> 14) & 0x3FFF) + 1);
    }
    if (kind == 'VP8 ' && b.length >= 30) {
      return (width: le16(26) & 0x3FFF, height: le16(28) & 0x3FFF);
    }
    return null;
  }
  if (b.length >= 4 && b[0] == 0xFF && b[1] == 0xD8) {
    var o = 2; // JPEG: walk segments to a Start-Of-Frame
    while (o + 9 < b.length) {
      if (b[o] != 0xFF) return null;
      final marker = b[o + 1];
      if (marker >= 0xC0 &&
          marker <= 0xCF &&
          marker != 0xC4 &&
          marker != 0xC8) {
        return (width: be16(o + 7), height: be16(o + 5));
      }
      final len = be16(o + 2);
      if (len < 2) return null;
      o += 2 + len;
    }
  }
  return null;
}

bool imageDimensionsSafe(
  List<int> head, {
  int maxSide = 8192,
  int maxPixels = 40000000,
}) {
  final d = imageDimensions(head);
  if (d == null) return true;
  return d.width > 0 &&
      d.height > 0 &&
      d.width <= maxSide &&
      d.height <= maxSide &&
      d.width * d.height <= maxPixels;
}

enum MediaVerdict { ok, quarantine, reject }

/// Upload/download quarantine decision. Executables/scripts are
/// never auto-opened or rendered inline; a declared image whose
/// bytes are something else is quarantined (saved as a generic
/// file, explicit tap to open), not trusted as an image.
({MediaVerdict verdict, String reason}) mediaVerdict({
  required List<int> head,
  required String? declaredMime,
  required int sizeBytes,
  int maxBytes = 2 * 1024 * 1024 * 1024,
}) {
  if (sizeBytes < 0 || sizeBytes > maxBytes) {
    return (verdict: MediaVerdict.reject, reason: 'file too large');
  }
  final sniffed = sniffMime(head);
  const dangerous = {
    'application/x-msdownload',
    'application/x-elf',
    'text/x-shellscript',
  };
  if (sniffed != null && dangerous.contains(sniffed)) {
    return (
      verdict: MediaVerdict.quarantine,
      reason: 'executable content — open only if you trust the sender',
    );
  }
  final declared = (declaredMime ?? '').split(';').first.trim().toLowerCase();
  if (sniffed != null &&
      declared.isNotEmpty &&
      declared != 'application/octet-stream' &&
      sniffed != declared &&
      // mp4 family shares the ftyp box; don't false-positive.
      !(sniffed == 'video/mp4' && declared.startsWith('video/')) &&
      !(sniffed == 'application/zip' &&
          (declared.contains('zip') ||
              declared.contains('officedocument') ||
              declared.contains('apk')))) {
    return (
      verdict: MediaVerdict.quarantine,
      reason: 'file type does not match its contents ($sniffed)',
    );
  }
  return (verdict: MediaVerdict.ok, reason: '');
}

/// Media URL guard (download + unfurl + avatar): https only, no
/// credentials in URL, no IP-literal / localhost / private hosts
/// (SSRF + LAN probing from a crafted message), sane length.
bool mediaUrlAllowed(String? url) {
  if (url == null || url.isEmpty || url.length > 2048) return false;
  final uri = Uri.tryParse(url);
  if (uri == null || uri.scheme != 'https') return false;
  if (uri.userInfo.isNotEmpty) return false;
  final host = uri.host.toLowerCase();
  if (host.isEmpty || host == 'localhost' || host.endsWith('.localhost')) {
    return false;
  }
  if (host.endsWith('.local') || host.endsWith('.internal')) return false;
  // Non-canonical IP spellings (0x7f000001, 2130706433, 0177.0.0.1,
  // 127.1, trailing-dot / percent / underscore hosts) are SSRF
  // spellings, never legitimate Blossom/CDN hosts here.
  if (host.endsWith('.') || host.contains('%') || host.contains('_')) {
    return false;
  }
  if (host.contains(':')) return false; // IPv6 literal
  final labels = host.split('.');
  if (labels.length < 2 || labels.any((l) => l.isEmpty)) return false;
  bool numericLabel(String l) =>
      RegExp(r'^(0[xX][0-9a-fA-F]+|\d+)$').hasMatch(l);
  if (labels.every(numericLabel)) return false; // any IP spelling
  if (numericLabel(labels.last)) return false;
  return true;
}

/// Constant-shape checksum check: expected sha256 hex (64) vs
/// actual; case-insensitive, length-checked first.
bool checksumMatches(String? expectedHex, String actualHex) {
  if (expectedHex == null) return true; // nothing to verify against
  final e = expectedHex.trim().toLowerCase();
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(e)) return false;
  return e == actualHex.trim().toLowerCase();
}

/// Resumable-upload plan: given total size, chunk size and the
/// set of chunk indexes the server already acked, the exact
/// byte ranges still to send. Retries resume, never restart a
/// 500 MB upload from zero; acked chunks are never re-sent.
List<({int index, int start, int end})> missingChunks({
  required int totalBytes,
  required int chunkBytes,
  required Set<int> acked,
}) {
  if (totalBytes <= 0 || chunkBytes <= 0) return const [];
  final count = (totalBytes + chunkBytes - 1) ~/ chunkBytes;
  return [
    for (var i = 0; i < count; i++)
      if (!acked.contains(i))
        (
          index: i,
          start: i * chunkBytes,
          end: (i + 1) * chunkBytes > totalBytes
              ? totalBytes
              : (i + 1) * chunkBytes,
        ),
  ];
}

/// Upload session fingerprint: resuming a DIFFERENT file under a
/// saved session must be impossible (size + sha256 must match).
bool uploadSessionMatches({
  required int savedSize,
  required String? savedSha256,
  required int size,
  required String sha256,
}) =>
    savedSize == size &&
    savedSha256 != null &&
    checksumMatches(savedSha256, sha256);

// -------------------------------------------------------------- authz
enum RoomRole { creator, admin, member, outsider }

/// Client-side authz mirror (server enforces its own list).
/// Cap: 5,000 members; existing members are never locked out,
/// only NEW joins/publishes past the cap are refused.
const groupMemberCap = 5000;

bool canJoinGroup({required int memberCount, required bool alreadyMember}) =>
    alreadyMember || memberCount < groupMemberCap;

bool canAdminAction(RoomRole role) =>
    role == RoomRole.creator || role == RoomRole.admin;

bool canDeleteForEveryone({required RoomRole role, required bool mine}) =>
    mine || canAdminAction(role);

bool canChangeGroupIdentity(RoomRole role) => role != RoomRole.outsider;

// ------------------------------------------------------------ spoiler
/// Spoiler segments: `||hidden||` (Discord-style). Unclosed `||`
/// stays literal; empty spoilers stay literal. UI blurs hidden
/// segments until tapped; previews/digests must use
/// [spoilerSafeText] so a spoiler never leaks via notification.
List<({String text, bool spoiler})> parseSpoilers(String body) {
  final out = <({String text, bool spoiler})>[];
  var rest = body;
  while (true) {
    final open = rest.indexOf('||');
    if (open < 0) break;
    final close = rest.indexOf('||', open + 2);
    if (close < 0 || close == open + 2) break;
    if (open > 0) out.add((text: rest.substring(0, open), spoiler: false));
    out.add((text: rest.substring(open + 2, close), spoiler: true));
    rest = rest.substring(close + 2);
  }
  if (rest.isNotEmpty) out.add((text: rest, spoiler: false));
  if (out.isEmpty) out.add((text: body, spoiler: false));
  return out;
}

String spoilerSafeText(String body) =>
    parseSpoilers(body).map((s) => s.spoiler ? '▓▓▓ spoiler' : s.text).join();

// ----------------------------------------------------------- checklist
class ChecklistItem {
  const ChecklistItem({required this.text, required this.done, this.assignee});
  final String text;
  final bool done;
  final String? assignee; // @username without @
}

/// Checklist/task message = markdown task lines. Human-readable
/// on every client (web included), parseable here:
///   - [ ] Buy tickets @sahil2
///   - [x] Book hall
/// A message is a checklist when >=1 task line and task lines are
/// the majority of non-empty lines (a stray "- [ ]" in prose is
/// just prose).
List<ChecklistItem>? parseChecklist(String body) {
  final lines = body.split('\n').where((l) => l.trim().isNotEmpty).toList();
  if (lines.isEmpty) return null;
  final re = RegExp(r'^\s*[-*]\s*\[([ xX])\]\s+(.+)$');
  final items = <ChecklistItem>[];
  for (final line in lines) {
    final m = re.firstMatch(line);
    if (m == null) continue;
    var text = m.group(2)!.trim();
    String? assignee;
    final am = RegExp(r'\s@([a-z0-9_]{3,30})\s*$').firstMatch(text);
    if (am != null) {
      assignee = am.group(1);
      text = text.substring(0, am.start).trim();
    }
    if (text.isEmpty) continue;
    items.add(
      ChecklistItem(
        text: text.length > 200 ? text.substring(0, 200) : text,
        done: m.group(1)!.toLowerCase() == 'x',
        assignee: assignee,
      ),
    );
  }
  if (items.isEmpty || items.length * 2 <= lines.length) return null;
  return items.take(50).toList();
}

String renderChecklist(List<ChecklistItem> items) => items
    .map(
      (i) =>
          '- [${i.done ? 'x' : ' '}] ${i.text}'
          '${i.assignee == null ? '' : ' @${i.assignee}'}',
    )
    .join('\n');

/// Toggle item [index]; returns the new body, or null when the
/// body is not a checklist / index out of range.
String? toggleChecklistItem(String body, int index) {
  final items = parseChecklist(body);
  if (items == null || index < 0 || index >= items.length) return null;
  final next = [...items];
  final it = next[index];
  next[index] = ChecklistItem(
    text: it.text,
    done: !it.done,
    assignee: it.assignee,
  );
  return renderChecklist(next);
}

// ---------------------------------------------------------- forwarding
/// Forwarding guardrails: locked/deleted/view-once/disappearing
/// content never forwards; polls forward as a fresh question
/// only via re-create (votes never carry); a watermark note
/// records provenance without exposing the original chat id.
({bool allowed, String reason}) forwardGuard(Message m) {
  if (m.deleted) return (allowed: false, reason: 'Message was deleted.');
  if (m.locked) {
    return (
      allowed: false,
      reason: 'This message is still receiving and cannot be forwarded yet.',
    );
  }
  if (m.viewOnce) {
    return (allowed: false, reason: 'View-once messages cannot be forwarded.');
  }
  if (m.expiresAt != null) {
    return (
      allowed: false,
      reason: 'Disappearing messages cannot be forwarded.',
    );
  }
  if (m.isPoll) {
    return (
      allowed: false,
      reason: 'Polls cannot be forwarded — create a new poll instead.',
    );
  }
  return (allowed: true, reason: '');
}

const forwardWatermark = '↪ Forwarded';

/// Body for a forward: watermark once (re-forwarding does not
/// stack watermarks), spoiler preserved, original sender named
/// only when [nameSender] (privacy: default off for DMs).
String forwardedBody(Message m, {bool nameSender = false}) {
  var body = m.body.trim();
  if (body.startsWith(forwardWatermark)) {
    body = body.substring(forwardWatermark.length).trimLeft();
    body = body.replaceFirst(RegExp(r'^from [^\n]*\n?'), '').trimLeft();
  }
  final note = nameSender && m.sender.isNotEmpty
      ? '$forwardWatermark from ${m.sender}'
      : forwardWatermark;
  return body.isEmpty ? note : '$note\n$body';
}

// --------------------------------------------------------- reply chain
/// Walk replyTo links from [start] through [byId], oldest first.
/// Cycle- and depth-guarded (hostile reply loops cannot hang UI).
List<Message> replyChain(
  Message start,
  Map<String, Message> byId, {
  int maxDepth = 20,
}) {
  final chain = <Message>[start];
  final seen = <String>{start.id};
  var cur = start;
  while (cur.replyToId != null && chain.length < maxDepth) {
    final parent = byId[cur.replyToId];
    if (parent == null || !seen.add(parent.id)) break;
    chain.add(parent);
    cur = parent;
  }
  return chain.reversed.toList();
}

// -------------------------------------------------------- catch-up
class CatchUpDigest {
  const CatchUpDigest({
    required this.pinned,
    required this.mentions,
    required this.openPolls,
    required this.openTasks,
    required this.totalNew,
  });
  final List<Message> pinned;
  final List<Message> mentions;
  final List<Message> openPolls;
  final List<Message> openTasks;
  final int totalNew;
  bool get isEmpty =>
      pinned.isEmpty &&
      mentions.isEmpty &&
      openPolls.isEmpty &&
      openTasks.isEmpty;
}

/// "While you were away": pinned + @mentions of me + still-open
/// polls + open checklist tasks, from messages after [sinceMs].
/// Spoiler-safe snippets are the caller's job (spoilerSafeText).
CatchUpDigest catchUpDigest(
  List<Message> messages, {
  required int sinceMs,
  required int nowMs,
  String? myUsername,
  String? myName,
  int cap = 20,
}) {
  final fresh =
      messages
          .where((m) => !m.deleted && !m.mine && m.createdAt > sinceMs)
          .toList()
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  bool mentionsMe(Message m) {
    final body = m.body.toLowerCase();
    if (body.contains('@all') || body.contains('@everyone')) return true;
    if (myUsername != null &&
        myUsername.isNotEmpty &&
        body.contains('@${myUsername.toLowerCase()}')) {
      return true;
    }
    if (myName != null &&
        myName.isNotEmpty &&
        body.contains('@${myName.toLowerCase()}')) {
      return true;
    }
    final items = parseChecklist(m.body);
    return items != null &&
        myUsername != null &&
        items.any((i) => !i.done && i.assignee == myUsername.toLowerCase());
  }

  return CatchUpDigest(
    pinned: fresh.where((m) => m.pinned).take(cap).toList(),
    mentions: fresh.where(mentionsMe).take(cap).toList(),
    openPolls: fresh
        .where((m) => m.isPoll && !m.poll!.endedAtTime(nowMs))
        .take(cap)
        .toList(),
    openTasks: fresh
        .where((m) {
          final items = parseChecklist(m.body);
          return items != null && items.any((i) => !i.done);
        })
        .take(cap)
        .toList(),
    totalNew: fresh.length,
  );
}

// -------------------------------------------------------- timed poll
/// Human countdown for a timed poll; null when untimed/ended.
String? pollCountdown(PollData poll, int nowMs) {
  if (poll.endAt <= 0) return null;
  final left = poll.endAt - nowMs;
  if (left <= 0 || poll.ended) return 'Poll ended';
  final mins = (left / 60000).ceil();
  if (mins < 60) return 'Ends in $mins min';
  final hours = (mins / 60).ceil();
  if (hours < 24) return 'Ends in $hours h';
  return 'Ends in ${(hours / 24).ceil()} d';
}

// ------------------------------------------------------- smart search
class SmartQuery {
  const SmartQuery({
    required this.terms,
    this.from,
    this.hasMedia = false,
    this.hasLink = false,
    this.hasPoll = false,
    this.pinnedOnly = false,
    this.starredOnly = false,
    this.beforeMs,
    this.afterMs,
  });
  final List<String> terms;
  final String? from;
  final bool hasMedia;
  final bool hasLink;
  final bool hasPoll;
  final bool pinnedOnly;
  final bool starredOnly;
  final int? beforeMs;
  final int? afterMs;
}

/// Parse `from:sahil has:media|link|poll is:pinned|starred
/// before:2026-12-01 after:2026-11-01 free terms…`.
/// Unknown `x:y` tokens stay free terms (never silently dropped).
SmartQuery parseSmartQuery(String raw) {
  final terms = <String>[];
  String? from;
  var hasMedia = false, hasLink = false, hasPoll = false;
  var pinnedOnly = false, starredOnly = false;
  int? beforeMs, afterMs;
  int? parseDate(String v) {
    final d = DateTime.tryParse(v);
    return d?.millisecondsSinceEpoch;
  }

  for (final tok in raw.trim().split(RegExp(r'\s+'))) {
    if (tok.isEmpty) continue;
    final lower = tok.toLowerCase();
    if (lower.startsWith('from:') && tok.length > 5) {
      from = tok.substring(5).replaceFirst('@', '').toLowerCase();
    } else if (lower == 'has:media' || lower == 'has:file') {
      hasMedia = true;
    } else if (lower == 'has:link') {
      hasLink = true;
    } else if (lower == 'has:poll') {
      hasPoll = true;
    } else if (lower == 'is:pinned') {
      pinnedOnly = true;
    } else if (lower == 'is:starred') {
      starredOnly = true;
    } else if (lower.startsWith('before:')) {
      beforeMs = parseDate(tok.substring(7)) ?? beforeMs;
      if (beforeMs == null) terms.add(tok);
    } else if (lower.startsWith('after:')) {
      afterMs = parseDate(tok.substring(6)) ?? afterMs;
      if (afterMs == null) terms.add(tok);
    } else {
      terms.add(lower);
    }
  }
  return SmartQuery(
    terms: terms,
    from: from,
    hasMedia: hasMedia,
    hasLink: hasLink,
    hasPoll: hasPoll,
    pinnedOnly: pinnedOnly,
    starredOnly: starredOnly,
    beforeMs: beforeMs,
    afterMs: afterMs,
  );
}

bool smartMatches(Message m, SmartQuery q) {
  if (m.deleted || m.locked || m.viewOnce || m.expiresAt != null) return false;
  if (q.from != null && m.sender.toLowerCase() != q.from) return false;
  if (q.hasMedia && !m.hasMedia) return false;
  if (q.hasPoll && !m.isPoll) return false;
  if (q.pinnedOnly && !m.pinned) return false;
  if (q.starredOnly && !m.starred) return false;
  if (q.beforeMs != null && m.createdAt >= q.beforeMs!) return false;
  if (q.afterMs != null && m.createdAt < q.afterMs!) return false;
  final hay = '${m.body} ${m.sender} ${m.mediaName ?? ''}'.toLowerCase();
  if (q.hasLink && !RegExp(r'https?://').hasMatch(hay)) return false;
  return q.terms.every(hay.contains);
}

/// Ranked local search: newest first, exact-phrase bonus,
/// capped. Runs on-device only — message text never leaves the
/// phone for search (E2EE stays intact).
List<Message> smartSearch(List<Message> messages, String raw, {int cap = 100}) {
  final q = parseSmartQuery(raw);
  final phrase = q.terms.join(' ');
  final hits = messages.where((m) => smartMatches(m, q)).toList();
  hits.sort((a, b) {
    final pa = phrase.isNotEmpty && a.body.toLowerCase().contains(phrase)
        ? 1
        : 0;
    final pb = phrase.isNotEmpty && b.body.toLowerCase().contains(phrase)
        ? 1
        : 0;
    if (pa != pb) return pb - pa;
    return b.createdAt.compareTo(a.createdAt);
  });
  return hits.take(cap).toList();
}
