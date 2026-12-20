# Server device-first module (staged, not deployed)

Deploy order is canonical in `server/tools-server-api/README.md`.
In short: back up, import `schema-device-first.sql` (+ phase-4
and media-sync schemas), upload `device_first.php` +
`cron_cleanup.php` beside `api.php`, add `owner_password_hash`
to the server-only `config.php` (see
`config.device-first.example.php`), then upload the fixed
`lib.php`/`fcm.php`/`api.php` copies — they already require
this module, call `xg_df_cleanup()` + cap reconcile from
`POST /api/cron/run`, enforce owner bans on publish, and route
here before the final 404. `api.php.patch.txt` is the legacy
manual equivalent for a server that cannot take the fixed
copies; do not apply both. `php -l` everything (authoring env: PHP 8.3 lint +
include smoke passed; still lint on the server), then verify
`GET /api/explore`, owner login, and health detail
(`?detail=1` + `X-Cron-Secret`; public health is minimal).
Optional CLI cron: `cron_cleanup.php` hourly — it shares the
`xg_cron` lock with the API cron and skips when locked.

Contracts enforced here:
- Relay ACK requires a signed proof (DM and group): tags
  `g=room`, `c=relayack`, content `{type:'relay-ack',room,pub,
  deviceId,idsHash}`. Group purge counts ROSTER members
  (`room_members`) except the sender, never distinct senders;
  no roster = TTL purge only. Per-id purge; media chunks die
  only with their own message row.
- Group visibility proof binds the whole write (visibility,
  category, slug, description). No empty-admins takeover:
  with no server admin list only the recorded meta publisher
  (or the room's first sender) may change relay/explore
  options; with one, an admin account token AND a known-member
  signer are both required.
- Explore/invite `member_count` is the roster COUNT.
- `POST /api/groups/leave` (signed proof) and owner
  `ban_pubkey` release 5,000-cap slots via `xg_cap_release`.
- Cleanup honours the owner default group TTL (24–72h),
  batched under a deadline.

E2EE: ciphertext only; the owner dashboard is metadata-only
and cannot read message content. Monetization hooks default
OFF, explore-only, no payments. See `docs/DEVICE-FIRST.md`.
