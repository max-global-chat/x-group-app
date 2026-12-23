<?php
/* FCM wake target-kind contract tests (fcm.php + api.php).
   Root cause pinned here: firebase_messaging 17
   register()/onRegistered deliver a Firebase Installation ID
   (FID), getToken()/onTokenRefresh a legacy registration
   token. The wake payload must use message.fid for the
   former and message.token for the latter; sending an FID
   as message.token left diagnostics saying "registered"
   while no closed-app wake ever arrived.
   Run: php server/tools-server-api/tests/fcm_target_contract.php
   Exit code 0 = all pass. No DB or network: fcm.php only
   defines functions on include. */
error_reporting(E_ALL);
require dirname(__DIR__) . '/fcm.php';
$apiSrc = file_get_contents(dirname(__DIR__) . '/api.php');
if ($apiSrc === false) { echo "FAIL: cannot read api.php\n"; exit(1); }

$fail = 0;
function check($name, $cond) {
    global $fail;
    if (!$cond) { $fail++; echo "FAIL: $name\n"; }
    else { echo "ok: $name\n"; }
}

$fid = 'aB3dEf6hIjKlMnOpQrStUv'; /* FID shape: short base64url, no colon */
$token = str_repeat('x', 120) . ':APA91b' . str_repeat('y', 40);

/* Declared kinds from a current client are honoured. */
check('declared fid honoured', xg_fcm_target_kind($fid, 'fid') === 'fid');
check('declared token honoured', xg_fcm_target_kind($token, 'token') === 'token');
check('declared fid with token value rejected',
    xg_fcm_target_kind($token, 'fid') === null);
check('unknown declared kind rejected',
    xg_fcm_target_kind($fid, 'banana') === null);

/* Old clients (no targetKind, or a transitional client that
   labelled its FID as a token) heal by shape. */
check('undeclared FID inferred fid', xg_fcm_target_kind($fid, null) === 'fid');
check('undeclared token inferred token',
    xg_fcm_target_kind($token, null) === 'token');
check('FID mislabelled token inferred fid',
    xg_fcm_target_kind($fid, 'token') === 'fid');
check('empty target rejected', xg_fcm_target_kind('', null) === null);

/* Wake payload uses the matching HTTP v1 target field. */
$p = xg_fcm_wake_payload(array(
    'token' => $fid, 'target_kind' => 'fid',
    'room' => 'gc-abcdefghij', 'message_id' => 'm1'));
check('fid row sends message.fid',
    ($p['message']['fid'] ?? null) === $fid
    && !isset($p['message']['token']));
check('fid payload generic notification + wake data',
    $p['message']['data']['kind'] === 'wake'
    && $p['message']['data']['room'] === 'gc-abcdefghij'
    && $p['message']['data']['mid'] === 'm1'
    && $p['message']['notification']['body'] === 'New message'
    && $p['message']['android']['notification']['channel_id'] === 'messages_v2');

$p = xg_fcm_wake_payload(array(
    'token' => $token, 'target_kind' => 'token',
    'room' => 'gc-abcdefghij', 'message_id' => 'm2'));
check('token row sends message.token',
    ($p['message']['token'] ?? null) === $token
    && !isset($p['message']['fid']));

/* Pre-target_kind rows (column default 'token', FID value)
   heal at send time instead of dying as invalid tokens. */
$p = xg_fcm_wake_payload(array(
    'token' => $fid, 'target_kind' => 'token',
    'room' => 'gc-abcdefghij', 'message_id' => 'm3'));
check('legacy FID row heals to message.fid',
    ($p['message']['fid'] ?? null) === $fid);

/* Dead-target classification covers FID unregistration. */
check('FID unregistered is dead', xg_fcm_error_class(404, json_encode(array(
    'error' => array('status' => 'NOT_FOUND',
        'message' => 'Firebase Installation ID is not registered')))) === 'dead');
check('generic invalid argument is not dead',
    xg_fcm_error_class(400, json_encode(array(
        'error' => array('status' => 'INVALID_ARGUMENT',
            'message' => 'bad payload')))) === 'permanent');

/* 401/403 indict our OAuth token / service-account grant, not
   the device token: transient (queued retry), never permanent
   (dropped wake) and never dead (mass token deletion). */
check('401 unauthenticated is transient',
    xg_fcm_error_class(401, json_encode(array(
        'error' => array('status' => 'UNAUTHENTICATED',
            'message' => 'Request had invalid authentication credentials')))) === 'transient');
check('403 permission denied is transient',
    xg_fcm_error_class(403, json_encode(array(
        'error' => array('status' => 'PERMISSION_DENIED',
            'message' => 'The caller does not have permission')))) === 'transient');
check('bare 401/403 with no body are transient',
    xg_fcm_error_class(401, null) === 'transient'
    && xg_fcm_error_class(403, '') === 'transient');
/* ...but a 403 that names the device token still deletes it:
   dead checks run before the transient 401/403 rule. */
check('403 sender-id mismatch is still dead',
    xg_fcm_error_class(403, json_encode(array(
        'error' => array('status' => 'PERMISSION_DENIED',
            'message' => 'Sender id mismatch',
            'details' => array(array('errorCode' => 'SENDER_ID_MISMATCH')))))) === 'dead');
check('429/500 stay transient, 400 stays permanent',
    xg_fcm_error_class(429, null) === 'transient'
    && xg_fcm_error_class(500, null) === 'transient'
    && xg_fcm_error_class(400, null) === 'permanent');

/* A rejected cached OAuth token is evicted so the queued retry
   mints a fresh one instead of replaying the rejected token. */
$GLOBALS['xg_fcm_token_cache'] = 'stale';
$GLOBALS['xg_fcm_token_cache_until'] = time() + 3600;
xg_fcm_invalidate_access_token('some-project');
check('invalidate clears cached access token',
    ($GLOBALS['xg_fcm_token_cache'] ?? null) === null
    && (int)($GLOBALS['xg_fcm_token_cache_until'] ?? -1) === 0);

/* Registration route wires targetKind through and echoes it
   (client diagnostics + old-server detection depend on it). */
check('api parses targetKind',
    strpos($apiSrc, "\$body['targetKind']") !== false);
check('api rejects bad targetKind',
    strpos($apiSrc, "'targetKind must be fid or token'") !== false);
check('api passes kind to register',
    strpos($apiSrc, '$pub, $targetKind)') !== false);

$fcmSrc = file_get_contents(dirname(__DIR__) . '/fcm.php');
check('fcm stores target_kind',
    strpos($fcmSrc, 'target_kind = VALUES(target_kind)') !== false);
check('fcm echoes targetKind',
    strpos($fcmSrc, "'targetKind' => \$targetKind") !== false);
check('recipients select target_kind',
    substr_count($fcmSrc, 'd.target_kind') >= 3);

/* Health detail reports the auth module (22 Dec: an api.php
   without the auth hook 404'd sign-in while health was green),
   and the dispatch hook stays wired. */
check('health detail has auth flag',
    strpos($apiSrc, "'auth' => function_exists('xg_auth2_handle')") !== false);
check('auth dispatch hook wired',
    strpos($apiSrc, 'xg_auth2_handle($method, $parts)') !== false);

exit($fail === 0 ? 0 : 1);
