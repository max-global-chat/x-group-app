# Hostinger media/sync — STAGED, NOT DEPLOYED

Worker 8 staged server changes. Nothing in this folder has been
uploaded to Hostinger. Deploy is a separate reviewed step:

1. Back up the API database in hPanel.
2. Import `schema-media-sync.sql` in phpMyAdmin (run once;
   duplicate-index errors on re-import are harmless).
3. Upload `cron-media-sync.php` beside `api.php`/`lib.php`,
   parse-check first (`php -l`), then add an hPanel cron:
   every 15 minutes, `php <api-dir>/cron-media-sync.php`.
4. Merge `htaccess-media-sync.txt` into the API `.htaccess`.
5. Verify `/api/health`, publish+pull a test envelope, check
   `xg_meta.cron_media_sync_last_run` advances.

Notes:
- Media bytes do not live on Hostinger: chunked files are
  per-chunk AES-GCM ciphertext on Blossom; the manifest travels
  inside the Signal envelope. Server "media optimization" is
  envelope retention/pruning + compression headers, not
  transcoding. Thumbnails are generated on-device.
- The cron prunes only expired delivery state; it never reads
  message content and never touches account bundles (the E2EE
  multi-device backup sync store).
- Parse-checked in this slice: `php -l cron-media-sync.php`.
