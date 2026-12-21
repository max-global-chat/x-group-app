# Fixed server API copies — STAGED, NOT DEPLOYED

`api.php` / `lib.php` / `fcm.php` here are QA-fixed copies of
`~/workspace/global-chat/tools/server-api/*.php`. The live-staged
tree was **not edited** and nothing was deployed. Do not copy
these over the live tree blindly — deploy in the order below,
with backups, at a reviewed moment.

## Hashes (SHA-256)

Originals read 2026-12-20 from `~/workspace/global-chat/tools/server-api/`:

| file | original | fixed (this folder) |
|---|---|---|
| api.php | `bd7d994f1d4cff5a09e82813d29a23a16df07d9407e260a9369267638dc67599` | `37ed75623bef3eb18c60431214f14cacf9121450f97915e99653708022064a85` |
| lib.php | `4d37cf6ed5011ebf14cba021d9f5bb49350819ea4caecf3fa84abe91c914853e` | `22b4ebc2e9ca1c6f1547320993214f721797a3f25067c75e30be628dc70bca8e` |
| fcm.php | `6fda0c4b53f6eb57075ffbbbfe95d1353a59665e2fcbcc5640eda904272d3ba8` | `baf249be976b686630b77a1235b3358b516fb2d5caa02f8a96aa5dbf391ac4b7` |

If the live originals no longer match the left column, re-diff
before deploying — someone changed the live tree after staging.

## What changed

- **FCM fanout cap + queue + deadline** (`fcm.php`): publish
  wakes at most 200 devices immediately (parallel curl-multi
  chunks of 50, 10s budget); the rest queue due-now in bulk.
  `xg_fcm_drain_queue($pdo, 500, $deadline)` drains in parallel
  chunks until its deadline; unreached rows stay due.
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
  `?detail=1` + `X-Cron-Secret` header.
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

1. Back up the DB and live `api.php`/`lib.php`/`fcm.php`/
   `config.php`. Note the live hashes vs the table above.
2. Import schemas: `docs/server-hardening/schema-phase4.sql`
   (active idempotent roster backfill + counter reconcile),
   `server/device-first/schema-device-first.sql`,
   `docs/hostinger-media-sync/schema-media-sync.sql`
   (fcm_wake_queue index last; re-run that line after first
   FCM registration if the table was absent). Verify per-room
   `member_count` = roster `COUNT(*)`.
3. Private config values on the server only (`cron_secret`
   ≥16 chars, `owner_password_hash`, FCM service account
   outside `public_html`). Never commit secrets. Do not touch
   the other sites on this hosting; do not regenerate VAPID.
4. Upload staged modules beside `api.php`: `hardening.php`,
   `routes-phase4.php`, `device_first.php`, `cron_cleanup.php`,
   `cron-media-sync.php`. `php -l` each on the server.
5. Upload fixed `lib.php`, then `fcm.php`, then `api.php`
   (guarded requires keep a partial upload up). `php -l` each.
6. Verify: public `/api/health` minimal; `?detail=1` with
   `X-Cron-Secret` shows flags; explore counts; signed ACK
   purges, unsigned 403; cap admit/leave; push subscribe +
   FCM register proof/clock; cron run drains queue and
   reconciles counters; spoofed `pub` view-once withheld.
7. Web patch (`web/qa-interop/`) with/before, SW cache bump.
8. Rollback: restore backed-up `api.php`/`lib.php`/`fcm.php`;
   additive tables/indexes/modules may stay. Re-null
   `push_jobs.preview`/`sender_name` after any rollback window
   (old code stores preview plaintext again).

Verification at staging time: PHP 8.3 `php -l` clean on all
eight staged PHP files, include smoke (proof freshness,
preview encode/decode, FCM error classes on realistic JSON),
`node --check` on changed JS, `web/qa-interop` node tests
(59 assertions). No live deploy, no phone behaviour claimed.
