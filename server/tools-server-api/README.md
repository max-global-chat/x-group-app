# Fixed server API copies — STAGED, NOT DEPLOYED

`api.php` / `lib.php` / `fcm.php` here are QA-fixed copies of
`~/workspace/global-chat/tools/server-api/*.php`. The live-staged
tree was **not edited** and nothing was deployed. Do not copy
these over the live tree blindly — deploy in the order below,
with backups, at a reviewed moment.

`api.php` is not self-contained: beside it on the server must
sit `lib.php`, `webpush.php`, `schnorr.php`, `unfurl.php`,
`fcm.php`, `auth.php`, `hardening.php` and `device_first.php`.
Of those, only `lib.php`/`fcm.php` live in this folder;
`auth.php` is `server/auth_phase2/auth.php`,
`hardening.php` is `docs/server-hardening/hardening.php`,
`device_first.php` is `server/device-first/device_first.php`,
and `webpush.php`/`schnorr.php`/`unfurl.php` come from the web
repo's `tools/server-api/` (or the verified live copies — they
are **not** in this repo, so a deploy that only uploads this
folder must leave the live ones in place, never delete them).
`webpush.php` is required unguarded (missing = fatal);
`schnorr.php`/`auth.php` are guarded but fail closed / 404
sign-in when absent — the 22 Dec 2026 deploy overwrote
`api.php` without the auth hook and every sign-in 404'd while
`/health` stayed green.

## Hashes (SHA-256)

Originals read 2026-12-20 from `~/workspace/global-chat/tools/server-api/`:

| file | original | fixed (this folder) |
|---|---|---|
| api.php | `bd7d994f1d4cff5a09e82813d29a23a16df07d9407e260a9369267638dc67599` | `510d755ab7d9acdbff8b84f0f54be22205bdde1dfa509907e18bad45fbadc891` |
| lib.php | `4d37cf6ed5011ebf14cba021d9f5bb49350819ea4caecf3fa84abe91c914853e` | `22b4ebc2e9ca1c6f1547320993214f721797a3f25067c75e30be628dc70bca8e` |
| fcm.php | `6fda0c4b53f6eb57075ffbbbfe95d1353a59665e2fcbcc5640eda904272d3ba8` | `42644d4e7517a06ecf70e587c17a1021bad73d17161031c78f31544e2473c2e5` |

If the live originals no longer match the left column, re-diff
before deploying — someone changed the live tree after staging.

## What changed

- **FCM fanout cap + queue + deadline** (`fcm.php`): publish
  wakes at most 200 devices immediately (parallel curl-multi
  chunks of 50, 10s budget); the rest queue due-now in bulk.
  `xg_fcm_drain_queue($pdo, 500, $deadline)` drains in parallel
  chunks until its deadline; unreached rows stay due.
- **FCM 401/403 are transient, not permanent** (`fcm.php`):
  they indict our OAuth token / service-account grant, not the
  device token, so the wake queues for retry (bounded by the
  queue attempt cap) and the cached access token is evicted so
  the retry mints a fresh one. Dead checks run first — a 403
  `SENDER_ID_MISMATCH` still deletes the device token.
- **Token hygiene**: `UNREGISTERED`, `SENDER_ID_MISMATCH` and
  invalid-registration-token errors delete the device + rooms +
  queue rows. Generic `INVALID_ARGUMENT` (payload bug) does
  **not** delete tokens. Proof-verified re-registration prunes
  older tokens for the same device+pubkey; unregister clears
  the wake queue too.
- **Registration proof/clock**: proof freshness is
  −300s/+600s everywhere (`xg_proof_fresh`), interest lists are
  deduped before hashing, every error carries `time`/
  `serverTime`, register/subscribe successes return server
  time for client clock resync.
- **5,000 cap** (`docs/server-hardening/hardening.php`, wired
  in `api.php`): atomic counter row lock, roster backfill from
  distinct senders on first sight, counter reconciled to
  roster `COUNT(*)` (cron `xg_cap_reconcile`), decrement on
  `POST /groups/leave` and owner ban (`xg_cap_release`),
  fail-closed for new senders on any doubt; existing members
  never locked out. Legacy count path also fails closed now.
- **Relay ACK** (`server/device-first/device_first.php`):
  signed proof required, DM and group; group purge denominator
  is the roster (`room_members`) minus sender, never distinct
  senders; no roster = TTL only; per-id purge (chunks die only
  with their own row).
- **Admin proof** binds category/slug/description as well as
  visibility; no empty-admins takeover (meta publisher or
  room creator only; server-admin rooms need admin token +
  known-member signer).
- **Explore/invite `member_count`** from `room_members`.
- **Cron**: device-first cleanup + media-sync cron share the
  `xg_cron` lock with `POST /api/cron/run`, batched deletes
  under deadlines, owner default group TTL honoured (24–72h).
- **Health minimal**: public `GET /health` is
  `{ok,version,time}` only; capability flags need
  `?detail=1` + `X-Cron-Secret` header. Detail includes
  `auth` (auth.php loaded + hooked), `sigVerify` (schnorr.php
  + gmp/bcmath), `fcm`, `hardening`, `deviceFirst`; Google/
  SMTP/secret detail is on `GET /auth/v2/health`.
- **Push preview no-store**: preview plaintext is never
  written to `push_jobs` (sender_name `''`, preview `NULL`);
  it rides the immediate fanout in publish-request memory
  only. Cron/retry/overflow sends are generic. Legacy stored
  previews are ignored and swept to NULL.
- **Mandatory discoverability** (21 Dec 2026, supersedes the
  opt-in directory): every directory row and every active
  @username is searchable via `GET /people/search` (name
  contains, @username prefix, exact code only — no code-prefix
  or username-substring harvest), including username-only
  identities with no directory row yet. Search-only: no list
  endpoint (`/people`, `/people/list`, `/directory/list` 404;
  `GET /directory` needs an exact code), minimum 3-char query,
  cap 10, layered anti-enumeration rate limits (30/min/IP,
  200/hour/IP, 10/min/IP per normalized query, 20/min/IP per
  2-char query prefix, 12/min/IP for minimum-length queries;
  exact-code lookup 30/min/IP). `DELETE /directory` is
  rejected `403 directory_mandatory` after proof verification
  (never silently ignored), as is a publish with
  `findable:false`; removal is account deletion only
  (`DELETE /auth/account` now also deletes the bound pubkey's
  directory row) or the 180-day stale-row cron. Publish accepts
  both the canonical top-level shape and the shipped native
  `{proof, profile:{...}, findable:true}` shape so mandatory
  publishing works on installed builds. Web patch:
  `web/discoverability/` (disclaimer copy, toggle removal,
  search gate). Contract tests:
  `server/tools-server-api/tests/discoverability_contract.php`.
- **View-once `pub` proof**: `GET /messages?pub=` is honoured
  only with a fresh signed proof (`X-XG-Proof` base64 header
  or `?proof=`); otherwise anonymous and view-once withheld.
- Upload session/chunk/complete and messages-ack proofs
  (`docs/server-hardening/routes-phase4.php`): exact-field
  binding, bounded chunk index/length, streamed SHA-256.

## Client compatibility (ship clients with/before server)

- Relay ACK: old clients' unsigned ACKs get 403; relay copies
  live until TTL (no data loss). Native ACK caller and web
  `xgAckStored` must send the proof (web helper updated;
  native follow-up needed).
- Group visibility writes must sign normalized category/slug/
  description. Upload/messages-ack callers must send the new
  proofs. View-once needs the pub proof.
- Mandatory discoverability: clients must remove any findable
  toggle/opt-out copy, show the disclaimer, publish the
  directory row on creation/profile change/open, gate people
  search at 3+ characters, and never call `DELETE /directory`
  (403 `directory_mandatory`). Native lib + web patch ship
  with/before this server change.
- Proof contents: `web/qa-interop/README.md` §7.

## Deploy order (reviewed, separate step)

1. Back up the DB and the whole live module set beside
   `api.php`: `api.php`, `lib.php`, `webpush.php`,
   `schnorr.php`, `unfurl.php`, `fcm.php`, `auth.php`,
   `hardening.php`, `device_first.php`, `config.php`. Note
   the live hashes vs the table above (webpush/schnorr/unfurl
   hashes: `docs/FCM.md` deploy checklist, recomputed at
   deploy time).
2. Import schemas: `docs/server-hardening/schema-phase4.sql`
   (active idempotent roster backfill + counter reconcile),
   `server/device-first/schema-device-first.sql`,
   `server/auth_phase2/schema-auth-phase2.sql` (or let
   `xg_auth2_ensure_schema()` create it opportunistically),
   `docs/hostinger-media-sync/schema-media-sync.sql`
   (fcm_wake_queue index last; re-run that line after first
   FCM registration if the table was absent). Verify per-room
   `member_count` = roster `COUNT(*)`.
3. Private config values on the server only (`cron_secret`
   ≥16 chars, `owner_password_hash`, FCM service account
   outside `public_html`, auth keys from
   `server/auth_phase2/config.php.example` — HMAC secret,
   Google client IDs, SMTP mailbox, wrap master key; existing
   VAPID keys for `webpush.php` stay as they are). Never
   commit secrets. Do not touch the other sites on this
   hosting; do not regenerate VAPID.
4. Upload every module beside `api.php` **before** `api.php`
   itself, `php -l` each on the server first:
   `webpush.php`, `schnorr.php`, `unfurl.php` (web repo
   `tools/server-api/`, or keep the verified live copies —
   never delete them; `api.php` requires `webpush.php`
   unguarded and fails closed without `schnorr.php`),
   `auth.php` (from `server/auth_phase2/auth.php`),
   `fcm.php` (this folder), `hardening.php`,
   `routes-phase4.php`, `device_first.php`, `cron_cleanup.php`,
   `cron-media-sync.php`.
5. Upload fixed `lib.php`, then `api.php` **last** — it is
   the switch that wires the modules above (guarded requires
   keep a partial upload up, but a missing `auth.php` or an
   `api.php` without its auth hook 404s every sign-in).
   `php -l` each.
6. Verify: public `/api/health` minimal; `?detail=1` with
   `X-Cron-Secret` shows `auth:true`, `sigVerify:true`,
   `fcm:true`, `hardening:true`, `deviceFirst:true`;
   `GET /auth/v2/health` shows `google`/`smtp`/
   `secretConfigured` as configured, and a Google/email
   sign-in smoke test succeeds (not 404); `GET /vapid`
   returns the existing public key (webpush config intact);
   explore counts; signed ACK purges, unsigned 403; cap
   admit/leave; push subscribe + FCM register proof/clock;
   cron run drains queue and reconciles counters; spoofed
   `pub` view-once withheld.
7. Web patch (`web/qa-interop/`) with/before, SW cache bump.
8. Rollback: restore the backed-up module set from step 1 as
   a set — never `api.php` alone to a version without the
   auth hook while `auth.php` sign-in is live (22 Dec
   lesson), and never delete `webpush.php`/`schnorr.php`/
   `auth.php` out from under a live `api.php`. Additive
   tables/indexes/modules may stay. Re-null
   `push_jobs.preview`/`sender_name` after any rollback window
   (old code stores preview plaintext again).

Verification at staging time: PHP 8.3 `php -l` clean on all
eight staged PHP files, include smoke (proof freshness,
preview encode/decode, FCM error classes on realistic JSON),
`node --check` on changed JS, `web/qa-interop` node tests
(59 assertions). No live deploy, no phone behaviour claimed.
