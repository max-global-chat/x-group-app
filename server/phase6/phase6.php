<?php
/* X Group — Phase 6 staged server module (NOT deployed).
 *
 * Channels, business profile + catalog (display only — NO
 * payments/checkout, ever), public profile, privacy audiences,
 * session rename, and WebAuthn passkeys (real challenge +
 * attestation-none registration + ES256/RS256 assertion
 * verification; no placeholder/fake success anywhere).
 *
 * Deploy (after auth_phase2 + device-first, see docs/PHASE6.md):
 * copy phase6.php beside api.php/lib.php/auth.php, import
 * schema-phase6.sql (or let xg_p6_ensure_schema create tables),
 * add passkey keys from config.php.example to the PRIVATE
 * config.php, then in api.php before the final 404:
 *   if (is_file(__DIR__ . '/phase6.php')) {
 *       require_once __DIR__ . '/phase6.php';
 *       if (xg_p6_handle($method, $parts)) exit;
 *   }
 *
 * Rules inherited from the product (docs/PHASE6.md):
 *  - Strict 5,000 cap: a channel's owner + admins + followers
 *    never exceeds 5,000. Joining a full channel is refused
 *    ("This channel is full"); existing followers are never
 *    locked out. Enforced transactionally (row lock + count).
 *  - No voice/video calls, no payments: catalog prices are
 *    display labels only; payment-shaped fields are rejected.
 *  - E2EE: channel post bodies are opaque client envelopes;
 *    the server stores/forwards bytes and cannot read them.
 *    Channel key distribution to followers is a client duty.
 *  - Auth: account bearer token (auth_phase2 access token or
 *    legacy account token). Every write checks ownership/role
 *    server-side; client claims are never trusted.
 *  - Prepared statements everywhere; secrets only in private
 *    config.php; challenges/tokens stored as SHA-256 hashes.
 */

if (!defined('XG_P6_CHANNEL_CAP')) define('XG_P6_CHANNEL_CAP', 5000);
if (!defined('XG_P6_CHANNEL_ADMINS_MAX')) define('XG_P6_CHANNEL_ADMINS_MAX', 50);
if (!defined('XG_P6_CHANNELS_OWNED_MAX')) define('XG_P6_CHANNELS_OWNED_MAX', 20);
if (!defined('XG_P6_POST_ENVELOPE_MAX')) define('XG_P6_POST_ENVELOPE_MAX', 65536);
if (!defined('XG_P6_CATALOG_MAX')) define('XG_P6_CATALOG_MAX', 100);
if (!defined('XG_P6_PASSKEY_CHALLENGE_TTL')) define('XG_P6_PASSKEY_CHALLENGE_TTL', 300);
if (!defined('XG_P6_BODY_MAX')) define('XG_P6_BODY_MAX', 128 * 1024);

/* ---------- pure helpers (unit-tested, no I/O) ---------- */

function xg_p6_b64url_encode($bin) {
    return rtrim(strtr(base64_encode($bin), '+/', '-_'), '=');
}

function xg_p6_b64url_decode($s) {
    if (!is_string($s) || $s === '' || preg_match('/^[A-Za-z0-9_-]+$/', $s) !== 1) return null;
    $b = strtr($s, '-_', '+/');
    $pad = strlen($b) % 4;
    if ($pad) $b .= str_repeat('=', 4 - $pad);
    $out = base64_decode($b, true);
    return $out === false ? null : $out;
}

/* Channel handle: same shape as usernames, own namespace. */
function xg_p6_handle_reason($raw) {
    if (!is_string($raw)) return 'empty';
    $h = strtolower(trim(ltrim(trim($raw), '@')));
    if ($h === '') return 'empty';
    if (strlen($h) < 3) return 'too_short';
    if (strlen($h) > 30) return 'too_long';
    if (preg_match('/^[a-z0-9._]+$/', $h) !== 1) return 'bad_chars';
    if ($h[0] === '.' || substr($h, -1) === '.' || strpos($h, '..') !== false) return 'dot_edge';
    $reserved = array('admin', 'xgroup', 'support', 'official', 'system',
        'help', 'staff', 'security', 'everyone', 'all', 'channel',
        'channels', 'explore', 'settings', 'profile', 'home', 'api',
        'whatsapp', 'telegram', 'meta', 'google', 'apple');
    if (in_array($h, $reserved, true)) return 'reserved';
    return null;
}

function xg_p6_normalize_handle($raw) {
    return is_string($raw) ? strtolower(trim(ltrim(trim($raw), '@'))) : '';
}

/* Cap verdict: may one more person (follower/admin) join?
   $people = owner + admins + followers already in. */
function xg_p6_cap_allows($people, $cap = XG_P6_CHANNEL_CAP) {
    return is_int($people) && $people >= 0 && $people < $cap;
}

function xg_p6_audiences() {
    return array('everyone', 'contacts', 'nobody');
}

function xg_p6_privacy_fields() {
    return array('last_seen', 'online', 'profile_photo', 'bio',
        'status', 'groups_add', 'read_receipts', 'channel_follows');
}

/* Server-side audience decision for data the SERVER holds
   (profile photo/bio, channel follow list). 'contacts' cannot
   be decided server-side — the address book never leaves the
   phone — so it fails closed to self + explicit exceptions;
   the client enforces the contacts rule for presence/receipts
   it publishes itself. Exceptions: 'allow'/'deny' username
   lists; deny wins over allow and over 'everyone'. */
function xg_p6_audience_allows($audience, $isSelf, $viewerUsername, $allow, $deny) {
    if ($isSelf) return true;
    $v = is_string($viewerUsername) ? strtolower($viewerUsername) : '';
    if ($v !== '' && is_array($deny) && in_array($v, $deny, true)) return false;
    if ($v !== '' && is_array($allow) && in_array($v, $allow, true)) return true;
    return $audience === 'everyone';
}

/* Business hours: {mon:[[open,close],...],...} 24h "HH:MM",
   close may be "24:00"; overnight ranges are rejected (split
   them across days) so "open now" stays unambiguous. */
function xg_p6_hours_valid($hours) {
    if ($hours === null) return true;
    if (!is_array($hours)) return false;
    $days = array('mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun');
    foreach ($hours as $day => $ranges) {
        if (!in_array($day, $days, true) || !is_array($ranges)) return false;
        if (count($ranges) > 4) return false;
        foreach ($ranges as $r) {
            if (!is_array($r) || count($r) !== 2) return false;
            foreach ($r as $t) {
                if (!is_string($t) || preg_match('/^([01][0-9]|2[0-3]):[0-5][0-9]$|^24:00$/', $t) !== 1) return false;
            }
            if ($r[0] >= $r[1]) return false;
        }
    }
    return true;
}

function xg_p6_url_ok($url) {
    if (!is_string($url) || strlen($url) > 300) return false;
    $p = parse_url($url);
    return is_array($p) && isset($p['scheme'], $p['host'])
        && in_array(strtolower($p['scheme']), array('https', 'http'), true)
        && strpos($p['host'], '.') !== false;
}

/* No payments, ever: reject payment-shaped keys anywhere in a
   business/catalog payload instead of silently storing them. */
function xg_p6_has_payment_fields($body) {
    if (!is_array($body)) return false;
    $bad = array('payment', 'checkout', 'upi', 'card', 'cardnumber',
        'cvv', 'bankaccount', 'ifsc', 'paylink', 'priceamount',
        'currency');
    $exact = array('order', 'cart', 'orders');
    foreach ($body as $k => $v) {
        $key = strtolower(preg_replace('/[^a-z]/', '', (string)$k));
        if (in_array($key, $exact, true)) return true;
        foreach ($bad as $b) {
            if (strpos($key, $b) !== false) return true;
        }
        if (is_array($v) && xg_p6_has_payment_fields($v)) return true;
    }
    return false;
}

function xg_p6_clean_text($v, $max) {
    if (!is_string($v)) return null;
    $v = trim(preg_replace('/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/', '', $v));
    if (function_exists('mb_strlen') && mb_strlen($v) > $max) return null;
    if (strlen($v) > $max * 4) return null;
    return $v;
}

/* ---------- WebAuthn pure helpers ---------- */

/* clientDataJSON must bind type + our challenge + an allowed
   origin. Returns true/false; never throws. */
function xg_p6_client_data_ok($json, $expectType, $challengeB64url, $origins) {
    if (!is_string($json) || strlen($json) > 8192) return false;
    $d = json_decode($json, true);
    if (!is_array($d)) return false;
    if (($d['type'] ?? '') !== $expectType) return false;
    if (!isset($d['challenge']) || !is_string($d['challenge'])) return false;
    if (!hash_equals($challengeB64url, $d['challenge'])) return false;
    if (!isset($d['origin']) || !in_array($d['origin'], $origins, true)) return false;
    if (!empty($d['crossOrigin'])) return false;
    return true;
}

/* Minimal CBOR decoder for attestation objects / COSE keys:
   major types 0-5 + simple false/true/null. Enough for
   fmt=none attestation; anything else returns null. */
function xg_p6_cbor_decode($bin, &$offset = 0) {
    $len = strlen($bin);
    if ($offset >= $len) return null;
    $b = ord($bin[$offset++]);
    $major = $b >> 5;
    $minor = $b & 0x1f;
    if ($minor < 24) $n = $minor;
    elseif ($minor === 24) {
        if ($offset >= $len) return null;
        $n = ord($bin[$offset++]);
    } elseif ($minor === 25) {
        if ($offset + 2 > $len) return null;
        $n = (ord($bin[$offset]) << 8) | ord($bin[$offset + 1]);
        $offset += 2;
    } elseif ($minor === 26) {
        if ($offset + 4 > $len) return null;
        $n = 0;
        for ($i = 0; $i < 4; $i++) $n = ($n << 8) | ord($bin[$offset++]);
    } elseif ($minor === 27) {
        if ($offset + 8 > $len) return null;
        $n = 0;
        for ($i = 0; $i < 8; $i++) {
            $n = ($n << 8) | ord($bin[$offset++]);
            if ($n > 100000000) return null; // sanity bound
        }
    } else return null; // indefinite / reserved: refuse
    switch ($major) {
        case 0: return $n;
        case 1: return -1 - $n;
        case 2:
        case 3:
            if ($offset + $n > $len) return null;
            $s = substr($bin, $offset, $n);
            $offset += $n;
            return $major === 2 ? array('__bytes' => $s) : $s;
        case 4:
            if ($n > 64) return null;
            $arr = array();
            for ($i = 0; $i < $n; $i++) {
                $v = xg_p6_cbor_decode($bin, $offset);
                if ($v === null && $offset > $len) return null;
                $arr[] = $v;
            }
            return $arr;
        case 5:
            if ($n > 64) return null;
            $map = array();
            for ($i = 0; $i < $n; $i++) {
                $k = xg_p6_cbor_decode($bin, $offset);
                $v = xg_p6_cbor_decode($bin, $offset);
                if (is_array($k) && isset($k['__bytes'])) $k = $k['__bytes'];
                if (!is_int($k) && !is_string($k)) return null;
                $map[$k] = $v;
            }
            return $map;
        case 7:
            if ($minor === 20) return false;
            if ($minor === 21) return true;
            if ($minor === 22) return null;
            return null;
    }
    return null;
}

function xg_p6_der_len($len) {
    if ($len < 128) return chr($len);
    $bytes = '';
    while ($len > 0) { $bytes = chr($len & 0xff) . $bytes; $len >>= 8; }
    return chr(0x80 | strlen($bytes)) . $bytes;
}

function xg_p6_der_tlv($tag, $content) {
    return chr($tag) . xg_p6_der_len(strlen($content)) . $content;
}

/* COSE EC2 P-256 key (kty=2, alg=-7, crv=1, x=-2, y=-3) to
   SubjectPublicKeyInfo PEM for openssl_verify. */
function xg_p6_cose_ec2_pem($cose) {
    if (!is_array($cose)) return null;
    $x = isset($cose[-2]['__bytes']) ? $cose[-2]['__bytes'] : null;
    $y = isset($cose[-3]['__bytes']) ? $cose[-3]['__bytes'] : null;
    if (($cose[1] ?? null) !== 2 || ($cose[3] ?? null) !== -7
        || ($cose[-1] ?? null) !== 1
        || !is_string($x) || !is_string($y)
        || strlen($x) !== 32 || strlen($y) !== 32) return null;
    $algId = xg_p6_der_tlv(0x30,
        xg_p6_der_tlv(0x06, "\x2a\x86\x48\xce\x3d\x02\x01")      // id-ecPublicKey
        . xg_p6_der_tlv(0x06, "\x2a\x86\x48\xce\x3d\x03\x01\x07")); // prime256v1
    $spki = xg_p6_der_tlv(0x30, $algId
        . xg_p6_der_tlv(0x03, "\x00\x04" . $x . $y));
    return "-----BEGIN PUBLIC KEY-----\n"
        . chunk_split(base64_encode($spki), 64, "\n")
        . "-----END PUBLIC KEY-----\n";
}

/* COSE RSA key (kty=3, alg=-257, n=-1, e=-2) to SPKI PEM. */
function xg_p6_cose_rsa_pem($cose) {
    if (!is_array($cose)) return null;
    $n = isset($cose[-1]['__bytes']) ? $cose[-1]['__bytes'] : null;
    $e = isset($cose[-2]['__bytes']) ? $cose[-2]['__bytes'] : null;
    if (($cose[1] ?? null) !== 3 || ($cose[3] ?? null) !== -257
        || !is_string($n) || !is_string($e)
        || strlen($n) < 256 || strlen($n) > 512
        || strlen($e) < 1 || strlen($e) > 8) return null;
    $int = function ($bytes) {
        $bytes = ltrim($bytes, "\x00");
        if ($bytes === '') $bytes = "\x00";
        if (ord($bytes[0]) & 0x80) $bytes = "\x00" . $bytes;
        return xg_p6_der_tlv(0x02, $bytes);
    };
    $rsaPub = xg_p6_der_tlv(0x30, $int($n) . $int($e));
    $algId = xg_p6_der_tlv(0x30,
        xg_p6_der_tlv(0x06, "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01") // rsaEncryption
        . xg_p6_der_tlv(0x05, ''));
    $spki = xg_p6_der_tlv(0x30, $algId
        . xg_p6_der_tlv(0x03, "\x00" . $rsaPub));
    return "-----BEGIN PUBLIC KEY-----\n"
        . chunk_split(base64_encode($spki), 64, "\n")
        . "-----END PUBLIC KEY-----\n";
}

/* Parse authenticatorData. Returns assoc or null.
   Layout: rpIdHash(32) flags(1) signCount(4) [attested cred
   data: aaguid(16) credIdLen(2) credId COSE key]. */
function xg_p6_parse_auth_data($bin, $expectAttested) {
    if (!is_string($bin) || strlen($bin) < 37) return null;
    $flags = ord($bin[32]);
    $out = array(
        'rpIdHash' => substr($bin, 0, 32),
        'userPresent' => (bool)($flags & 0x01),
        'userVerified' => (bool)($flags & 0x04),
        'attested' => (bool)($flags & 0x40),
        'signCount' => (ord($bin[33]) << 24) | (ord($bin[34]) << 16)
            | (ord($bin[35]) << 8) | ord($bin[36]),
        'credentialId' => null,
        'coseKey' => null,
    );
    if ($expectAttested) {
        if (!$out['attested'] || strlen($bin) < 55) return null;
        $credLen = (ord($bin[53]) << 8) | ord($bin[54]);
        if ($credLen < 1 || $credLen > 1024 || strlen($bin) < 55 + $credLen) return null;
        $out['credentialId'] = substr($bin, 55, $credLen);
        $offset = 55 + $credLen;
        $cose = xg_p6_cbor_decode($bin, $offset);
        if (!is_array($cose)) return null;
        $out['coseKey'] = $cose;
    }
    return $out;
}

/* Clone detection: counters that never move (both 0, common
   for platform passkeys) are accepted; a counter that goes
   backwards or repeats after moving is a cloned authenticator. */
function xg_p6_sign_count_ok($stored, $presented) {
    if ($stored === 0 && $presented === 0) return true;
    return $presented > $stored;
}

/* ---------- config / schema ---------- */

function xg_p6_config() {
    if (function_exists('xg_config_try')) {
        $c = xg_config_try();
        if (is_array($c)) return $c;
    }
    return array();
}

function xg_p6_passkey_rp() {
    $c = xg_p6_config();
    $rpId = isset($c['passkey_rp_id']) && is_string($c['passkey_rp_id'])
        ? trim($c['passkey_rp_id']) : '';
    $origins = isset($c['passkey_origins']) && is_array($c['passkey_origins'])
        ? array_values(array_filter($c['passkey_origins'], 'is_string')) : array();
    if ($rpId === '' || $rpId === 'REPLACE-ME' || !$origins) return null;
    return array('rpId' => $rpId, 'origins' => $origins);
}

function xg_p6_ensure_schema($pdo) {
    static $done = false;
    if ($done) return true;
    try {
        $pdo->exec("CREATE TABLE IF NOT EXISTS channels (
            id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
            handle VARCHAR(30) NOT NULL,
            owner_id INT UNSIGNED NOT NULL,
            name VARCHAR(80) NOT NULL,
            description VARCHAR(500) NOT NULL DEFAULT '',
            visibility VARCHAR(16) NOT NULL DEFAULT 'public',
            invite_hash CHAR(64) NULL,
            follower_count INT UNSIGNED NOT NULL DEFAULT 0,
            created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            deleted_at DATETIME NULL,
            PRIMARY KEY (id), UNIQUE KEY uq_handle (handle),
            KEY idx_owner (owner_id),
            CONSTRAINT fk_channels_owner FOREIGN KEY (owner_id)
                REFERENCES accounts (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $pdo->exec("CREATE TABLE IF NOT EXISTS channel_members (
            channel_id BIGINT UNSIGNED NOT NULL,
            account_id INT UNSIGNED NOT NULL,
            role VARCHAR(16) NOT NULL DEFAULT 'follower',
            muted TINYINT(1) NOT NULL DEFAULT 0,
            joined_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            PRIMARY KEY (channel_id, account_id),
            KEY idx_account (account_id),
            CONSTRAINT fk_cm_channel FOREIGN KEY (channel_id)
                REFERENCES channels (id) ON DELETE CASCADE,
            CONSTRAINT fk_cm_account FOREIGN KEY (account_id)
                REFERENCES accounts (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $pdo->exec("CREATE TABLE IF NOT EXISTS channel_posts (
            id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
            channel_id BIGINT UNSIGNED NOT NULL,
            author_id INT UNSIGNED NOT NULL,
            client_msg_id VARCHAR(64) NOT NULL,
            kind VARCHAR(16) NOT NULL DEFAULT 'text',
            envelope MEDIUMTEXT NOT NULL,
            created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            deleted_at DATETIME NULL,
            PRIMARY KEY (id),
            UNIQUE KEY uq_channel_msg (channel_id, client_msg_id),
            KEY idx_channel_time (channel_id, id),
            CONSTRAINT fk_cp_channel FOREIGN KEY (channel_id)
                REFERENCES channels (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $pdo->exec("CREATE TABLE IF NOT EXISTS channel_reports (
            id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
            channel_id BIGINT UNSIGNED NOT NULL,
            post_id BIGINT UNSIGNED NULL,
            reporter_id INT UNSIGNED NOT NULL,
            reason VARCHAR(40) NOT NULL,
            created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            PRIMARY KEY (id), KEY idx_channel (channel_id)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $pdo->exec("CREATE TABLE IF NOT EXISTS business_profiles (
            account_id INT UNSIGNED NOT NULL,
            category VARCHAR(60) NOT NULL DEFAULT '',
            description VARCHAR(500) NOT NULL DEFAULT '',
            address VARCHAR(300) NOT NULL DEFAULT '',
            website VARCHAR(300) NOT NULL DEFAULT '',
            email VARCHAR(254) NOT NULL DEFAULT '',
            hours_json TEXT NULL,
            greeting VARCHAR(500) NOT NULL DEFAULT '',
            away_message VARCHAR(500) NOT NULL DEFAULT '',
            visibility VARCHAR(16) NOT NULL DEFAULT 'public',
            updated_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
                ON UPDATE CURRENT_TIMESTAMP,
            PRIMARY KEY (account_id),
            CONSTRAINT fk_biz_account FOREIGN KEY (account_id)
                REFERENCES accounts (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $pdo->exec("CREATE TABLE IF NOT EXISTS catalog_items (
            id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
            account_id INT UNSIGNED NOT NULL,
            name VARCHAR(120) NOT NULL,
            description VARCHAR(500) NOT NULL DEFAULT '',
            price_label VARCHAR(40) NOT NULL DEFAULT '',
            image_ref VARCHAR(300) NOT NULL DEFAULT '',
            sort_order INT NOT NULL DEFAULT 0,
            created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            PRIMARY KEY (id), KEY idx_account (account_id, sort_order),
            CONSTRAINT fk_cat_account FOREIGN KEY (account_id)
                REFERENCES accounts (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $pdo->exec("CREATE TABLE IF NOT EXISTS public_profiles (
            account_id INT UNSIGNED NOT NULL,
            display_name VARCHAR(80) NOT NULL DEFAULT '',
            bio VARCHAR(300) NOT NULL DEFAULT '',
            links_json TEXT NULL,
            updated_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
                ON UPDATE CURRENT_TIMESTAMP,
            PRIMARY KEY (account_id),
            CONSTRAINT fk_pp_account FOREIGN KEY (account_id)
                REFERENCES accounts (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $pdo->exec("CREATE TABLE IF NOT EXISTS privacy_settings (
            account_id INT UNSIGNED NOT NULL,
            field VARCHAR(32) NOT NULL,
            audience VARCHAR(16) NOT NULL DEFAULT 'everyone',
            allow_json TEXT NULL, deny_json TEXT NULL,
            updated_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
                ON UPDATE CURRENT_TIMESTAMP,
            PRIMARY KEY (account_id, field),
            CONSTRAINT fk_priv_account FOREIGN KEY (account_id)
                REFERENCES accounts (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $pdo->exec("CREATE TABLE IF NOT EXISTS passkey_credentials (
            id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
            account_id INT UNSIGNED NOT NULL,
            credential_id VARBINARY(1024) NOT NULL,
            credential_id_hash CHAR(64) NOT NULL,
            public_key_pem TEXT NOT NULL,
            alg INT NOT NULL,
            sign_count BIGINT UNSIGNED NOT NULL DEFAULT 0,
            label VARCHAR(80) NOT NULL DEFAULT 'Passkey',
            created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            last_used_at DATETIME NULL,
            PRIMARY KEY (id),
            UNIQUE KEY uq_cred_hash (credential_id_hash),
            KEY idx_account (account_id),
            CONSTRAINT fk_pk_account FOREIGN KEY (account_id)
                REFERENCES accounts (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $pdo->exec("CREATE TABLE IF NOT EXISTS passkey_challenges (
            challenge_hash CHAR(64) NOT NULL,
            account_id INT UNSIGNED NULL,
            purpose VARCHAR(16) NOT NULL,
            expires_at DATETIME NOT NULL,
            PRIMARY KEY (challenge_hash), KEY idx_expires (expires_at)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $done = true;
        return true;
    } catch (Throwable $e) {
        return false;
    }
}

/* ---------- auth ---------- */

/* Account from bearer token. Prefers auth_phase2 (status-aware)
   when loaded; falls back to the legacy token table. Phase 6
   writes additionally require an active account. */
function xg_p6_account($pdo, $body = null) {
    if (function_exists('xg_auth2_current_account')) {
        $a = xg_auth2_current_account($pdo, $body);
        if ($a) return $a;
    }
    if (function_exists('xg_token_account')) {
        $a = xg_token_account($body);
        if ($a) {
            try {
                $st = $pdo->prepare('SELECT * FROM accounts WHERE id = ? LIMIT 1');
                $st->execute(array((int)$a['id']));
                $row = $st->fetch();
                if ($row) return $row;
            } catch (Throwable $e) { /* fall through */ }
            return $a;
        }
    }
    return null;
}

function xg_p6_require_account($pdo, $body = null) {
    $a = xg_p6_account($pdo, $body);
    if (!$a) xg_error(401, 'session_expired', 'Please sign in again.');
    if (isset($a['status']) && $a['status'] !== 'active') {
        xg_error(403, 'account_inactive', 'This account is not active.');
    }
    return $a;
}

function xg_p6_rate($key, $limit, $window) {
    if (function_exists('xg_rate_limit')
        && !xg_rate_limit('p6:' . $key . ':' . xg_client_ip(), $limit, $window)) {
        xg_error(429, 'rate_limited', 'Too many requests. Try again shortly.');
    }
}

function xg_p6_privacy_row($pdo, $accountId, $field) {
    $st = $pdo->prepare('SELECT audience, allow_json, deny_json
        FROM privacy_settings WHERE account_id = ? AND field = ? LIMIT 1');
    $st->execute(array((int)$accountId, $field));
    $r = $st->fetch();
    if (!$r) return array('audience' => 'everyone', 'allow' => array(), 'deny' => array());
    $allow = json_decode((string)$r['allow_json'], true);
    $deny = json_decode((string)$r['deny_json'], true);
    return array('audience' => $r['audience'],
        'allow' => is_array($allow) ? $allow : array(),
        'deny' => is_array($deny) ? $deny : array());
}

function xg_p6_channel_row($pdo, $handle, $forUpdate = false) {
    $sql = 'SELECT * FROM channels WHERE handle = ? AND deleted_at IS NULL LIMIT 1'
        . ($forUpdate ? ' FOR UPDATE' : '');
    $st = $pdo->prepare($sql);
    $st->execute(array($handle));
    $r = $st->fetch();
    return $r ? $r : null;
}

function xg_p6_channel_role($pdo, $channelId, $accountId) {
    $st = $pdo->prepare('SELECT role FROM channel_members
        WHERE channel_id = ? AND account_id = ? LIMIT 1');
    $st->execute(array((int)$channelId, (int)$accountId));
    $r = $st->fetch();
    return $r ? $r['role'] : null;
}

function xg_p6_channel_people($pdo, $channelId) {
    $st = $pdo->prepare('SELECT COUNT(*) AS c FROM channel_members WHERE channel_id = ?');
    $st->execute(array((int)$channelId));
    $r = $st->fetch();
    return $r ? (int)$r['c'] : XG_P6_CHANNEL_CAP; // fail closed
}

function xg_p6_channel_public($row, $people, $myRole) {
    return array(
        'handle' => $row['handle'], 'name' => $row['name'],
        'description' => $row['description'],
        'visibility' => $row['visibility'],
        'memberCount' => $people,
        'cap' => XG_P6_CHANNEL_CAP,
        'isFull' => !xg_p6_cap_allows($people),
        'myRole' => $myRole,
        'createdAt' => $row['created_at'],
    );
}

/* ---------- route handler ---------- */

/* Returns true when the route was handled (response already
   sent via xg_json/xg_error, which exit), false to fall
   through to the API's 404. */
function xg_p6_handle($method, $parts) {
    $seg = function ($i) use ($parts) {
        return isset($parts[$i]) ? $parts[$i] : null;
    };
    if ($seg(0) !== 'phase6') return false;
    $pdo = xg_db();
    if (!xg_p6_ensure_schema($pdo)) {
        xg_error(500, 'phase6_unavailable', 'Temporarily unavailable. Try again later.');
    }
    $area = (string)$seg(1);
    $sub = $seg(2);
    $body = ($method === 'POST' || $method === 'DELETE')
        ? xg_input(XG_P6_BODY_MAX) : array();

    /* GET /phase6/health — capability flags, no secrets. */
    if ($method === 'GET' && $area === 'health') {
        xg_json(array('ok' => true, 'channels' => true,
            'business' => true, 'privacy' => true,
            'passkey' => xg_p6_passkey_rp() !== null
                && function_exists('openssl_verify'),
            'channelCap' => XG_P6_CHANNEL_CAP,
            'calls' => false, 'payments' => false));
    }

    /* ================= Channels ================= */

    /* POST /phase6/channels {handle,name,description?,visibility?}
       Creator is owner and first member. Private channels get a
       one-time-shown invite token (hash stored). */
    if ($method === 'POST' && $area === 'channels' && $sub === null) {
        $account = xg_p6_require_account($pdo, $body);
        xg_p6_rate('channel-create', 10, 3600);
        $handle = xg_p6_normalize_handle($body['handle'] ?? '');
        if (xg_p6_handle_reason($handle) !== null) {
            xg_error(400, 'bad_handle', 'Handles are 3-30 characters: letters, numbers, dots and underscores.');
        }
        $name = xg_p6_clean_text($body['name'] ?? '', 80);
        $desc = xg_p6_clean_text($body['description'] ?? '', 500);
        $vis = ($body['visibility'] ?? 'public') === 'private' ? 'private' : 'public';
        if ($name === null || $name === '' || $desc === null) {
            xg_error(400, 'bad_channel', 'Give the channel a name (up to 80 characters).');
        }
        $st = $pdo->prepare('SELECT COUNT(*) AS c FROM channels
            WHERE owner_id = ? AND deleted_at IS NULL');
        $st->execute(array((int)$account['id']));
        if ((int)$st->fetch()['c'] >= XG_P6_CHANNELS_OWNED_MAX) {
            xg_error(403, 'too_many_channels', 'You already own the maximum number of channels.');
        }
        $invite = $vis === 'private' ? bin2hex(random_bytes(24)) : null;
        try {
            $pdo->beginTransaction();
            $st = $pdo->prepare('INSERT INTO channels
                (handle, owner_id, name, description, visibility, invite_hash, follower_count)
                VALUES (?, ?, ?, ?, ?, ?, 1)');
            $st->execute(array($handle, (int)$account['id'], $name, $desc, $vis,
                $invite ? hash('sha256', $invite) : null));
            $cid = (int)$pdo->lastInsertId();
            $st = $pdo->prepare("INSERT INTO channel_members
                (channel_id, account_id, role) VALUES (?, ?, 'owner')");
            $st->execute(array($cid, (int)$account['id']));
            $pdo->commit();
        } catch (Throwable $e) {
            if ($pdo->inTransaction()) $pdo->rollBack();
            xg_error(409, 'handle_taken', 'That channel handle is taken.');
        }
        $row = xg_p6_channel_row($pdo, $handle);
        xg_json(array('ok' => true,
            'channel' => xg_p6_channel_public($row, 1, 'owner'),
            'inviteToken' => $invite), 201);
    }

    /* GET /phase6/channels?query=&cursor= — public discovery.
       Private channels never list. Cursor = last handle. */
    if ($method === 'GET' && $area === 'channels' && $sub === null) {
        xg_p6_rate('channel-list', 60, 60);
        $q = isset($_GET['query']) && is_string($_GET['query'])
            ? substr(trim($_GET['query']), 0, 60) : '';
        $cursor = isset($_GET['cursor']) && is_string($_GET['cursor'])
            ? xg_p6_normalize_handle($_GET['cursor']) : '';
        $sql = "SELECT c.*, (SELECT COUNT(*) FROM channel_members m
                    WHERE m.channel_id = c.id) AS people
                FROM channels c
                WHERE c.visibility = 'public' AND c.deleted_at IS NULL";
        $args = array();
        if ($q !== '') {
            $sql .= ' AND (c.handle LIKE ? OR c.name LIKE ?)';
            $like = '%' . str_replace(array('%', '_', '!'), array('!%', '!_', '!!'), $q) . '%';
            $sql .= " ESCAPE '!'";
            $args[] = $like; $args[] = $like;
        }
        if ($cursor !== '') { $sql .= ' AND c.handle > ?'; $args[] = $cursor; }
        $sql .= ' ORDER BY c.handle ASC LIMIT 31';
        $st = $pdo->prepare($sql);
        $st->execute($args);
        $rows = $st->fetchAll();
        $more = count($rows) > 30;
        if ($more) array_pop($rows);
        $out = array();
        foreach ($rows as $r) $out[] = xg_p6_channel_public($r, (int)$r['people'], null);
        xg_json(array('ok' => true, 'channels' => $out,
            'nextCursor' => $more && $out ? $out[count($out) - 1]['handle'] : null));
    }

    /* Channel-scoped routes: /phase6/channels/{handle}[/action] */
    if ($area === 'channels' && $sub !== null) {
        $handle = xg_p6_normalize_handle($sub);
        $action = $seg(3);
        $account = xg_p6_account($pdo, $body);

        /* GET one channel. Private: members only (404 to others,
           so existence is not confirmed). */
        if ($method === 'GET' && $action === null) {
            $row = xg_p6_channel_row($pdo, $handle);
            if (!$row) xg_error(404, 'not_found', 'Channel not found.');
            $role = $account ? xg_p6_channel_role($pdo, $row['id'], $account['id']) : null;
            if ($row['visibility'] === 'private' && $role === null) {
                xg_error(404, 'not_found', 'Channel not found.');
            }
            xg_json(array('ok' => true, 'channel' => xg_p6_channel_public(
                $row, xg_p6_channel_people($pdo, $row['id']), $role)));
        }

        /* POST .../follow {inviteToken?} — transactional cap. */
        if ($method === 'POST' && $action === 'follow') {
            $account = xg_p6_require_account($pdo, $body);
            xg_p6_rate('channel-follow', 30, 3600);
            try {
                $pdo->beginTransaction();
                $row = xg_p6_channel_row($pdo, $handle, true);
                if (!$row) { $pdo->rollBack(); xg_error(404, 'not_found', 'Channel not found.'); }
                $role = xg_p6_channel_role($pdo, $row['id'], $account['id']);
                if ($role !== null) { // already in: never locked out
                    $people = xg_p6_channel_people($pdo, $row['id']);
                    $pdo->commit();
                    xg_json(array('ok' => true, 'alreadyFollowing' => true,
                        'channel' => xg_p6_channel_public($row, $people, $role)));
                }
                if ($row['visibility'] === 'private') {
                    $tok = isset($body['inviteToken']) && is_string($body['inviteToken'])
                        ? $body['inviteToken'] : '';
                    if (!$row['invite_hash'] || $tok === ''
                        || !hash_equals((string)$row['invite_hash'], hash('sha256', $tok))) {
                        $pdo->rollBack();
                        xg_error(404, 'not_found', 'Channel not found.');
                    }
                }
                $people = xg_p6_channel_people($pdo, $row['id']);
                if (!xg_p6_cap_allows($people)) {
                    $pdo->rollBack();
                    xg_json(array('ok' => false, 'error' => 'channel_full',
                        'message' => 'This channel is full',
                        'memberCount' => $people, 'cap' => XG_P6_CHANNEL_CAP), 403);
                }
                $st = $pdo->prepare("INSERT INTO channel_members
                    (channel_id, account_id, role) VALUES (?, ?, 'follower')");
                $st->execute(array((int)$row['id'], (int)$account['id']));
                $st = $pdo->prepare('UPDATE channels SET follower_count = follower_count + 1 WHERE id = ?');
                $st->execute(array((int)$row['id']));
                $pdo->commit();
                xg_json(array('ok' => true, 'channel' => xg_p6_channel_public(
                    $row, $people + 1, 'follower')));
            } catch (Throwable $e) {
                if ($pdo->inTransaction()) $pdo->rollBack();
                throw $e;
            }
        }

        /* POST .../unfollow — owner cannot unfollow own channel. */
        if ($method === 'POST' && $action === 'unfollow') {
            $account = xg_p6_require_account($pdo, $body);
            $row = xg_p6_channel_row($pdo, $handle);
            if (!$row) xg_error(404, 'not_found', 'Channel not found.');
            $role = xg_p6_channel_role($pdo, $row['id'], $account['id']);
            if ($role === 'owner') {
                xg_error(403, 'owner_cannot_leave', 'Transfer ownership or delete the channel first.');
            }
            if ($role !== null) {
                $pdo->beginTransaction();
                $st = $pdo->prepare('DELETE FROM channel_members WHERE channel_id = ? AND account_id = ?');
                $st->execute(array((int)$row['id'], (int)$account['id']));
                $st = $pdo->prepare('UPDATE channels SET follower_count = GREATEST(follower_count - 1, 0) WHERE id = ?');
                $st->execute(array((int)$row['id']));
                $pdo->commit();
            }
            xg_json(array('ok' => true));
        }

        /* POST .../admins {username, role: admin|follower}
           Owner only. Promoting never grows the cap count (the
           person must already follow); admin seats are capped. */
        if ($method === 'POST' && $action === 'admins') {
            $account = xg_p6_require_account($pdo, $body);
            $row = xg_p6_channel_row($pdo, $handle);
            if (!$row) xg_error(404, 'not_found', 'Channel not found.');
            if (xg_p6_channel_role($pdo, $row['id'], $account['id']) !== 'owner') {
                xg_error(403, 'forbidden', 'Only the channel owner can change admins.');
            }
            $targetName = xg_p6_normalize_handle($body['username'] ?? '');
            $newRole = ($body['role'] ?? '') === 'admin' ? 'admin' : 'follower';
            $st = $pdo->prepare('SELECT id FROM accounts WHERE username = ? LIMIT 1');
            $st->execute(array($targetName));
            $target = $st->fetch();
            if (!$target) xg_error(404, 'user_not_found', 'That user was not found.');
            $targetRole = xg_p6_channel_role($pdo, $row['id'], $target['id']);
            if ($targetRole === null) xg_error(400, 'not_follower', 'Admins must follow the channel first.');
            if ($targetRole === 'owner') xg_error(400, 'owner_immutable', 'The owner role cannot be changed here.');
            if ($newRole === 'admin' && $targetRole !== 'admin') {
                $st = $pdo->prepare("SELECT COUNT(*) AS c FROM channel_members
                    WHERE channel_id = ? AND role = 'admin'");
                $st->execute(array((int)$row['id']));
                if ((int)$st->fetch()['c'] >= XG_P6_CHANNEL_ADMINS_MAX) {
                    xg_error(403, 'too_many_admins', 'This channel already has the maximum number of admins.');
                }
            }
            $st = $pdo->prepare('UPDATE channel_members SET role = ?
                WHERE channel_id = ? AND account_id = ?');
            $st->execute(array($newRole, (int)$row['id'], (int)$target['id']));
            xg_json(array('ok' => true, 'username' => $targetName, 'role' => $newRole));
        }

        /* POST .../posts {clientMsgId, kind, envelope}
           Owner/admin only. Envelope is opaque E2EE bytes
           (base64), idempotent on clientMsgId. */
        if ($method === 'POST' && $action === 'posts' && $seg(4) === null) {
            $account = xg_p6_require_account($pdo, $body);
            xg_p6_rate('channel-post', 60, 3600);
            $row = xg_p6_channel_row($pdo, $handle);
            if (!$row) xg_error(404, 'not_found', 'Channel not found.');
            $role = xg_p6_channel_role($pdo, $row['id'], $account['id']);
            if ($role !== 'owner' && $role !== 'admin') {
                xg_error(403, 'forbidden', 'Only channel admins can post.');
            }
            $kind = in_array($body['kind'] ?? '', array('text', 'media', 'poll'), true)
                ? $body['kind'] : null;
            $msgId = isset($body['clientMsgId']) && is_string($body['clientMsgId'])
                && preg_match('/^[A-Za-z0-9_-]{8,64}$/', $body['clientMsgId'])
                ? $body['clientMsgId'] : null;
            $env = isset($body['envelope']) && is_string($body['envelope'])
                ? $body['envelope'] : '';
            if ($kind === null || $msgId === null || $env === ''
                || strlen($env) > XG_P6_POST_ENVELOPE_MAX
                || base64_decode($env, true) === false) {
                xg_error(400, 'bad_post', 'That post could not be accepted.');
            }
            $st = $pdo->prepare('INSERT INTO channel_posts
                (channel_id, author_id, client_msg_id, kind, envelope)
                VALUES (?, ?, ?, ?, ?)
                ON DUPLICATE KEY UPDATE id = id');
            $st->execute(array((int)$row['id'], (int)$account['id'], $msgId, $kind, $env));
            $st = $pdo->prepare('SELECT id, created_at FROM channel_posts
                WHERE channel_id = ? AND client_msg_id = ? LIMIT 1');
            $st->execute(array((int)$row['id'], $msgId));
            $post = $st->fetch();
            xg_json(array('ok' => true, 'postId' => (int)$post['id'],
                'createdAt' => $post['created_at']), 201);
        }

        /* GET .../posts?before=<id> — members only (public
           channels: follow first, so key distribution has a
           defined audience). Page size 50, newest first. */
        if ($method === 'GET' && $action === 'posts') {
            $account = xg_p6_require_account($pdo, $body);
            $row = xg_p6_channel_row($pdo, $handle);
            if (!$row) xg_error(404, 'not_found', 'Channel not found.');
            if (xg_p6_channel_role($pdo, $row['id'], $account['id']) === null) {
                xg_error(403, 'not_follower', 'Follow this channel to see its posts.');
            }
            $before = isset($_GET['before']) ? (int)$_GET['before'] : 0;
            $sql = 'SELECT p.id, p.kind, p.envelope, p.created_at, a.username AS author
                    FROM channel_posts p JOIN accounts a ON a.id = p.author_id
                    WHERE p.channel_id = ? AND p.deleted_at IS NULL';
            $args = array((int)$row['id']);
            if ($before > 0) { $sql .= ' AND p.id < ?'; $args[] = $before; }
            $sql .= ' ORDER BY p.id DESC LIMIT 51';
            $st = $pdo->prepare($sql);
            $st->execute($args);
            $rows = $st->fetchAll();
            $more = count($rows) > 50;
            if ($more) array_pop($rows);
            $out = array();
            foreach ($rows as $r) {
                $out[] = array('postId' => (int)$r['id'], 'kind' => $r['kind'],
                    'envelope' => $r['envelope'], 'author' => $r['author'],
                    'createdAt' => $r['created_at']);
            }
            xg_json(array('ok' => true, 'posts' => $out,
                'nextBefore' => $more && $out ? $out[count($out) - 1]['postId'] : null));
        }

        /* POST .../posts/delete {postId} — author or owner. */
        if ($method === 'POST' && $action === 'posts' && $seg(4) === 'delete') {
            $account = xg_p6_require_account($pdo, $body);
            $row = xg_p6_channel_row($pdo, $handle);
            if (!$row) xg_error(404, 'not_found', 'Channel not found.');
            $role = xg_p6_channel_role($pdo, $row['id'], $account['id']);
            $st = $pdo->prepare('SELECT author_id FROM channel_posts
                WHERE id = ? AND channel_id = ? AND deleted_at IS NULL LIMIT 1');
            $st->execute(array((int)($body['postId'] ?? 0), (int)$row['id']));
            $post = $st->fetch();
            if (!$post) xg_error(404, 'not_found', 'Post not found.');
            if ($role !== 'owner' && (int)$post['author_id'] !== (int)$account['id']) {
                xg_error(403, 'forbidden', 'You cannot delete this post.');
            }
            $st = $pdo->prepare('UPDATE channel_posts SET deleted_at = NOW(), envelope = \'\'
                WHERE id = ?');
            $st->execute(array((int)$body['postId']));
            xg_json(array('ok' => true));
        }

        /* POST .../report {postId?, reason} — any follower. */
        if ($method === 'POST' && $action === 'report') {
            $account = xg_p6_require_account($pdo, $body);
            xg_p6_rate('channel-report', 10, 3600);
            $row = xg_p6_channel_row($pdo, $handle);
            if (!$row) xg_error(404, 'not_found', 'Channel not found.');
            if (xg_p6_channel_role($pdo, $row['id'], $account['id']) === null) {
                xg_error(403, 'not_follower', 'Follow this channel to report it.');
            }
            $reason = xg_p6_clean_text($body['reason'] ?? '', 40);
            if ($reason === null || $reason === '') xg_error(400, 'bad_reason', 'Pick a reason.');
            $st = $pdo->prepare('INSERT INTO channel_reports
                (channel_id, post_id, reporter_id, reason) VALUES (?, ?, ?, ?)');
            $st->execute(array((int)$row['id'],
                isset($body['postId']) ? (int)$body['postId'] : null,
                (int)$account['id'], $reason));
            xg_json(array('ok' => true), 201);
        }

        /* DELETE /phase6/channels/{handle} — owner only, soft
           delete; handle stays reserved (no impersonation swap). */
        if ($method === 'DELETE' && $action === null) {
            $account = xg_p6_require_account($pdo, $body);
            $row = xg_p6_channel_row($pdo, $handle);
            if (!$row) xg_error(404, 'not_found', 'Channel not found.');
            if ((int)$row['owner_id'] !== (int)$account['id']) {
                xg_error(403, 'forbidden', 'Only the owner can delete this channel.');
            }
            $st = $pdo->prepare('UPDATE channels SET deleted_at = NOW() WHERE id = ?');
            $st->execute(array((int)$row['id']));
            xg_json(array('ok' => true));
        }
        xg_error(404, 'not_found', 'Not found.');
    }

    /* ================= Business profile + catalog =================
       Display only. No payments, checkout, orders or cart —
       payment-shaped fields are rejected, price is a label. */

    if ($area === 'business') {
        /* GET /phase6/business/{username} — public read. */
        if ($method === 'GET' && $sub !== null && $seg(3) === null) {
            $name = xg_p6_normalize_handle($sub);
            $st = $pdo->prepare('SELECT a.id, a.username, b.* FROM accounts a
                JOIN business_profiles b ON b.account_id = a.id
                WHERE a.username = ? LIMIT 1');
            $st->execute(array($name));
            $r = $st->fetch();
            $viewer = xg_p6_account($pdo, $body);
            $isSelf = $viewer && $r && (int)$viewer['id'] === (int)$r['id'];
            if (!$r || ($r['visibility'] !== 'public' && !$isSelf)) {
                xg_error(404, 'not_found', 'Business profile not found.');
            }
            $st = $pdo->prepare('SELECT id, name, description, price_label, image_ref
                FROM catalog_items WHERE account_id = ?
                ORDER BY sort_order ASC, id ASC LIMIT ?');
            $st->bindValue(1, (int)$r['id'], PDO::PARAM_INT);
            $st->bindValue(2, XG_P6_CATALOG_MAX, PDO::PARAM_INT);
            $st->execute();
            $items = array();
            foreach ($st->fetchAll() as $i) {
                $items[] = array('itemId' => (int)$i['id'], 'name' => $i['name'],
                    'description' => $i['description'],
                    'priceLabel' => $i['price_label'], 'imageRef' => $i['image_ref']);
            }
            xg_json(array('ok' => true, 'business' => array(
                'username' => $r['username'], 'category' => $r['category'],
                'description' => $r['description'], 'address' => $r['address'],
                'website' => $r['website'], 'email' => $r['email'],
                'hours' => $r['hours_json'] ? json_decode($r['hours_json'], true) : null,
                'greeting' => $r['greeting'], 'awayMessage' => $r['away_message'],
                'catalog' => $items)));
        }

        /* POST /phase6/business — upsert own profile. */
        if ($method === 'POST' && $sub === null) {
            $account = xg_p6_require_account($pdo, $body);
            xg_p6_rate('business-write', 30, 3600);
            if (xg_p6_has_payment_fields($body)) {
                xg_error(400, 'payments_not_supported', 'X Group does not take payments. Prices are display labels only.');
            }
            $fields = array(
                'category' => xg_p6_clean_text($body['category'] ?? '', 60),
                'description' => xg_p6_clean_text($body['description'] ?? '', 500),
                'address' => xg_p6_clean_text($body['address'] ?? '', 300),
                'greeting' => xg_p6_clean_text($body['greeting'] ?? '', 500),
                'away_message' => xg_p6_clean_text($body['awayMessage'] ?? '', 500),
            );
            foreach ($fields as $v) {
                if ($v === null) xg_error(400, 'bad_business', 'One of those fields is too long.');
            }
            $website = isset($body['website']) && $body['website'] !== '' ? $body['website'] : '';
            if ($website !== '' && !xg_p6_url_ok($website)) {
                xg_error(400, 'bad_website', 'That website address does not look right.');
            }
            $email = isset($body['email']) ? strtolower(trim((string)$body['email'])) : '';
            if ($email !== '' && filter_var($email, FILTER_VALIDATE_EMAIL) === false) {
                xg_error(400, 'bad_email', 'That email address does not look right.');
            }
            $hours = $body['hours'] ?? null;
            if (!xg_p6_hours_valid($hours)) {
                xg_error(400, 'bad_hours', 'Opening hours must be HH:MM ranges within one day.');
            }
            $vis = ($body['visibility'] ?? 'public') === 'private' ? 'private' : 'public';
            $st = $pdo->prepare('INSERT INTO business_profiles
                (account_id, category, description, address, website, email,
                 hours_json, greeting, away_message, visibility)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON DUPLICATE KEY UPDATE category = VALUES(category),
                    description = VALUES(description), address = VALUES(address),
                    website = VALUES(website), email = VALUES(email),
                    hours_json = VALUES(hours_json), greeting = VALUES(greeting),
                    away_message = VALUES(away_message), visibility = VALUES(visibility)');
            $st->execute(array((int)$account['id'], $fields['category'],
                $fields['description'], $fields['address'], $website, $email,
                $hours === null ? null : json_encode($hours),
                $fields['greeting'], $fields['away_message'], $vis));
            xg_json(array('ok' => true));
        }

        /* POST /phase6/business/catalog {name,description?,
           priceLabel?,imageRef?,sortOrder?} — own items only. */
        if ($method === 'POST' && $sub === 'catalog' && $seg(3) === null) {
            $account = xg_p6_require_account($pdo, $body);
            xg_p6_rate('catalog-write', 60, 3600);
            if (xg_p6_has_payment_fields($body)) {
                xg_error(400, 'payments_not_supported', 'X Group does not take payments. Prices are display labels only.');
            }
            $st = $pdo->prepare('SELECT 1 FROM business_profiles WHERE account_id = ? LIMIT 1');
            $st->execute(array((int)$account['id']));
            if (!$st->fetch()) xg_error(400, 'no_business_profile', 'Create a business profile first.');
            $st = $pdo->prepare('SELECT COUNT(*) AS c FROM catalog_items WHERE account_id = ?');
            $st->execute(array((int)$account['id']));
            if ((int)$st->fetch()['c'] >= XG_P6_CATALOG_MAX) {
                xg_error(403, 'catalog_full', 'Your catalog is full.');
            }
            $name = xg_p6_clean_text($body['name'] ?? '', 120);
            $desc = xg_p6_clean_text($body['description'] ?? '', 500);
            $price = xg_p6_clean_text($body['priceLabel'] ?? '', 40);
            $img = isset($body['imageRef']) && is_string($body['imageRef'])
                && strlen($body['imageRef']) <= 300 ? $body['imageRef'] : '';
            if ($name === null || $name === '' || $desc === null || $price === null) {
                xg_error(400, 'bad_item', 'Give the item a name (up to 120 characters).');
            }
            $st = $pdo->prepare('INSERT INTO catalog_items
                (account_id, name, description, price_label, image_ref, sort_order)
                VALUES (?, ?, ?, ?, ?, ?)');
            $st->execute(array((int)$account['id'], $name, $desc, $price, $img,
                isset($body['sortOrder']) ? (int)$body['sortOrder'] : 0));
            xg_json(array('ok' => true, 'itemId' => (int)$pdo->lastInsertId()), 201);
        }

        /* POST /phase6/business/catalog/delete {itemId} */
        if ($method === 'POST' && $sub === 'catalog' && $seg(3) === 'delete') {
            $account = xg_p6_require_account($pdo, $body);
            $st = $pdo->prepare('DELETE FROM catalog_items WHERE id = ? AND account_id = ?');
            $st->execute(array((int)($body['itemId'] ?? 0), (int)$account['id']));
            xg_json(array('ok' => true, 'deleted' => $st->rowCount() > 0));
        }
        xg_error(404, 'not_found', 'Not found.');
    }

    /* ================= Public profile ================= */

    if ($area === 'profile') {
        /* POST /phase6/profile {displayName?, bio?, links?[]} */
        if ($method === 'POST' && $sub === null) {
            $account = xg_p6_require_account($pdo, $body);
            xg_p6_rate('profile-write', 30, 3600);
            $name = xg_p6_clean_text($body['displayName'] ?? '', 80);
            $bio = xg_p6_clean_text($body['bio'] ?? '', 300);
            if ($name === null || $bio === null) {
                xg_error(400, 'bad_profile', 'Name up to 80 and bio up to 300 characters.');
            }
            $links = array();
            if (isset($body['links'])) {
                if (!is_array($body['links']) || count($body['links']) > 5) {
                    xg_error(400, 'bad_links', 'Up to 5 links.');
                }
                foreach ($body['links'] as $l) {
                    if (!xg_p6_url_ok($l)) xg_error(400, 'bad_links', 'That link does not look right.');
                    $links[] = $l;
                }
            }
            $st = $pdo->prepare('INSERT INTO public_profiles
                (account_id, display_name, bio, links_json) VALUES (?, ?, ?, ?)
                ON DUPLICATE KEY UPDATE display_name = VALUES(display_name),
                    bio = VALUES(bio), links_json = VALUES(links_json)');
            $st->execute(array((int)$account['id'], $name, $bio, json_encode($links)));
            xg_json(array('ok' => true));
        }

        /* GET /phase6/profile/{username} — privacy-filtered:
           bio/photo follow the owner's audience settings. */
        if ($method === 'GET' && $sub !== null) {
            $name = xg_p6_normalize_handle($sub);
            $st = $pdo->prepare('SELECT a.id, a.username, p.display_name, p.bio, p.links_json
                FROM accounts a LEFT JOIN public_profiles p ON p.account_id = a.id
                WHERE a.username = ? LIMIT 1');
            $st->execute(array($name));
            $r = $st->fetch();
            if (!$r) xg_error(404, 'not_found', 'Profile not found.');
            $viewer = xg_p6_account($pdo, $body);
            $isSelf = $viewer && (int)$viewer['id'] === (int)$r['id'];
            $viewerName = $viewer['username'] ?? null;
            $bioPriv = xg_p6_privacy_row($pdo, $r['id'], 'bio');
            $showBio = xg_p6_audience_allows($bioPriv['audience'], $isSelf,
                $viewerName, $bioPriv['allow'], $bioPriv['deny']);
            $photoPriv = xg_p6_privacy_row($pdo, $r['id'], 'profile_photo');
            $showPhoto = xg_p6_audience_allows($photoPriv['audience'], $isSelf,
                $viewerName, $photoPriv['allow'], $photoPriv['deny']);
            $photo = null;
            if ($showPhoto) {
                try {
                    $st = $pdo->prepare('SELECT profile_photo FROM accounts WHERE id = ? LIMIT 1');
                    $st->execute(array((int)$r['id']));
                    $pr = $st->fetch();
                    $photo = $pr ? $pr['profile_photo'] : null;
                } catch (Throwable $e) { $photo = null; }
            }
            xg_json(array('ok' => true, 'profile' => array(
                'username' => $r['username'],
                'displayName' => $r['display_name'] ?? '',
                'bio' => $showBio ? ($r['bio'] ?? '') : null,
                'links' => $showBio && $r['links_json']
                    ? json_decode($r['links_json'], true) : array(),
                'photo' => $photo)));
        }
        xg_error(404, 'not_found', 'Not found.');
    }

    /* ================= Privacy audiences ================= */

    if ($area === 'privacy') {
        /* GET /phase6/privacy — own settings (defaults filled). */
        if ($method === 'GET' && $sub === null) {
            $account = xg_p6_require_account($pdo, $body);
            $out = array();
            foreach (xg_p6_privacy_fields() as $f) {
                $out[$f] = xg_p6_privacy_row($pdo, $account['id'], $f);
            }
            xg_json(array('ok' => true, 'privacy' => $out));
        }
        /* POST /phase6/privacy {field, audience, allow?, deny?}
           allow/deny are username lists (max 100 each). */
        if ($method === 'POST' && $sub === null) {
            $account = xg_p6_require_account($pdo, $body);
            xg_p6_rate('privacy-write', 60, 3600);
            $field = $body['field'] ?? '';
            $audience = $body['audience'] ?? '';
            if (!in_array($field, xg_p6_privacy_fields(), true)
                || !in_array($audience, xg_p6_audiences(), true)) {
                xg_error(400, 'bad_privacy', 'Unknown privacy field or audience.');
            }
            $cleanList = function ($v) {
                if ($v === null) return array();
                if (!is_array($v) || count($v) > 100) return null;
                $out = array();
                foreach ($v as $u) {
                    $u = xg_p6_normalize_handle($u);
                    if (xg_p6_handle_reason($u) !== null && strlen($u) > 20) return null;
                    if ($u !== '' && !in_array($u, $out, true)) $out[] = $u;
                }
                return $out;
            };
            $allow = $cleanList($body['allow'] ?? null);
            $deny = $cleanList($body['deny'] ?? null);
            if ($allow === null || $deny === null) {
                xg_error(400, 'bad_privacy_list', 'Exception lists hold up to 100 usernames.');
            }
            $st = $pdo->prepare('INSERT INTO privacy_settings
                (account_id, field, audience, allow_json, deny_json)
                VALUES (?, ?, ?, ?, ?)
                ON DUPLICATE KEY UPDATE audience = VALUES(audience),
                    allow_json = VALUES(allow_json), deny_json = VALUES(deny_json)');
            $st->execute(array((int)$account['id'], $field, $audience,
                json_encode($allow), json_encode($deny)));
            xg_json(array('ok' => true, 'field' => $field, 'audience' => $audience));
        }
        xg_error(404, 'not_found', 'Not found.');
    }

    /* ================= Sessions (extends auth_phase2) =================
       List/revoke/logout-others already live at
       /auth/v2/sessions*; Phase 6 adds rename only, so there is
       one session implementation, not two. */
    if ($area === 'sessions') {
        if ($method === 'POST' && $sub === 'rename') {
            $account = xg_p6_require_account($pdo, $body);
            $label = xg_p6_clean_text($body['deviceLabel'] ?? '', 80);
            if ($label === null || $label === '') {
                xg_error(400, 'bad_label', 'Give the device a name (up to 80 characters).');
            }
            try {
                $st = $pdo->prepare('UPDATE auth_sessions SET device_label = ?
                    WHERE id = ? AND account_id = ? AND revoked_at IS NULL');
                $st->execute(array($label, (int)($body['sessionId'] ?? 0),
                    (int)$account['id']));
            } catch (Throwable $e) {
                xg_error(503, 'sessions_unavailable', 'Device sessions need the phase-2 sign-in update.');
            }
            xg_json(array('ok' => true, 'renamed' => $st->rowCount() > 0));
        }
        xg_error(404, 'not_found', 'Use /auth/v2/sessions for listing and signing out devices.');
    }

    /* ================= Passkeys (WebAuthn) =================
       Real verification, attestation "none" only (platform
       passkeys). Discoverable credentials: login options carry
       no allow-list, so usernames are never enumerated. Until
       passkey_rp_id/origins are configured in private
       config.php every route answers 503 — never fake success. */

    if ($area === 'passkey') {
        $rp = xg_p6_passkey_rp();
        if ($rp === null || !function_exists('openssl_verify')) {
            xg_error(503, 'passkey_not_configured', 'Passkeys are not set up on the server yet.');
        }
        $issueChallenge = function ($accountId, $purpose) use ($pdo) {
            $challenge = random_bytes(32);
            $st = $pdo->prepare('DELETE FROM passkey_challenges WHERE expires_at <= NOW()');
            $st->execute();
            $st = $pdo->prepare('INSERT INTO passkey_challenges
                (challenge_hash, account_id, purpose, expires_at)
                VALUES (?, ?, ?, DATE_ADD(NOW(), INTERVAL ? SECOND))');
            $st->execute(array(hash('sha256', $challenge), $accountId,
                $purpose, XG_P6_PASSKEY_CHALLENGE_TTL));
            return xg_p6_b64url_encode($challenge);
        };
        $consumeChallenge = function ($challengeB64url, $purpose) use ($pdo) {
            $raw = xg_p6_b64url_decode($challengeB64url);
            if ($raw === null || strlen($raw) !== 32) return null;
            $hash = hash('sha256', $raw);
            $st = $pdo->prepare('SELECT account_id FROM passkey_challenges
                WHERE challenge_hash = ? AND purpose = ? AND expires_at > NOW() LIMIT 1');
            $st->execute(array($hash, $purpose));
            $row = $st->fetch();
            if (!$row) return null;
            $del = $pdo->prepare('DELETE FROM passkey_challenges WHERE challenge_hash = ?');
            $del->execute(array($hash)); // single use, even on later failure
            return $row;
        };

        /* POST /phase6/passkey/register/options (signed in) */
        if ($method === 'POST' && $sub === 'register' && $seg(3) === 'options') {
            $account = xg_p6_require_account($pdo, $body);
            xg_p6_rate('passkey-options', 20, 3600);
            $challenge = $issueChallenge((int)$account['id'], 'register');
            $st = $pdo->prepare('SELECT credential_id FROM passkey_credentials WHERE account_id = ?');
            $st->execute(array((int)$account['id']));
            $exclude = array();
            foreach ($st->fetchAll() as $r) {
                $exclude[] = array('type' => 'public-key',
                    'id' => xg_p6_b64url_encode($r['credential_id']));
            }
            xg_json(array('ok' => true, 'publicKey' => array(
                'challenge' => $challenge,
                'rp' => array('id' => $rp['rpId'], 'name' => 'X Group'),
                'user' => array(
                    'id' => xg_p6_b64url_encode(hash('sha256',
                        'xg-user:' . (int)$account['id'], true)),
                    'name' => $account['username'] ?? '',
                    'displayName' => $account['username'] ?? ''),
                'pubKeyCredParams' => array(
                    array('type' => 'public-key', 'alg' => -7),
                    array('type' => 'public-key', 'alg' => -257)),
                'authenticatorSelection' => array(
                    'residentKey' => 'required',
                    'userVerification' => 'required'),
                'attestation' => 'none',
                'excludeCredentials' => $exclude,
                'timeout' => XG_P6_PASSKEY_CHALLENGE_TTL * 1000)));
        }

        /* POST /phase6/passkey/register/verify
           {credentialId, clientDataJSON, attestationObject, label?}
           (base64url fields; signed in as the same account). */
        if ($method === 'POST' && $sub === 'register' && $seg(3) === 'verify') {
            $account = xg_p6_require_account($pdo, $body);
            xg_p6_rate('passkey-verify', 20, 3600);
            $clientData = xg_p6_b64url_decode($body['clientDataJSON'] ?? '');
            $attObj = xg_p6_b64url_decode($body['attestationObject'] ?? '');
            $credId = xg_p6_b64url_decode($body['credentialId'] ?? '');
            if ($clientData === null || $attObj === null || $credId === null) {
                xg_error(400, 'bad_passkey', 'That passkey response could not be read.');
            }
            $cd = json_decode($clientData, true);
            $challengeRow = is_array($cd) && isset($cd['challenge'])
                ? $consumeChallenge($cd['challenge'], 'register') : null;
            if (!$challengeRow
                || (int)$challengeRow['account_id'] !== (int)$account['id']
                || !xg_p6_client_data_ok($clientData, 'webauthn.create',
                    $cd['challenge'], $rp['origins'])) {
                xg_error(400, 'bad_passkey', 'That passkey response did not verify.');
            }
            $offset = 0;
            $att = xg_p6_cbor_decode($attObj, $offset);
            if (!is_array($att) || ($att['fmt'] ?? '') !== 'none'
                || !isset($att['authData']['__bytes'])) {
                xg_error(400, 'bad_passkey', 'Only platform passkeys (attestation none) are supported.');
            }
            $auth = xg_p6_parse_auth_data($att['authData']['__bytes'], true);
            if (!$auth || !$auth['userPresent'] || !$auth['userVerified']
                || !hash_equals(hash('sha256', $rp['rpId'], true), $auth['rpIdHash'])
                || !hash_equals($credId, (string)$auth['credentialId'])) {
                xg_error(400, 'bad_passkey', 'That passkey response did not verify.');
            }
            $pem = xg_p6_cose_ec2_pem($auth['coseKey']);
            $alg = -7;
            if ($pem === null) { $pem = xg_p6_cose_rsa_pem($auth['coseKey']); $alg = -257; }
            if ($pem === null) xg_error(400, 'bad_passkey', 'That passkey type is not supported.');
            $label = xg_p6_clean_text($body['label'] ?? 'Passkey', 80);
            try {
                $st = $pdo->prepare('INSERT INTO passkey_credentials
                    (account_id, credential_id, credential_id_hash,
                     public_key_pem, alg, sign_count, label)
                    VALUES (?, ?, ?, ?, ?, ?, ?)');
                $st->execute(array((int)$account['id'], $credId,
                    hash('sha256', $credId), $pem, $alg,
                    $auth['signCount'], $label ?: 'Passkey'));
            } catch (Throwable $e) {
                xg_error(409, 'passkey_exists', 'That passkey is already registered.');
            }
            xg_json(array('ok' => true, 'passkeyId' => (int)$pdo->lastInsertId()), 201);
        }

        /* POST /phase6/passkey/login/options — discoverable
           credentials only; no username, no enumeration. */
        if ($method === 'POST' && $sub === 'login' && $seg(3) === 'options') {
            xg_p6_rate('passkey-login-options', 30, 3600);
            $challenge = $issueChallenge(null, 'login');
            xg_json(array('ok' => true, 'publicKey' => array(
                'challenge' => $challenge,
                'rpId' => $rp['rpId'],
                'allowCredentials' => array(),
                'userVerification' => 'required',
                'timeout' => XG_P6_PASSKEY_CHALLENGE_TTL * 1000)));
        }

        /* POST /phase6/passkey/login/verify
           {credentialId, clientDataJSON, authenticatorData,
            signature, deviceLabel?, platform?, deviceId?}
           Mints a normal session on success. */
        if ($method === 'POST' && $sub === 'login' && $seg(3) === 'verify') {
            xg_p6_rate('passkey-login', 30, 3600);
            $clientData = xg_p6_b64url_decode($body['clientDataJSON'] ?? '');
            $authData = xg_p6_b64url_decode($body['authenticatorData'] ?? '');
            $signature = xg_p6_b64url_decode($body['signature'] ?? '');
            $credId = xg_p6_b64url_decode($body['credentialId'] ?? '');
            if ($clientData === null || $authData === null
                || $signature === null || $credId === null) {
                xg_error(400, 'bad_passkey', 'That passkey response could not be read.');
            }
            $cd = json_decode($clientData, true);
            $challengeRow = is_array($cd) && isset($cd['challenge'])
                ? $consumeChallenge($cd['challenge'], 'login') : null;
            if (!$challengeRow
                || !xg_p6_client_data_ok($clientData, 'webauthn.get',
                    $cd['challenge'], $rp['origins'])) {
                xg_error(400, 'bad_passkey', 'That passkey sign-in did not verify.');
            }
            $st = $pdo->prepare('SELECT * FROM passkey_credentials
                WHERE credential_id_hash = ? LIMIT 1');
            $st->execute(array(hash('sha256', $credId)));
            $cred = $st->fetch();
            if (!$cred || !hash_equals((string)$cred['credential_id'], $credId)) {
                xg_error(401, 'bad_passkey', 'That passkey sign-in did not verify.');
            }
            $auth = xg_p6_parse_auth_data($authData, false);
            if (!$auth || !$auth['userPresent'] || !$auth['userVerified']
                || !hash_equals(hash('sha256', $rp['rpId'], true), $auth['rpIdHash'])
                || !xg_p6_sign_count_ok((int)$cred['sign_count'], $auth['signCount'])) {
                xg_error(401, 'bad_passkey', 'That passkey sign-in did not verify.');
            }
            $signed = $authData . hash('sha256', $clientData, true);
            $verified = openssl_verify($signed, $signature,
                $cred['public_key_pem'], OPENSSL_ALGO_SHA256);
            if ($verified !== 1) {
                xg_error(401, 'bad_passkey', 'That passkey sign-in did not verify.');
            }
            $st = $pdo->prepare('SELECT * FROM accounts WHERE id = ? LIMIT 1');
            $st->execute(array((int)$cred['account_id']));
            $account = $st->fetch();
            if (!$account || (isset($account['status'])
                && $account['status'] !== 'active')) {
                xg_error(403, 'account_inactive', 'This account is not active.');
            }
            $st = $pdo->prepare('UPDATE passkey_credentials
                SET sign_count = ?, last_used_at = NOW() WHERE id = ?');
            $st->execute(array($auth['signCount'], (int)$cred['id']));
            if (function_exists('xg_auth2_mint_session')
                && function_exists('xg_auth2_session_response')) {
                $session = xg_auth2_mint_session($pdo, $account, $body);
                xg_json(xg_auth2_session_response($pdo, $account, $session));
            }
            if (function_exists('xg_mint_token')) {
                $token = xg_mint_token((int)$account['id'],
                    isset($body['deviceId']) && is_string($body['deviceId'])
                        ? substr($body['deviceId'], 0, 128) : null, null);
                if ($token) {
                    xg_json(array('ok' => true,
                        'username' => $account['username'], 'token' => $token));
                }
            }
            xg_error(503, 'sessions_unavailable', 'Sign-in sessions are not available yet.');
        }

        /* GET /phase6/passkey — own credentials (no key material
           beyond id/label/dates). */
        if ($method === 'GET' && $sub === null) {
            $account = xg_p6_require_account($pdo, $body);
            $st = $pdo->prepare('SELECT id, label, alg, created_at, last_used_at
                FROM passkey_credentials WHERE account_id = ? ORDER BY id ASC');
            $st->execute(array((int)$account['id']));
            $out = array();
            foreach ($st->fetchAll() as $r) {
                $out[] = array('passkeyId' => (int)$r['id'], 'label' => $r['label'],
                    'alg' => (int)$r['alg'], 'createdAt' => $r['created_at'],
                    'lastUsedAt' => $r['last_used_at']);
            }
            xg_json(array('ok' => true, 'passkeys' => $out));
        }

        /* POST /phase6/passkey/delete {passkeyId} — own only.
           Refuses to remove the last sign-in method when the
           account has no password (Google-only + passkey). */
        if ($method === 'POST' && $sub === 'delete') {
            $account = xg_p6_require_account($pdo, $body);
            $st = $pdo->prepare('SELECT COUNT(*) AS c FROM passkey_credentials
                WHERE account_id = ?');
            $st->execute(array((int)$account['id']));
            $count = (int)$st->fetch()['c'];
            $hasPassword = !empty($account['password_hash']);
            if ($count <= 1 && !$hasPassword) {
                xg_error(403, 'last_signin_method', 'Set a password before removing your only passkey.');
            }
            $st = $pdo->prepare('DELETE FROM passkey_credentials
                WHERE id = ? AND account_id = ?');
            $st->execute(array((int)($body['passkeyId'] ?? 0), (int)$account['id']));
            xg_json(array('ok' => true, 'deleted' => $st->rowCount() > 0));
        }
        xg_error(404, 'not_found', 'Not found.');
    }

    return false;
}
