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

## Slice 3 — permissions, on-device storage, notifications
- Root cause of missing prompt: v1 set `notif_asked` BEFORE a
  splash-timer request; a swallowed request (activity not resumed /
  restore navigation / process death) left the flag set, so the
  system dialog never appeared again. Media permissions were also
  absent from AndroidManifest entirely.
- Fix: explicit first-open screen (user taps Allow -> Android
  dialogs: notifications, photos, videos, audio), done-flag written
  only after the flow runs; existing installs get the v2 flow once.
  Camera/mic/location requested only at first use. Settings >
  Permissions shows live status + Allow/Open phone Settings.
- Storage is WhatsApp-style: SQLite + app-documents/media on the
  USER'S phone; server = delivery/store-forward only, Blossom =
  delivery copy for large files; received media auto-downloads to
  device (toggle), delivery copy then cleared. Storage dashboard:
  per-chat usage, clear media, auto-download control.
- Attach photo/video/file/camera/location; view images in chat,
  open files, tap-to-download when auto-download off.
- Notifications: high channel w/ sound+vibrate+badge, preview
  toggle, launcher badge = total unread, tap opens exact chat
  (incl. cold start), cancel on open, test + diagnostics screen.
  Closed-app push still needs Firebase project (honest in-app).

## Slice 6 — media encryption, voice, reactions/reply/edit/star/pin, presence, FCM scaffold
- Hosted media (>512KB): AES-256-GCM before Blossom upload, PWA
  protocol exactly (random key/IV, ct‖tag bytes, mediaKey/mediaIv/
  mediaTag/mediaHash inside the Signal envelope). Receiver
  verifies SHA-256 then decrypts on-device; tamper/wrong key
  rejected, delivery copy kept. Encryption failure = outbox hold,
  never plaintext upload. Inline ≤512KB rides inside the envelope.
- Voice notes: record (mic first-use), live waveform, AAC/m4a,
  duration + 40 peaks (PWA shape); play/pause/progress, one at a
  time; composer mic when empty, recording bar cancel/send.
- Reactions (toggle, chips), reply quotes, edit (author, 15 min),
  star (personal), pin (shared, max 3, LWW clock) — PWA wire
  shapes on reactions/edits/pins channels, Signal-encrypted side
  events, durable side_outbox for offline, author/window checks
  on ingest, plaintext side events only in non-E2EE rooms.
- Presence (all rooms) + typing (2s throttle, 4s expiry) +
  profile sync channels; header typing/online, member sightings.
- FCM scaffold (docs/FCM.md): firebase_core/messaging, wake-up
  data-only design, decrypt-on-device preview/badge, modern
  register/onRegistered, google-services plugin conditional on
  config file — build/app unaffected without Firebase project.
- DB v6. Tests: 47/47 local (7 new slice-6).
