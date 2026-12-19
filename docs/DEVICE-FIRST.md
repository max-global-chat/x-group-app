# Device-first relay, Explore, Owner dashboard (phase 3)

Branch `feat/device-first-admin` from main `932bde1`. Server PHP
and the web patch in this branch are **staged only — not
deployed**. Nothing here was published or merged.

## Model

The server is a **relay only**. Chats and media live on the
user's phone (SQLite + media folders, WhatsApp-style). The
server holds an encrypted envelope / media chunk only until
the recipient's phone downloads, decrypts and stores it, then:

1. Client sends `POST /api/relay/ack` {room, messageIds,
   deviceId, pubkey} — ids only, never content.
2. DM: the recipient's ACK purges the server copy immediately
   (the sender's ACK never purges). Group: purged when every
   known member has ACKed.
3. TTL backstop for devices that never return, swept by cron:
   **group 24–72h (group-admin set, default 48)**, DM 72h,
   status 24h, media chunks with their message / 72h.

Trade-off, stated plainly: a relay copy that expires before a
member returns is gone from the server (their phone simply
never receives it, like a WhatsApp message to a phone that
stays off past the queue window). This supersedes indefinite
server backfill for new members.

## E2EE — preserved, admin cannot read content

Messages stay Signal Sender-Keys E2EE exactly as before; this
phase changes only storage/retention and metadata surfaces.
The server stores ciphertext and never decrypts. **The Super
Admin dashboard cannot read message content** — it shows
counts/metadata (DAU/MAU, groups, relay copies, disk, reports)
and moderation acts on rooms/pubkeys/reports only. Reports
carry no content. Broadcasts are plainly-labelled owner
announcements (`GET /api/announcements`), not chat messages.

## Auto-download + Save to Gallery

Defaults ON: photos and audio auto-download on **Wi-Fi and
mobile data**; Save to Gallery ON. Settings > Storage lets
the user configure every network × type cell (photo/audio/
video/document × Wi-Fi/mobile) and the gallery toggle.

- Native Android: gallery = MediaStore album **X Group**
  (`Pictures/X Group`, `Music/X Group`, `Movies/X Group`) via
  `dev.xgroup.app/gallery` channel in `MainActivity.kt`;
  scoped storage, no permission needed to insert own media.
  OFF = private app storage only. Per-chat override rides the
existing media-visibility setting (Group info): hide =
private only, show = gallery, default = the global toggle.
- PWA fallback (web patch, local only): Cache Storage on the
  device + one-tap Save (File System Access picker where
  available, else download). Browsers cannot write the gallery.
- Roaming never auto-downloads (native policy); tap-to-download
  always works. Manual download also ACKs after storing.

## Adaptive quality / WebP caps

`AdaptiveQuality`: Wi-Fi 1600px/900KB q82, 4G 1280px/500KB
q76, 3G 800px/200KB q68, 2G 480px/80KB q58. Hard byte caps:
quality steps down, then dimensions, until the WebP fits —
photos are never rejected for size. Web mirrors this with
canvas `image/webp` + `navigator.connection`.

## Explore, invite slug/QR

Public groups only, by category (community, education,
sports, music, tech, business, local, fun), searchable.
**Private groups are hidden** from explore and invite preview
(default visibility is private). Group admins set visibility/
category/slug/description with a signed proof
(`POST /api/groups/visibility`). Invite link
`https://x-group.is-a.dev/join/<slug>`; QR payload is exactly
that link; preview shows name/logo/member count, then Join
Now. Strict **5,000-member cap** unchanged (full groups say
"This group is full", join disabled).

## Super Admin (owner) dashboard

Native: Settings > Owner dashboard. Web: same endpoints.
Owner-only auth: password checked server-side against
`owner_password_hash` in server-only `config.php`; short-lived
HMAC session token held in memory only, never persisted, no
credential in any client. Rate-limited login, fail-closed
when unconfigured.

- Stats: DAU/MAU (distinct sender pubkeys), groups, public
  groups, relay messages/chunks waiting, DB disk + free disk,
  open reports.
- Controls: run cleanup now, default group TTL, announcement
  broadcast, monetization hooks on/off.
- Moderation: verify/feature/sponsor/suspend group, ban/unban
  pubkey (server-relay enforcement patch included), resolve/
  dismiss reports. Every action audit-logged.

## Monetization hooks — OFF, no payments

Verified/featured/sponsor flags exist for explore only and
render only when the owner enables hooks server-side
(`monetization_enabled`, default `0`). `paymentsEnabled` is
hard-false in client and server. **No payments are enabled,
no checkout, no prices, anywhere.**

## i18n

`assets/i18n/en.json` + `hi.json` (45 keys, same key set).
Adding a language = add `<locale>.json` + list it in
`I18n.supportedLocales` (native) / `XG_LOCALES` (web).
Missing keys fall back to English, then the key itself.

## Paths

| Piece | Path |
|---|---|
| Native policy/settings/models | `lib/data/device_first.dart` |
| Gallery saver (Dart) | `lib/data/gallery_saver.dart` |
| MediaStore channel (Kotlin) | `android/.../MainActivity.kt` |
| Explore UI | `lib/features/explore/explore_screen.dart` |
| Owner dashboard UI | `lib/features/admin/admin_screen.dart` |
| API client additions | `lib/data/api_client.dart` |
| ACK wiring | `lib/data/transport/sync_engine.dart` |
| Settings UI | `lib/features/settings/settings_screen.dart` |
| i18n | `assets/i18n/en.json`, `assets/i18n/hi.json` |
| Server module (staged) | `server/device-first/device_first.php` |
| Server migration (staged) | `server/device-first/schema-device-first.sql` |
| Server cron (staged) | `server/device-first/cron_cleanup.php` |
| api.php insertions (staged) | `server/device-first/api.php.patch.txt` |
| Owner config template | `server/device-first/config.device-first.example.php` |
| Web patch (staged, local) | `web/device-first/device-first.js` (+ en/hi.json) |

## Server endpoints (staged)

`POST /relay/ack`, `POST /groups/ttl`, `POST /groups/visibility`,
`GET /explore`, `GET /invite/<slug>`, `POST /reports`,
`GET /announcements`, `POST /admin/login`, `GET /admin/stats`,
`POST /admin/action` (cleanup, broadcast, set_monetization,
set_default_ttl, verify/feature/sponsor/suspend/unsuspend
group, ban/unban pubkey, resolve/dismiss report).

## Cron

Existing hourly `POST /api/cron/run` calls `xg_df_cleanup()`
(patch step 2) under the same lock/heartbeat. Optional
belt-and-braces CLI: `php .../api/cron_cleanup.php` hourly.
Sweeps: DM >72h, group >per-group TTL (24–72h), status >24h,
orphan/expired media chunks, acks >7d, closed reports >90d,
broadcasts >30d. Counts only, never content.

## Deploy checklist (NOT done in this branch)

1. Import `schema-device-first.sql` in phpMyAdmin.
2. Copy `device_first.php` (+ optional `cron_cleanup.php`) to
   `public_html/api/`; apply `api.php.patch.txt` by hand.
3. `php -l` every changed PHP file before upload.
4. Add `owner_password_hash` (+ optional
   `owner_session_secret`) to server-only `config.php`.
5. Verify `GET /api/explore`, owner login/stats, ACK purge on
   a test DM/group, cron heartbeat.
6. Web: copy `device-first.js` + `assets/i18n/*.json` into the
   web repo and wire the settings/explore/admin surfaces;
   bump the service-worker cache. Not deployed here.
