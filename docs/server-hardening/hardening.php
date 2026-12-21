<?php
/* X Group phase-4 server hardening (Worker11) — STAGED, NOT DEPLOYED.
 *
 * Deploy order (when approved): import schema-phase4.sql, upload
 * this file beside lib.php, require it from api.php after lib.php,
 * include routes-phase4.php before the final 404, then apply the
 * anchor edits in INTEGRATION.md. Every function feature-detects
 * its table/columns and degrades to legacy behaviour, so partial
 * deploys cannot wedge the API. No secrets in this file.
 */

/* ---- sanitized logs -------------------------------------------------
 * Allowlist fields only; values are redacted (tokens, long hex,
 * base64, emails) and capped. Message bodies/previews must NEVER
 * be passed here — this is the last line, not permission. */
function xg_sanitized_log($value, $maxLen = 240) {
    $s = preg_replace('/[\r\n\t]+/', ' ', (string)$value);
    $s = preg_replace('/(Bearer\s+)[A-Za-z0-9._\-]+/i', '$1<redacted>', $s);
    $s = preg_replace('/\b(token|password|secret|authorization|cookie|api[_-]?key)\b\s*[:=]\s*\S+/i', '$1=<redacted>', $s);
    $s = preg_replace('/\b[0-9a-fA-F]{32,}\b/', '<hex>', $s);
    $s = preg_replace('/[A-Za-z0-9+\/]{40,}={0,2}/', '<b64>', $s);
    $s = preg_replace('/[\w.+-]+@[\w-]+\.[\w.]+/', '<email>', $s);
    if (strlen($s) > $maxLen) $s = substr($s, 0, $maxLen) . '...';
    return $s;
}

function xg_log_event($event, $fields = array()) {
    $allow = array('room_kind', 'count', 'status', 'ms', 'route', 'reason');
    $parts = array('x-group ' . preg_replace('/[^a-z0-9_.-]/i', '', (string)$event));
    foreach ($allow as $k) {
        if (isset($fields[$k])) $parts[] = $k . '=' . xg_sanitized_log($fields[$k], 80);
    }
    error_log(implode(' ', $parts));
}

/* Public health: liveness + server time (client clock-skew sync)
 * only. Capability flags (sigVerify/fcm/gd/cron age) move behind
 * the cron secret — they fingerprint the deployment for free. */
function xg_health_public() {
    return array('ok' => true, 'version' => 1, 'time' => time());
}

/* ---- route authz matrix ---------------------------------------------
 * Single table every route is checked against (INTEGRATION.md
 * wires it at dispatch). 'proof' = signed Nostr event binding the
 * write; 'token' = account session; 'admin' = token + room_admins;
 * 'capability' = unguessable endpoint/token is the credential;
 * 'cron' = cron secret; 'public' = read-only, rate-limited. */
function xg_route_authz($method, $seg0, $seg1) {
    $table = array(
        'GET health' => 'public',
        'GET vapid' => 'public',
        'POST codes' => 'public',
        'POST messages' => 'proof',          /* signed envelope + DM party + cap */
        'POST messages/batch' => 'proof',    /* per item, same as single */
        'POST messages/ack' => 'proof',      /* signed cursor proof */
        'GET messages' => 'public',          /* ciphertext; view-once needs proof (below) */
        'DELETE messages' => 'admin',
        'POST rooms/admins' => 'admin',
        'POST auth/register' => 'public',
        'POST auth/login' => 'public',
        'GET auth/me' => 'token',
        'POST auth/bundle' => 'token',
        'POST auth/logout' => 'token',
        'POST auth/refresh' => 'token',
        'POST auth/recovery-code' => 'token',
        'POST auth/change-password' => 'token',
        'POST auth/forgot' => 'public',      /* recovery code + lockout */
        'DELETE auth/account' => 'token',
        'POST push/subscribe' => 'proof',
        'POST push/register-device' => 'proof',
        'POST push/unregister-device' => 'capability',
        'POST push/unsubscribe' => 'capability',
        'POST push/test' => 'capability',
        'POST push/status' => 'capability',
        'POST cron/run' => 'cron',
        'POST groups/meta' => 'proof',       /* + known-member check */
        'GET groups/meta' => 'public',
        'GET groups/logo' => 'public',
        'POST directory' => 'proof',        /* mandatory publish */
        'GET directory' => 'public',        /* exact code only */
        'DELETE directory' => 'proof',      /* proof verified, then 403 directory_mandatory: no opt-out */
        'GET people/search' => 'public',    /* search-only, min 3 chars, cap 10, layered rate limits; no list route */
        'GET usernames/check' => 'public',
        'POST usernames/check' => 'public',
        'POST usernames/claim' => 'proof',
        'POST usernames/change' => 'proof',
        'POST usernames/release' => 'proof',
        'GET usernames/lookup' => 'public',
        'GET usernames/mine' => 'proof',
        'POST unfurl' => 'public',           /* SSRF-guarded fetch */
        'POST upload/session' => 'proof',
        'POST upload/chunk' => 'proof',
        'POST upload/complete' => 'proof',
        'POST relay/ack' => 'proof',         /* signed ACK, ids-hash bound */
        'POST groups/ttl' => 'admin',        /* proof + admin/publisher */
        'POST groups/visibility' => 'admin', /* proof binds category/slug/desc */
        'POST groups/leave' => 'proof',      /* own cap-slot release */
        'GET explore' => 'public',
        'GET invite' => 'public',            /* slug segment varies; see below */
        'POST reports' => 'public',          /* rate-limited, metadata only */
        'GET announcements' => 'public',
        'POST admin/login' => 'public',      /* owner password, rate-limited */
        'GET admin/stats' => 'owner',
        'POST admin/action' => 'owner',
    );
    if ($seg0 === 'invite') $seg1 = null; /* /invite/<slug>: slug is data, not a route */
    $key = $method . ' ' . $seg0 . ($seg1 !== null && $seg1 !== '' ? '/' . $seg1 : '');
    return isset($table[$key]) ? $table[$key] : 'deny';
}

/* ---- view-once pub proof --------------------------------------------
 * GAP (audit): GET /messages?pub=<victim> was unauthenticated, so
 * anyone who knew a pubkey could consume that person's view-once
 * deliveries (DoS) and probe DM rooms (room id derives from the
 * two pubkeys). Fix: pub is honoured only with a fresh signed
 * proof binding pub+room; otherwise treat as anonymous (view-once
 * withheld, exactly like no pub today). */
function xg_pub_proof_ok($pub, $room, $proof) {
    if (!is_string($pub) || preg_match('/^[0-9a-f]{64}$/', $pub) !== 1) return false;
    if (!is_array($proof)) return false;
    if (($proof['pubkey'] ?? null) !== $pub) return false;
    $created = $proof['created_at'] ?? null;
    if (function_exists('xg_proof_fresh')) {
        if (!xg_proof_fresh($created)) return false;
    } elseif (!is_int($created) || $created < time() - 300 || $created > time() + 600) {
        return false; /* -5min replay bound, +10min clock-ahead leeway */
    }
    $tagsOk = false;
    if (is_array($proof['tags'] ?? null)) {
        foreach ($proof['tags'] as $t) {
            if (is_array($t) && ($t[0] ?? '') === 'g' && ($t[1] ?? '') === $room) $tagsOk = true;
        }
    }
    if (!$tagsOk) return false;
    if (!function_exists('xg_verify_nostr_event')) return false; /* fail closed */
    return xg_verify_nostr_event($proof) === true;
}

/* ---- 5,000 cap, atomically ------------------------------------------
 * GAP (audit): check-then-insert on COUNT(DISTINCT sender) races
 * (two new senders at 4,999 both pass) and full-scans the room.
 * Fix: room_members counter row locked FOR UPDATE in the publish
 * transaction; existing members always pass, new member past the
 * cap is refused, count is O(1). Falls back to the legacy count
 * until schema-phase4.sql is imported. */
function xg_cap_admit($pdo, $room, $pubkey) {
    if (!is_string($room) || strpos($room, 'gc-') !== 0) return true; /* DMs: 2 parties */
    if (!function_exists('xg_table_exists') || !xg_table_exists('room_members')
        || !xg_table_exists('room_counters')) {
        return null; /* schema not imported: caller legacy count (fail-closed) */
    }
    try {
        $st = $pdo->prepare('SELECT 1 FROM room_members WHERE room = ? AND pubkey = ? LIMIT 1');
        $st->execute(array($room, $pubkey));
        if ($st->fetch()) return true; /* existing member: never locked out */
    } catch (Throwable $e) {
        return false; /* fail closed for a sender we cannot prove is existing */
    }
    $ownTxn = !$pdo->inTransaction();
    try {
        if ($ownTxn) $pdo->beginTransaction();
        /* Counter row first, then lock it: two new senders at
           4,999 serialize on this row instead of both reading a
           stale count. A brand-new counter is reconciled from
           the roster (backfilled once from distinct senders)
           inside the same transaction, so a room that predates
           the schema starts from its real COUNT, not zero. */
        $ins = $pdo->prepare('INSERT IGNORE INTO room_counters (room, member_count) VALUES (?, 0)');
        $ins->execute(array($room));
        $created = (int)$ins->rowCount() === 1;
        $st = $pdo->prepare('SELECT member_count FROM room_counters WHERE room = ? FOR UPDATE');
        $st->execute(array($room));
        $row = $st->fetch();
        if (!$row) throw new RuntimeException('counter row missing');
        $count = (int)$row['member_count'];
        if ($created) {
            $bf = $pdo->prepare(
                'INSERT IGNORE INTO room_members (room, pubkey)
                 SELECT DISTINCT room, sender_pubkey FROM messages WHERE room = ?');
            $bf->execute(array($room));
            $cnt = $pdo->prepare('SELECT COUNT(*) AS c FROM room_members WHERE room = ?');
            $cnt->execute(array($room));
            $count = (int)$cnt->fetch()['c'];
            $upd = $pdo->prepare('UPDATE room_counters SET member_count = ? WHERE room = ?');
            $upd->execute(array($count, $room));
            /* The backfill may have just rostered this sender. */
            $st = $pdo->prepare('SELECT 1 FROM room_members WHERE room = ? AND pubkey = ? LIMIT 1');
            $st->execute(array($room, $pubkey));
            if ($st->fetch()) {
                if ($ownTxn) $pdo->commit();
                return true;
            }
        }
        if ($count >= 5000) {
            if ($ownTxn) $pdo->rollBack();
            return false;
        }
        $ins = $pdo->prepare('INSERT IGNORE INTO room_members (room, pubkey) VALUES (?, ?)');
        $ins->execute(array($room, $pubkey));
        if ((int)$ins->rowCount() === 1) {
            $upd = $pdo->prepare('UPDATE room_counters SET member_count = member_count + 1 WHERE room = ?');
            $upd->execute(array($room));
        }
        if ($ownTxn) $pdo->commit();
        return true;
    } catch (Throwable $e) {
        if ($ownTxn && $pdo->inTransaction()) $pdo->rollBack();
        xg_log_event('cap_admit_failed', array('reason' => get_class($e)));
        /* Fail closed for NEW senders: a cap we cannot verify
           must refuse the join, not wave member 5,001 in.
           Existing members already returned true above. */
        return false;
    }
}

/* Release a cap slot (leave / ban / removal): delete the
   roster row and decrement the counter in one transaction,
   floored at zero. Returns true when a slot was freed.
   $room null = every room (global pubkey ban). */
function xg_cap_release($pdo, $room, $pubkey) {
    if (!function_exists('xg_table_exists') || !xg_table_exists('room_members')
        || !xg_table_exists('room_counters')) {
        return false;
    }
    $ownTxn = !$pdo->inTransaction();
    try {
        if ($ownTxn) $pdo->beginTransaction();
        if ($room !== null) {
            $rooms = array($room);
        } else {
            $st = $pdo->prepare('SELECT room FROM room_members WHERE pubkey = ?');
            $st->execute(array($pubkey));
            $rooms = array();
            foreach ($st->fetchAll() as $r) $rooms[] = $r['room'];
        }
        $freed = false;
        foreach ($rooms as $r) {
            /* Lock the counter before touching the roster so a
               concurrent admit cannot interleave its increment. */
            $ins = $pdo->prepare('INSERT IGNORE INTO room_counters (room, member_count) VALUES (?, 0)');
            $ins->execute(array($r));
            $st = $pdo->prepare('SELECT member_count FROM room_counters WHERE room = ? FOR UPDATE');
            $st->execute(array($r));
            $st->fetch();
            $del = $pdo->prepare('DELETE FROM room_members WHERE room = ? AND pubkey = ?');
            $del->execute(array($r, $pubkey));
            if ((int)$del->rowCount() === 1) {
                $freed = true;
                $upd = $pdo->prepare(
                    'UPDATE room_counters SET member_count = GREATEST(0, member_count - 1) WHERE room = ?');
                $upd->execute(array($r));
            }
        }
        if ($ownTxn) $pdo->commit();
        return $freed;
    } catch (Throwable $e) {
        if ($ownTxn && $pdo->inTransaction()) $pdo->rollBack();
        xg_log_event('cap_release_failed', array('reason' => get_class($e)));
        return false;
    }
}

/* Reconcile counters against the roster COUNT (drift from a
   publish that admitted then failed, a manual edit, or the
   pre-schema era). Bounded rooms per call + deadline; the
   cron rides this until every counter equals COUNT(*).
   Also backfills roster rows for rooms with messages but no
   counter yet. Returns rooms reconciled. */
function xg_cap_reconcile($pdo, $maxRooms = 20, $deadlineTs = null) {
    if (!function_exists('xg_table_exists') || !xg_table_exists('room_members')
        || !xg_table_exists('room_counters')) {
        return 0;
    }
    if ($deadlineTs === null) $deadlineTs = time() + 10;
    $done = 0;
    try {
        /* Rooms whose counter disagrees with the roster, plus
           message rooms with no counter at all. */
        $st = $pdo->prepare(
            "SELECT room FROM (
                SELECT c.room AS room FROM room_counters c
                LEFT JOIN (SELECT room, COUNT(*) AS n FROM room_members GROUP BY room) m
                  ON m.room = c.room
                WHERE c.member_count <> COALESCE(m.n, 0)
                UNION
                SELECT DISTINCT room FROM messages
                WHERE room LIKE 'gc-%'
                  AND room NOT IN (SELECT room FROM room_counters)
             ) drift LIMIT ?");
        $st->bindValue(1, max(1, (int)$maxRooms), PDO::PARAM_INT);
        $st->execute();
        $rooms = array();
        foreach ($st->fetchAll() as $r) $rooms[] = $r['room'];
        foreach ($rooms as $room) {
            if (time() >= $deadlineTs) break;
            $ownTxn = !$pdo->inTransaction();
            try {
                if ($ownTxn) $pdo->beginTransaction();
                $ins = $pdo->prepare('INSERT IGNORE INTO room_counters (room, member_count) VALUES (?, 0)');
                $ins->execute(array($room));
                $lock = $pdo->prepare('SELECT member_count FROM room_counters WHERE room = ? FOR UPDATE');
                $lock->execute(array($room));
                $lock->fetch();
                $bf = $pdo->prepare(
                    'INSERT IGNORE INTO room_members (room, pubkey)
                     SELECT DISTINCT room, sender_pubkey FROM messages WHERE room = ?');
                $bf->execute(array($room));
                $upd = $pdo->prepare(
                    'UPDATE room_counters SET member_count =
                        (SELECT COUNT(*) FROM room_members WHERE room = ?)
                     WHERE room = ?');
                $upd->execute(array($room, $room));
                if ($ownTxn) $pdo->commit();
                $done++;
            } catch (Throwable $e) {
                if ($ownTxn && $pdo->inTransaction()) $pdo->rollBack();
                xg_log_event('cap_reconcile_failed', array('reason' => get_class($e)));
            }
        }
    } catch (Throwable $e) {
        xg_log_event('cap_reconcile_failed', array('reason' => get_class($e)));
    }
    return $done;
}

/* ---- fanout N+1 -------------------------------------------------------
 * One recipients query + one titles query for MANY rooms (cron
 * coalescing loop was per-room queries). Returns
 * [room => [subscription rows]], [room => title]. */
function xg_fanout_batch($pdo, $rooms) {
    $rooms = array_values(array_unique(array_filter($rooms, 'is_string')));
    if (!$rooms) return array(array(), array());
    $ph = implode(',', array_fill(0, count($rooms), '?'));
    $subs = array();
    try {
        $hasPub = function_exists('xg_table_has_column')
            && xg_table_has_column('push_subscriptions', 'pubkey');
        $hasQuiet = function_exists('xg_table_has_column')
            && xg_table_has_column('push_subscriptions', 'quiet_enabled');
        $cols = 'room, endpoint, endpoint_hash, p256dh, auth, device_id'
            . ($hasPub ? ', pubkey' : '')
            . ($hasQuiet ? ', quiet_enabled, quiet_start_min, quiet_end_min, tz_offset_min' : '')
            . ", (EXISTS (SELECT 1 FROM push_subscriptions pm"
            . " WHERE pm.endpoint_hash = push_subscriptions.endpoint_hash"
            . " AND pm.room = '!preview-off')) AS preview_off";
        $st = $pdo->prepare(
            'SELECT ' . $cols . ' FROM push_subscriptions WHERE room IN (' . $ph . ')'
        );
        $st->execute($rooms);
        foreach ($st->fetchAll() as $row) $subs[$row['room']][] = $row;
    } catch (Throwable $e) {
        xg_log_event('fanout_batch_failed', array('reason' => get_class($e)));
    }
    $titles = array();
    try {
        $st = $pdo->prepare('SELECT room, name FROM group_meta WHERE room IN (' . $ph . ')');
        $st->execute($rooms);
        foreach ($st->fetchAll() as $row) {
            if (is_string($row['name']) && trim($row['name']) !== '') {
                $titles[$row['room']] = trim($row['name']);
            }
        }
    } catch (Throwable $e) { /* titles fall back to app name */ }
    return array($subs, $titles);
}

/* ---- batched TTL deletes (cron locking) ------------------------------
 * GAP (audit): unbounded DELETEs in cron hold row locks for the
 * whole backlog. Delete in LIMIT batches until a deadline; the
 * next cron run continues. Returns rows deleted. */
function xg_batched_delete($pdo, $sqlWithLimit, $params, $deadlineTs, $maxBatches = 20, $batchSize = 1000) {
    if (stripos($sqlWithLimit, 'LIMIT') === false) return 0; /* never unbounded */
    $total = 0;
    for ($i = 0; $i < $maxBatches && time() < $deadlineTs; $i++) {
        $st = $pdo->prepare($sqlWithLimit);
        $st->execute($params);
        $n = (int)$st->rowCount();
        $total += $n;
        if ($n < $batchSize) break; /* short batch = backlog drained */
    }
    return $total;
}

/* Cron lock with owner + stale takeover: GET_LOCK alone can be
 * held by a hung run until connection death; heartbeat age in
 * xg_meta lets a later run report (not steal) a stuck lock. */
function xg_cron_lock_state($pdo) {
    try {
        $st = $pdo->query("SELECT IS_USED_LOCK('xg_cron') AS owner");
        $row = $st ? $st->fetch() : null;
        $age = function_exists('xg_cron_last_run_age') ? xg_cron_last_run_age() : null;
        return array(
            'held' => $row && $row['owner'] !== null,
            'heartbeatAgeSec' => $age,
            'stuck' => $row && $row['owner'] !== null && $age !== null && $age > 180,
        );
    } catch (Throwable $e) {
        return array('held' => false, 'heartbeatAgeSec' => null, 'stuck' => false);
    }
}

/* ---- media URL / MIME quarantine ------------------------------------ */
function xg_media_url_allowed($url) {
    if (!is_string($url) || $url === '' || strlen($url) > 2048) return false;
    $p = parse_url($url);
    if (!$p || ($p['scheme'] ?? '') !== 'https') return false;
    if (isset($p['user']) || isset($p['pass'])) return false;
    $host = strtolower($p['host'] ?? '');
    if ($host === '' || $host === 'localhost' || substr($host, -10) === '.localhost') return false;
    if (substr($host, -6) === '.local' || substr($host, -9) === '.internal') return false;
    if (preg_match('/^\d{1,3}(\.\d{1,3}){3}$/', $host)) return false; /* IP literal */
    if (strpos($host, ':') !== false) return false; /* IPv6 literal */
    return strpos($host, '.') !== false;
}

function xg_sniff_mime($head) {
    $h = (string)$head;
    if (strncmp($h, "\xFF\xD8\xFF", 3) === 0) return 'image/jpeg';
    if (strncmp($h, "\x89PNG", 4) === 0) return 'image/png';
    if (strncmp($h, 'GIF8', 4) === 0) return 'image/gif';
    if (strncmp($h, 'RIFF', 4) === 0 && substr($h, 8, 4) === 'WEBP') return 'image/webp';
    if (strncmp($h, '%PDF', 4) === 0) return 'application/pdf';
    if (strncmp($h, "PK\x03\x04", 4) === 0) return 'application/zip';
    if (substr($h, 4, 4) === 'ftyp') return 'video/mp4';
    if (strncmp($h, 'MZ', 2) === 0) return 'application/x-msdownload';
    if (strncmp($h, "\x7FELF", 4) === 0) return 'application/x-elf';
    if (strncmp($h, '#!', 2) === 0) return 'text/x-shellscript';
    return null;
}

/* ok | quarantine | reject — mirrors the native mediaVerdict. */
function xg_media_verdict($head, $declaredMime, $sizeBytes, $maxBytes = 2147483648) {
    if ($sizeBytes < 0 || $sizeBytes > $maxBytes) return 'reject';
    $sniffed = xg_sniff_mime($head);
    $dangerous = array('application/x-msdownload', 'application/x-elf', 'text/x-shellscript');
    if ($sniffed !== null && in_array($sniffed, $dangerous, true)) return 'quarantine';
    $declared = strtolower(trim(explode(';', (string)$declaredMime)[0]));
    if ($sniffed !== null && $declared !== '' && $declared !== 'application/octet-stream'
        && $sniffed !== $declared
        && !($sniffed === 'video/mp4' && strpos($declared, 'video/') === 0)
        && !($sniffed === 'application/zip' && (strpos($declared, 'zip') !== false
            || strpos($declared, 'officedocument') !== false || strpos($declared, 'apk') !== false))) {
        return 'quarantine';
    }
    return 'ok';
}

/* ---- resumable upload -------------------------------------------------
 * Chunk plan + checksum: a resumed session must present the same
 * size+sha256 it was created with; completion verifies the whole
 * file hash (hash_equals) and MIME verdict before anything is
 * handed a URL. Chunks are acked individually (idempotent). */
function xg_upload_missing_chunks($totalBytes, $chunkBytes, $acked) {
    if ($totalBytes <= 0 || $chunkBytes <= 0) return array();
    $count = (int)ceil($totalBytes / $chunkBytes);
    $out = array();
    for ($i = 0; $i < $count; $i++) {
        if (in_array($i, $acked, true)) continue;
        $out[] = array(
            'index' => $i,
            'start' => $i * $chunkBytes,
            'end' => min($totalBytes, ($i + 1) * $chunkBytes),
        );
    }
    return $out;
}

function xg_checksum_ok($expectedHex, $actualHex) {
    if (!is_string($expectedHex) || preg_match('/^[0-9a-f]{64}$/i', trim($expectedHex)) !== 1) {
        return false;
    }
    return hash_equals(strtolower(trim($expectedHex)), strtolower(trim((string)$actualHex)));
}

/* ---- batch publish validation -----------------------------------------
 * Max 50 items, dedupe inside the batch by idempotency key,
 * per-item results. Actual publish delegates to xg_publish_one()
 * (extracted from the single route — INTEGRATION.md step 1) so
 * signature/cap/DM-party checks can never diverge. */
function xg_batch_items($body) {
    $items = $body['items'] ?? null;
    if (!is_array($items) || count($items) < 1 || count($items) > 50) return null;
    $seen = array();
    $out = array();
    foreach ($items as $it) {
        if (!is_array($it)) return null;
        $key = $it['idempotencyKey'] ?? null;
        if (!is_string($key) || $key === '' || strlen($key) > 200) return null;
        if (isset($seen[$key])) continue; /* in-batch duplicate: one publish */
        $seen[$key] = true;
        $out[] = $it;
    }
    return $out;
}

/* ---- ACK cursor ---------------------------------------------------------
 * Monotonic per (device_hash, room): a replayed/stale ack never
 * rewinds. Lets cron trim push jobs + view-once rows per device. */
function xg_ack_advance($pdo, $deviceHash, $room, $upTo) {
    if (!function_exists('xg_table_exists') || !xg_table_exists('device_acks')) return false;
    try {
        $st = $pdo->prepare(
            'INSERT INTO device_acks (device_hash, room, ack_cursor) VALUES (?, ?, ?) '
            . 'ON DUPLICATE KEY UPDATE ack_cursor = GREATEST(ack_cursor, VALUES(ack_cursor))'
        );
        $st->execute(array($deviceHash, $room, max(0, (int)$upTo)));
        return true;
    } catch (Throwable $e) {
        return false;
    }
}

/* ---- token refresh / clock skew -----------------------------------------
 * Rotate: mint new, revoke old, same account+device. 60s leeway
 * on expiry absorbs client/server clock skew; a token expired by
 * more than the leeway still requires re-login. */
function xg_token_refresh($pdo, $oldTokenHash) {
    if (!function_exists('xg_mint_token')) return null;
    $ownTxn = !$pdo->inTransaction();
    try {
        if ($ownTxn) $pdo->beginTransaction();
        /* Lock the old row: two concurrent refreshes of the same
           token must mint exactly one successor, not two live
           sessions from one rotation. */
        $st = $pdo->prepare(
            'SELECT account_id, device_id, pubkey FROM account_tokens '
            . 'WHERE token_hash = ? AND expires_at > DATE_SUB(NOW(), INTERVAL 60 SECOND) LIMIT 1 FOR UPDATE'
        );
        $st->execute(array($oldTokenHash));
        $row = $st->fetch();
        if (!$row) {
            if ($ownTxn) $pdo->rollBack();
            return null;
        }
        $del = $pdo->prepare('DELETE FROM account_tokens WHERE token_hash = ?');
        $del->execute(array($oldTokenHash));
        if ((int)$del->rowCount() !== 1) {
            if ($ownTxn) $pdo->rollBack();
            return null;
        }
        $new = xg_mint_token((int)$row['account_id'], $row['device_id'] ?? null, $row['pubkey'] ?? null);
        if ($new === null) {
            if ($ownTxn) $pdo->rollBack(); /* old token restored */
            return null;
        }
        if ($ownTxn) $pdo->commit();
        return $new;
    } catch (Throwable $e) {
        if ($ownTxn && $pdo->inTransaction()) $pdo->rollBack();
        xg_log_event('token_refresh_failed', array('reason' => get_class($e)));
        return null;
    }
}
