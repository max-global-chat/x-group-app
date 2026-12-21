# Fresh start — wipe server user/chat data, keep config

**Not executed by creating these files.** This is the owner's
one-time "delete everything and start again" tool for the
Hostinger API database. It truncates chat relay, directory,
account/auth, push, business/channel, support and moderation
tables (44 tables, listed in `fresh_start.php`), and preserves:

- the private `config.php` file (only read, never modified;
  its secrets are **not** copied into the backup),
- `owner_settings` (monetization / TTL switches),
- `counter_state` (4-char code sequence — wiping it would
  re-issue codes people already have),
- `xg_meta` diagnostics (only user-derived `ps:*` push clocks
  are deleted).

Phones keep their local chats/identities; the **server** copy
goes, so old @usernames/codes stop resolving and push
registrations die until people re-register. Abuse bans
(`banned_pubkeys`) are cleared too.

## Safe order (owner, on the server)

1. Put `fresh_start.php` in a **private** directory (never
   inside `public_html` — it refuses to run from the web, but
   don't give it the chance).
2. Dry run first (default; changes nothing, shows row counts):

   ```sh
   php fresh_start.php --config=/path/to/api/config.php
   ```

3. Read the plan. If it lists **unknown tables**, stop: a new
   table exists that this script doesn't know. Add it to the
   truncate or preserve list first (or accept preserving it
   with `--allow-unknown-tables`).
4. Real run — backup is written first, outside `public_html`,
   and the run aborts if the backup fails:

   ```sh
   php fresh_start.php --config=/path/to/api/config.php \
       --backup-dir=/path/outside/public_html/backups \
       --confirm
   ```

   Without `--confirm` nothing is changed; `--confirm`
   without `--backup-dir` is refused. The backup is a plain
   SQL dump (0600) with a printed SHA-256 — keep it until the
   fresh start is proven, then delete it (it contains user
   data).
5. Verify: `GET /api/health`, then register a throwaway
   account and send a DM before announcing.

## Manual SQL alternative

`fresh_start.sql` is the same truncate list for phpMyAdmin
(`php fresh_start.php --print-sql` regenerates it). It has
**no** backup or confirmation guard — export a backup in
phpMyAdmin/hPanel first, and delete lines for tables that
don't exist yet. Prefer the PHP script.

## Tests

`php server/fresh_start/tests/run.php` — pure gate/list tests,
no database, never truncates anything.
