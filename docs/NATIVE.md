# X Group native — status & honest gaps

Genuine Flutter app (Dart), Android first. Package `dev.xgroup.app`, label
"X Group", exact user logo, marigold identity.

## Working in this MVP
- Splash + home chat list (Saved messages, groups, DMs), create group,
  group/DM chat screens, composer, back = Home, restore last chat.
- Local SQLite (sqflite) source of truth: chats/messages/settings,
  durable outbox (message + outbox row in one transaction), unread counts.
- Device identity: secp256k1 (Nostr) keypair, secret in platform
  keystore (flutter_secure_storage), fingerprint in Settings.
- Transport + sync (slice 2, docs/TRANSPORT.md): server publish/pull
  cursor sync + MQTT wss QoS1, outbox flush with backoff, inbound
  dedupe/unread/notifications. Group text delivers native<->PWA;
  live-server signed-event proof done 19 Dec 2026.
- Account sign-in + people search against the live backend
  (POST /api/auth/login, GET /api/people/search).
- Notification permission (system prompt, once) + local notifications
  with preview toggle + tap-to-chat routing; test notification in Settings.

## Not yet — do not claim otherwise
- **E2EE**: Signal/libsignal behind `CryptoService` facade;
  `PendingSignalCrypto` throws rather than faking encryption. Inbound
  v2 = locked placeholders, DM sends held (never plaintext), group
  sends v1 plaintext with honest UI banner. AGPL decision + interop
  spike required before integrating the libsignal FFI package.
- **FCM**: no Firebase project yet (needs owner's Google account).
  `PushService` seam + local-notification path ready; FCM wake-up will
  fetch ciphertext and post locally — no plaintext via FCM.
- Media/voice/polls/reactions, group toolkit, deep links, iOS: parity
  slices after MVP phone proof.
- Release signing: debug-signed CI APK only; production keystore is
  separate and never in repo.

Live PWA stays until this app is phone-proven. No spending approved:
Play US$25 / Apple US$99yr remain gated.
