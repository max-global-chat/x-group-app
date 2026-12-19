# Worker11 phase-4 hardening — fix report

Branch `feat/hardening` from native main `932bde1`. Server PHP +
web changes are **staged** in `docs/server-hardening/` (parse-
checked, not deployed). No calls, no secrets, no merge/publish.

## Adversarial audit findings → fixes

### Native (fixed in this branch)
1. **Message page bug**: `messages()` was `ASC LIMIT 200` = the
   *oldest* page; chats past 200 messages never showed newest.
   Now latest page (DESC+reverse) with `(created_at,id)` cursor.
2. **N+1 poll votes**: chat load queried votes per poll; also
   `pollVote()` re-queried all votes. Now one `pollVotesForChat`
   query + single-row lookup.
3. **Serial fanout**: presence/profile/pull/bundle per room was
   fully sequential (100 rooms = 100 round trips before pull).
   Now bounded concurrency (`runBatched`, 4 normal / 2 low-RAM).
4. **Unbounded outbox/side-event scans**: due-only + batch limit
   queries; batch ingest in one transaction; `messagesByIds`.
5. **Missing DB indexes** (DB v8, idempotent): chats last_at,
   pinned/starred/expires(partial)/locked/reply/sender, outbox +
   side_outbox due, members pubkey, reactions target, poll votes,
   signal room members pubkey.
6. **Cursor trust**: pull cursor only moves forward
   (`advanceCursor`), page deduped by event id, limit clamped.
7. **Spoiler leak**: notification + push preview + chat snippet
   now spoiler-safe (`||secret||` never reaches lock screen).
8. **Media trust**: magic-byte MIME sniff + quarantine
   (executables, declared-vs-actual mismatch saved as
   `.quarantine`, never rendered inline); media URL guard
   (https, no IP-literal/localhost/private/credential URLs);
   Blossom download size cap + optional SHA-256 verify.
9. **Clock skew / token**: server `time` observed (clamped
   ±5 min, smoothed), session expiry tracked, refresh-before-
   expiry decision; server errors sanitized before display/log.
10. **Log hygiene**: `sanitizedLog` redacts bearer/token/hex/
    base64/email, single-line, capped.

### Server PHP (staged: `docs/server-hardening/`)
11. **View-once spoofing**: `GET /messages?pub=<victim>` was
    unauthenticated — anyone could consume a victim's view-once
    deliveries; DM room ids derive from pubkeys. Fix:
    `xg_pub_proof_ok()` signed proof binding pub+room, else
    anonymous (view-once withheld).
12. **5,000 cap race + full scan**: check-then-insert on
    `COUNT(DISTINCT sender)`. Fix: `room_members` +
    `room_counters … FOR UPDATE` atomic admit; existing members
    never locked out.
13. **Fanout N+1** (cron): per-room recipient/title queries →
    `xg_fanout_batch()` one query each for many rooms.
14. **Cron TTL locking**: unbounded DELETEs → `xg_batched_delete`
    LIMIT batches under deadline; cron lock state/stuck reporting.
15. **Health fingerprinting**: public health = ok/version/time
    only; capability flags behind cron secret.
16. **Exception-message logs** could carry paths/SQL →
    `xg_log_event` allowlist + redaction.
17. **Route authz matrix**: every route classified
    public/proof/token/admin/capability/cron; unknown = deny.
    Verified existing: publish sig+room binding+DM party, admin
    delete/admins (last-admin guard), meta proof+member, push
    proof, cron secret+lock, unfurl SSRF pinning — all sound.
18. **New staged routes**: `POST /messages/batch` (≤50, per-item
    idempotency, 405 until `xg_publish_one` extraction → client
    falls back), `POST /messages/ack` (monotonic cursor),
    `POST /auth/refresh` (rotation, old token revoked, 60s skew
    leeway), `POST /upload/session|chunk|complete` (resume plan,
    chunk acks idempotent, SHA-256 + MIME quarantine, no URL for
    quarantined files).

### Web (staged)
19. `web-hardening.js` mirrors spoiler/checklist/forward-guard/
    smart-search/media-URL/low-RAM logic; integration steps in
    `docs/server-hardening/INTEGRATION.md`.

## Features added (native, wired in UI)
- **Catch-up digest**: app-bar “Catch up” — pinned, @mentions
  (incl. @all, assigned tasks), open polls, open tasks (24h).
- **Spoiler blur**: `||text||` tap-to-reveal; safe previews.
- **Reply chains**: tap a reply quote → full chain, cycle-safe.
- **Forwarding guardrails + watermark**: locked/deleted/
  disappearing/poll refused with reason; `↪ Forwarded [from X]`
  once, never stacked; media forwards from on-device copy.
- **Checklist/task messages**: attach → one task/line, `@user`
  assignment, tap to tick (any member, `checklists` side event,
  single-flip validation + LWW; markdown = readable on web).
- **Timed poll**: countdown label (“Ends in 1 h”), ended state
  already enforced on vote + ingest.
- **Smart search filters**: `from: has:media|link|poll
  is:pinned|starred before:/after:` + terms, on-device only,
  in the search screen alongside people results.
- **Low-RAM mode**: Settings toggle; smaller pages, fewer
  parallel rooms, slower timers, no media prefetch policy.

## 5,000-member stress checklist
- [ ] Seed group to 4,999 members; two new senders publish
      concurrently → exactly one admitted, other gets
      “This group is full”; existing member still sends.
- [ ] Invite link at cap: join refused, preview still loads.
- [ ] 5,000-member group: send 100 msgs/min for 10 min; pull
      p95 < 2s, no cursor rewind, dedupe holds (server+MQTT+relay).
- [ ] Fanout: 5,000 subscriptions, one publish → immediate
      fanout capped/coalesced, cron drains remainder, no
      duplicate notifications on replay.
- [ ] Poll with 5,000 votes: tally renders, one-query load,
      vote change LWW, timed end rejects late votes.
- [ ] Checklist toggle storm (100 members): final state = last
      writer, no body corruption.
- [ ] Backfill: fresh device joins, history pages oldest-first,
      RAM bounded (page sizes), locked placeholders heal.
- [ ] Cron during peak: TTL batched deletes don't block publish
      >1s; second cron run skips as locked; stuck-lock reported.
- [ ] Low-RAM device (2 GB): open 5,000-member group, scroll,
      search, digest — no OOM, timers at low-RAM cadence.
- [ ] Batch publish 50 + replay same batch → 50 rows, 50 push
      jobs, per-item results stable.

## Manual test matrix
| Area | Case | Expect |
|---|---|---|
| DM | First-contact DM, app closed | Notification + readable (not locked) on open |
| DM | Spoofed `pub` view-once pull (staged server) | Withheld; real recipient still gets it once |
| DM | Forward disappearing/locked msg | Refused with reason |
| Cap | Join at 5,000 / existing member sends | Refused / sends fine |
| Cap | Admin removes last admin | 409 last_admin |
| Auth | Refresh rotation, reuse old token | New works, old 401 |
| Auth | Device clock +10 min | Proofs use server-adjusted time; no lockout |
| Auth | Non-admin delete-for-everyone (server) | 403; author delete works |
| Gallery | Send exe renamed .png | Receiver: `.quarantine`, not inline |
| Gallery | Media URL = https://127.0.0.1/… | Download refused |
| Gallery | Large upload interrupted, resumed | Only missing chunks re-sent; checksum gate |
| Cron | Two cron runs overlap | One runs, one skips locked |
| Cron | 1M expired rows | Batched deletes, publish unaffected |
| Features | Spoiler in notification/preview | Blurred placeholder only |
| Features | Checklist tick by non-author | Syncs to all; replay doesn't flip back |
| Features | Smart search `from:x has:media` | Only matching, on-device |
| Features | Digest after 24h away | Mentions/pinned/polls/tasks listed |

## Verification
- `flutter analyze` — no issues.
- `flutter test` — see branch CI/local run (hardening tests in
  `test/hardening_test.dart`).
- `php -l` hardening.php + routes-phase4.php — clean (staged).
- `node --check web-hardening.js` + smoke run — clean (staged).
- Not done: server deploy, web deploy, phone proof, merge.
