<?php
/* X Group — device-first relay cleanup (CLI cron, staged).
 *
 * Hostinger cron (hourly is plenty), e.g.:
 *   php /home/<user>/public_html/api/cron_cleanup.php
 * CLI only — a web hit answers 403 and does nothing. Purges
 * DM (>72h), group (per-admin TTL 24-72h), status (>24h) and
 * media-chunk relay copies, plus stale acks/reports/broadcasts.
 * The existing POST /api/cron/run also calls xg_df_cleanup()
 * when device_first.php is deployed (see api.php.patch.txt),
 * so this script is the belt-and-braces path, not a second
 * required schedule. Prints counts only — never content.
 */
if (PHP_SAPI !== 'cli') {
    http_response_code(403);
    echo "forbidden\n";
    exit(1);
}
require_once __DIR__ . '/lib.php';
require_once __DIR__ . '/device_first.php';

$pdo = xg_db();
$lockSt = $pdo->query("SELECT GET_LOCK('xg_df_cleanup', 0) AS got");
$lockRow = $lockSt ? $lockSt->fetch() : null;
if (!$lockRow || (int)$lockRow['got'] !== 1) {
    echo json_encode(array('ok' => true, 'skipped' => 'locked')) . "\n";
    exit(0);
}
try {
    $counts = xg_df_cleanup($pdo);
    echo json_encode(array('ok' => true, 'cleaned' => $counts)) . "\n";
} finally {
    try { $pdo->query("SELECT RELEASE_LOCK('xg_df_cleanup')"); } catch (Throwable $e) {}
}
