<?php
/* X Group — auth phase 2 (STAGED, not deployed by this branch).
 *
 * Deploy: copy auth.php beside api.php/lib.php on the API site,
 * add the config keys from config.php.example (private config.php
 * only — never commit real values), import
 * schema-auth-phase2.sql (or let xg_auth2_ensure_schema() create
 * tables/columns opportunistically), then in api.php before the
 * final 404:
 *   if (is_file(__DIR__ . '/auth.php')) {
 *       require_once __DIR__ . '/auth.php';
 *       if (xg_auth2_handle($method, $parts)) exit;
 *   }
 * And call xg_auth2_cron() from the existing cron route (purges
 * due deletions, drains the email queue).
 *
 * Security rules (mirrors lib.php):
 *  - Prepared statements everywhere; no interpolated SQL.
 *  - Passwords: Argon2id when available, else bcrypt cost 12;
 *    transparent rehash on login. Recovery codes likewise.
 *  - Access/refresh/reset/verify tokens: random_bytes, stored
 *    only as SHA-256 hashes. OTPs: HMAC hashes, 15-min expiry,
 *    max 5 tries, 60 s resend cooldown.
 *  - Refresh tokens ROTATE on every use; replaying an old one
 *    revokes the whole session family (reuse detection).
 *  - Login lockout: 5 failures -> 10 minutes (per account key
 *    and per IP+identifier, keys HMAC-hashed, never raw).
 *  - Anti-enumeration: forgot-password / forgot-username /
 *    resend answer identically whether or not the account
 *    exists; email availability is never confirmed.
 *  - CSRF: bearer-token API calls are not cookie-authenticated,
 *    so they are not CSRF-able; if a request DOES carry cookies
 *    (web), state-changing calls must send X-CSRF-Token matching
 *    the xg_csrf cookie (double-submit, see /auth/v2/csrf).
 *  - E2EE: auth never decrypts anything. The identity bundle is
 *    stored opaque. Email password reset changes ONLY the
 *    password hash and marks the bundle password-stale; opening
 *    the backup still needs the recovery code, a signed-in
 *    device, or the opt-in Google wrap (docs/AUTH.md).
 *  - Secrets (SMTP password, Google audiences, wrap master key)
 *    live only in private config.php. Nothing secret is logged;
 *    OTPs/tokens/passwords are never logged or echoed.
 */

define('XG_AUTH2_ACCESS_TTL', 3600);          // 1 hour
define('XG_AUTH2_REFRESH_TTL', 90 * 86400);   // 90 days, rotating
define('XG_AUTH2_OTP_TTL', 900);              // 15 minutes
define('XG_AUTH2_RESET_TTL', 900);            // 15 minutes
define('XG_AUTH2_RESEND_COOLDOWN', 60);
define('XG_AUTH2_LOCKOUT_FAILS', 5);
define('XG_AUTH2_LOCKOUT_SECONDS', 600);      // 10 minutes
define('XG_AUTH2_DELETE_GRACE', 7 * 86400);
define('XG_AUTH2_BODY_MAX', 3500 * 1024);     // bundle / screenshot
define('XG_AUTH2_USERNAME_ALIAS_DAYS', 30);   // old handle redirects
define('XG_AUTH2_USERNAME_COOLDOWN_DAYS', 14);
define('XG_AUTH2_PHOTO_MAX_PER_HOUR', 5);

/* ---------- pure helpers (unit-tested, no I/O) ---------- */

function xg_auth2_password_hash($password) {
    if (defined('PASSWORD_ARGON2ID')) {
        $h = password_hash($password, PASSWORD_ARGON2ID);
        if (is_string($h) && $h !== '') return $h;
    }
    return password_hash($password, PASSWORD_BCRYPT, array('cost' => 12));
}

function xg_auth2_password_needs_rehash($hash) {
    if (!is_string($hash) || $hash === '') return false;
    if (defined('PASSWORD_ARGON2ID')) {
        return password_needs_rehash($hash, PASSWORD_ARGON2ID);
    }
    return password_needs_rehash($hash, PASSWORD_BCRYPT, array('cost' => 12));
}

/* Server-side strength floor (client meter is advisory):
   8+ chars, at least 2 character classes, not a common password,
   not containing the username. */
function xg_auth2_password_ok($password, $username = '') {
    if (!is_string($password) || strlen($password) < 8 || strlen($password) > 256) return false;
    $classes = 0;
    if (preg_match('/[a-z]/', $password)) $classes++;
    if (preg_match('/[A-Z]/', $password)) $classes++;
    if (preg_match('/[0-9]/', $password)) $classes++;
    if (preg_match('/[^A-Za-z0-9]/', $password)) $classes++;
    if ($classes < 2) return false;
    $common = array('password', 'password1', '12345678', 'qwerty123',
        'letmein1', 'xgroup123', 'iloveyou', 'admin123');
    if (in_array(strtolower($password), $common, true)) return false;
    if ($username !== '' && stripos($password, $username) !== false) return false;
    return true;
}

function xg_auth2_normalize_username($raw) {
    if (!is_string($raw)) return '';
    return strtolower(trim(ltrim(trim($raw), '@')));
}

/* Returns null when valid, else a reason code. Mirrors the
   native Usernames.validate + reserved list. */
function xg_auth2_username_reason($raw) {
    $u = xg_auth2_normalize_username($raw);
    if ($u === '') return 'empty';
    if (strlen($u) < 3) return 'too_short';
    if (strlen($u) > 20) return 'too_long';
    if (!preg_match('/^[a-z0-9._]+$/', $u)) return 'bad_chars';
    if ($u[0] === '.') return 'dot_start';
    if (substr($u, -1) === '.') return 'dot_end';
    if (strpos($u, '..') !== false) return 'dot_double';
    static $reserved = null;
    if ($reserved === null) {
        $reserved = array_flip(array(
            'admin', 'xgroup', 'support', 'official', 'system', 'root',
            'help', 'staff', 'team', 'security', 'mod', 'moderator',
            'everyone', 'all', 'here', 'channel', 'owner', 'founder',
            'abuse', 'spam', 'billing', 'legal', 'privacy', 'terms',
            'about', 'login', 'signup', 'register', 'settings',
            'profile', 'home', 'chat', 'message', 'messages', 'user',
            'users', 'guest', 'anonymous', 'unknown', 'someone',
            'deleted', 'api', 'www', 'mail', 'email', 'contact',
            'info', 'news', 'app', 'whatsapp', 'telegram', 'instagram',
            'meta', 'google', 'apple',
        ));
    }
    if (isset($reserved[$u])) return 'reserved';
    return null;
}

function xg_auth2_username_suggestions($raw, $count = 4) {
    $base = preg_replace('/[^a-z0-9._]/', '', xg_auth2_normalize_username($raw));
    $base = trim(str_replace('..', '.', $base), '.');
    if (strlen($base) < 3) $base = str_pad($base . 'xg', 3, 'x');
    if (strlen($base) > 14) $base = substr($base, 0, 14);
    $candidates = array($base . '_xg', $base . '.chat', 'its.' . $base,
        $base . '1', $base . '.in', 'real.' . $base, $base . '_official_xg',
        $base . '.groups');
    $out = array();
    foreach ($candidates as $c) {
        $u = substr($c, 0, 20);
        if (xg_auth2_username_reason($u) === null && !in_array($u, $out, true)) {
            $out[] = $u;
        }
        if (count($out) >= $count) break;
    }
    return $out;
}

/* Best-effort ASCII username base from a display name or an
   email local-part: "Sahil Kumar" -> "sahil.kumar",
   "sahil.kumar+chat@…" -> "sahil.kumar", "José" -> "jose".
   Non-Latin scripts that do not transliterate yield '' so the
   caller can fall back (Google: name first, then email). */
function xg_auth2_username_base($raw) {
    if (!is_string($raw)) return '';
    $s = trim($raw);
    if (strpos($s, '@') !== false) $s = strstr($s, '@', true);
    $s = preg_replace('/\+.*$/', '', $s); // drop email +tag
    if (class_exists('Normalizer')) {
        $n = Normalizer::normalize($s, Normalizer::FORM_D);
        if (is_string($n)) $s = preg_replace('/\p{Mn}+/u', '', $n);
    } elseif (function_exists('iconv')) {
        $t = @iconv('UTF-8', 'ASCII//TRANSLIT//IGNORE', $s);
        if (is_string($t)) $s = $t;
    }
    $s = strtolower($s);
    $s = preg_replace('/[^a-z0-9]+/', '.', $s);
    $s = preg_replace('/\.+/', '.', $s);
    $s = trim($s, '.');
    if (strlen($s) > 20) $s = rtrim(substr($s, 0, 20), '.');
    return $s;
}

/* Ordered, valid username candidates for a base: the base
   itself first (when valid), then friendly variants, then
   numeric suffixes. Pure; DB filtering is separate below. */
function xg_auth2_username_candidates($base, $limit = 60) {
    $base = xg_auth2_username_base($base);
    if ($base === '') $base = 'xgroup.user';
    $short = rtrim(substr($base, 0, 14), '.');
    if (strlen($short) < 3) $short = str_pad($short . 'xg', 3, 'x');
    $raw = array($base, $short . '_xg', $short . '.chat',
        'its.' . $short, $short . '1', $short . '.in',
        'real.' . $short, $short . '_official_xg', $short . '.groups');
    for ($i = 2; count($raw) < $limit + 20 && $i < 1000; $i++) {
        $raw[] = $short . $i;
        $raw[] = $short . '.' . $i;
    }
    $out = array();
    foreach ($raw as $c) {
        $u = rtrim(substr($c, 0, 20), '.');
        if (xg_auth2_username_reason($u) === null
            && !in_array($u, $out, true)) {
            $out[] = $u;
        }
        if (count($out) >= $limit) break;
    }
    return $out;
}

/* Base for a Google account: display name first (what the
   person calls themselves), then the email local-part. */
function xg_auth2_google_username_base($name, $email) {
    $fromName = xg_auth2_username_base(is_string($name) ? $name : '');
    if (strlen($fromName) >= 3
        && xg_auth2_username_reason($fromName) === null) {
        return $fromName;
    }
    $fromEmail = xg_auth2_username_base(is_string($email) ? $email : '');
    if ($fromEmail !== '') return $fromEmail;
    return $fromName !== '' ? $fromName : 'xgroup.user';
}

/* Suggestions guaranteed free at answer time: checked against
   accounts.username AND live username_aliases (30-day reserved
   old handles), in batches. A race can still take one before
   the user submits — the create path re-checks and answers
   409 with fresh suggestions. Falls back to the pure variants
   if the DB query fails (never blocks sign-in on suggestions). */
function xg_auth2_unique_username_suggestions($pdo, $base, $count = 4) {
    $count = max(1, min(10, (int)$count));
    try {
        $candidates = xg_auth2_username_candidates($base, 120);
        $taken = array();
        $checked = array();
        foreach (array_chunk($candidates, 40) as $chunk) {
            $checked = array_merge($checked, $chunk);
            $marks = implode(',', array_fill(0, count($chunk), '?'));
            $st = $pdo->prepare('SELECT username FROM accounts
                WHERE username IN (' . $marks . ')');
            $st->execute($chunk);
            foreach ($st->fetchAll() as $r) $taken[$r['username']] = true;
            $st = $pdo->prepare('SELECT alias FROM username_aliases
                WHERE alias IN (' . $marks . ') AND expires_at > NOW()');
            $st->execute($chunk);
            foreach ($st->fetchAll() as $r) $taken[$r['alias']] = true;
            /* Only checked candidates may be returned. */
            $free = array();
            foreach ($checked as $c) {
                if (!isset($taken[$c])) $free[] = $c;
                if (count($free) >= $count) return $free;
            }
        }
        $free = array();
        foreach ($candidates as $c) {
            if (!isset($taken[$c])) $free[] = $c;
            if (count($free) >= $count) break;
        }
        if (count($free) > 0) return $free;
    } catch (Throwable $e) {
        error_log('x-group auth2 suggestions: ' . $e->getMessage());
    }
    return xg_auth2_username_suggestions($base, $count);
}

/* Google needsUsername payload helper: suggestedUsername is
   suggestions[0] (first DB-free candidate), so existing clients
   rendering suggestion chips and new clients pre-filling the
   field agree. */
function xg_auth2_google_username_suggestion($pdo, $name, $email) {
    $base = xg_auth2_google_username_base($name, $email);
    $suggestions = xg_auth2_unique_username_suggestions($pdo, $base, 5);
    return array(
        'suggestedUsername' => isset($suggestions[0]) ? $suggestions[0] : '',
        'suggestions' => $suggestions,
    );
}

function xg_auth2_normalize_email($raw) {
    return is_string($raw) ? strtolower(trim($raw)) : '';
}

function xg_auth2_email_valid($raw) {
    $e = xg_auth2_normalize_email($raw);
    if (strlen($e) < 5 || strlen($e) > 254) return false;
    if (filter_var($e, FILTER_VALIDATE_EMAIL) === false) return false;
    $domain = substr(strrchr($e, '@'), 1);
    return strpos($domain, '.') !== false;
}

function xg_auth2_random_token() {
    return bin2hex(random_bytes(32));
}

function xg_auth2_token_hash($token) {
    return hash('sha256', (string)$token);
}

function xg_auth2_otp() {
    return str_pad((string)random_int(0, 999999), 6, '0', STR_PAD_LEFT);
}

function xg_auth2_otp_hash($otp, $accountId, $purpose, $secret) {
    return hash_hmac('sha256', $purpose . ':' . (int)$accountId . ':' . $otp,
        (string)$secret);
}

/* Lockout maths: returns [fails, lockedUntilEpoch]. */
function xg_auth2_lockout_after_fail($fails, $now) {
    $fails = (int)$fails + 1;
    $lockedUntil = $fails >= XG_AUTH2_LOCKOUT_FAILS
        ? $now + XG_AUTH2_LOCKOUT_SECONDS : 0;
    return array($fails, $lockedUntil);
}

function xg_auth2_csrf_token($secret) {
    return hash_hmac('sha256', 'xg-csrf:' . bin2hex(random_bytes(16)),
        (string)$secret);
}

function xg_auth2_csrf_ok($cookieToken, $headerToken) {
    return is_string($cookieToken) && is_string($headerToken)
        && $cookieToken !== '' && hash_equals($cookieToken, $headerToken);
}

function xg_auth2_b64url_decode($s) {
    /* Strict JWT alphabet: no padding, no standard-base64
       '+'/'/', no whitespace — anything else is not a JWT part. */
    if (!is_string($s) || $s === ''
        || !preg_match('/^[A-Za-z0-9_-]+$/', $s)
        || strlen($s) % 4 === 1) return null;
    $s = strtr($s, '-_', '+/');
    $pad = strlen($s) % 4;
    if ($pad) $s .= str_repeat('=', 4 - $pad);
    $out = base64_decode($s, true);
    return $out === false ? null : $out;
}

/* JWK (RSA n/e) -> PEM SubjectPublicKeyInfo, for openssl_verify.
   Minimal DER encoder; unit-tested against a generated key. */
function xg_auth2_der_len($len) {
    if ($len < 128) return chr($len);
    $bytes = '';
    while ($len > 0) { $bytes = chr($len & 0xff) . $bytes; $len >>= 8; }
    return chr(0x80 | strlen($bytes)) . $bytes;
}
function xg_auth2_der_tlv($tag, $content) {
    return chr($tag) . xg_auth2_der_len(strlen($content)) . $content;
}
function xg_auth2_der_int($bytes) {
    $bytes = ltrim($bytes, "\x00");
    if ($bytes === '') $bytes = "\x00";
    if (ord($bytes[0]) & 0x80) $bytes = "\x00" . $bytes;
    return xg_auth2_der_tlv(0x02, $bytes);
}
function xg_auth2_jwk_rsa_pem($nB64, $eB64) {
    $n = xg_auth2_b64url_decode($nB64);
    $e = xg_auth2_b64url_decode($eB64);
    if ($n === null || $e === null) return null;
    /* Refuse toy/oversized keys even from a poisoned JWKS:
       modulus 2048-4096 bits, exponent odd, >= 3, <= 32 bits. */
    $nTrim = ltrim($n, "\x00");
    $eTrim = ltrim($e, "\x00");
    if (strlen($nTrim) < 256 || strlen($nTrim) > 512
        || $eTrim === '' || strlen($eTrim) > 4
        || (ord($eTrim[strlen($eTrim) - 1]) & 1) === 0
        || (strlen($eTrim) === 1 && ord($eTrim[0]) < 3)) return null;
    $n = $nTrim; $e = $eTrim;
    $rsaPublicKey = xg_auth2_der_tlv(0x30,
        xg_auth2_der_int($n) . xg_auth2_der_int($e));
    /* rsaEncryption OID 1.2.840.113549.1.1.1 + NULL */
    $algId = xg_auth2_der_tlv(0x30,
        xg_auth2_der_tlv(0x06, "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01")
        . xg_auth2_der_tlv(0x05, ''));
    $spki = xg_auth2_der_tlv(0x30, $algId
        . xg_auth2_der_tlv(0x03, "\x00" . $rsaPublicKey));
    return "-----BEGIN PUBLIC KEY-----\n"
        . chunk_split(base64_encode($spki), 64, "\n")
        . "-----END PUBLIC KEY-----\n";
}

/* Verify a Google ID token against a JWKS array (fetched by the
   caller). Complete OIDC check for our use:
     header: alg=RS256 exactly, typ=JWT when present, non-empty kid
     key:    kty=RSA, use=sig / alg=RS256 when present, 2048+ bit
     sig:    RSASSA-PKCS1-v1_5 SHA-256 over header.payload
     iss:    accounts.google.com (either spelling, nothing else)
     aud:    must be one of OUR client IDs (config allow-list);
             array aud requires azp, and azp when present must
             also be one of ours
     time:   exp required and not past (60 s clock skew), iat
             required and not in the future (5 min skew),
             nbf honoured, exp-iat capped at 24 h
     sub:    non-empty, printable, <= 255 chars (the stable
             account key — never the email)
     email:  REQUIRED, well-formed, and email_verified strictly
             true / "true" — an unverified or missing email must
             never create or link an account.
   Returns claims (email normalised, _email_verified=true) or
   null. Pure: unit-tested. Any failure is the same null, so the
   route answers one generic google_invalid (no oracle). */
function xg_auth2_verify_google_id_token($jwt, $jwks, $audiences, $now = null) {
    if (!is_string($jwt) || $jwt === '' || strlen($jwt) > 8192
        || !is_array($jwks) || !is_array($audiences)
        || count($audiences) === 0) return null;
    $parts = explode('.', $jwt);
    if (count($parts) !== 3) return null;
    $headerJson = xg_auth2_b64url_decode($parts[0]);
    $claimsJson = xg_auth2_b64url_decode($parts[1]);
    $sig = xg_auth2_b64url_decode($parts[2]);
    if ($headerJson === null || $claimsJson === null || $sig === null
        || $sig === '') return null;
    $header = json_decode($headerJson, true);
    $claims = json_decode($claimsJson, true);
    if (!is_array($header) || !is_array($claims)) return null;
    if (($header['alg'] ?? '') !== 'RS256') return null;
    if (isset($header['typ'])
        && (!is_string($header['typ'])
            || strcasecmp($header['typ'], 'JWT') !== 0)) return null;
    $kid = $header['kid'] ?? '';
    if (!is_string($kid) || $kid === '' || strlen($kid) > 128) return null;
    $jwk = null;
    foreach (($jwks['keys'] ?? array()) as $k) {
        if (!is_array($k)) continue;
        if (!isset($k['kid']) || !is_string($k['kid'])
            || !hash_equals($k['kid'], $kid)) continue;
        if (($k['kty'] ?? '') !== 'RSA') continue;
        if (isset($k['use']) && $k['use'] !== 'sig') continue;
        if (isset($k['alg']) && $k['alg'] !== 'RS256') continue;
        $jwk = $k; break;
    }
    if ($jwk === null) return null;
    $pem = xg_auth2_jwk_rsa_pem($jwk['n'] ?? '', $jwk['e'] ?? '');
    if ($pem === null) return null;
    $ok = openssl_verify($parts[0] . '.' . $parts[1], $sig, $pem,
        OPENSSL_ALGO_SHA256);
    if ($ok !== 1) return null;
    $iss = $claims['iss'] ?? '';
    if ($iss !== 'https://accounts.google.com'
        && $iss !== 'accounts.google.com') return null;
    $aud = $claims['aud'] ?? null;
    if (is_array($aud)) {
        /* Multi-audience: OIDC requires azp, and one aud + the
           azp must both be ours. */
        $audOk = false;
        foreach ($aud as $a) {
            if (is_string($a) && in_array($a, $audiences, true)) $audOk = true;
        }
        if (!$audOk || !isset($claims['azp'])) return null;
    } elseif (!is_string($aud) || !in_array($aud, $audiences, true)) {
        return null;
    }
    if (isset($claims['azp'])
        && (!is_string($claims['azp'])
            || !in_array($claims['azp'], $audiences, true))) return null;
    $now = $now === null ? time() : (int)$now;
    $num = function ($v) {
        return (is_int($v) || (is_float($v) && floor($v) === $v))
            ? (int)$v : null;
    };
    $exp = isset($claims['exp']) ? $num($claims['exp']) : null;
    $iat = isset($claims['iat']) ? $num($claims['iat']) : null;
    if ($exp === null || $iat === null) return null;
    if ($exp <= $now - 60) return null;          // expired (60 s skew)
    if ($iat > $now + 300) return null;          // issued in future
    if ($exp <= $iat || $exp - $iat > 86400) return null;
    if (isset($claims['nbf'])) {
        $nbf = $num($claims['nbf']);
        if ($nbf === null || $nbf > $now + 300) return null;
    }
    $sub = $claims['sub'] ?? null;
    if (!is_string($sub) || $sub === '' || strlen($sub) > 255
        || preg_match('/[\s\x00-\x1f\x7f]/', $sub)) return null;
    $emailVerified = ($claims['email_verified'] ?? false) === true
        || ($claims['email_verified'] ?? '') === 'true';
    if (!$emailVerified) return null;
    if (!isset($claims['email']) || !is_string($claims['email'])
        || !xg_auth2_email_valid($claims['email'])) return null;
    $claims['email'] = xg_auth2_normalize_email($claims['email']);
    /* Display-only claims: keep strings, bounded; drop the rest. */
    foreach (array('name', 'given_name', 'family_name', 'picture') as $k) {
        if (isset($claims[$k]) && !is_string($claims[$k])) unset($claims[$k]);
    }
    if (isset($claims['name'])) {
        $claims['name'] = substr(trim(preg_replace(
            '/[\x00-\x1f\x7f]+/u', ' ', $claims['name'])), 0, 100);
    }
    $claims['_email_verified'] = true;
    return $claims;
}

/* Username-change policy (phase 5, pure): alias 30 d, cooldown
   14 d. Returns [allowed, retryAfterSec]. */
function xg_auth2_username_change_allowed($lastChangedEpoch, $now) {
    if (!$lastChangedEpoch) return array(true, 0);
    $next = (int)$lastChangedEpoch
        + XG_AUTH2_USERNAME_COOLDOWN_DAYS * 86400;
    return $now >= $next ? array(true, 0) : array(false, $next - $now);
}

/* DP validation (phase 5, pure): WebP/JPEG data URL, square-ish
   512-1024 when dimensions are readable, capped size. */
function xg_auth2_photo_data_url_ok($dataUrl) {
    if (!is_string($dataUrl) || strlen($dataUrl) > 400000) return false;
    if (!preg_match('#^data:image/(webp|jpeg);base64,([A-Za-z0-9+/=]+)$#',
        $dataUrl, $m)) return false;
    $bin = base64_decode($m[2], true);
    if ($bin === false || strlen($bin) > 300 * 1024) return false;
    $info = @getimagesizefromstring($bin);
    if ($info === false) return false;
    if (!in_array($info['mime'], array('image/webp', 'image/jpeg'), true)) {
        return false;
    }
    return $info[0] === $info[1] && $info[0] >= 128 && $info[0] <= 1024;
}

/* SMTP DATA payload builder (pure; dot-stuffing + headers). */
function xg_auth2_email_payload($from, $to, $subject, $body) {
    $clean = function ($v) {
        return trim(str_replace(array("\r", "\n"), ' ', (string)$v));
    };
    $headers = array(
        'From: ' . $clean($from),
        'To: ' . $clean($to),
        'Subject: ' . $clean($subject),
        'MIME-Version: 1.0',
        'Content-Type: text/plain; charset=utf-8',
        'Date: ' . gmdate('D, d M Y H:i:s') . ' +0000',
    );
    $text = str_replace("\r\n", "\n", (string)$body);
    $text = preg_replace('/^\./m', '..', $text);
    return implode("\r\n", $headers) . "\r\n\r\n"
        . str_replace("\n", "\r\n", $text) . "\r\n.\r\n";
}

/* ---------- config / schema ---------- */

function xg_auth2_config() {
    $cfg = function_exists('xg_config_try') ? xg_config_try() : null;
    return is_array($cfg) ? $cfg : array();
}

/* Placeholder config values must fail closed, never operate:
   a copied example config is not a configured server. */
function xg_auth2_is_placeholder($v) {
    if (!is_string($v) || trim($v) === '') return true;
    $lower = strtolower(trim($v));
    foreach (array('replace', 'placeholder', 'example.com',
                   'change-me', 'changeme', 'your-', 'todo',
                   'x-group-auth2-unconfigured') as $needle) {
        if (strpos($lower, $needle) !== false) return true;
    }
    return false;
}

/* HMAC secret or null. Callers must fail closed on null —
   there is no fallback secret (a known fallback would make
   OTP/lockout/CSRF hashes forgeable). */
function xg_auth2_secret() {
    $cfg = xg_auth2_config();
    foreach (array('auth_hmac_secret', 'rate_hmac_secret', 'cron_secret') as $k) {
        if (!empty($cfg[$k]) && is_string($cfg[$k])
            && strlen($cfg[$k]) >= 32
            && !xg_auth2_is_placeholder($cfg[$k])) {
            return $cfg[$k];
        }
    }
    return null;
}

function xg_auth2_smtp_configured() {
    $cfg = xg_auth2_config();
    return !xg_auth2_is_placeholder($cfg['smtp_host'] ?? null)
        && !xg_auth2_is_placeholder($cfg['smtp_user'] ?? null)
        && !xg_auth2_is_placeholder($cfg['smtp_pass'] ?? null);
}

function xg_auth2_google_audiences() {
    $cfg = xg_auth2_config();
    $out = array();
    foreach (array('google_web_client_id', 'google_android_client_id',
                   'google_ios_client_id') as $k) {
        if (!empty($cfg[$k]) && is_string($cfg[$k])
            && !xg_auth2_is_placeholder($cfg[$k])) {
            $id = trim($cfg[$k]);
            /* A typo'd audience silently rejects every login (or,
               worse, a pasted secret widens trust): accept only
               real Google OAuth client-ID shape. See
               docs/GOOGLE-LOGIN.md. */
            if (preg_match('/^[A-Za-z0-9._-]+\.apps\.googleusercontent\.com$/',
                    $id) && !in_array($id, $out, true)) {
                $out[] = $id;
            }
        }
    }
    return $out;
}

/* Idempotent schema: new tables + accounts columns. Safe to run
   on every request (cached); failures degrade to a clean 500 on
   auth routes only, never breaking chat transport. */
function xg_auth2_ensure_schema($pdo) {
    static $ready = null;
    if ($ready !== null) return $ready;
    try {
        $pdo->exec("CREATE TABLE IF NOT EXISTS account_bundles (
            account_id INT UNSIGNED NOT NULL,
            bundle MEDIUMTEXT NOT NULL,
            has_recovery_wrap TINYINT(1) NULL,
            updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
                ON UPDATE CURRENT_TIMESTAMP,
            PRIMARY KEY (account_id)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $pdo->exec("CREATE TABLE IF NOT EXISTS username_aliases (
            alias VARCHAR(32) NOT NULL,
            account_id INT UNSIGNED NOT NULL,
            expires_at DATETIME NOT NULL,
            created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            PRIMARY KEY (alias),
            KEY idx_account (account_id),
            CONSTRAINT fk_username_aliases_account FOREIGN KEY (account_id)
                REFERENCES accounts (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $pdo->exec("CREATE TABLE IF NOT EXISTS auth_sessions (
            id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
            account_id INT UNSIGNED NOT NULL,
            family_id CHAR(32) NOT NULL,
            refresh_hash CHAR(64) NOT NULL,
            access_hash CHAR(64) NULL,
            device_id VARCHAR(128) NULL,
            device_label VARCHAR(80) NOT NULL DEFAULT 'Device',
            platform VARCHAR(24) NOT NULL DEFAULT '',
            ip_hash CHAR(64) NULL,
            created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            last_seen_at DATETIME NULL,
            expires_at DATETIME NOT NULL,
            revoked_at DATETIME NULL,
            PRIMARY KEY (id),
            UNIQUE KEY uq_refresh_hash (refresh_hash),
            KEY idx_account (account_id),
            KEY idx_family (family_id),
            CONSTRAINT fk_auth_sessions_account FOREIGN KEY (account_id)
                REFERENCES accounts (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $pdo->exec("CREATE TABLE IF NOT EXISTS auth_refresh_reuse (
            refresh_hash CHAR(64) NOT NULL,
            family_id CHAR(32) NOT NULL,
            expires_at DATETIME NOT NULL,
            PRIMARY KEY (refresh_hash),
            KEY idx_family (family_id)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $pdo->exec("CREATE TABLE IF NOT EXISTS auth_email_tokens (
            id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
            account_id INT UNSIGNED NOT NULL,
            purpose VARCHAR(24) NOT NULL,
            email VARCHAR(254) NOT NULL,
            token_hash CHAR(64) NULL,
            otp_hash CHAR(64) NULL,
            attempts INT UNSIGNED NOT NULL DEFAULT 0,
            created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            expires_at DATETIME NOT NULL,
            used_at DATETIME NULL,
            PRIMARY KEY (id),
            KEY idx_account_purpose (account_id, purpose),
            KEY idx_token_hash (token_hash),
            CONSTRAINT fk_auth_email_tokens_account FOREIGN KEY (account_id)
                REFERENCES accounts (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $pdo->exec("CREATE TABLE IF NOT EXISTS auth_login_attempts (
            k CHAR(64) NOT NULL,
            fails INT UNSIGNED NOT NULL DEFAULT 0,
            locked_until INT UNSIGNED NOT NULL DEFAULT 0,
            updated_at INT UNSIGNED NOT NULL DEFAULT 0,
            PRIMARY KEY (k)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $pdo->exec("CREATE TABLE IF NOT EXISTS email_outbox (
            id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
            to_email VARCHAR(254) NOT NULL,
            subject VARCHAR(200) NOT NULL,
            body TEXT NOT NULL,
            kind VARCHAR(32) NOT NULL DEFAULT 'auth',
            status VARCHAR(16) NOT NULL DEFAULT 'queued',
            attempts INT UNSIGNED NOT NULL DEFAULT 0,
            last_error VARCHAR(200) NULL,
            created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            sent_at DATETIME NULL,
            PRIMARY KEY (id),
            KEY idx_status (status, id)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $pdo->exec("CREATE TABLE IF NOT EXISTS support_tickets (
            id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
            ticket_id VARCHAR(16) NOT NULL,
            account_id INT UNSIGNED NULL,
            title VARCHAR(120) NOT NULL,
            description TEXT NOT NULL,
            contact_email VARCHAR(254) NULL,
            app_version VARCHAR(32) NULL,
            platform VARCHAR(24) NULL,
            screenshot MEDIUMBLOB NULL,
            screenshot_mime VARCHAR(32) NULL,
            status VARCHAR(16) NOT NULL DEFAULT 'open',
            created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            PRIMARY KEY (id),
            UNIQUE KEY uq_ticket_id (ticket_id)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        /* accounts columns (checked, then added — MySQL 8 has no
           ADD COLUMN IF NOT EXISTS). */
        $cols = array(
            'email' => 'VARCHAR(254) NULL',
            'email_verified_at' => 'DATETIME NULL',
            'pending_email' => 'VARCHAR(254) NULL',
            'google_sub' => 'VARCHAR(64) NULL',
            'status' => "VARCHAR(16) NOT NULL DEFAULT 'active'",
            'deactivated_at' => 'DATETIME NULL',
            'delete_after' => 'DATETIME NULL',
            'bundle_password_stale' => 'TINYINT(1) NOT NULL DEFAULT 0',
            'google_wrap_enabled' => 'TINYINT(1) NOT NULL DEFAULT 0',
            'google_wrap_pepper_enc' => 'TEXT NULL',
            'username_changed_at' => 'DATETIME NULL',
            'profile_photo' => 'MEDIUMTEXT NULL',
        );
        $st = $pdo->prepare('SELECT COLUMN_NAME FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ?');
        $st->execute(array('accounts'));
        $have = array();
        foreach ($st->fetchAll() as $r) $have[$r['COLUMN_NAME']] = true;
        foreach ($cols as $name => $def) {
            if (!isset($have[$name])) {
                /* $name/$def are fixed literals above, never input. */
                $pdo->exec('ALTER TABLE accounts ADD COLUMN ' . $name . ' ' . $def);
            }
        }
        /* Google-only accounts have no password. */
        $pdo->exec('ALTER TABLE accounts MODIFY password_hash VARCHAR(255) NULL');
        try {
            $pdo->exec('ALTER TABLE accounts ADD UNIQUE KEY uq_accounts_email (email)');
        } catch (Throwable $e) { /* exists already */ }
        try {
            $pdo->exec('ALTER TABLE accounts ADD UNIQUE KEY uq_accounts_google_sub (google_sub)');
        } catch (Throwable $e) { /* exists already */ }
        $ready = true;
    } catch (Throwable $e) {
        error_log('x-group auth2 schema: ' . $e->getMessage());
        $ready = false;
    }
    return $ready;
}

/* ---------- email queue + Hostinger SMTP ---------- */

/* Queue first, send best-effort. SMTP credentials come only from
   private config.php (smtp_host/port/user/pass/from). When SMTP
   is unconfigured the row stays 'queued' for the cron/admin —
   mail is never silently dropped, and bodies (which may contain
   a one-time code/link) are deleted from the queue after send. */
function xg_auth2_queue_email($pdo, $to, $subject, $body, $kind = 'auth',
                              $sendNow = true) {
    $st = $pdo->prepare('INSERT INTO email_outbox (to_email, subject, body, kind)
        VALUES (?, ?, ?, ?)');
    $st->execute(array($to, substr($subject, 0, 200), $body, $kind));
    $id = (int)$pdo->lastInsertId();
    /* Anti-enumeration routes pass $sendNow=false: queue only,
       cron sends — response timing must not reveal existence. */
    if ($sendNow) xg_auth2_send_queued($pdo, $id);
    return $id;
}

function xg_auth2_smtp_send($to, $subject, $body) {
    $cfg = xg_auth2_config();
    $host = $cfg['smtp_host'] ?? '';
    $user = $cfg['smtp_user'] ?? '';
    $pass = $cfg['smtp_pass'] ?? '';
    $from = $cfg['smtp_from'] ?? $user;
    $port = isset($cfg['smtp_port']) ? (int)$cfg['smtp_port'] : 465;
    if (!xg_auth2_smtp_configured()) {
        return array(false, 'smtp_not_configured');
    }
    $scheme = ($port === 465) ? 'ssl' : 'tcp';
    $ctx = stream_context_create(array('ssl' => array(
        'verify_peer' => true, 'verify_peer_name' => true,
    )));
    $fp = @stream_socket_client($scheme . '://' . $host . ':' . $port,
        $errno, $errstr, 10, STREAM_CLIENT_CONNECT, $ctx);
    if ($fp === false) return array(false, 'smtp_connect_failed');
    stream_set_timeout($fp, 10);
    $read = function () use ($fp) {
        $line = '';
        while (($l = fgets($fp, 512)) !== false) {
            $line .= $l;
            if (strlen($l) >= 4 && $l[3] === ' ') break;
        }
        return $line;
    };
    $cmd = function ($c, $expect) use ($fp, $read) {
        fwrite($fp, $c . "\r\n");
        $resp = $read();
        return strpos($resp, (string)$expect) === 0;
    };
    try {
        if (strpos($read(), '220') !== 0) throw new Exception('greeting');
        if (!$cmd('EHLO x-group.is-a.dev', 250)) throw new Exception('ehlo');
        if ($port === 587) {
            if (!$cmd('STARTTLS', 220)) throw new Exception('starttls');
            if (!stream_socket_enable_crypto($fp, true,
                STREAM_CRYPTO_METHOD_TLS_CLIENT)) throw new Exception('tls');
            if (!$cmd('EHLO x-group.is-a.dev', 250)) throw new Exception('ehlo2');
        }
        if (!$cmd('AUTH LOGIN', 334)) throw new Exception('auth');
        if (!$cmd(base64_encode($user), 334)) throw new Exception('auth_user');
        if (!$cmd(base64_encode($pass), 235)) throw new Exception('auth_pass');
        if (!$cmd('MAIL FROM:<' . $from . '>', 250)) throw new Exception('from');
        if (!$cmd('RCPT TO:<' . $to . '>', 250)) throw new Exception('rcpt');
        if (!$cmd('DATA', 354)) throw new Exception('data');
        fwrite($fp, xg_auth2_email_payload($from, $to, $subject, $body));
        if (strpos($read(), '250') !== 0) throw new Exception('send');
        $cmd('QUIT', 221);
        fclose($fp);
        return array(true, '');
    } catch (Throwable $e) {
        @fclose($fp);
        return array(false, 'smtp_' . $e->getMessage());
    }
}

function xg_auth2_send_queued($pdo, $id = null, $limit = 20) {
    try {
        if ($id !== null) {
            $st = $pdo->prepare("SELECT id, to_email, subject, body FROM email_outbox
                WHERE id = ? AND status = 'queued' LIMIT 1");
            $st->execute(array($id));
        } else {
            $st = $pdo->prepare("SELECT id, to_email, subject, body FROM email_outbox
                WHERE status = 'queued' AND attempts < 5 ORDER BY id LIMIT ?");
            $st->bindValue(1, (int)$limit, PDO::PARAM_INT);
            $st->execute();
        }
        $sent = 0;
        foreach ($st->fetchAll() as $row) {
            list($ok, $err) = xg_auth2_smtp_send(
                $row['to_email'], $row['subject'], $row['body']);
            if ($ok) {
                /* Body may hold a one-time code: scrub after send. */
                $up = $pdo->prepare("UPDATE email_outbox SET status = 'sent',
                    body = '', sent_at = NOW(), attempts = attempts + 1
                    WHERE id = ?");
                $up->execute(array($row['id']));
                $sent++;
            } else {
                $up = $pdo->prepare("UPDATE email_outbox
                    SET attempts = attempts + 1, last_error = ?,
                    status = IF(attempts + 1 >= 5, 'failed', 'queued')
                    WHERE id = ?");
                $up->execute(array(substr($err, 0, 200), $row['id']));
                if ($err === 'smtp_not_configured') break;
            }
        }
        return $sent;
    } catch (Throwable $e) {
        return 0;
    }
}

/* ---------- accounts / sessions ---------- */

function xg_auth2_account_by_id($pdo, $id) {
    $st = $pdo->prepare('SELECT * FROM accounts WHERE id = ? LIMIT 1');
    $st->execute(array((int)$id));
    $row = $st->fetch();
    return $row ? $row : null;
}

function xg_auth2_bundle($pdo, $accountId) {
    try {
        $st = $pdo->prepare('SELECT bundle FROM account_bundles
            WHERE account_id = ? LIMIT 1');
        $st->execute(array((int)$accountId));
        $row = $st->fetch();
        return $row ? $row['bundle'] : null;
    } catch (Throwable $e) {
        return null;
    }
}

function xg_auth2_bundle_write($pdo, $accountId, $bundle) {
    if (!is_string($bundle) || $bundle === '' || strlen($bundle) > 1500000) {
        return false;
    }
    $d = json_decode($bundle);
    if (!($d instanceof stdClass)
        || (($d->kind ?? '') !== 'x-group-recovery-encrypted'
            && ($d->kind ?? '') !== 'x-group-identity-encrypted')) {
        return false;
    }
    try {
        $st = $pdo->prepare('INSERT INTO account_bundles (account_id, bundle)
            VALUES (?, ?) ON DUPLICATE KEY UPDATE bundle = VALUES(bundle),
            updated_at = CURRENT_TIMESTAMP');
        $st->execute(array((int)$accountId, $bundle));
        return true;
    } catch (Throwable $e) {
        return false;
    }
}

/* Mint access (account_tokens, 1 h — recognised by the existing
   xg_token_account) + rotating refresh (auth_sessions). */
function xg_auth2_mint_session($pdo, $account, $body, $familyId = null) {
    $access = xg_auth2_random_token();
    $refresh = xg_auth2_random_token();
    $family = $familyId ?: bin2hex(random_bytes(16));
    $deviceId = isset($body['deviceId']) && is_string($body['deviceId'])
        ? substr($body['deviceId'], 0, 128) : null;
    $label = isset($body['deviceLabel']) && is_string($body['deviceLabel'])
        && trim($body['deviceLabel']) !== ''
        ? substr(trim($body['deviceLabel']), 0, 80) : 'Device';
    $platform = isset($body['platform']) && is_string($body['platform'])
        ? substr(preg_replace('/[^a-z]/', '', strtolower($body['platform'])), 0, 24)
        : '';
    $pubkey = isset($body['pubkey']) && is_string($body['pubkey'])
        && preg_match('/^[0-9a-f]{64}$/', $body['pubkey']) ? $body['pubkey'] : null;
    $ipHash = hash_hmac('sha256', 'ip:' . xg_client_ip(),
        (string)xg_auth2_secret());
    $st = $pdo->prepare('INSERT INTO account_tokens
        (account_id, token_hash, device_id, pubkey, expires_at)
        VALUES (?, ?, ?, ?, DATE_ADD(NOW(), INTERVAL ? SECOND))');
    $st->execute(array((int)$account['id'], xg_auth2_token_hash($access),
        $deviceId, $pubkey, XG_AUTH2_ACCESS_TTL));
    $st = $pdo->prepare('INSERT INTO auth_sessions
        (account_id, family_id, refresh_hash, access_hash, device_id,
         device_label, platform, ip_hash, last_seen_at, expires_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, NOW(),
                DATE_ADD(NOW(), INTERVAL ? SECOND))');
    $st->execute(array((int)$account['id'], $family,
        xg_auth2_token_hash($refresh), xg_auth2_token_hash($access),
        $deviceId, $label, $platform, $ipHash, XG_AUTH2_REFRESH_TTL));
    return array('access' => $access, 'refresh' => $refresh,
        'sessionId' => (int)$pdo->lastInsertId(), 'family' => $family);
}

function xg_auth2_session_response($pdo, $account, $session, $extra = array()) {
    $bundle = xg_auth2_bundle($pdo, $account['id']);
    $out = array(
        'ok' => true,
        'username' => $account['username'],
        'token' => $session['access'],
        'refreshToken' => $session['refresh'],
        'accessExpiresInSec' => XG_AUTH2_ACCESS_TTL,
        'email' => $account['email'] ?? null,
        'emailVerified' => !empty($account['email_verified_at']),
        'accountStatus' => $account['status'] ?? 'active',
        'deleteAfter' => $account['delete_after'] ?? null,
        'googleWrapEnabled' => !empty($account['google_wrap_enabled']),
        'bundlePasswordStale' => !empty($account['bundle_password_stale']),
        'hasRecoveryCode' => !empty($account['recovery_code_hash']),
        'hasPassword' => !empty($account['password_hash']),
        'serverTime' => time(),
        'bundle' => $bundle,
    );
    return array_merge($out, $extra);
}

/* Current account from the bearer access token, or null. */
function xg_auth2_current_account($pdo, $body = null) {
    $token = null;
    $auth = $_SERVER['HTTP_AUTHORIZATION'] ?? '';
    if (is_string($auth) && stripos($auth, 'Bearer ') === 0) {
        $token = trim(substr($auth, 7));
    }
    if ($token === null && is_array($body) && isset($body['token'])
        && is_string($body['token'])) {
        $token = $body['token'];
    }
    if ($token === null || !preg_match('/^[0-9a-f]{64}$/', $token)) return null;
    $st = $pdo->prepare('SELECT a.*, t.token_hash AS _access_hash
        FROM account_tokens t JOIN accounts a ON a.id = t.account_id
        WHERE t.token_hash = ? AND t.expires_at > NOW() LIMIT 1');
    $st->execute(array(xg_auth2_token_hash($token)));
    $row = $st->fetch();
    if (!$row) return null;
    /* A deactivated account's tokens are dead. deletion_pending
       keeps a narrow path (cancel/logout handled by routes
       checking status); refresh already refuses both. */
    if (($row['status'] ?? 'active') === 'deactivated') return null;
    return $row;
}

function xg_auth2_require_account($pdo, $body = null) {
    $account = xg_auth2_current_account($pdo, $body);
    if (!$account) {
        xg_error(401, 'session_expired',
            'Your session expired. Please sign in again.');
    }
    return $account;
}

function xg_auth2_revoke_access($pdo, $accessHash) {
    if (!$accessHash) return;
    $st = $pdo->prepare('DELETE FROM account_tokens WHERE token_hash = ?');
    $st->execute(array($accessHash));
}

function xg_auth2_revoke_family($pdo, $familyId) {
    $st = $pdo->prepare('SELECT access_hash FROM auth_sessions
        WHERE family_id = ? AND revoked_at IS NULL');
    $st->execute(array($familyId));
    foreach ($st->fetchAll() as $r) {
        xg_auth2_revoke_access($pdo, $r['access_hash']);
    }
    $st = $pdo->prepare('UPDATE auth_sessions SET revoked_at = NOW()
        WHERE family_id = ? AND revoked_at IS NULL');
    $st->execute(array($familyId));
}

/* Revoke every session + access token for an account,
   including legacy tokens (same account_tokens table),
   optionally sparing the current access hash. */
function xg_auth2_revoke_all($pdo, $accountId, $exceptAccessHash = null) {
    $st = $pdo->prepare('SELECT access_hash FROM auth_sessions
        WHERE account_id = ? AND revoked_at IS NULL');
    $st->execute(array((int)$accountId));
    foreach ($st->fetchAll() as $r) {
        if ($exceptAccessHash !== null
            && hash_equals((string)$r['access_hash'],
                           (string)$exceptAccessHash)) {
            continue;
        }
        xg_auth2_revoke_access($pdo, $r['access_hash']);
    }
    if ($exceptAccessHash !== null) {
        $up = $pdo->prepare('UPDATE auth_sessions SET revoked_at = NOW()
            WHERE account_id = ? AND revoked_at IS NULL
            AND access_hash <> ?');
        $up->execute(array((int)$accountId, $exceptAccessHash));
        $del = $pdo->prepare('DELETE FROM account_tokens
            WHERE account_id = ? AND token_hash <> ?');
        $del->execute(array((int)$accountId, $exceptAccessHash));
    } else {
        $up = $pdo->prepare('UPDATE auth_sessions SET revoked_at = NOW()
            WHERE account_id = ? AND revoked_at IS NULL');
        $up->execute(array((int)$accountId));
        $del = $pdo->prepare('DELETE FROM account_tokens
            WHERE account_id = ?');
        $del->execute(array((int)$accountId));
    }
}

/* ---------- lockout ---------- */

/* Keys: account id (when known — identifier rotation cannot
   dodge it), identifier, and IP+identifier. HMAC-hashed. */
function xg_auth2_lockout_keys($identifier, $accountId = null) {
    $secret = (string)xg_auth2_secret();
    $id = strtolower(trim((string)$identifier));
    $keys = array(
        hash_hmac('sha256', 'login:' . $id, $secret),
        hash_hmac('sha256', 'login:' . $id . ':' . xg_client_ip(), $secret),
    );
    if ($accountId) {
        $keys[] = hash_hmac('sha256', 'login-account:' . (int)$accountId,
            $secret);
    }
    return $keys;
}

/* Seconds remaining, 0 when not locked. */
function xg_auth2_locked_for($pdo, $identifier, $accountId = null) {
    $keys = xg_auth2_lockout_keys($identifier, $accountId);
    $marks = implode(',', array_fill(0, count($keys), '?'));
    $st = $pdo->prepare('SELECT locked_until FROM auth_login_attempts
        WHERE k IN (' . $marks . ')');
    $st->execute($keys);
    $until = 0;
    foreach ($st->fetchAll() as $r) {
        $until = max($until, (int)$r['locked_until']);
    }
    return max(0, $until - time());
}

/* Atomic increment with 1-hour decay: concurrent failures
   cannot lose counts, and old failures stop counting. */
function xg_auth2_record_login_fail($pdo, $identifier, $accountId = null) {
    $now = time();
    $decayBefore = $now - 3600;
    foreach (xg_auth2_lockout_keys($identifier, $accountId) as $k) {
        $st = $pdo->prepare('INSERT INTO auth_login_attempts
            (k, fails, locked_until, updated_at) VALUES (?, 1, 0, ?)
            ON DUPLICATE KEY UPDATE
            locked_until = IF(
                IF(updated_at < ?, 1, fails + 1) >= ?, ?,
                IF(locked_until > ?, locked_until, 0)),
            fails = IF(updated_at < ?, 1, fails + 1),
            updated_at = ?');
        $st->execute(array($k, $now, $decayBefore,
            XG_AUTH2_LOCKOUT_FAILS, $now + XG_AUTH2_LOCKOUT_SECONDS,
            $now, $decayBefore, $now));
    }
}

function xg_auth2_clear_login_fails($pdo, $identifier, $accountId = null) {
    $keys = xg_auth2_lockout_keys($identifier, $accountId);
    $marks = implode(',', array_fill(0, count($keys), '?'));
    $st = $pdo->prepare('DELETE FROM auth_login_attempts
        WHERE k IN (' . $marks . ')');
    $st->execute($keys);
}

/* Clear by account alone (password reset/change): every
   identifier spelling that pointed at this account is moot
   once the credential rotated. */
function xg_auth2_clear_account_lockout($pdo, $account) {
    if (!$account) return;
    xg_auth2_clear_login_fails($pdo, $account['username'] ?? '',
        $account['id'] ?? null);
    if (!empty($account['email'])) {
        xg_auth2_clear_login_fails($pdo, $account['email'],
            $account['id'] ?? null);
    }
}

/* ---------- email tokens (verify / reset / change) ---------- */

/* Creates token+OTP, queues the email. Returns false when the
   60 s resend cooldown applies (caller still answers generically
   for anti-enumeration routes). */
function xg_auth2_email_code_cooldown($pdo, $accountId, $purpose) {
    $st = $pdo->prepare('SELECT created_at FROM auth_email_tokens
        WHERE account_id = ? AND purpose = ? AND used_at IS NULL
        ORDER BY id DESC LIMIT 1');
    $st->execute(array((int)$accountId, $purpose));
    $row = $st->fetch();
    if (!$row) return 0;
    $left = strtotime($row['created_at'])
        + XG_AUTH2_RESEND_COOLDOWN - time();
    return $left > 0 ? $left : 0;
}

function xg_auth2_send_email_code($pdo, $account, $purpose, $toEmail,
                                  $subject, $intro, $queueOnly = false) {
    $st = $pdo->prepare('SELECT created_at FROM auth_email_tokens
        WHERE account_id = ? AND purpose = ? AND used_at IS NULL
        ORDER BY id DESC LIMIT 1');
    $st->execute(array((int)$account['id'], $purpose));
    $row = $st->fetch();
    if ($row && strtotime($row['created_at']) > time() - XG_AUTH2_RESEND_COOLDOWN) {
        return false;
    }
    $st = $pdo->prepare('UPDATE auth_email_tokens SET used_at = NOW()
        WHERE account_id = ? AND purpose = ? AND used_at IS NULL');
    $st->execute(array((int)$account['id'], $purpose));
    $token = xg_auth2_random_token();
    $otp = xg_auth2_otp();
    $ttl = $purpose === 'reset' ? XG_AUTH2_RESET_TTL : XG_AUTH2_OTP_TTL;
    $st = $pdo->prepare('INSERT INTO auth_email_tokens
        (account_id, purpose, email, token_hash, otp_hash, expires_at)
        VALUES (?, ?, ?, ?, ?, DATE_ADD(NOW(), INTERVAL ? SECOND))');
    $st->execute(array((int)$account['id'], $purpose, $toEmail,
        xg_auth2_token_hash($token),
        xg_auth2_otp_hash($otp, $account['id'], $purpose,
            (string)xg_auth2_secret()),
        $ttl));
    $cfg = xg_auth2_config();
    $base = !empty($cfg['app_base_url']) && is_string($cfg['app_base_url'])
        ? rtrim($cfg['app_base_url'], '/') : 'https://x-group.is-a.dev';
    $link = $base . '/auth/' . $purpose . '?token=' . $token;
    $body = $intro . "\n\nYour 6-digit code: " . $otp
        . "\nOr open this link: " . $link
        . "\n\nThe code and link expire in 15 minutes. "
        . "If you did not request this, ignore this email.\n\n— X Group";
    xg_auth2_queue_email($pdo, $toEmail, $subject, $body, $purpose,
        !$queueOnly);
    return true;
}

/* Finds + consumes a token/OTP. Returns account row or null.
   OTP attempts are capped at 5, then the row is burned. */
function xg_auth2_consume_email_code($pdo, $purpose, $token, $email, $otp) {
    $row = null;
    if (is_string($token) && preg_match('/^[0-9a-f]{64}$/', $token)) {
        $st = $pdo->prepare('SELECT * FROM auth_email_tokens
            WHERE purpose = ? AND token_hash = ? AND used_at IS NULL
            AND expires_at > NOW() LIMIT 1');
        $st->execute(array($purpose, xg_auth2_token_hash($token)));
        $row = $st->fetch();
    } elseif (is_string($email) && is_string($otp)
              && preg_match('/^[0-9]{6}$/', trim($otp))) {
        /* change_email: the code must have been sent to the
           exact pending address — an old-address code or a
           verify/reset code never confirms a change. */
        $match = $purpose === 'change_email'
            ? 't.email = ?'
            : '(t.email = ? OR a.email = ? OR a.pending_email = ?)';
        $st = $pdo->prepare('SELECT t.* FROM auth_email_tokens t
            JOIN accounts a ON a.id = t.account_id
            WHERE t.purpose = ? AND t.used_at IS NULL
            AND t.expires_at > NOW()
            AND ' . $match . '
            ORDER BY t.id DESC LIMIT 1');
        $e = xg_auth2_normalize_email($email);
        $st->execute($purpose === 'change_email'
            ? array($purpose, $e)
            : array($purpose, $e, $e, $e));
        $candidate = $st->fetch();
        if ($candidate) {
            /* Atomic attempt claim: parallel guesses share the
               same 5-try budget, none slip past the cap. */
            $up = $pdo->prepare('UPDATE auth_email_tokens
                SET attempts = attempts + 1
                WHERE id = ? AND used_at IS NULL AND attempts < 5');
            $up->execute(array($candidate['id']));
            if ($up->rowCount() !== 1) {
                $burn = $pdo->prepare('UPDATE auth_email_tokens
                    SET used_at = NOW() WHERE id = ?');
                $burn->execute(array($candidate['id']));
            } else {
                $expected = xg_auth2_otp_hash(trim($otp),
                    $candidate['account_id'], $purpose,
                    (string)xg_auth2_secret());
                if (hash_equals((string)$candidate['otp_hash'], $expected)) {
                    $row = $candidate;
                } elseif ((int)$candidate['attempts'] + 1 >= 5) {
                    $burn = $pdo->prepare('UPDATE auth_email_tokens
                        SET used_at = NOW() WHERE id = ?');
                    $burn->execute(array($candidate['id']));
                }
            }
        }
    }
    if (!$row) return null;
    $up = $pdo->prepare('UPDATE auth_email_tokens SET used_at = NOW()
        WHERE id = ? AND used_at IS NULL');
    $up->execute(array($row['id']));
    if ($up->rowCount() !== 1) return null;
    $account = xg_auth2_account_by_id($pdo, $row['account_id']);
    if ($account) $account['_token_email'] = $row['email'];
    return $account;
}

/* Google wrap pepper: AES-256-GCM under the private master key.
   See docs/AUTH.md for the explicit trade-off. */
function xg_auth2_wrap_master_key() {
    $cfg = xg_auth2_config();
    $raw = $cfg['auth_wrap_master_key'] ?? '';
    if (!is_string($raw) || $raw === ''
        || xg_auth2_is_placeholder($raw)) return null;
    $key = base64_decode($raw, true);
    return ($key !== false && strlen($key) === 32) ? $key : null;
}

function xg_auth2_pepper_encrypt($pepper) {
    $key = xg_auth2_wrap_master_key();
    if ($key === null) return null;
    $iv = random_bytes(12);
    $tag = '';
    $ct = openssl_encrypt($pepper, 'aes-256-gcm', $key,
        OPENSSL_RAW_DATA, $iv, $tag);
    if ($ct === false) return null;
    return base64_encode($iv . $tag . $ct);
}

function xg_auth2_pepper_decrypt($enc) {
    $key = xg_auth2_wrap_master_key();
    if ($key === null || !is_string($enc) || $enc === '') return null;
    $raw = base64_decode($enc, true);
    if ($raw === false || strlen($raw) < 29) return null;
    $plain = openssl_decrypt(substr($raw, 28), 'aes-256-gcm', $key,
        OPENSSL_RAW_DATA, substr($raw, 0, 12), substr($raw, 12, 16));
    return $plain === false ? null : $plain;
}

function xg_auth2_google_secret_for($account) {
    if (empty($account['google_wrap_enabled'])
        || empty($account['google_sub'])) return null;
    $pepper = xg_auth2_pepper_decrypt($account['google_wrap_pepper_enc'] ?? null);
    if ($pepper === null) return null;
    return $pepper . '.' . $account['google_sub'];
}

/* ---------- router ---------- */

function xg_auth2_rate($key, $limit, $window) {
    if (!xg_rate_limit('auth2:' . $key . ':' . xg_client_ip(), $limit, $window)) {
        xg_error(429, 'rate_limited',
            'Too many requests. Wait a minute and try again.');
    }
}

/* Per-account rate limit for password-reauth routes, on top
   of the per-IP route limit. */
function xg_auth2_reauth_rate($account, $action, $limit = 10) {
    if (!xg_rate_limit('auth2:reauth:' . $action . ':'
            . (int)$account['id'], $limit, 3600)) {
        xg_error(429, 'rate_limited',
            'Too many attempts. Wait a while and try again.');
    }
}

function xg_auth2_csrf_guard($method) {
    /* Bearer calls carry no cookies and cannot be forged cross-
       site. Cookie-carrying web calls must double-submit. */
    if ($method === 'GET' || $method === 'OPTIONS') return;
    if (empty($_COOKIE['xg_csrf'])) return;
    $header = $_SERVER['HTTP_X_CSRF_TOKEN'] ?? '';
    if (!xg_auth2_csrf_ok($_COOKIE['xg_csrf'], $header)) {
        xg_error(403, 'csrf_failed', 'Please refresh and try again.');
    }
}

/* Sign-in side effects shared by login/google/reset: reactivates
   a deactivated account and cancels a pending deletion (the
   7-day grace promise), clears lockout. Identity/bundle are
   never touched here. */
function xg_auth2_note_signin($pdo, $account) {
    if (($account['status'] ?? 'active') !== 'active'
        || !empty($account['delete_after'])) {
        $st = $pdo->prepare("UPDATE accounts SET status = 'active',
            deactivated_at = NULL, delete_after = NULL WHERE id = ?");
        $st->execute(array((int)$account['id']));
        $account['status'] = 'active';
        $account['delete_after'] = null;
    }
    return $account;
}

function xg_auth2_handle($method, $parts) {
    $seg = function ($i) use ($parts) {
        return isset($parts[$i]) ? $parts[$i] : null;
    };
    $isAuthV2 = $seg(0) === 'auth' && $seg(1) === 'v2';
    $isSupport = $seg(0) === 'support' && $seg(1) === 'bug-report';
    if (!$isAuthV2 && !$isSupport) return false;
    xg_auth2_csrf_guard($method);
    $pdo = xg_db();
    if (!xg_auth2_ensure_schema($pdo)) {
        xg_error(500, 'auth_unavailable',
            'Sign-in is temporarily unavailable. Try again later.');
    }
    $route = $isSupport ? 'bug-report' : (string)$seg(2);
    $sub = $seg(3);
    /* Fail closed on missing/placeholder HMAC secret: OTP,
       lockout and CSRF hashes would otherwise be forgeable.
       Health stays up so deployment can diagnose. */
    if ($route !== 'health' && xg_auth2_secret() === null) {
        xg_error(500, 'auth_unavailable',
            'Sign-in is not configured on the server yet.');
    }

    /* GET /auth/v2/csrf — web double-submit token. */
    if ($method === 'GET' && $route === 'csrf') {
        $token = xg_auth2_csrf_token((string)xg_auth2_secret());
        header('Set-Cookie: xg_csrf=' . $token
            . '; Path=/api; Secure; SameSite=Lax; Max-Age=86400');
        xg_json(array('ok' => true, 'csrfToken' => $token));
    }

    /* GET /auth/v2/health — capability flags, no secrets. */
    if ($method === 'GET' && $route === 'health') {
        $cfg = xg_auth2_config();
        xg_json(array(
            'ok' => true,
            'google' => count(xg_auth2_google_audiences()) > 0,
            'smtp' => xg_auth2_smtp_configured(),
            'secretConfigured' => xg_auth2_secret() !== null,
            'argon2id' => defined('PASSWORD_ARGON2ID'),
            'googleWrap' => xg_auth2_wrap_master_key() !== null,
        ));
    }

    $body = xg_input(XG_AUTH2_BODY_MAX);

    /* POST /auth/v2/availability — realtime username check +
       suggestions. Email: format only (anti-enumeration). */
    if ($method === 'POST' && $route === 'availability') {
        xg_auth2_rate('availability', 60, 60);
        $out = array('ok' => true);
        if (isset($body['username'])) {
            $u = xg_auth2_normalize_username($body['username']);
            $reason = xg_auth2_username_reason($u);
            $available = null;
            if ($reason === null) {
                $st = $pdo->prepare('SELECT 1 FROM accounts
                    WHERE username = ? LIMIT 1');
                $st->execute(array($u));
                $available = !$st->fetch();
                if ($available) {
                    /* Live alias (30 d) reserves the old handle. */
                    $st = $pdo->prepare('SELECT 1 FROM username_aliases
                        WHERE alias = ? AND expires_at > NOW() LIMIT 1');
                    $st->execute(array($u));
                    $available = !$st->fetch();
                }
                if (!$available) $reason = 'taken';
            } else {
                $available = false;
            }
            $out['usernameAvailable'] = $available;
            $out['usernameReason'] = $reason;
            $out['suggestions'] = $available
                ? array() : xg_auth2_unique_username_suggestions($pdo, $u);
        }
        if (isset($body['email'])) {
            $out['emailFormatValid'] = xg_auth2_email_valid($body['email']);
            $out['emailAvailable'] = null; // never confirmed
        }
        xg_json($out);
    }

    /* POST /auth/v2/register — username + email + password.
       Sends verify link + 6-digit code; session starts now,
       emailVerified=false until confirmed. */
    if ($method === 'POST' && $route === 'register') {
        xg_auth2_rate('register', 10, 3600);
        $username = xg_auth2_normalize_username($body['username'] ?? '');
        $email = xg_auth2_normalize_email($body['email'] ?? '');
        $password = $body['password'] ?? '';
        if (xg_auth2_username_reason($username) !== null) {
            xg_json(array('ok' => false, 'error' => 'bad_username',
                'message' => 'Usernames are 3-20 characters: letters, numbers, dots and underscores.',
                'suggestions' => xg_auth2_unique_username_suggestions($pdo, $username)), 400);
        }
        if (!xg_auth2_email_valid($email)) {
            xg_error(400, 'bad_email', 'That email address does not look right.');
        }
        if (!xg_auth2_password_ok($password, $username)) {
            xg_error(400, 'weak_password',
                'That password is too weak. Use 8+ characters with a mix of letters and numbers.');
        }
        $st = $pdo->prepare('SELECT 1 FROM accounts WHERE username = ? LIMIT 1');
        $st->execute(array($username));
        if ($st->fetch()) {
            xg_json(array('ok' => false, 'error' => 'username_taken',
                'message' => 'That username is taken. Try one of the suggestions.',
                'suggestions' => xg_auth2_unique_username_suggestions($pdo, $username)), 409);
        }
        $st = $pdo->prepare('SELECT 1 FROM accounts WHERE email = ? LIMIT 1');
        $st->execute(array($email));
        if ($st->fetch()) {
            xg_error(409, 'email_taken',
                'An account already uses that email. Try signing in instead.');
        }
        /* A live 30-day alias reserves the old handle. */
        $st = $pdo->prepare('SELECT 1 FROM username_aliases
            WHERE alias = ? AND expires_at > NOW() LIMIT 1');
        $st->execute(array($username));
        if ($st->fetch()) {
            xg_json(array('ok' => false, 'error' => 'username_taken',
                'message' => 'That username is taken. Try one of the suggestions.',
                'suggestions' => xg_auth2_unique_username_suggestions($pdo, $username)), 409);
        }
        $recoveryHash = null;
        if (!empty($body['recoveryCode']) && is_string($body['recoveryCode'])) {
            $norm = strtoupper(preg_replace('/[^A-Za-z0-9]/', '',
                $body['recoveryCode']));
            if (preg_match('/^[0-9A-HJKMNP-TV-Z]{24}$/', $norm)) {
                $recoveryHash = xg_auth2_password_hash($norm);
            }
        }
        try {
            $st = $pdo->prepare('INSERT INTO accounts
                (username, email, password_hash, recovery_code_hash)
                VALUES (?, ?, ?, ?)');
            $st->execute(array($username, $email,
                xg_auth2_password_hash($password), $recoveryHash));
        } catch (PDOException $e) {
            if ((string)$e->getCode() === '23000') {
                xg_error(409, 'username_taken', 'That username is taken.');
            }
            throw $e;
        }
        $account = xg_auth2_account_by_id($pdo, $pdo->lastInsertId());
        if (!empty($body['bundle'])) {
            xg_auth2_bundle_write($pdo, $account['id'], $body['bundle']);
        }
        $queued = xg_auth2_send_email_code($pdo, $account, 'verify', $email,
            'Verify your X Group email',
            'Welcome to X Group, @' . $username . '. Verify your email:');
        $session = xg_auth2_mint_session($pdo, $account, $body);
        /* Honest: only claim sent when SMTP is configured and
           the code was queued; otherwise it waits in the queue. */
        xg_json(xg_auth2_session_response($pdo, $account, $session, array(
            'verificationSent' => $queued && xg_auth2_smtp_configured(),
            'verificationQueued' => $queued,
        )), 201);
    }

    /* POST /auth/v2/login — username OR email + password.
       Lockout 5 -> 10 min; dummy verify keeps timing flat. */
    if ($method === 'POST' && $route === 'login') {
        xg_auth2_rate('login', 30, 600);
        $identifier = trim((string)($body['identifier'] ?? ''));
        $password = (string)($body['password'] ?? '');
        if ($identifier === '' || $password === '') {
            xg_error(400, 'invalid_credentials',
                'Enter your username or email and password.');
        }
        $account = null;
        if (strpos($identifier, '@') !== false) {
            $st = $pdo->prepare('SELECT * FROM accounts WHERE email = ? LIMIT 1');
            $st->execute(array(xg_auth2_normalize_email($identifier)));
            $account = $st->fetch();
        } else {
            $st = $pdo->prepare('SELECT * FROM accounts WHERE username = ? LIMIT 1');
            $st->execute(array(xg_auth2_normalize_username($identifier)));
            $account = $st->fetch();
            if (!$account) {
                /* Old handle alias (30 d) still signs in. */
                $st = $pdo->prepare('SELECT a.* FROM username_aliases al
                    JOIN accounts a ON a.id = al.account_id
                    WHERE al.alias = ? AND al.expires_at > NOW() LIMIT 1');
                $st->execute(array(
                    xg_auth2_normalize_username($identifier)));
                $account = $st->fetch();
            }
        }
        /* Account-keyed lockout: rotating identifier spellings
           (username/email/alias) cannot dodge the counter. */
        $accountId = $account ? (int)$account['id'] : null;
        $lockedFor = xg_auth2_locked_for($pdo, $identifier, $accountId);
        if ($lockedFor > 0) {
            xg_json(array('ok' => false, 'error' => 'locked',
                'message' => 'Too many tries. Please wait for the countdown, then try again.',
                'retryAfterSec' => $lockedFor), 429);
        }
        $hash = ($account && !empty($account['password_hash']))
            ? $account['password_hash']
            : '$2y$12$usesomesillystringforeaBcDeFgHiJkLmNoPqRsTuVwXyZ01234';
        $ok = false;
        try { $ok = password_verify($password, $hash); } catch (Throwable $e) {}
        if (!$account || empty($account['password_hash']) || !$ok) {
            xg_auth2_record_login_fail($pdo, $identifier, $accountId);
            $lockedFor = xg_auth2_locked_for($pdo, $identifier, $accountId);
            if ($lockedFor > 0) {
                xg_json(array('ok' => false, 'error' => 'locked',
                    'message' => 'Too many tries. Please wait for the countdown, then try again.',
                    'retryAfterSec' => $lockedFor), 429);
            }
            xg_error(401, 'invalid_credentials',
                'That username/email or password is not right. Check both and try again.');
        }
        xg_auth2_clear_account_lockout($pdo, $account);
        xg_auth2_clear_login_fails($pdo, $identifier, $accountId);
        if (xg_auth2_password_needs_rehash($account['password_hash'])) {
            $st = $pdo->prepare('UPDATE accounts SET password_hash = ?
                WHERE id = ?');
            $st->execute(array(xg_auth2_password_hash($password),
                $account['id']));
        }
        $account = xg_auth2_note_signin($pdo, $account);
        $session = xg_auth2_mint_session($pdo, $account, $body);
        xg_json(xg_auth2_session_response($pdo, $account, $session));
    }

    /* POST /auth/v2/google — primary sign-in. ID token verified
       against Google JWKS; audience allow-list from private
       config. First time: needsUsername (no session minted)
       unless a username is supplied. Links by google_sub, then
       by verified email. Releases the Google-wrap secret only
       to this authenticated session when the user opted in. */
    if ($method === 'POST' && $route === 'google') {
        xg_auth2_rate('google', 30, 600);
        $audiences = xg_auth2_google_audiences();
        if (count($audiences) === 0) {
            xg_error(503, 'google_not_configured',
                'Google sign-in is not set up yet. Use username/email.');
        }
        $jwks = xg_auth2_google_jwks();
        $idToken = (string)($body['idToken'] ?? '');
        /* Unknown kid (key rotation): force one JWKS refetch. */
        if ($jwks !== null && !xg_auth2_jwks_has_kid($jwks, $idToken)) {
            $fresh = xg_auth2_google_jwks(true);
            if ($fresh !== null) $jwks = $fresh;
        }
        $claims = $jwks === null ? null : xg_auth2_verify_google_id_token(
            $idToken, $jwks, $audiences);
        if ($claims === null) {
            xg_error(401, 'google_invalid',
                'Google could not confirm that sign-in. Try again, or use username/email.');
        }
        $sub = $claims['sub'];
        $email = xg_auth2_normalize_email($claims['email'] ?? '');
        $st = $pdo->prepare('SELECT * FROM accounts WHERE google_sub = ? LIMIT 1');
        $st->execute(array($sub));
        $account = $st->fetch();
        if (!$account && $email !== '' && !empty($claims['_email_verified'])) {
            $st = $pdo->prepare('SELECT * FROM accounts WHERE email = ? LIMIT 1');
            $st->execute(array($email));
            $byEmail = $st->fetch();
            if ($byEmail && empty($byEmail['email_verified_at'])) {
                /* Never auto-link to an unverified-email account:
                   whoever registered that email first has not
                   proven they own it. Password sign-in first. */
                xg_error(409, 'google_link_required',
                    'An account with this email exists but its email '
                    . 'is not verified. Sign in with your password '
                    . 'and verify your email, then use Google.');
            }
            if ($byEmail) {
                if (!empty($byEmail['google_sub'])
                    && $byEmail['google_sub'] !== $sub) {
                    /* Email now belongs to a different Google
                       account than the one linked: never steal
                       the link. Password sign-in resolves it. */
                    xg_error(409, 'google_link_required',
                        'This email is linked to a different Google '
                        . 'account. Sign in with your password instead.');
                }
                $account = $byEmail;
                try {
                    $up = $pdo->prepare('UPDATE accounts SET google_sub = ?
                        WHERE id = ? AND (google_sub IS NULL OR google_sub = ?)');
                    $up->execute(array($sub, $account['id'], $sub));
                } catch (Throwable $e) {
                    /* Unique google_sub race: another request
                       linked/created this Google account first. */
                    $st = $pdo->prepare('SELECT * FROM accounts
                        WHERE google_sub = ? LIMIT 1');
                    $st->execute(array($sub));
                    $account = $st->fetch();
                    if (!$account) throw $e;
                }
                if ($account) {
                    $account = xg_auth2_account_by_id($pdo, $account['id']);
                }
            }
        }
        if (!$account) {
            $username = xg_auth2_normalize_username($body['username'] ?? '');
            if ($username === '') {
                /* No session yet. suggestedUsername (from the
                   Google display name, else email local-part) is
                   DB-checked free, as is every suggestion. */
                $pick = xg_auth2_google_username_suggestion(
                    $pdo, $claims['name'] ?? '', $email);
                xg_json(array('ok' => true, 'needsUsername' => true,
                    'email' => $email,
                    'emailVerified' => true,
                    'displayName' => $claims['name'] ?? '',
                    'suggestedUsername' => $pick['suggestedUsername'],
                    'suggestions' => $pick['suggestions']));
            }
            if (xg_auth2_username_reason($username) !== null) {
                $pick = xg_auth2_google_username_suggestion(
                    $pdo, $claims['name'] ?? '', $email);
                xg_json(array('ok' => false, 'error' => 'bad_username',
                    'message' => 'Pick a username: 3-20 letters, numbers, dots, underscores.',
                    'suggestedUsername' => $pick['suggestedUsername'],
                    'suggestions' => $pick['suggestions']), 400);
            }
            $st = $pdo->prepare('SELECT 1 FROM accounts WHERE username = ? LIMIT 1');
            $st->execute(array($username));
            $taken = (bool)$st->fetch();
            if (!$taken) {
                $st = $pdo->prepare('SELECT 1 FROM username_aliases
                    WHERE alias = ? AND expires_at > NOW() LIMIT 1');
                $st->execute(array($username));
                $taken = (bool)$st->fetch();
            }
            if ($taken) {
                $sugg = xg_auth2_unique_username_suggestions($pdo, $username, 5);
                xg_json(array('ok' => false, 'error' => 'username_taken',
                    'message' => 'That username is taken. Try one of the suggestions.',
                    'suggestedUsername' => isset($sugg[0]) ? $sugg[0] : '',
                    'suggestions' => $sugg), 409);
            }
            try {
                $st = $pdo->prepare('INSERT INTO accounts
                    (username, email, email_verified_at, password_hash, google_sub)
                    VALUES (?, ?, NOW(), NULL, ?)');
                $st->execute(array($username, $email, $sub));
                $account = xg_auth2_account_by_id($pdo, $pdo->lastInsertId());
            } catch (Throwable $e) {
                /* Race on unique username/email/google_sub between
                   the checks above and INSERT: answer with fresh
                   DB-free suggestions, never a raw 500. If the
                   winner was this same Google account, sign in. */
                $st = $pdo->prepare('SELECT * FROM accounts
                    WHERE google_sub = ? LIMIT 1');
                $st->execute(array($sub));
                $account = $st->fetch();
                if (!$account) {
                    $sugg = xg_auth2_unique_username_suggestions(
                        $pdo, $username, 5);
                    xg_json(array('ok' => false, 'error' => 'username_taken',
                        'message' => 'That username is taken. Try one of the suggestions.',
                        'suggestedUsername' => isset($sugg[0]) ? $sugg[0] : '',
                        'suggestions' => $sugg), 409);
                }
            }
            if (!empty($body['bundle'])) {
                xg_auth2_bundle_write($pdo, $account['id'], $body['bundle']);
            }
        }
        $account = xg_auth2_note_signin($pdo, $account);
        $session = xg_auth2_mint_session($pdo, $account, $body);
        $extra = array();
        $secret = xg_auth2_google_secret_for($account);
        if ($secret !== null) $extra['googleSecret'] = $secret;
        xg_json(xg_auth2_session_response($pdo, $account, $session, $extra));
    }

    /* POST /auth/v2/refresh — rotate. Old refresh hash goes to
       the reuse table; replaying it revokes the family. */
    if ($method === 'POST' && $route === 'refresh') {
        xg_auth2_rate('refresh', 60, 600);
        $refresh = (string)($body['refreshToken'] ?? '');
        if (!preg_match('/^[0-9a-f]{64}$/', $refresh)) {
            xg_error(401, 'session_expired',
                'Your session expired. Please sign in again.');
        }
        $hash = xg_auth2_token_hash($refresh);
        $st = $pdo->prepare('SELECT * FROM auth_sessions
            WHERE refresh_hash = ? LIMIT 1');
        $st->execute(array($hash));
        $row = $st->fetch();
        if (!$row) {
            $st = $pdo->prepare('SELECT family_id FROM auth_refresh_reuse
                WHERE refresh_hash = ? LIMIT 1');
            $st->execute(array($hash));
            $reuse = $st->fetch();
            if ($reuse) xg_auth2_revoke_family($pdo, $reuse['family_id']);
            xg_error(401, 'session_expired',
                'Your session expired. Please sign in again.');
        }
        if (!empty($row['revoked_at'])
            || strtotime($row['expires_at']) <= time()) {
            xg_error(401, 'session_expired',
                'Your session expired. Please sign in again.');
        }
        $account = xg_auth2_account_by_id($pdo, $row['account_id']);
        if (!$account
            || (($account['status'] ?? 'active') !== 'active')) {
            /* Deactivated / deletion-pending accounts cannot
               refresh back to life; password sign-in is the
               documented reactivation path. */
            xg_auth2_revoke_family($pdo, $row['family_id']);
            xg_error(401, 'session_expired',
                'Your session expired. Please sign in again.');
        }
        $pdo->beginTransaction();
        try {
            $st = $pdo->prepare('INSERT IGNORE INTO auth_refresh_reuse
                (refresh_hash, family_id, expires_at)
                VALUES (?, ?, DATE_ADD(NOW(), INTERVAL ? SECOND))');
            $st->execute(array($hash, $row['family_id'], XG_AUTH2_REFRESH_TTL));
            $up = $pdo->prepare('UPDATE auth_sessions SET revoked_at = NOW()
                WHERE id = ? AND revoked_at IS NULL');
            $up->execute(array($row['id']));
            if ($up->rowCount() !== 1) {
                $pdo->rollBack();
                xg_auth2_revoke_family($pdo, $row['family_id']);
                xg_error(401, 'session_expired',
                    'Your session expired. Please sign in again.');
            }
            xg_auth2_revoke_access($pdo, $row['access_hash']);
            $session = xg_auth2_mint_session($pdo, $account, array(
                'deviceId' => $row['device_id'],
                'deviceLabel' => $row['device_label'],
                'platform' => $row['platform'],
            ), $row['family_id']);
            $pdo->commit();
        } catch (Throwable $e) {
            if ($pdo->inTransaction()) $pdo->rollBack();
            throw $e;
        }
        xg_json(xg_auth2_session_response($pdo, $account, $session));
    }

    /* POST /auth/v2/logout — this device only. */
    if ($method === 'POST' && $route === 'logout') {
        $account = xg_auth2_require_account($pdo, $body);
        $st = $pdo->prepare('UPDATE auth_sessions SET revoked_at = NOW()
            WHERE account_id = ? AND access_hash = ?');
        $st->execute(array((int)$account['id'], $account['_access_hash']));
        xg_auth2_revoke_access($pdo, $account['_access_hash']);
        xg_json(array('ok' => true));
    }

    /* GET /auth/v2/sessions — active devices. */
    if ($method === 'GET' && $route === 'sessions' && $sub === null) {
        $account = xg_auth2_require_account($pdo);
        $st = $pdo->prepare('SELECT id, device_label, platform,
            created_at, last_seen_at, access_hash FROM auth_sessions
            WHERE account_id = ? AND revoked_at IS NULL
            AND expires_at > NOW() ORDER BY last_seen_at DESC');
        $st->execute(array((int)$account['id']));
        $sessions = array();
        foreach ($st->fetchAll() as $r) {
            $sessions[] = array(
                'id' => (int)$r['id'],
                'deviceLabel' => $r['device_label'],
                'platform' => $r['platform'],
                'createdAt' => $r['created_at'],
                'lastSeenAt' => $r['last_seen_at'],
                'current' => hash_equals((string)$r['access_hash'],
                    (string)$account['_access_hash']),
            );
        }
        xg_json(array('ok' => true, 'sessions' => $sessions));
    }

    /* POST /auth/v2/sessions/logout-others | revoke */
    if ($method === 'POST' && $route === 'sessions'
        && ($sub === 'logout-others' || $sub === 'revoke')) {
        $account = xg_auth2_require_account($pdo, $body);
        if ($sub === 'revoke') {
            $st = $pdo->prepare('SELECT access_hash FROM auth_sessions
                WHERE id = ? AND account_id = ? AND revoked_at IS NULL
                LIMIT 1');
            $st->execute(array((int)($body['sessionId'] ?? 0),
                (int)$account['id']));
            $row = $st->fetch();
            if ($row) {
                $up = $pdo->prepare('UPDATE auth_sessions
                    SET revoked_at = NOW() WHERE id = ?');
                $up->execute(array((int)$body['sessionId']));
                xg_auth2_revoke_access($pdo, $row['access_hash']);
            }
        } else {
            /* Includes legacy account_tokens. */
            xg_auth2_revoke_all($pdo, $account['id'],
                $account['_access_hash']);
        }
        xg_json(array('ok' => true));
    }

    /* POST /auth/v2/email/verify {code|token} */
    if ($method === 'POST' && $route === 'email' && $sub === 'verify') {
        xg_auth2_rate('verify', 20, 600);
        /* Link token alone suffices (web landing, signed out);
           a 6-digit code must match the signed-in account. */
        $account = xg_auth2_current_account($pdo, $body);
        $found = xg_auth2_consume_email_code($pdo, 'verify',
            $body['token'] ?? null,
            ($account['email'] ?? null) ?? ($body['email'] ?? null),
            $body['code'] ?? null);
        if (!$found || ($account
            && (int)$found['id'] !== (int)$account['id'])
            || (!$account && empty($body['token']))) {
            xg_error(400, 'otp_invalid',
                'That code is not right or has expired. Tap Resend for a new one.');
        }
        $st = $pdo->prepare('UPDATE accounts
            SET email_verified_at = NOW() WHERE id = ?');
        $st->execute(array((int)$found['id']));
        xg_json(array('ok' => true, 'emailVerified' => true));
    }

    /* POST /auth/v2/email/resend — generic, 60 s cooldown. */
    if ($method === 'POST' && $route === 'email' && $sub === 'resend') {
        xg_auth2_rate('resend', 10, 3600);
        $email = xg_auth2_normalize_email($body['email'] ?? '');
        if (xg_auth2_email_valid($email)) {
            $st = $pdo->prepare('SELECT * FROM accounts WHERE email = ?
                AND email_verified_at IS NULL LIMIT 1');
            $st->execute(array($email));
            $account = $st->fetch();
            if ($account) {
                xg_auth2_send_email_code($pdo, $account, 'verify', $email,
                    'Verify your X Group email',
                    'Verify your X Group email:', true);
            }
        }
        xg_json(array('ok' => true,
            'message' => 'If that email needs verification, a code is on its way. Check Spam/Promotions.'));
    }

    /* POST /auth/v2/forgot-password — generic (anti-enumeration).
       Emails 15-min link + code. Resetting changes the password
       only; it cannot open the encrypted backup (docs/AUTH.md). */
    if ($method === 'POST' && $route === 'forgot-password') {
        xg_auth2_rate('forgot', 10, 3600);
        $identifier = trim((string)($body['identifier'] ?? ''));
        $account = null;
        if (strpos($identifier, '@') !== false) {
            $st = $pdo->prepare('SELECT * FROM accounts WHERE email = ? LIMIT 1');
            $st->execute(array(xg_auth2_normalize_email($identifier)));
            $account = $st->fetch();
        } elseif ($identifier !== '') {
            $st = $pdo->prepare('SELECT * FROM accounts WHERE username = ? LIMIT 1');
            $st->execute(array(xg_auth2_normalize_username($identifier)));
            $account = $st->fetch();
        }
        if ($account && !empty($account['email'])) {
            xg_auth2_send_email_code($pdo, $account, 'reset',
                $account['email'], 'Reset your X Group password',
                'Reset your X Group password. Note: this changes '
                . 'your password only — your encrypted backup still '
                . 'needs your recovery code (or Google recovery) '
                . 'to open on a new phone.', true);
        }
        xg_json(array('ok' => true,
            'message' => 'If that account exists, a reset link and code are on their way. Check Spam/Promotions.'));
    }

    /* POST /auth/v2/reset-password {token | email+code, newPassword}
       Revokes all sessions, marks bundle password-stale. The
       bundle itself is NEVER deleted or replaced here. */
    if ($method === 'POST' && $route === 'reset-password') {
        xg_auth2_rate('reset', 20, 3600);
        $newPassword = (string)($body['newPassword'] ?? '');
        /* Strength-check BEFORE consuming the one-time code, so a
           weak password does not burn it. */
        if (!xg_auth2_password_ok($newPassword, '')) {
            xg_error(400, 'weak_password',
                'That password is too weak. Use 8+ characters with a mix of letters and numbers.');
        }
        /* Step 2 may carry a username identifier instead of
           the email (the code was emailed to the account). */
        $resetEmail = $body['email'] ?? null;
        if (empty($resetEmail) && !empty($body['identifier'])
            && is_string($body['identifier'])) {
            $ident = trim($body['identifier']);
            if (strpos($ident, '@') !== false) {
                $resetEmail = $ident;
            } else {
                $st = $pdo->prepare('SELECT email FROM accounts
                    WHERE username = ? LIMIT 1');
                $st->execute(array(xg_auth2_normalize_username($ident)));
                $row = $st->fetch();
                $resetEmail = $row ? $row['email'] : $ident;
            }
        }
        $account = xg_auth2_consume_email_code($pdo, 'reset',
            $body['token'] ?? null, $resetEmail,
            $body['code'] ?? null);
        if (!$account) {
            xg_error(400, 'otp_invalid',
                'That code/link is not right or has expired. Request a fresh one.');
        }
        if (!xg_auth2_password_ok($newPassword, $account['username'])) {
            xg_error(400, 'weak_password',
                'That password is too weak. Use 8+ characters with a mix of letters and numbers.');
        }
        $st = $pdo->prepare('UPDATE accounts SET password_hash = ?,
            bundle_password_stale = 1 WHERE id = ?');
        $st->execute(array(xg_auth2_password_hash($newPassword),
            (int)$account['id']));
        /* Revoke everything, legacy tokens included, and
           clear lockout — the credential just rotated. */
        xg_auth2_revoke_all($pdo, $account['id']);
        xg_auth2_clear_account_lockout($pdo, $account);
        $account = xg_auth2_note_signin($pdo,
            xg_auth2_account_by_id($pdo, $account['id']));
        $session = xg_auth2_mint_session($pdo, $account, $body);
        xg_json(xg_auth2_session_response($pdo, $account, $session));
    }

    /* POST /auth/v2/forgot-username — generic; emails username. */
    if ($method === 'POST' && $route === 'forgot-username') {
        xg_auth2_rate('forgot-username', 10, 3600);
        $email = xg_auth2_normalize_email($body['email'] ?? '');
        if (xg_auth2_email_valid($email)) {
            $st = $pdo->prepare('SELECT username FROM accounts
                WHERE email = ? LIMIT 1');
            $st->execute(array($email));
            $row = $st->fetch();
            if ($row) {
                xg_auth2_queue_email($pdo, $email,
                    'Your X Group username',
                    'Your X Group username is @' . $row['username']
                    . ".\n\nIf you did not request this, ignore "
                    . "this email.\n\n— X Group", 'forgot-username',
                    false);
            }
        }
        xg_json(array('ok' => true,
            'message' => 'If an account uses that email, we have sent the username to it. Check Spam/Promotions.'));
    }

    /* GET|POST /auth/v2/bundle — opaque backup fetch/upload
       with the access token (sync pull without re-login).
       Uploading an envelope carrying a google wrap activates
       a pending Google-wrap pepper (two-phase enable). */
    if ($route === 'bundle' && $sub === null
        && ($method === 'GET' || $method === 'POST')) {
        $account = xg_auth2_require_account($pdo, $body);
        if ($method === 'GET') {
            xg_json(array('ok' => true,
                'bundle' => xg_auth2_bundle($pdo, $account['id']),
                'serverTime' => time()));
        }
        xg_auth2_rate('bundle', 120, 3600);
        if (empty($body['bundle'])
            || !xg_auth2_bundle_write($pdo, $account['id'],
                                      $body['bundle'])) {
            xg_error(400, 'bad_bundle', 'That backup could not be saved.');
        }
        $decoded = json_decode($body['bundle'], true);
        $hasGoogleWrap = is_array($decoded)
            && isset($decoded['wraps']['google'])
            && is_array($decoded['wraps']['google']);
        if ($hasGoogleWrap
            && !empty($account['google_wrap_pepper_enc'])) {
            $up = $pdo->prepare('UPDATE accounts
                SET google_wrap_enabled = 1 WHERE id = ?');
            $up->execute(array((int)$account['id']));
        }
        xg_json(array('ok' => true, 'serverTime' => time()));
    }

    /* POST /auth/v2/change-password — current password (or set
       one for Google-only), optional rewrapped bundle, other
       sessions revoked, this session rotated. */
    if ($method === 'POST' && $route === 'change-password') {
        xg_auth2_rate('change-password', 20, 3600);
        $account = xg_auth2_require_account($pdo, $body);
        xg_auth2_reauth_rate($account, 'change-password');
        $current = (string)($body['currentPassword'] ?? '');
        $newPassword = (string)($body['newPassword'] ?? '');
        if (!empty($account['password_hash'])) {
            $ok = false;
            try {
                $ok = password_verify($current, $account['password_hash']);
            } catch (Throwable $e) {}
            if (!$ok) {
                xg_error(401, 'invalid_credentials',
                    'Current password is not right.');
            }
        }
        if (!xg_auth2_password_ok($newPassword, $account['username'])) {
            xg_error(400, 'weak_password',
                'That password is too weak. Use 8+ characters with a mix of letters and numbers.');
        }
        $st = $pdo->prepare('UPDATE accounts SET password_hash = ?,
            bundle_password_stale = 0 WHERE id = ?');
        $st->execute(array(xg_auth2_password_hash($newPassword),
            (int)$account['id']));
        if (!empty($body['bundle'])) {
            xg_auth2_bundle_write($pdo, $account['id'], $body['bundle']);
        }
        /* Other sessions + legacy tokens revoked; lockout cleared. */
        xg_auth2_revoke_all($pdo, $account['id'],
            $account['_access_hash']);
        xg_auth2_clear_account_lockout($pdo, $account);
        xg_json(array('ok' => true));
    }

    /* POST /auth/v2/change-email + /confirm — new address is
       verified before the switch; old address is notified. */
    if ($method === 'POST' && $route === 'change-email' && $sub === null) {
        xg_auth2_rate('change-email', 10, 3600);
        $account = xg_auth2_require_account($pdo, $body);
        xg_auth2_reauth_rate($account, 'change-email');
        $newEmail = xg_auth2_normalize_email($body['newEmail'] ?? '');
        $current = (string)($body['currentPassword'] ?? '');
        if (!xg_auth2_email_valid($newEmail)) {
            xg_error(400, 'bad_email', 'That email address does not look right.');
        }
        if (!empty($account['password_hash'])) {
            $ok = false;
            try {
                $ok = password_verify($current, $account['password_hash']);
            } catch (Throwable $e) {}
            if (!$ok) {
                xg_error(401, 'invalid_credentials',
                    'Current password is not right.');
            }
        }
        $st = $pdo->prepare('SELECT 1 FROM accounts WHERE email = ?
            AND id <> ? LIMIT 1');
        $st->execute(array($newEmail, (int)$account['id']));
        if ($st->fetch()) {
            xg_error(409, 'email_taken',
                'An account already uses that email.');
        }
        /* Cooldown is honest here (authenticated route): no
           fake 'code sent' while the 60 s window runs. */
        $cooldown = xg_auth2_email_code_cooldown($pdo,
            $account['id'], 'change_email');
        if ($cooldown > 0) {
            xg_json(array('ok' => false, 'error' => 'rate_limited',
                'message' => 'Wait a minute before requesting another code.',
                'retryAfterSec' => $cooldown), 429);
        }
        $up = $pdo->prepare('UPDATE accounts SET pending_email = ?
            WHERE id = ?');
        $up->execute(array($newEmail, (int)$account['id']));
        $sent = xg_auth2_send_email_code($pdo, $account, 'change_email',
            $newEmail, 'Confirm your new X Group email',
            'Confirm this as your new X Group email:');
        if (!$sent) {
            xg_json(array('ok' => false, 'error' => 'rate_limited',
                'message' => 'Wait a minute before requesting another code.',
                'retryAfterSec' => XG_AUTH2_RESEND_COOLDOWN), 429);
        }
        xg_json(array('ok' => true,
            'message' => 'Code sent to the new email. Check Spam/Promotions.'));
    }
    if ($method === 'POST' && $route === 'change-email'
        && $sub === 'confirm') {
        xg_auth2_rate('change-email-confirm', 20, 3600);
        $account = xg_auth2_require_account($pdo, $body);
        $found = xg_auth2_consume_email_code($pdo, 'change_email',
            $body['token'] ?? null,
            $account['pending_email'] ?? null, $body['code'] ?? null);
        if (!$found || (int)$found['id'] !== (int)$account['id']
            || empty($account['pending_email'])
            || xg_auth2_normalize_email($found['_token_email'] ?? '')
                !== xg_auth2_normalize_email($account['pending_email'])) {
            xg_error(400, 'otp_invalid',
                'That code is not right or has expired.');
        }
        $oldEmail = $account['email'] ?? null;
        $st = $pdo->prepare('UPDATE accounts SET email = pending_email,
            pending_email = NULL, email_verified_at = NOW()
            WHERE id = ?');
        $st->execute(array((int)$account['id']));
        if ($oldEmail) {
            xg_auth2_queue_email($pdo, $oldEmail,
                'Your X Group email was changed',
                "The email on your X Group account was changed. "
                . "If this was not you, reset your password "
                . "immediately.\n\n— X Group", 'security');
        }
        xg_json(array('ok' => true, 'emailVerified' => true,
            'email' => $account['pending_email']));
    }

    /* POST /auth/v2/google-wrap/enable|disable — opt-in only.
       Enable returns the pepper secret ONCE to this session; the
       client wraps the bundle key locally and uploads the
       rewrapped envelope. Server never sees the bundle key. */
    if ($method === 'POST' && $route === 'google-wrap') {
        xg_auth2_rate('google-wrap', 10, 3600);
        $account = xg_auth2_require_account($pdo, $body);
        xg_auth2_reauth_rate($account, 'google-wrap');
        if ($sub === 'enable') {
            if (empty($account['google_sub'])) {
                xg_error(400, 'google_not_linked',
                    'Sign in with Google first, then turn on Google recovery.');
            }
            $pepper = bin2hex(random_bytes(32));
            $enc = xg_auth2_pepper_encrypt($pepper);
            if ($enc === null) {
                xg_error(503, 'wrap_unavailable',
                    'Google recovery is not set up on the server yet.');
            }
            /* Two-phase: pepper stored PENDING (enabled=0).
               It activates only when the client uploads a
               bundle carrying the google wrap (POST bundle),
               so a half-finished enable can never release a
               secret that opens nothing / blocks restore. */
            $st = $pdo->prepare('UPDATE accounts
                SET google_wrap_enabled = 0,
                google_wrap_pepper_enc = ? WHERE id = ?');
            $st->execute(array($enc, (int)$account['id']));
            xg_json(array('ok' => true, 'googleWrapPending' => true,
                'googleSecret' => $pepper . '.' . $account['google_sub']));
        }
        if ($sub === 'disable') {
            $st = $pdo->prepare('UPDATE accounts
                SET google_wrap_enabled = 0,
                google_wrap_pepper_enc = NULL WHERE id = ?');
            $st->execute(array((int)$account['id']));
            xg_json(array('ok' => true));
        }
    }

    /* POST /auth/v2/deactivate | delete | delete/cancel */
    if ($method === 'POST' && ($route === 'deactivate'
        || $route === 'delete')) {
        $account = xg_auth2_require_account($pdo, $body);
        if ($route === 'delete' && $sub === 'cancel') {
            $st = $pdo->prepare('UPDATE accounts SET delete_after = NULL,
                status = \'active\' WHERE id = ?');
            $st->execute(array((int)$account['id']));
            xg_json(array('ok' => true));
        }
        xg_auth2_reauth_rate($account, $route);
        $current = (string)($body['currentPassword'] ?? '');
        if (!empty($account['password_hash'])) {
            $ok = false;
            try {
                $ok = password_verify($current, $account['password_hash']);
            } catch (Throwable $e) {}
            if (!$ok) {
                xg_error(401, 'invalid_credentials',
                    'Current password is not right.');
            }
        }
        if ($route === 'deactivate') {
            $st = $pdo->prepare("UPDATE accounts
                SET status = 'deactivated', deactivated_at = NOW()
                WHERE id = ?");
            $st->execute(array((int)$account['id']));
            xg_auth2_revoke_all($pdo, $account['id']);
            xg_json(array('ok' => true, 'accountStatus' => 'deactivated'));
        }
        $deleteAfter = gmdate('Y-m-d H:i:s', time() + XG_AUTH2_DELETE_GRACE);
        $st = $pdo->prepare("UPDATE accounts
            SET status = 'deletion_pending', delete_after = ?
            WHERE id = ?");
        $st->execute(array($deleteAfter, (int)$account['id']));
        xg_auth2_revoke_all($pdo, $account['id']);
        if (!empty($account['email'])) {
            xg_auth2_queue_email($pdo, $account['email'],
                'Your X Group account is scheduled for deletion',
                'Your account will be deleted after 7 days unless '
                . "you sign in to cancel.\n\n— X Group", 'security');
        }
        xg_json(array('ok' => true, 'deleteAfter' => $deleteAfter));
    }


    /* POST /auth/v2/username/change — warning + alias 30 d +
       cooldown 14 d (phase 5). Identity/bundle untouched. */
    if ($method === 'POST' && $route === 'username' && $sub === 'change') {
        xg_auth2_rate('username-change', 10, 3600);
        $account = xg_auth2_require_account($pdo, $body);
        $new = xg_auth2_normalize_username($body['newUsername'] ?? '');
        if (xg_auth2_username_reason($new) !== null) {
            xg_json(array('ok' => false, 'error' => 'bad_username',
                'message' => 'Usernames are 3-20 characters: letters, numbers, dots and underscores.',
                'suggestions' => xg_auth2_unique_username_suggestions($pdo, $new)), 400);
        }
        if ($new === $account['username']) {
            xg_json(array('ok' => true, 'username' => $new));
        }
        $last = !empty($account['username_changed_at'])
            ? strtotime($account['username_changed_at']) : 0;
        list($allowed, $retry) = xg_auth2_username_change_allowed(
            $last, time());
        if (!$allowed) {
            xg_json(array('ok' => false, 'error' => 'username_cooldown',
                'message' => 'You changed your username recently. '
                    . 'You can change again after the cooldown.',
                'retryAfterSec' => $retry), 429);
        }
        $st = $pdo->prepare('SELECT 1 FROM accounts WHERE username = ?
            AND id <> ? LIMIT 1');
        $st->execute(array($new, (int)$account['id']));
        $taken = (bool)$st->fetch();
        if (!$taken) {
            $st = $pdo->prepare('SELECT 1 FROM username_aliases
                WHERE alias = ? AND expires_at > NOW()
                AND account_id <> ? LIMIT 1');
            $st->execute(array($new, (int)$account['id']));
            $taken = (bool)$st->fetch();
        }
        if ($taken) {
            xg_json(array('ok' => false, 'error' => 'username_taken',
                'message' => 'That username is taken. Try one of the suggestions.',
                'suggestions' => xg_auth2_unique_username_suggestions($pdo, $new)), 409);
        }
        $pdo->beginTransaction();
        try {
            $st = $pdo->prepare('INSERT INTO username_aliases
                (alias, account_id, expires_at)
                VALUES (?, ?, DATE_ADD(NOW(), INTERVAL ? DAY))
                ON DUPLICATE KEY UPDATE account_id = VALUES(account_id),
                expires_at = VALUES(expires_at)');
            $st->execute(array($account['username'], (int)$account['id'],
                XG_AUTH2_USERNAME_ALIAS_DAYS));
            $st = $pdo->prepare('DELETE FROM username_aliases
                WHERE alias = ? AND account_id = ?');
            $st->execute(array($new, (int)$account['id']));
            $st = $pdo->prepare('UPDATE accounts SET username = ?,
                username_changed_at = NOW() WHERE id = ?');
            $st->execute(array($new, (int)$account['id']));
            $pdo->commit();
        } catch (Throwable $e) {
            if ($pdo->inTransaction()) $pdo->rollBack();
            throw $e;
        }
        xg_json(array('ok' => true, 'username' => $new,
            'alias' => $account['username'],
            'aliasDays' => XG_AUTH2_USERNAME_ALIAS_DAYS,
            'cooldownDays' => XG_AUTH2_USERNAME_COOLDOWN_DAYS,
            'serverTime' => time()));
    }

    /* POST /auth/v2/profile/photo — DP square WebP/JPEG,
       5 changes/hour (phase 5). */
    if ($method === 'POST' && $route === 'profile' && $sub === 'photo') {
        $account = xg_auth2_require_account($pdo, $body);
        if (!xg_rate_limit('auth2:photo:' . (int)$account['id'],
            XG_AUTH2_PHOTO_MAX_PER_HOUR, 3600)) {
            xg_error(429, 'rate_limited',
                'Too many photo changes. Try again in an hour.');
        }
        $dataUrl = $body['photo'] ?? null;
        if ($dataUrl !== null && !xg_auth2_photo_data_url_ok($dataUrl)) {
            xg_error(400, 'bad_photo',
                'That photo could not be used. Pick a square JPG or WebP.');
        }
        $st = $pdo->prepare('UPDATE accounts SET profile_photo = ?
            WHERE id = ?');
        $st->execute(array($dataUrl, (int)$account['id']));
        xg_json(array('ok' => true, 'serverTime' => time()));
    }

    /* POST /support/bug-report — ticket + optional screenshot;
       admin emailed via the queue, reporter acked if email given. */
    if ($method === 'POST' && $route === 'bug-report') {
        xg_auth2_rate('bug-report', 10, 3600);
        $title = trim((string)($body['title'] ?? ''));
        $description = trim((string)($body['description'] ?? ''));
        $contact = xg_auth2_normalize_email($body['contactEmail'] ?? '');
        if (strlen($title) < 4 || strlen($title) > 120
            || strlen($description) < 10 || strlen($description) > 4000) {
            xg_error(400, 'bad_report',
                'Give the bug a short title and describe what happened.');
        }
        if ($contact !== '' && !xg_auth2_email_valid($contact)) {
            xg_error(400, 'bad_email', 'That contact email does not look right.');
        }
        $screenshot = null;
        $mime = null;
        if (!empty($body['screenshotBase64'])
            && is_string($body['screenshotBase64'])) {
            $bin = base64_decode($body['screenshotBase64'], true);
            if ($bin === false || strlen($bin) > 2 * 1024 * 1024) {
                xg_error(400, 'bad_screenshot',
                    'Screenshot is too large (2 MB max).');
            }
            $info = @getimagesizefromstring($bin);
            $allowed = array('image/png', 'image/jpeg', 'image/webp');
            if ($info === false || !in_array($info['mime'], $allowed, true)) {
                xg_error(400, 'bad_screenshot',
                    'Screenshot must be a PNG, JPEG or WebP image.');
            }
            $screenshot = $bin;
            $mime = $info['mime'];
        }
        $account = xg_auth2_current_account($pdo, $body);
        $ticketId = 'XG-' . strtoupper(substr(bin2hex(random_bytes(4)), 0, 8));
        $st = $pdo->prepare('INSERT INTO support_tickets
            (ticket_id, account_id, title, description, contact_email,
             app_version, platform, screenshot, screenshot_mime)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)');
        $st->execute(array($ticketId,
            $account ? (int)$account['id'] : null, $title, $description,
            $contact !== '' ? $contact : null,
            isset($body['appVersion'])
                ? substr((string)$body['appVersion'], 0, 32) : null,
            isset($body['platform'])
                ? substr((string)$body['platform'], 0, 24) : null,
            $screenshot, $mime));
        $cfg = xg_auth2_config();
        $admin = $cfg['admin_email'] ?? '';
        if (is_string($admin) && xg_auth2_email_valid($admin)) {
            xg_auth2_queue_email($pdo, $admin,
                '[' . $ticketId . '] Bug report: ' . $title,
                $description . "\n\nTicket: " . $ticketId
                . "\nContact: " . ($contact !== '' ? $contact : '(none)')
                . "\nScreenshot: " . ($screenshot ? 'attached in DB' : 'none')
                . "\n\n— X Group support queue", 'support');
        }
        if ($contact !== '') {
            xg_auth2_queue_email($pdo, $contact,
                'We got your bug report (' . $ticketId . ')',
                'Thanks for reporting. Your ticket is ' . $ticketId
                . ".\n\n— X Group", 'support');
        }
        xg_json(array('ok' => true, 'ticketId' => $ticketId), 201);
    }

    return false;
}

/* Does this JWKS contain the token header's kid? */
function xg_auth2_jwks_has_kid($jwks, $jwt) {
    $parts = explode('.', (string)$jwt);
    if (count($parts) !== 3) return false;
    $header = json_decode((string)xg_auth2_b64url_decode($parts[0]), true);
    $kid = is_array($header) ? ($header['kid'] ?? '') : '';
    if ($kid === '') return false;
    foreach (($jwks['keys'] ?? array()) as $k) {
        if (is_array($k) && ($k['kid'] ?? '') === $kid) return true;
    }
    return false;
}

/* Shape check before a JWKS is trusted or cached: 1-20 RSA
   signing keys with string kid/n/e. */
function xg_auth2_jwks_shape_ok($data) {
    if (!is_array($data) || empty($data['keys'])
        || !is_array($data['keys']) || count($data['keys']) > 20) {
        return false;
    }
    foreach ($data['keys'] as $k) {
        if (!is_array($k) || ($k['kty'] ?? '') !== 'RSA'
            || !isset($k['kid'], $k['n'], $k['e'])
            || !is_string($k['kid']) || !is_string($k['n'])
            || !is_string($k['e'])) return false;
    }
    return true;
}

/* Google JWKS fetch with a PRIVATE cache: config auth_cache_dir
   when set, else a secret-named file in the system temp dir
   with 0600 perms (never a predictable web/temp path another
   local user could pre-plant). $force bypasses the 1 h cache
   for kid-rotation refetch, but at most once a minute so an
   unknown-kid flood cannot amplify into Google fetches.
   Stale cache is honoured on fetch failure for at most 24 h —
   a revoked key must not live forever behind an outage. */
function xg_auth2_google_jwks($force = false) {
    $cfg = xg_auth2_config();
    $dir = $cfg['auth_cache_dir'] ?? null;
    if (is_string($dir) && $dir !== '' && is_dir($dir)) {
        $cache = rtrim($dir, '/') . '/xg-google-jwks.json';
    } else {
        $cache = sys_get_temp_dir() . '/xg-jwks-'
            . hash_hmac('sha256', 'jwks-cache',
                        (string)xg_auth2_secret()) . '.json';
    }
    $readCache = function ($maxAge) use ($cache) {
        if (!is_file($cache) || filemtime($cache) <= time() - $maxAge) {
            return null;
        }
        $data = json_decode((string)file_get_contents($cache), true);
        return xg_auth2_jwks_shape_ok($data) ? $data : null;
    };
    $fresh = $readCache($force ? 60 : 3600);
    if ($fresh !== null) return $fresh;
    $ctx = stream_context_create(array(
        'http' => array('timeout' => 5, 'follow_location' => 0,
                        'ignore_errors' => false),
        'ssl' => array('verify_peer' => true,
                       'verify_peer_name' => true),
    ));
    $raw = @file_get_contents(
        'https://www.googleapis.com/oauth2/v3/certs', false, $ctx);
    if ($raw === false || strlen($raw) > 262144) {
        return $readCache(86400);
    }
    $data = json_decode($raw, true);
    if (!xg_auth2_jwks_shape_ok($data)) return $readCache(86400);
    if (@file_put_contents($cache, $raw, LOCK_EX) !== false) {
        @chmod($cache, 0600);
    }
    return $data;
}

/* Cron: purge due deletions (7-day grace over), expired
   tokens/sessions/reuse rows, drain the email queue. Returns a
   small report; never throws. */
function xg_auth2_cron() {
    try {
        $pdo = xg_db_try();
        if ($pdo === null || !xg_auth2_ensure_schema($pdo)) {
            return array('ok' => false);
        }
        $st = $pdo->prepare('SELECT id FROM accounts
            WHERE delete_after IS NOT NULL AND delete_after <= NOW()');
        $st->execute();
        $deleted = 0;
        foreach ($st->fetchAll() as $r) {
            $id = (int)$r['id'];
            foreach (array(
                'DELETE FROM account_bundles WHERE account_id = ?',
                'DELETE FROM account_tokens WHERE account_id = ?',
                'DELETE FROM auth_sessions WHERE account_id = ?',
                'DELETE FROM auth_email_tokens WHERE account_id = ?',
                'DELETE FROM accounts WHERE id = ?',
            ) as $sql) {
                try {
                    $del = $pdo->prepare($sql);
                    $del->execute(array($id));
                } catch (Throwable $e) { /* table may not exist yet */ }
            }
            $deleted++;
        }
        foreach (array(
            'DELETE FROM auth_email_tokens WHERE expires_at <= NOW()',
            'DELETE FROM username_aliases WHERE expires_at <= NOW()',
            'DELETE FROM auth_sessions WHERE expires_at <= NOW()',
            'DELETE FROM auth_refresh_reuse WHERE expires_at <= NOW()',
            'DELETE FROM auth_login_attempts WHERE updated_at < ?',
            "DELETE FROM email_outbox WHERE status = 'sent'
             AND sent_at < DATE_SUB(NOW(), INTERVAL 7 DAY)",
        ) as $sql) {
            try {
                $del = $pdo->prepare($sql);
                $del->execute(strpos($sql, '?') !== false
                    ? array(time() - 86400) : array());
            } catch (Throwable $e) {}
        }
        $sent = xg_auth2_send_queued($pdo, null, 20);
        return array('ok' => true, 'deletedAccounts' => $deleted,
            'emailsSent' => $sent);
    } catch (Throwable $e) {
        error_log('x-group auth2 cron: ' . $e->getMessage());
        return array('ok' => false);
    }
}
