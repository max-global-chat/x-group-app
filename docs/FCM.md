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
  token + room interest (same model as Web Push subscribe), so
  first-contact DMs wake the right phone and nobody can claim
  someone else's pubkey. Muted rooms never wake. Dead tokens are
  deleted on FCM UNREGISTERED.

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
  `register()` + `getToken()` every open, signed-proof
  registration refresh on room/identity changes (serialized,
  deduped, proof result surfaced in diagnostics), wake dedupe.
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
