# X Group Phase 1–5 Integration Report

Branch: `feat/phase1-5-integrated` (from `main` 932bde1) · Version: **1.1.0+10** · DB schema: **v10**

## Merge order (reliability first)

| # | Branch | Merge commit |
|---|--------|--------------|
| 1 | feat/notifications-audit dc692e7 | 66bc366 |
| 2 | feat/hardening d3f8231 | 5aa297a |
| 3 | feat/media-sync 2adc0b1 | 436104d |
| 4 | feat/stickers-contact-event 8612513 | 097ce0a |
| 5 | feat/group-roles 805d69f | 8860545 |
| 6 | feat/privacy-status 1682d3f | c6de506 |
| 7 | feat/feature-gaps 8f48dad | 615a328 |
| 8 | feat/auth-phase2 d0b7ffd | aa144cc |
| 9 | feat/device-first-admin 64f06fc | a3be71f |
| 10 | feat/whatsapp-ui e8821db | 0ef660d |
| 11 | feat/scale-100k 5c26c87 | selective port only (c360b66) |

`flutter analyze` was clean after every merge.

## Duplicate-resolution decisions

- **Status**: privacy implementation kept (audience kinds, locked-chat
  exclusion, reply); feature-gaps status dropped entirely
  (`StatusPost`, `status_posts` table, gaps status screen/methods).
- **Ghost / presence**: one `PrivacyGate` —
  `hidePresence = ghost || hideOnline`, `hideTyping = ghost || hideTyping`,
  `sendReadReceipts = readReceipts && !ghost`. Sync-engine ghost/hideOnline
  callbacks removed.
- **Receipts**: one store (`receipts` table) stamping
  `delivered_at`/`read_at`; privacy `message_receipts` dropped (and dropped
  by the v10 migration). Wire emits both `kind` and `receipt` fields;
  receiver accepts either; view-once-opened rides the same path.
  Read/played implies delivered. Privacy gate enforced on send.
- **Search**: privacy tabs (People/Messages/Media/Links/Docs) + hardening
  smart operators (`from: has: is: before: after:`) + gaps kind chips
  (All/Media & files/Links/Starred), one `searchMessages` with LIKE
  escaping, locked-chat and view-once exclusion.
- **Group cap**: single policy `GroupCap.maxMembers = 5000`
  (`GroupRoles.maxMembers` aliases it). Scale branch's larger cap was
  **rejected**; no `100k` strings remain in lib/docs/server/web/test.
  Full group: join lands in `full`, invite admits nobody new, existing
  members (incl. privileged roles) are never locked out.
- **Scale selective port**: GIF attach action (sent as-is, never
  recompressed to a still; `Message.isGif`), multi-pin bar + pinned
  sheet with unpin. Forward, message pagination and SQL roster paging
  were already integrated in richer form (gaps/media/roles) and were
  not duplicated.
- **Attach sheet**: WhatsApp grid, every action wired — gallery,
  camera, location, contact, document, poll, event, stickers, voice,
  checklist, schedule, GIF — plus view-once switch and recent-media
  strip. Placeholder screen and attach hooks deleted. Composer
  long-press: send = schedule, mic = lock recording.
- **Tick ladder**: clock pending/sending, one tick sent, double grey
  delivered, double blue read, red failed (tap to retry). The UI
  branch's sent=double-blue was corrected.
- **Clock skew**: one `ClockSkew` (hardening) with auth warning API;
  API client observes both `time` and `serverTime`, keeps auth error
  codes/retry-after and sanitized messages. `refreshAccessToken`
  (hardening) vs `refreshSession(refreshToken)` (auth) disambiguated.
- **Avatar/photo**: cropper + WebP square + one rate limiter per path
  (bytes path and data-url path no longer double-limit; rollback is
  exempt), bio preserved on every profile rebuild, pending spinner.
- **Auto-download/gallery**: per-chat override > global > device-first
  per-network/per-type rules; view-once always downloads to app-private
  storage and is **never** gallery-saved; quarantined media private
  only; ACK-purge of the relay copy only after on-device storage
  (never for locked placeholders).
- **MainActivity**: one `FlutterFragmentActivity` hosting calendar,
  FLAG_SECURE and MediaStore gallery channels.
- **DB schema v10**: single bump. `onUpgrade` is one idempotent
  ensure-all migration (PRAGMA-checked column adds, `IF NOT EXISTS`
  tables/indexes, drops obsolete `message_receipts`/`status_posts`),
  so v7 — or any older/partially migrated build — converges to the
  fresh-install schema. Covered by `test/db_migration_v10_test.dart`
  (v7-shaped DB, data survives, reopen is a no-op).

## Staged server files (NOT deployed — parent deploys)

Auth (phase 2):
- `server/auth_phase2/auth.php`
- `server/auth_phase2/schema-auth-phase2.sql`
- `server/auth_phase2/config.php.example` → keys into private `config.php`
- `server/auth_phase2/tests/run.php`, `server/auth_phase2/README.md`

Device-first / explore / owner (phase 3):
- `server/device-first/device_first.php`
- `server/device-first/schema-device-first.sql`
- `server/device-first/cron_cleanup.php`
- `server/device-first/api.php.patch.txt` (LEGACY manual equivalent;
  the fixed api copy below already contains these edits — not both)
- `server/device-first/config.device-first.example.php`
  (incl. `owner_password_hash` → private `config.php`)
- `server/device-first/README.md`

Media sync:
- `docs/hostinger-media-sync/schema-media-sync.sql`
- `docs/hostinger-media-sync/cron-media-sync.php`
- `docs/hostinger-media-sync/htaccess-media-sync.txt`
- `docs/hostinger-media-sync/README.md`

Hardening (phase 4):
- `docs/server-hardening/schema-phase4.sql` (active idempotent
  roster backfill + counter = COUNT(*) reconcile)
- `docs/server-hardening/hardening.php` (atomic cap admit/release/
  reconcile, proof helpers, atomic token refresh)
- `docs/server-hardening/routes-phase4.php` (signed upload +
  messages-ack proofs)
- `docs/server-hardening/INTEGRATION.md`

QA-fixed API copies (branch `qa-fix-server`, staged-not-deployed;
live `~/workspace/global-chat/tools/server-api/` untouched):
- `server/tools-server-api/{api,lib,fcm}.php` + `README.md`
  (original/fixed SHA-256 hashes, full deploy + rollback order).
  FCM immediate cap 200 + queue + drain deadline, dead-token
  hygiene (UNREGISTERED/SENDER_ID_MISMATCH/invalid), proof
  clock −300/+600 with server time on errors, cap wiring +
  owner-ban on publish, signed relay ACK (roster purge),
  admin proof binds category/slug/description, explore roster
  count, shared cron lock/deadlines/TTL, health minimal
  (flags behind `?detail=1` + `X-Cron-Secret`), push-preview
  plaintext never stored, view-once pub proof.

## Web patches (NOT deployed — parent handles web/browser)

- `web/device-first/device-first.js` (+ `en.json`, `hi.json`, README;
  ACK helper now sends the signed proof)
- `web/qa-interop/{qa-interop.js,qa-interop.test.js,README.md}` —
  sanitizer keep url/chunks/contact/username/quiz with caps,
  hosted media types, receipts/status/privacy/reports channels
  (E2EE-only; checklist already web), meta/safety unknown-field
  preservation (roles/removed/banned/automod), moderator
  delete/moderate semantics, `/u/` + `/join/` landing parsing,
  signed-proof content builders. Node tests: 59 assertions.
- `docs/server-hardening/web-hardening.js`
- Branch docs describing web parity: `docs/STICKERS-CONTACT-EVENT.md`,
  `docs/GROUP-CAP-5000.md`, `docs/FEATURE-GAPS.md`, `docs/AUTH.md`,
  `docs/DEVICE-FIRST.md`, `docs/FCM.md`

## Deploy order

Canonical detail + hashes + rollback: `server/tools-server-api/README.md`.

1. Back up live DB + `api.php`/`lib.php`/`fcm.php`/`config.php`;
   compare live hashes with the staged README table first.
2. Apply SQL schemas (auth, device-first, media-sync, phase-4) —
   additive/idempotent (phase-4 backfill/reconcile active;
   media-sync fcm index last); verify `SHOW TABLES` and per-room
   `member_count` = roster `COUNT(*)`.
3. Fill private `config.php` from the example files (SMTP, Google
   client IDs, owner password hash, cron secret ≥16) — **owner
   values required, see blockers**. Never commit real values.
4. Upload PHP includes (`auth.php`, `device_first.php`,
   `hardening.php`, `routes-phase4.php`, cron files), `php -l`
   each, then fixed `lib.php` → `fcm.php` → `api.php` from
   `server/tools-server-api/`, `php -l` each. Do NOT also apply
   `api.php.patch.txt` (legacy manual equivalent).
5. Install crons (device-first cleanup, media-sync) only after schema
   + routes verify; both share the `xg_cron` lock and skip when
   locked; check first run logs.
6. Verify endpoints: health public minimal + `?detail=1` with
   `X-Cron-Secret`, auth v2, `GET /api/explore` roster counts,
   owner login, signed ACK-purge (unsigned 403), cap admit/leave,
   push/FCM registration proof+clock, spoofed-pub view-once withheld.
7. Deploy web patches (`web/qa-interop` + device-first JS/i18n +
   web-hardening, SW cache bump) with or before the server where
   possible — old clients degrade safely (ACK 403 → TTL purge,
   view-once withheld) but should not lag.
8. Ship native 1.1.0+10 only after the phone-proof matrix passes on a
   real device; live web app stays until then. Native relay-ACK
   proof sender is a required follow-up before ACK-purge works
   from native.

## Phone-proof matrix (none of this is proven by CI/analyze/tests)

| Area | Proof needed on a real phone |
|------|------------------------------|
| Fresh install | Permission screen (notifications, photos/videos/audio), logo/name correct, username entered once and prefilled on return |
| Upgrade | Install over current build: chats/identity survive, DB v10 migration, no re-login/re-entry |
| Closed-app DM | App closed → notification with sender/preview/badge; Reply / Mark read / Mute actions work |
| Closed-app group | Group notification; large-group smart alert (mentions/admin); digest batching; no duplicates |
| Locked chat | Generic "New message" only, no sender/content leak; PIN/biometric open |
| E2EE first contact | Web→native first DM unlocks readable (no lock placeholder) |
| View-once | Send/open/burn both directions; never in gallery; screenshot protection |
| Attach sheet | Every tile: gallery, camera, GIF (animates), document, poll, checklist, schedule, location, sticker, contact, event+RSVP, voice |
| Voice notes | Lock/pause/resume/waveform/speed; played receipt |
| Roles | Owner/co-admin/moderator, slow mode, announcement mode, automod held queue, ban/remove, audit log |
| Cap 5,000 | Full-group state + invite refusal (test data), existing members unaffected |
| Status | Post with each audience, view/reply, 24h expiry, locked chats excluded |
| Auth | Email OTP/reset (SMTP), Google 1-tap, sessions list/revoke, recovery code restore, username change alias/cooldown |
| Device-first | Auto-download rules per network, Save-to-Gallery ON/OFF per chat, relay purge after ACK, storage dashboard |
| Explore/owner | Public groups listed, private hidden; owner dashboard metadata-only |
| Home/chat UI | Filters/folders/pin/archive, search tabs + operators, wallpaper, date pills, tick ladder incl. failed-retry |

## Remaining blockers (owner configuration)

- **Google OAuth**: client IDs (Android + web/server) and one-time
  user authorization; app ships `UnconfiguredGoogleGateway` until set.
- **SMTP**: Hostinger mailbox + credentials in private `config.php`
  for email OTP/reset; no OTP can send before this.
- **Owner/Super Admin**: `owner_password_hash` in private config.
- Server config examples contain placeholders only.
- Closed-app notifications remain **not phone-proven** until the
  matrix above passes on the user's phone.

## P0-1: push server deploy checklist (qa-fix-notif, 20 Dec 2026)
Closed-app push cannot work until the web-repo server files
are deployed in this order (full table + rationale in
`docs/FCM.md`): back up → `php -l` all → upload `lib.php`,
`schnorr.php`, `unfurl.php`, `webpush.php`, `fcm.php`, then
`api.php` **last** → private FCM service-account key in
`config.php` → verify `GET /api/health` shows `"fcm":true`
(stop if false) → app diagnostics show token/registered/
proof/server-confirmed rooms → closed-app DM+group phone
proof. SHA-256 (20 Dec 2026, recompute at deploy):
`api.php` `bd7d994f…67599`, `lib.php` `4d37cf6e…4853e`,
`webpush.php` `1a83f314…fdf14b1`, `fcm.php` `6fda0c4b…d3ba8`,
`schnorr.php` `ebe92ef1…6c5eb1`, `unfurl.php` `653aafd4…7fdb1`
(full hashes in docs/FCM.md).
