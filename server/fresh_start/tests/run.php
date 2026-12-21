<?php
/* Pure tests for fresh_start.php — no DB, never truncates.
   Run: php server/fresh_start/tests/run.php */
error_reporting(E_ALL);
require dirname(__DIR__) . '/fresh_start.php';

$fail = 0;
function check($name, $cond) {
    global $fail;
    if (!$cond) { $fail++; echo "FAIL: $name\n"; }
    else { echo "ok: $name\n"; }
}

$truncate = xg_fresh_truncate_tables();
$preserve = xg_fresh_preserve_tables();
check('truncate list non-empty', count($truncate) >= 40);
check('no duplicates', count($truncate) === count(array_unique($truncate)));
check('preserve not truncated',
    count(array_intersect($truncate, $preserve)) === 0);
foreach (array('accounts', 'directory', 'usernames', 'messages',
               'auth_sessions', 'push_subscriptions', 'fcm_devices') as $t) {
    check("truncates $t", in_array($t, $truncate, true));
}
foreach (array('owner_settings', 'counter_state', 'xg_meta') as $t) {
    check("preserves $t", in_array($t, $preserve, true));
}

/* Gate: dry-run default, confirm needs backup outside web root. */
check('no args = dry run passes gate',
    xg_fresh_gate(xg_fresh_parse_args(array('x'))) === null);
check('confirm without backup refused',
    xg_fresh_gate(xg_fresh_parse_args(array('x', '--confirm'))) !== null);
check('confirm with web-root backup refused',
    xg_fresh_gate(xg_fresh_parse_args(array('x', '--confirm',
        '--backup-dir=/home/u/public_html/backups'))) !== null);
check('confirm with private backup passes gate',
    xg_fresh_gate(xg_fresh_parse_args(array('x', '--confirm',
        '--backup-dir=/home/u/private/backups'))) === null);
check('--dry-run overrides --confirm',
    xg_fresh_parse_args(array('x', '--confirm', '--dry-run'))['confirm']
        === false);
check('unknown arg refused',
    xg_fresh_gate(xg_fresh_parse_args(array('x', '--yes-really'))) !== null);

/* SQL mirrors the PHP list and never touches preserved tables. */
$sql = xg_fresh_sql();
foreach ($truncate as $t) {
    check("sql truncates $t",
        strpos($sql, 'TRUNCATE TABLE `' . $t . '`;') !== false);
}
foreach ($preserve as $t) {
    check("sql does not truncate $t",
        strpos($sql, 'TRUNCATE TABLE `' . $t . '`') === false);
}

echo $fail === 0 ? "\nALL PASS\n" : "\n$fail FAILURES\n";
exit($fail === 0 ? 0 : 1);
