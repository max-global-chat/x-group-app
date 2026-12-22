import 'dart:convert';

import 'transport/nostr_event.dart';

/// Group meta protocol — byte-compatible with the PWA
/// (publishMeta/applyMeta in index.html).
///
/// The meta object rides MQTT retained on `<room>/meta` (and the
/// Nostr 'meta' channel, not yet wired natively) and is stored
/// verbatim locally so fields this build does not understand
/// (status, wallpaper, welcome, topics, parent, resetAt, e2ee…)
/// are republished untouched instead of being wiped by a native
/// edit. Every field that matters has its OWN clock
/// (nameTs/logoTs/adminsTs/disappearTs/descriptionTs/safetyTs…):
/// a stale republish must never revert a newer field, exactly
/// like the PWA. Admin-gated fields (admins/disappear/safety/…)
/// additionally need the signed `_actorEv` proof binding the
/// actor's device id, the field clock AND a digest of the value
/// (see [GroupMetaProtocol.verifyActor]).

/// Strict group-size policy: 5,000 members maximum, exactly.
/// No larger-group mode exists. Existing members are never
/// locked out; the cap blocks NEW joins/approvals/invites only.
/// Counting is the monotonic meta memberCount (leavers are not
/// tracked, so it over-counts — fail-safe for the cap, same as
/// web). Honest-users enforcement: a modified client can ignore
/// it locally, but honest clients + server push registration
/// refuse to grow a room past the cap.
abstract final class GroupCap {
  static const maxMembers = 5000;
  static const almostFullAt = 4500;

  /// Above this, joins are silent (no join notices/history spam).
  static const silentJoinAbove = 100;

  /// Above this, the mentions-only notification option applies.
  static const smartNotifyAbove = 500;

  /// @all/@admin are admin-only above this many members
  /// (WhatsApp @all rule, same as web canUseAll).
  static const allMentionAdminAbove = 32;

  /// Roster page size for the members list (30–50 band).
  static const memberPageSize = 50;

  static int clampCount(num? raw) {
    if (raw == null || raw.isNaN) return 0;
    final n = raw.toInt();
    return n < 0 ? 0 : (n > maxMembers ? maxMembers : n);
  }

  static bool isFull(int knownCount) => knownCount >= maxMembers;
  static bool isAlmostFull(int knownCount) =>
      knownCount >= almostFullAt && knownCount < maxMembers;

  /// A new person may join only below the cap. Someone already
  /// in the group always may (re-open, restore, second device
  /// sign-in) — the cap never locks existing members out.
  static bool canJoin(int knownCount, {required bool alreadyMember}) =>
      alreadyMember || knownCount < maxMembers;

  static bool silentJoin(int knownCount) => knownCount > silentJoinAbove;

  static bool smartNotifyApplies(int knownCount) =>
      knownCount > smartNotifyAbove;

  /// True when [text] uses @all/@admin and the sender may not:
  /// above 32 members only admins may mention everyone/admins.
  static bool mentionBlocked(
    String text, {
    required int knownCount,
    required bool isAdmin,
  }) {
    if (isAdmin || knownCount <= allMentionAdminAbove) return false;
    return RegExp(
      r'(^|\s)@(all|admin|admins)\b',
      caseSensitive: false,
    ).hasMatch(text);
  }

  /// Does [body] mention me (for mentions-only notifications)?
  /// Matches @username, @display-name, @all and @admin (the last
  /// two only count when the sender was allowed to use them —
  /// the caller passes [senderIsAdmin]).
  static bool mentionsMe(
    String body, {
    String? username,
    String? displayName,
    bool senderIsAdmin = false,
  }) {
    final lower = body.toLowerCase();
    bool has(String token) =>
        token.isNotEmpty &&
        RegExp(
          '(^|\\s)@${RegExp.escape(token.toLowerCase())}\\b',
        ).hasMatch(lower);
    if (has(username ?? '') || has(displayName ?? '')) return true;
    if (senderIsAdmin && (has('all') || has('admin') || has('admins'))) {
      return true;
    }
    return false;
  }
}

abstract final class GroupMetaProtocol {
  static const disappearValues = [0, 86400000, 604800000, 7776000000];
  static const maxNameLength = 40;
  static const maxDescriptionLength = 500;
  static const maxLogoChars = 200000;
  static const maxAdmins = 50;
  static const deleteWindowMs = 2 * 24 * 60 * 60 * 1000;
  static const inviteBase = 'https://x-group.is-a.dev/#g=';

  /// Clock fields whose values are bound into the actor proof
  /// (PWA META_VALUE_FIELDS).
  static const valueFields = {
    'adminsTs': 'admins',
    'disappearTs': 'disappear',
    'safetyTs': 'safety',
    'welcomeTs': 'welcome',
    'topicsTs': 'topics',
    'parentTs': 'parent',
    'resetTs': 'resetAt',
    'memberCountTs': 'memberCount',
    // Native roles/audit: same signed actor-proof binding.
    // PWA clients ignore unknown fields and keep the legacy
    // admins list (owner + co-admins) we mirror alongside.
    'rolesTs': 'roles',
    'auditTs': 'audit',
    // Phase 6 channel flag: signed like other gated fields;
    // older clients ignore it and see an announcement group.
    'channelTs': 'channel',
  };

  static String inviteLink(String roomId) => '$inviteBase$roomId';

  /// Parse a pasted invite: full link, `xgroup://…`, `#g=<id>`,
  /// a go.php preview link (`?g=<id>`), or a bare `gc-…` id.
  /// Returns null for anything that is not a group id — the join
  /// box must never create a phantom group from junk.
  /// Invite expiry (`exp=` unix seconds or ms) when present.
  static int? inviteExpiryMs(String input) {
    final m = RegExp(r'[?&#]exp=(\d{9,16})').firstMatch(input.trim());
    if (m == null) return null;
    final v = int.tryParse(m.group(1)!);
    if (v == null) return null;
    return v < 100000000000 ? v * 1000 : v; // seconds vs ms
  }

  static String? parseInvite(String input, {int? nowMs}) {
    final text = input.trim();
    if (text.isEmpty || text.length > 2048) return null;
    final exp = inviteExpiryMs(text);
    if (exp != null &&
        exp <= (nowMs ?? DateTime.now().millisecondsSinceEpoch)) {
      return null; // expired invite link: never join from it
    }
    final match = RegExp(r'gc-[a-z0-9]{10}').firstMatch(text);
    if (match == null) return null;
    final id = match.group(0)!;
    // A longer base36 run glued to the id is a different (invalid)
    // id, not this one — reject rather than truncating into a
    // group the user did not paste.
    final after = match.end < text.length ? text[match.end] : '';
    if (RegExp(r'[a-z0-9]').hasMatch(after)) return null;
    if (text == id) return id;
    final lower = text.toLowerCase();
    final looksLikeLink =
        lower.contains('#g=') ||
        lower.contains('?g=') ||
        lower.contains('&g=') ||
        lower.startsWith('xgroup://') ||
        lower.contains('x-group.is-a.dev');
    return looksLikeLink ? id : null;
  }

  static String cleanCtl(Object? value, int max) {
    if (value is! String) return '';
    final cleaned = value.replaceAll(
      RegExp(r'[\x00-\x1f\x7f\u200b-\u200f\u202a-\u202e\u2066-\u2069\ufeff]'),
      '',
    );
    return cleaned.length <= max ? cleaned : cleaned.substring(0, max);
  }

  static String cleanName(Object? value) =>
      cleanCtl(value, maxNameLength).trim();

  /// PWA validGroupLogo: '' clears, otherwise a jpeg/png/gif/webp
  /// data URL of at most 200k chars. Returns null when invalid
  /// (ignore the field), '' for an explicit clear.
  static String? validLogo(Object? value) {
    if (value == null) return null;
    if (value is! String) return null;
    if (value.isEmpty) return '';
    if (value.length > maxLogoChars) return null;
    final ok = RegExp(
      r'^data:image/(jpeg|png|gif|webp);base64,[A-Za-z0-9+/=]+$',
    ).hasMatch(value);
    return ok ? value : null;
  }

  /// A meta clock: finite number, capped at now+5min so a forged
  /// far-future clock cannot poison a field forever (PWA metaClock).
  static int clock(Object? value, int fallback, {int? nowMs}) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final n = value is num && value.isFinite ? value.toInt() : fallback;
    if (n < 0) return 0;
    final cap = now + 5 * 60 * 1000;
    return n > cap ? cap : n;
  }

  static List<AdminEntry> cleanAdmins(Object? value) {
    final out = <AdminEntry>[];
    final seen = <String>{};
    if (value is List) {
      for (final entry in value) {
        if (entry is! Map) continue;
        final id = entry['id'];
        if (id is! String || id.isEmpty || !seen.add(id)) continue;
        final name = cleanCtl(entry['name'], 30).trim();
        out.add(AdminEntry(id: id, name: name.isEmpty ? 'Someone' : name));
        if (out.length >= maxAdmins) break;
      }
    }
    return out;
  }

  /// Description object {text, by, byName, at, ts} (PWA
  /// cleanDescription). A description without a set time has no
  /// clock to judge and is not shown.
  static GroupDescription? cleanDescription(Object? value) {
    if (value is! Map) return null;
    final text = value['text'];
    if (text is! String || text.trim().isEmpty) return null;
    final at = value['at'];
    if (at is! num || !at.isFinite || at <= 0) return null;
    final ts = value['ts'];
    final byName = cleanCtl(value['byName'], 30).trim();
    return GroupDescription(
      text: text.trim().length <= maxDescriptionLength
          ? text.trim()
          : text.trim().substring(0, maxDescriptionLength),
      by: value['by'] is String ? value['by'] as String : '',
      byName: byName.isEmpty ? 'Someone' : byName,
      at: at.toInt(),
      ts: ts is num && ts.isFinite ? ts.toInt() : at.toInt(),
    );
  }

  /// JSON with sorted keys, mirroring PWA metaStableStringify so
  /// signer and receiver digests of the same value agree.
  static String stableStringify(Object? value) {
    if (value == null || value is num || value is bool || value is String) {
      return jsonEncode(value);
    }
    if (value is List) {
      return '[${value.map(stableStringify).join(',')}]';
    }
    if (value is Map) {
      final keys = value.keys.map((k) => '$k').toList()..sort();
      final parts = [
        for (final k in keys)
          if (value[k] != null || value.containsKey(k))
            '${jsonEncode(k)}:${stableStringify(value[k])}',
      ];
      return '{${parts.join(',')}}';
    }
    return jsonEncode('$value');
  }

  /// SHA-256 digest of a gated field's value, computed exactly
  /// like the PWA: the Nostr event hash of a synthetic kind-1
  /// event with zero pubkey, tags [['c','meta-val']] and content
  /// clockField + newline + stableStringify(value).
  static Future<String> valueDigest(
    Map<String, dynamic> meta,
    String clockField,
  ) async {
    final field = valueFields[clockField];
    if (field == null || !meta.containsKey(field)) return '';
    return NostrEvent.computeId(
      pubkey: '0' * 64,
      createdAt: 0,
      kind: 1,
      tags: const [
        ['c', 'meta-val'],
      ],
      content: '$clockField\n${stableStringify(meta[field])}',
    );
  }

  /// Attach `_actorEv`: a signed kind-1 event (tags g=room,
  /// c=meta-actor) naming my device id, every gated clock and a
  /// digest of every gated value present. Same shape as PWA
  /// E2EE.signMetaActor.
  static Future<Map<String, dynamic>> signActor({
    required List<int> secret,
    required String roomId,
    required String deviceId,
    required Map<String, dynamic> meta,
    int? nowMs,
  }) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final vals = <String, String>{};
    for (final clockField in valueFields.keys) {
      final digest = await valueDigest(meta, clockField);
      if (digest.isNotEmpty) vals[clockField] = digest;
    }
    final content = <String, dynamic>{
      'type': 'meta-actor',
      'room': roomId,
      'deviceId': deviceId,
      'ts': now,
      for (final clockField in valueFields.keys) clockField: meta[clockField],
      'vals': vals,
    };
    final event = await NostrEvent.sign(
      secret: secret,
      kind: 1,
      tags: [
        ['g', roomId],
        ['c', 'meta-actor'],
      ],
      content: jsonEncode(content),
      createdAtSeconds: now ~/ 1000,
    );
    return event.toJson();
  }

  /// Verify the actor proof for one gated field. [boundDeviceId]
  /// maps a pubkey to the device id its signed key bundle names
  /// ('' when unknown). This build has no key bundles yet (E2EE
  /// slice), so callers pass what members_seen has learned from
  /// signed messages/join requests; [requireBound] false is only
  /// for the empty-admin bootstrap claim. My own echo is accepted
  /// via [myPubkey]/[myDeviceId], mirroring the PWA.
  static Future<bool> verifyActor(
    Map<String, dynamic> meta, {
    required String actorId,
    required String clockField,
    required String roomId,
    required bool requireBound,
    required String Function(String pubkey) boundDeviceId,
    String? myPubkey,
    String? myDeviceId,
  }) async {
    if (actorId.isEmpty) return false;
    final event = NostrEvent.tryParse(meta['_actorEv']);
    if (event == null) return false;
    if (!await event.verify()) return false;
    Object? decoded;
    try {
      decoded = jsonDecode(event.content);
    } catch (_) {
      return false;
    }
    if (decoded is! Map) return false;
    if (decoded['type'] != 'meta-actor' || decoded['deviceId'] != actorId) {
      return false;
    }
    final room = decoded['room'];
    if (room is String && room.isNotEmpty && room != roomId) return false;
    if (decoded[clockField] != meta[clockField]) return false;
    final digest = await valueDigest(meta, clockField);
    final vals = decoded['vals'];
    if (digest.isEmpty || vals is! Map || vals[clockField] != digest) {
      return false;
    }
    if (!requireBound) return true;
    if (boundDeviceId(event.pubkey) == actorId) return true;
    return myPubkey != null &&
        event.pubkey == myPubkey &&
        actorId == myDeviceId;
  }

  /// Signed-actor check without a value digest, for info fields
  /// (name/logo/description) the web protocol does not digest:
  /// proof must be a fresh signed meta-actor event naming
  /// [actorId] for this room, and that pubkey must be BOUND to
  /// the device id (signed bundle / joinreq pin), or be me.
  static Future<bool> verifyActorBound(
    Map<String, dynamic> meta, {
    required String actorId,
    required String roomId,
    required String Function(String pubkey) boundDeviceId,
    String? myPubkey,
    String? myDeviceId,
    int? nowMs,
  }) async {
    if (actorId.isEmpty) return false;
    final event = NostrEvent.tryParse(meta['_actorEv']);
    if (event == null || !await event.verify()) return false;
    Object? decoded;
    try {
      decoded = jsonDecode(event.content);
    } catch (_) {
      return false;
    }
    if (decoded is! Map ||
        decoded['type'] != 'meta-actor' ||
        decoded['deviceId'] != actorId) {
      return false;
    }
    final room = decoded['room'];
    if (room is String && room.isNotEmpty && room != roomId) return false;
    final ts = decoded['ts'];
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    if (ts is num && (ts.toInt() - now).abs() > 7 * 24 * 3600 * 1000) {
      return false;
    }
    if (boundDeviceId(event.pubkey) == actorId) return true;
    return myPubkey != null &&
        event.pubkey == myPubkey &&
        actorId == myDeviceId;
  }

  static String disappearLabel(int ms) => switch (ms) {
    86400000 => '24 hours',
    604800000 => '7 days',
    7776000000 => '90 days',
    _ => 'Off',
  };

  /// Country code -> flag emoji (regional indicators). Display
  /// only; unknown/short codes render as the code itself.
  static String flagFor(String country) {
    final code = country.trim().toUpperCase();
    if (!RegExp(r'^[A-Z]{2}$').hasMatch(code)) return code;
    return String.fromCharCodes(
      code.codeUnits.map((c) => 0x1F1E6 + (c - 0x41)),
    );
  }

  /// Delete-for-everyone eligibility (WhatsApp/PWA): author or
  /// group admin, within ~2 days of the message.
  static bool canDeleteForEveryone({
    required bool mine,
    required bool iAmAdmin,
    required int messageAtMs,
    required int nowMs,
    bool alreadyDeleted = false,
  }) {
    if (alreadyDeleted) return false;
    if (!mine && !iAmAdmin) return false;
    return nowMs - messageAtMs <= deleteWindowMs;
  }
}

class AdminEntry {
  const AdminEntry({required this.id, required this.name});
  final String id;
  final String name;
  Map<String, dynamic> toJson() => {'id': id, 'name': name};
  @override
  bool operator ==(Object other) =>
      other is AdminEntry && other.id == id && other.name == name;
  @override
  int get hashCode => Object.hash(id, name);
}

class GroupDescription {
  const GroupDescription({
    required this.text,
    required this.by,
    required this.byName,
    required this.at,
    required this.ts,
  });
  final String text;
  final String by;
  final String byName;
  final int at;
  final int ts;
  Map<String, dynamic> toJson() => {
    'text': text,
    'by': by,
    'byName': byName,
    'at': at,
    'ts': ts,
  };
}

/// The safety object, preserving fields this build does not edit
/// (slow mode, announcement, keywords…) verbatim in [raw] so a
/// native approveJoin toggle cannot wipe a PWA admin's settings.
/// Decisions are [id, atMs] or [id, atMs, pubkey] lists (PWA
/// cleanDecisionList); latest decision wins, ties keep approval.
class GroupSafety {
  GroupSafety(this.raw);
  final Map<String, dynamic> raw;

  factory GroupSafety.empty() => GroupSafety({
    'slowSec': 0,
    'slowSince': 0,
    'announcement': false,
    'announcementSince': 0,
    'newMemberHold': false,
    'holdSince': 0,
    'keywords': <String>[],
    'anonQ': false,
    'anonWindows': <dynamic>[],
    'grandfathered': <String, dynamic>{},
    'grandfatherSince': 0,
    'approveJoin': false,
    'approveSince': 0,
    'approved': <dynamic>[],
    'declined': <dynamic>[],
    'reactionsOff': false,
    'removed': <dynamic>[],
    'banned': <dynamic>[],
    'automod': <String, dynamic>{'enabled': false},
  });

  factory GroupSafety.fromMeta(Object? value) {
    if (value is! Map) return GroupSafety.empty();
    final raw = Map<String, dynamic>.from(
      value.map((k, v) => MapEntry('$k', v)),
    );
    final safety = GroupSafety(raw);
    raw['approveJoin'] = safety.approveJoin;
    raw['approveSince'] = safety.approveJoin ? safety.approveSince : 0;
    // Approved/removed/banned are NEVER silently evicted by a
    // cap (evicting a ban unbans; evicting an approval locks a
    // member out). Only signed admins can grow these lists.
    raw['approved'] = cleanDecisions(raw['approved'], 100000);
    raw['declined'] = cleanDecisions(raw['declined'], 500);
    raw['removed'] = cleanDecisions(raw['removed'], 100000);
    raw['banned'] = cleanDecisions(raw['banned'], 100000);
    raw['keywords'] = cleanKeywords(raw['keywords']);
    raw['slowSec'] = safety.slowSec;
    raw['announcement'] = safety.announcementOnly;
    safety._resolveOverlap();
    return safety;
  }

  bool get approveJoin => raw['approveJoin'] == true;
  int get approveSince {
    final v = raw['approveSince'];
    return v is num && v.isFinite && v > 0 ? GroupMetaProtocol.clock(v, 0) : 0;
  }

  List<List<dynamic>> get approved => cleanDecisions(raw['approved'], 100000);
  List<List<dynamic>> get declined => cleanDecisions(raw['declined'], 500);

  static List<List<dynamic>> cleanDecisions(Object? value, int cap) {
    final byId = <String, (int, String)>{};
    if (value is List) {
      for (final entry in value) {
        if (entry is! List || entry.length < 2) continue;
        final id = GroupMetaProtocol.cleanCtl(entry[0], 128);
        final atRaw = entry[1];
        final at = atRaw is num && atRaw.isFinite ? atRaw.toInt() : 0;
        if (id.isEmpty || at <= 0) continue;
        final pub =
            entry.length > 2 &&
                entry[2] is String &&
                RegExp(r'^[0-9a-f]{64}$').hasMatch(entry[2] as String)
            ? entry[2] as String
            : '';
        final existing = byId[id];
        if (existing == null ||
            at > existing.$1 ||
            (at == existing.$1 && pub.isNotEmpty && existing.$2.isEmpty)) {
          byId[id] = (at, pub);
        }
      }
    }
    final out =
        [
          for (final e in byId.entries)
            e.value.$2.isEmpty
                ? <dynamic>[e.key, e.value.$1]
                : <dynamic>[e.key, e.value.$1, e.value.$2],
        ]..sort((a, b) {
          final byAt = (a[1] as int).compareTo(b[1] as int);
          return byAt != 0 ? byAt : (a[0] as String).compareTo(b[0] as String);
        });
    return out.length <= cap ? out : out.sublist(out.length - cap);
  }

  /// Tombstones for cleared decisions: [id, atMs, kind] where
  /// kind is banned|removed|declined|approved. Without them a
  /// merge with a stale safety object resurrects an unban /
  /// re-approval (union merge has no deletion). Latest wins.
  List<List<dynamic>> get tombstones {
    final out = <List<dynamic>>[];
    final rawList = raw['tombstones'];
    if (rawList is List) {
      for (final e in rawList) {
        if (e is List && e.length >= 3 && e[1] is num) {
          out.add([cleanCtlId(e[0]), (e[1] as num).toInt(), '${e[2]}']);
        }
      }
    }
    return out.where((e) => (e[0] as String).isNotEmpty).toList();
  }

  static String cleanCtlId(Object? v) => GroupMetaProtocol.cleanCtl(v, 128);

  int _tombstoneAt(String id, String kind) {
    var at = 0;
    for (final e in tombstones) {
      if (e[0] == id && e[2] == kind && (e[1] as int) > at) at = e[1] as int;
    }
    return at;
  }

  void _addTombstone(String id, String kind, int nowMs) {
    final list = tombstones
      ..removeWhere((e) => e[0] == id && e[2] == kind)
      ..add([id, nowMs, kind]);
    list.sort((a, b) => (a[1] as int).compareTo(b[1] as int));
    raw['tombstones'] = list.length <= 10000
        ? list
        : list.sublist(list.length - 10000);
  }

  void _applyTombstones() {
    List<List<dynamic>> filter(List<List<dynamic>> list, String kind) => list
        .where((e) => (e[1] as int) > _tombstoneAt(e[0] as String, kind))
        .toList();
    raw['banned'] = filter(banned, 'banned');
    raw['removed'] = filter(removed, 'removed');
    raw['declined'] = filter(declined, 'declined');
    raw['approved'] = filter(approved, 'approved');
  }

  void _resolveOverlap() {
    _applyTombstones();
    final approvedAt = {for (final e in approved) e[0] as String: e[1] as int};
    final declinedAt = {for (final e in declined) e[0] as String: e[1] as int};
    raw['approved'] = approved
        .where((e) => (declinedAt[e[0]] ?? 0) <= (e[1] as int))
        .toList();
    raw['declined'] = declined
        .where((e) => (approvedAt[e[0]] ?? 0) < (e[1] as int))
        .toList();
  }

  /// Merge decision lists from another safety object (concurrent
  /// admins): per-id latest wins. Returns true when changed.
  bool mergeDecisionsFrom(GroupSafety other) {
    final before = jsonEncode([approved, declined, removed, banned]);
    // Tombstones merge first (latest per id+kind) so a stale
    // object's ban cannot resurrect after an unban.
    final mergedTomb = <String, List<dynamic>>{};
    for (final e in [...tombstones, ...other.tombstones]) {
      final key = '${e[0]}|${e[2]}';
      final old = mergedTomb[key];
      if (old == null || (e[1] as int) > (old[1] as int)) {
        mergedTomb[key] = e;
      }
    }
    raw['tombstones'] = mergedTomb.values.toList();
    raw['approved'] = cleanDecisions([...approved, ...other.approved], 100000);
    raw['declined'] = cleanDecisions([...declined, ...other.declined], 500);
    raw['removed'] = cleanDecisions([...removed, ...other.removed], 100000);
    raw['banned'] = cleanDecisions([...banned, ...other.banned], 100000);
    _resolveOverlap();
    return jsonEncode([approved, declined, removed, banned]) != before;
  }

  ({int approvedAt, int declinedAt, String pub}) decisionFor(String id) {
    var approvedAt = 0, declinedAt = 0;
    var pub = '';
    for (final e in approved) {
      if (e[0] == id && (e[1] as int) >= approvedAt) {
        approvedAt = e[1] as int;
        if (e.length > 2) pub = e[2] as String;
      }
    }
    for (final e in declined) {
      if (e[0] == id && (e[1] as int) > declinedAt) declinedAt = e[1] as int;
    }
    return (approvedAt: approvedAt, declinedAt: declinedAt, pub: pub);
  }

  /// How long a decline suppresses a fresh join request.
  /// Admin phones drop requests inside this window
  /// (ingestJoinRequest / pendingRequests use the same value).
  static const declinedRetryAfterMs = 24 * 60 * 60 * 1000;

  /// approved | waiting | declined | removed | banned for [id].
  /// Ban outranks everything and survives approveJoin being off;
  /// removal blocks until the member rejoins after [removedAt]
  /// (caller passes rejoin time via [stateFor]'s joinedAfterMs —
  /// a removal older than their latest join no longer applies).
  /// A decline likewise only blocks the attempt it answered:
  /// a fresh attempt (joinedAfterMs) after the retry window is
  /// 'waiting' again, so a declined person can re-request
  /// instead of being stuck declined forever. Without a fresh
  /// attempt timestamp the decline still stands.
  String stateFor(String id, {int joinedAfterMs = 0}) {
    if (bannedAt(id) > 0) return 'banned';
    final removed = removedAt(id);
    if (removed > 0 && removed >= joinedAfterMs) return 'removed';
    if (!approveJoin) return 'approved';
    final d = decisionFor(id);
    if (d.approvedAt > 0 && d.approvedAt >= d.declinedAt) return 'approved';
    if (d.declinedAt > d.approvedAt) {
      return joinedAfterMs > d.declinedAt + declinedRetryAfterMs
          ? 'waiting'
          : 'declined';
    }
    // Grandfather by epoch: already a member before approval
    // was switched on (joinedAfterMs = first-seen / chat-created
    // time before approveSince), or explicitly grandfathered.
    final gf = raw['grandfathered'];
    if (gf is Map && gf.containsKey(id)) return 'approved';
    if (approveSince > 0 && joinedAfterMs > 0 && joinedAfterMs < approveSince) {
      return 'approved';
    }
    return 'waiting';
  }

  bool get infoLocked =>
      raw['infoLocked'] == true || raw['editInfo'] == 'admins';

  List<List<dynamic>> get removed => cleanDecisions(raw['removed'], 100000);
  List<List<dynamic>> get banned => cleanDecisions(raw['banned'], 100000);

  int _decisionAt(List<List<dynamic>> list, String id) {
    var at = 0;
    for (final e in list) {
      if (e[0] == id && (e[1] as int) > at) at = e[1] as int;
    }
    return at;
  }

  int removedAt(String id) => _decisionAt(removed, id);
  int bannedAt(String id) => _decisionAt(banned, id);
  bool isBanned(String id) => bannedAt(id) > 0;

  void setRemoved(String id, int nowMs) {
    final list = removed..removeWhere((e) => e[0] == id);
    list.add(<dynamic>[id, nowMs]);
    raw['removed'] = cleanDecisions(list, 5000);
  }

  void clearApproved(String id, {int? nowMs}) {
    raw['approved'] = approved.where((e) => e[0] != id).toList();
    _addTombstone(
      id,
      'approved',
      nowMs ?? DateTime.now().millisecondsSinceEpoch,
    );
  }

  void clearRemoved(String id, {int? nowMs}) {
    raw['removed'] = removed.where((e) => e[0] != id).toList();
    _addTombstone(
      id,
      'removed',
      nowMs ?? DateTime.now().millisecondsSinceEpoch,
    );
  }

  void setBanned(String id, int nowMs) {
    final list = banned..removeWhere((e) => e[0] == id);
    list.add(<dynamic>[id, nowMs]);
    raw['banned'] = cleanDecisions(list, 5000);
    setRemoved(id, nowMs);
  }

  void clearBanned(String id, {int? nowMs}) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    raw['banned'] = banned.where((e) => e[0] != id).toList();
    _addTombstone(id, 'banned', now);
    clearRemoved(id, nowMs: now);
  }

  // ---- slow mode / announcement / automod keywords ----

  int get slowSec {
    final v = raw['slowSec'];
    return v is num && v.isFinite ? v.toInt().clamp(0, 86400) : 0;
  }

  int get slowSince {
    final v = raw['slowSince'];
    return v is num && v.isFinite && v > 0 ? GroupMetaProtocol.clock(v, 0) : 0;
  }

  void setSlowSec(int sec, int nowMs) {
    raw['slowSec'] = sec.clamp(0, 86400);
    raw['slowSince'] = sec > 0 ? nowMs : 0;
  }

  bool get announcementOnly => raw['announcement'] == true;

  int get announcementSince {
    final v = raw['announcementSince'];
    return v is num && v.isFinite && v > 0 ? GroupMetaProtocol.clock(v, 0) : 0;
  }

  void setAnnouncementOnly(bool value, int nowMs) {
    raw['announcement'] = value;
    raw['announcementSince'] = value ? nowMs : 0;
  }

  List<String> get keywords => cleanKeywords(raw['keywords']);

  static List<String> cleanKeywords(Object? value) {
    final out = <String>[];
    final seen = <String>{};
    if (value is List) {
      for (final entry in value) {
        final word = GroupMetaProtocol.cleanCtl(entry, 64).trim();
        if (word.isEmpty || !seen.add(word.toLowerCase())) continue;
        out.add(word);
        if (out.length >= 100) break;
      }
    }
    return out;
  }

  void setKeywords(List<String> words) {
    raw['keywords'] = cleanKeywords(words);
  }

  void setApproveJoin(bool value, int nowMs) {
    if (value && !approveJoin) raw['approveSince'] = nowMs;
    if (!value) raw['approveSince'] = 0;
    raw['approveJoin'] = value;
  }

  void decide(
    String id, {
    required bool approve,
    String pub = '',
    required int nowMs,
  }) {
    final list = approve ? approved : declined;
    list.removeWhere((e) => e[0] == id);
    list.add(pub.isEmpty ? <dynamic>[id, nowMs] : <dynamic>[id, nowMs, pub]);
    raw[approve ? 'approved' : 'declined'] = cleanDecisions(
      list,
      approve ? 100000 : 500,
    );
    if (approve) {
      raw['declined'] = declined.where((e) => e[0] != id).toList();
      _addTombstone(id, 'declined', nowMs);
    }
    _resolveOverlap();
  }

  Map<String, dynamic> toJson() => raw;
}

/// One derived group member: self + admins + message senders +
/// members_seen (presence/profile/join-request sightings). There
/// is no server roster — this is everyone this device has seen,
/// which the UI states honestly.
class GroupMember {
  const GroupMember({
    required this.id,
    required this.name,
    this.username,
    this.code,
    this.country = '',
    this.pubkey,
    this.isAdmin = false,
    this.isMe = false,
    this.lastSeen = 0,
    this.role = 'member',
  });
  final String id;
  final String name;
  final String? username;
  final String? code;
  final String country;
  final String? pubkey;
  final bool isAdmin;
  final bool isMe;
  final int lastSeen;

  /// owner | co-admin | moderator | member (wire name).
  final String role;

  GroupMember copyWith({
    String? name,
    String? username,
    String? code,
    String? country,
    String? pubkey,
    bool? isAdmin,
    int? lastSeen,
    String? role,
  }) => GroupMember(
    id: id,
    name: name ?? this.name,
    username: username ?? this.username,
    code: code ?? this.code,
    country: country ?? this.country,
    pubkey: pubkey ?? this.pubkey,
    isAdmin: isAdmin ?? this.isAdmin,
    isMe: isMe,
    lastSeen: lastSeen ?? this.lastSeen,
    role: role ?? this.role,
  );
}

class JoinRequest {
  const JoinRequest({
    required this.chatId,
    required this.memberId,
    required this.pubkey,
    required this.name,
    this.code,
    this.country = '',
    required this.ts,
  });
  final String chatId;
  final String memberId;
  final String pubkey;
  final String name;
  final String? code;
  final String country;
  final int ts;
}

class MemberChange {
  const MemberChange({
    required this.chatId,
    required this.memberId,
    required this.name,
    required this.kind,
    this.byName = '',
    required this.at,
  });

  /// joined | left | admin-added | admin-removed | approved |
  /// declined | removed | banned | unbanned | role | slow |
  /// announcement | automod | topic | held
  final String chatId;
  final String memberId;
  final String name;
  final String kind;
  final String byName;
  final int at;

  String get label => switch (kind) {
    'joined' => '$name joined',
    'left' => '$name left',
    'admin-added' => '$name became an admin',
    'admin-removed' => '$name is no longer an admin',
    'approved' => '$name was approved to join',
    'declined' => '$name was declined',
    'removed' => '$name was removed',
    'banned' => '$name was banned',
    'unbanned' => '$name was unbanned',
    'role' => '$name role changed',
    _ => '$name · $kind',
  };
}
