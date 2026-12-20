# Server + web phase-4 integration (STAGED — do not deploy without approval)

Nothing in this folder is live. Native client already tolerates
the old server (batch → 404/405 fallback, ack/refresh best-effort).

## Deploy order (when approved)
Canonical order lives in `server/tools-server-api/README.md`
(fixed api/lib/fcm copies with hashes). Summary:
1. Back up DB + live `api.php`/`lib.php`/`fcm.php`/`config.php`.
2. Import `schema-phase4.sql` (backfill/reconcile statements
   are ACTIVE and idempotent now), `server/device-first/
   schema-device-first.sql`, `docs/hostinger-media-sync/
   schema-media-sync.sql` (fcm_wake_queue index last). Verify
   `room_counters.member_count` = roster `COUNT(*)` per room.
3. Upload staged modules beside `api.php`: `hardening.php` +
   `routes-phase4.php` (here), `device_first.php` +
   `cron_cleanup.php` (server/device-first). `php -l` each.
4. Upload fixed `lib.php`, `fcm.php`, `api.php` from
   `server/tools-server-api/` (in that order), `php -l` each.
   The anchor edits below are ALREADY APPLIED in that copy —
   do not re-apply them by hand:
   - Health: public `{ok,version,time}` only; capability flags
     behind `?detail=1` + `X-Cron-Secret` header. (Applied;
     `xg_health_public()` helper remains available.)
   - Extract single-publish body into `xg_publish_one($item)`
     returning `['ok'=>bool,'id'=>int]`; single route and batch
     route both call it (authz can never diverge).
   - Publish cap: replace `xg_room_sender_count() >= 5000` check
     with `xg_cap_admit($pdo,$room,$sender)`; `false` → 403
     `room_full`, `null` → legacy count check.
   - GET messages: honour `pub` only when
     `xg_pub_proof_ok($pub,$room,$proof)` (proof via header
     `X-XG-Proof` base64 JSON or `proof` query param); else
     anonymous. DM rooms: also require pub is a party.
   - Cron TTL deletes → `xg_batched_delete(... LIMIT 1000 ...)`
     with the existing 50s deadline; log `xg_cron_lock_state()`
     when a run is skipped as locked.
   - Cron/immediate fanout: `xg_fanout_batch()` for recipients +
     titles across coalesced rooms (one query each, not per room).
   - Replace `error_log(... $e->getMessage())` with
     `xg_log_event('...', ['reason'=>get_class($e)])` — exception
     messages can carry paths/SQL/ids.
   - Dispatch guard: `$need = xg_route_authz($method,$seg(0),$seg(1));`
     `deny` → 404 (unknown routes stay indistinguishable).
   - Media/logo/unfurl URLs: `xg_media_url_allowed()` before any
     fetch/store; uploads: `xg_media_verdict()` quarantine = no URL.
5. Proof contracts that changed (clients must ship with/before):
   relay ACK signed proof (DM+group, roster purge), group
   visibility proof binds category/slug/description,
   `POST /groups/leave` proof, upload session/chunk/complete
   proofs, messages-ack proof binds room/pub/upTo, view-once
   `pub` proof. Exact shapes: `web/qa-interop/README.md` §7
   and `server/tools-server-api/README.md`.
6. Web: `web/qa-interop/` helpers first (sanitizer/channels/
   meta-safety/landing), then `web-hardening.js`; wire
   spoiler blur in message render + spoiler-safe notification/
   preview text, checklist render + `checklists` side channel,
   forward guard + watermark, smart-search filters, catch-up
   digest, low-RAM page sizes. Bump SW cache version.
7. Verify: `/api/health` public minimal + `?detail=1` with
   cron secret, batch publish 2 items +
   replay (idempotent), ack replay (monotonic), refresh rotation
   (old token 401), view-once with spoofed `pub` (withheld),
   cap at 5,000 (stress checklist in `docs/FIX-REPORT.md`).

## Rollback
Restore backed-up `api.php`/`lib.php`/`fcm.php` (that also
removes the require/include lines); staged module files and
additive tables/indexes are harmless to leave. Clients fall
back automatically (unsigned ACKs work again on old server,
previews return to stored-plaintext behaviour — re-null
`push_jobs.preview`/`sender_name` after any rollback window).
