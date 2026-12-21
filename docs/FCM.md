# Firebase Cloud Messaging — setup (owner, ~10 min, free)

App + server code are ready (slice 8, 19 Dec 2026).
**19 Dec 2026: Android client config installed and committed**
— project `x-group-c57f3`, package `dev.xgroup.app`
(`android/app/google-services.json`; client config, not a
secret). The google-services Gradle plugin now applies in CI
and `Firebase.initializeApp()` has its config. Closed-app push
still needs steps 4–6 below (service-account key on the
Hostinger server only — never in git — server deploy, and the
closed-app phone proof); diagnostics + `/api/health`
(`fcm:false`) say so honestly until then.

## Design (privacy)
- Server sends **data-only** FCM messages:
  `{room, kind:"wake", mid, ts}` (mid/ts content-free, for wake
  dedupe + diagnostics). No message text, no sender name, no
  preview, no notification payload ever goes to Google.
- On wake — foreground or background isolate (app closed) —
  the phone pulls ciphertext from our server, decrypts
  on-device (Signal), and posts the local notification with
  preview (recipient toggle), mute honoured, badge = total
  unread, stable per-chat notification id. Tap opens the exact
  chat. Duplicate wakes / already-read messages do not re-alert.
- Only if the pull itself fails does the background isolate
  show a generic "New message"; tapping opens the chat and
  foreground sync heals (incl. locked first-contact DMs).
- Alerts group per chat (MessagingStyle, last 5 lines) under a
  silent group summary; Reply / Mark read / Mute actions work
  from the notification, closed app included (reply queues
  encrypted via the durable outbox). Re-alerts inside 2.5s
  update silently. Large groups (500+ members) alert only for
  mentions/@all/admins by default (Settings toggle; unknown
  member count fails open to alerting).
- Registration carries a signed proof binding device pubkey +
  target + room interest (same model as Web Push subscribe), so
  first-contact DMs wake the right phone and nobody can claim
  someone else's pubkey. Muted rooms never wake. Dead targets are
  deleted on FCM UNREGISTERED.
- **Target kinds (21 Dec 2026 root cause):** firebase_messaging
  17 `register()`/`onRegistered` deliver a Firebase Installation
  ID (FID); `getToken()`/`onTokenRefresh` deliver a legacy
  registration token. They are different HTTP v1 targets
  (`message.fid` vs `message.token`). The client now tags every
  identifier (`targetKind: fid|token`, legacy token preferred
  when both arrive), the server stores `fcm_devices.target_kind`
  and echoes it, and the wake payload uses the matching field.
  Before this, the FID race could unregister the real token and
  leave only an FID row sent as `message.token` — diagnostics
  said "token yes, registered yes" while no closed-app wake
  arrived. Old-client rows heal: undeclared/mislabelled FIDs are
  inferred by shape at registration and at send time.

## Owner steps
1. console.firebase.google.com → Add project (free Spark plan,
   no card). Name: X Group.
2. ~~Add Android app~~ DONE 19 Dec 2026: package
   `dev.xgroup.app`, `google-services.json` committed at
   `android/app/google-services.json`. The Gradle
   google-services plugin applies automatically when the file
   exists — builds without it keep working.
3. (iOS later) Add iOS app, `GoogleService-Info.plist` →
   `ios/Runner/`, upload APNs key in Firebase console.
4. Firebase console → Project settings → Service accounts →
   Generate new private key. Put the JSON on the Hostinger
   server OUTSIDE public_html (e.g. `~/private/fcm.json`) and
   set in `config.php` (server only, never committed):
   `'fcm_service_account_file' => '/home/USER/private/fcm.json'`
   (inline `'fcm_service_account_json'` fallback exists).
5. Deploy server files via the user's Chrome (Hostinger file
   manager): `api.php`, `lib.php`, `webpush.php`, **`fcm.php`**
   (new), `schnorr.php`, `unfurl.php`. Parse-check PHP before
   upload. `config.php` untouched except the FCM keys above.
   Tables auto-create on first registration (`schema-fcm.sql`
   is the same DDL for the record; import optional).
   Verify: `GET /api/health` shows `"fcm":true`.
6. Phone-proof: install build with google-services.json, close
   app fully, send from another device, confirm notification +
   preview + badge + tap-to-chat. Also battery Unrestricted.

## Code map
- `lib/data/fcm_service.dart` — init (fails soft without config),
  `register()` (FID) + `getToken()` (legacy token) every open,
  typed-target registration refresh on room/identity changes
  (serialized, deduped; explicit `register()` — permission flow,
  diagnostics refresh, identity restore — forces a server
  registration so a wiped/dead-deleted server row heals), wake
  dedupe. Diagnostics lines are exact: `FCM target on this
  phone: yes (fid|token)`, `Server target kind: fid|token`
  (or `unknown — old server, update pending`), and the wake
  outcome `permission-denied` when Android notification
  permission is off (filing still happens; nothing can alert).
- `lib/data/wake_service.dart` — the closed-app wake itself:
  pull/decrypt/alert via SyncEngine, muted/preview/badge,
  generic fallback only on pull failure, last-wake result
  persisted for Settings diagnostics.
- `lib/data/api_client.dart` — `registerPushToken` /
  `unregisterPushToken` (best-effort, never block chat).
- Server `tools/server-api/fcm.php` — proof verify, device/room
  tables, OAuth2 service-account JWT, data-only HTTP v1 sends
  (parallel batches of 50, collapse per room, 7d TTL, HIGH
  priority), dead-token cleanup, transient-failure retry queue
  (`fcm_wake_queue`, drained by cron). Hooked into message
  publish BEFORE Web Push fanout, exactly once per queued push
  job, plus once for a same-sender heal replacement.
- Routes: `POST /api/push/register-device`,
  `POST /api/push/unregister-device`, `/api/health` `fcm` flag.
- Manifest default channel `messages_v2`; Settings diagnostics
  show live push status.

## QA fix round (20 Dec 2026, branch qa-fix-notif)
- `fetchToken`/`tryInit`/`register` never request notification
  permission (they run on every open + diagnostics refresh).
  Only `FcmPushService.requestPermission()` prompts — call it
  from the permission flow / Settings on a user tap.
- Proof failure no longer loses the whole registration: the
  server 403s a bad/stale proof, so the client retries once
  without proof (known rooms still wake), keeps the proof
  error in diagnostics, and retries the proof on backoff.
  Proofs sign at server-adjusted time when the health clock
  offset is known (server window ±300s; offset clamp ±5min).
- Diagnostics are counts/states only (server-confirmed room
  count, full-at-5,000 count, last attempt, next retry) —
  no room ids, token, or identity fingerprint. Channel line
  reflects the real sound/vibrate channel variant.
- Token rotation clears all server-confirmed state from the
  old token (a stale "registered: yes" blocked retries).
- Shade actions: Reply / Mark read / Mute 1h (Android shows
  max 3). Mute 8h / always are handled end-to-end
  (`mute_8h`/`mute` + `mute_until:<chatId>` setting, expiry
  heals in the wake path) for surfaces that can offer them.
  Locked chats: generic alert, no shade actions, and the
  action handler refuses locked chats outright. Unknown-chat
  replies queue against a placeholder chat (never lost).
  Summary/invalid-room taps go Home (`__home__`), not Saved.
- Wake isolate reads DB settings itself: sound/vibrate
  (applied via `applySoundVibrate`), preview, digest (flushed
  before the isolate dies), and the single smart-alert toggle
  (effective = `smart_large_groups` AND legacy
  `mentions_only_large_groups`; Settings shows/writes one
  switch). Grouped notification lines persist in DB settings
  (`notif_lines:<chatId>`, redacted, 5 cap, 24h) across
  isolates. Wake budget timeout never disposes mid-pull and
  never double-alerts over a filing alert; `lastPullOk` is
  reset before each wake pull.

## P0-1 deploy checklist (server push files — NOT deployed)
Source: web repo `tools/server-api/` (hashes taken 20 Dec
2026; **recompute at deploy time** — if a hash differs, the
file changed since this list and the deployer must re-verify
what they are uploading, not force-match this table).

| File | Bytes | SHA-256 |
|------|-------|---------|
| `lib.php` | 77779 | `4d37cf6ed5011ebf14cba021d9f5bb49350819ea4caecf3fa84abe91c914853e` |
| `schnorr.php` | 19366 | `ebe92ef1c734bbfe4dd1a5cd75f4de13dbede3467e549fc075f5fcc7ae6c5eb1` |
| `unfurl.php` | 56406 | `653aafd40c4dcec93e799ac214857e89dc064ada7273c8e1e2582062a127fdb1` |
| `webpush.php` | 24329 | `1a83f3141bef179e1e0fcea8d0f815a2db623c44638496a249a50792afdf14b1` |
| `fcm.php` | 27078 | `6fda0c4b53f6eb57075ffbbbfe95d1353a59665e2fcbcc5640eda904272d3ba8` |
| `api.php` | 205333 | `bd7d994f1d4cff5a09e82813d29a23a16df07d9407e260a9369267638dc67599` |

Order (includes first, `api.php` last — it `require`s
`fcm.php` when present, so uploading `api.php` first against
a missing/old `fcm.php` leaves health `fcm:false` and
register-device 503):
1. Back up live `api.php` + `config.php` + DB.
2. `php -l` every file above locally before upload (a syntax
   error broke `/api/health` on 18 Dec).
3. Upload `lib.php`, `schnorr.php`, `unfurl.php`,
   `webpush.php`, `fcm.php`, then `api.php` last.
   `config.php` untouched except the private FCM
   service-account key (step 4 above; never committed).
4. Verify `GET /api/health` → `"fcm":true`. If `fcm:false`,
   stop: service-account file/key missing — do not ship the
   native build claiming closed-app push.
5. Verify registration from the app: Settings → Notification
   diagnostics → Refresh shows `FCM target on this phone: yes
   (token)` (or `(fid)`), `Server target kind:` matching it,
   registered yes, proof stored yes, server-confirmed room
   count > 0. Refresh forces a fresh server registration.
6. Closed-app phone proof (DM + group, preview + badge +
   tap-to-chat, battery Unrestricted) before any client
   update claims notifications work.
