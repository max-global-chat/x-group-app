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
    /* Content binds this exact cursor write (a proof captured
       for one ack must not advance another room/cursor). */
    $upToRaw = isset($body['upTo']) && is_numeric($body['upTo']) ? (int)$body['upTo'] : 0;
    $proofContent = (isset($body['proof']['content']) && is_string($body['proof']['content']))
        ? json_decode($body['proof']['content'], true) : null;
    if (!is_array($proofContent)
        || ($proofContent['type'] ?? null) !== 'messages-ack'
        || ($proofContent['room'] ?? null) !== $room
        || ($proofContent['pub'] ?? null) !== $pub
        || ($proofContent['upTo'] ?? null) !== $upToRaw) {
        xg_error(403, 'bad_proof', 'proof content does not match this ack');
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

/* Signed proof for upload writes (authz matrix: 'proof').
   Without it anyone could park gigabytes of chunks in the DB.
   Kind-1 event, tag c=upload, content binds the exact action:
   session {type:'upload-session', size, sha256},
   chunk   {type:'upload-chunk', session, index},
   complete{type:'upload-complete', session}. Fresh, signature
   verified fail-closed, same model as relay ACK. */
function xg_upload_proof($body, $expect) {
    $proof = $body['proof'] ?? null;
    if (!is_array($proof)) xg_error(403, 'proof_required', 'a signed proof is required');
    if (($proof['kind'] ?? null) !== 1 || !xg_valid_pubkey($proof['pubkey'] ?? '')
        || !xg_valid_hex64($proof['id'] ?? '') || !xg_valid_hex128($proof['sig'] ?? '')) {
        xg_error(403, 'bad_proof', 'proof event is malformed');
    }
    $created = $proof['created_at'] ?? null;
    $fresh = function_exists('xg_proof_fresh')
        ? xg_proof_fresh($created)
        : (is_int($created) && $created >= time() - 300 && $created <= time() + 600);
    if (!$fresh) xg_error(403, 'stale_proof', 'proof is not fresh');
    $chanOk = false;
    if (is_array($proof['tags'] ?? null)) {
        foreach ($proof['tags'] as $t) {
            if (is_array($t) && ($t[0] ?? '') === 'c' && ($t[1] ?? '') === 'upload') $chanOk = true;
        }
    }
    if (!$chanOk) xg_error(403, 'bad_proof', 'proof tags do not bind upload');
    $content = (isset($proof['content']) && is_string($proof['content'])
        && strlen($proof['content']) <= 1024)
        ? json_decode($proof['content'], true) : null;
    if (!is_array($content)) xg_error(403, 'bad_proof', 'proof content is missing');
    foreach ($expect as $k => $v) {
        if (!array_key_exists($k, $content) || $content[$k] !== $v) {
            xg_error(403, 'bad_proof', 'proof content does not match this write');
        }
    }
    if (!function_exists('xg_verify_nostr_event')) {
        xg_error(503, 'proof_unverifiable', 'signature verification is not available on this server');
    }
    $verified = xg_verify_nostr_event($proof);
    if ($verified === null) xg_error(503, 'proof_unverifiable', 'signature verification is not available on this server');
    if ($verified !== true) xg_error(403, 'bad_proof', 'proof signature does not verify');
    return $proof['pubkey'];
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
        xg_upload_proof($body, array('type' => 'upload-session',
            'size' => $size, 'sha256' => $sha));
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
        $chunkCount = (int)ceil((int)$session['size_bytes'] / 262144);
        $expectLen = $index >= 0 && $index < $chunkCount
            ? min(262144, (int)$session['size_bytes'] - $index * 262144) : -1;
        if ($index < 0 || $index >= $chunkCount || $data === false
            || strlen($data) !== $expectLen) {
            xg_error(400, 'bad_chunk', 'chunk index/data invalid');
        }
        xg_upload_proof($body, array('type' => 'upload-chunk',
            'session' => $sessionId, 'index' => $index));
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
        xg_upload_proof($body, array('type' => 'upload-complete',
            'session' => $sessionId));
        /* Stream the hash chunk by chunk: a 2 GB file must never
           be concatenated into PHP memory to verify it. */
        $st = $pdo->prepare(
            'SELECT chunk_index, data FROM upload_chunks WHERE session_id = ? ORDER BY chunk_index ASC'
        );
        $st->execute(array($sessionId));
        $ctx = hash_init('sha256');
        $total = 0;
        $head = '';
        $expectIndex = 0;
        $ordered = true;
        while ($row = $st->fetch()) {
            if ((int)$row['chunk_index'] !== $expectIndex) $ordered = false;
            $expectIndex++;
            if ($head === '') $head = substr((string)$row['data'], 0, 16);
            $total += strlen((string)$row['data']);
            hash_update($ctx, (string)$row['data']);
        }
        if (!$ordered || $total !== (int)$session['size_bytes']
            || !xg_checksum_ok($session['sha256'], hash_final($ctx))) {
            xg_error(422, 'checksum_mismatch', 'uploaded file does not match its checksum');
        }
        $verdict = xg_media_verdict($head, $session['declared_mime'], $total);
        $upd = $pdo->prepare('UPDATE upload_sessions SET verdict = ? WHERE id = ?');
        $upd->execute(array($verdict, $sessionId));
        /* Quarantine/reject: no URL is ever issued here; the caller
         * keeps the file local or deletes it. OK files proceed to
         * the existing Blossom/hosted path with this verdict. */
        xg_json(array('ok' => $verdict === 'ok', 'verdict' => $verdict, 'time' => time()));
    }
    xg_error(404, 'not_found', 'unknown upload action');
}
