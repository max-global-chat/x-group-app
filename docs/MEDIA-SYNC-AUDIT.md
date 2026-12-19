# Worker 8 audit — media / voice / sync / Hostinger (main 932bde1)

Root causes found before changing code. Branch `feat/media-sync`.
No calls/WebRTC, no merge, no publish, no Hostinger deploy in this slice.

## Voice notes
- `VoiceRecorder` records AAC-LC 64 kbps / 44.1 kHz mono — intelligible,
  not HD. No pause/resume/lock state: `record` 6.2.1 already exposes
  `pause()/resume()/isPaused()`, unused. Elapsed is wall-clock from
  start, so a pause would inflate duration and the <500 ms discard rule.
- `VoicePlayer` has play/pause toggle only: no `setPlaybackRate`
  (audioplayers 6.7.1 supports it), no `seek`, waveform is display-only
  (no tap/drag scrub), position/duration reset on complete so scrubbing
  a finished note is impossible. Speed must persist per note/session.
- Reactions exist generically (long-press sheet + chips) but a voice
  note has no in-bubble audio reaction and no "played" signal back to
  the sender, so the sender cannot tell a note was heard.

## Presence
- Presence is published (60 s throttle, MQTT+relays) and counted for the
  group header ("N online", 90 s window in `AppState._online`), but:
  DM header never shows online/last-seen, home rows have no presence
  badge, group member rows have no badge, and `hideOnline` is stored
  but never honoured when publishing presence (privacy leak vs setting).
- `_online` is memory-only and keyed by device id; member rows key by
  member id — the join is possible but was never wired.

## Offline queue / ticks
- `MessageStatus = pending|sending|sent|failed`; UI renders clock for
  everything except `sent` (double tick). `sending`/`failed` are never
  assigned. There is no delivered/read receipt anywhere: no wire
  channel, no table, no sender-side aggregation. Outbox itself is
  durable with backoff (good) but a queued message gives the user no
  retry affordance and no distinction pending vs failed.
- Receipts must ride the existing encrypted side-event path
  (Signal envelope on MQTT+relays), never plaintext, and must be
  monotonic (read implies delivered, never regress) and idempotent
  across the three legs (dedupe by message+peer+kind).

## Pagination / thumbnails
- `AppDatabase.messages()` = `ORDER BY created_at ASC LIMIT 200`:
  a chat with >200 messages shows the OLDEST 200 and new messages
  silently never appear in the list (root cause class: wrong end).
  Chat screen reloads everything on every notify and jump-scrolls to
  bottom, so reading history while a message arrives yanks position.
- Images decode from the full file with only `cacheWidth: 720`; no
  on-device thumbnail is generated/stored, so scrolling re-decodes
  camera-size JPEGs and media tab/grid pays full price. No lazy
  placeholder: bubble height jumps when decode finishes.

## Large files
- `_publish` reads the WHOLE file into RAM (`readAsBytes`) for both
  inline (<=512 KB) and hosted paths; hosted = one AES-GCM blob + one
  Blossom PUT (120 s timeout). A 200 MB file = 200 MB+ RAM, any drop
  restarts from zero, no progress, no pause/resume, Blossom hosts
  commonly cap single uploads well below that. Download is symmetric:
  whole body in RAM, no resume, corrupt chunk = whole file lost.
- Fix shape: fixed-size chunks, each AES-256-GCM encrypted before
  upload (key/iv/hash per chunk inside the Signal envelope only),
  manifest persisted in SQLite so pause/kill/restart resumes by
  skipping finished chunks; download appends verified plaintext
  chunks to a `.part` file, renames only when complete+verified.
  Plaintext never leaves the phone; hosts see ciphertext chunks only.

## Multi-device sync
- Account bundle (password/recovery-wrapped, server-opaque) carries
  identity + group/DM list + allowlisted settings only. It is written
  on sign-in/create, never auto-updated after (`_backupNow` has no
  other caller), so a second device restores a stale chat list and no
  read state/star/pin/reaction/message continuity.
- Server message store is ciphertext envelopes with 30-day retention —
  it must NOT become plaintext history. Multi-device continuity
  therefore goes inside the E2EE backup bundle (encrypted on-device,
  server stores opaque ciphertext), size-budgeted under the existing
  bundle caps (client decrypt cap ~1.2 MB ct), union-merged on restore
  (messages by id, read state by max, settings last-writer), media
  bytes excluded (hosted refs + keys inside the encrypted bundle let
  the other device fetch ciphertext and decrypt locally).

## Hostinger (staged only — NOT deployed here)
- Live schema already has `messages(room,id)`, `uq_room_message`,
  push/FCM indexes. Gaps for this slice: no `(room,event_created_at,id)`
  index for history/backfill ordering, no index supporting cron prunes
  by `expires_at`+room together, `push_jobs` preview-nulling and
  `rate_limits`/`message_tombstones`/`view_once_deliveries` pruning
  have no single staged cron, and no staged cache/compression headers.
  Media bytes do not live on Hostinger (Blossom ciphertext), so
  "media optimization" server-side = envelope retention/prune +
  headers, not transcoding. Staged SQL/PHP/.htaccess + deploy checklist
  go in `docs/hostinger-media-sync/`, parse-checked with `php -l`,
  explicitly not uploaded.

## Honest limits kept
- Group delivered/read = first peer receipt advances the tick (exact
  per-member read list is stored; "all read" needs member-count
  truth we do not have for 5,000-member groups). DM ticks are exact.
- Chunked transfer cap: manifest travels in the Signal envelope;
  512 chunks x 4 MB = 2 GB ceiling per file in this slice.
- Backup sync is eventually-consistent (debounced upload while
  signed in), not realtime multi-device; media bytes sync via their
  hosted ciphertext refs, inline media does not sync bytes.

## Phase 5 audit (DP/logo, gallery, digest)
- DP/group logo: rectangular JPEG resize (256/384), no square
  crop UI, no WebP, avatar decodes data-URL on every build with
  initials only on corrupt data (no optimistic pending state),
  unlimited logo changes each republishing retained meta +
  share-preview (spam/rate abuse), group update is meta-only
  (already silent — must stay that way, no notice/push).
- Gallery: only inside group info media tab (images only, full
  file decode); DMs have no per-chat gallery. Auto-download is
  global only; per-chat mediaVisibility is saved but inert.
  Download failures are swallowed (`catch (_)`) — user sees a
  tap-to-download bubble forever with no banner/retry reason.
- Notifications: one per message per chat (same id replaces, so
  bursts collapse silently losing count/lines); no digest mode.
