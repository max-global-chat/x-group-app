<?php
/* X Group — device-first relay cleanup (CLI cron, staged).
 *
 * Hostinger cron (hourly is plenty), e.g.:
 *   php /home/<user>/public_html/api/cron_cleanup.php
 * CLI only — a web hit answers 403 and does nothing. Purges
 * DM (>72h), group (per-admin TTL 24-72h, owner default),
 * status (>24h) and media-chunk relay copies, plus stale
 * acks/reports/broadcasts, in bounded batches under a
 * 50-second deadline (xg_df_cleanup).
 *
 * Locking: the SAME MySQL named lock as POST /api/cron/run
 * ('xg_cron'), so this sweep can never run concurrently with
 * the API cron's cleanup/push and fight it for row locks.
 * A locked run skips cleanly (exit 0) — the API cron also
 * calls xg_df_cleanup(), so nothing is lost by skipping.
 * Prints counts only — never content.
 */
if (PHP_SAPI !== 'cli') {
    http_response_code(403);
    echo "forbidden\n";
    exit(1);
}
require_once __DIR__ . '/lib.php';
require_once __DIR__ . '/device_first.php';

$pdo = xg_db_try();
if ($pdo === null) {
    fwrite(STDERR, "database unavailable\n");
    exit(1);
}
$lockSt = $pdo->query("SELECT GET_LOCK('xg_cron', 0) AS got");
$lockRow = $lockSt ? $lockSt->fetch() : null;
if (!$lockRow || (int)$lockRow['got'] !== 1) {
    echo json_encode(array('ok' => true, 'skipped' => 'locked')) . "\n";
    exit(0);
}
try {
    if (function_exists('xg_cron_heartbeat_write')) {
        xg_cron_heartbeat_write($pdo);
    }
    $counts = xg_df_cleanup($pdo, time() + 50);
    echo json_encode(array('ok' => true, 'cleaned' => $counts)) . "\n";
} finally {
    try { $pdo->query("SELECT RELEASE_LOCK('xg_cron')"); } catch (Throwable $e) {}
}
