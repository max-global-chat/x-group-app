<?php
/* X Group phase-4 routes — STAGED, NOT DEPLOYED.
 * Include from api.php AFTER lib.php + hardening.php and BEFORE
 * the final 404, with $method/$seg in scope (same convention as
 * the existing routes). Each route rate-limits, checks authz per
 * xg_route_authz(), and answers with xg_json/xg_error. */

/* POST /api/auth/refresh — rotate session token (token auth). */
if ($method === 'POST' && $seg(0) === 'auth' && $seg(1) === 'refresh') {
    $body = xg_input();
    if (!xg_rate_limit('refresh:ip:' . xg_client_ip(), 30, 60)) xg_error(429, 'rate_limited', 'too many requests');
    $acct = xg_token_account($body);
    if (!$acct) xg_error(401, 'auth_required', 'a signed-in server account is required');
    $auth = $_SERVER['HTTP_AUTHORIZATION'] ?? '';
    $token = (is_string($auth) && stripos($auth, 'Bearer ') === 0)
        ? trim(substr($auth, 7))
        : (isset($body['token']) && is_string($body['token']) ? $body['token'] : '');
    if (preg_match('/^[0-9a-f]{64}$/', $token) !== 1) xg_error(401, 'auth_required', 'bad session');
    $new = xg_token_refresh(xg_db(), hash('sha256', $token));
    if ($new === null) xg_error(401, 'session_expired', 'sign in again');
    xg_json(array('ok' => true, 'token' => $new, 'time' => time(),
        'tokenExpiresAt' => time() + 30 * 86400));
}

/* POST /api/messages/ack — monotonic delivery cursor (proof auth:
 * signed event binding pubkey+room; device hash = sha256(pub)). */
if ($method === 'POST' && $seg(0) === 'messages' && $seg(1) === 'ack') {
    $body = xg_input();
    if (!xg_rate_limit('ack:ip:' . xg_client_ip(), 240, 60)) xg_error(429, 'rate_limited', 'too many requests');
    $room = $body['room'] ?? null;
    if (!xg_valid_room($room)) xg_error(400, 'bad_room', 'room is missing or invalid');
    $pub = $body['pub'] ?? null;
    if (!xg_pub_proof_ok(is_string($pub) ? $pub : '', $room, $body['proof'] ?? null)) {
        xg_error(403, 'bad_proof', 'a signed proof is required');
    }
    $upTo = isset($body['upTo']) && is_numeric($body['upTo']) ? (int)$body['upTo'] : 0;
    $ok = xg_ack_advance(xg_db(), hash('sha256', $pub), $room, $upTo);
    xg_json(array('ok' => $ok, 'time' => time()));
}

/* POST /api/messages/batch — up to 50 envelopes, per-item results.
 * Delegates to xg_publish_one() extracted from the single route
 * (INTEGRATION.md). Until that extraction lands this answers 405
 * and clients fall back to sequential single publishes (safe:
 * publish is idempotent per room+message id). */
if ($method === 'POST' && $seg(0) === 'messages' && $seg(1) === 'batch') {
    $body = xg_input(2 * 1024 * 1024);
    if (!xg_rate_limit('batch:ip:' . xg_client_ip(), 60, 60)) xg_error(429, 'rate_limited', 'too many requests');
    $items = xg_batch_items($body);
    if ($items === null) xg_error(400, 'bad_batch', 'items must be 1-50 with idempotency keys');
    if (!function_exists('xg_publish_one')) {
        xg_error(405, 'batch_unavailable', 'batch publish is not enabled on this server');
    }
    $results = array();
    foreach ($items as $it) {
        try {
            $r = xg_publish_one($it);
            $results[] = array(
                'idempotencyKey' => $it['idempotencyKey'],
                'ok' => !empty($r['ok']),
                'id' => isset($r['id']) ? (int)$r['id'] : 0,
            );
        } catch (Throwable $e) {
            xg_log_event('batch_item_failed', array('reason' => get_class($e)));
            $results[] = array('idempotencyKey' => $it['idempotencyKey'], 'ok' => false, 'id' => 0);
        }
    }
    xg_json(array('ok' => true, 'results' => $results, 'time' => time()));
}

/* POST /api/upload/session|chunk|complete — resumable upload with
 * checksum + MIME quarantine. Bytes land in upload_chunks (staged
 * schema); completion verifies size+sha256+MIME before returning
 * a verdict. Quarantined files get NO public URL. */
if ($method === 'POST' && $seg(0) === 'upload') {
    $body = xg_input(2 * 1024 * 1024);
    if (!xg_rate_limit('upload:ip:' . xg_client_ip(), 120, 60)) xg_error(429, 'rate_limited', 'too many requests');
    $pdo = xg_db();
    if (!xg_table_exists('upload_sessions')) {
        xg_error(405, 'upload_unavailable', 'resumable upload is not enabled on this server');
    }
    $action = $seg(1);
    if ($action === 'session') {
        $size = isset($body['size']) && is_numeric($body['size']) ? (int)$body['size'] : 0;
        $sha = isset($body['sha256']) && is_string($body['sha256']) ? strtolower($body['sha256']) : '';
        $mime = isset($body['mime']) && is_string($body['mime']) ? substr($body['mime'], 0, 100) : '';
        if ($size < 1 || $size > 2147483648 || preg_match('/^[0-9a-f]{64}$/', $sha) !== 1) {
            xg_error(400, 'bad_upload', 'size and sha256 are required');
        }
        $id = bin2hex(random_bytes(16));
        $st = $pdo->prepare(
            'INSERT INTO upload_sessions (id, size_bytes, sha256, declared_mime, expires_at) '
            . 'VALUES (?, ?, ?, ?, DATE_ADD(NOW(), INTERVAL 1 DAY))'
        );
        $st->execute(array($id, $size, $sha, $mime));
        xg_json(array('ok' => true, 'session' => $id, 'chunkBytes' => 262144, 'time' => time()));
    }
    $sessionId = isset($body['session']) && is_string($body['session']) ? $body['session'] : '';
    if (preg_match('/^[0-9a-f]{32}$/', $sessionId) !== 1) xg_error(400, 'bad_session', 'bad upload session');
    $st = $pdo->prepare('SELECT * FROM upload_sessions WHERE id = ? AND expires_at > NOW() LIMIT 1');
    $st->execute(array($sessionId));
    $session = $st->fetch();
    if (!$session) xg_error(404, 'no_session', 'upload session expired');
    if ($action === 'chunk') {
        $index = isset($body['index']) && is_numeric($body['index']) ? (int)$body['index'] : -1;
        $data = isset($body['data']) && is_string($body['data']) ? base64_decode($body['data'], true) : false;
        if ($index < 0 || $data === false || strlen($data) > 262144) {
            xg_error(400, 'bad_chunk', 'chunk index/data invalid');
        }
        /* Idempotent ack: re-sending an acked chunk is a no-op. */
        $ins = $pdo->prepare(
            'INSERT IGNORE INTO upload_chunks (session_id, chunk_index, data) VALUES (?, ?, ?)'
        );
        $ins->execute(array($sessionId, $index, $data));
        $st = $pdo->prepare('SELECT chunk_index FROM upload_chunks WHERE session_id = ?');
        $st->execute(array($sessionId));
        $acked = array_map(function ($r) { return (int)$r['chunk_index']; }, $st->fetchAll());
        xg_json(array('ok' => true, 'acked' => $acked,
            'missing' => xg_upload_missing_chunks((int)$session['size_bytes'], 262144, $acked),
            'time' => time()));
    }
    if ($action === 'complete') {
        $st = $pdo->prepare(
            'SELECT chunk_index, data FROM upload_chunks WHERE session_id = ? ORDER BY chunk_index ASC'
        );
        $st->execute(array($sessionId));
        $bytes = '';
        foreach ($st->fetchAll() as $row) $bytes .= $row['data'];
        if (strlen($bytes) !== (int)$session['size_bytes']
            || !xg_checksum_ok($session['sha256'], hash('sha256', $bytes))) {
            xg_error(422, 'checksum_mismatch', 'uploaded file does not match its checksum');
        }
        $verdict = xg_media_verdict(substr($bytes, 0, 16), $session['declared_mime'], strlen($bytes));
        $upd = $pdo->prepare('UPDATE upload_sessions SET verdict = ? WHERE id = ?');
        $upd->execute(array($verdict, $sessionId));
        /* Quarantine/reject: no URL is ever issued here; the caller
         * keeps the file local or deletes it. OK files proceed to
         * the existing Blossom/hosted path with this verdict. */
        xg_json(array('ok' => $verdict === 'ok', 'verdict' => $verdict, 'time' => time()));
    }
    xg_error(404, 'not_found', 'unknown upload action');
}
