<?php
/* Pure-function tests for phase6.php — no DB, no network.
   Run: php server/phase6/tests/run.php
   Exit code 0 = all pass. */
error_reporting(E_ALL);
require dirname(__DIR__) . '/phase6.php';

$fail = 0;
function check($name, $cond) {
    global $fail;
    if (!$cond) { $fail++; echo "FAIL: $name\n"; }
    else { echo "ok: $name\n"; }
}

/* Handles + cap. */
check('handle valid', xg_p6_handle_reason('@News.Daily') === null);
check('handle reserved', xg_p6_handle_reason('official') === 'reserved');
check('handle short', xg_p6_handle_reason('ab') === 'too_short');
check('handle dot edge', xg_p6_handle_reason('.news') === 'dot_edge');
check('handle bad chars', xg_p6_handle_reason('news daily') === 'bad_chars');
check('cap allows 4999->5000', xg_p6_cap_allows(4999));
check('cap refuses at 5000', !xg_p6_cap_allows(5000));
check('cap refuses above', !xg_p6_cap_allows(5001));
check('cap refuses junk', !xg_p6_cap_allows(-1));

/* Privacy audiences: deny wins, contacts fails closed server-side. */
check('everyone allows stranger',
    xg_p6_audience_allows('everyone', false, 'bob', array(), array()));
check('deny beats everyone',
    !xg_p6_audience_allows('everyone', false, 'bob', array(), array('bob')));
check('allow beats nobody',
    xg_p6_audience_allows('nobody', false, 'bob', array('bob'), array()));
check('contacts closed to stranger server-side',
    !xg_p6_audience_allows('contacts', false, 'bob', array(), array()));
check('self always allowed',
    xg_p6_audience_allows('nobody', true, 'me', array(), array('me')));
check('anonymous vs everyone',
    xg_p6_audience_allows('everyone', false, null, array(), array()));
check('anonymous vs nobody',
    !xg_p6_audience_allows('nobody', false, null, array(), array()));

/* Business hours + no-payments guard. */
check('hours valid', xg_p6_hours_valid(array('mon' => array(array('09:00', '17:30')))));
check('hours 24:00 close', xg_p6_hours_valid(array('sat' => array(array('10:00', '24:00')))));
check('hours overnight rejected', !xg_p6_hours_valid(array('mon' => array(array('22:00', '02:00')))));
check('hours bad day', !xg_p6_hours_valid(array('funday' => array())));
check('hours null ok', xg_p6_hours_valid(null));
check('payment field rejected', xg_p6_has_payment_fields(array('upi' => 'x@y')));
check('nested checkout rejected',
    xg_p6_has_payment_fields(array('item' => array('checkoutUrl' => 'https://x'))));
check('price label allowed', !xg_p6_has_payment_fields(array('priceLabel' => 'Rs 499')));
check('sortOrder allowed', !xg_p6_has_payment_fields(array('sortOrder' => 1)));
check('url ok', xg_p6_url_ok('https://example.com/shop'));
check('url scheme rejected', !xg_p6_url_ok('javascript:alert(1)'));
check('url no dot rejected', !xg_p6_url_ok('https://localhost/x'));

/* WebAuthn clientData binding. */
$cd = json_encode(array('type' => 'webauthn.get', 'challenge' => 'abc123',
    'origin' => 'https://x-group.is-a.dev', 'crossOrigin' => false));
check('clientData ok', xg_p6_client_data_ok($cd, 'webauthn.get', 'abc123',
    array('https://x-group.is-a.dev')));
check('clientData wrong challenge', !xg_p6_client_data_ok($cd, 'webauthn.get',
    'other', array('https://x-group.is-a.dev')));
check('clientData wrong origin', !xg_p6_client_data_ok($cd, 'webauthn.get',
    'abc123', array('https://evil.example')));
check('clientData wrong type', !xg_p6_client_data_ok($cd, 'webauthn.create',
    'abc123', array('https://x-group.is-a.dev')));

/* CBOR: {"fmt":"none","attStmt":{},"authData":h'0102'} */
$cbor = "\xa3\x63fmt\x64none\x67attStmt\xa0\x68authData\x42\x01\x02";
$off = 0;
$att = xg_p6_cbor_decode($cbor, $off);
check('cbor attestation fmt', is_array($att) && $att['fmt'] === 'none');
check('cbor authData bytes', isset($att['authData']['__bytes'])
    && $att['authData']['__bytes'] === "\x01\x02");
/* COSE EC2 map {1:2,3:-7,-1:1,-2:h'..32..',-3:h'..32..'} */
$x = str_repeat("\x11", 32); $y = str_repeat("\x22", 32);
$coseBin = "\xa5\x01\x02\x03\x26\x20\x01\x21\x58\x20" . $x . "\x22\x58\x20" . $y;
$off = 0;
$cose = xg_p6_cbor_decode($coseBin, $off);
check('cbor cose alg', is_array($cose) && $cose[3] === -7 && $cose[-1] === 1);
$pem = xg_p6_cose_ec2_pem($cose);
check('ec2 pem built', is_string($pem)
    && strpos($pem, 'BEGIN PUBLIC KEY') !== false);
/* (dummy point is not on the curve; parse+verify is proven
   with a real key in the round-trip below) */
check('ec2 wrong curve rejected', xg_p6_cose_ec2_pem(array(
    1 => 2, 3 => -7, -1 => 2,
    -2 => array('__bytes' => $x), -3 => array('__bytes' => $y))) === null);

/* AuthenticatorData parsing + sign-count clone rule. */
$rpHash = hash('sha256', 'x-group.is-a.dev', true);
$authData = $rpHash . chr(0x05) . pack('N', 7); // UP+UV, count 7
$parsed = xg_p6_parse_auth_data($authData, false);
check('authData flags', $parsed && $parsed['userPresent'] && $parsed['userVerified']);
check('authData count', $parsed && $parsed['signCount'] === 7);
check('authData short rejected', xg_p6_parse_auth_data('short', false) === null);
check('signcount both zero ok', xg_p6_sign_count_ok(0, 0));
check('signcount advance ok', xg_p6_sign_count_ok(7, 8));
check('signcount replay rejected', !xg_p6_sign_count_ok(7, 7));
check('signcount backwards rejected', !xg_p6_sign_count_ok(7, 3));

/* Full ES256 assertion round-trip when openssl can sign. */
if (function_exists('openssl_pkey_new') && function_exists('openssl_sign')) {
    $key = openssl_pkey_new(array('private_key_type' => OPENSSL_KEYTYPE_EC,
        'curve_name' => 'prime256v1', 'private_key_bits' => 384));
    if ($key) {
        $details = openssl_pkey_get_details($key);
        $coseKey = array(1 => 2, 3 => -7, -1 => 1,
            -2 => array('__bytes' => $details['ec']['x']),
            -3 => array('__bytes' => $details['ec']['y']));
        $pubPem = xg_p6_cose_ec2_pem($coseKey);
        $signed = $authData . hash('sha256', $cd, true);
        openssl_sign($signed, $sig, $key, OPENSSL_ALGO_SHA256);
        check('es256 verify round-trip',
            openssl_verify($signed, $sig, $pubPem, OPENSSL_ALGO_SHA256) === 1);
        check('es256 tamper rejected',
            openssl_verify($signed . 'x', $sig, $pubPem, OPENSSL_ALGO_SHA256) !== 1);
    }
}

echo $fail === 0 ? "ALL PASS\n" : "$fail FAILURES\n";
exit($fail === 0 ? 0 : 1);
