import 'dart:convert';

import 'scale_policy.dart';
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
  };

  static String inviteLink(String roomId) => '$inviteBase$roomId';

  /// Parse a pasted invite: full link, `xgroup://…`, `#g=<id>`,
  /// a go.php preview link (`?g=<id>`), or a bare `gc-…` id.
  /// Returns null for anything that is not a group id — the join
  /// box must never create a phantom group from junk.
  static String? parseInvite(String input) {
    final text = input.trim();
    if (text.isEmpty || text.length > 2048) return null;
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
  });

  factory GroupSafety.fromMeta(Object? value) {
    if (value is! Map) return GroupSafety.empty();
    final raw = Map<String, dynamic>.from(
      value.map((k, v) => MapEntry('$k', v)),
    );
    final safety = GroupSafety(raw);
    raw['approveJoin'] = safety.approveJoin;
    raw['approveSince'] = safety.approveJoin ? safety.approveSince : 0;
    raw['approved'] = cleanDecisions(
      raw['approved'],
      GroupScale.maxExplicitDecisions,
    );
    raw['declined'] = cleanDecisions(
      raw['declined'],
      GroupScale.maxExplicitDeclines,
    );
    safety._resolveOverlap();
    return safety;
  }

  bool get approveJoin => raw['approveJoin'] == true;
  int get approveSince {
    final v = raw['approveSince'];
    return v is num && v.isFinite && v > 0 ? GroupMetaProtocol.clock(v, 0) : 0;
  }

  List<List<dynamic>> get approved =>
      cleanDecisions(raw['approved'], GroupScale.maxExplicitDecisions);
  List<List<dynamic>> get declined =>
      cleanDecisions(raw['declined'], GroupScale.maxExplicitDeclines);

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

  void _resolveOverlap() {
    // Operate on the raw lists directly: the approved/declined
    // getters re-clean+sort on every access, which made decide()
    // O(n^2 log n) over a join queue.
    List<List<dynamic>> rawList(String key) {
      final v = raw[key];
      if (v is! List) return const [];
      return [
        for (final e in v)
          if (e is List && e.length >= 2) e,
      ];
    }

    final approvedList = rawList('approved');
    final declinedList = rawList('declined');
    final approvedAt = {
      for (final e in approvedList) e[0] as String: (e[1] as num).toInt(),
    };
    final declinedAt = {
      for (final e in declinedList) e[0] as String: (e[1] as num).toInt(),
    };
    raw['approved'] = approvedList
        .where((e) => (declinedAt[e[0]] ?? 0) <= (e[1] as num).toInt())
        .toList();
    raw['declined'] = declinedList
        .where((e) => (approvedAt[e[0]] ?? 0) < (e[1] as num).toInt())
        .toList();
  }

  /// Merge decision lists from another safety object (concurrent
  /// admins): per-id latest wins. Returns true when changed.
  bool mergeDecisionsFrom(GroupSafety other) {
    final before = jsonEncode([approved, declined]);
    raw['approved'] = cleanDecisions([
      ...approved,
      ...other.approved,
    ], GroupScale.maxExplicitDecisions);
    raw['declined'] = cleanDecisions([
      ...declined,
      ...other.declined,
    ], GroupScale.maxExplicitDeclines);
    _resolveOverlap();
    return jsonEncode([approved, declined]) != before;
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

  /// approved | waiting | declined for [id] (admins always pass;
  /// caller checks admin first, as the PWA does).
  ///
  /// Epoch grandfathering (scale): [memberSinceMs] is when this
  /// device first saw the member (or, for self, when the group
  /// was joined locally). Someone who was already a member when
  /// approval was switched on ([approveSince]) is approved
  /// without being enumerated in meta — enumerating 100k ids
  /// would make every meta publish megabytes. An explicit
  /// decline after the epoch still wins. Unknown member-since
  /// (0) is NOT grandfathered for peers; callers pass a real
  /// first-seen/join time or rely on the explicit list.
  String stateFor(String id, {int memberSinceMs = 0}) {
    if (!approveJoin) return 'approved';
    final d = decisionFor(id);
    if (d.approvedAt > 0 && d.approvedAt >= d.declinedAt) return 'approved';
    if (d.declinedAt > d.approvedAt) return 'declined';
    if (approveSince > 0 &&
        memberSinceMs > 0 &&
        memberSinceMs <= approveSince) {
      return 'approved';
    }
    return 'waiting';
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
    final key = approve ? 'approved' : 'declined';
    final cap = approve
        ? GroupScale.maxExplicitDecisions
        : GroupScale.maxExplicitDeclines;
    final entry = pub.isEmpty
        ? <dynamic>[id, nowMs]
        : <dynamic>[id, nowMs, pub];
    // Fast path: raw list is already clean (fromMeta/decide keep
    // it so) and this is a fresh id under the cap — append after
    // an O(n) scan instead of re-cleaning/sorting the whole list
    // per decision (an admin working a join queue in a mega
    // group decides hundreds of times).
    final rawList = raw[key];
    if (rawList is List &&
        rawList.length < cap &&
        !rawList.any((e) => e is List && e.isNotEmpty && e[0] == id)) {
      raw[key] = [...rawList, entry];
    } else {
      final list = approve ? approved : declined;
      list.removeWhere((e) => e[0] == id);
      list.add(entry);
      raw[key] = cleanDecisions(list, cap);
    }
    // Overlap only possible when the opposite list is non-empty.
    final opposite = raw[approve ? 'declined' : 'approved'];
    if (opposite is List && opposite.isNotEmpty) _resolveOverlap();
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

  GroupMember copyWith({
    String? name,
    String? username,
    String? code,
    String? country,
    String? pubkey,
    bool? isAdmin,
    int? lastSeen,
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
  /// declined | removed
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
    _ => '$name · $kind',
  };
}
