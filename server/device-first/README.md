# Server device-first module (staged, not deployed)

Copy `device_first.php` to `public_html/api/`, import
`schema-device-first.sql`, apply `api.php.patch.txt` to
`api.php` by hand, add `owner_password_hash` to the
server-only `config.php` (see
`config.device-first.example.php`), `php -l` everything,
then verify `GET /api/explore` + owner login. Optional CLI
cron: `cron_cleanup.php` hourly (the existing
`POST /api/cron/run` already sweeps via the patch).

E2EE: ciphertext only; the owner dashboard is metadata-only
and cannot read message content. Monetization hooks default
OFF, explore-only, no payments. See `docs/DEVICE-FIRST.md`.
