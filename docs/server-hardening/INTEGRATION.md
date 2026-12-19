# Server + web phase-4 integration (STAGED — do not deploy without approval)

Nothing in this folder is live. Native client already tolerates
the old server (batch → 404/405 fallback, ack/refresh best-effort).

## Deploy order (when approved)
1. Import `schema-phase4.sql` (phpMyAdmin), run the commented
   room_members backfill, verify counts vs `COUNT(DISTINCT sender_pubkey)`.
2. Upload `hardening.php` + `routes-phase4.php` beside `api.php`/`lib.php`.
   Parse-check on the server first (`php -l` both files).
3. In `api.php`: `require hardening.php` after `lib.php`;
   `include routes-phase4.php` before the final 404 block.
4. Anchor edits in `api.php`/`lib.php`:
   - Health: return `xg_health_public()`; move capability flags
     behind the cron secret (`?detail=1` + `X-Cron-Secret`).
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
5. Web: add `web-hardening.js` helpers to `index.html`; wire
   spoiler blur in message render + spoiler-safe notification/
   preview text, checklist render + `checklists` side channel,
   forward guard + watermark, smart-search filters, catch-up
   digest, low-RAM page sizes. Bump SW cache version.
6. Verify: `/api/health` (public shape), batch publish 2 items +
   replay (idempotent), ack replay (monotonic), refresh rotation
   (old token 401), view-once with spoofed `pub` (withheld),
   cap at 5,000 (stress checklist in `docs/FIX-REPORT.md`).

## Rollback
Remove the two `require/include` lines; tables/indexes are
additive and harmless to leave. Clients fall back automatically.
