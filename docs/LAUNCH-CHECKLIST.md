# X Group — Launch Checklist (native app)
Reviewed against MEMORY.md / all prior user instructions, 19 Dec 2026.
Legend: ✅ done · 🟡 partial · ❌ missing · ⛔ launch blocker

## Launch blockers (priority order)
1. ⛔ Closed-app notifications phone-proven — needs Firebase project
   (owner Google account) + FCM wake-up + battery-unrestricted retest.
   Local notifications/preview/badge/tap-exact-chat done; a fully
   closed app cannot be woken without FCM.
2. ⛔ E2EE native↔PWA — libsignal AGPL decision (owner/client) +
   JS↔Dart golden-vector spike. Until then DMs held (never
   plaintext), groups v1 with honest banner, inbound v2 locked.
3. ⛔ Production signing keystore in CI secrets + signed release
   APK/AAB (debug-signed test builds must not be the release).
4. ⛔ Phone proof on user's device: install, permission prompts,
   group send native→web, reply web→native, media, badge, restore.
5. ⛔ Privacy policy URL + Data safety / store listing assets;
   Uptodown rebuild/update (submitted build predates redesign),
   Aptoide/APKPure; Play US$25 + 12 testers×14d (gated, recruit
   early); Apple US$99/yr + Mac (gated).
6. 🟡 Identity migration: sign-in restores account username only —
   full identity/@username/code/groups restore from encrypted
   bundle not yet wired natively. Single-ID-per-device: keystore
   identity, no second-ID path; full wipe = new ID unless account.

## Identity, logo, design
- ✅ Label "X Group", package dev.xgroup.app
- ✅ Exact official logo (user design, unmodified) all densities
  48/72/96/144/192 + adaptive icon (cream bg, safe-zone fg);
  CI placeholder-icon overwrite removed (was a defect)
- ✅ Marigold identity, dark mode; clean/simple settings
- 🟡 Surpass-WhatsApp discoverable features: superpowers/toolkit/
  collections exist on PWA, not yet native parity
- ❌ Hindi/EN language toggle native; accessibility settings

## Permissions (device-level, ask once, never block chat)
- ✅ First-open flow: notifications + photos/videos/audio system
  dialogs on user tap; done-flag only after flow runs (v1 bug fixed)
- ✅ Camera/mic/location only at first use; battery-unrestricted
  optional in diagnostics; Settings live status + open settings
- 🟡 Voice recording after mic permission (next slice)

## Storage — user's phone, not ours (WhatsApp model)
- ✅ SQLite chats/messages/outbox on device, indefinite until delete
- ✅ Media copied to app-documents/media per chat; auto-download
  toggle; delivery copy cleared after save; storage dashboard
  (per-chat usage, clear media)
- ✅ Server = delivery/store-forward only; large media via Blossom
  delivery copy; no 30-day wording anywhere user-facing
- 🟡 Any-file/very large (>2GB direct-only) + P2P: not native yet
- ❌ Backup-to-file / export-import native; gallery save (share)

## Messaging
- ✅ Home all chats, groups+DMs, search people (name/@username/code)
- ✅ Group text native↔PWA (server+MQTT, signed, deduped, outbox
  retry/backoff), restore-last-chat, back=Home
- ✅ Attach photo/video/file/camera/location; view image, open file
- 🟡 Full history backfill: cursor pull exists; past-key sharing
  waits on E2EE; presence/typing/profile/meta channels missing
- ❌ Replies/reactions/edit/delete/pin/star/forward, polls,
  checklists, events, expenses, stickers/GIF, voice notes,
  threads, View Once, disappearing timers, scheduled, broadcast,
  folders/lists, archive/pin chats, drafts, mute UI (data ready)
- ❌ Group admin toolkit, join approval, invite links/deep links,
  QR, member list/tags, group name/logo sync, 5,000 cap UI,
  @all, topics
- ❌ Unique @username claim/check native; 4-char code + flag
  profile; directory opt-in; blocking/reporting

## Notifications
- ✅ Channel high/sound/vibrate/badge, preview toggle (default on),
  badge=total unread, tap exact chat incl. cold start, cancel on
  open, muted/open-chat rules, test + diagnostics, battery guidance
- ⛔ FCM closed-app wake-up + phone proof (blocker 1)

## Accounts & server
- ✅ Sign-in (masked, errors), people search, Hostinger backend
  phase 0, health; no payments, everything free, no ads/calls/
  chat-lock/status-stories (per instructions)
- 🟡 Create account/recovery code/forgot password native;
  Google sign-in plug-in later
- 🟡 Server reliability: backups/restore test, monitoring,
  rate-limit audit; VPS only on named triggers (cost gate)
- ✅ Domain x-group.is-a.dev permanent; share previews PWA-side
- 🟡 Owned domain before permanent printing; X-name risk accepted

## Quality / release
- ✅ Typed Dart, lint clean, 20 tests (BIP340, sync, permissions
  state machine, storage, media envelope), CI analyze+test+APK
- ✅ Launch speed: first frame immediate, bootstrap behind splash,
  split-per-ABI, release minify/shrink
- 🟡 Fresh-install + existing-user regression on real phone;
  performance/accessibility budgets; crash reporting (privacy-safe)
- ❌ iOS build (gated), tablet/desktop layouts native
