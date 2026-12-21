<?php
/* X Group — FRESH START (wipe all user/chat data, keep config).
 *
 * CLI ONLY. Dry-run is the DEFAULT: without --confirm this
 * script only prints the plan (and, when a config is found,
 * read-only row counts). It never truncates on a dry run.
 *
 * Real run (owner, on the server, after reading README.md):
 *   php fresh_start.php --config=/path/to/private/config.php \
 *       --backup-dir=/path/outside/public_html/backups \
 *       --confirm
 *
 * Safety contract:
 *  - Web SAPI: refuses immediately (403). Never deploy this
 *    file inside public_html; run it from a private directory.
 *  - --confirm is required to change anything, and
 *    --backup-dir is required with it: a full SQL dump of
 *    every table about to be truncated (plus the preserved
 *    tables) is written FIRST (0600, outside public_html),
 *    verified non-empty, and its SHA-256 printed. Any backup
 *    failure aborts before a single TRUNCATE.
 *  - config.php is only READ (DB credentials). It is never
 *    modified, and its secrets are not copied into the backup.
 *  - Preserved tables: owner_settings (monetization/TTL
 *    switches), counter_state (4-char code sequence — wiping
 *    it would re-issue codes), xg_meta (server diagnostics;
 *    only user-derived 'ps:*' push clocks are deleted).
 *  - Unknown tables (in the DB but not in either list below)
 *    block a --confirm run unless --allow-unknown-tables is
 *    passed; unknown tables are preserved either way. This
 *    stops a future table being silently left full of user
 *    data — or silently wiped.
 *  - TRUNCATE is DDL: it cannot be rolled back. The backup
 *    file is the only way back. Phones keep their local chats
 *    and identities; this wipes the SERVER copy (accounts,
 *    directory, relay queues, push registrations), so old
 *    @usernames/codes stop resolving until people re-register.
 */

function xg_fresh_truncate_tables() {
    return array(
        /* chat relay / groups / media / status */
        'messages', 'message_tombstones', 'group_meta',
        'room_members', 'room_admins', 'media_chunks',
        'relay_acks', 'group_relay_settings', 'status_relay',
        'broadcasts', 'view_once_deliveries',
        /* directory / discoverability */
        'directory', 'usernames', 'public_profiles',
        /* accounts / auth */
        'accounts', 'account_tokens', 'account_bundles',
        'account_recovery_attempts', 'auth_sessions',
        'auth_refresh_reuse', 'auth_email_tokens',
        'auth_login_attempts', 'username_aliases',
        'passkey_credentials', 'passkey_challenges',
        'privacy_settings',
        /* business / channels */
        'business_profiles', 'catalog_items', 'channels',
        'channel_members', 'channel_posts', 'channel_reports',
        /* push registrations + queues */
        'push_subscriptions', 'push_jobs', 'push_deliveries',
        'fcm_devices', 'fcm_device_rooms', 'fcm_wake_queue',
        /* mail queue, support, moderation, rate limits.
           NOTE: banned_pubkeys is wiped too — a fresh start
           clears abuse bans; re-ban after if needed. */
        'email_outbox', 'support_tickets', 'reports',
        'moderation_actions', 'banned_pubkeys', 'rate_limits',
    );
}

function xg_fresh_preserve_tables() {
    return array('owner_settings', 'counter_state', 'xg_meta');
}

/* Parse argv into options. Pure (unit-tested). */
function xg_fresh_parse_args($argv) {
    $opts = array('confirm' => false, 'dry_run' => false,
        'allow_unknown' => false, 'config' => null,
        'backup_dir' => null, 'help' => false, 'print_sql' => false);
    foreach (array_slice($argv, 1) as $arg) {
        if ($arg === '--confirm') $opts['confirm'] = true;
        elseif ($arg === '--dry-run') $opts['dry_run'] = true;
        elseif ($arg === '--allow-unknown-tables') $opts['allow_unknown'] = true;
        elseif ($arg === '--help' || $arg === '-h') $opts['help'] = true;
        elseif ($arg === '--print-sql') $opts['print_sql'] = true;
        elseif (strpos($arg, '--config=') === 0) {
            $opts['config'] = substr($arg, strlen('--config='));
        } elseif (strpos($arg, '--backup-dir=') === 0) {
            $opts['backup_dir'] = substr($arg, strlen('--backup-dir='));
        } else {
            $opts['unknown_arg'] = $arg;
        }
    }
    if ($opts['dry_run']) $opts['confirm'] = false;
    return $opts;
}

/* Gate check. Returns an error string, or null when the run
   may proceed. Pure (unit-tested): a dry run always passes;
   a real run needs --confirm AND a backup dir outside the
   web root. */
function xg_fresh_gate($opts) {
    if (!empty($opts['unknown_arg'])) {
        return 'Unknown argument: ' . $opts['unknown_arg']
            . ' (see --help)';
    }
    if (empty($opts['confirm'])) return null; // dry-run
    if (empty($opts['backup_dir'])) {
        return '--confirm requires --backup-dir=<dir outside public_html> '
            . 'so a backup is written before anything is truncated.';
    }
    if (strpos(str_replace('\\', '/', $opts['backup_dir']),
            'public_html') !== false) {
        return 'Refusing: --backup-dir is inside public_html. '
            . 'A backup of user data must never be web-readable.';
    }
    return null;
}

function xg_fresh_sql() {
    $lines = array(
        '-- X Group fresh start — generated by fresh_start.php --print-sql',
        '-- MANUAL USE ONLY after a verified backup (see README.md).',
        '-- Preserved: config.php (file), owner_settings,',
        '-- counter_state, xg_meta (except ps:* push clocks).',
        '-- Tables that do not exist yet will error in phpMyAdmin:',
        '-- delete those lines, or prefer fresh_start.php (skips absent).',
        'SET FOREIGN_KEY_CHECKS = 0;',
    );
    foreach (xg_fresh_truncate_tables() as $t) {
        $lines[] = 'TRUNCATE TABLE `' . $t . '`;';
    }
    $lines[] = "DELETE FROM `xg_meta` WHERE `k` LIKE 'ps:%';";
    $lines[] = 'SET FOREIGN_KEY_CHECKS = 1;';
    return implode("\n", $lines) . "\n";
}

function xg_fresh_usage() {
    return "X Group fresh start (dry-run by default)\n"
        . "  php fresh_start.php [--config=PATH]            dry-run plan + counts\n"
        . "  php fresh_start.php --print-sql               print manual SQL\n"
        . "  php fresh_start.php --config=PATH \\\n"
        . "      --backup-dir=DIR --confirm                BACKUP, then truncate\n"
        . "Options: --dry-run (default), --allow-unknown-tables\n"
        . "Preserves config.php, owner_settings, counter_state, xg_meta.\n";
}

function xg_fresh_load_config($path) {
    /* An explicit --config is authoritative: never fall back
       to a different config (that could wipe the wrong DB). */
    $candidates = $path ? array($path) : array(
        __DIR__ . '/config.php',
        dirname(__DIR__) . '/tools-server-api/config.php');
    foreach ($candidates as $file) {
        if (is_file($file)) {
            $cfg = require $file;
            if (is_array($cfg) && isset($cfg['db_host'], $cfg['db_name'],
                    $cfg['db_user'], $cfg['db_pass'])) {
                return array($cfg, $file);
            }
            return array(null, $file);
        }
    }
    return array(null, null);
}

function xg_fresh_connect($cfg) {
    $dsn = 'mysql:host=' . $cfg['db_host'] . ';dbname='
        . $cfg['db_name'] . ';charset=utf8mb4';
    return new PDO($dsn, $cfg['db_user'], $cfg['db_pass'], array(
        PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,
        PDO::ATTR_DEFAULT_FETCH_MODE => PDO::FETCH_ASSOC,
        PDO::ATTR_EMULATE_PREPARES => false,
    ));
}

function xg_fresh_existing_tables($pdo) {
    $st = $pdo->prepare('SELECT TABLE_NAME FROM information_schema.TABLES
        WHERE TABLE_SCHEMA = DATABASE()');
    $st->execute();
    $out = array();
    foreach ($st->fetchAll() as $r) $out[$r['TABLE_NAME']] = true;
    return $out;
}

/* Full dump of the given tables (structure + rows) to $file.
   Binary-safe (hex literals). Returns byte count. Throws on
   any failure — caller must abort before truncating. */
function xg_fresh_backup($pdo, $tables, $file) {
    $fh = fopen($file, 'xb'); // never overwrite an old backup
    if ($fh === false) throw new Exception('cannot create backup file');
    chmod($file, 0600);
    $write = function ($s) use ($fh) {
        if (fwrite($fh, $s) === false) {
            throw new Exception('backup write failed (disk full?)');
        }
    };
    $write("-- X Group fresh-start backup " . gmdate('c') . "\n"
        . "-- Restore: import in phpMyAdmin / mysql CLI into an\n"
        . "-- EMPTY database. config.php secrets are NOT included.\n"
        . "SET FOREIGN_KEY_CHECKS = 0;\n");
    foreach ($tables as $t) {
        $st = $pdo->prepare('SHOW CREATE TABLE `' . $t . '`');
        $st->execute();
        $row = $st->fetch();
        $create = $row['Create Table'] ?? null;
        if (!$create) throw new Exception('no CREATE TABLE for ' . $t);
        $write("\nDROP TABLE IF EXISTS `" . $t . "`;\n" . $create . ";\n");
        $offset = 0;
        while (true) {
            $st = $pdo->prepare('SELECT * FROM `' . $t
                . '` LIMIT 500 OFFSET ?');
            $st->bindValue(1, $offset, PDO::PARAM_INT);
            $st->execute();
            $rows = $st->fetchAll();
            if (count($rows) === 0) break;
            foreach ($rows as $r) {
                $cols = array();
                $vals = array();
                foreach ($r as $col => $val) {
                    $cols[] = '`' . $col . '`';
                    if ($val === null) $vals[] = 'NULL';
                    elseif (is_int($val) || is_float($val)) $vals[] = (string)$val;
                    elseif (preg_match('/[\x00-\x08\x0e-\x1f\x7f]/', (string)$val)) {
                        $vals[] = '0x' . bin2hex((string)$val);
                    } else {
                        $vals[] = $pdo->quote((string)$val);
                    }
                }
                $write('INSERT INTO `' . $t . '` ('
                    . implode(',', $cols) . ') VALUES ('
                    . implode(',', $vals) . ");\n");
            }
            $offset += count($rows);
            if (count($rows) < 500) break;
        }
    }
    $write("\nSET FOREIGN_KEY_CHECKS = 1;\n");
    fflush($fh);
    if (function_exists('fsync')) fsync($fh);
    fclose($fh);
    $size = filesize($file);
    if ($size === false || $size === 0) {
        throw new Exception('backup file is empty');
    }
    return $size;
}

function xg_fresh_main($argv) {
    $opts = xg_fresh_parse_args($argv);
    if ($opts['help']) { echo xg_fresh_usage(); return 0; }
    if ($opts['print_sql']) { echo xg_fresh_sql(); return 0; }
    $gate = xg_fresh_gate($opts);
    if ($gate !== null) { fwrite(STDERR, "REFUSED: $gate\n"); return 2; }

    $truncate = xg_fresh_truncate_tables();
    $preserve = xg_fresh_preserve_tables();
    list($cfg, $cfgFile) = xg_fresh_load_config($opts['config']);

    echo ($opts['confirm'] ? "FRESH START — REAL RUN\n"
                           : "FRESH START — DRY RUN (nothing will be changed)\n");
    echo 'Truncate (' . count($truncate) . ' tables, if present): '
        . implode(', ', $truncate) . "\n";
    echo 'Preserve: config.php file, ' . implode(', ', $preserve)
        . " (xg_meta 'ps:*' push clocks deleted)\n";

    if ($cfg === null) {
        echo "No usable config.php found"
            . ($cfgFile ? " ($cfgFile lacks db_* keys)" : '')
            . " — plan only, no database connection.\n";
        if ($opts['confirm']) {
            fwrite(STDERR, "REFUSED: --confirm needs --config=<private config.php>\n");
            return 2;
        }
        return 0;
    }
    echo "Config: $cfgFile (read-only; secrets never printed)\n";
    $pdo = xg_fresh_connect($cfg);
    $existing = xg_fresh_existing_tables($pdo);
    $present = array_values(array_filter($truncate,
        function ($t) use ($existing) { return isset($existing[$t]); }));
    $absent = array_values(array_diff($truncate, $present));
    $known = array_flip(array_merge($truncate, $preserve));
    $unknown = array();
    foreach (array_keys($existing) as $t) {
        if (!isset($known[$t])) $unknown[] = $t;
    }
    sort($unknown);
    foreach ($present as $t) {
        $st = $pdo->prepare('SELECT COUNT(*) AS c FROM `' . $t . '`');
        $st->execute();
        echo sprintf("  %-28s %d rows\n", $t, (int)$st->fetch()['c']);
    }
    if ($absent) echo 'Not present (skipped): ' . implode(', ', $absent) . "\n";
    if ($unknown) {
        echo 'UNKNOWN tables (preserved): ' . implode(', ', $unknown) . "\n";
    }

    if (!$opts['confirm']) {
        echo "Dry run complete. To execute: add --backup-dir=<outside public_html> --confirm\n";
        return 0;
    }
    if ($unknown && !$opts['allow_unknown']) {
        fwrite(STDERR, "REFUSED: unknown tables exist (above). "
            . "Add them to a list in this script, or pass "
            . "--allow-unknown-tables to preserve them as-is.\n");
        return 2;
    }
    $dir = rtrim($opts['backup_dir'], '/');
    if (!is_dir($dir) && !mkdir($dir, 0700, true)) {
        fwrite(STDERR, "REFUSED: cannot create backup dir $dir\n");
        return 2;
    }
    $backupFile = $dir . '/x-group-fresh-start-backup-'
        . gmdate('Ymd-His') . '.sql';
    $backupTables = array_values(array_filter(
        array_merge($present, $preserve),
        function ($t) use ($existing) { return isset($existing[$t]); }));
    try {
        $size = xg_fresh_backup($pdo, $backupTables, $backupFile);
    } catch (Throwable $e) {
        fwrite(STDERR, 'REFUSED: backup failed (' . $e->getMessage()
            . ") — nothing truncated.\n");
        return 2;
    }
    echo "Backup written: $backupFile ($size bytes, sha256 "
        . hash_file('sha256', $backupFile) . ")\n";

    $pdo->exec('SET FOREIGN_KEY_CHECKS = 0');
    try {
        foreach ($present as $t) {
            $pdo->exec('TRUNCATE TABLE `' . $t . '`');
            echo "  truncated $t\n";
        }
        if (isset($existing['xg_meta'])) {
            $st = $pdo->prepare("DELETE FROM xg_meta WHERE k LIKE 'ps:%'");
            $st->execute();
        }
    } finally {
        $pdo->exec('SET FOREIGN_KEY_CHECKS = 1');
    }
    foreach ($present as $t) {
        $st = $pdo->prepare('SELECT COUNT(*) AS c FROM `' . $t . '`');
        $st->execute();
        if ((int)$st->fetch()['c'] !== 0) {
            fwrite(STDERR, "WARNING: $t is not empty after truncate\n");
            return 1;
        }
    }
    echo "Done. All listed tables empty; config + preserved tables untouched.\n"
        . "Backup: $backupFile\n";
    return 0;
}

/* Run only as a CLI script, never when included (tests) and
   never from the web. */
if (PHP_SAPI !== 'cli') {
    if (realpath($_SERVER['SCRIPT_FILENAME'] ?? '') === __FILE__) {
        http_response_code(403);
        echo 'CLI only';
    }
} elseif (realpath($argv[0] ?? '') === __FILE__) {
    exit(xg_fresh_main($argv));
}
