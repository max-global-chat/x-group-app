<?php
/* Pure-function tests for auth.php — no DB, no network.
   Run: php server/auth_phase2/tests/run.php
   Exit code 0 = all pass. */
error_reporting(E_ALL);
require dirname(__DIR__) . '/auth.php';

$fail = 0;
function check($name, $cond) {
    global $fail;
    if (!$cond) { $fail++; echo "FAIL: $name\n"; }
    else { echo "ok: $name\n"; }
}

/* Password hashing: Argon2id when available, else bcrypt-12. */
$hash = xg_auth2_password_hash('Correct-Horse-9');
check('hash verifies', password_verify('Correct-Horse-9', $hash));
check('hash rejects wrong', !password_verify('nope-nope-9', $hash));
$info = password_get_info($hash);
check('algo is argon2id or bcrypt',
    in_array($info['algoName'], array('argon2id', 'bcrypt'), true));
if (defined('PASSWORD_ARGON2ID')) {
    check('argon2id preferred', $info['algoName'] === 'argon2id');
}
check('weak: short', !xg_auth2_password_ok('Ab1', 'sahil'));
check('weak: one class', !xg_auth2_password_ok('abcdefgh', 'sahil'));
check('weak: common', !xg_auth2_password_ok('password1', 'sahil'));
check('weak: contains username', !xg_auth2_password_ok('sahil-2026x', 'sahil'));
check('strong ok', xg_auth2_password_ok('Correct-Horse-9', 'sahil'));

/* Username rules + suggestions. */
check('username valid', xg_auth2_username_reason('@Sahil_2') === null);
check('username reserved', xg_auth2_username_reason('admin') === 'reserved');
check('username dot edge', xg_auth2_username_reason('.sahil') === 'dot_start');
check('username bad chars', xg_auth2_username_reason('sa hil') === 'bad_chars');
$sugg = xg_auth2_username_suggestions('sahil');
check('suggestions count', count($sugg) === 4);
foreach ($sugg as $s) {
    check("suggestion valid: $s", xg_auth2_username_reason($s) === null);
}

/* Email. */
check('email valid', xg_auth2_email_valid('A.B+x@example.co.in'));
check('email invalid', !xg_auth2_email_valid('a@b'));
check('email invalid spaces', !xg_auth2_email_valid('a b@example.com'));

/* OTP + token hashing. */
check('otp shape', preg_match('/^[0-9]{6}$/', xg_auth2_otp()) === 1);
check('otp hash bound to account',
    xg_auth2_otp_hash('123456', 1, 'verify', 's')
    !== xg_auth2_otp_hash('123456', 2, 'verify', 's'));
check('token hash stable',
    xg_auth2_token_hash('abc') === hash('sha256', 'abc'));

/* Lockout: 5th failure locks 10 minutes. */
list($fails, $until) = xg_auth2_lockout_after_fail(3, 1000);
check('4th fail no lock', $fails === 4 && $until === 0);
list($fails, $until) = xg_auth2_lockout_after_fail(4, 1000);
check('5th fail locks 600s', $fails === 5 && $until === 1600);

/* CSRF double-submit. */
check('csrf match', xg_auth2_csrf_ok('tok', 'tok'));
check('csrf mismatch', !xg_auth2_csrf_ok('tok', 'other'));
check('csrf empty', !xg_auth2_csrf_ok('', ''));

/* Email payload: header injection + dot-stuffing. */
$payload = xg_auth2_email_payload('a@example.com', 'b@example.com',
    "Hi\r\nBcc: evil@example.com", "line1\n.hidden\nend");
check('payload strips header injection',
    strpos($payload, "\r\nBcc:") === false);
check('payload dot-stuffs', strpos($payload, "\r\n..hidden") !== false);
check('payload ends with dot', substr($payload, -5) === "\r\n.\r\n");

/* Google ID-token verification with a locally generated RSA key:
   valid token passes; wrong audience / expired / tampered fail. */
$key = openssl_pkey_new(array('private_key_bits' => 2048,
    'private_key_type' => OPENSSL_KEYTYPE_RSA));
$details = openssl_pkey_get_details($key);
$b64url = function ($bin) {
    return rtrim(strtr(base64_encode($bin), '+/', '-_'), '=');
};
$jwks = array('keys' => array(array(
    'kid' => 'test-kid', 'kty' => 'RSA',
    'n' => $b64url($details['rsa']['n']),
    'e' => $b64url($details['rsa']['e']),
)));
$pem = xg_auth2_jwk_rsa_pem($jwks['keys'][0]['n'], $jwks['keys'][0]['e']);
check('jwk pem parses', $pem !== null
    && openssl_pkey_get_public($pem) !== false);
$makeJwt = function ($claims) use ($key, $b64url) {
    $head = $b64url(json_encode(array('alg' => 'RS256', 'kid' => 'test-kid')));
    $body = $b64url(json_encode($claims));
    openssl_sign($head . '.' . $body, $sig, $key, OPENSSL_ALGO_SHA256);
    return $head . '.' . $body . '.' . $b64url($sig);
};
$now = 1800000000;
$claims = array('iss' => 'https://accounts.google.com',
    'aud' => 'web-client-id', 'sub' => '12345',
    'email' => 'User@Example.com', 'email_verified' => true,
    'name' => 'Test User', 'iat' => $now, 'exp' => $now + 3600);
$jwt = $makeJwt($claims);
$verified = xg_auth2_verify_google_id_token(
    $jwt, $jwks, array('web-client-id'), $now);
check('google jwt valid', $verified !== null
    && $verified['sub'] === '12345'
    && $verified['email'] === 'user@example.com');
check('google jwt wrong aud', xg_auth2_verify_google_id_token(
    $jwt, $jwks, array('other-client'), $now) === null);
$expired = $claims; $expired['exp'] = $now - 10;
check('google jwt expired', xg_auth2_verify_google_id_token(
    $makeJwt($expired), $jwks, array('web-client-id'), $now) === null);
$tampered = $jwt . 'x';
check('google jwt tampered', xg_auth2_verify_google_id_token(
    $tampered, $jwks, array('web-client-id'), $now) === null);
$unverified = $claims; $unverified['email_verified'] = false;
check('google jwt unverified email rejected',
    xg_auth2_verify_google_id_token(
        $makeJwt($unverified), $jwks, array('web-client-id'), $now) === null);
check('google jwt no audiences configured',
    xg_auth2_verify_google_id_token($jwt, $jwks, array(), $now) === null);


/* Google audit gaps: iss / azp / iat / nbf / sub / email. */
$bad = $claims; $bad['iss'] = 'https://evil.example.com';
check('google jwt wrong iss', xg_auth2_verify_google_id_token(
    $makeJwt($bad), $jwks, array('web-client-id'), $now) === null);
$bad = $claims; $bad['azp'] = 'other-client';
check('google jwt wrong azp', xg_auth2_verify_google_id_token(
    $makeJwt($bad), $jwks, array('web-client-id'), $now) === null);
$multi = $claims; $multi['aud'] = array('web-client-id', 'x');
check('google jwt multi-aud without azp rejected',
    xg_auth2_verify_google_id_token(
        $makeJwt($multi), $jwks, array('web-client-id'), $now) === null);
$multi['azp'] = 'web-client-id';
check('google jwt multi-aud with own azp ok',
    xg_auth2_verify_google_id_token(
        $makeJwt($multi), $jwks, array('web-client-id'), $now) !== null);
$bad = $claims; unset($bad['iat']);
check('google jwt missing iat', xg_auth2_verify_google_id_token(
    $makeJwt($bad), $jwks, array('web-client-id'), $now) === null);
$bad = $claims; $bad['iat'] = $now + 3600; $bad['exp'] = $now + 7200;
check('google jwt future iat', xg_auth2_verify_google_id_token(
    $makeJwt($bad), $jwks, array('web-client-id'), $now) === null);
$bad = $claims; $bad['nbf'] = $now + 3600;
check('google jwt future nbf', xg_auth2_verify_google_id_token(
    $makeJwt($bad), $jwks, array('web-client-id'), $now) === null);
$bad = $claims; $bad['exp'] = 'soon';
check('google jwt non-numeric exp', xg_auth2_verify_google_id_token(
    $makeJwt($bad), $jwks, array('web-client-id'), $now) === null);
$bad = $claims; $bad['sub'] = '';
check('google jwt empty sub', xg_auth2_verify_google_id_token(
    $makeJwt($bad), $jwks, array('web-client-id'), $now) === null);
$bad = $claims; $bad['sub'] = 'has space';
check('google jwt sub with space', xg_auth2_verify_google_id_token(
    $makeJwt($bad), $jwks, array('web-client-id'), $now) === null);
$bad = $claims; unset($bad['email']);
check('google jwt missing email rejected',
    xg_auth2_verify_google_id_token(
        $makeJwt($bad), $jwks, array('web-client-id'), $now) === null);
$bad = $claims; $bad['email_verified'] = 1;
check('google jwt email_verified=1 rejected (strict)',
    xg_auth2_verify_google_id_token(
        $makeJwt($bad), $jwks, array('web-client-id'), $now) === null);
$okStr = $claims; $okStr['email_verified'] = 'true';
check('google jwt email_verified="true" ok',
    xg_auth2_verify_google_id_token(
        $makeJwt($okStr), $jwks, array('web-client-id'), $now) !== null);
check('b64url rejects padding/plus',
    xg_auth2_b64url_decode('ab+/') === null
    && xg_auth2_b64url_decode('abc=') === null);
check('jwks shape ok', xg_auth2_jwks_shape_ok($jwks));
check('jwks shape rejects junk',
    !xg_auth2_jwks_shape_ok(array('keys' => array(array('kty' => 'oct')))));

/* needsUsername suggestion derivation (pure part). */
check('base from name', xg_auth2_google_username_base(
    'Sahil Kumar', 'other@example.com') === 'sahil.kumar');
check('base falls back to email', xg_auth2_google_username_base(
    '', 'sahil.kumar+chat@example.com') === 'sahil.kumar');
check('base strips accents', xg_auth2_username_base('José Núñez')
    === 'jose.nunez');
check('base reserved name falls to email',
    xg_auth2_google_username_base('Admin', 'sahil@example.com') === 'sahil');
$cands = xg_auth2_username_candidates('sahil.kumar');
check('candidate[0] is base itself', $cands[0] === 'sahil.kumar');
foreach (array_slice($cands, 0, 10) as $c) {
    check("candidate valid: $c", xg_auth2_username_reason($c) === null);
}
check('candidates unique', count($cands) === count(array_unique($cands)));


/* DB-unique suggestions: taken username + live alias skipped. */
$fakeStmt = function ($rows) {
    return new class($rows) {
        private $rows;
        public function __construct($rows) { $this->rows = $rows; }
        public function execute($args = null) { return true; }
        public function fetchAll() { return $this->rows; }
    };
};
$fakePdo = new class($fakeStmt) {
    private $make;
    public function __construct($make) { $this->make = $make; }
    public function prepare($sql) {
        $make = $this->make;
        if (strpos($sql, 'username_aliases') !== false) {
            return $make(array(array('alias' => 'sahil.kumar_xg')));
        }
        return $make(array(array('username' => 'sahil.kumar')));
    }
};
$pick = xg_auth2_google_username_suggestion(
    $fakePdo, 'Sahil Kumar', 'sahil.kumar@example.com');
check('suggestedUsername skips taken+alias',
    $pick['suggestedUsername'] === 'sahil.kumar.chat');
check('suggestions[0] is suggestedUsername',
    $pick['suggestions'][0] === $pick['suggestedUsername']);
check('suggestions exclude taken',
    !in_array('sahil.kumar', $pick['suggestions'], true)
    && !in_array('sahil.kumar_xg', $pick['suggestions'], true));

/* Phase 5: username change policy + DP validation. */
list($allowed, $retry) = xg_auth2_username_change_allowed(0, $now);
check('username change first time allowed', $allowed && $retry === 0);
list($allowed, $retry) = xg_auth2_username_change_allowed($now - 86400, $now);
check('username change cooldown blocks', !$allowed && $retry > 0);
list($allowed, $retry) = xg_auth2_username_change_allowed(
    $now - 15 * 86400, $now);
check('username change after 14d allowed', $allowed);
check('photo data url rejects junk',
    !xg_auth2_photo_data_url_ok('data:image/png;base64,AAAA'));
check('photo data url rejects null', !xg_auth2_photo_data_url_ok(null));

/* Fail-closed config + JWKS kid check. */
check('placeholder secret rejected',
    xg_auth2_is_placeholder('REPLACE-WITH-A-LONG-RANDOM-STRING'));
check('placeholder smtp rejected',
    xg_auth2_is_placeholder('no-reply@example.com'));
check('real-looking value accepted',
    !xg_auth2_is_placeholder('a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6'));
check('jwks kid present', xg_auth2_jwks_has_kid($jwks, $jwt));
check('jwks kid absent', !xg_auth2_jwks_has_kid(
    array('keys' => array(array('kid' => 'other'))), $jwt));
check('lockout decay maths still locks at 5',
    xg_auth2_lockout_after_fail(4, 2000) === array(5, 2600));

echo $fail === 0 ? "\nALL PASS\n" : "\n$fail FAILURES\n";
exit($fail === 0 ? 0 : 1);
