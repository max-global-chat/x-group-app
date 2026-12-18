# X Group native — status & honest gaps

Genuine Flutter app (Dart), Android first. Package `dev.xgroup.app`, label
"X Group", exact user logo, marigold identity.

## Working in this MVP
- Splash + home chat list (Saved messages, groups, DMs), create group,
  group/DM chat screens, composer, back = Home, restore last chat.
- Local SQLite (sqflite) source of truth: chats/messages/settings,
  durable outbox (message + outbox row in one transaction), unread counts.
- Device identity: Ed25519 keypair, private seed in platform keystore
  (flutter_secure_storage), fingerprint in Settings.
- Account sign-in + people search against the live backend
  (POST /api/auth/login, GET /api/people/search).
- Notification permission (system prompt, once) + local notifications
  with preview toggle + tap-to-chat routing; test notification in Settings.

## Not yet — do not claim otherwise
- **Transport**: messages persist locally + outbox; MQTT/Nostr/server
  publish + sync engine is the next slice. Nothing is delivered to other
  people from this build yet.
- **E2EE**: Signal/libsignal behind `CryptoService` facade; identity keys
  exist, `PendingSignalCrypto` throws rather than faking encryption.
  AGPL decision + interop spike required (mastery brief §5).
- **FCM**: no Firebase project yet (needs owner's Google account).
  `PushService` seam + local-notification path ready; FCM wake-up will
  fetch ciphertext and post locally — no plaintext via FCM.
- Media/voice/polls/reactions, group toolkit, deep links, iOS: parity
  slices after MVP phone proof.
- Release signing: debug-signed CI APK only; production keystore is
  separate and never in repo.

Live PWA stays until this app is phone-proven. No spending approved:
Play US$25 / Apple US$99yr remain gated.
