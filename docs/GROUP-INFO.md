# Group info parity (native slice 5)

WhatsApp-style group info, protocol-compatible with the PWA.
Branch `group-info-parity` — do not merge until the E2EE slice
lands and the merge is re-tested (both touch sync/chat).

## UI
- Chat header tap (group) → Group info: NestedScrollView with
  collapsing header (photo, name, X/5,000 member count,
  Add/edit description), Share/Search/Add-to-list pills,
  overflow (Add members, Edit name, Edit description, Create
  similar group, Export chat), sticky Members/Media/Settings
  tabs. Left/waiting/declined/removed/banned/full states show
  a banner and disable group-wide edits; per-phone choices
  stay available.
- Members: count + search, Add members (share/copy/QR/find
  people — groups have no server roster, joining is by invite),
  Pending requests with badge (admins), You first, rows with
  avatar/name/@username/code/flag/Admin chip, See all, View
  member changes, member sheet (Message, Make/remove admin,
  Become an admin bootstrap).
- Media: photo grid (tap opens/downloads, loading + empty
  states), Manage storage + clear, auto-download,
  Disappearing messages timer.
- Settings: edit name (≤40) / photo (data URL ≤200k, remove) /
  description (≤500), invite link copy/share + QR
  (`https://x-group.is-a.dev/#g=gc-…`, qr_flutter + share_plus
  pinned exact for CI Flutter 3.38.5), group permissions
  (Approve new members, Only admins can send — both safety
  object; Edit group info = everyone, as in the PWA),
  Notifications mute switch (timed-mute expiry shown), Media
  visibility gallery toggle (show/hide per group over the app
  Save-to-Gallery default; view-once/disappearing/locked media
  never reach the gallery), Encryption (honest E2EE status
  dialog), Chat lock (PIN-gated, explains when no PIN),
  Restricted chat (= announcement-only, manageGroup-gated),
  Translate messages toggle (per-chat, on-device; incoming
  bubbles show translation under the original), Favorites,
  Add to list (real Home lists/folders + Favorites, one
  custom list at a time), Create similar group (same
  name/photo/description, members never added silently),
  Export chat (real text share, last 2,000, empty/failure
  states), red Clear chat / Leave group /
  Delete group (local, after leaving or admin local delete) /
  Report group (honest: no moderation server, offers leave),
  created-by footer.
- Join: paste invite (Home + → Join with invite link, strict
  validation, no phantom groups) or deep link
  (`xgroup://join?g=…`, https App Link intent) → Join Now /
  Request to join screen with server preview name/photo.
- Chat: long-press → Delete for everyone (author/admin, 2-day
  window) / Delete for me; tombstone rendering; waiting/
  declined/left banners with composer hidden; header member
  count + disappearing-timer icon.

## Protocol (PWA reuse)
- Group id `gc-[a-z0-9]{10}`; meta object stored verbatim in
  SQLite `group_meta` so unknown PWA fields (status, wallpaper,
  welcome, topics, parent, resetAt, e2ee) survive native edits.
- Per-field clocks exactly as PWA applyMeta: nameTs, logoTs,
  descriptionTs (open), adminsTs, disappearTs, safetyTs
  (admin-gated), memberCountTs (monotonic + poisoning guard),
  e2ee one-way on. Clocks capped at now+5min.
- `_actorEv` signed kind-1 proof (tags g=room, c=meta-actor)
  naming deviceId, gated clocks and `vals` digests
  (stableStringify + synthetic-event hash, PWA
  META_VALUE_FIELDS) — implemented and verified; tampered
  values and replayed proofs are rejected (tests).
- MQTT topics: `<room>/meta` retained QoS0, `<room>/joinreq`
  (signed join requests, PWA ingress rules), `<room>/deletes`
  (PWA delete object + native signed `proof` field PWA clients
  ignore), `<room>/presence` (member sightings + own heartbeat).
- Server preview: GET/POST `/api/groups/meta` with the signed
  `groupmeta` proof (room + name + sha256(logo)).
- Safety: approveJoin/approveSince/approved/declined
  ([id, at, pubkey?]) with per-id latest-decision merge,
  grandfathering current members when approval switches on,
  24h decline hold, 7-day request expiry.
- Members derived: me + admins + message senders +
  members_seen (presence/joinreq/admin sightings). UI states
  there is no server roster.
- DB v5 (merge with E2EE slice): group_meta, members_seen, join_requests,
  member_changes; chats description/logo/created_by/created_at/
  disappear_ms/favorite/media_visibility/left_group/join_state;
  messages sender_id/deleted/deleted_by. Idempotent column
  adds; v3→v4 upgrade tested with legacy data.

## Honest gaps
- **E2EE merged**: group + DM sends are v2 Sender-Keys
  envelopes (DM un-held). Delete-for-everyone rides as a v2
  envelope on `<room>/deletes` with the signed proof inside
  the ciphertext, exactly like the PWA publishEvent path;
  plaintext deletes into an E2EE-flagged room are rejected.
  Meta (signed `_actorEv`), joinreq (signed) and presence
  stay plaintext like the PWA — joiners must read meta.
- **Actor binding without key bundles**: the PWA binds
  pubkey→deviceId via signed key bundles. This build learns
  the binding from signed messages, presence and join
  requests (members_seen). An admin this device has never
  seen sign anything cannot yet change gated fields here
  (name/logo/description still apply); bootstrap first-admin
  claim needs only a valid proof, as in the PWA.
- **No Nostr relay leg**: meta/joinreq/deletes ride MQTT only
  natively (PWA also uses relays). Retained MQTT meta + server
  preview cover joins; a group whose meta only ever reached
  relays shows the preview name and resolves join-check by
  timeout, then corrects when meta lands.
- **Deep links**: https invite links open the app only when
  Android App Links verify (assetlinks + production signing);
  debug-signed builds and fragment links may open the browser.
  `xgroup://join?g=…` and paste-invite always work.
- **No member removal / no server roster**: admins can
  add/remove admin status and approve/decline joiners; there
  is no protocol to forcibly remove a member (same as PWA).
  Leaving keeps an admin in the admin list until another
  admin removes them (PWA behaviour, stated in the dialog).
- **Report moderation**: no central moderation server; the
  report is stored on-device and sent E2EE to group admins.
- Disappearing timer is set/published (admin-gated) and
  enforced on this phone: sender stamps `expiresAt` at send
  time (PWA field), expired rows + media files are swept in
  the sync loop and hidden immediately. Messages sent before
  the timer was set never expire (no retroactive deletion).

## Roles / moderation (feat/group-roles)

- Roles: owner (one, transferable by owner only), co-admin,
  moderator, member. Signed meta `roles`/`rolesTs`/`rolesBy`
  with the same `_actorEv` value-digest binding as admins;
  whole-transition validation at apply time (a co-admin cannot
  smuggle an owner change). Legacy `admins` mirrors owner +
  co-admins for PWA clients; moderators are native-only and
  never mirrored. No `roles` field = derive from `admins`
  (first admin owner, rest co-admin). Bootstrap with no roles:
  claim owner for yourself.
- Granular permissions per co-admin/moderator (manageRoles,
  manageGroup, manageTopics, manageAutomod, deleteMessages,
  removeMembers, banMembers, approveMembers, approveHeld,
  pinMessages, mentionAll, viewAudit); explicit `perms`
  replaces role defaults. Owner always all, member never any.
  Hierarchy: nobody acts on equal/higher rank except owner;
  owner cannot be removed/banned.
- Strict 5,000 cap: full group shows "This group is full",
  invite/join-approval stop for newcomers, existing members
  never locked out. Silent join above 100 members (no joined
  member-change entries).
- Slow mode (5s–1h) + announcement-only in signed safety;
  privileged roles exempt. Enforced sender-side
  (`requireCanSend`, all send paths) and receiver-side at
  event-apply (`evaluateInbound` in sync `_file`).
- @all/@admin require the mentionAll permission, both sides.
- Anti-spam automod (signed safety `automod` + `keywords`):
  rate limit, link cap, new-member hold window/link rule,
  blocked words; action hold (approve queue) or block.
  Held messages live in DB v8 `held_messages` on the
  moderator's phone — never rendered/notified until approved
  there. Sender-side block verdicts refuse before sending;
  hold verdicts travel and are held by receivers.
- Removal (rejoin via link) vs ban (link stops working until
  unban) in safety `removed`/`banned` decision lists; role
  stripped in the same edit; banned/removed senders' later
  messages dropped on receipt; own joinState becomes
  removed/banned/full with composer hidden.
- Topics completed: create/rename/archive/restore/delete,
  signed `topics` with manageTopics permission, legacy PWA
  string topics cleaned to stable ids, cap 100.
- Audit log: signed meta `audit` (actor-bound, merged by id,
  cap 200) recording role/remove/ban/unban/slow/announcement/
  automod/topic/approve/decline/held actions; viewAudit
  permission gates the UI.
- Members UI paginates at 50/page (`membersPage` service API
  with query); role chips Owner/Co-admin/Moderator.
- Honest limits: per-device identity + no server roster means
  a signed honest-client model (modified clients can ignore
  locally; honest receivers enforce). Held queue is per-device
  (each moderator phone holds its own copy; approval shows the
  message on that phone). Live-rule enforcement applies to
  messages from the last 24h / after the setting changed —
  history backfill is never retroactively held or dropped,
  except banned/removed senders' post-ban messages.
