import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';

import '../core/ids.dart';
import 'api_client.dart';
import 'database.dart';
import 'group_meta.dart';
import 'identity_service.dart';
import 'models.dart';
import 'scale_policy.dart';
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
    this.seenCount = 0,
    this.hasMoreMembers = false,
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

  /// Members in the first roster page only — [members] is one
  /// lazy page (see GroupService.membersPage), never the whole
  /// 100k roster. [seenCount] is the indexed COUNT(*) behind it.
  final int seenCount;
  final bool hasMoreMembers;

  int get memberCount {
    final declared = GroupScale.clampMemberCount(
      meta['memberCount'] is num ? meta['memberCount'] as num : null,
    );
    final seen = seenCount > members.length ? seenCount : members.length;
    return declared > seen ? declared : seen;
  }

  bool get isFull => GroupScale.isFull(memberCount);
  bool get isAlmostFull => GroupScale.isAlmostFull(memberCount);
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
/// - No key bundles in this build (E2EE slice), so the actor
///   proof's device binding is learned from signed messages,
///   presence and join requests in members_seen instead of the
///   PWA's signed bundle. An admin this device has never seen
///   sign anything cannot yet change gated fields here; their
///   name/logo/description still apply.
/// - Meta/joinreq/delete/presence ride MQTT + Nostr relays
///   (slice 8), like the PWA.
/// - Delete-for-everyone in a room the PWA has flipped to E2EE:
///   PWA clients reject plaintext side events there, so a native
///   delete may only take effect on native/non-encrypted rooms
///   until E2EE lands. The tombstone always applies locally.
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
  final PresenceSampler _presenceSampler = PresenceSampler();
  final Map<String, int> _presenceWrittenAt = {};

  /// True while presence ingest is being sampled (mega-group):
  /// any online count derived from presence is approximate.
  bool get presenceSampled =>
      _presenceSampler.sampledRecently(DateTime.now().millisecondsSinceEpoch);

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
    'e2ee': false,
    'e2eeTs': 0,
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

  /// Actor-proof binding for ONE pubkey (the _actorEv signer).
  /// Loading the whole roster to answer this was O(members) per
  /// meta apply — untenable at 100k.
  Future<String> _boundDeviceId(String roomId, String pubkey) async =>
      pubkey.isEmpty ? '' : (await db.memberIdForPubkey(roomId, pubkey) ?? '');

  Future<bool> _verify(
    Map<String, dynamic> meta, {
    required String roomId,
    required String actorId,
    required String clockField,
    required bool requireBound,
  }) async {
    final signerPub = NostrEvent.tryParse(meta['_actorEv'])?.pubkey ?? '';
    final bound = await _boundDeviceId(roomId, signerPub);
    return GroupMetaProtocol.verifyActor(
      meta,
      actorId: actorId,
      clockField: clockField,
      roomId: roomId,
      requireBound: requireBound,
      boundDeviceId: (pub) => pub == signerPub ? bound : '',
      myPubkey: myPubkey,
      myDeviceId: myId,
    );
  }

  // ---- apply incoming meta (PWA applyMeta, per-field clocks) ----

  /// Apply one incoming meta object. Returns true when anything
  /// visible changed. Gated fields follow the PWA rules exactly:
  /// admins bootstrap-or-admin+proof, timer admin+proof once
  /// admins exist, safety admin+proof always.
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
    if (nameTs >= storedClock('nameTs')) {
      final name = GroupMetaProtocol.cleanName(data['name']);
      if (name.isNotEmpty && name != meta['name']) {
        meta['name'] = name;
        changed = true;
      }
      if (nameTs > storedClock('nameTs')) meta['nameTs'] = nameTs;
    }
    final logoTs = GroupMetaProtocol.clock(data['logoTs'], gts, nowMs: now);
    if (logoTs >= storedClock('logoTs')) {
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
      if (descTs >= storedClock('descriptionTs')) {
        final next = GroupMetaProtocol.cleanDescription(data['description']);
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
        final ok = adminsBefore.isNotEmpty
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
                  );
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
    final adminsNow = adminsOf(meta);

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
            adminsNow.any((a) => a.id == by) &&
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
      if (adminsNow.isNotEmpty &&
          by.isNotEmpty &&
          adminsNow.any((a) => a.id == by) &&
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

    // Member count: monotonic; an increase above what this device
    // has itself seen needs a bound proof (poisoning guard).
    final memberCountTs = GroupMetaProtocol.clock(
      data['memberCountTs'],
      gts,
      nowMs: now,
    );
    if (data['memberCount'] is num &&
        memberCountTs >= storedClock('memberCountTs')) {
      final count = GroupScale.clampMemberCount(data['memberCount'] as num);
      final current = (meta['memberCount'] as num?)?.toInt() ?? 0;
      if (count > current) {
        final seen = await db.membersSeenCount(roomId);
        final by = GroupMetaProtocol.cleanCtl(data['memberCountBy'], 128);
        final allowed =
            count <= seen ||
            (by.isNotEmpty &&
                await _verify(
                  data,
                  roomId: roomId,
                  actorId: by,
                  clockField: 'memberCountTs',
                  requireBound: true,
                ));
        if (allowed) {
          meta['memberCount'] = count;
          meta['memberCountTs'] = memberCountTs;
          meta['memberCountBy'] = by;
          changed = true;
        }
      } else if (memberCountTs > storedClock('memberCountTs')) {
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
    // Admin-gated fields this build preserves but does not edit.
    for (final (field, clockField, byField) in [
      ('welcome', 'welcomeTs', 'welcomeBy'),
      ('topics', 'topicsTs', 'topicsBy'),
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
    // Epoch grandfathering: joined locally at/before approval
    // was enabled (or legacy chat with no join time) stays in.
    final state = !safety.approveJoin || isAdmin(meta, myId)
        ? 'joined'
        : safety.stateFor(
            myId,
            memberSinceMs: chat.createdAt > 0
                ? chat.createdAt
                : safety.approveSince,
          );
    if (state != chat.joinState) {
      await db.upsertChat(chat.copyWith(joinState: state));
      onChanged?.call();
    }
    if (state == 'waiting') {
      unawaited(publishJoinRequest(roomId));
    }
  }

  // ---- publish / mutate ----

  /// Sign + publish the current meta retained on `<room>/meta`,
  /// and refresh the server share preview. Local save happens
  /// first so an offline edit is never lost.
  Future<void> publishMeta(String roomId) async {
    final meta = await metaFor(roomId);
    meta['ts'] = DateTime.now().millisecondsSinceEpoch;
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
    void Function(Map<String, dynamic> meta, int now) change,
  ) async {
    final meta = await metaFor(roomId);
    final now = DateTime.now().millisecondsSinceEpoch;
    change(meta, now);
    // Member count only ever grows (PWA monotonic rule).
    final derived = await knownMemberCount(roomId);
    final declared = (meta['memberCount'] as num?)?.toInt() ?? 0;
    if (derived > declared) {
      meta['memberCount'] = derived;
      meta['memberCountTs'] = now;
      meta['memberCountBy'] = myId;
    }
    await db.saveGroupMetaJson(roomId, meta);
    await publishMeta(roomId);
    return meta;
  }

  void _requireAdmin(Map<String, dynamic> meta, {bool bootstrapOk = false}) {
    final admins = adminsOf(meta);
    if (admins.isEmpty && bootstrapOk) return;
    if (!admins.any((a) => a.id == myId)) {
      throw StateError(
        admins.isEmpty
            ? 'Become an admin first to change this.'
            : 'Only group admins can change this.',
      );
    }
  }

  Future<void> setName(String roomId, String name) async {
    final clean = GroupMetaProtocol.cleanName(name);
    if (clean.isEmpty) throw ArgumentError('Group name cannot be empty.');
    await _mutate(roomId, (meta, now) {
      meta['name'] = clean;
      meta['nameTs'] = now;
    });
  }

  /// [dataUrl] '' removes the photo.
  Future<void> setLogo(String roomId, String dataUrl) async {
    final logo = GroupMetaProtocol.validLogo(dataUrl);
    if (logo == null) {
      throw ArgumentError('That photo is too large or not an image.');
    }
    await _mutate(roomId, (meta, now) {
      meta['logo'] = logo;
      meta['logoTs'] = now;
    });
  }

  Future<void> setDescription(String roomId, String text) async {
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
    _requireAdmin(meta, bootstrapOk: true);
    await _mutate(roomId, (m, now) {
      m['disappear'] = ms;
      m['disappearTs'] = now;
      m['disappearBy'] = myId;
    });
  }

  Future<void> setApproveJoin(String roomId, bool value) async {
    final meta = await metaFor(roomId);
    _requireAdmin(meta);
    await _mutate(roomId, (m, now) {
      final safety = GroupSafety.fromMeta(m['safety'])
        ..setApproveJoin(value, now);
      // Grandfather current members so switching approval on
      // does not lock them out. Small groups enumerate everyone
      // into the explicit list (legacy exact behaviour). Large
      // groups must NOT: 100k ids in meta would be megabytes
      // republished on every edit — epoch grandfathering
      // (approveSince + first-seen) covers them instead.
      if (value) {
        final seen = _lastKnownMembers[roomId] ?? const <GroupMember>[];
        if (seen.length <= GroupScale.enumerateGrandfatherUpTo) {
          for (final member in seen) {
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
      }
      m['safety'] = safety.toJson();
      m['safetyTs'] = now;
      m['safetyBy'] = myId;
    });
  }

  Future<void> setAnnouncementOnly(String roomId, bool value) async {
    final meta = await metaFor(roomId);
    _requireAdmin(meta);
    await _mutate(roomId, (m, now) {
      final safety = GroupSafety.fromMeta(m['safety']);
      safety.raw['announcement'] = value;
      safety.raw['announcementSince'] = value ? now : 0;
      m['safety'] = safety.toJson();
      m['safetyTs'] = now;
      m['safetyBy'] = myId;
    });
  }

  /// Make/remove an admin. Bootstrap: while the list is empty
  /// anyone may claim the first seat (for themselves).
  Future<void> setAdmin(String roomId, GroupMember member, bool make) async {
    final meta = await metaFor(roomId);
    _requireAdmin(meta, bootstrapOk: member.isMe && make);
    final before = adminsOf(meta);
    await _mutate(roomId, (m, now) {
      final admins = adminsOf(m);
      if (make && !admins.any((a) => a.id == member.id)) {
        admins.add(AdminEntry(id: member.id, name: member.name));
      }
      if (!make) admins.removeWhere((a) => a.id == member.id);
      m['admins'] = admins.map((a) => a.toJson()).toList();
      m['adminsTs'] = now;
      m['adminsBy'] = myId;
    });
    await _recordAdminDiff(
      roomId,
      before,
      adminsOf(await metaFor(roomId)),
      myId,
      DateTime.now().millisecondsSinceEpoch,
    );
    onChanged?.call();
  }

  // ---- members ----

  final Map<String, List<GroupMember>> _lastKnownMembers = {};

  /// Derived roster: me + admins + message senders + everyone in
  /// members_seen. You first, then admins, then by name.
  ///
  /// LEGACY / small-group path: materialises the whole roster.
  /// UI and hot paths use [membersPage]; this remains for tests
  /// and approval grandfathering in small groups.
  Future<List<GroupMember>> members(String roomId) async {
    final meta = await metaFor(roomId);
    final admins = adminsOf(meta);
    final adminIds = admins.map((a) => a.id).toSet();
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
            member.copyWith(isAdmin: adminIds.contains(member.id)),
        ]..sort((a, b) {
          if (a.isMe != b.isMe) return a.isMe ? -1 : 1;
          if (a.isAdmin != b.isAdmin) return a.isAdmin ? -1 : 1;
          return a.name.toLowerCase().compareTo(b.name.toLowerCase());
        });
    // Only cache small rosters (approval grandfathering); a 100k
    // list pinned in memory per room is exactly what we avoid.
    if (list.length <= GroupScale.enumerateGrandfatherUpTo) {
      _lastKnownMembers[roomId] = list;
    } else {
      _lastKnownMembers.remove(roomId);
    }
    return list;
  }

  /// Known member count without materialising the roster:
  /// max(declared meta count, indexed seen COUNT(*) + me).
  Future<int> knownMemberCount(String roomId) async {
    final meta = await metaFor(roomId);
    final declared = GroupScale.clampMemberCount(
      meta['memberCount'] is num ? meta['memberCount'] as num : null,
    );
    final seen = await db.membersSeenCount(roomId) + 1;
    return declared > seen ? declared : seen;
  }

  Future<bool> isFull(String roomId) async =>
      GroupScale.isFull(await knownMemberCount(roomId));

  GroupMember _memberFromRow(Map<String, Object?> row, Set<String> adminIds) =>
      GroupMember(
        id: row['member_id']! as String,
        name: (row['name'] as String?)?.isNotEmpty == true
            ? row['name']! as String
            : 'Someone',
        username: row['username'] as String?,
        code: row['code'] as String?,
        country: (row['country'] as String?) ?? '',
        pubkey: row['pubkey'] as String?,
        isAdmin: adminIds.contains(row['member_id']),
        lastSeen: (row['last_seen'] as int?) ?? 0,
      );

  /// One lazy roster page for Group info: indexed SQL over
  /// members_seen (name/@username/code search included), with
  /// me + admins pinned on the first page. [offset] counts
  /// non-pinned rows. Returns the page, the total matching
  /// count, and whether more pages exist. O(page) at any size.
  Future<({List<GroupMember> members, int total, bool hasMore})> membersPage(
    String roomId, {
    String query = '',
    int offset = 0,
    int limit = GroupScale.rosterPageSize,
  }) async {
    final meta = await metaFor(roomId);
    final admins = adminsOf(meta);
    final adminIds = admins.map((a) => a.id).toSet();
    final pinnedIds = <String>[myId, ...adminIds.where((id) => id != myId)];
    final q = query.trim().toLowerCase();
    bool matches(GroupMember m) =>
        q.isEmpty ||
        m.name.toLowerCase().contains(q) ||
        (m.username ?? '').toLowerCase().contains(q) ||
        (m.code ?? '').toLowerCase().contains(q);

    final pinned = <GroupMember>[];
    if (offset == 0) {
      final p = profile();
      final me = GroupMember(
        id: myId,
        name: p.displayName,
        username: p.username,
        code: p.code,
        pubkey: myPubkey.isEmpty ? null : myPubkey,
        isAdmin: adminIds.contains(myId),
        isMe: true,
        lastSeen: DateTime.now().millisecondsSinceEpoch,
      );
      if (matches(me)) pinned.add(me);
      for (final admin in admins) {
        if (admin.id == myId) continue;
        final row = await db.memberSeen(roomId, admin.id);
        final member = row == null
            ? GroupMember(id: admin.id, name: admin.name, isAdmin: true)
            : _memberFromRow(row, adminIds);
        if (matches(member)) pinned.add(member);
      }
    }
    final rows = await db.membersSeenPage(
      roomId,
      query: query,
      limit: limit,
      offset: offset,
      excludeIds: pinnedIds,
    );
    final restTotal = await db.membersSeenCount(
      roomId,
      query: query,
      excludeIds: pinnedIds,
    );
    return (
      members: [...pinned, for (final r in rows) _memberFromRow(r, adminIds)],
      total: restTotal + pinned.length,
      hasMore: offset + rows.length < restTotal,
    );
  }

  Future<GroupInfoData> load(String roomId) async {
    final chat = await db.chat(roomId);
    if (chat == null) throw StateError('Group not found on this phone.');
    final meta = await metaFor(roomId);
    final safety = GroupSafety.fromMeta(meta['safety']);
    final pending = await pendingRequests(roomId, safety);
    final firstPage = await membersPage(roomId);
    return GroupInfoData(
      chat: chat,
      meta: meta,
      admins: adminsOf(meta),
      safety: safety,
      members: firstPage.members,
      seenCount: firstPage.total,
      hasMoreMembers: firstPage.hasMore,
      pending: pending,
      changes: await db.memberChanges(roomId),
      iAmAdmin: isAdmin(meta, myId),
      description: GroupMetaProtocol.cleanDescription(meta['description']),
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
    // First page only for the admin badge/list; a join storm in
    // a mega-group must not load every request to render info.
    final requests = await db.joinRequests(
      roomId,
      limit: GroupScale.pendingPageSize,
    );
    final pending = <JoinRequest>[];
    for (final r in requests) {
      if (r.ts < now - 7 * 24 * 60 * 60 * 1000) continue;
      // Epoch grandfathering keys off when this phone first saw
      // the member, never the request timestamp: a fresh joiner
      // whose clock/request predates approveSince must still wait.
      final seen = await db.memberSeen(roomId, r.memberId);
      final firstSeen = (seen?['first_seen'] as int?) ?? 0;
      if (sf.stateFor(r.memberId, memberSinceMs: firstSeen) == 'approved') {
        continue;
      }
      final declinedAt = sf.decisionFor(r.memberId).declinedAt;
      if (declinedAt > 0 && r.ts <= declinedAt + 24 * 60 * 60 * 1000) {
        continue;
      }
      pending.add(r);
    }
    return pending;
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
    final safety = GroupSafety.fromMeta(meta['safety']);
    if (!safety.approveJoin) return false;
    final prior = await db.memberSeen(roomId, deviceId);
    final firstSeen = (prior?['first_seen'] as int?) ?? 0;
    if (safety.stateFor(deviceId, memberSinceMs: firstSeen) == 'approved' ||
        isAdmin(meta, deviceId)) {
      return false;
    }
    final declinedAt = safety.decisionFor(deviceId).declinedAt;
    if (declinedAt > 0 && ts <= declinedAt + 24 * 60 * 60 * 1000) return false;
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
      // Arrival time, not the claimed request ts: first_seen
      // drives epoch grandfathering and must not be backdatable.
      atMs: now,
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
    _requireAdmin(meta);
    await _mutate(roomId, (m, now) {
      final safety = GroupSafety.fromMeta(m['safety'])
        ..decide(
          request.memberId,
          approve: approve,
          pub: request.pubkey,
          nowMs: now,
        );
      m['safety'] = safety.toJson();
      m['safetyTs'] = now;
      m['safetyBy'] = myId;
    });
    await db.deleteJoinRequest(roomId, request.memberId);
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
    final now = DateTime.now().millisecondsSinceEpoch;
    // Sampled ingest: in a 100k group heartbeats arrive far
    // faster than any phone should write SQLite rows. Dropped
    // heartbeats are harmless (next one lands within the
    // publish interval; message senders are always recorded).
    if (!_presenceSampler.allow(now)) return;
    // Same member again within 10 min: last_seen freshness is
    // not worth a SELECT+INSERT per heartbeat.
    final key = '$roomId|$id';
    if (now - (_presenceWrittenAt[key] ?? 0) < 10 * 60 * 1000) return;
    if (_presenceWrittenAt.length > 5000) _presenceWrittenAt.clear();
    _presenceWrittenAt[key] = now;
    final pub = data['pub'];
    await db.noteMemberSeen(
      roomId,
      memberId: id,
      name: GroupMetaProtocol.cleanCtl(data['name'], 30),
      username: data['username'] is String
          ? GroupMetaProtocol.cleanCtl(data['username'], 30)
          : null,
      code: data['code'] is String ? data['code'] as String : null,
      country: GroupMetaProtocol.cleanCtl(data['country'], 2).toUpperCase(),
      pubkey: pub is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(pub)
          ? pub
          : null,
    );
  }

  Future<void> publishPresence(String roomId) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    // Interval grows with group size (60s small -> 30min at
    // 100k) plus a deterministic per-device jitter, so a
    // mega-group's heartbeats spread instead of thundering.
    final known = await knownMemberCount(roomId);
    final interval = GroupScale.presenceIntervalMs(known);
    final jitter = GroupScale.presenceJitterMs(roomId, myId, interval ~/ 2);
    if (now - (_presencePublishedAt[roomId] ?? 0) < interval + jitter) {
      return;
    }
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
      iAmAdmin: isAdmin(meta, myId),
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
      } else if (meta['e2ee'] == true) {
        throw StateError(
          'Encryption unavailable — delete applied on this phone '
          'only, not sent as plaintext.',
        );
      }
    } else if (meta['e2ee'] == true) {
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
    // E2EE room: plaintext side events are rejected (PWA
    // tagPlainSide/actorVerified); only decrypted v2 inners apply.
    if (meta['e2ee'] == true && !decrypted) return false;
    final message = await db.messageById(targetId);
    if (message == null || message.chatId != roomId) {
      await _storePendingDelete(roomId, {
        ...data,
        if (decrypted) '_decrypted': true,
      });
      return false;
    }
    if (message.deleted) return false;
    final isAuthor = message.senderId != null && byId == message.senderId;
    final byAdmin = !isAuthor && isAdmin(meta, byId);
    if (!isAuthor && !byAdmin) return false;
    if (ts - message.createdAt > GroupMetaProtocol.deleteWindowMs) {
      return false;
    }
    // Proof: required when the room is E2EE-flagged or a proof is
    // present; bound to the author's/admin's known pubkey.
    final proof = NostrEvent.tryParse(data['proof']);
    if (proof != null || meta['e2ee'] == true) {
      if (proof == null || !await proof.verify()) return false;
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
      final bound = await _boundDeviceId(roomId, proof.pubkey);
      final authorPub = message.senderPubkey;
      final boundOk =
          bound == byId ||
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
        );
      }
    }
  }
}
