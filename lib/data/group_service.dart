import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';

import '../core/ids.dart';
import 'api_client.dart';
import 'database.dart';
import 'group_meta.dart';
import 'group_roles.dart';
import 'identity_service.dart';
import 'models.dart';
import 'transport/mqtt_transport.dart';
import 'transport/nostr_event.dart';
import 'transport/secp256k1.dart';

/// Everything Group info renders, loaded in one place.
class GroupInfoData {
  const GroupInfoData({
    required this.chat,
    required this.meta,
    required this.admins,
    required this.safety,
    required this.members,
    required this.pending,
    required this.changes,
    required this.iAmAdmin,
    required this.description,
    this.roles = const [],
    this.topics = const [],
    this.audit = const [],
    this.held = const [],
    this.bannedMembers = const [],
    this.myRole = GroupRole.member,
    this.myId = '',
  });
  final Chat chat;
  final Map<String, dynamic> meta;
  final List<AdminEntry> admins;
  final GroupSafety safety;
  final List<GroupMember> members;
  final List<JoinRequest> pending;
  final List<MemberChange> changes;
  final bool iAmAdmin;
  final GroupDescription? description;
  final List<RoleEntry> roles;
  final List<GroupTopic> topics;
  final List<AuditEntry> audit;
  final List<HeldMessage> held;
  final List<GroupMember> bannedMembers;
  final GroupRole myRole;

  final String myId;
  RoleEntry get myEntry =>
      roles.where((r) => r.id == myId).firstOrNull ??
      RoleEntry(id: myId, name: '', role: myRole);
  bool can(String perm) => myEntry.can(perm);

  int get memberCount {
    final declared = GroupCap.clampCount(meta['memberCount'] as num?);
    final known = declared > members.length ? declared : members.length;
    return GroupCap.clampCount(known);
  }

  bool get isFull => GroupCap.isFull(memberCount);
  bool get isAlmostFull => GroupCap.isAlmostFull(memberCount);
}

/// Group meta / members / join-approval / admin service.
///
/// Wire compatibility with the PWA is the point: same meta object,
/// same per-field clocks, same signed `_actorEv` proof, same
/// MQTT topics (`<room>/meta` retained, `<room>/joinreq`,
/// `<room>/deletes`, `<room>/presence`), same server preview
/// endpoints. Unknown meta fields are preserved verbatim so a
/// native edit never wipes PWA-only settings (welcome, topics…).
///
/// Honest limits (also in docs/GROUP-INFO.md):
/// - The actor proof's device binding is learned from signed
///   messages,
///   presence and join requests in members_seen instead of the
///   PWA's signed bundle. An admin this device has never seen
///   sign anything cannot yet change gated fields here; their
///   name/logo/description still apply.
/// - Meta/joinreq/delete/presence ride MQTT + Nostr relays
///   (slice 8), like the PWA.
/// - Delete-for-everyone in an E2EE room goes out encrypted;
///   plaintext side events are rejected there. The tombstone
///   always applies locally.
class GroupService {
  GroupService({
    required this.db,
    required this.api,
    required this.identity,
    required this.profile,
    required this.mqtt,
    this.onChanged,
  });

  final AppDatabase db;
  final ApiClient api;
  final IdentityService identity;
  final Profile Function() profile;
  final MqttTransport? Function() mqtt;
  final void Function()? onChanged;

  /// Side-event encryption (wired by SyncEngine to Signal
  /// encryptObject): delete-for-everyone goes out as a v2
  /// envelope exactly like the PWA publishEvent path. Null in
  /// tests / pre-E2EE wiring.
  Future<Map<String, dynamic>?> Function(
    String room,
    Map<String, dynamic> object,
  )?
  encryptSideEvent;

  /// Second publish leg (Nostr relays), wired by SyncEngine.
  /// Meta/joinreq/deletes/presence ride MQTT + relays like the
  /// PWA; either leg confirming counts.
  Future<bool> Function(
    String room,
    String channel,
    Map<String, dynamic> object,
  )?
  publishChannel;

  /// Ban/remove hook wired by SyncEngine to crypto purge+rotate.
  Future<void> Function(String room, String memberId, String? pubkey)?
  onMemberRemoved;

  Future<bool> _publish(
    String room,
    Map<String, dynamic> object, {
    required String channel,
    bool retain = false,
  }) async {
    final legs = <Future<bool>>[
      mqtt()?.publish(room, object, channel: channel, retain: retain) ??
          Future.value(false),
      if (publishChannel != null) publishChannel!(room, channel, object),
    ];
    final results = await Future.wait(legs);
    return results.any((ok) => ok);
  }

  String get myId => identity.deviceId ?? '';
  String get myPubkey => identity.publicKeyHex ?? '';

  final Map<String, int> _joinReqPublishedAt = {};
  final Map<String, int> _presencePublishedAt = {};

  // ---- meta load / defaults ----

  Map<String, dynamic> _defaultMeta(Chat chat) => {
    'v': 1,
    'name': chat.title,
    'logo': chat.logo ?? '',
    'nameTs': 0,
    'logoTs': 0,
    'ts': 0,
    'disappear': chat.disappearMs,
    'disappearTs': 0,
    'disappearBy': '',
    'admins': <dynamic>[],
    'adminsTs': 0,
    'adminsBy': '',
    'description': chat.description == null
        ? null
        : {
            'text': chat.description,
            'by': '',
            'byName': 'Someone',
            'at': chat.createdAt,
            'ts': chat.createdAt,
          },
    'descriptionTs': 0,
    'safety': GroupSafety.empty().toJson(),
    'safetyTs': 0,
    'safetyBy': '',
    'memberCount': 0,
    'memberCountTs': 0,
    'memberCountBy': myId,
    'roles': <dynamic>[],
    'rolesTs': 0,
    'rolesBy': '',
    'audit': <dynamic>[],
    'auditTs': 0,
    'auditBy': '',
    'topics': <dynamic>[],
    'topicsTs': 0,
    'topicsBy': '',
    'e2ee': false,
    'e2eeTs': 0,
    'channel': false,
    'channelTs': 0,
    'channelBy': '',
  };

  Future<Map<String, dynamic>> metaFor(String roomId) async {
    final stored = await db.groupMetaJson(roomId);
    if (stored != null) return stored;
    final chat = await db.chat(roomId);
    return _defaultMeta(
      chat ?? Chat(id: roomId, kind: ChatKind.group, title: 'Group'),
    );
  }

  List<AdminEntry> adminsOf(Map<String, dynamic> meta) =>
      GroupMetaProtocol.cleanAdmins(meta['admins']);

  bool isAdmin(Map<String, dynamic> meta, String id) =>
      adminsOf(meta).any((a) => a.id == id);

  Future<bool> iAmAdmin(String roomId) async =>
      isAdmin(await metaFor(roomId), myId);

  List<RoleEntry> rolesOf(Map<String, dynamic> meta) => GroupRoles.of(meta);
  RoleEntry myEntryOf(Map<String, dynamic> meta) =>
      GroupRoles.entryOf(meta, myId);
  bool canOf(Map<String, dynamic> meta, String perm) =>
      GroupRoles.can(meta, myId, perm);

  int memberCountOf(Map<String, dynamic> meta, [int derived = 0]) {
    final declared = (meta['memberCount'] as num?)?.toInt() ?? 0;
    final count = declared > derived ? declared : derived;
    return count.clamp(0, GroupRoles.maxMembers);
  }

  bool isFullMeta(Map<String, dynamic> meta, [int derived = 0]) =>
      GroupRoles.isFull(memberCountOf(meta, derived));

  void _requirePerm(
    Map<String, dynamic> meta,
    String perm, {
    bool bootstrapOk = false,
  }) {
    final roles = rolesOf(meta);
    if (roles.isEmpty && bootstrapOk) return;
    if (!canOf(meta, perm)) {
      throw StateError(
        roles.isEmpty
            ? 'Become the group owner first to change this.'
            : 'Your role does not allow this. Ask the group owner.',
      );
    }
  }

  Future<Map<String, String>> _boundDeviceIds(String roomId) async {
    final rows = await db.membersSeen(roomId);
    return {
      for (final r in rows)
        if (r['pubkey'] is String && (r['pubkey'] as String).isNotEmpty)
          r['pubkey'] as String: r['member_id']! as String,
    };
  }

  Future<bool> _verify(
    Map<String, dynamic> meta, {
    required String roomId,
    required String actorId,
    required String clockField,
    required bool requireBound,
  }) async {
    final bound = await _boundDeviceIds(roomId);
    return GroupMetaProtocol.verifyActor(
      meta,
      actorId: actorId,
      clockField: clockField,
      roomId: roomId,
      requireBound: requireBound,
      boundDeviceId: (pub) => bound[pub] ?? '',
      myPubkey: myPubkey,
      myDeviceId: myId,
    );
  }

  // ---- apply incoming meta (PWA applyMeta, per-field clocks) ----

  /// Apply one incoming meta object. Returns true when anything
  /// visible changed. Gated fields follow the PWA rules exactly:
  /// admins bootstrap-or-admin+proof, timer admin+proof once
  /// admins exist, safety admin+proof always.
  /// Info edits (name/logo/description): bound member only.
  /// With privileged roles present an unsigned/unbound edit is
  /// rejected (outsider defacement); infoLocked groups also
  /// need manageGroup. Bootstrap groups (no roles/admins yet)
  /// accept the creator's first meta.
  Future<bool> _infoEditAllowed(
    String roomId,
    Map<String, dynamic> meta,
    Map<String, dynamic> data,
    String byId,
  ) async {
    final roles = rolesOf(meta);
    final safety = GroupSafety.fromMeta(meta['safety']);
    if (roles.isEmpty && adminsOf(meta).isEmpty) return true;
    if (byId.isEmpty) return false;
    if (safety.stateFor(byId) == 'banned' ||
        safety.stateFor(byId) == 'removed') {
      return false;
    }
    if (safety.approveJoin &&
        safety.stateFor(byId) == 'waiting' &&
        !GroupRoles.roleOf(meta, byId).isPrivileged) {
      return false;
    }
    if (safety.infoLocked &&
        !GroupRoles.can(meta, byId, GroupPerm.manageGroup)) {
      return false;
    }
    final bound = await _boundDeviceIds(roomId);
    return GroupMetaProtocol.verifyActorBound(
      data,
      actorId: byId,
      roomId: roomId,
      boundDeviceId: (pub) => bound[pub] ?? '',
      myPubkey: myPubkey,
      myDeviceId: myId,
    );
  }

  Future<bool> applyMeta(String roomId, Map<String, dynamic> data) async {
    if (!Rooms.isGroup(roomId)) return false;
    if (data['name'] is! String) return false;
    final now = DateTime.now().millisecondsSinceEpoch;
    final meta = await metaFor(roomId);
    final gts = GroupMetaProtocol.clock(data['ts'], now, nowMs: now);
    var changed = false;

    int storedClock(String field) =>
        meta[field] is num ? (meta[field] as num).toInt() : 0;

    // Name / logo / description: open to everyone, own clocks.
    final nameTs = GroupMetaProtocol.clock(data['nameTs'], gts, nowMs: now);
    if (nameTs >= storedClock('nameTs') &&
        (GroupMetaProtocol.cleanName(data['name']) == meta['name'] ||
            await _infoEditAllowed(
              roomId,
              meta,
              data,
              GroupMetaProtocol.cleanCtl(data['nameBy'], 128),
            ))) {
      final name = GroupMetaProtocol.cleanName(data['name']);
      if (name.isNotEmpty && name != meta['name']) {
        meta['name'] = name;
        changed = true;
      }
      if (nameTs > storedClock('nameTs')) meta['nameTs'] = nameTs;
    }
    final logoTs = GroupMetaProtocol.clock(data['logoTs'], gts, nowMs: now);
    if (logoTs >= storedClock('logoTs') &&
        (GroupMetaProtocol.validLogo(data['logo']) == (meta['logo'] ?? '') ||
            await _infoEditAllowed(
              roomId,
              meta,
              data,
              GroupMetaProtocol.cleanCtl(data['logoBy'], 128),
            ))) {
      final logo = GroupMetaProtocol.validLogo(data['logo']);
      if (logo != null && logo != (meta['logo'] ?? '')) {
        meta['logo'] = logo;
        changed = true;
      }
      if (logo != null && logoTs > storedClock('logoTs')) {
        meta['logoTs'] = logoTs;
      }
    }
    if (data.containsKey('description')) {
      final descTs = GroupMetaProtocol.clock(
        data['descriptionTs'],
        gts,
        nowMs: now,
      );
      final nextDesc = GroupMetaProtocol.cleanDescription(data['description']);
      if (descTs >= storedClock('descriptionTs') &&
          (jsonEncode(nextDesc?.toJson()) ==
                  jsonEncode(
                    GroupMetaProtocol.cleanDescription(
                      meta['description'],
                    )?.toJson(),
                  ) ||
              await _infoEditAllowed(roomId, meta, data, nextDesc?.by ?? ''))) {
        final next = nextDesc;
        final current = GroupMetaProtocol.cleanDescription(meta['description']);
        if (jsonEncode(next?.toJson()) != jsonEncode(current?.toJson())) {
          meta['description'] = next?.toJson();
          changed = true;
        }
        if (descTs > storedClock('descriptionTs')) {
          meta['descriptionTs'] = descTs;
        }
      }
    }

    // Admins first, so a bundled timer/safety change is judged
    // against the list as just applied (PWA order).
    final adminsBefore = adminsOf(meta);
    final adminsTs = GroupMetaProtocol.clock(data['adminsTs'], gts, nowMs: now);
    if (data['admins'] is List && adminsTs >= storedClock('adminsTs')) {
      final next = GroupMetaProtocol.cleanAdmins(data['admins']);
      final by = GroupMetaProtocol.cleanCtl(data['adminsBy'], 128);
      final sameList =
          jsonEncode(next.map((a) => a.toJson()).toList()) ==
          jsonEncode(adminsBefore.map((a) => a.toJson()).toList());
      if (!sameList) {
        final rolesExist = rolesOf(meta).isNotEmpty;
        final mirrorOk =
            !rolesExist ||
            jsonEncode(next.map((a) => a.toJson()).toList()) ==
                jsonEncode(
                  GroupRoles.adminsMirror(
                    rolesOf(meta),
                  ).map((a) => a.toJson()).toList(),
                );
        final ok =
            mirrorOk &&
            validateAdminTransition(
              before: adminsBefore,
              after: next,
              actorId: by,
            ) &&
            (adminsBefore.isNotEmpty
                ? by.isNotEmpty &&
                      adminsBefore.any((a) => a.id == by) &&
                      await _verify(
                        data,
                        roomId: roomId,
                        actorId: by,
                        clockField: 'adminsTs',
                        requireBound: true,
                      )
                : by.isNotEmpty &&
                      await _verify(
                        data,
                        roomId: roomId,
                        actorId: by,
                        clockField: 'adminsTs',
                        requireBound: false,
                      ));
        if (ok) {
          meta['admins'] = next.map((a) => a.toJson()).toList();
          meta['adminsTs'] = adminsTs;
          meta['adminsBy'] = by;
          changed = true;
          await _recordAdminDiff(roomId, adminsBefore, next, by, now);
        }
      } else if (adminsTs > storedClock('adminsTs') &&
          by.isNotEmpty &&
          by == meta['adminsBy']) {
        meta['adminsTs'] = adminsTs;
      }
    }
    var adminsNow = adminsOf(meta);

    // Roles (owner/co-admin/moderator + granular perms): signed,
    // actor-bound, and the whole transition must be one the
    // actor could legally make entry-by-entry.
    final rolesBefore = rolesOf(meta);
    final rolesTs = GroupMetaProtocol.clock(data['rolesTs'], gts, nowMs: now);
    if (data['roles'] is List && rolesTs >= storedClock('rolesTs')) {
      final next = GroupRoles.cleanRoles(data['roles']);
      final by = GroupMetaProtocol.cleanCtl(data['rolesBy'], 128);
      final sameRoles =
          jsonEncode(next.map((r) => r.toJson()).toList()) ==
          jsonEncode(rolesBefore.map((r) => r.toJson()).toList());
      if (!sameRoles && by.isNotEmpty) {
        // Bootstrap owner claim only at creation: a stranger
        // claiming owner of a long-existing ownerless group
        // (my chat is old, claim is not mine) is a takeover.
        var bootstrapOk = true;
        if (rolesBefore.isEmpty && by != myId) {
          final chat = await db.chat(roomId);
          final created = chat?.createdAt ?? 0;
          if (created > 0 && now - created > 60 * 60 * 1000) {
            bootstrapOk = false;
          }
        }
        final ok =
            bootstrapOk &&
            validateRoleTransition(
              before: rolesBefore,
              after: next,
              actorId: by,
            ) &&
            await _verify(
              data,
              roomId: roomId,
              actorId: by,
              clockField: 'rolesTs',
              requireBound: rolesBefore.isNotEmpty,
            );
        if (ok) {
          meta['roles'] = next.map((r) => r.toJson()).toList();
          meta['rolesTs'] = rolesTs;
          meta['rolesBy'] = by;
          // Keep legacy admins mirror in step for PWA clients.
          final mirror = GroupRoles.adminsMirror(next);
          meta['admins'] = mirror.map((a) => a.toJson()).toList();
          if (rolesTs > storedClock('adminsTs')) {
            meta['adminsTs'] = rolesTs;
            meta['adminsBy'] = by;
          }
          adminsNow = adminsOf(meta);
          changed = true;
          await _recordRoleDiff(roomId, rolesBefore, next, by, now);
        }
      } else if (sameRoles &&
          rolesTs > storedClock('rolesTs') &&
          by.isNotEmpty &&
          by == meta['rolesBy']) {
        meta['rolesTs'] = rolesTs;
      }
    }

    // Audit log: privileged actor + proof, merged by entry id
    // so concurrent moderators converge instead of overwriting.
    if (data['audit'] is List) {
      final auditTs = GroupMetaProtocol.clock(data['auditTs'], gts, nowMs: now);
      final by = GroupMetaProtocol.cleanCtl(data['auditBy'], 128);
      final actor = GroupRoles.entryOf(meta, by);
      if (by.isNotEmpty &&
          actor.role.isPrivileged &&
          await _verify(
            data,
            roomId: roomId,
            actorId: by,
            clockField: 'auditTs',
            requireBound: true,
          )) {
        final merged = GroupAudit.merge(
          GroupAudit.clean(meta['audit']),
          GroupAudit.clean(data['audit']),
        );
        if (jsonEncode(merged.map((e) => e.toJson()).toList()) !=
            jsonEncode(
              GroupAudit.clean(meta['audit']).map((e) => e.toJson()).toList(),
            )) {
          meta['audit'] = merged.map((e) => e.toJson()).toList();
          changed = true;
        }
        if (auditTs > storedClock('auditTs')) {
          meta['auditTs'] = auditTs;
          meta['auditBy'] = by;
        }
      }
    }

    // Disappearing timer.
    final disappearTs = GroupMetaProtocol.clock(
      data['disappearTs'],
      gts,
      nowMs: now,
    );
    if (data['disappear'] is num &&
        GroupMetaProtocol.disappearValues.contains(
          (data['disappear'] as num).toInt(),
        ) &&
        disappearTs >= storedClock('disappearTs')) {
      final value = (data['disappear'] as num).toInt();
      final by = GroupMetaProtocol.cleanCtl(data['disappearBy'], 128);
      final timerChanged = value != (meta['disappear'] as num?)?.toInt();
      var ok = true;
      if (timerChanged && adminsNow.isNotEmpty) {
        ok =
            by.isNotEmpty &&
            GroupRoles.can(meta, by, GroupPerm.manageGroup) &&
            await _verify(
              data,
              roomId: roomId,
              actorId: by,
              clockField: 'disappearTs',
              requireBound: true,
            );
      }
      if (ok &&
          (timerChanged ||
              adminsNow.isEmpty ||
              (disappearTs > storedClock('disappearTs') &&
                  by.isNotEmpty &&
                  by == meta['disappearBy']))) {
        if (timerChanged) changed = true;
        meta['disappear'] = value;
        if (disappearTs > storedClock('disappearTs')) {
          meta['disappearTs'] = disappearTs;
        }
        if (by.isNotEmpty && timerChanged) meta['disappearBy'] = by;
      }
    }

    // Safety (approveJoin etc): admin + proof, decisions merge.
    if (data.containsKey('safety')) {
      final safetyTs = GroupMetaProtocol.clock(
        data['safetyTs'],
        gts,
        nowMs: now,
      );
      final by = GroupMetaProtocol.cleanCtl(data['safetyBy'], 128);
      if (by.isNotEmpty &&
          _safetyChangeAllowed(meta, data['safety'], by) &&
          await _verify(
            data,
            roomId: roomId,
            actorId: by,
            clockField: 'safetyTs',
            requireBound: true,
          )) {
        final incoming = GroupSafety.fromMeta(data['safety']);
        final current = GroupSafety.fromMeta(meta['safety']);
        if (safetyTs >= storedClock('safetyTs')) {
          incoming.mergeDecisionsFrom(current);
          if (jsonEncode(incoming.toJson()) != jsonEncode(current.toJson())) {
            meta['safety'] = incoming.toJson();
            changed = true;
          }
          if (safetyTs > storedClock('safetyTs')) {
            meta['safetyTs'] = safetyTs;
            meta['safetyBy'] = by;
          }
        } else if (current.mergeDecisionsFrom(incoming)) {
          meta['safety'] = current.toJson();
          changed = true;
        }
      }
    }

    // Unknown/other fields: preserve newer PWA fields instead of
    // wiping them on our next publish. Admin-gated ones need the
    // same actor proof the PWA demands; open ones ride their
    // clock; e2ee only ever flips on.
    changed =
        await _applyOtherFields(roomId, meta, data, gts, now, adminsNow) ||
        changed;

    // Member count: admin/server only. Increases AND decrease
    // corrections need a privileged actor with a bound proof
    // (an ordinary member inflating the count full-locks the
    // group; deflating it bypasses the 5,000 cap). Bootstrap
    // (no roles/admins yet) accepts the creator's signed count.
    final memberCountTs = GroupMetaProtocol.clock(
      data['memberCountTs'],
      gts,
      nowMs: now,
    );
    if (data['memberCount'] is num &&
        memberCountTs >= storedClock('memberCountTs')) {
      final count = GroupCap.clampCount(data['memberCount'] as num);
      final current = (meta['memberCount'] as num?)?.toInt() ?? 0;
      final by = GroupMetaProtocol.cleanCtl(data['memberCountBy'], 128);
      if (count != current) {
        final bootstrap = rolesOf(meta).isEmpty && adminsOf(meta).isEmpty;
        final privileged =
            bootstrap ||
            GroupRoles.roleOf(meta, by).isAdminTier ||
            adminsOf(meta).any((a) => a.id == by);
        final seen = (await db.membersSeen(roomId)).length;
        // A decrease may not drop below members this device has
        // itself seen (cap bypass via fake correction).
        final floorOk = count >= current || count >= seen;
        final allowed =
            privileged &&
            floorOk &&
            by.isNotEmpty &&
            await _verify(
              data,
              roomId: roomId,
              actorId: by,
              clockField: 'memberCountTs',
              requireBound: !bootstrap,
            );
        if (allowed) {
          meta['memberCount'] = count;
          meta['memberCountTs'] = memberCountTs;
          meta['memberCountBy'] = by;
          changed = true;
        }
      } else if (memberCountTs > storedClock('memberCountTs') &&
          by == meta['memberCountBy']) {
        meta['memberCountTs'] = memberCountTs;
      }
    }

    if (gts > storedClock('ts')) meta['ts'] = gts;
    await db.saveGroupMetaJson(roomId, meta);
    await _syncChatFromMeta(roomId, meta);
    for (final admin in adminsOf(meta)) {
      await db.noteMemberSeen(roomId, memberId: admin.id, name: admin.name);
    }
    await _refreshJoinState(roomId, meta);
    if (changed) onChanged?.call();
    return changed;
  }

  Future<bool> _applyOtherFields(
    String roomId,
    Map<String, dynamic> meta,
    Map<String, dynamic> data,
    int gts,
    int now,
    List<AdminEntry> admins,
  ) async {
    var changed = false;
    int storedClock(String field) =>
        meta[field] is num ? (meta[field] as num).toInt() : 0;

    // Open fields (anyone may set, own clock).
    for (final (field, clockField) in [
      ('status', 'statusTs'),
      ('wallpaper', 'wallpaperTs'),
    ]) {
      if (!data.containsKey(field)) continue;
      final ts = GroupMetaProtocol.clock(data[clockField], gts, nowMs: now);
      if (ts >= storedClock(clockField) &&
          jsonEncode(data[field]) != jsonEncode(meta[field])) {
        meta[field] = data[field];
        meta[clockField] = ts;
        changed = true;
      }
    }
    // E2EE flag: one-way on.
    if (data['e2ee'] == true) {
      final ts = GroupMetaProtocol.clock(data['e2eeTs'], gts, nowMs: now);
      if (ts >= storedClock('e2eeTs') && meta['e2ee'] != true) {
        meta['e2ee'] = true;
        meta['e2eeTs'] = ts;
        changed = true;
      }
    }
    // Topics: manageTopics perm, cleaned/bounded on apply.
    if (data.containsKey('topics')) {
      final ts = GroupMetaProtocol.clock(data['topicsTs'], gts, nowMs: now);
      if (ts >= storedClock('topicsTs')) {
        final next = GroupTopics.clean(data['topics']);
        final current = GroupTopics.clean(meta['topics']);
        if (jsonEncode(next.map((t) => t.toJson()).toList()) !=
            jsonEncode(current.map((t) => t.toJson()).toList())) {
          final by = GroupMetaProtocol.cleanCtl(data['topicsBy'], 128);
          final ok =
              by.isNotEmpty &&
              GroupRoles.can(meta, by, GroupPerm.manageTopics) &&
              await _verify(
                data,
                roomId: roomId,
                actorId: by,
                clockField: 'topicsTs',
                requireBound: true,
              );
          if (ok) {
            meta['topics'] = next.map((t) => t.toJson()).toList();
            meta['topicsTs'] = ts;
            meta['topicsBy'] = by;
            changed = true;
          }
        }
      }
    }
    // Channel flag (Phase 6): one-way on, owner/admin-tier
    // actor with a signed proof over the value. A plain member
    // can never turn a group into a channel (or vice versa:
    // there is no unset path).
    if (data['channel'] == true && meta['channel'] != true) {
      final ts = GroupMetaProtocol.clock(data['channelTs'], gts, nowMs: now);
      final by = GroupMetaProtocol.cleanCtl(data['channelBy'], 128);
      if (ts >= storedClock('channelTs') &&
          by.isNotEmpty &&
          GroupRoles.roleOf(meta, by).isAdminTier &&
          await _verify(
            data,
            roomId: roomId,
            actorId: by,
            clockField: 'channelTs',
            // First meta from the creator: no pin exists yet
            // (same TOFU bootstrap as roles). Once a pin for
            // the actor exists, the proof must match it.
            requireBound: (await _boundDeviceIds(roomId)).values.contains(by),
          )) {
        meta['channel'] = true;
        meta['channelTs'] = ts;
        meta['channelBy'] = by;
        changed = true;
      }
    }
    // Admin-gated fields this build preserves but does not edit.
    for (final (field, clockField, byField) in [
      ('welcome', 'welcomeTs', 'welcomeBy'),
      ('parent', 'parentTs', 'parentBy'),
      ('resetAt', 'resetTs', 'resetBy'),
    ]) {
      if (!data.containsKey(field)) continue;
      final ts = GroupMetaProtocol.clock(data[clockField], gts, nowMs: now);
      if (ts < storedClock(clockField)) continue;
      if (jsonEncode(data[field]) == jsonEncode(meta[field])) continue;
      final by = GroupMetaProtocol.cleanCtl(data[byField], 128);
      final ok =
          admins.isNotEmpty &&
          by.isNotEmpty &&
          admins.any((a) => a.id == by) &&
          await _verify(
            data,
            roomId: roomId,
            actorId: by,
            clockField: clockField,
            requireBound: true,
          );
      if (ok) {
        meta[field] = data[field];
        meta[clockField] = ts;
        meta[byField] = by;
        changed = true;
      }
    }
    return changed;
  }

  /// Which permission(s) a safety-object change needs, judged
  /// by diffing sub-fields. Legacy owner/co-admin hold all
  /// perms, so PWA admin edits keep applying; a moderator may
  /// only touch the parts their role grants (e.g. approvals).
  bool _safetyChangeAllowed(
    Map<String, dynamic> meta,
    Object? incomingRaw,
    String by,
  ) {
    final actor = GroupRoles.entryOf(meta, by);
    if (!actor.role.isPrivileged) return false;
    final current = GroupSafety.fromMeta(meta['safety']);
    final incoming = GroupSafety.fromMeta(incomingRaw);
    final needed = <String>{};
    if (current.approveJoin != incoming.approveJoin) {
      needed.add(GroupPerm.approveMembers);
    }
    if (jsonEncode(current.declined) != jsonEncode(incoming.declined) ||
        (jsonEncode(current.approved) != jsonEncode(incoming.approved) &&
            jsonEncode(current.removed) == jsonEncode(incoming.removed) &&
            jsonEncode(current.banned) == jsonEncode(incoming.banned))) {
      needed.add(GroupPerm.approveMembers);
    }
    if (jsonEncode(current.removed) != jsonEncode(incoming.removed)) {
      needed.add(GroupPerm.removeMembers);
    }
    if (jsonEncode(current.banned) != jsonEncode(incoming.banned)) {
      needed.add(GroupPerm.banMembers);
    }
    if (current.slowSec != incoming.slowSec ||
        current.announcementOnly != incoming.announcementOnly) {
      needed.add(GroupPerm.manageGroup);
    }
    if (jsonEncode(current.keywords) != jsonEncode(incoming.keywords) ||
        jsonEncode(current.raw['automod']) !=
            jsonEncode(incoming.raw['automod'])) {
      needed.add(GroupPerm.manageAutomod);
    }
    // Allowlist: unknown safety sub-fields may only be changed
    // by the owner (a moderator smuggling a new field that a
    // future build honours must not pass).
    const knownKeys = {
      'slowSec',
      'slowSince',
      'announcement',
      'announcementSince',
      'newMemberHold',
      'holdSince',
      'keywords',
      'anonQ',
      'anonWindows',
      'grandfathered',
      'grandfatherSince',
      'approveJoin',
      'approveSince',
      'approved',
      'declined',
      'reactionsOff',
      'removed',
      'banned',
      'automod',
      'tombstones',
      'infoLocked',
      'editInfo',
    };
    final incomingKeys = incoming.raw.keys.toSet();
    final unknownChanged = incomingKeys
        .difference(knownKeys)
        .any((k) => jsonEncode(incoming.raw[k]) != jsonEncode(current.raw[k]));
    if (unknownChanged && actor.role != GroupRole.owner) return false;
    // Rank: nobody bans/removes/declines an equal/higher rank.
    Set<String> addedIds(
      List<List<dynamic>> before,
      List<List<dynamic>> after,
    ) {
      final beforeIds = before.map((e) => e[0] as String).toSet();
      return after
          .map((e) => e[0] as String)
          .where((id) => !beforeIds.contains(id))
          .toSet();
    }

    final targets = {
      ...addedIds(current.banned, incoming.banned),
      ...addedIds(current.removed, incoming.removed),
      ...addedIds(current.declined, incoming.declined),
    };
    for (final id in targets) {
      final targetRole = GroupRoles.roleOf(meta, id);
      if (targetRole == GroupRole.owner) return false;
      if (actor.role != GroupRole.owner && targetRole.rank >= actor.role.rank) {
        return false;
      }
    }
    if (needed.isEmpty) {
      // No recognised change: admin tier only.
      return actor.role.isAdminTier;
    }
    // Removal also rides along with a ban (setBanned records
    // both); ban perm alone covers that pair.
    if (needed.contains(GroupPerm.banMembers)) {
      needed.remove(GroupPerm.removeMembers);
    }
    return needed.every(actor.can);
  }

  Future<void> _recordRoleDiff(
    String roomId,
    List<RoleEntry> before,
    List<RoleEntry> after,
    String byId,
    int now,
  ) async {
    final beforeById = {for (final e in before) e.id: e};
    final afterById = {for (final e in after) e.id: e};
    final byName = afterById[byId]?.name ?? beforeById[byId]?.name ?? '';
    for (final id in {...beforeById.keys, ...afterById.keys}) {
      final oldRole = beforeById[id]?.role ?? GroupRole.member;
      final newRole = afterById[id]?.role ?? GroupRole.member;
      if (oldRole == newRole) continue;
      await db.addMemberChange(
        MemberChange(
          chatId: roomId,
          memberId: id,
          name: afterById[id]?.name ?? beforeById[id]?.name ?? 'Someone',
          kind: 'role',
          byName: byName,
          at: now,
        ),
      );
    }
  }

  Future<void> _recordAdminDiff(
    String roomId,
    List<AdminEntry> before,
    List<AdminEntry> after,
    String byId,
    int now,
  ) async {
    final beforeIds = before.map((a) => a.id).toSet();
    final afterIds = after.map((a) => a.id).toSet();
    final byName = after
        .where((a) => a.id == byId)
        .map((a) => a.name)
        .firstOrNull;
    for (final admin in after) {
      if (!beforeIds.contains(admin.id)) {
        await db.addMemberChange(
          MemberChange(
            chatId: roomId,
            memberId: admin.id,
            name: admin.name,
            kind: 'admin-added',
            byName: byName ?? '',
            at: now,
          ),
        );
      }
    }
    for (final admin in before) {
      if (!afterIds.contains(admin.id)) {
        await db.addMemberChange(
          MemberChange(
            chatId: roomId,
            memberId: admin.id,
            name: admin.name,
            kind: 'admin-removed',
            byName: byName ?? '',
            at: now,
          ),
        );
      }
    }
  }

  Future<void> _syncChatFromMeta(
    String roomId,
    Map<String, dynamic> meta,
  ) async {
    final chat = await db.chat(roomId);
    if (chat == null) return;
    final description = GroupMetaProtocol.cleanDescription(meta['description']);
    final logo = GroupMetaProtocol.validLogo(meta['logo']);
    await db.upsertChat(
      chat.copyWith(
        title: GroupMetaProtocol.cleanName(meta['name']).isEmpty
            ? chat.title
            : GroupMetaProtocol.cleanName(meta['name']),
        logo: logo == null || logo.isEmpty ? null : logo,
        clearLogo: logo == '',
        description: description?.text,
        clearDescription: description == null,
        disappearMs: (meta['disappear'] as num?)?.toInt() ?? chat.disappearMs,
        createdBy: chat.createdBy ?? adminsOf(meta).firstOrNull?.name,
      ),
    );
  }

  /// approveJoin state for me: joined|waiting|declined. While
  /// waiting, (re)publish the signed join request (throttled).
  Future<void> _refreshJoinState(
    String roomId,
    Map<String, dynamic> meta,
  ) async {
    final chat = await db.chat(roomId);
    if (chat == null || chat.left) return;
    final safety = GroupSafety.fromMeta(meta['safety']);
    final privileged = GroupRoles.roleOf(meta, myId).isPrivileged;
    final safetyState = safety.stateFor(myId, joinedAfterMs: chat.createdAt);
    final String state;
    if (safetyState == 'banned' || safetyState == 'removed') {
      state = privileged ? 'joined' : safetyState;
    } else if (!safety.approveJoin ||
        privileged ||
        safetyState == 'approved') {
      // 'approved' is a safety verdict, not a joinState:
      // writing it through left approved members neither
      // 'joined' (participate gates) nor capped (below).
      state = 'joined';
    } else {
      state = safetyState; // waiting | declined
    }
    // Strict cap: a newcomer (never joined) hitting a full
    // group stops at 'full'; existing members never lock out.
    // Approval is NOT an exemption: stateFor reports 'approved'
    // for every open group and for an approved-but-not-yet-joined
    // requester, so exempting it let newcomers past 5,000.
    // A waiting requester in a full group is 'full' too — admins
    // drop join requests for full groups, so 'waiting' would
    // wait forever; re-tapping the invite re-checks (joinGroup).
    final resolved =
        (state == 'joined' || state == 'waiting') &&
            chat.joinState != 'joined' &&
            !privileged &&
            isFullMeta(meta)
        ? 'full'
        : state;
    if (resolved != chat.joinState) {
      await db.upsertChat(chat.copyWith(joinState: resolved));
      onChanged?.call();
    }
    if (resolved == 'waiting') {
      unawaited(publishJoinRequest(roomId));
    }
  }

  /// Fail-closed join resolution for the join screen: when
  /// approveJoin is on and I have no approval/grandfather epoch,
  /// I am waiting — even if a stale chat row says joined. When
  /// meta has not loaded yet the caller must keep checking
  /// (metaLoaded false => waiting), never assume joined.
  Future<String> resolveJoinState(
    String roomId, {
    required bool metaLoaded,
  }) async {
    final chat = await db.chat(roomId);
    if (chat == null) return 'waiting';
    if (chat.left) return 'left';
    if (!metaLoaded) {
      return chat.joinState == 'joined' ? 'checking' : chat.joinState;
    }
    final meta = await metaFor(roomId);
    final safety = GroupSafety.fromMeta(meta['safety']);
    if (GroupRoles.roleOf(meta, myId).isPrivileged &&
        safety.bannedAt(myId) == 0) {
      return 'joined';
    }
    final state = safety.stateFor(myId, joinedAfterMs: chat.createdAt);
    if (state == 'approved' || state == 'waiting') {
      // Approval never bypasses the strict cap (see
      // _refreshJoinState); existing members never lock out.
      if (isFullMeta(meta) && chat.joinState != 'joined') return 'full';
      return state == 'approved' ? 'joined' : 'waiting';
    }
    return state; // declined | removed | banned
  }

  // ---- publish / mutate ----

  /// Sign + publish the current meta retained on `<room>/meta`,
  /// and refresh the server share preview. Local save happens
  /// first so an offline edit is never lost.
  Future<void> publishMeta(String roomId) async {
    final meta = await metaFor(roomId);
    final now = DateTime.now().millisecondsSinceEpoch;
    meta['ts'] = now;
    // Native sends are always E2EE (Signal sender keys), but
    // group creation historically stored e2ee:false, so group
    // info said "not encrypted yet" and plaintext side events
    // stayed acceptable. The owner publishing meta (creation
    // does this) flips the one-way flag on; a plain member
    // publishing can never flip someone else's group.
    if (meta['e2ee'] != true &&
        GroupRoles.roleOf(meta, myId) == GroupRole.owner) {
      meta['e2ee'] = true;
      meta['e2eeTs'] = now;
    }
    await db.saveGroupMetaJson(roomId, meta);
    await _syncChatFromMeta(roomId, meta);
    final wire = Map<String, dynamic>.from(meta);
    try {
      wire['_actorEv'] = await GroupMetaProtocol.signActor(
        secret: identity.secret,
        roomId: roomId,
        deviceId: myId,
        meta: wire,
      );
    } catch (_) {
      // Identity not ready: publish unsigned rather than nothing;
      // gated fields simply will not apply elsewhere.
    }
    await _publish(roomId, wire, channel: 'meta', retain: true);
    unawaited(_publishPreview(roomId, meta));
    onChanged?.call();
  }

  Future<void> _publishPreview(String roomId, Map<String, dynamic> meta) async {
    try {
      final name = GroupMetaProtocol.cleanName(meta['name']);
      final logo = GroupMetaProtocol.validLogo(meta['logo']) ?? '';
      if (name.isEmpty) return;
      final hash = await Sha256().hash(utf8.encode(logo));
      final proof = await NostrEvent.sign(
        secret: identity.secret,
        kind: 1,
        tags: [
          ['g', roomId],
          ['c', 'groupmeta'],
        ],
        content: jsonEncode({
          'type': 'group-meta',
          'room': roomId,
          'name': name,
          'logoHash': Secp256k1.hex(hash.bytes),
        }),
      );
      await api.publishGroupPreview(
        room: roomId,
        name: name,
        logo: logo,
        proof: proof.toJson(),
      );
    } catch (_) {
      // Preview is best-effort; the group itself is unaffected.
    }
  }

  Future<Map<String, dynamic>> _mutate(
    String roomId,
    void Function(Map<String, dynamic> meta, int now) change, {
    ({String action, String targetId, String targetName, String detail})? audit,
  }) async {
    final meta = await metaFor(roomId);
    final now = DateTime.now().millisecondsSinceEpoch;
    change(meta, now);
    if (audit != null) {
      final entries = GroupAudit.merge(GroupAudit.clean(meta['audit']), [
        AuditEntry(
          id: 'a_${Ids.newId('x').substring(2)}',
          at: now,
          actorId: myId,
          actorName: profile().displayName,
          action: audit.action,
          targetId: audit.targetId,
          targetName: audit.targetName,
          detail: audit.detail,
        ),
      ]);
      meta['audit'] = entries.map((e) => e.toJson()).toList();
      meta['auditTs'] = now;
      meta['auditBy'] = myId;
    }
    // Member count is admin/server-owned: ordinary members do
    // not republish a count others would (rightly) reject.
    final derived = GroupCap.clampCount((await members(roomId)).length);
    final declared = GroupCap.clampCount(meta['memberCount'] as num?);
    final mayCount =
        rolesOf(meta).isEmpty || GroupRoles.roleOf(meta, myId).isAdminTier;
    if (mayCount && derived != declared) {
      meta['memberCount'] = derived.clamp(0, GroupRoles.maxMembers);
      meta['memberCountTs'] = now;
      meta['memberCountBy'] = myId;
    }
    await db.saveGroupMetaJson(roomId, meta);
    await publishMeta(roomId);
    return meta;
  }

  Future<void> _requireInfoEdit(String roomId) async {
    final meta = await metaFor(roomId);
    final safety = GroupSafety.fromMeta(meta['safety']);
    final chat = await db.chat(roomId);
    if (chat != null && chat.joinState != 'joined') {
      throw StateError('Join the group before editing its info.');
    }
    if (safety.infoLocked) _requirePerm(meta, GroupPerm.manageGroup);
  }

  Future<void> setName(String roomId, String name) async {
    final clean = GroupMetaProtocol.cleanName(name);
    if (clean.isEmpty) throw ArgumentError('Group name cannot be empty.');
    await _requireInfoEdit(roomId);
    await _mutate(roomId, (meta, now) {
      meta['name'] = clean;
      meta['nameTs'] = now;
      meta['nameBy'] = myId;
    });
  }

  /// [dataUrl] '' removes the photo.
  Future<void> setLogo(String roomId, String dataUrl) async {
    final logo = GroupMetaProtocol.validLogo(dataUrl);
    if (logo == null) {
      throw ArgumentError('That photo is too large or not an image.');
    }
    await _requireInfoEdit(roomId);
    await _mutate(roomId, (meta, now) {
      meta['logo'] = logo;
      meta['logoTs'] = now;
      meta['logoBy'] = myId;
    });
  }

  Future<void> setDescription(String roomId, String text) async {
    await _requireInfoEdit(roomId);
    final clean = text.trim();
    await _mutate(roomId, (meta, now) {
      meta['description'] = clean.isEmpty
          ? null
          : GroupDescription(
              text: clean.length <= GroupMetaProtocol.maxDescriptionLength
                  ? clean
                  : clean.substring(0, GroupMetaProtocol.maxDescriptionLength),
              by: myId,
              byName: profile().displayName,
              at: now,
              ts: now,
            ).toJson();
      meta['descriptionTs'] = now;
    });
  }

  Future<void> setDisappear(String roomId, int ms) async {
    if (!GroupMetaProtocol.disappearValues.contains(ms)) {
      throw ArgumentError('Unknown disappearing timer.');
    }
    final meta = await metaFor(roomId);
    _requirePerm(meta, GroupPerm.manageGroup, bootstrapOk: true);
    await _mutate(roomId, (m, now) {
      m['disappear'] = ms;
      m['disappearTs'] = now;
      m['disappearBy'] = myId;
    });
  }

  List<GroupMember> _approveGrandfatherRoster = const [];

  Future<void> setApproveJoin(String roomId, bool value) async {
    final meta = await metaFor(roomId);
    _requirePerm(meta, GroupPerm.approveMembers);
    _approveGrandfatherRoster = value ? await members(roomId) : const [];
    await _mutate(roomId, (m, now) {
      final safety = GroupSafety.fromMeta(m['safety'])
        ..setApproveJoin(value, now);
      // Grandfather everyone already seen, like the PWA, so
      // switching approval on does not lock out current members.
      if (value) {
        // Epoch + explicit grandfather list from the LIVE roster
        // (lastKnown may be empty on a fresh open).
        safety.raw['grandfatherSince'] = now;
        for (final member in _approveGrandfatherRoster) {
          if (member.id != myId) {
            safety.decide(
              member.id,
              approve: true,
              pub: member.pubkey ?? '',
              nowMs: now,
            );
          }
        }
      }
      m['safety'] = safety.toJson();
      m['safetyTs'] = now;
      m['safetyBy'] = myId;
    });
  }

  Future<void> setAnnouncementOnly(String roomId, bool value) async {
    final meta = await metaFor(roomId);
    _requirePerm(meta, GroupPerm.manageGroup);
    await _mutate(
      roomId,
      (m, now) {
        final safety = GroupSafety.fromMeta(m['safety'])
          ..setAnnouncementOnly(value, now);
        m['safety'] = safety.toJson();
        m['safetyTs'] = now;
        m['safetyBy'] = myId;
      },
      audit: (
        action: 'announcement',
        targetId: '',
        targetName: '',
        detail: value ? 'turned on' : 'turned off',
      ),
    );
  }

  Future<void> setSlowMode(String roomId, int slowSec) async {
    if (!SendGate.slowChoices.contains(slowSec)) {
      throw ArgumentError('Unknown slow-mode interval.');
    }
    final meta = await metaFor(roomId);
    _requirePerm(meta, GroupPerm.manageGroup);
    await _mutate(
      roomId,
      (m, now) {
        final safety = GroupSafety.fromMeta(m['safety'])
          ..setSlowSec(slowSec, now);
        m['safety'] = safety.toJson();
        m['safetyTs'] = now;
        m['safetyBy'] = myId;
      },
      audit: (
        action: 'slow',
        targetId: '',
        targetName: '',
        detail: SendGate.slowLabel(slowSec),
      ),
    );
  }

  Future<void> setAutomod(
    String roomId,
    AutomodConfig config, {
    List<String>? keywords,
  }) async {
    final meta = await metaFor(roomId);
    _requirePerm(meta, GroupPerm.manageAutomod);
    await _mutate(
      roomId,
      (m, now) {
        final safety = GroupSafety.fromMeta(m['safety']);
        safety.raw['automod'] = config.toJson();
        if (keywords != null) safety.setKeywords(keywords);
        m['safety'] = safety.toJson();
        m['safetyTs'] = now;
        m['safetyBy'] = myId;
      },
      audit: (
        action: 'automod',
        targetId: '',
        targetName: '',
        detail: config.enabled ? 'on (${config.action})' : 'off',
      ),
    );
  }

  /// Set [member]'s role (owner/co-admin/moderator/member),
  /// optionally with granular [perms] replacing role defaults
  /// (pass [clearPerms] to restore defaults). Owner transfer:
  /// only the owner can make another owner, and steps down to
  /// co-admin in the same signed edit. Bootstrap: with no
  /// roles yet, claim owner for yourself.
  Future<void> setRole(
    String roomId,
    GroupMember member,
    GroupRole nextRole, {
    List<String>? perms,
    bool clearPerms = false,
  }) async {
    final meta = await metaFor(roomId);
    final roles = rolesOf(meta);
    final actor = myEntryOf(meta);
    final target = GroupRoles.entryOf(meta, member.id);
    if (!GroupRoles.canSetRole(
      actor: actor,
      target: target,
      nextRole: nextRole,
      bootstrap: roles.isEmpty,
      targetIsActor: member.id == myId,
    )) {
      throw StateError(
        roles.isEmpty
            ? 'You can only claim ownership for yourself.'
            : 'Your role cannot make that change.',
      );
    }
    if (roles.isEmpty && member.id == myId) {
      // Bootstrap owner only at creation: no other members seen
      // and the chat was just created here.
      final chat = await db.chat(roomId);
      final others = (await db.membersSeen(
        roomId,
      )).where((r) => r['member_id'] != myId).length;
      final created = chat?.createdAt ?? 0;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (others > 0 || (created > 0 && nowMs - created > 60 * 60 * 1000)) {
        throw StateError(
          'This group already exists — its owner must grant roles.',
        );
      }
    }
    if (perms != null &&
        !perms
            .where(GroupPerm.all.contains)
            .every(actor.effectivePerms.contains)) {
      throw StateError('You cannot grant permissions you do not hold.');
    }
    if (perms != null &&
        nextRole != GroupRole.coAdmin &&
        nextRole != GroupRole.moderator) {
      throw ArgumentError(
        'Custom permissions apply to co-admins and '
        'moderators only.',
      );
    }
    final before = roles;
    await _mutate(
      roomId,
      (m, now) {
        var next = rolesOf(m).where((r) => r.id != member.id).toList();
        if (nextRole == GroupRole.owner &&
            actor.role == GroupRole.owner &&
            member.id != myId) {
          // Transfer: I step down to co-admin atomically.
          next = [
            for (final r in next)
              r.id == myId
                  ? r.copyWith(role: GroupRole.coAdmin, clearPerms: true)
                  : r,
          ];
        }
        if (nextRole != GroupRole.member) {
          next.add(
            RoleEntry(
              id: member.id,
              name: member.name,
              role: nextRole,
              perms: clearPerms
                  ? null
                  : (perms ?? (nextRole == target.role ? target.perms : null))
                        ?.where(GroupPerm.all.contains)
                        .toList(),
              grantedBy: myId,
              at: now,
            ),
          );
        }
        next = GroupRoles.cleanRoles(next.map((r) => r.toJson()).toList());
        m['roles'] = next.map((r) => r.toJson()).toList();
        m['rolesTs'] = now;
        m['rolesBy'] = myId;
        final mirror = GroupRoles.adminsMirror(next);
        m['admins'] = mirror.map((a) => a.toJson()).toList();
        m['adminsTs'] = now;
        m['adminsBy'] = myId;
      },
      audit: (
        action: 'role',
        targetId: member.id,
        targetName: member.name,
        detail: nextRole.label,
      ),
    );
    await _recordRoleDiff(
      roomId,
      before,
      rolesOf(await metaFor(roomId)),
      myId,
      DateTime.now().millisecondsSinceEpoch,
    );
    onChanged?.call();
  }

  /// Legacy admin toggle, now role-backed: make = co-admin,
  /// remove = member. Bootstrap claims owner (first admin).
  Future<void> setAdmin(String roomId, GroupMember member, bool make) async {
    final meta = await metaFor(roomId);
    if (rolesOf(meta).isEmpty && make && member.isMe) {
      await setRole(roomId, member, GroupRole.owner);
      return;
    }
    await setRole(roomId, member, make ? GroupRole.coAdmin : GroupRole.member);
  }

  /// Remove a member: they stop receiving/sending here and
  /// must rejoin with the invite link (subject to cap/approval).
  /// Any role they held is stripped in the same edit.
  Future<void> removeMember(String roomId, GroupMember member) =>
      _removeOrBan(roomId, member, ban: false);

  /// Ban a member: like removal, plus the invite link stops
  /// working for them until an unban.
  Future<void> banMember(String roomId, GroupMember member) =>
      _removeOrBan(roomId, member, ban: true);

  Future<void> _removeOrBan(
    String roomId,
    GroupMember member, {
    required bool ban,
  }) async {
    final meta = await metaFor(roomId);
    final actor = myEntryOf(meta);
    final target = GroupRoles.entryOf(meta, member.id);
    final perm = ban ? GroupPerm.banMembers : GroupPerm.removeMembers;
    if (!GroupRoles.canModerateMember(
      actor: actor,
      target: target,
      perm: perm,
    )) {
      throw StateError(
        target.role == GroupRole.owner
            ? 'The group owner cannot be removed or banned.'
            : 'Your role cannot ${ban ? 'ban' : 'remove'} this member.',
      );
    }
    await _mutate(
      roomId,
      (m, now) {
        final safety = GroupSafety.fromMeta(m['safety']);
        if (ban) {
          safety.setBanned(member.id, now);
        } else {
          safety.setRemoved(member.id, now);
        }
        // A removed/banned member loses any approval too.
        safety.clearApproved(member.id, nowMs: now);
        m['safety'] = safety.toJson();
        m['safetyTs'] = now;
        m['safetyBy'] = myId;
        final next = rolesOf(m).where((r) => r.id != member.id).toList();
        m['roles'] = next.map((r) => r.toJson()).toList();
        m['rolesTs'] = now;
        m['rolesBy'] = myId;
        final mirror = GroupRoles.adminsMirror(next);
        m['admins'] = mirror.map((a) => a.toJson()).toList();
        m['adminsTs'] = now;
        m['adminsBy'] = myId;
      },
      audit: (
        action: ban ? 'ban' : 'remove',
        targetId: member.id,
        targetName: member.name,
        detail: '',
      ),
    );
    await db.addMemberChange(
      MemberChange(
        chatId: roomId,
        memberId: member.id,
        name: member.name,
        kind: ban ? 'banned' : 'removed',
        byName: profile().displayName,
        at: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    // Purge from key roster + rotate sender key (SyncEngine).
    await onMemberRemoved?.call(roomId, member.id, member.pubkey);
    onChanged?.call();
  }

  Future<void> unbanMember(String roomId, GroupMember member) async {
    final meta = await metaFor(roomId);
    _requirePerm(meta, GroupPerm.banMembers);
    await _mutate(
      roomId,
      (m, now) {
        final safety = GroupSafety.fromMeta(m['safety'])
          ..clearBanned(member.id, nowMs: now);
        m['safety'] = safety.toJson();
        m['safetyTs'] = now;
        m['safetyBy'] = myId;
      },
      audit: (
        action: 'unban',
        targetId: member.id,
        targetName: member.name,
        detail: '',
      ),
    );
    await db.addMemberChange(
      MemberChange(
        chatId: roomId,
        memberId: member.id,
        name: member.name,
        kind: 'unbanned',
        byName: profile().displayName,
        at: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    onChanged?.call();
  }

  // ---- topics ----

  Future<GroupTopic> createTopic(String roomId, String name) async {
    final clean = GroupMetaProtocol.cleanCtl(
      name,
      GroupTopics.maxNameLength,
    ).trim();
    if (clean.isEmpty) throw ArgumentError('Topic name cannot be empty.');
    final meta = await metaFor(roomId);
    _requirePerm(meta, GroupPerm.manageTopics);
    final existing = GroupTopics.clean(meta['topics']);
    if (existing.length >= GroupRoles.maxTopics) {
      throw StateError(
        'This group already has ${GroupRoles.maxTopics} '
        'topics.',
      );
    }
    if (existing.any(
      (t) => t.name.toLowerCase() == clean.toLowerCase() && !t.archived,
    )) {
      throw ArgumentError('A topic with that name already exists.');
    }
    final topic = GroupTopic(
      id: 't_${Ids.newId('x').substring(2)}',
      name: clean,
      createdBy: myId,
      at: DateTime.now().millisecondsSinceEpoch,
    );
    await _mutateTopics(
      roomId,
      [...existing, topic],
      'created topic '
      '"$clean"',
    );
    return topic;
  }

  Future<void> renameTopic(String roomId, GroupTopic topic, String name) async {
    final clean = GroupMetaProtocol.cleanCtl(
      name,
      GroupTopics.maxNameLength,
    ).trim();
    if (clean.isEmpty) throw ArgumentError('Topic name cannot be empty.');
    final meta = await metaFor(roomId);
    _requirePerm(meta, GroupPerm.manageTopics);
    final next = [
      for (final t in GroupTopics.clean(meta['topics']))
        t.id == topic.id ? t.copyWith(name: clean) : t,
    ];
    await _mutateTopics(roomId, next, 'renamed topic to "$clean"');
  }

  Future<void> setTopicArchived(
    String roomId,
    GroupTopic topic,
    bool archived,
  ) async {
    final meta = await metaFor(roomId);
    _requirePerm(meta, GroupPerm.manageTopics);
    final next = [
      for (final t in GroupTopics.clean(meta['topics']))
        t.id == topic.id ? t.copyWith(archived: archived) : t,
    ];
    await _mutateTopics(
      roomId,
      next,
      '${archived ? 'archived' : 'restored'} topic "${topic.name}"',
    );
  }

  Future<void> deleteTopic(String roomId, GroupTopic topic) async {
    final meta = await metaFor(roomId);
    _requirePerm(meta, GroupPerm.manageTopics);
    final next = GroupTopics.clean(
      meta['topics'],
    ).where((t) => t.id != topic.id).toList();
    await _mutateTopics(roomId, next, 'deleted topic "${topic.name}"');
  }

  Future<void> _mutateTopics(
    String roomId,
    List<GroupTopic> topics,
    String detail,
  ) async {
    await _mutate(roomId, (m, now) {
      m['topics'] = topics.map((t) => t.toJson()).toList();
      m['topicsTs'] = now;
      m['topicsBy'] = myId;
    }, audit: (action: 'topic', targetId: '', targetName: '', detail: detail));
  }

  // ---- members ----

  final Map<String, List<GroupMember>> _lastKnownMembers = {};

  /// Derived roster: me + admins + message senders + everyone in
  /// members_seen. You first, then admins, then by name.
  Future<List<GroupMember>> members(
    String roomId, {
    bool includeRemoved = false,
  }) async {
    final meta = await metaFor(roomId);
    final admins = adminsOf(meta);
    final adminIds = admins.map((a) => a.id).toSet();
    final roleById = {for (final r in rolesOf(meta)) r.id: r.role};
    final safety = GroupSafety.fromMeta(meta['safety']);
    final byId = <String, GroupMember>{};

    void merge(GroupMember next) {
      final old = byId[next.id];
      byId[next.id] = old == null
          ? next
          : old.copyWith(
              name: next.name.isNotEmpty && next.name != 'Someone'
                  ? next.name
                  : old.name,
              username: next.username ?? old.username,
              code: next.code ?? old.code,
              country: next.country.isNotEmpty ? next.country : old.country,
              pubkey: next.pubkey ?? old.pubkey,
              lastSeen: next.lastSeen > old.lastSeen
                  ? next.lastSeen
                  : old.lastSeen,
            );
    }

    for (final row in await db.membersSeen(roomId)) {
      merge(
        GroupMember(
          id: row['member_id']! as String,
          name: (row['name'] as String?)?.isNotEmpty == true
              ? row['name']! as String
              : 'Someone',
          username: row['username'] as String?,
          code: row['code'] as String?,
          country: (row['country'] as String?) ?? '',
          pubkey: row['pubkey'] as String?,
          lastSeen: (row['last_seen'] as int?) ?? 0,
        ),
      );
    }
    for (final row in await db.messageSenders(roomId)) {
      merge(
        GroupMember(
          id: row['sender_id']! as String,
          name: (row['sender'] as String?) ?? 'Someone',
          pubkey: row['sender_pubkey'] as String?,
          lastSeen: (row['last_at'] as int?) ?? 0,
        ),
      );
    }
    for (final admin in admins) {
      merge(GroupMember(id: admin.id, name: admin.name));
    }
    final p = profile();
    byId[myId] = GroupMember(
      id: myId,
      name: p.displayName,
      username: p.username,
      code: p.code,
      pubkey: myPubkey.isEmpty ? null : myPubkey,
      isMe: true,
      lastSeen: DateTime.now().millisecondsSinceEpoch,
    );
    final list =
        [
          for (final member in byId.values)
            if (includeRemoved ||
                member.isMe ||
                (safety.stateFor(member.id) != 'removed' &&
                    safety.stateFor(member.id) != 'banned'))
              member.copyWith(
                isAdmin: adminIds.contains(member.id),
                role: (roleById[member.id] ?? GroupRole.member).wire,
              ),
        ]..sort((a, b) {
          if (a.isMe != b.isMe) return a.isMe ? -1 : 1;
          final byRank = GroupRoleX.parse(
            b.role,
          ).rank.compareTo(GroupRoleX.parse(a.role).rank);
          if (byRank != 0) return byRank;
          return a.name.toLowerCase().compareTo(b.name.toLowerCase());
        });
    _lastKnownMembers[roomId] = list;
    return list;
  }

  /// One page of the seen roster (lazy: SQL LIMIT/OFFSET over
  /// members_seen, 50 at a time) so a 5,000-member group never
  /// builds the whole list to show the first screen. Total is
  /// the seen count (me/admins also appear via [members]).
  Future<({List<GroupMember> page, int total, bool hasMore})> membersPage(
    String roomId, {
    int offset = 0,
    int limit = GroupCap.memberPageSize,
    String query = '',
  }) async {
    final meta = await metaFor(roomId);
    final adminIds = adminsOf(meta).map((a) => a.id).toSet();
    final roleById = {for (final r in rolesOf(meta)) r.id: r.role};
    final capped = limit.clamp(1, GroupCap.memberPageSize);
    final rows = await db.membersSeenPage(
      roomId,
      offset: offset,
      limit: capped,
      query: query.trim(),
    );
    final total = await db.membersSeenCount(roomId, query: query);
    final page = [
      for (final row in rows)
        GroupMember(
          id: row['member_id']! as String,
          name: (row['name'] as String?)?.isNotEmpty == true
              ? row['name']! as String
              : 'Someone',
          username: row['username'] as String?,
          code: row['code'] as String?,
          country: (row['country'] as String?) ?? '',
          pubkey: row['pubkey'] as String?,
          lastSeen: (row['last_seen'] as int?) ?? 0,
          isAdmin: adminIds.contains(row['member_id']),
          isMe: row['member_id'] == myId,
          role: (roleById[row['member_id']] ?? GroupRole.member).wire,
        ),
    ];
    return (page: page, total: total, hasMore: offset + page.length < total);
  }

  /// Chat-header facts only (member count + am-I-admin): one meta
  /// read instead of [load]'s full group-info assembly (members
  /// twice, pending requests, changes, held messages — ~9 DB
  /// queries). The chat screen reloads on every state change, so
  /// paying full [load] there was a standing freeze tax. Declared
  /// meta count is authoritative; the seen-roster fallback only
  /// runs when meta declares none.
  Future<({int memberCount, bool iAmAdmin})> headerInfo(String roomId) async {
    final meta = await metaFor(roomId);
    var count = memberCountOf(meta);
    if (count == 0) {
      final seen = await db.membersSeen(roomId);
      count = memberCountOf(meta, seen.length + adminsOf(meta).length + 1);
    }
    return (memberCount: count, iAmAdmin: isAdmin(meta, myId));
  }

  Future<GroupInfoData> load(String roomId) async {
    final chat = await db.chat(roomId);
    if (chat == null) throw StateError('Group not found on this phone.');
    final meta = await metaFor(roomId);
    final safety = GroupSafety.fromMeta(meta['safety']);
    final pending = await pendingRequests(roomId, safety);
    final allMembers = await members(roomId, includeRemoved: true);
    return GroupInfoData(
      chat: chat,
      meta: meta,
      admins: adminsOf(meta),
      safety: safety,
      members: await members(roomId),
      pending: pending,
      changes: await db.memberChanges(roomId),
      iAmAdmin: isAdmin(meta, myId),
      description: GroupMetaProtocol.cleanDescription(meta['description']),
      roles: rolesOf(meta),
      topics: GroupTopics.clean(meta['topics']),
      audit: GroupAudit.clean(meta['audit']).reversed.toList(),
      held: canOf(meta, GroupPerm.approveHeld)
          ? await db.heldMessages(roomId)
          : const [],
      bannedMembers: [
        for (final m in allMembers)
          if (safety.isBanned(m.id)) m,
      ],
      myRole: GroupRoles.roleOf(meta, myId),
      myId: myId,
    );
  }

  // ---- join requests ----

  Future<List<JoinRequest>> pendingRequests(
    String roomId, [
    GroupSafety? safety,
  ]) async {
    final sf =
        safety ?? GroupSafety.fromMeta((await metaFor(roomId))['safety']);
    if (!sf.approveJoin) return const [];
    final now = DateTime.now().millisecondsSinceEpoch;
    final requests = await db.joinRequests(roomId);
    return requests.where((r) {
      if (r.ts < now - 7 * 24 * 60 * 60 * 1000) return false;
      if (sf.stateFor(r.memberId) == 'approved') return false;
      final declinedAt = sf.decisionFor(r.memberId).declinedAt;
      if (declinedAt > 0 &&
          r.ts <= declinedAt + GroupSafety.declinedRetryAfterMs) {
        return false;
      }
      return true;
    }).toList();
  }

  /// Ingest a signed join request from `<room>/joinreq`
  /// (PWA ingressJoinRequest rules).
  Future<bool> ingestJoinRequest(
    String roomId,
    Map<String, dynamic> data,
  ) async {
    final event = NostrEvent.tryParse(data);
    if (event == null || event.kind != 1) return false;
    if (event.tag('g') != roomId || event.tag('c') != 'joinreq') return false;
    if (!await event.verify()) return false;
    Object? decoded;
    try {
      decoded = jsonDecode(event.content);
    } catch (_) {
      return false;
    }
    if (decoded is! Map || decoded['type'] != 'joinreq') return false;
    if (decoded['room'] != roomId) return false;
    final from = decoded['from'];
    final deviceId = GroupMetaProtocol.cleanCtl(decoded['deviceId'], 128);
    final tsRaw = decoded['ts'];
    final ts = tsRaw is num ? tsRaw.toInt() : 0;
    if (from is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(from) ||
        from != event.pubkey ||
        deviceId.isEmpty ||
        ts <= 0) {
      return false;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    if (ts < now - 7 * 24 * 60 * 60 * 1000 || ts > now + 60 * 60 * 1000) {
      return false;
    }
    final meta = await metaFor(roomId);
    // Full group: do not even store new join requests.
    if (GroupCap.isFull(GroupCap.clampCount(meta['memberCount'] as num?))) {
      return false;
    }
    final safety = GroupSafety.fromMeta(meta['safety']);
    if (safety.isBanned(deviceId)) return false;
    if (isFullMeta(meta)) return false;
    if (!safety.approveJoin) return false;
    if (safety.stateFor(deviceId) == 'approved' || isAdmin(meta, deviceId)) {
      return false;
    }
    final declinedAt = safety.decisionFor(deviceId).declinedAt;
    if (declinedAt > 0 && ts <= declinedAt + GroupSafety.declinedRetryAfterMs) {
      return false;
    }
    final name = GroupMetaProtocol.cleanCtl(decoded['name'], 30).trim();
    final code = decoded['code'];
    final request = JoinRequest(
      chatId: roomId,
      memberId: deviceId,
      pubkey: from,
      name: name.isEmpty ? 'Someone' : name,
      code: code is String && RegExp(r'^[0-9A-Z]{4,5}$').hasMatch(code)
          ? code
          : null,
      country: GroupMetaProtocol.cleanCtl(decoded['country'], 2).toUpperCase(),
      ts: ts,
    );
    await db.upsertJoinRequest(request);
    await db.noteMemberSeen(
      roomId,
      memberId: deviceId,
      name: request.name,
      code: request.code,
      country: request.country,
      pubkey: from,
      atMs: ts,
      pubkeyTrusted: true, // signed join request
    );
    onChanged?.call();
    return true;
  }

  Future<bool> publishJoinRequest(String roomId, {bool force = false}) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = _joinReqPublishedAt[roomId] ?? 0;
    if (!force && now - last < 60000) return false;
    final p = profile();
    final content = {
      'type': 'joinreq',
      'room': roomId,
      'from': myPubkey,
      'deviceId': myId,
      'name': GroupMetaProtocol.cleanCtl(p.displayName, 30),
      'code': p.code != null && RegExp(r'^[0-9A-Z]{4,5}$').hasMatch(p.code!)
          ? p.code
          : '',
      'country': '',
      'ts': now,
    };
    final event = await NostrEvent.sign(
      secret: identity.secret,
      kind: 1,
      tags: [
        ['g', roomId],
        ['c', 'joinreq'],
      ],
      content: jsonEncode(content),
      createdAtSeconds: now ~/ 1000,
    );
    _joinReqPublishedAt[roomId] = now;
    return _publish(roomId, event.toJson(), channel: 'joinreq');
  }

  Future<void> decideJoinRequest(
    String roomId,
    JoinRequest request, {
    required bool approve,
  }) async {
    final meta = await metaFor(roomId);
    _requirePerm(meta, GroupPerm.approveMembers);
    if (approve && isFullMeta(meta, (await members(roomId)).length)) {
      throw StateError(
        'This group is full '
        '(${GroupRoles.maxMembers} members).',
      );
    }
    await _mutate(
      roomId,
      (m, now) {
        final safety = GroupSafety.fromMeta(m['safety'])
          ..decide(
            request.memberId,
            approve: approve,
            pub: request.pubkey,
            nowMs: now,
          );
        if (approve) safety.clearRemoved(request.memberId, nowMs: now);
        m['safety'] = safety.toJson();
        m['safetyTs'] = now;
        m['safetyBy'] = myId;
      },
      audit: (
        action: approve ? 'approve' : 'decline',
        targetId: request.memberId,
        targetName: request.name,
        detail: '',
      ),
    );
    await db.deleteJoinRequest(roomId, request.memberId);
    // Silent join above 100 members: no join/approval notices.
    if (approve &&
        GroupCap.silentJoin(GroupCap.clampCount(meta['memberCount'] as num?))) {
      onChanged?.call();
      return;
    }
    await db.addMemberChange(
      MemberChange(
        chatId: roomId,
        memberId: request.memberId,
        name: request.name,
        kind: approve ? 'approved' : 'declined',
        byName: profile().displayName,
        at: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    onChanged?.call();
  }

  // ---- presence (member sightings) ----

  Future<void> ingestPresence(String roomId, Map<String, dynamic> data) async {
    final id = GroupMetaProtocol.cleanCtl(data['id'], 128);
    if (id.isEmpty || id == myId) return;
    // Unsigned presence: its claimed pubkey is NEVER pinned
    // (spoofed presence must not overwrite a bundle pin).
    final known = (await db.membersSeen(
      roomId,
    )).any((r) => r['member_id'] == id);
    final meta = await metaFor(roomId);
    final safety = GroupSafety.fromMeta(meta['safety']);
    await db.noteMemberSeen(
      roomId,
      memberId: id,
      name: GroupMetaProtocol.cleanCtl(data['name'], 30),
      username: data['username'] is String
          ? GroupMetaProtocol.cleanCtl(data['username'], 30)
          : null,
      code: data['code'] is String ? data['code'] as String : null,
      country: GroupMetaProtocol.cleanCtl(data['country'], 2).toUpperCase(),
    );
    // Silent join: above 100 members, joins are not announced
    // (no member-change entry / system noise).
    if (!known &&
        !safety.isBanned(id) &&
        GroupRoles.announceJoin(memberCountOf(meta))) {
      await db.addMemberChange(
        MemberChange(
          chatId: roomId,
          memberId: id,
          name: GroupMetaProtocol.cleanCtl(data['name'], 30).trim().isEmpty
              ? 'Someone'
              : GroupMetaProtocol.cleanCtl(data['name'], 30).trim(),
          kind: 'joined',
          at: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      onChanged?.call();
    }
  }

  Future<void> publishPresence(String roomId) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - (_presencePublishedAt[roomId] ?? 0) < 60000) return;
    _presencePublishedAt[roomId] = now;
    final p = profile();
    await _publish(roomId, {
      'id': myId,
      'name': p.displayName,
      'ts': now,
      'code': p.code ?? '',
      'prov': false,
      'country': '',
      if (p.username != null) 'username': p.username,
      if (myPubkey.isNotEmpty) 'pub': myPubkey,
    }, channel: 'presence');
  }

  // ---- delete for everyone ----

  Future<void> deleteForEveryone(String roomId, Message message) async {
    final meta = await metaFor(roomId);
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!GroupMetaProtocol.canDeleteForEveryone(
      mine: message.mine,
      iAmAdmin: canOf(meta, GroupPerm.deleteMessages),
      messageAtMs: message.createdAt,
      nowMs: now,
      alreadyDeleted: message.deleted,
    )) {
      throw StateError(
        'Only the author or a group admin can delete this for '
        'everyone, within 2 days.',
      );
    }
    final event = {
      'kind': 'delete',
      'v': 1,
      'id': 'd_${Ids.newId('x').substring(2)}',
      'targetId': message.id,
      'byId': myId,
      'byName': profile().displayName,
      'ts': now,
    };
    // Signed proof so native receivers can bind byId to my key;
    // PWA clients ignore the extra field.
    final proof = await NostrEvent.sign(
      secret: identity.secret,
      kind: 1,
      tags: [
        ['g', roomId],
        ['c', 'delete-actor'],
      ],
      content: jsonEncode({
        'type': 'delete-actor',
        'room': roomId,
        'targetId': message.id,
        'byId': myId,
        'ts': now,
      }),
      createdAtSeconds: now ~/ 1000,
    );
    event['proof'] = proof.toJson();
    await db.tombstoneMessage(message.id, profile().displayName);
    // E2EE rooms: PWA clients reject plaintext side events, so
    // the delete must ride as a v2 envelope (proof inside the
    // ciphertext). Encrypt whenever crypto is wired; in an
    // E2EE-flagged room never fall back to plaintext.
    Map<String, dynamic> wire = event;
    final encrypt = encryptSideEvent;
    if (encrypt != null) {
      final envelope = await encrypt(roomId, event);
      if (envelope != null) {
        wire = envelope;
      } else if (meta['e2ee'] == true || roomId.startsWith('dm-')) {
        throw StateError(
          'Encryption unavailable — delete applied on this phone '
          'only, not sent as plaintext.',
        );
      }
    } else if (meta['e2ee'] == true || roomId.startsWith('dm-')) {
      throw StateError(
        'Encryption unavailable — delete applied on this phone '
        'only, not sent as plaintext.',
      );
    }
    await _publish(roomId, wire, channel: 'deletes');
    onChanged?.call();
  }

  /// Apply an incoming delete event (PWA applyDelete gates +
  /// native proof check when present).
  Future<bool> ingestDelete(
    String roomId,
    Map<String, dynamic> data, {
    bool decrypted = false,
    String? envelopeAuthorPub,
  }) async {
    if (data['kind'] != 'delete') return false;
    final targetId = data['targetId'];
    final byId = GroupMetaProtocol.cleanCtl(data['byId'], 128);
    final tsRaw = data['ts'];
    final ts = tsRaw is num ? tsRaw.toInt() : 0;
    if (targetId is! String || targetId.isEmpty || byId.isEmpty || ts <= 0) {
      return false;
    }
    final meta = await metaFor(roomId);
    final isDm = roomId.startsWith('dm-');
    // E2EE room / DM: plaintext side events are rejected; only
    // decrypted v2 inners apply.
    if ((meta['e2ee'] == true || isDm) && !decrypted) return false;
    final message = await db.messageById(targetId);
    if (message == null || message.chatId != roomId) {
      await _storePendingDelete(roomId, {
        ...data,
        if (decrypted) '_decrypted': true,
        '_envelopeAuthor': ?envelopeAuthorPub,
      });
      return false;
    }
    if (message.deleted) return false;
    final isAuthor = message.senderId != null && byId == message.senderId;
    final byAdmin =
        !isDm &&
        !isAuthor &&
        GroupRoles.can(meta, byId, GroupPerm.deleteMessages);
    if (!isAuthor && !byAdmin) return false;
    if (ts - message.createdAt > GroupMetaProtocol.deleteWindowMs) {
      return false;
    }
    // Proof: a present proof must verify+bind. Web deletes may
    // carry NO proof — accept those when the v2 envelope author
    // itself is bound to byId (pin, or the message author's key
    // for an author delete). Plaintext non-E2EE legacy deletes
    // keep the old author/admin gate only.
    final proof = NostrEvent.tryParse(data['proof']);
    if (proof == null && decrypted) {
      final author = envelopeAuthorPub;
      if (author == null || author.isEmpty) return false;
      final bound = await _boundDeviceIds(roomId);
      final envelopeBound =
          bound[author] == byId ||
          (isAuthor && message.senderPubkey == author) ||
          (byId == myId && author == myPubkey);
      if (!envelopeBound) return false;
    }
    if (proof != null) {
      if (!await proof.verify()) return false;
      Object? decoded;
      try {
        decoded = jsonDecode(proof.content);
      } catch (_) {
        return false;
      }
      if (decoded is! Map ||
          decoded['type'] != 'delete-actor' ||
          decoded['room'] != roomId ||
          decoded['targetId'] != targetId ||
          decoded['byId'] != byId) {
        return false;
      }
      final bound = await _boundDeviceIds(roomId);
      final authorPub = message.senderPubkey;
      final boundOk =
          bound[proof.pubkey] == byId ||
          (isAuthor && authorPub != null && proof.pubkey == authorPub) ||
          (byId == myId && proof.pubkey == myPubkey);
      if (!boundOk) return false;
    }
    final byName = GroupMetaProtocol.cleanCtl(data['byName'], 30).trim();
    await db.tombstoneMessage(targetId, byName.isEmpty ? 'Someone' : byName);
    onChanged?.call();
    return true;
  }

  Future<void> _storePendingDelete(
    String roomId,
    Map<String, dynamic> data,
  ) async {
    final key = 'pending_deletes:$roomId';
    final existing = await db.setting(key);
    var list = <dynamic>[];
    if (existing != null) {
      try {
        final decoded = jsonDecode(existing);
        if (decoded is List) list = decoded;
      } catch (_) {}
    }
    list.removeWhere((e) => e is Map && e['targetId'] == data['targetId']);
    list.add(data);
    if (list.length > 100) list = list.sublist(list.length - 100);
    await db.setSetting(key, jsonEncode(list));
  }

  /// A message just filed may already have a delete waiting.
  Future<void> applyPendingDelete(String roomId, String messageId) async {
    final key = 'pending_deletes:$roomId';
    final existing = await db.setting(key);
    if (existing == null) return;
    List<dynamic> list;
    try {
      final decoded = jsonDecode(existing);
      list = decoded is List ? decoded : [];
    } catch (_) {
      return;
    }
    for (final entry in list.whereType<Map<String, dynamic>>()) {
      if (entry['targetId'] == messageId) {
        await ingestDelete(
          roomId,
          entry,
          decrypted: entry['_decrypted'] == true,
          envelopeAuthorPub: entry['_envelopeAuthor'] as String?,
        );
      }
    }
  }

  // ---- send gate + inbound moderation (event-apply) ----

  /// UI/sender-side gate. Throws StateError with a user-facing
  /// reason. Automod *hold* verdicts pass through (receivers
  /// file them in the approve queue); *block* verdicts, slow
  /// mode, announcement-only, @all/@admin without the perm,
  /// and banned/removed/waiting states refuse here.
  Future<void> requireCanSend(String roomId, {String text = ''}) async {
    final meta = await metaFor(roomId);
    final safety = GroupSafety.fromMeta(meta['safety']);
    final role = GroupRoles.roleOf(meta, myId);
    final chat = await db.chat(roomId);
    if (chat != null && (chat.joinState == 'banned' || safety.isBanned(myId))) {
      throw StateError('You were banned from this group.');
    }
    if (chat != null &&
        (chat.joinState == 'removed' ||
            // Epoch matters: a removal older than my latest
            // (re)join attempt no longer blocks sending —
            // without it a rejoined member could never send.
            (safety.stateFor(myId, joinedAfterMs: chat.createdAt) ==
                    'removed' &&
                !role.isPrivileged))) {
      throw StateError(
        'You were removed from this group. '
        'Rejoin with the invite link.',
      );
    }
    if (chat != null &&
        (chat.joinState == 'waiting' || chat.joinState == 'declined')) {
      throw StateError('Waiting for an admin to approve you.');
    }
    if (chat != null && chat.joinState == 'full') {
      throw StateError(
        'This group is full '
        '(${GroupRoles.maxMembers} members).',
      );
    }
    if (SendGate.announcementBlocks(
      announcementOnly: safety.announcementOnly,
      role: role,
    )) {
      throw StateError(
        'Only group admins and moderators can '
        'send messages here.',
      );
    }
    if ((Automod.mentionsAll(text) || Automod.mentionsAdmin(text)) &&
        !canOf(meta, GroupPerm.mentionAll)) {
      throw StateError(
        'Only group admins and moderators can '
        'use @all / @admin here.',
      );
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    if (safety.slowSec > 0 && !role.isPrivileged) {
      final times = await db.senderMessageTimes(roomId, myId, limit: 1);
      final wait = SendGate.slowWaitMs(
        slowSec: safety.slowSec,
        role: role,
        lastSentAtMs: times.firstOrNull ?? 0,
        nowMs: now,
      );
      if (wait > 0) {
        final secs = (wait / 1000).ceil();
        throw StateError(
          'Slow mode is on — wait $secs '
          '${secs == 1 ? 'second' : 'seconds'} before sending again.',
        );
      }
    }
    final verdict = await _automodFor(
      roomId,
      meta,
      senderId: myId,
      role: role,
      text: text,
      messageAtMs: now,
    );
    if (verdict.verdict == AutomodVerdict.block) {
      throw StateError('${verdict.reason}.');
    }
  }

  Future<AutomodResult> _automodFor(
    String roomId,
    Map<String, dynamic> meta, {
    required String senderId,
    required GroupRole role,
    required String text,
    required int messageAtMs,
  }) async {
    final safety = GroupSafety.fromMeta(meta['safety']);
    final config = AutomodConfig.fromSafety(safety.raw);
    if (!config.enabled && safety.keywords.isEmpty) {
      return const AutomodResult(AutomodVerdict.allow);
    }
    final times = await db.senderMessageTimes(roomId, senderId);
    var memberSince = 0;
    for (final row in await db.membersSeen(roomId)) {
      if (row['member_id'] == senderId) {
        memberSince =
            (row['joined_at'] as int?) ?? (row['last_seen'] as int?) ?? 0;
      }
    }
    if (memberSince == 0) memberSince = messageAtMs;
    return Automod.evaluate(
      config: config,
      keywords: safety.keywords,
      senderRole: role,
      text: text,
      messageAtMs: messageAtMs,
      recentTimestampsMs: times,
      memberSinceMs: memberSince,
    );
  }

  /// Receiver-side event-apply gate for one inbound group
  /// message. Returns allow / hold (approve queue) / block
  /// (drop). Live messages only for slow/automod/announcement/
  /// mention rules (history backfill is never retroactively
  /// held); banned/removed senders are dropped for messages
  /// sent after the ban/removal.
  Future<AutomodResult> evaluateInbound(String roomId, Message message) async {
    var senderId = message.senderId ?? '';
    // Resolve a missing fromId from the pinned author key; an
    // unidentifiable group sender is not filed (spoofing).
    if (senderId.isEmpty && message.senderPubkey != null) {
      senderId = await db.boundDeviceId(roomId, message.senderPubkey!) ?? '';
    }
    if (senderId == myId) return const AutomodResult(AutomodVerdict.allow);
    final meta = await metaFor(roomId);
    if (senderId.isEmpty) {
      // Unidentifiable sender: approval groups fail closed;
      // open groups file a locked placeholder for key heal
      // (content rules re-run at unlock in retryLocked).
      final sf = GroupSafety.fromMeta(meta['safety']);
      if (sf.approveJoin) {
        return const AutomodResult(AutomodVerdict.block, 'Unknown sender');
      }
      return message.locked
          ? const AutomodResult(AutomodVerdict.allow)
          : const AutomodResult(AutomodVerdict.block, 'Unknown sender');
    }
    final safety = GroupSafety.fromMeta(meta['safety']);
    final role = GroupRoles.roleOf(meta, senderId);
    // Spoofed fromId: pinned binding must match the author key.
    if (message.senderPubkey != null) {
      final boundPub = await db.boundPubkey(roomId, senderId);
      if (boundPub != null && boundPub != message.senderPubkey) {
        return const AutomodResult(AutomodVerdict.block, 'Sender mismatch');
      }
      final boundDevice = await db.boundDeviceId(roomId, message.senderPubkey!);
      if (boundDevice != null && boundDevice != senderId) {
        return const AutomodResult(AutomodVerdict.block, 'Sender mismatch');
      }
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    // Backdate clamp for moderation timing: a stamp far in the
    // past/future cannot evade slow/new-member/ban windows.
    final effectiveTs = message.createdAt.clamp(
      now - 15 * 60 * 1000,
      now + 5 * 60 * 1000,
    );
    var joinedAfter = 0;
    for (final row in await db.membersSeen(roomId)) {
      if (row['member_id'] == senderId) {
        joinedAfter = (row['joined_at'] as int?) ?? 0;
      }
    }
    if (!role.isPrivileged) {
      // Membership gate on receipt: unapproved / declined /
      // removed / banned senders are not filed. Genuine pre-ban
      // history (stamp before the decision AND not backdated
      // into the live window) still files.
      final state = safety.stateFor(senderId, joinedAfterMs: joinedAfter);
      final bannedAt = safety.bannedAt(senderId);
      final removedAt = safety.removedAt(senderId);
      final decisionAt = bannedAt > removedAt ? bannedAt : removedAt;
      final preDecisionHistory =
          decisionAt > 0 &&
          message.createdAt < decisionAt &&
          message.createdAt < now - 24 * 60 * 60 * 1000;
      if ((state == 'banned' || state == 'removed') && !preDecisionHistory) {
        return AutomodResult(AutomodVerdict.block, 'Not a member ($state)');
      }
      if (safety.approveJoin && (state == 'waiting' || state == 'declined')) {
        return const AutomodResult(
          AutomodVerdict.block,
          'Not an approved member',
        );
      }
    }
    // Full-payload text: caption + filename + poll/contact/event
    // fields all count for keyword/@all checks.
    final payloadText = [
      if (!message.locked) message.body,
      message.mediaName ?? '',
      message.poll?.question ?? '',
      ...?message.poll?.options,
      message.contact?.fallbackText ?? '',
      message.event?.title ?? '',
      message.event?.description ?? '',
    ].join(' ');
    if (role.isPrivileged) {
      return const AutomodResult(AutomodVerdict.allow);
    }
    if (safety.announcementOnly && effectiveTs >= safety.announcementSince) {
      return const AutomodResult(
        AutomodVerdict.block,
        'Announcement-only group',
      );
    }
    if ((Automod.mentionsAll(payloadText) ||
            Automod.mentionsAdmin(payloadText)) &&
        !GroupRoles.can(meta, senderId, GroupPerm.mentionAll)) {
      return const AutomodResult(
        AutomodVerdict.block,
        '@all/@admin is admin-only here',
      );
    }
    final live = message.createdAt >= now - 24 * 60 * 60 * 1000;
    if (live && safety.slowSec > 0 && effectiveTs >= safety.slowSince) {
      final times = await db.senderMessageTimes(roomId, senderId);
      final previous = times
          .where((t) => t < effectiveTs && t != message.createdAt)
          .fold<int>(0, (a, b) => b > a ? b : a);
      if (previous > 0 &&
          effectiveTs - previous < safety.slowSec * 1000 &&
          message.createdAt - previous < safety.slowSec * 1000) {
        return const AutomodResult(AutomodVerdict.block, 'Slow mode');
      }
    }
    // Keyword rule applies to backfill too; rate/new-member
    // rules use the clamped effective time for live traffic.
    return _automodFor(
      roomId,
      meta,
      senderId: senderId,
      role: role,
      text: payloadText,
      messageAtMs: live ? effectiveTs : message.createdAt,
    );
  }

  // ---- held-message approve queue ----

  Future<void> approveHeld(String roomId, HeldMessage held) async {
    final meta = await metaFor(roomId);
    _requirePerm(meta, GroupPerm.approveHeld);
    await db.insertIncoming(
      held.fullMessage ??
          Message(
            id: held.id,
            chatId: roomId,
            sender: held.sender,
            senderId: held.senderId,
            senderPubkey: held.senderPubkey,
            body: held.body,
            createdAt: held.createdAt,
            mine: false,
            status: MessageStatus.sent,
            mediaName: held.mediaName,
          ),
      countUnread: false,
    );
    await db.deleteHeldMessage(held.id);
    await _auditOnly(
      roomId,
      action: 'held-approve',
      targetId: held.senderId ?? '',
      targetName: held.sender,
    );
    onChanged?.call();
  }

  Future<void> rejectHeld(String roomId, HeldMessage held) async {
    final meta = await metaFor(roomId);
    _requirePerm(meta, GroupPerm.approveHeld);
    await db.deleteHeldMessage(held.id);
    await _auditOnly(
      roomId,
      action: 'held-reject',
      targetId: held.senderId ?? '',
      targetName: held.sender,
    );
    onChanged?.call();
  }

  Future<void> _auditOnly(
    String roomId, {
    required String action,
    String targetId = '',
    String targetName = '',
    String detail = '',
  }) async {
    await _mutate(
      roomId,
      (m, now) {},
      audit: (
        action: action,
        targetId: targetId,
        targetName: targetName,
        detail: detail,
      ),
    );
  }
}
