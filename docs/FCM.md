# Firebase Cloud Messaging — setup (owner, ~10 min, free)

The app code is ready. Closed-app push goes live when the owner
adds the Firebase config; until then the app builds and runs with
local notifications only and diagnostics say so.

## Design (privacy)
- Server sends **data-only** FCM messages: `{room, badge}`.
  No message text, no sender name, no preview ever goes to Google.
- On wake the phone pulls ciphertext from our server, decrypts
  on-device (Signal), and posts the local notification with
  preview (recipient toggle) + badge. Tap opens the exact chat.
- Background isolate shows a content-free "New message" if it
  cannot sync; foreground sync then decrypts and previews.

## Owner steps
1. console.firebase.google.com → Add project (free Spark plan,
   no card). Name: X Group.
2. Add Android app: package `dev.xgroup.app`. Download
   `google-services.json` → put it at `android/app/google-services.json`
   (gitignored by default; commit deliberately or inject in CI).
   The Gradle google-services plugin applies automatically only
   when the file exists — builds without it keep working.
3. (iOS later) Add iOS app, `GoogleService-Info.plist` →
   `ios/Runner/`, upload APNs key in Firebase console.
4. Server: implement `POST /api/push/register-device`
   `{token, deviceId, platform}` (client already calls it,
   best-effort) + send data-only FCM on message publish using a
   Firebase service-account key stored only in server config.
   Payload: `{"data":{"room":"<room>","badge":"<n>"},
   "android":{"priority":"high"}}` — never a notification payload.
5. Phone-proof: close app fully, send from another device,
   confirm notification + preview + badge + tap-to-chat.

## Code map
- `lib/data/fcm_service.dart` — init (fails soft without config),
  modern `register()`/`onRegistered`, foreground wake → SyncEngine
  pull/decrypt/notify, background handler (content-free).
- `lib/data/api_client.dart` — `registerPushToken` (best-effort).
- Manifest default channel `messages_v2`; Settings diagnostics
  show live push status.
