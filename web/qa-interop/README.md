# Web QA interop patch — STAGED, not deployed

`qa-interop.js` is a pure-helper patch for the live PWA
(`~/workspace/global-chat/index.html`, outside this repo).
Nothing here is deployed; the live tree was not edited.
Merge the helpers into `index.html` (or ship as a script the
shell loads before the app script) at the anchors below,
bump the service-worker cache version, then retest as a
fresh visitor + existing user before calling it done.
Tests: `node web/qa-interop/qa-interop.test.js` (59 assertions).

## What it fixes

1. **Sanitizer dropped native fields.** `sanitizeMessage`'s
   keep-list now gains `username`, `chunks`, `contact`,
   `quizCorrect`, `quizExplanation`, `endedTs`, `cancelledTs`
   (`XG_QA_KEEP_FIELDS`), and `xgQaApplyMessageFields(o, m)`
   runs just before `return o` to cap/shape-check them:
   username 3–20 `[a-z0-9._]`; contact card (name 60,
   username/code/pubkey/country validated, `contact` type
   normalizes to text + card, fallback text rebuilt);
   chunk manifest (≤512 × 4MB, exact index sequence, sizes
   sum to fileSize, https chunk URLs, key/iv/tag/hash caps —
   any defect drops the whole manifest); quiz fields
   (`quizCorrect` within options, single-answer forced,
   explanation ≤500, `endedTs`; `voterVis` reconciled with
   `anonymous`/`hideVoters`).
2. **Hosted media.** `url` was kept only for `hosted-video`;
   native hosted image/audio/file/video (`type` + https
   `url` + `mediaKey/Iv/Tag/Hash`) lost its download. Now
   every media kind keeps an https-only, non-private-host
   URL, and `hosted-image/audio/file/document` type names
   normalize to `image/audio/file` with `hosted: true`.
   Add `XG_QA_HOSTED_TYPES` keys to the sanitizer `types`
   list and to every render/download switch that keys on
   type, or route them through the normalized kind.
3. **Side channels.** Add `receipts`, `status`, `privacy`,
   `reports` to the MQTT topic subscriptions and the Nostr
   `#c` filter (`XG_QA_CHANNELS` maps MQTT name → Nostr
   c-tag: `receipts→receipt`, `status→status`,
   `privacy→privacy`, `reports→reports`). These four are
   **E2EE-only**: reject plaintext envelopes on them
   (`xgQaChannelAccepted(channel, isEncrypted)`), exactly
   like native, or web becomes the downgrade path. Payload
   cleaners: `xgQaCleanReceipt` (delivered/read/played/
   viewonce-opened), `xgQaCleanStatusEvent` (24h expiry,
   text/image, hosted url + media keys, status-view),
   `xgQaCleanPrivacyEvent` (disappear timer allowlist),
   `xgQaCleanReportEvent`. **Checklist already exists on
   web** (`checklists`/`checklist`) — mapping listed only,
   do not rebuild its renderer/ticking.
4. **Meta/safety preservation.** `saveMetaLocal`'s whitelist
   and `cleanGroupSafety`'s rebuild silently wiped native
   `roles`/`rolesTs`/`rolesBy`/`audit`, `removed`, `banned`,
   `automod`, `grandfathered` and any future field — one web
   admin save unbanned everyone. Merge with
   `xgQaMergeMetaPreserving(stored, patch)` and clean safety
   with `xgQaCleanSafetyPreserving(v, cleanGroupSafety)`.
   Add `rolesTs: 'roles'` and `auditTs: 'audit'` to
   `META_VALUE_FIELDS` so those actor proofs verify.
   Unknown fields are preserved with hard bounds (depth,
   key count, string size, no `__proto__`/`constructor`).
5. **Moderator semantics.** `xgQaRoleOf`/`xgQaCan` mirror
   native `GroupRoles`: owner > co-admin > moderator >
   member; moderator defaults are deleteMessages,
   approveMembers, approveHeld, pinMessages, mentionAll,
   viewAudit — **not** manageRoles/manageGroup/manageAutomod/
   removeMembers/banMembers. Moderators never join the
   legacy `admins` mirror (owner + co-admins only).
   `xgQaCanDeleteForEveryone` (author or deleteMessages,
   2-day window) replaces the author-or-legacy-admin gate;
   `xgQaCanModerateMember` enforces rank + owner-untouchable
   for remove/ban. Slow-mode/announcement/automod gates
   should treat any non-member role as privileged.
6. **`/u/` + `/join/` landing.** Share links are path links;
   the PWA only understood `#g=`/`#d=` hashes, so both fell
   to Home. At boot, before the hash router, run
   `xgQaParseLandingPath(location.pathname)`:
   - `/u/<username>` → resolve the username (directory
     lookup), show the DM invite preview (photo/name/
     @username, Message button) — never auto-send.
   - `/join/<slug>` → `GET /api/invite/<slug>`, then the
     existing invite landing (photo/name/member count,
     Join Now; Request to join for approval groups;
     existing members straight in).
   Reserved/invalid values parse to `null` → Home.
   The static host must serve the app shell for `/u/*` and
   `/join/*` (rewrite/fallback) or the path 404s before JS
   runs; keep the path intact on reload until the landing
   resolves, and never expose the sharer's own ID in either
   flow. Hash links keep working unchanged.
7. **Signed proofs the server now requires.** Content
   builders: `xgQaRelayAckProofContent` (channel
   `relayack`; sign `idsHash = sha256hex(JSON.stringify(
   sortedUniqueIds))`, tags `g=room`, `c=relayack`),
   `xgQaPubProofContent` (view-once `pub` proof for
   `GET /messages`, sent as `X-XG-Proof: base64(event)`),
   `xgQaVisibilityProofContent` (binds category/slug/
   description too — sign the server-normalized values),
   `xgQaLeaveProofContent`. Sign with the device key like
   meta-actor proofs; `created_at` in seconds, adjusted by
   the server-time offset from `/health`/error `time`.

## Compatibility notes

- Old web builds against the new server: unsigned relay
  ACKs get 403 (relay copies live until TTL — no data loss),
  view-once rows are withheld until the pub proof ships,
  visibility writes need the fuller proof. Ship this patch
  with or before the server deploy where possible.
- Push preview: the server no longer stores preview
  plaintext (see `server/tools-server-api/README.md`);
  immediate fanout still carries the sender-generated
  snippet from request memory, cron/retry sends are generic.
  No web change needed beyond not expecting a stored
  preview to come back.
