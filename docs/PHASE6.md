# Phase 6 — architecture, staged server, audit

Status: **staged, not deployed, no client UI wired.** Branch
`feat/p6-arch`. Server module `server/phase6/phase6.php` +
`schema-phase6.sql`; client contract models
`lib/data/phase6_models.dart`. Nothing here is phone-proven;
nothing goes live until the Phase 1–5 server deploy + phone
test pass first (deploy order at the bottom).

Hard rules carried through every route below:

- **Strict 5,000 cap** (channels: owner + admins + followers).
  Full ⇒ `403 channel_full` "This channel is full"; existing
  followers are never locked out; re-follow is idempotent.
- **No voice/video calls. No payments** — catalog prices are
  display labels; payment-shaped fields are rejected `400`.
- **E2EE** — channel post bodies are opaque client envelopes;
  the server cannot read them. Key distribution to followers
  is a client duty (same sender-key machinery as groups).
- **No fake success** — unconfigured passkeys answer `503`;
  unimplemented things have no button and no route.
- Authz is server-side on every write (owner/admin/self);
  client role claims are never trusted. Prepared SQL only.

## 1. Existing surface (map, 21 Dec 2026, main 2141952)

### Native screens → components (lib/features)

| Screen | File | Backing |
|---|---|---|
| Home (chats, status entry, locked folder) | home/home_screen.dart | AppState, database.dart |
| Chat (composer, attach, polls, gallery) | chat/chat_screen.dart, chat_ui.dart, attach_cards.dart, chat_gallery_screen.dart | sync_engine, signal_crypto |
| Group info (roles, topics, audit, held, banned) | group/group_info_screen.dart, join_screen.dart, avatar_crop.dart | group_roles, group_service |
| Settings (profile, account, appearance, notifications, privacy, permissions, storage, diagnostics) | settings/settings_screen.dart | AppState sections |
| Account (devices/sessions, email, Google recovery, deactivate/delete) | auth/account_screen.dart | auth_phase2 API |
| Sign-in / onboarding (Google, username/email, recovery code, QR) | auth/sign_in_screen.dart, onboarding_screen.dart, handle_card.dart | google_auth (unconfigured until owner OAuth IDs) |
| Privacy & security (app lock, ghost mode, receipts, 2-step, blocked, reports) | privacy/privacy_settings_screen.dart, lock_screen.dart, report_dialog.dart | privacy_models, app_lock_service, two_step_service |
| Status (composer/viewer, audience, viewed-by) | status/status_screen.dart | privacy_database |
| Explore public groups | explore/explore_screen.dart | device_first API |
| Owner dashboard (Super Admin) | admin/admin_screen.dart | device_first owner API |
| Help/FAQ + bug report | help/help_screen.dart | support ticket API |
| Search people/groups | search/search_screen.dart | directory/usernames API |
| Permission flow | permissions/permission_flow_screen.dart | permission_service |

Navigation is imperative `MaterialPageRoute` (no named-route
table); deep links enter via `lib/app/deep_link.dart` +
MethodChannel in `lib/app/app.dart`.

### Local DB (SQLite, device-first)

`chats, messages, outbox, side_outbox, settings, group_meta,
members_seen, join_requests, member_changes, reactions,
poll_votes, stickers, event_rsvps, held_messages,
scheduled_messages, reminders, receipts, media_transfers`,
Signal stores (`signal_sessions/identities/prekeys/
signed_prekeys/kyber_*/sender_keys/bundles/room_members/
room_keys/dist_sent/archive/known`), privacy
(`blocked_people, reports, status_updates, status_views`).
Phase 6 adds **no local tables yet**; channel posts will reuse
`chats/messages` with a channel chat kind when UI lands.

### Server routes already staged/live (for orientation)

- Core `server/tools-server-api/api.php`: health, vapid,
  codes, messages publish/pull (5,000 cap, signed events),
  group meta/preview, directory, usernames, account bundles/
  recovery, push/FCM subscribe, cron, unfurl.
- `server/auth_phase2/auth.php`: `/auth/v2/*` register/login/
  Google/refresh/logout, **sessions list/revoke/logout-others**,
  email verify/change, forgot/reset, bundle, change-password,
  google-wrap, deactivate/delete, username change, profile
  photo, `/support/bug-report`.
- `server/device-first/device_first.php`: explore, owner
  dashboard, relay ACK/TTL purge, group visibility/leave.

### Web (~/workspace/global-chat, staged separately)

Single-file PWA `index.html` (~2.6 MB, ~700 listeners), no
"coming soon" placeholders found. Web Phase 6 contract:
same `/api/phase6/*` JSON routes; passkey via
`navigator.credentials` with origin `https://x-group.is-a.dev`;
channels/business/privacy screens are **not** built on web
until the server deploy is verified — no dead buttons added
in the meantime. CORS already allows only the app origin.

## 2. Phase 6 routes (server/phase6/phase6.php)

All under `/api/phase6/…`. Bearer = auth_phase2 access token
(preferred, status-aware) or legacy account token.
`xg_p6_handle($method, $parts)` returns false ⇒ API 404.

| Route | Auth | Who | Notes / edge states |
|---|---|---|---|
| GET health | — | anyone | capability flags; `calls:false, payments:false` |
| POST channels | account | any active | handle 3–30 unique+reserved list; ≤20 owned; private ⇒ one-time invite token (hash stored); 409 handle_taken |
| GET channels?query&cursor | — | anyone | public only, cursor by handle, page 30; LIKE escaped |
| GET channels/{handle} | optional | public: anyone; private: members (else 404, existence hidden) | memberCount, isFull, myRole |
| POST channels/{h}/follow | account | any active | **transactional cap** (row lock + count); private needs inviteToken; already-follower ⇒ ok idempotent; full ⇒ 403 channel_full |
| POST channels/{h}/unfollow | account | follower/admin | owner ⇒ 403 (transfer/delete first); non-member ⇒ ok no-op |
| POST channels/{h}/admins | account | owner | target must already follow; ≤50 admins; owner role immutable |
| POST channels/{h}/posts | account | owner/admin | opaque base64 envelope ≤64 KB, kind text/media/poll, idempotent clientMsgId |
| GET channels/{h}/posts?before | account | members only | page 50 newest-first; non-follower 403 (key audience defined) |
| POST channels/{h}/posts/delete | account | author or owner | envelope scrubbed, soft delete |
| POST channels/{h}/report | account | members | reason ≤40, optional postId |
| DELETE channels/{h} | account | owner | soft delete; handle stays reserved (no impersonation swap) |
| GET business/{username} | optional | public (private: self only, else 404) | profile + catalog ≤100 |
| POST business | account | self | hours validated (HH:MM/day, no overnight); website/email checked; payment fields ⇒ 400 |
| POST business/catalog | account | self, needs profile | ≤100 items; priceLabel display-only; payment fields ⇒ 400 |
| POST business/catalog/delete | account | self | own items only (id+account match) |
| POST profile | account | self | displayName ≤80, bio ≤300, ≤5 links (http/https) |
| GET profile/{username} | optional | anyone, privacy-filtered | bio/links/photo per owner audience; hidden ⇒ null, not error |
| GET privacy | account | self | 8 fields, defaults filled |
| POST privacy | account | self | field ∈ last_seen/online/profile_photo/bio/status/groups_add/read_receipts/channel_follows; audience everyone/contacts/nobody; allow/deny ≤100 usernames |
| POST sessions/rename | account | self | extends auth_phase2 sessions (list/revoke stay there — one implementation); 503 if phase-2 tables absent |
| POST passkey/register/options | account | self | challenge 32 B, hashed, 5-min, single-use; residentKey+UV required; exclude existing |
| POST passkey/register/verify | account | self, same account as challenge | attestation `none` only; rpIdHash, UP+UV, clientData type/challenge/origin; COSE ES256/RS256 → PEM stored |
| POST passkey/login/options | — | anyone | discoverable credentials, empty allow-list ⇒ no username enumeration |
| POST passkey/login/verify | — | credential holder | signature over authData‖sha256(clientData); sign-count clone check; mints normal auth_phase2 session (legacy token fallback); inactive account refused |
| GET passkey | account | self | id/label/alg/dates only |
| POST passkey/delete | account | self | refuses removing last sign-in method when no password |

Passkey routes answer `503 passkey_not_configured` until
`passkey_rp_id` + `passkey_origins` exist in private
`config.php` (see `server/phase6/config.php.example`) — and
Android additionally needs assetlinks.json with the signing
cert fingerprint on that domain. That is a deploy input, not
a placeholder success.

## 3. DB fields (schema-phase6.sql, 10 tables)

- `channels(id, handle UQ, owner_id FK, name, description,
  visibility, invite_hash, follower_count, created_at,
  deleted_at)` — follower_count is a cache; cap checks COUNT
  members under row lock, never the cache alone.
- `channel_members(channel_id, account_id, role
  owner|admin|follower, muted, joined_at)` PK both.
- `channel_posts(id, channel_id FK, author_id, client_msg_id,
  kind, envelope MEDIUMTEXT, created_at, deleted_at)`
  UQ(channel_id, client_msg_id).
- `channel_reports(id, channel_id, post_id?, reporter_id,
  reason, created_at)`.
- `business_profiles(account_id PK FK, category, description,
  address, website, email, hours_json, greeting,
  away_message, visibility, updated_at)`.
- `catalog_items(id, account_id FK, name, description,
  price_label, image_ref, sort_order, created_at)`.
- `public_profiles(account_id PK FK, display_name, bio,
  links_json, updated_at)`.
- `privacy_settings(account_id, field, audience, allow_json,
  deny_json, updated_at)` PK(account_id, field).
- `passkey_credentials(id, account_id FK, credential_id,
  credential_id_hash UQ, public_key_pem, alg, sign_count,
  label, created_at, last_used_at)`.
- `passkey_challenges(challenge_hash PK, account_id?,
  purpose, expires_at)` — hashed, single-use, swept on issue.

All FKs cascade on account delete (7-day grace purge in
auth_phase2 therefore cleans Phase 6 rows too).

## 4. Permissions matrix

| Action | Anonymous | Follower | Admin | Owner | Self (profile/biz/privacy) | Other user |
|---|---|---|---|---|---|---|
| Discover/get public channel | ✓ | ✓ | ✓ | ✓ | — | ✓ |
| Get private channel | 404 | ✓ | ✓ | ✓ | — | 404 |
| Follow (under cap) | sign-in | idempotent | idempotent | idempotent | — | ✓ |
| Post / delete own post | — | — | ✓ | ✓ | — | — |
| Delete any post, admins, delete channel | — | — | — | ✓ | — | — |
| Report channel/post | — | ✓ | ✓ | ✓ | — | — |
| Read business/catalog (public) | ✓ | — | — | — | ✓ | ✓ |
| Write business/catalog/profile/privacy/passkeys/sessions | — | — | — | — | ✓ | 403/404 |
| Read profile bio/photo | audience | audience | audience | audience | ✓ | audience |

Privacy audience decision (server-held data): self always;
deny list beats allow and `everyone`; allow beats `nobody`;
`contacts` fails closed server-side (address book never
leaves the phone) — the client enforces contacts for
presence/typing/receipts it publishes. Documented in
`xg_p6_audience_allows` + tests.

## 5. Edge states (explicit)

- Channel hits 5,000 mid-race: row lock serialises follows;
  loser gets `channel_full`, count never exceeds cap.
- Owner deletes account: FK cascade removes channel +
  memberships + posts; handle freed only by account purge,
  soft-deleted handles stay reserved while row exists.
- Admin demoted while posting: role re-read per request.
- Post replay (same clientMsgId): returns existing postId.
- Private channel probe: 404 indistinguishable from absent.
- Catalog/business payload with `upi/checkout/card/…` keys
  (nested, substring): 400, nothing stored. `sortOrder` and
  `priceLabel` explicitly allowed (tested).
- Hours overnight range: 400 (split across days).
- Passkey challenge replay/expired/wrong account: consumed
  on first verify attempt, then 400. Cloned authenticator
  (sign-count not advancing): 401. Both-zero counters
  (platform passkeys) accepted.
- Last passkey + no password: delete refused 403.
- Deactivated/deletion-pending account: writes 403
  `account_inactive`; passkey login refused.
- Rate limits per IP on create/follow/post/report/business/
  catalog/profile/privacy/passkey routes (429).
- Schema absent: `xg_p6_ensure_schema` creates tables;
  failure ⇒ 500 `phase6_unavailable`, rest of API unaffected
  (guarded include pattern).

## 6. Dead-button audit (existing screens, this branch base)

Method: grep for `onPressed/onTap: null|() {}`, placeholder/
TODO/coming-soon strings, non-tappable ListTiles, disabled
states; manual read of settings/home/account/privacy/explore.

**No empty handlers, no TODO/coming-soon UI.** 367 tap/press
handlers in lib/features, all wired. Findings are
disabled-by-design or info-tiles that can read as tappable:

1. **Google sign-in button disabled** until owner OAuth
   client IDs are supplied (`sign_in_screen.dart:462`,
   explanatory text shown). Known owner input, honest state.
2. **Privacy → "Locked chats" tile has no onTap**
   (`privacy_settings_screen.dart:391`): subtitle explains
   long-press, and Home has the working locked folder, but
   the tile itself is dead-looking. Fix when Phase 6 privacy
   UI lands: navigate to locked folder or drop the tile.
3. **Settings → "Encryption" tile** and Account header /
   "Active devices" header / empty Blocked/Reports tiles:
   info-only, no chevron — acceptable, listed for completeness.
4. **Owner dashboard tile visible to everyone** in Settings
   (password-gated inside). Not dead; consider hiding until
   owner mode to avoid user confusion.
5. Conditional disables are correct: composer buttons when
   chat disabled, busy-state buttons, ghost-mode sub-toggles
   (hide-online/typing) while ghost mode owns them, Join Now
   on a full group ("This group is full").
6. Web PWA: no coming-soon/TODO strings in index.html.

Phase 6 adds **no UI** in this branch, so it adds no dead
buttons; screens land with server deploy + phone test.

## 7. Tests

- `php server/phase6/tests/run.php` — pure functions: handles,
  cap boundary 4999/5000, audience matrix, hours, payment-field
  guard (incl. sortOrder allowed), WebAuthn clientData, CBOR
  attestation/COSE parse, EC2 PEM build, authData parse,
  sign-count clone rule, **real ES256 sign/verify round-trip
  + tamper rejection**. All pass (PHP 8.3).
- `php -l` clean: phase6.php, tests/run.php, config example.
- `test/phase6_models_test.dart` — handle/cap/hours/privacy
  contract; `dart analyze` clean. (Full `flutter test` in
  this VM is blocked by a native-asset download TLS failure,
  unrelated to this change; assertions also run under plain
  Dart.)
- NOT tested: live MySQL integration (no MySQL in this VM),
  real authenticator ceremony, Android Credential Manager.
  Those are deploy/phone steps — do not claim them done.

## 8. Deploy order (when Phase 1–5 is phone-proven)

1. Backup DB. Import `schema-phase6.sql` (or rely on
   ensure_schema). Upload `phase6.php` beside api.php.
2. Add passkey keys to private config.php only when RP
   domain + assetlinks are ready; until then passkey = 503.
3. Wire guarded include in api.php before final 404;
   `php -l` on server; verify `GET /api/phase6/health`.
4. Client: channels/business/privacy/passkey screens behind
   health flags; fresh-user + existing-user phone test,
   incl. full-channel and private-channel probes.
5. Web: same routes; passkey origin added to config.
