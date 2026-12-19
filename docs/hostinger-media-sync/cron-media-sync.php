<?php
declare(strict_types=1);
/**
 * X Group media/sync maintenance cron — STAGED, NOT DEPLOYED.
 *
 * Deploy (reviewed, separate step): place beside api.php/lib.php
 * on Hostinger, add an hPanel cron every 15 minutes:
 *   php /path/to/api/cron-media-sync.php
 * It only prunes expired delivery state. It never reads message
 * content, never touches account bundles, and never deletes
 * unexpired envelopes. Media bytes are Blossom ciphertext and
 * are not stored here, so there is nothing to transcode.
 *
 * Requires the same config.php as api.php (DB credentials via
 * xg_db_try() in lib.php). Safe to run concurrently: every DELETE
 * is bounded and idempotent.
 */
if (PHP_SAPI !== 'cli') {
    http_response_code(404);
    exit;
}
require __DIR__ . '/lib.php';

$pdo = xg_db_try();
if ($pdo === null) {
    fwrite(STDERR, "database unavailable\n");
    exit(1);
}
$now = time();
$report = [];

/** Bounded delete helper: never one giant locking DELETE. */
function xg_prune(PDO $pdo, string $sql, array $params, int $batch = 1000): int
{
    $total = 0;
    do {
        $st = $pdo->prepare($sql . ' LIMIT ' . (int)$batch);
        $st->execute($params);
        $n = $st->rowCount();
        $total += $n;
    } while ($n === $batch);
    return $total;
}

// 1. Expired envelopes (disappearing timer / retention expiry).
$report['expired_messages'] = xg_prune(
    $pdo,
    'DELETE FROM messages WHERE expires_at IS NOT NULL AND expires_at <= NOW()',
    []
);

// 2. Push previews must not linger: null after fanout attempt.
$st = $pdo->prepare(
    'UPDATE push_jobs SET preview = NULL '
    . 'WHERE preview IS NOT NULL AND processed_at IS NOT NULL'
);
$st->execute();
$report['previews_nulled'] = $st->rowCount();

// 3. Processed push jobs older than 7 days.
$report['push_jobs'] = xg_prune(
    $pdo,
    'DELETE FROM push_jobs WHERE processed_at IS NOT NULL '
    . 'AND processed_at < DATE_SUB(NOW(), INTERVAL 7 DAY)',
    []
);

// 4. Rate-limit windows older than a day.
$report['rate_limits'] = xg_prune(
    $pdo,
    'DELETE FROM rate_limits WHERE window_start < ?',
    [$now - 86400]
);

// 5. Delete-for-everyone tombstones older than retention (40d, matching api.php cron:
//    envelope retention is 30d, tombstone must outlive it).
$report['tombstones'] = xg_prune(
    $pdo,
    'DELETE FROM message_tombstones WHERE deleted_at > 0 AND deleted_at < ?',
    [($now - 40 * 86400)] // deleted_at is epoch seconds (api.php)
);

// 6. View-once delivery rows older than retention.
$report['view_once'] = xg_prune(
    $pdo,
    'DELETE FROM view_once_deliveries '
    . 'WHERE delivered_at < DATE_SUB(NOW(), INTERVAL 35 DAY)',
    []
);

// 7. Stale FCM wake queue rows (attempts exhausted / >1 day).
if (xg_table_exists('fcm_wake_queue')) {
    $report['fcm_wake'] = xg_prune(
        $pdo,
        'DELETE FROM fcm_wake_queue WHERE attempts >= 5 '
        . 'OR created_at < DATE_SUB(NOW(), INTERVAL 1 DAY)',
        []
    );
}

// 8. Weekly table optimization (Sunday 03:xx UTC window only,
//    so the 15-minute cron stays cheap the rest of the week).
if ((int)gmdate('w') === 0 && (int)gmdate('G') === 3) {
    foreach (['messages', 'push_jobs', 'push_deliveries'] as $table) {
        if (xg_table_exists($table)) {
            $pdo->exec('OPTIMIZE TABLE ' . $table);
            $report['optimized'][] = $table;
        }
    }
}

// Heartbeat for /health-style visibility (xg_meta, if present).
if (xg_table_exists('xg_meta')) {
    $st = $pdo->prepare(
        'INSERT INTO xg_meta (k, v) VALUES (?, ?) '
        . 'ON DUPLICATE KEY UPDATE v = VALUES(v)'
    );
    $st->execute(['cron_media_sync_last_run', (string)$now]);
}

echo json_encode(['ok' => true, 'at' => $now, 'pruned' => $report]) . PHP_EOL;
