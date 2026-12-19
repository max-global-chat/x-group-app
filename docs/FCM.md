# Firebase Cloud Messaging — setup (owner, ~10 min, free)

App + server code are ready (slice 8, 19 Dec 2026). Closed-app
push goes live when the owner adds the Firebase config; until
then the app builds/runs with local notifications only and
diagnostics + `/api/health` (`fcm:false`) say so honestly.

## Design (privacy)
- Server sends **data-only** FCM messages: `{room, kind:"wake"}`.
  No message text, no sender name, no preview, no notification
  payload ever goes to Google.
- On wake the phone pulls ciphertext from our server, decrypts
  on-device (Signal), and posts the local notification with
  preview (recipient toggle) + badge. Tap opens the exact chat.
- Background isolate shows a content-free "New message" if it
  cannot sync; foreground sync then decrypts and previews.
- Registration carries a signed proof binding device pubkey +
  token + room interest (same model as Web Push subscribe), so
  first-contact DMs wake the right phone and nobody can claim
  someone else's pubkey. Muted rooms never wake. Dead tokens are
  deleted on FCM UNREGISTERED.

## Owner steps
1. console.firebase.google.com → Add project (free Spark plan,
   no card). Name: X Group.
2. Add Android app: package `dev.xgroup.app`. Download
   `google-services.json` → `android/app/google-services.json`
   (gitignored by default; commit deliberately or inject in CI).
   The Gradle google-services plugin applies automatically only
   when the file exists — builds without it keep working.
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
  modern `register()`/`onRegistered`, signed-proof registration
  refresh on room changes, foreground wake → SyncEngine
  pull/decrypt/notify, background handler (content-free).
- `lib/data/api_client.dart` — `registerPushToken` /
  `unregisterPushToken` (best-effort, never block chat).
- Server `tools/server-api/fcm.php` — proof verify, device/room
  tables, OAuth2 service-account JWT, data-only HTTP v1 sends
  (parallel batches of 50, collapse per room, 1h TTL, HIGH
  priority), dead-token cleanup. Hooked into message publish
  beside Web Push fanout, exactly once per queued push job.
- Routes: `POST /api/push/register-device`,
  `POST /api/push/unregister-device`, `/api/health` `fcm` flag.
- Manifest default channel `messages_v2`; Settings diagnostics
  show live push status.
