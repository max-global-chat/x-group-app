# Group cap: strict 5,000 members

X Group groups hold **at most 5,000 members, exactly**. There is no
>5,000 / 100k mode; that direction was cancelled on 20 Dec 2026.
Everything below is about staying fast and calm *within* the cap.

## Policy (`GroupCap` in `lib/data/group_meta.dart`)

| Rule | Value |
|---|---|
| Hard cap | 5,000 members |
| Almost-full warning | 4,500 |
| Silent join (no join notices) | known count > 100 |
| Smart notifications (mentions-only option, default on) | known count > 500 |
| `@all` / `@admin` / `@admins` admin-only | known count > 32 |
| Member list page size | 50 |

Counting is the existing monotonic group-meta `memberCount`, clamped
to 5,000 on every read/write. Leavers are not tracked, so the count
can over-count and a full group can stay full — fail-safe for the cap,
never fail-open. Existing members are **never locked out**: full only
refuses *new* joins, approvals, add-members and invite sharing.

## Native enforcement

- Join check: known count ≥ 5,000 → join state `full` (banner +
  composer hidden + subtitle "Group full (5,000)"); 4,999 admits.
- Join requests into a full group are not stored; admin approval into
  a full group throws, decline still works.
- Share-invite and add-members explain the full state instead of
  opening their flows.
- Sync: `full` chats do not pull/ingest messages or register for FCM
  (meta can still arrive); outbox flush already required `joined`.
- Roster storage bounded: `noteMemberSeen` refuses a 5,001st distinct
  sighting per chat.
- Members UI: paginated 50/page, search resets paging, rows built via
  `ListView.builder` (only on-screen rows build); lazy SQL page API
  `membersSeenPage` (LIMIT/OFFSET, most-recently-seen first, optional
  name/@username/code search) behind `GroupService.membersPage`.
- Sender-key rotation cost is O(256), not O(n): distribution fans out
  immediately to the 256 most-recently-seen members
  (`SignalCrypto.fanoutLimit`); the rest heal lazily via the existing
  bundle/key-request/locked-placeholder path when they next open the
  group. Trade-off: an inactive member beyond the fanout may first
  see a locked placeholder until heal.
- Silent join > 100: approved-join member-change history is skipped.
- Smart notifications > 500 (Settings → "Large groups: mentions
  only", default on): notify only when the message mentions my
  @username/display name, or `@all`/`@admin`/`@admins` from an admin.
  Messages still arrive and count unread/badge. Locked messages are
  not mention-filtered (body unavailable) and still notify.
- `@all`/`@admin`/`@admins` from a non-admin above 32 known members
  is blocked at send with a clear error.

## Web enforcement (`~/workspace/global-chat/index.html`, separate patch)

Already present: `GROUP_MEMBER_CAP=5000`, almost-full at 4,500,
monotonic clamped meta count, seen-member cap, add-members blocked
when full, approval blocked when full, member list paginated by 50.

Added with this pivot (local patch, **not deployed by this worker**):

- Invite landing is strict: reported count clamped to 5,000; at
  5,000 the Join/Request button is disabled for non-members and the
  note reads "This group is full at 5,000 members…" (EN + Hindi).
  Existing members open the group directly and never see this.
- Silent join: `maybeNoteJoin` marks noted and posts nothing when
  known count > 100.
- Smart notifications: `smartAlerts.mentionsOnlyLarge` (default on,
  Settings switch "Large groups: mentions only"); `notificationDecision`
  suppresses non-mention/non-keyword alerts in groups > 500.

## Server enforcement (`tools/server-api/`, separate patch)

Already present: publish refuses a sender new to a room once 5,000
distinct senders have posted there (`room_full` 403); existing
senders are never refused.

Added with this pivot (local patch, **not deployed by this worker**;
`php -l` clean on `lib.php`/`api.php`/`fcm.php`):

- `XG_GROUP_MEMBER_CAP = 5000` and
  `xg_room_full_for_new_device()` in `lib.php`: a `gc-` room may have
  at most 5,000 distinct registered devices across Web Push + FCM.
- Web Push subscribe (`api.php`) and FCM register (`fcm.php`) drop
  full rooms a device is not already registered for and report them
  in `fullRooms`; re-registration by an existing device always works.

## Honest limits

- Enforcement is honest-users: a modified client can ignore its local
  cap. Honest clients refuse growth; the server refuses new senders
  and new push registrations beyond 5,000.
- The server has no authoritative roster (membership is
  meta/presence-derived) and the MQTT/Nostr legs bypass the server,
  so server enforcement is necessarily partial.
- Monotonic counting means leavers do not free a slot; a group that
  reaches 5,000 known members stays full.
- Nothing here claims behaviour beyond 5,000 — by design.
