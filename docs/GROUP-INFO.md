# Group info parity (native slice 5)

WhatsApp-style group info, protocol-compatible with the PWA.
Branch `group-info-parity` — do not merge until the E2EE slice
lands and the merge is re-tested (both touch sync/chat).

## UI
- Chat header tap (group) → Group info: NestedScrollView with
  collapsing header (photo, name, member count, Add/edit
  description), Share/Search pills, sticky Members/Media/
  Settings tabs.
- Members: count + search, Add members (share/copy/QR/find
  people — groups have no server roster, joining is by invite),
  Pending requests with badge (admins), You first, rows with
  avatar/name/@username/code/flag/Admin chip, See all, View
  member changes, member sheet (Message, Make/remove admin,
  Become an admin bootstrap).
- Media: photo grid (tap opens/downloads), Manage storage +
  clear, Notifications mute switch, Media visibility
  (default/show/hide, saved per group; gallery saving itself is
  not in this build and the sheet says so), Encryption info
  (honest E2EE status), Disappearing messages timer.
- Settings: edit name (≤40) / photo (data URL ≤200k, remove) /
  description (≤500), invite link copy/share + QR
  (`https://x-group.is-a.dev/#g=gc-…`, qr_flutter + share_plus
  pinned exact for CI Flutter 3.38.5), group permissions
  (Approve new members, Only admins can send — both safety
  object; Edit group info = everyone, as in the PWA),
  Favorites, Add to list (honest not-yet), Export chat (real
  text share, last 500), red Clear chat / Leave group /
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
- **Lists, gallery media-visibility saving, report
  moderation**: placeholders with honest copy, not fake
  controls.
- Disappearing timer is set/published (admin-gated) and
  enforced on this phone: sender stamps `expiresAt` at send
  time (PWA field), expired rows + media files are swept in
  the sync loop and hidden immediately. Messages sent before
  the timer was set never expire (no retroactive deletion).
