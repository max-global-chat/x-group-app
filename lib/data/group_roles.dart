import 'group_meta.dart';

/// Group roles / moderation protocol (native-first, PWA-safe).
///
/// Roles ride signed group meta as `roles` + `rolesTs`/`rolesBy`
/// (actor-proof bound like admins/safety — see
/// [GroupMetaProtocol.valueFields]). The legacy `admins` list is
/// kept in sync as owner + co-admins so PWA clients keep working;
/// moderators are native-only (not mirrored into `admins`, so a
/// PWA client never grants them full admin powers). A group with
/// no `roles` field derives roles from `admins`: first admin is
/// owner, the rest co-admins — exactly the pre-roles meaning.
///
/// Honest limit (same as admins): identity is per-device and
/// there is no server roster, so this is a signed honest-client
/// model. A modified client can ignore it locally; honest
/// clients enforce it in the UI *and* when applying events
/// (meta, messages, deletes), which is what stops abuse from
/// reaching everyone else's phone.
enum GroupRole { owner, coAdmin, moderator, member }

extension GroupRoleX on GroupRole {
  String get wire => switch (this) {
    GroupRole.owner => 'owner',
    GroupRole.coAdmin => 'co-admin',
    GroupRole.moderator => 'moderator',
    GroupRole.member => 'member',
  };
  String get label => switch (this) {
    GroupRole.owner => 'Owner',
    GroupRole.coAdmin => 'Co-admin',
    GroupRole.moderator => 'Moderator',
    GroupRole.member => 'Member',
  };

  /// Higher outranks lower. Nobody acts on an equal-or-higher
  /// rank except the owner (and owner transfer is owner-only).
  int get rank => switch (this) {
    GroupRole.owner => 3,
    GroupRole.coAdmin => 2,
    GroupRole.moderator => 1,
    GroupRole.member => 0,
  };
  bool get isPrivileged => rank >= 1;
  bool get isAdminTier => rank >= 2;

  static GroupRole parse(Object? value) => switch (value) {
    'owner' => GroupRole.owner,
    'co-admin' || 'coadmin' || 'admin' => GroupRole.coAdmin,
    'moderator' || 'mod' => GroupRole.moderator,
    _ => GroupRole.member,
  };
}

/// Granular permissions. A role grants a default set; an entry
/// may carry an explicit `perms` list that *replaces* the
/// defaults (co-admin customisation), except the owner who
/// always has everything and a member who never gains
/// moderation powers through a stale perms list.
abstract final class GroupPerm {
  static const manageRoles = 'manageRoles';
  static const manageGroup = 'manageGroup'; // slow/announce/timer/info lock
  static const manageTopics = 'manageTopics';
  static const manageAutomod = 'manageAutomod';
  static const deleteMessages = 'deleteMessages';
  static const removeMembers = 'removeMembers';
  static const banMembers = 'banMembers';
  static const approveMembers = 'approveMembers';
  static const approveHeld = 'approveHeld';
  static const pinMessages = 'pinMessages';
  static const mentionAll = 'mentionAll'; // @all and @admin
  static const viewAudit = 'viewAudit';

  static const all = [
    manageRoles,
    manageGroup,
    manageTopics,
    manageAutomod,
    deleteMessages,
    removeMembers,
    banMembers,
    approveMembers,
    approveHeld,
    pinMessages,
    mentionAll,
    viewAudit,
  ];

  static const labels = {
    manageRoles: 'Manage roles',
    manageGroup: 'Group settings (slow mode, announcement, timer)',
    manageTopics: 'Manage topics',
    manageAutomod: 'Manage auto-moderation',
    deleteMessages: 'Delete messages for everyone',
    removeMembers: 'Remove members',
    banMembers: 'Ban / unban members',
    approveMembers: 'Approve join requests',
    approveHeld: 'Approve held messages',
    pinMessages: 'Pin messages',
    mentionAll: 'Use @all / @admin',
    viewAudit: 'View audit log',
  };

  static Set<String> defaultsFor(GroupRole role) => switch (role) {
    GroupRole.owner => all.toSet(),
    GroupRole.coAdmin => all.toSet(),
    GroupRole.moderator => {
      deleteMessages,
      approveMembers,
      approveHeld,
      pinMessages,
      mentionAll,
      viewAudit,
    },
    GroupRole.member => const {},
  };
}

class RoleEntry {
  const RoleEntry({
    required this.id,
    required this.name,
    required this.role,
    this.perms,
    this.grantedBy = '',
    this.at = 0,
  });
  final String id;
  final String name;
  final GroupRole role;

  /// Null = role defaults. Non-null replaces defaults
  /// (owner/member ignore it — see [can]).
  final List<String>? perms;
  final String grantedBy;
  final int at;

  bool can(String perm) {
    if (role == GroupRole.owner) return true;
    if (role == GroupRole.member) return false;
    final effective = perms?.toSet() ?? GroupPerm.defaultsFor(role);
    return effective.contains(perm);
  }

  Set<String> get effectivePerms => role == GroupRole.owner
      ? GroupPerm.all.toSet()
      : role == GroupRole.member
      ? const {}
      : (perms?.toSet() ?? GroupPerm.defaultsFor(role));

  RoleEntry copyWith({
    String? name,
    GroupRole? role,
    List<String>? perms,
    bool clearPerms = false,
    String? grantedBy,
    int? at,
  }) => RoleEntry(
    id: id,
    name: name ?? this.name,
    role: role ?? this.role,
    perms: clearPerms ? null : (perms ?? this.perms),
    grantedBy: grantedBy ?? this.grantedBy,
    at: at ?? this.at,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'role': role.wire,
    if (perms != null) 'perms': perms,
    if (grantedBy.isNotEmpty) 'by': grantedBy,
    if (at > 0) 'at': at,
  };

  @override
  bool operator ==(Object other) =>
      other is RoleEntry &&
      other.id == id &&
      other.name == name &&
      other.role == role &&
      other.grantedBy == grantedBy &&
      other.at == at &&
      _listEq(other.perms, perms);
  @override
  int get hashCode =>
      Object.hash(id, name, role, grantedBy, at, perms?.join(','));
}

bool _listEq(List<String>? a, List<String>? b) {
  if (a == null || b == null) return a == b;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

abstract final class GroupRoles {
  /// Hard group-size cap (user decision 8 Dec 2026): no group
  /// may grow past 5,000; a full group's invite stops working,
  /// existing members are never locked out.
  static const maxMembers = GroupCap.maxMembers;

  /// Joins stop being announced above this size (silent join).
  static const silentJoinAbove = 100;

  static const maxRoleEntries = 200;
  static const maxTopics = 100;
  static const maxAuditEntries = 200;

  static bool isFull(int memberCount) => memberCount >= maxMembers;

  /// A *new* member may join only below the cap; someone already
  /// in is never locked out by it.
  static bool canJoin({
    required int memberCount,
    required bool alreadyMember,
  }) => alreadyMember || !isFull(memberCount);

  static bool announceJoin(int memberCount) => memberCount <= silentJoinAbove;

  /// Clean a wire `roles` list: dedupe by id (highest rank
  /// wins), at most one owner (first owner wins, later owners
  /// demote to co-admin), bounded, names/perms sanitised.
  static List<RoleEntry> cleanRoles(Object? value) {
    final byId = <String, RoleEntry>{};
    if (value is List) {
      for (final entry in value) {
        if (entry is! Map) continue;
        final id = GroupMetaProtocol.cleanCtl(entry['id'], 128);
        if (id.isEmpty) continue;
        final name = GroupMetaProtocol.cleanCtl(entry['name'], 30).trim();
        List<String>? perms;
        if (entry['perms'] is List) {
          perms = [
            for (final p in entry['perms'] as List)
              if (p is String && GroupPerm.all.contains(p)) p,
          ];
        }
        final atRaw = entry['at'];
        final next = RoleEntry(
          id: id,
          name: name.isEmpty ? 'Someone' : name,
          role: GroupRoleX.parse(entry['role']),
          perms: perms,
          grantedBy: GroupMetaProtocol.cleanCtl(entry['by'], 128),
          at: atRaw is num && atRaw.isFinite && atRaw > 0 ? atRaw.toInt() : 0,
        );
        final old = byId[id];
        if (old == null || next.role.rank > old.role.rank) byId[id] = next;
      }
    }
    final sorted = byId.values.toList()
      ..sort((a, b) => b.role.rank.compareTo(a.role.rank));
    final out = <RoleEntry>[];
    var ownerSeen = false;
    for (final entry in sorted) {
      if (entry.role == GroupRole.member) continue;
      if (entry.role == GroupRole.owner) {
        if (ownerSeen) {
          out.add(entry.copyWith(role: GroupRole.coAdmin, clearPerms: true));
          continue;
        }
        ownerSeen = true;
      }
      out.add(entry);
      if (out.length >= maxRoleEntries) break;
    }
    out.sort((a, b) {
      final byRank = b.role.rank.compareTo(a.role.rank);
      return byRank != 0
          ? byRank
          : a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return out;
  }

  /// Roles for a meta object, deriving from legacy `admins`
  /// when no usable `roles` field exists (first admin = owner).
  static List<RoleEntry> of(Map<String, dynamic> meta) {
    final roles = cleanRoles(meta['roles']);
    if (roles.isNotEmpty) return roles;
    final admins = GroupMetaProtocol.cleanAdmins(meta['admins']);
    return [
      for (var i = 0; i < admins.length; i++)
        RoleEntry(
          id: admins[i].id,
          name: admins[i].name,
          role: i == 0 ? GroupRole.owner : GroupRole.coAdmin,
        ),
    ];
  }

  static RoleEntry entryOf(Map<String, dynamic> meta, String id) {
    for (final entry in of(meta)) {
      if (entry.id == id) return entry;
    }
    return RoleEntry(id: id, name: '', role: GroupRole.member);
  }

  static GroupRole roleOf(Map<String, dynamic> meta, String id) =>
      entryOf(meta, id).role;

  static bool can(Map<String, dynamic> meta, String id, String perm) =>
      entryOf(meta, id).can(perm);

  /// Legacy `admins` mirror: owner + co-admins only.
  static List<AdminEntry> adminsMirror(List<RoleEntry> roles) => [
    for (final r in roles)
      if (r.role.isAdminTier) AdminEntry(id: r.id, name: r.name),
  ];

  /// May [actor] change [target]'s role to [nextRole]?
  /// - Bootstrap (no roles yet): claim owner for yourself only.
  /// - Owner: anything, including transfer (target becomes
  ///   owner, actor steps down — handled by caller).
  /// - Co-admin with manageRoles: moderator/member changes and
  ///   promoting to co-admin, never touching owner/co-admins.
  /// - Moderators/members: never.
  static bool canSetRole({
    required RoleEntry actor,
    required RoleEntry target,
    required GroupRole nextRole,
    required bool bootstrap,
    required bool targetIsActor,
  }) {
    if (bootstrap) return targetIsActor && nextRole == GroupRole.owner;
    if (actor.role == GroupRole.owner) {
      // Owner stepping down to non-owner with no transfer would
      // leave the group ownerless (caller transfers atomically
      // by promoting the target, not by demoting self alone).
      if (targetIsActor && nextRole != GroupRole.owner) return false;
      return true;
    }
    if (!actor.can(GroupPerm.manageRoles)) return false;
    if (nextRole == GroupRole.owner) return false;
    // Promotion rank: nobody grants a rank above their own
    // (perms-subset validation stops a limited co-admin from
    // minting a full-perm co-admin), and nobody touches an
    // equal/higher-ranked target.
    if (nextRole.rank > actor.role.rank) return false;
    if (target.role.rank >= actor.role.rank) return false;
    return true;
  }

  /// May [actor] remove/ban [target]? Needs the perm and a
  /// strictly higher rank; the owner can never be removed/banned.
  static bool canModerateMember({
    required RoleEntry actor,
    required RoleEntry target,
    required String perm,
  }) {
    if (target.role == GroupRole.owner) return false;
    if (actor.id == target.id) return false;
    return actor.can(perm) && actor.role.rank > target.role.rank;
  }
}

/// One group topic (Telegram-style sub-thread label). Topics
/// ride signed meta `topics` (already actor-bound in the PWA
/// protocol); messages may carry a topic id in future — this
/// build completes topic management + display.
class GroupTopic {
  const GroupTopic({
    required this.id,
    required this.name,
    this.icon = '',
    this.createdBy = '',
    this.at = 0,
    this.archived = false,
  });
  final String id;
  final String name;
  final String icon;
  final String createdBy;
  final int at;
  final bool archived;

  GroupTopic copyWith({String? name, String? icon, bool? archived}) =>
      GroupTopic(
        id: id,
        name: name ?? this.name,
        icon: icon ?? this.icon,
        createdBy: createdBy,
        at: at,
        archived: archived ?? this.archived,
      );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    if (icon.isNotEmpty) 'icon': icon,
    if (createdBy.isNotEmpty) 'by': createdBy,
    if (at > 0) 'at': at,
    if (archived) 'archived': true,
  };
}

abstract final class GroupTopics {
  static const maxNameLength = 64;

  /// Accept both native objects and legacy PWA shapes
  /// (plain strings / {name} maps without ids get a stable
  /// name-derived id so old topics survive a native edit).
  static List<GroupTopic> clean(Object? value) {
    final out = <GroupTopic>[];
    final seen = <String>{};
    if (value is List) {
      for (final entry in value) {
        GroupTopic? topic;
        if (entry is String) {
          final name = _cleanName(entry);
          if (name.isNotEmpty) {
            topic = GroupTopic(id: _legacyId(name), name: name);
          }
        } else if (entry is Map) {
          final name = _cleanName(entry['name']);
          if (name.isEmpty) continue;
          var id = GroupMetaProtocol.cleanCtl(entry['id'], 64);
          if (id.isEmpty) id = _legacyId(name);
          final atRaw = entry['at'];
          topic = GroupTopic(
            id: id,
            name: name,
            icon: GroupMetaProtocol.cleanCtl(entry['icon'], 8),
            createdBy: GroupMetaProtocol.cleanCtl(entry['by'], 128),
            at: atRaw is num && atRaw.isFinite && atRaw > 0 ? atRaw.toInt() : 0,
            archived: entry['archived'] == true,
          );
        }
        if (topic == null || !seen.add(topic.id)) continue;
        out.add(topic);
        if (out.length >= GroupRoles.maxTopics) break;
      }
    }
    return out;
  }

  static String _cleanName(Object? value) {
    final name = GroupMetaProtocol.cleanCtl(value, maxNameLength).trim();
    return name;
  }

  static String _legacyId(String name) =>
      't-${name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-')}';
}

/// One shared audit-log entry. Rides signed meta `audit`
/// (actor-bound, capped, merged by id) so every member's phone
/// converges on the same moderation history; the local
/// member_changes table remains the per-device view.
class AuditEntry {
  const AuditEntry({
    required this.id,
    required this.at,
    required this.actorId,
    required this.actorName,
    required this.action,
    this.targetId = '',
    this.targetName = '',
    this.detail = '',
  });
  final String id;
  final int at;
  final String actorId;
  final String actorName;

  /// role | remove | ban | unban | slow | announcement |
  /// automod | topic | approve | decline | held-approve |
  /// held-reject | delete | timer | safety
  final String action;
  final String targetId;
  final String targetName;
  final String detail;

  String get label {
    final who = actorName.isEmpty ? 'Someone' : actorName;
    final target = targetName.isEmpty ? '' : ' $targetName';
    return switch (action) {
      'role' => '$who set$target to $detail',
      'remove' => '$who removed$target',
      'ban' => '$who banned$target',
      'unban' => '$who unbanned$target',
      'slow' => '$who set slow mode to $detail',
      'announcement' => '$who $detail announcement-only',
      'automod' => '$who updated auto-moderation',
      'topic' => '$who $detail',
      'approve' => '$who approved$target to join',
      'decline' => '$who declined$target',
      'held-approve' => '$who approved a held message$target',
      'held-reject' => '$who rejected a held message$target',
      'delete' => '$who deleted a message$target',
      _ => '$who · $action$target${detail.isEmpty ? '' : ' · $detail'}',
    };
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'at': at,
    'actor': actorId,
    'actorName': actorName,
    'action': action,
    if (targetId.isNotEmpty) 'target': targetId,
    if (targetName.isNotEmpty) 'targetName': targetName,
    if (detail.isNotEmpty) 'detail': detail,
  };
}

abstract final class GroupAudit {
  static List<AuditEntry> clean(Object? value) {
    final byId = <String, AuditEntry>{};
    if (value is List) {
      for (final entry in value) {
        if (entry is! Map) continue;
        final id = GroupMetaProtocol.cleanCtl(entry['id'], 64);
        final atRaw = entry['at'];
        final at = atRaw is num && atRaw.isFinite ? atRaw.toInt() : 0;
        final action = GroupMetaProtocol.cleanCtl(entry['action'], 32);
        if (id.isEmpty || at <= 0 || action.isEmpty) continue;
        byId[id] = AuditEntry(
          id: id,
          at: at,
          actorId: GroupMetaProtocol.cleanCtl(entry['actor'], 128),
          actorName: GroupMetaProtocol.cleanCtl(entry['actorName'], 30).trim(),
          action: action,
          targetId: GroupMetaProtocol.cleanCtl(entry['target'], 128),
          targetName: GroupMetaProtocol.cleanCtl(
            entry['targetName'],
            30,
          ).trim(),
          detail: GroupMetaProtocol.cleanCtl(entry['detail'], 120).trim(),
        );
      }
    }
    final out = byId.values.toList()
      ..sort((a, b) {
        final byAt = a.at.compareTo(b.at);
        return byAt != 0 ? byAt : a.id.compareTo(b.id);
      });
    return out.length <= GroupRoles.maxAuditEntries
        ? out
        : out.sublist(out.length - GroupRoles.maxAuditEntries);
  }

  /// Union by id, newest [GroupRoles.maxAuditEntries] kept.
  static List<AuditEntry> merge(List<AuditEntry> a, List<AuditEntry> b) =>
      clean([...a.map((e) => e.toJson()), ...b.map((e) => e.toJson())]);
}

/// Auto-moderation config, stored inside the signed safety
/// object as `automod` so it inherits safety's actor proof.
/// Keyword list reuses safety `keywords` (PWA field).
class AutomodConfig {
  const AutomodConfig({
    this.enabled = false,
    this.maxPerMinute = 0,
    this.maxLinks = -1,
    this.newMemberMinutes = 0,
    this.newMemberLinks = true,
    this.action = 'hold',
  });

  final bool enabled;

  /// Max messages per member per rolling minute (0 = off).
  final int maxPerMinute;

  /// Max links per message (-1 = off, 0 = no links at all).
  final int maxLinks;

  /// Minutes after first being seen during which a new member's
  /// messages are held (0 = off). Link rule below can apply
  /// for the same window even when holding is off via
  /// [newMemberLinks] with a window set.
  final int newMemberMinutes;
  final bool newMemberLinks;

  /// hold (approve queue) | block (drop / refuse to send)
  final String action;

  bool get hold => action != 'block';

  factory AutomodConfig.fromSafety(Map<String, dynamic> safetyRaw) {
    final raw = safetyRaw['automod'];
    if (raw is! Map) return const AutomodConfig();
    int intOf(String key, int fallback, int lo, int hi) {
      final v = raw[key];
      return v is num && v.isFinite ? v.toInt().clamp(lo, hi) : fallback;
    }

    return AutomodConfig(
      enabled: raw['enabled'] == true,
      maxPerMinute: intOf('maxPerMinute', 0, 0, 120),
      maxLinks: intOf('maxLinks', -1, -1, 50),
      newMemberMinutes: intOf('newMemberMinutes', 0, 0, 10080),
      newMemberLinks: raw['newMemberLinks'] != false,
      action: raw['action'] == 'block' ? 'block' : 'hold',
    );
  }

  Map<String, dynamic> toJson() => {
    'enabled': enabled,
    'maxPerMinute': maxPerMinute,
    'maxLinks': maxLinks,
    'newMemberMinutes': newMemberMinutes,
    'newMemberLinks': newMemberLinks,
    'action': action,
  };

  AutomodConfig copyWith({
    bool? enabled,
    int? maxPerMinute,
    int? maxLinks,
    int? newMemberMinutes,
    bool? newMemberLinks,
    String? action,
  }) => AutomodConfig(
    enabled: enabled ?? this.enabled,
    maxPerMinute: maxPerMinute ?? this.maxPerMinute,
    maxLinks: maxLinks ?? this.maxLinks,
    newMemberMinutes: newMemberMinutes ?? this.newMemberMinutes,
    newMemberLinks: newMemberLinks ?? this.newMemberLinks,
    action: action ?? this.action,
  );
}

enum AutomodVerdict { allow, hold, block }

class AutomodResult {
  const AutomodResult(this.verdict, [this.reason = '']);
  final AutomodVerdict verdict;
  final String reason;
  bool get allowed => verdict == AutomodVerdict.allow;
}

abstract final class Automod {
  static final _linkPattern = RegExp(
    r'(https?://|www\.)[^\s]+|\b[a-z0-9-]+\.(com|net|org|io|dev|app|me|co|in|xyz|top|click|link)\b',
    caseSensitive: false,
  );

  static int linkCount(String text) => _linkPattern.allMatches(text).length;

  static bool mentionsAll(String text) =>
      RegExp(r'(^|\s)@(all|everyone)\b', caseSensitive: false).hasMatch(text);

  static bool mentionsAdmin(String text) =>
      RegExp(r'(^|\s)@admins?\b', caseSensitive: false).hasMatch(text);

  /// Evaluate one message. Privileged roles (owner/co-admin/
  /// moderator) are exempt — moderation tools must not lock
  /// out the moderators. [recentTimestampsMs] are the sender's
  /// other message times in this group; [memberSinceMs] is when
  /// the sender was first seen here (0 = unknown = treat as
  /// new only when the message itself is the first sighting,
  /// signalled by memberSinceMs == messageAtMs from callers).
  static AutomodResult evaluate({
    required AutomodConfig config,
    required List<String> keywords,
    required GroupRole senderRole,
    required String text,
    required int messageAtMs,
    List<int> recentTimestampsMs = const [],
    int memberSinceMs = 0,
  }) {
    if (senderRole.isPrivileged) {
      return const AutomodResult(AutomodVerdict.allow);
    }
    AutomodResult hit(String reason) => AutomodResult(
      config.enabled && config.hold
          ? AutomodVerdict.hold
          : AutomodVerdict.block,
      reason,
    );
    final lower = text.toLowerCase();
    for (final keyword in keywords) {
      final word = keyword.trim().toLowerCase();
      if (word.isNotEmpty && lower.contains(word)) {
        return hit('Blocked word');
      }
    }
    if (!config.enabled) return const AutomodResult(AutomodVerdict.allow);
    if (config.maxPerMinute > 0) {
      final windowStart = messageAtMs - 60000;
      final recent = recentTimestampsMs
          .where((t) => t > windowStart && t <= messageAtMs)
          .length;
      if (recent >= config.maxPerMinute) {
        return hit('Sending too fast');
      }
    }
    final links = linkCount(text);
    if (config.maxLinks >= 0 && links > config.maxLinks) {
      return hit(
        config.maxLinks == 0
            ? 'Links are not allowed here'
            : 'Too many links (max ${config.maxLinks})',
      );
    }
    if (config.newMemberMinutes > 0 && memberSinceMs > 0) {
      final ageMs = messageAtMs - memberSinceMs;
      // Backdated stamps (age < 0) are still new-member traffic.
      if (ageMs < config.newMemberMinutes * 60000) {
        if (config.newMemberLinks && links > 0) {
          return hit('New members cannot post links yet');
        }
        return hit('New member — message needs approval');
      }
    }
    return const AutomodResult(AutomodVerdict.allow);
  }
}

/// Slow mode + announcement send gate (pure; shared by UI
/// pre-check and receiver-side event-apply).
abstract final class SendGate {
  static const slowChoices = [0, 5, 10, 30, 60, 300, 900, 3600];

  static String slowLabel(int sec) => switch (sec) {
    0 => 'Off',
    < 60 => '$sec seconds',
    60 => '1 minute',
    < 3600 => '${sec ~/ 60} minutes',
    _ => '1 hour',
  };

  /// Milliseconds the sender must still wait (0 = may send).
  /// Privileged roles are exempt.
  static int slowWaitMs({
    required int slowSec,
    required GroupRole role,
    required int lastSentAtMs,
    required int nowMs,
  }) {
    if (slowSec <= 0 || role.isPrivileged || lastSentAtMs <= 0) return 0;
    final wait = lastSentAtMs + slowSec * 1000 - nowMs;
    return wait > 0 ? wait : 0;
  }

  static bool announcementBlocks({
    required bool announcementOnly,
    required GroupRole role,
  }) => announcementOnly && !role.isPrivileged;
}

/// Validate a whole roles-list transition at event-apply time:
/// a signed meta from [actorId] may only change entries the
/// actor could change one-by-one (see [GroupRoles.canSetRole]).
/// Unchanged entries always pass. This stops a co-admin
/// smuggling in an owner change inside an otherwise legal edit.
bool validateRoleTransition({
  required List<RoleEntry> before,
  required List<RoleEntry> after,
  required String actorId,
}) {
  final beforeById = {for (final e in before) e.id: e};
  final afterById = {for (final e in after) e.id: e};
  final actor =
      beforeById[actorId] ??
      RoleEntry(id: actorId, name: '', role: GroupRole.member);
  if (before.isEmpty) {
    // Bootstrap: exactly one entry, the actor claiming owner.
    return after.length == 1 &&
        after.first.id == actorId &&
        after.first.role == GroupRole.owner;
  }
  if (actor.role == GroupRole.owner) {
    // Owner may do anything except leave the group ownerless.
    final owners = after.where((e) => e.role == GroupRole.owner).length;
    return owners == 1;
  }
  if (!actor.can(GroupPerm.manageRoles)) return false;
  final ids = {...beforeById.keys, ...afterById.keys};
  for (final id in ids) {
    final oldEntry = beforeById[id];
    final newEntry = afterById[id];
    if (oldEntry == newEntry) continue;
    // Name-only refresh of an existing entry is harmless.
    if (oldEntry != null &&
        newEntry != null &&
        oldEntry.role == newEntry.role &&
        _listEq(oldEntry.perms, newEntry.perms)) {
      continue;
    }
    final target =
        oldEntry ??
        RoleEntry(id: id, name: newEntry?.name ?? '', role: GroupRole.member);
    if (!GroupRoles.canSetRole(
      actor: actor,
      target: target,
      nextRole: newEntry?.role ?? GroupRole.member,
      bootstrap: false,
      targetIsActor: id == actorId,
    )) {
      return false;
    }
    // Perms subset: nobody grants a permission they do not
    // themselves hold (effective perms of the new entry must be
    // a subset of the actor's), whatever the role defaults say.
    if (newEntry != null &&
        !newEntry.effectivePerms.every(actor.effectivePerms.contains)) {
      return false;
    }
  }
  return true;
}

/// Legacy `admins`-list transition validation (groups with no
/// roles field yet; first admin = owner). An existing admin may
/// add/remove admins, but only the first admin (owner) may
/// remove/replace themselves, and the list may never become
/// empty (ownerless) once it existed. Bootstrap (empty before)
/// may claim exactly the actor.
bool validateAdminTransition({
  required List<AdminEntry> before,
  required List<AdminEntry> after,
  required String actorId,
}) {
  if (before.isEmpty) {
    return after.isNotEmpty && after.first.id == actorId;
  }
  if (after.isEmpty) return false; // ownerless forbidden
  if (!before.any((a) => a.id == actorId)) return false;
  final ownerId = before.first.id;
  if (actorId != ownerId && after.first.id != ownerId) return false;
  if (actorId != ownerId && !after.any((a) => a.id == ownerId)) {
    return false;
  }
  return true;
}
