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
 * xg_db_try() in lib.php). Takes the SAME MySQL named lock as
 * POST /api/cron/run ('xg_cron') so it never fights the API
 * cron for row locks; a locked run skips (exit 0). All sweeps
 * are batched under a 50-second deadline.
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
$lockSt = $pdo->query("SELECT GET_LOCK('xg_cron', 0) AS got");
$lockRow = $lockSt ? $lockSt->fetch() : null;
if (!$lockRow || (int)$lockRow['got'] !== 1) {
    echo json_encode(['ok' => true, 'skipped' => 'locked']) . PHP_EOL;
    exit(0);
}
register_shutdown_function(function () use ($pdo) {
    try { $pdo->query("SELECT RELEASE_LOCK('xg_cron')"); } catch (Throwable $e) {}
});
$now = time();
$deadline = $now + 50;
$report = [];

/** Bounded delete helper: never one giant locking DELETE,
 *  and never past the run deadline. */
function xg_prune(PDO $pdo, string $sql, array $params, int $batch = 1000): int
{
    global $deadline;
    $total = 0;
    do {
        if (time() >= $deadline) break;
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

// 2. Legacy push-preview plaintext must not linger: new jobs
//    store none (publish keeps it in request memory only);
//    null any pre-fix remainder, sender name included, batched.
$report['previews_nulled'] = 0;
while (time() < $deadline) {
    $st = $pdo->prepare(
        "UPDATE push_jobs SET preview = NULL, sender_name = '' "
        . "WHERE preview IS NOT NULL OR sender_name <> '' LIMIT 1000"
    );
    $st->execute();
    $n = $st->rowCount();
    $report['previews_nulled'] += $n;
    if ($n < 1000) break;
}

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
        'DELETE FROM fcm_wake_queue WHERE attempts >= 10 '
        . 'OR created_at < DATE_SUB(NOW(), INTERVAL 7 DAY)',
        []
    );
}

// 8. Weekly table optimization (Sunday 03:xx UTC window only,
//    so the 15-minute cron stays cheap the rest of the week).
if ((int)gmdate('w') === 0 && (int)gmdate('G') === 3 && time() < $deadline - 20) {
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
