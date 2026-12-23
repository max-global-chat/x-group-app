<?php
/* X Group — Firebase Cloud Messaging wake-up push (fcm.php).
 *
 * Design (Signal/WhatsApp model, docs/FCM.md in x-group-app):
 * the server sends a DATA-ONLY FCM message {room, kind:"wake"} —
 * never message text, never sender name, never a preview, never
 * a notification payload. Google learns only that a device woke.
 * On wake the phone pulls ciphertext from this server, decrypts
 * on-device, and posts the local notification itself.
 *
 * Registration (POST /api/push/register-device in api.php):
 * {token, targetKind, deviceId, platform, rooms[], muted[],
 * pub?, proof?}. TARGET KINDS: `token` in the body is the wake
 * target identifier, and targetKind says what it IS — `fid`
 * (Firebase Installation ID, from the client's register()/
 * onRegistered) or `token` (legacy registration token, from
 * getToken()/onTokenRefresh). The wake payload must use the
 * matching HTTP v1 field (message.fid vs message.token);
 * sending an FID as message.token was the closed-app wake
 * bug (diagnostics said registered, FCM rejected the wake,
 * the row was then deleted as dead). Old clients that send
 * no targetKind are inferred by shape (see
 * xg_fcm_target_kind) so their FID rows heal on deploy.
 * The pubkey is stored ONLY with a valid signed proof (same
 * model as Web Push subscribe): kind-1 event, tag c=fcmreg,
 * fresh within 5 minutes, content binds pub + sha256(token) +
 * sha256(interest JSON). Without a proof the device keeps
 * room-interest wake-ups but can never claim a pubkey for
 * first-contact DM matching. A present-but-invalid proof is a
 * 403, never a downgrade.
 *
 * Config (config.php, server only, never committed):
 *   'fcm_service_account_file' => '/home/USER/private/fcm.json'
 *       (preferred: OUTSIDE public_html), or
 *   'fcm_service_account_json' => '{...}' (inline fallback),
 *   'fcm_project_id' => '...' (optional; read from the JSON).
 * Without config every function here is a no-op and /health
 * reports fcm:false — the API runs exactly as before.
 *
 * Tables are created opportunistically (CREATE TABLE IF NOT
 * EXISTS, like xg_meta) so deploying is upload-only;
 * schema-fcm.sql is the same DDL for the record.
 */

function xg_fcm_service_account() {
    static $sa = null;
    static $tried = false;
    if ($tried) return $sa;
    $tried = true;
    try {
        $c = xg_config_try();
        if (!is_array($c)) return null;
        $raw = null;
        $file = $c['fcm_service_account_file'] ?? null;
        if (is_string($file) && $file !== '' && is_file($file)) {
            $raw = file_get_contents($file);
        } elseif (isset($c['fcm_service_account_json'])
            && is_string($c['fcm_service_account_json'])
            && $c['fcm_service_account_json'] !== '') {
            $raw = $c['fcm_service_account_json'];
        }
        if (!is_string($raw) || $raw === '') return null;
        $decoded = json_decode($raw, true);
        if (!is_array($decoded)
            || !is_string($decoded['client_email'] ?? null)
            || !is_string($decoded['private_key'] ?? null)) {
            error_log('x-group api: fcm service account JSON is malformed');
            return null;
        }
        $project = $c['fcm_project_id'] ?? ($decoded['project_id'] ?? null);
        if (!is_string($project) || $project === ''
            || preg_match('/^[A-Za-z0-9._-]{1,64}$/', $project) !== 1) {
            error_log('x-group api: fcm project id missing/invalid');
            return null;
        }
        $sa = array(
            'client_email' => $decoded['client_email'],
            'private_key' => $decoded['private_key'],
            'project_id' => $project,
        );
    } catch (Throwable $e) {
        error_log('x-group api: fcm config load failed: ' . $e->getMessage());
        $sa = null;
    }
    return $sa;
}

/* /health flag: config present + curl/openssl available.
   DB-safe, never throws. */
function xg_fcm_configured() {
    try {
        return xg_fcm_service_account() !== null
            && function_exists('curl_init')
            && function_exists('openssl_sign');
    } catch (Throwable $e) {
        return false;
    }
}

function xg_fcm_ensure_tables($pdo) {
    static $done = false;
    if ($done) return true;
    try {
        $pdo->exec("CREATE TABLE IF NOT EXISTS fcm_devices (
            token_hash CHAR(64) NOT NULL,
            token TEXT NOT NULL,
            target_kind VARCHAR(8) NOT NULL DEFAULT 'token',
            device_id VARCHAR(128) NULL,
            pubkey CHAR(64) NULL,
            platform VARCHAR(16) NOT NULL DEFAULT 'android',
            created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            updated_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            last_used_at DATETIME NULL,
            PRIMARY KEY (token_hash),
            KEY idx_pubkey (pubkey),
            KEY idx_device (device_id)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $pdo->exec("CREATE TABLE IF NOT EXISTS fcm_device_rooms (
            token_hash CHAR(64) NOT NULL,
            room VARCHAR(128) NOT NULL,
            PRIMARY KEY (token_hash, room),
            KEY idx_room (room)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        /* Transient wake failures retry from here (cron drain):
           a 5xx/quota/access-token failure on the immediate
           wake must not lose the closed-app alert until the
           next message. One row per (device, room): collapse. */
        $pdo->exec("CREATE TABLE IF NOT EXISTS fcm_wake_queue (
            token_hash CHAR(64) NOT NULL,
            room VARCHAR(128) NOT NULL,
            message_id VARCHAR(128) NULL,
            attempts INT NOT NULL DEFAULT 0,
            next_attempt_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            PRIMARY KEY (token_hash, room),
            KEY idx_due (next_attempt_at)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        /* Existing installs predate target_kind: add it once.
           Rows already stored keep the 'token' default; an
           FID-shaped value among them is still sent as fid
           (xg_fcm_wake_payload infers), and the next client
           registration rewrites the kind explicitly. */
        try {
            $col = $pdo->query("SELECT COUNT(*) AS c FROM information_schema.COLUMNS
                WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'fcm_devices'
                  AND COLUMN_NAME = 'target_kind'");
            $row = $col ? $col->fetch() : null;
            if (!$row || (int)$row['c'] === 0) {
                $pdo->exec("ALTER TABLE fcm_devices
                    ADD COLUMN target_kind VARCHAR(8) NOT NULL DEFAULT 'token'");
            }
        } catch (Throwable $e) {
            error_log('x-group api: fcm target_kind ensure failed: ' . $e->getMessage());
        }
        $done = true;
        return true;
    } catch (Throwable $e) {
        error_log('x-group api: fcm table ensure failed: ' . $e->getMessage());
        return false;
    }
}

/* Signed registration proof -> verified pubkey. Mirrors
   xg_push_subscribe_proof (api.php) for the FCM token. */
function xg_fcm_register_proof($body, $token, $rooms, $muted, $platform, $deviceId) {
    $proof = $body['proof'] ?? null;
    if (!is_array($proof)) xg_error(403, 'bad_proof', 'proof event is malformed');
    if (($proof['kind'] ?? null) !== 1 || !xg_valid_pubkey($proof['pubkey'] ?? '')
        || !xg_valid_hex64($proof['id'] ?? '') || !xg_valid_hex128($proof['sig'] ?? '')) {
        xg_error(403, 'bad_proof', 'proof event is malformed');
    }
    $created = $proof['created_at'] ?? null;
    if (!xg_proof_fresh($created)) xg_error(403, 'stale_proof', 'proof is not fresh');
    $chanOk = false;
    if (is_array($proof['tags'] ?? null)) {
        foreach ($proof['tags'] as $t) {
            if (is_array($t) && ($t[0] ?? '') === 'c' && ($t[1] ?? '') === 'fcmreg') $chanOk = true;
        }
    }
    if (!$chanOk) xg_error(403, 'bad_proof', 'proof tags do not bind fcm register');
    /* Dedupe before hashing: the client signs its unique sorted
       interest; a duplicated room in the raw body must not make
       an otherwise valid proof fail the interest hash. */
    $sortedRooms = array_values(array_unique($rooms)); sort($sortedRooms, SORT_STRING);
    $sortedMuted = array_values(array_unique($muted)); sort($sortedMuted, SORT_STRING);
    $interest = json_encode(array(
        'rooms' => $sortedRooms,
        'muted' => $sortedMuted,
        'platform' => $platform,
        'deviceId' => $deviceId ?? '',
    ), JSON_UNESCAPED_SLASHES);
    $content = (isset($proof['content']) && is_string($proof['content']) && strlen($proof['content']) <= 1024)
        ? json_decode($proof['content'], true) : null;
    if (!is_array($content)
        || ($content['type'] ?? null) !== 'fcm-register'
        || ($content['pub'] ?? null) !== $proof['pubkey']
        || ($content['tokenHash'] ?? null) !== hash('sha256', $token)
        || ($content['interestHash'] ?? null) !== hash('sha256', $interest)) {
        xg_error(403, 'bad_proof', 'proof content does not bind this registration');
    }
    if (isset($body['pub']) && $body['pub'] !== $proof['pubkey']) {
        xg_error(403, 'bad_proof', 'pub does not match the proof signer');
    }
    if (!function_exists('xg_verify_nostr_event')) xg_error(503, 'proof_unverifiable', 'signature verification is not available on this server');
    $verified = xg_verify_nostr_event($proof);
    if ($verified === null) xg_error(503, 'proof_unverifiable', 'signature verification is not available on this server');
    if ($verified !== true) xg_error(403, 'bad_proof', 'proof signature does not verify');
    return $proof['pubkey'];
}

/* Resolve the wake target kind for one identifier. A declared
   kind ('fid'/'token' from a current client) wins. Undeclared
   (old client): a legacy registration token is long and
   carries a ':' separator; an FID is short base64url with no
   colon. Shape inference exists ONLY to heal old-client rows
   — current clients always declare. Returns null for a
   declared kind that does not match the value's shape at all
   (caller 400s instead of storing a target that cannot wake). */
function xg_fcm_target_kind($value, $declared = null) {
    if (!is_string($value) || $value === '') return null;
    $looksFid = preg_match('/^[A-Za-z0-9_-]{16,64}$/', $value) === 1;
    $looksToken = strlen($value) >= 100 && strpos($value, ':') !== false;
    if ($declared === 'fid') return $looksFid ? 'fid' : null;
    if ($declared === 'token') {
        /* Old clients registered FIDs with no kind at all, and
           a transitional client may declare 'token' for what
           onRegistered gave it: trust the shape over the label
           when they disagree, or the row can never wake. */
        if ($looksFid && !$looksToken) return 'fid';
        return 'token';
    }
    if ($declared !== null && $declared !== '') return null;
    if ($looksFid && !$looksToken) return 'fid';
    return 'token';
}

/* Upsert one device + its authoritative room interest.
   Returns array(ok, rooms, proofVerified, pubStored, targetKind). */
function xg_fcm_register($pdo, $token, $deviceId, $platform, $rooms, $muted, $pub, $targetKind = 'token') {
    $targetKind = xg_fcm_target_kind($token, $targetKind);
    if ($targetKind === null) {
        xg_error(400, 'bad_token', 'push target kind does not match the target');
    }
    if (!xg_fcm_ensure_tables($pdo)) {
        xg_error(503, 'fcm_unavailable', 'push registration storage is unavailable');
    }
    $hash = hash('sha256', $token);
    /* Strict 5,000 cap (server leg): see lib.php. */
    $fullRooms = array();
    $keptRooms = array();
    foreach ($rooms as $r) {
        if (function_exists('xg_room_full_for_new_device')
            && xg_room_full_for_new_device($pdo, $r, $hash, 'token_hash')) $fullRooms[] = $r;
        else $keptRooms[] = $r;
    }
    $rooms = $keptRooms;
    $storeRooms = array();
    foreach ($rooms as $r) $storeRooms[] = $r;
    foreach ($muted as $r) $storeRooms[] = '!' . $r;
    $pdo->beginTransaction();
    try {
        /* Preserve identity linkage: an unsigned re-register
           (null pubkey/device) must not wipe a signed one. */
        $st = $pdo->prepare('INSERT INTO fcm_devices (token_hash, token, target_kind, device_id, pubkey, platform)
            VALUES (?, ?, ?, ?, ?, ?)
            ON DUPLICATE KEY UPDATE token = VALUES(token),
                target_kind = VALUES(target_kind),
                device_id = COALESCE(VALUES(device_id), device_id),
                pubkey = COALESCE(VALUES(pubkey), pubkey),
                platform = VALUES(platform), updated_at = NOW()');
        $st->execute(array($hash, $token, $targetKind, $deviceId, $pub, $platform));
        /* Token rotation hygiene: a PROOF-verified registration
           (pubkey present only then) for the same device retires
           that device's older tokens, so a rotated token does
           not leave a dead twin waking (and inflating the cap
           count) forever. Unsigned registrations never delete
           anything — a claimed deviceId is not proof. */
        if ($pub !== null && $deviceId !== null && $deviceId !== '') {
            $old = $pdo->prepare('SELECT token_hash FROM fcm_devices
                WHERE device_id = ? AND pubkey = ? AND token_hash <> ?');
            $old->execute(array($deviceId, $pub, $hash));
            $oldHashes = array();
            foreach ($old->fetchAll() as $r) $oldHashes[] = $r['token_hash'];
            if ($oldHashes) {
                $phOld = implode(',', array_fill(0, count($oldHashes), '?'));
                foreach (array('fcm_device_rooms', 'fcm_wake_queue', 'fcm_devices') as $tbl) {
                    $delOld = $pdo->prepare('DELETE FROM ' . $tbl . ' WHERE token_hash IN (' . $phOld . ')');
                    $delOld->execute($oldHashes);
                }
            }
        }
        if ($storeRooms) {
            $ph = implode(',', array_fill(0, count($storeRooms), '?'));
            $del = $pdo->prepare('DELETE FROM fcm_device_rooms WHERE token_hash = ? AND room NOT IN (' . $ph . ')');
            $del->execute(array_merge(array($hash), $storeRooms));
            $ins = $pdo->prepare('INSERT IGNORE INTO fcm_device_rooms (token_hash, room) VALUES (?, ?)');
            foreach ($storeRooms as $r) $ins->execute(array($hash, $r));
        } else {
            $del = $pdo->prepare('DELETE FROM fcm_device_rooms WHERE token_hash = ?');
            $del->execute(array($hash));
        }
        $pdo->commit();
    } catch (Throwable $e) {
        if ($pdo->inTransaction()) $pdo->rollBack();
        throw $e;
    }
    return array(
        'ok' => true,
        'rooms' => count($rooms),
        'fullRooms' => $fullRooms,
        'proofVerified' => $pub !== null,
        'pubStored' => $pub !== null,
        'fcmConfigured' => xg_fcm_configured(),
        'targetKind' => $targetKind,
    );
}

function xg_fcm_unregister($pdo, $token) {
    if (!xg_fcm_ensure_tables($pdo)) return 0;
    $hash = hash('sha256', $token);
    $del = $pdo->prepare('DELETE FROM fcm_wake_queue WHERE token_hash = ?');
    $del->execute(array($hash));
    $del = $pdo->prepare('DELETE FROM fcm_device_rooms WHERE token_hash = ?');
    $del->execute(array($hash));
    $del = $pdo->prepare('DELETE FROM fcm_devices WHERE token_hash = ?');
    $del->execute(array($hash));
    return (int)$del->rowCount();
}

/* Devices to wake for one room message. Same targeting as Web
   Push (xg_push_recipients): room interest, or DM pubkey-half
   match for first contact; muted excluded; sender's own device
   (proof-bound pubkey, or claimed device id) never woken. */
function xg_fcm_recipients($pdo, $room, $senderPubkey, $senderDeviceId) {
    if (!xg_fcm_ensure_tables($pdo)) return array();
    if (xg_is_dm_room($room)) {
        if (!xg_dm_sender_is_party($room, $senderPubkey)) return array();
        $halves = explode('-', substr($room, 3));
        $senderHalf = substr($senderPubkey, 0, 24);
        $rcptHalf = ($halves[0] === $senderHalf) ? $halves[1] : $halves[0];
        $st = $pdo->prepare('SELECT d.token_hash, d.token, d.target_kind, d.device_id, d.pubkey
            FROM fcm_devices d
            WHERE (EXISTS (SELECT 1 FROM fcm_device_rooms r WHERE r.token_hash = d.token_hash AND r.room = ?)
                   OR LEFT(d.pubkey, 24) = ?)
              AND NOT EXISTS (SELECT 1 FROM fcm_device_rooms m WHERE m.token_hash = d.token_hash AND m.room = ?)');
        $st->execute(array($room, $rcptHalf, '!' . $room));
    } else {
        $st = $pdo->prepare('SELECT d.token_hash, d.token, d.target_kind, d.device_id, d.pubkey
            FROM fcm_devices d
            JOIN fcm_device_rooms r ON r.token_hash = d.token_hash AND r.room = ?
            WHERE NOT EXISTS (SELECT 1 FROM fcm_device_rooms m WHERE m.token_hash = d.token_hash AND m.room = ?)');
        $st->execute(array($room, '!' . $room));
    }
    $out = array();
    foreach ($st->fetchAll() as $row) {
        if (!empty($row['pubkey']) && $row['pubkey'] === $senderPubkey) continue;
        if ($senderDeviceId !== null && $senderDeviceId !== ''
            && !empty($row['device_id']) && $row['device_id'] === $senderDeviceId) continue;
        $out[] = $row;
    }
    return $out;
}

function xg_fcm_b64url($bin) {
    return rtrim(strtr(base64_encode($bin), '+/', '-_'), '=');
}

/* Drop the cached OAuth token (in-process + APCu). Called when
   FCM answers 401/403: the cached token was revoked/expired
   early or the service-account grant changed, so the queued
   retry must fetch a fresh token instead of replaying the
   rejected one until its nominal expiry. */
function xg_fcm_invalidate_access_token($projectId = null) {
    $GLOBALS['xg_fcm_token_cache'] = null;
    $GLOBALS['xg_fcm_token_cache_until'] = 0;
    if (is_string($projectId) && $projectId !== ''
        && function_exists('apcu_delete')) {
        apcu_delete('xg_fcm_token_' . hash('sha256', $projectId));
    }
}

/* OAuth2 access token for FCM HTTP v1 via service-account JWT.
   Cached per request + APCu when available (shared hosting may
   not have it — then one token fetch per fanout, still fine).
   Never logs the token or the private key. */
function xg_fcm_access_token($sa) {
    $cached = $GLOBALS['xg_fcm_token_cache'] ?? null;
    $cachedUntil = (int)($GLOBALS['xg_fcm_token_cache_until'] ?? 0);
    if ($cached !== null && time() < $cachedUntil) return $cached;
    $apcuKey = 'xg_fcm_token_' . hash('sha256', $sa['project_id']);
    if (function_exists('apcu_fetch')) {
        $hit = apcu_fetch($apcuKey);
        if (is_string($hit) && $hit !== '') {
            $GLOBALS['xg_fcm_token_cache'] = $hit;
            $GLOBALS['xg_fcm_token_cache_until'] = time() + 300;
            return $hit;
        }
    }
    $now = time();
    $header = xg_fcm_b64url(json_encode(array('alg' => 'RS256', 'typ' => 'JWT')));
    $claims = xg_fcm_b64url(json_encode(array(
        'iss' => $sa['client_email'],
        'scope' => 'https://www.googleapis.com/auth/firebase.messaging',
        'aud' => 'https://oauth2.googleapis.com/token',
        'iat' => $now,
        'exp' => $now + 3600,
    )));
    $signingInput = $header . '.' . $claims;
    $signature = '';
    if (!openssl_sign($signingInput, $signature, $sa['private_key'], OPENSSL_ALGO_SHA256)) {
        error_log('x-group api: fcm JWT signing failed');
        return null;
    }
    $jwt = $signingInput . '.' . xg_fcm_b64url($signature);
    $ch = curl_init('https://oauth2.googleapis.com/token');
    curl_setopt_array($ch, array(
        CURLOPT_POST => true,
        CURLOPT_RETURNTRANSFER => true,
        CURLOPT_TIMEOUT => 8,
        CURLOPT_POSTFIELDS => http_build_query(array(
            'grant_type' => 'urn:ietf:params:oauth:grant-type:jwt-bearer',
            'assertion' => $jwt,
        )),
    ));
    $res = curl_exec($ch);
    $code = (int)curl_getinfo($ch, CURLINFO_RESPONSE_CODE);
    curl_close($ch);
    if (!is_string($res) || $code !== 200) {
        error_log('x-group api: fcm token fetch failed code=' . $code);
        return null;
    }
    $body = json_decode($res, true);
    $token = is_array($body) ? ($body['access_token'] ?? null) : null;
    if (!is_string($token) || $token === '') return null;
    $expiresIn = is_array($body) && isset($body['expires_in']) ? (int)$body['expires_in'] : 3600;
    $GLOBALS['xg_fcm_token_cache'] = $token;
    $GLOBALS['xg_fcm_token_cache_until'] = time() + max(60, $expiresIn - 120);
    if (function_exists('apcu_store')) {
        apcu_store($apcuKey, $token, max(60, $expiresIn - 120));
    }
    return $cached;
}

/* Classify one FCM HTTP v1 send result.
   'dead'      -> delete the token now (UNREGISTERED, sender-id
                  mismatch = token belongs to another Firebase
                  project, or FCM says the registration token
                  itself is invalid). A generic INVALID_ARGUMENT
                  is NOT dead unless the message names the token:
                  a payload bug must never mass-delete tokens.
   'transient' -> queue/retry with backoff (quota, 5xx, network,
                  and 401/403: those indict OUR OAuth token /
                  service-account grant, not the device token —
                  a refreshed token or fixed grant heals them,
                  so dropping the wake as 'permanent' loses the
                  closed-app alert for a server-side hiccup.
                  The dead checks above run first, so a 403
                  SENDER_ID_MISMATCH still deletes the token.
                  Retries stay bounded by the queue's attempt
                  cap / 7-day prune, never infinite.)
   'permanent' -> drop this wake, keep the token. */
function xg_fcm_error_class($code, $resBody) {
    if ($code >= 200 && $code < 300) return 'ok';
    $errStatus = '';
    $message = '';
    $decoded = is_string($resBody) ? json_decode($resBody, true) : null;
    if (is_array($decoded)) {
        $errStatus = (string)($decoded['error']['status'] ?? '');
        $message = (string)($decoded['error']['message'] ?? '');
        $details = $decoded['error']['details'] ?? null;
        if (is_array($details)) {
            foreach ($details as $d) {
                if (is_array($d) && isset($d['errorCode'])) {
                    $errStatus = (string)$d['errorCode'];
                }
            }
        }
    }
    if ($code === 404 || $errStatus === 'UNREGISTERED'
        || $errStatus === 'SENDER_ID_MISMATCH'
        || stripos($message, 'registration token is not a valid') !== false
        || stripos($message, 'invalid registration token') !== false
        || stripos($message, 'installation id is not registered') !== false
        || stripos($message, 'not a valid firebase installation id') !== false
        || $errStatus === 'INSTALLATION_ID_NOT_REGISTERED'
        || stripos($message, 'sender id mismatch') !== false) {
        return 'dead';
    }
    if ($code === 0 || $code === 401 || $code === 403
        || $code === 429 || $code >= 500
        || in_array($errStatus, array('UNAVAILABLE', 'RESOURCE_EXHAUSTED',
            'INTERNAL', 'QUOTA_EXCEEDED',
            'UNAUTHENTICATED', 'PERMISSION_DENIED'), true)) {
        return 'transient';
    }
    return 'permanent';
}

/* One wake payload for one device row. The target field is
   the row's stored kind (fid/token); a pre-target_kind row
   whose value is FID-shaped is sent as fid (inference heals
   rows registered by old clients). Data-only — no content. */
function xg_fcm_wake_payload($row) {
    $kind = xg_fcm_target_kind(
        (string)($row['token'] ?? ''),
        isset($row['target_kind']) ? (string)$row['target_kind'] : null
    );
    if ($kind === null) $kind = 'token';
    return array(
        'message' => array(
            $kind => $row['token'],
            /* Generic notification payload = reliability floor:
               Android displays it even if vivo killed the app
               process / the Dart isolate never runs (data-only
               displayed nothing then — 23 Dec no-notification).
               No content/sender: E2EE preview stays on-device;
               tap opens the exact chat via data.room and the
               app pulls+decrypts. Muted rooms are excluded by
               the recipients query, so this never buzzes muted. */
            'notification' => array(
                'title' => 'X Group',
                'body' => 'New message',
            ),
            'data' => array(
                'room' => $row['room'],
                'kind' => 'wake',
                /* Android already displayed the generic floor:
                   client claims this mid, no second local buzz. */
                'floor' => '1',
                'mid' => (string)($row['message_id'] ?? ''),
                'ts' => (string)time(),
            ),
            'android' => array(
                'priority' => 'HIGH',
                'ttl' => '604800s',
                'collapse_key' => substr(hash('sha256', $row['room']), 0, 32),
                'notification' => array(
                    'channel_id' => 'messages_v2',
                    'tag' => substr(hash('sha256', $row['room']), 0, 32),
                    'visibility' => 'PRIVATE',
                ),
            ),
        ),
    );
}

/* Send one parallel chunk (<=50) of wake rows. Each row:
   token, target_kind, token_hash, room, message_id. Returns
   per-row class in row order. Data-only payload. */
function xg_fcm_send_chunk($url, $accessToken, $rows, $projectId = null) {
    $multi = curl_multi_init();
    $handles = array();
    foreach ($rows as $i => $row) {
        $payload = json_encode(xg_fcm_wake_payload($row));
        $ch = curl_init($url);
        curl_setopt_array($ch, array(
            CURLOPT_POST => true,
            CURLOPT_RETURNTRANSFER => true,
            CURLOPT_TIMEOUT => 8,
            CURLOPT_HTTPHEADER => array(
                'Authorization: Bearer ' . $accessToken,
                'Content-Type: application/json',
            ),
            CURLOPT_POSTFIELDS => $payload,
        ));
        curl_multi_add_handle($multi, $ch);
        $handles[$i] = $ch;
    }
    do {
        $status = curl_multi_exec($multi, $running);
        if ($running) curl_multi_select($multi, 1.0);
    } while ($running && $status === CURLM_OK);
    $classes = array();
    $authRejected = false;
    foreach ($rows as $i => $row) {
        $ch = $handles[$i];
        $code = (int)curl_getinfo($ch, CURLINFO_RESPONSE_CODE);
        $classes[$i] = xg_fcm_error_class($code, curl_multi_getcontent($ch));
        /* A transient 401/403 means the token we just used was
           rejected: evict it so the queued retry (and the next
           fanout in this process) mints a fresh one. A dead
           403 (sender-id mismatch) is about the device token,
           not ours — leave the cache alone. */
        if (($code === 401 || $code === 403)
            && $classes[$i] === 'transient') $authRejected = true;
        curl_multi_remove_handle($multi, $ch);
        curl_close($ch);
    }
    if ($authRejected) xg_fcm_invalidate_access_token($projectId);
    curl_multi_close($multi);
    return $classes;
}

/* Bulk-touch last_used_at for tokens FCM just accepted. */
function xg_fcm_touch($pdo, $tokenHashes) {
    if (!$tokenHashes) return;
    try {
        foreach (array_chunk(array_values(array_unique($tokenHashes)), 500) as $part) {
            $ph = implode(',', array_fill(0, count($part), '?'));
            $upd = $pdo->prepare('UPDATE fcm_devices SET last_used_at = NOW() WHERE token_hash IN (' . $ph . ')');
            $upd->execute($part);
        }
    } catch (Throwable $e) { /* cosmetic */ }
}

/* Immediate fanout cap: a publish request wakes at most this
   many devices inline (same 200 as Web Push immediate fanout);
   the rest are queued due-now for the cron drain. A 5,000-
   member group must never hold a publish (or an FPM worker)
   for 100 sequential FCM round trips. */
define('XG_FCM_IMMEDIATE_CAP', 200);
define('XG_FCM_IMMEDIATE_BUDGET_SEC', 10);

/* Wake registered devices interested in $room. Data-only
   payload {room, kind:"wake"} — no content, no sender, no
   badge guess (the phone recomputes unread after decrypting).
   At most XG_FCM_IMMEDIATE_CAP immediate sends inside a
   10-second budget; overflow and transient failures queue in
   fcm_wake_queue for the cron drain. Dead tokens (see
   xg_fcm_error_class) are deleted. Never throws: push must
   never break a committed publish. */
function xg_fcm_wake($pdo, $room, $senderPubkey, $senderDeviceId, $messageId = null) {
    $result = array('recipients' => 0, 'sent' => 0, 'dead' => 0,
                    'failed' => 0, 'queued' => 0);
    try {
        $sa = xg_fcm_service_account();
        if ($sa === null || !function_exists('curl_multi_init')) return $result;
        $recipients = xg_fcm_recipients($pdo, $room, $senderPubkey, $senderDeviceId);
        $result['recipients'] = count($recipients);
        if (!$recipients) return $result;
        foreach ($recipients as $i => $row) {
            $recipients[$i]['room'] = $room;
            $recipients[$i]['message_id'] = $messageId;
        }
        $accessToken = xg_fcm_access_token($sa);
        if ($accessToken === null) {
            $result['failed'] = count($recipients);
            $result['queued'] = xg_fcm_enqueue_many($pdo, $recipients, 60);
            return $result;
        }
        $url = 'https://fcm.googleapis.com/v1/projects/'
            . rawurlencode($sa['project_id']) . '/messages:send';
        $immediate = array_slice($recipients, 0, XG_FCM_IMMEDIATE_CAP);
        $overflow = array_slice($recipients, XG_FCM_IMMEDIATE_CAP);
        if ($overflow) {
            /* Due immediately: the next cron minute drains them;
               collapse per (device, room) keeps bursts to one. */
            $result['queued'] += xg_fcm_enqueue_many($pdo, $overflow, 0);
        }
        $deadline = microtime(true) + XG_FCM_IMMEDIATE_BUDGET_SEC;
        $retry = array();
        $sentHashes = array();
        foreach (array_chunk($immediate, 50) as $chunk) {
            if (microtime(true) >= $deadline) {
                foreach ($chunk as $row) $retry[] = $row;
                continue;
            }
            $classes = xg_fcm_send_chunk($url, $accessToken, $chunk, $sa['project_id']);
            foreach ($chunk as $i => $row) {
                $class = $classes[$i] ?? 'transient';
                if ($class === 'ok') {
                    $result['sent']++;
                    $sentHashes[] = $row['token_hash'];
                } elseif ($class === 'dead') {
                    $result['dead']++;
                    try { xg_fcm_unregister($pdo, $row['token']); }
                    catch (Throwable $e) { /* next wake retries */ }
                } elseif ($class === 'transient') {
                    $result['failed']++;
                    $retry[] = $row;
                } else {
                    $result['failed']++; /* permanent: drop, keep token */
                }
            }
        }
        xg_fcm_touch($pdo, $sentHashes);
        if ($retry) $result['queued'] += xg_fcm_enqueue_many($pdo, $retry, 60);
        error_log('x-group api: fcm wake room=' . $room
            . ' recipients=' . $result['recipients']
            . ' sent=' . $result['sent'] . ' dead=' . $result['dead']
            . ' failed=' . $result['failed'] . ' queued=' . $result['queued']);
    } catch (Throwable $e) {
        error_log('x-group api: fcm wake failed: ' . $e->getMessage());
    }
    return $result;
}

/* Queue wake retries in bulk (collapse per device+room).
   $delaySec 0 = due now (immediate-fanout overflow). Returns
   rows queued. One multi-values INSERT per 500 rows — a
   4,800-device overflow is 10 statements, not 4,800. */
function xg_fcm_enqueue_many($pdo, $rows, $delaySec) {
    $queued = 0;
    try {
        if (!$rows || !xg_fcm_ensure_tables($pdo)) return 0;
        $delaySec = max(0, min(3600, (int)$delaySec));
        foreach (array_chunk($rows, 500) as $part) {
            $values = array();
            $params = array();
            foreach ($part as $row) {
                $values[] = '(?, ?, ?, 0, DATE_ADD(NOW(), INTERVAL ' . $delaySec . ' SECOND))';
                $params[] = $row['token_hash'];
                $params[] = $row['room'];
                $params[] = $row['message_id'] ?? null;
            }
            $st = $pdo->prepare('INSERT INTO fcm_wake_queue
                (token_hash, room, message_id, attempts, next_attempt_at)
                VALUES ' . implode(',', $values) . '
                ON DUPLICATE KEY UPDATE message_id = VALUES(message_id),
                    next_attempt_at = LEAST(next_attempt_at, VALUES(next_attempt_at))');
            $st->execute($params);
            $queued += count($part);
        }
    } catch (Throwable $e) { /* next message re-wakes anyway */ }
    return $queued;
}

/* Queue one wake retry (kept for single-row callers). */
function xg_fcm_enqueue($pdo, $tokenHash, $room, $messageId) {
    xg_fcm_enqueue_many($pdo, array(array(
        'token_hash' => $tokenHash, 'room' => $room,
        'message_id' => $messageId)), 60);
}

/* Cron drain: retry due wakes (respecting current mute/room
   interest — a chat muted since queueing must not alert) in
   parallel chunks until $deadlineTs; rows not reached stay
   due for the next run with attempts unchanged. Prunes stale
   queue rows and devices unused for 180 days (active devices
   re-register on every open), in bounded batches. */
function xg_fcm_drain_queue($pdo, $limit = 500, $deadlineTs = null) {
    $result = array('due' => 0, 'sent' => 0, 'dropped' => 0, 'dead' => 0);
    if ($deadlineTs === null) $deadlineTs = time() + 25;
    try {
        if (!xg_fcm_ensure_tables($pdo)) return $result;
        $pdo->exec('DELETE FROM fcm_wake_queue
            WHERE created_at < DATE_SUB(NOW(), INTERVAL 7 DAY)
               OR attempts >= 10 LIMIT 1000');
        /* Muted since queueing / device already gone: the wake
           must never fire; drop the row instead of re-scanning
           it every minute until the 7-day prune. */
        try {
            $pdo->exec("DELETE FROM fcm_wake_queue
                WHERE NOT EXISTS (SELECT 1 FROM fcm_devices d
                        WHERE d.token_hash = fcm_wake_queue.token_hash)
                   OR EXISTS (SELECT 1 FROM fcm_device_rooms m
                       WHERE m.token_hash = fcm_wake_queue.token_hash
                         AND m.room = CONCAT('!', fcm_wake_queue.room))
                LIMIT 1000");
        } catch (Throwable $e) { /* select below still excludes muted */ }
        try {
            $pdo->exec('DELETE FROM fcm_device_rooms WHERE token_hash IN
                (SELECT token_hash FROM fcm_devices
                 WHERE COALESCE(last_used_at, updated_at)
                       < DATE_SUB(NOW(), INTERVAL 180 DAY)) LIMIT 1000');
            $pdo->exec('DELETE FROM fcm_devices
                WHERE COALESCE(last_used_at, updated_at)
                      < DATE_SUB(NOW(), INTERVAL 180 DAY) LIMIT 1000');
        } catch (Throwable $e) { /* cosmetic */ }
        $st = $pdo->prepare('SELECT q.token_hash, q.room, q.message_id,
                q.attempts, d.token, d.target_kind, d.pubkey, d.device_id
            FROM fcm_wake_queue q
            JOIN fcm_devices d ON d.token_hash = q.token_hash
            WHERE q.next_attempt_at <= NOW()
              AND NOT EXISTS (SELECT 1 FROM fcm_device_rooms m
                  WHERE m.token_hash = q.token_hash
                    AND m.room = CONCAT(\'!\', q.room))
            ORDER BY q.next_attempt_at ASC LIMIT ?');
        $st->bindValue(1, max(1, (int)$limit), PDO::PARAM_INT);
        $st->execute();
        $rows = $st->fetchAll();
        $result['due'] = count($rows);
        if (!$rows) return $result;
        $sa = xg_fcm_service_account();
        $accessToken = $sa ? xg_fcm_access_token($sa) : null;
        if ($accessToken === null) return $result;
        $url = 'https://fcm.googleapis.com/v1/projects/'
            . rawurlencode($sa['project_id']) . '/messages:send';
        $sentHashes = array();
        foreach (array_chunk($rows, 50) as $chunk) {
            if (time() >= $deadlineTs) break; /* rest stay due */
            $classes = xg_fcm_send_chunk($url, $accessToken, $chunk, $sa['project_id']);
            foreach ($chunk as $i => $row) {
                $class = $classes[$i] ?? 'transient';
                if ($class === 'ok') {
                    $result['sent']++;
                    $sentHashes[] = $row['token_hash'];
                    $del = $pdo->prepare('DELETE FROM fcm_wake_queue
                        WHERE token_hash = ? AND room = ?');
                    $del->execute(array($row['token_hash'], $row['room']));
                } elseif ($class === 'dead') {
                    $result['dead']++;
                    $result['dropped']++;
                    xg_fcm_unregister($pdo, $row['token']);
                } elseif ($class === 'permanent') {
                    $result['dropped']++;
                    $del = $pdo->prepare('DELETE FROM fcm_wake_queue
                        WHERE token_hash = ? AND room = ?');
                    $del->execute(array($row['token_hash'], $row['room']));
                } else {
                    $backoff = min(3600, 60 * (1 << min(6, (int)$row['attempts'])));
                    $upd = $pdo->prepare('UPDATE fcm_wake_queue
                        SET attempts = attempts + 1,
                            next_attempt_at = DATE_ADD(NOW(), INTERVAL ? SECOND)
                        WHERE token_hash = ? AND room = ?');
                    $upd->bindValue(1, $backoff, PDO::PARAM_INT);
                    $upd->bindValue(2, $row['token_hash']);
                    $upd->bindValue(3, $row['room']);
                    $upd->execute();
                }
            }
        }
        xg_fcm_touch($pdo, $sentHashes);
        error_log('x-group api: fcm queue drain due=' . $result['due']
            . ' sent=' . $result['sent'] . ' dropped=' . $result['dropped']
            . ' dead=' . $result['dead']);
    } catch (Throwable $e) {
        error_log('x-group api: fcm queue drain failed: ' . $e->getMessage());
    }
    return $result;
}
