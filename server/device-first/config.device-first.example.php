<?php
/* Add these keys to the SERVER-ONLY config.php (never commit
 * real values). Generate the owner hash once, e.g. in a
 * one-off Hostinger cron / local PHP:
 *   php -r "echo password_hash('YOUR-OWNER-PASSWORD', PASSWORD_DEFAULT), PHP_EOL;"
 * Paste only the resulting hash below. The password itself is
 * never stored anywhere and never ships in any app.
 */
return array(
    // Super Admin (owner) dashboard password hash.
    'owner_password_hash' => 'REPLACE-WITH-PASSWORD-HASH',
    // HMAC secret for owner session tokens (32+ random chars).
    // Leave '' to reuse cron_secret.
    'owner_session_secret' => '',
);
