# X Group — Launch Checklist (native app)
Reviewed against MEMORY.md / all prior user instructions.
Updated slice 8, 19 Dec 2026 (slices 4–7 landed since v1 of
this file: E2EE, group-info parity, media/voice/reactions,
polls/settings/identity-migration/safety numbers).
Legend: ✅ done · 🟡 partial · ❌ missing · ⛔ launch blocker

## Launch blockers (priority order)
1. ⛔ Closed-app notifications phone-proven — code complete
   both sides (slice 8): server FCM register-device/wake
   (data-only, signed proof) in tools/server-api/fcm.php,
   client registration + wake-decrypt-notify. Remaining:
   owner Firebase project + google-services.json + service
   account in server config + deploy via user Chrome +
   battery-unrestricted closed-app phone retest.
   Local notifications/preview/badge/tap-exact-chat done.
2. ⛔ Production signing keystore in CI secrets + signed
   release APK/AAB (debug-signed test builds must not ship).
   CI builds release AAB+split APK with R8 every run.
3. ⛔ Phone proof on user's device: install, permission
   prompts, logo/name, group send native→web, reply
   web→native, media, badge, restore, relay leg.
4. ⛔ Privacy policy URL + Data safety / store listing assets;
   Uptodown rebuild/update (submitted build predates redesign),
   Aptoide/APKPure; Play US$25 + 12 testers×14d (gated, recruit
   early); Apple US$99/yr + Mac (gated).
5. 🟡 AGPL: libsignal E2EE integrated, app source public;
   owner/client informed explicitly before store release.

## Identity, logo, design
- ✅ Label "X Group", package dev.xgroup.app, exact official
  logo all densities + adaptive icon
- ✅ Marigold identity, dark mode, clean/simple settings
- ✅ Hindi/EN toggle (key surfaces + Material locale),
  text-size accessibility setting (slice 8)
- 🟡 Surpass-WhatsApp discoverable features: polls, reactions,
  voice, safety numbers native; superpowers/toolkit PWA-only

## Permissions (device-level, ask once, never block chat)
- ✅ First-open flow notifications + photos/videos/audio;
  camera/mic/location at first use; Settings live status

## Storage — user's phone, not ours (WhatsApp model)
- ✅ SQLite + media on device indefinite; storage dashboard;
  server delivery/store-forward only; no 30-day wording
- 🟡 >2GB direct-only/P2P not native; backup-to-file export
  via account bundle (identity/groups, not history/media)

## Messaging & transport
- ✅ Home all chats, groups+DMs, people search, group info
  parity (members/admins/settings/leave/delete/join approval)
- ✅ E2EE Signal Sender Keys native↔PWA golden-vector proven;
  DMs un-held; safety numbers; identity migration via account
- ✅ Three legs: server publish/pull + MQTT + Nostr relays
  (slice 8: per-relay subs, transports.json merge, scoring,
  retries, dedupe, signer binding, NIP-40 expiry)
- ✅ Attach photo/video/file/camera/location, voice notes,
  encrypted hosted media, reactions/reply/edit/star/pin,
  polls+votes, presence/typing/profile, disappearing timers
- 🟡 Full-history backfill (cursor + relay limits + past keys);
  @username claim native, 4-char code/flag profile, blocking
- ✅ Scheduled messages, pin/archive/folders+filters, local
  message search, multi-select forward, reminders
  (feat/feature-gaps, docs/FEATURE-GAPS.md)
- ❌ Threads, View Once native, broadcast, stickers/GIF, topics

## Notifications
- ✅ Channel/preview/badge/tap-exact-chat/test/diagnostics
- 🟡 FCM wake code-complete; Firebase config + phone proof
  remain (blocker 1). Server deploy NOT done (user Chrome)

## Accounts & server
- ✅ Sign-in/create/recovery/forgot, people search, Hostinger
  phase 0, health incl. fcm flag; free, no ads/calls/chat-lock
- 🟡 Google sign-in plug-in later; server backups/monitoring

## Quality / release
- ✅ Typed Dart, lint clean, tests incl. BIP340, E2EE golden,
  permissions, storage, relay leg vs fake relay, FCM client
- ✅ CI analyze+test+debug arm64+release AAB/APK R8; slice 8
  dropped analyze-size rebuild + duplicate release build +
  non-arm64 debug splits, added pub/Gradle cache
- ✅ Perf: no artificial splash delay, fixed-height home rows,
  bounded chat cache, decode-size images; a11y semantics on
  chat rows/bubbles, tooltips, text scaling
- 🟡 APK size dominated by libsignal + Firebase native libs;
  split-per-ABI + R8 shrink on; logo asset exact/unmodified
- ❌ iOS build (gated), tablet/desktop layouts native
