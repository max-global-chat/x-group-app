<?php
/* X Group — device-first relay, explore, owner admin (phase 3).
 *
 * STAGED MODULE, not deployed by this commit. Deploy: copy to
 * public_html/api/device_first.php, import
 * schema-device-first.sql, add the two lines in
 * api.php.patch.txt, set owner_password_hash in config.php
 * (see config.device-first.example.php), parse-check, then hit
 * GET /api/explore.
 *
 * Device-first: the server is a RELAY ONLY. It holds encrypted
 * envelopes/chunks until the recipient's phone stores them and
 * ACKs, then the server copy is purged. TTLs are the backstop:
 * group 24-72h (admin-set, default 48), DM 72h, status 24h.
 *
 * E2EE IS PRESERVED. The server never decrypts, and the Super
 * Admin dashboard CANNOT read message content — stats and
 * moderation act on metadata only (counts, rooms, pubkeys,
 * reports). Monetization hooks are OFF by default, explore
 * only, and NO payments are enabled anywhere in this module.
 * The 5,000-member group cap is unchanged.
 */

function xg_df_categories() {
    return array('community','education','sports','music','tech','business','local','fun');
}

function xg_df_clamp_ttl($hours) {
    $h = is_numeric($hours) ? (int)$hours : 48;
    if ($h < 24) $h = 24;
    if ($h > 72) $h = 72;
    return $h;
}

function xg_df_ready() {
    return xg_table_exists('group_relay_settings');
}

function xg_df_monetization($pdo) {
    $enabled = false;
    try {
        if (xg_table_exists('owner_settings')) {
            $st = $pdo->prepare("SELECT v FROM owner_settings WHERE k = 'monetization_enabled' LIMIT 1");
            $st->execute();
            $row = $st->fetch();
            $enabled = $row && $row['v'] === '1';
        }
    } catch (Throwable $e) { $enabled = false; }
    /* paymentsEnabled is hard-false in this phase. */
    return array('enabled' => $enabled, 'paymentsEnabled' => false, 'scope' => 'explore-only');
}

function xg_df_group_row($row) {
    $members = isset($row['member_count']) ? (int)$row['member_count'] : 0;
    if ($members > 5000) $members = 5000;
    return array(
        'room' => $row['room'],
        'name' => $row['name'] !== null && $row['name'] !== '' ? $row['name'] : 'Group',
        'logo' => isset($row['logo']) ? $row['logo'] : '',
        'description' => isset($row['description']) ? $row['description'] : '',
        'category' => isset($row['category']) ? $row['category'] : 'community',
        'memberCount' => $members,
        'memberCap' => 5000,
        'isFull' => $members >= 5000,
        'visibility' => isset($row['visibility']) ? $row['visibility'] : 'private',
        'slug' => isset($row['slug']) ? $row['slug'] : null,
        'ttlHours' => xg_df_clamp_ttl(isset($row['ttl_hours']) ? $row['ttl_hours'] : 48),
        'verified' => !empty($row['verified']),
        'featured' => !empty($row['featured']),
        'sponsored' => !empty($row['sponsored']),
    );
}

/* Signed-proof gate for group-admin relay/explore writes, same
   model as POST /groups/meta: fresh kind-1 event, g tag = room,
   c tag = channel, content binds the exact write, signature
   verified fail-closed, signer must be a known member (and a
   server room admin when an admin list exists). */
function xg_df_admin_proof($body, $room, $channel, $expect) {
    $proof = isset($body['proof']) ? $body['proof'] : null;
    if (!is_array($proof)) xg_error(403, 'proof_required', 'a signed proof is required');
    if (($proof['kind'] ?? null) !== 1 || !xg_valid_pubkey($proof['pubkey'] ?? '')
        || !xg_valid_hex64($proof['id'] ?? '') || !xg_valid_hex128($proof['sig'] ?? '')) {
        xg_error(403, 'bad_proof', 'proof event is malformed');
    }
    $created = isset($proof['created_at']) ? $proof['created_at'] : null;
    if (!is_int($created) || abs(time() - $created) > 300) {
        xg_error(403, 'stale_proof', 'proof is not fresh');
    }
    $gOk = false; $cOk = false;
    if (isset($proof['tags']) && is_array($proof['tags'])) {
        foreach ($proof['tags'] as $t) {
            if (!is_array($t)) continue;
            if (($t[0] ?? '') === 'g' && ($t[1] ?? '') === $room) $gOk = true;
            if (($t[0] ?? '') === 'c' && ($t[1] ?? '') === $channel) $cOk = true;
        }
    }
    if (!$gOk || !$cOk) xg_error(403, 'bad_proof', 'proof tags do not bind this group');
    $content = (isset($proof['content']) && is_string($proof['content']))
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
    $signer = $proof['pubkey'];
    $pdo = xg_db();
    /* If the server has an admin list for this room, the caller
       must also present an account token for one of those
       admins. With no server list yet, a known member signer
       (has published here) may set relay/explore options. */
    try {
        $st = $pdo->prepare('SELECT COUNT(*) AS c FROM room_admins WHERE room = ?');
        $st->execute(array($room));
        $admins = (int)$st->fetch()['c'];
    } catch (Throwable $e) { $admins = 0; }
    if ($admins > 0) {
        $account = xg_token_account($body);
        if ($account === null || !xg_is_room_admin((int)$account['id'], $room)) {
            xg_error(403, 'not_admin', 'only a group admin can change this');
        }
    } else {
        $st = $pdo->prepare('SELECT 1 FROM messages WHERE room = ? AND sender_pubkey = ? LIMIT 1');
        $st->execute(array($room, $signer));
        if (!$st->fetch()) xg_error(403, 'not_member', 'only a known member can change this');
    }
    return $signer;
}

/* ---------------- Owner (Super Admin) auth ----------------
   Password checked against password_hash in server config
   (owner_password_hash). No credential exists in any client.
   Token: expiry + HMAC with owner_session_secret (falls back
   to cron_secret), 12h, verified in constant time. Fails
   closed when config is missing/placeholder. */

function xg_df_owner_secret() {
    $c = xg_config();
    $secret = isset($c['owner_session_secret']) ? (string)$c['owner_session_secret'] : '';
    if (strlen($secret) < 32) $secret = isset($c['cron_secret']) ? (string)$c['cron_secret'] : '';
    return strlen($secret) >= 16 ? $secret : '';
}

function xg_df_owner_token_issue() {
    $secret = xg_df_owner_secret();
    if ($secret === '') return null;
    $exp = time() + 12 * 3600;
    $nonce = bin2hex(random_bytes(16));
    $mac = hash_hmac('sha256', $exp . '.' . $nonce, $secret);
    return $exp . '.' . $nonce . '.' . $mac;
}

function xg_df_owner_authed() {
    $secret = xg_df_owner_secret();
    if ($secret === '') return false;
    $auth = isset($_SERVER['HTTP_AUTHORIZATION']) ? (string)$_SERVER['HTTP_AUTHORIZATION'] : '';
    if (stripos($auth, 'Bearer ') !== 0) return false;
    $parts = explode('.', trim(substr($auth, 7)));
    if (count($parts) !== 3) return false;
    list($exp, $nonce, $mac) = $parts;
    if (!ctype_digit($exp) || (int)$exp < time()) return false;
    $expect = hash_hmac('sha256', $exp . '.' . $nonce, $secret);
    return hash_equals($expect, $mac);
}

function xg_df_require_owner() {
    if (!xg_df_owner_authed()) xg_error(401, 'owner_only', 'owner sign-in required');
}

function xg_df_audit($pdo, $action, $target, $detail = '') {
    try {
        if (!xg_table_exists('moderation_actions')) return;
        $st = $pdo->prepare('INSERT INTO moderation_actions (action, target, detail, created_at) VALUES (?, ?, ?, ?)');
        $st->execute(array($action, substr((string)$target, 0, 160), substr((string)$detail, 0, 280), time()));
    } catch (Throwable $e) { /* audit is best-effort */ }
}

/* ---------------- Cleanup (cron) ----------------
   Purges relay copies past TTL: DM 72h, group per-admin TTL
   (24-72h, default 48), status 24h, media chunks with their
   message/expiry, plus stale acks/reports/broadcasts. Every
   sweep is feature-detected; a missing table skips, never
   fails the run. Returns counts (metadata only). */
function xg_df_cleanup($pdo) {
    $counts = array('dm' => 0, 'group' => 0, 'status' => 0, 'chunks' => 0,
                    'acks' => 0, 'reports' => 0, 'broadcasts' => 0);
    $run = function ($sql, $params = array()) use ($pdo) {
        try {
            $st = $pdo->prepare($sql);
            $st->execute($params);
            return (int)$st->rowCount();
        } catch (Throwable $e) { return 0; }
    };
    /* DM relay copies: 72h backstop (ACK purges sooner). */
    $counts['dm'] = $run(
        "DELETE FROM messages WHERE room LIKE 'dm-%' AND created_at < DATE_SUB(NOW(), INTERVAL 72 HOUR)");
    /* Group relay copies: per-group TTL, default 48h. */
    if (xg_df_ready()) {
        $counts['group'] = $run(
            "DELETE m FROM messages m
             LEFT JOIN group_relay_settings s ON s.room = m.room
             WHERE m.room NOT LIKE 'dm-%'
               AND m.created_at < DATE_SUB(NOW(), INTERVAL LEAST(72, GREATEST(24, COALESCE(s.ttl_hours, 48))) HOUR)");
    } else {
        $counts['group'] = $run(
            "DELETE FROM messages WHERE room NOT LIKE 'dm-%' AND created_at < DATE_SUB(NOW(), INTERVAL 48 HOUR)");
    }
    if (xg_table_exists('status_relay')) {
        $counts['status'] = $run(
            'DELETE FROM status_relay WHERE (expires_at IS NOT NULL AND expires_at <= NOW())
             OR created_at < DATE_SUB(NOW(), INTERVAL 24 HOUR)');
    }
    if (xg_table_exists('media_chunks')) {
        $counts['chunks'] = $run(
            'DELETE c FROM media_chunks c
             LEFT JOIN messages m ON m.room = c.room AND m.message_id = c.message_id
             WHERE m.id IS NULL
                OR (c.expires_at IS NOT NULL AND c.expires_at <= NOW())
                OR c.created_at < DATE_SUB(NOW(), INTERVAL 72 HOUR)');
    }
    if (xg_table_exists('relay_acks')) {
        $counts['acks'] = $run('DELETE FROM relay_acks WHERE acked_at < ?', array(time() - 7 * 86400));
    }
    if (xg_table_exists('reports')) {
        $counts['reports'] = $run(
            "DELETE FROM reports WHERE status <> 'open' AND created_at < ?", array(time() - 90 * 86400));
    }
    if (xg_table_exists('broadcasts')) {
        $counts['broadcasts'] = $run('DELETE FROM broadcasts WHERE created_at < ?', array(time() - 30 * 86400));
    }
    return $counts;
}

/* ---------------- Router ----------------
   Returns true when a device-first route matched (xg_json
   exits on success/error). Call before api.php's final 404. */
function xg_df_route($method, $seg) {
    $head = $seg(0);
    if (!in_array($head, array('relay','explore','invite','reports','admin','announcements'), true)
        && !($head === 'groups' && in_array($seg(1), array('ttl','visibility'), true))) {
        return false;
    }
    if (!xg_df_ready() && $head !== 'admin') {
        xg_error(503, 'device_first_unavailable', 'device-first schema is not imported yet');
    }
    $pdo = xg_db();

    /* POST /api/relay/ack — "stored on my device, purge yours".
       DM: recipient ACK purges immediately (sender ACK does
       not). Group: purge when every known member ACKed; TTL
       covers members who never return. Ids only, no content. */
    if ($method === 'POST' && $head === 'relay' && $seg(1) === 'ack') {
        $body = xg_input();
        if (!xg_rate_limit('ack:ip:' . xg_client_ip(), 600, 60)) xg_error(429, 'rate_limited', 'too many requests');
        $room = isset($body['room']) ? $body['room'] : null;
        if (!xg_valid_room($room)) xg_error(400, 'bad_room', 'room is missing or invalid');
        $ids = isset($body['messageIds']) && is_array($body['messageIds']) ? $body['messageIds'] : array();
        $deviceId = isset($body['deviceId']) && is_string($body['deviceId']) ? substr($body['deviceId'], 0, 128) : '';
        $pubkey = isset($body['pubkey']) && xg_valid_pubkey($body['pubkey']) ? $body['pubkey'] : null;
        if ($deviceId === '' || count($ids) === 0 || count($ids) > 200) {
            xg_error(400, 'bad_ack', 'deviceId and 1-200 messageIds are required');
        }
        if (xg_is_dm_room($room) && $pubkey !== null && !xg_dm_sender_is_party($room, $pubkey)) {
            xg_error(403, 'not_party', 'only a party to this DM can ACK it');
        }
        $purged = 0;
        foreach ($ids as $mid) {
            if (!is_string($mid) || $mid === '' || strlen($mid) > 128) continue;
            $st = $pdo->prepare(
                'INSERT INTO relay_acks (room, message_id, device_id, pubkey, acked_at)
                 VALUES (?, ?, ?, ?, ?) ON DUPLICATE KEY UPDATE acked_at = VALUES(acked_at), pubkey = VALUES(pubkey)');
            $st->execute(array($room, $mid, $deviceId, $pubkey, time()));
            $st = $pdo->prepare('SELECT sender_pubkey FROM messages WHERE room = ? AND message_id = ? LIMIT 1');
            $st->execute(array($room, $mid));
            $msg = $st->fetch();
            if (!$msg) continue;
            $sender = $msg['sender_pubkey'];
            if ($pubkey !== null && $pubkey === $sender) continue; /* sender ACK never purges */
            if (xg_is_dm_room($room)) {
                $del = $pdo->prepare('DELETE FROM messages WHERE room = ? AND message_id = ?');
                $del->execute(array($room, $mid));
                $purged += (int)$del->rowCount();
            } else {
                /* Group: all known members (distinct senders
                   seen in this room) must have ACKed. */
                $st = $pdo->prepare('SELECT COUNT(DISTINCT sender_pubkey) AS c FROM messages WHERE room = ?');
                $st->execute(array($room));
                $known = max(1, (int)$st->fetch()['c']);
                $st = $pdo->prepare(
                    'SELECT COUNT(DISTINCT pubkey) AS c FROM relay_acks
                     WHERE room = ? AND message_id = ? AND pubkey IS NOT NULL AND pubkey <> ?');
                $st->execute(array($room, $mid, $sender));
                $acked = (int)$st->fetch()['c'];
                if ($acked >= $known - 1) {
                    $del = $pdo->prepare('DELETE FROM messages WHERE room = ? AND message_id = ?');
                    $del->execute(array($room, $mid));
                    $purged += (int)$del->rowCount();
                }
            }
            if ($purged > 0 && xg_table_exists('media_chunks')) {
                try {
                    $del = $pdo->prepare('DELETE FROM media_chunks WHERE room = ? AND message_id = ?');
                    $del->execute(array($room, $mid));
                } catch (Throwable $e) { /* chunks also expire by TTL */ }
            }
        }
        xg_json(array('ok' => true, 'purged' => $purged));
    }

    /* POST /api/groups/ttl — group-admin relay TTL 24-72h. */
    if ($method === 'POST' && $head === 'groups' && $seg(1) === 'ttl') {
        $body = xg_input();
        $room = isset($body['room']) ? $body['room'] : null;
        if (!xg_valid_room($room) || xg_is_dm_room($room)) xg_error(400, 'bad_room', 'room is missing or invalid');
        $ttl = xg_df_clamp_ttl(isset($body['ttlHours']) ? $body['ttlHours'] : 48);
        xg_df_admin_proof($body, $room, 'relayttl', array(
            'type' => 'relay-ttl', 'room' => $room, 'ttlHours' => $ttl));
        $st = $pdo->prepare(
            'INSERT INTO group_relay_settings (room, ttl_hours, updated_at) VALUES (?, ?, ?)
             ON DUPLICATE KEY UPDATE ttl_hours = VALUES(ttl_hours), updated_at = VALUES(updated_at)');
        $st->execute(array($room, $ttl, time()));
        xg_json(array('ok' => true, 'room' => $room, 'ttlHours' => $ttl));
    }

    /* POST /api/groups/visibility — public/private + category
       + invite slug + description. Private = hidden from
       explore and invite preview. Default is private. */
    if ($method === 'POST' && $head === 'groups' && $seg(1) === 'visibility') {
        $body = xg_input();
        $room = isset($body['room']) ? $body['room'] : null;
        if (!xg_valid_room($room) || xg_is_dm_room($room)) xg_error(400, 'bad_room', 'room is missing or invalid');
        $visibility = (isset($body['visibility']) && $body['visibility'] === 'public') ? 'public' : 'private';
        $category = isset($body['category']) && in_array($body['category'], xg_df_categories(), true)
            ? $body['category'] : 'community';
        $slug = isset($body['slug']) && is_string($body['slug']) ? strtolower(trim($body['slug'])) : null;
        if ($slug === '') $slug = null;
        if ($slug !== null && preg_match('/^[a-z0-9](?:[a-z0-9-]{1,38}[a-z0-9])?$/', $slug) !== 1) {
            xg_error(400, 'bad_slug', 'slug must be 3-40 lowercase letters, digits or hyphens');
        }
        if ($slug !== null && in_array($slug, array('admin','api','explore','join','x-group','support','official'), true)) {
            xg_error(409, 'slug_reserved', 'that invite name is reserved');
        }
        $description = isset($body['description']) && is_string($body['description'])
            ? substr(trim((string)preg_replace('/[\x00-\x1F\x7F]/u', '', $body['description'])), 0, 280) : '';
        xg_df_admin_proof($body, $room, 'explore', array(
            'type' => 'group-visibility', 'room' => $room, 'visibility' => $visibility));
        if ($slug !== null) {
            $st = $pdo->prepare('SELECT room FROM group_relay_settings WHERE slug = ? AND room <> ? LIMIT 1');
            $st->execute(array($slug, $room));
            if ($st->fetch()) xg_error(409, 'slug_taken', 'that invite name is already taken');
        }
        $st = $pdo->prepare(
            'INSERT INTO group_relay_settings (room, visibility, category, slug, description, updated_at)
             VALUES (?, ?, ?, ?, ?, ?)
             ON DUPLICATE KEY UPDATE visibility = VALUES(visibility), category = VALUES(category),
               slug = VALUES(slug), description = VALUES(description), updated_at = VALUES(updated_at)');
        $st->execute(array($room, $visibility, $category, $slug, $description, time()));
        xg_json(array('ok' => true, 'room' => $room, 'visibility' => $visibility,
                      'category' => $category, 'slug' => $slug));
    }

    /* GET /api/explore?category=&q= — public groups only.
       Private/suspended groups never appear. */
    if ($method === 'GET' && $head === 'explore' && $seg(1) === null) {
        if (!xg_rate_limit('explore:ip:' . xg_client_ip(), 300, 60)) xg_error(429, 'rate_limited', 'too many requests');
        $category = isset($_GET['category']) ? (string)$_GET['category'] : '';
        $q = isset($_GET['q']) ? substr(trim((string)$_GET['q']), 0, 64) : '';
        $sql = "SELECT s.room, s.category, s.slug, s.description, s.ttl_hours,
                       s.verified, s.featured, s.sponsored, s.visibility,
                       gm.name, gm.logo,
                       (SELECT COUNT(DISTINCT m.sender_pubkey) FROM messages m WHERE m.room = s.room) AS member_count
                FROM group_relay_settings s
                LEFT JOIN group_meta gm ON gm.room = s.room
                WHERE s.visibility = 'public' AND s.suspended = 0";
        $params = array();
        if (in_array($category, xg_df_categories(), true)) {
            $sql .= ' AND s.category = ?';
            $params[] = $category;
        }
        if ($q !== '') {
            $sql .= ' AND (gm.name LIKE ? OR s.description LIKE ? OR s.slug LIKE ?)';
            $like = '%' . str_replace(array('%','_'), array('\\%','\\_'), $q) . '%';
            $params[] = $like; $params[] = $like; $params[] = $like;
        }
        $sql .= ' ORDER BY s.featured DESC, member_count DESC LIMIT 100';
        $st = $pdo->prepare($sql);
        $st->execute($params);
        $groups = array();
        foreach ($st->fetchAll() as $row) $groups[] = xg_df_group_row($row);
        xg_json(array('ok' => true, 'groups' => $groups,
                      'categories' => xg_df_categories(),
                      'monetization' => xg_df_monetization($pdo)));
    }

    /* GET /api/invite/<slug> — invite preview (name/logo/
       members/category) before Join Now. Private = 404. */
    if ($method === 'GET' && $head === 'invite' && $seg(1) !== null) {
        if (!xg_rate_limit('invite:ip:' . xg_client_ip(), 300, 60)) xg_error(429, 'rate_limited', 'too many requests');
        $slug = strtolower((string)$seg(1));
        if (preg_match('/^[a-z0-9](?:[a-z0-9-]{1,38}[a-z0-9])?$/', $slug) !== 1) {
            xg_error(404, 'not_found', 'invite not found');
        }
        $st = $pdo->prepare(
            "SELECT s.room, s.category, s.slug, s.description, s.ttl_hours,
                    s.verified, s.featured, s.sponsored, s.visibility,
                    gm.name, gm.logo,
                    (SELECT COUNT(DISTINCT m.sender_pubkey) FROM messages m WHERE m.room = s.room) AS member_count
             FROM group_relay_settings s
             LEFT JOIN group_meta gm ON gm.room = s.room
             WHERE s.slug = ? AND s.visibility = 'public' AND s.suspended = 0 LIMIT 1");
        $st->execute(array($slug));
        $row = $st->fetch();
        if (!$row) xg_error(404, 'not_found', 'invite not found');
        xg_json(array('ok' => true, 'group' => xg_df_group_row($row)));
    }

    /* POST /api/reports — metadata-only report. Content is
       never accepted here (E2EE: the server cannot read it). */
    if ($method === 'POST' && $head === 'reports' && $seg(1) === null) {
        $body = xg_input();
        if (!xg_rate_limit('report:ip:' . xg_client_ip(), 30, 60)) xg_error(429, 'rate_limited', 'too many reports');
        $room = isset($body['room']) ? $body['room'] : null;
        if (!xg_valid_room($room)) xg_error(400, 'bad_room', 'room is missing or invalid');
        $reporter = isset($body['reporterPubkey']) ? $body['reporterPubkey'] : null;
        if (!xg_valid_pubkey($reporter)) xg_error(400, 'bad_reporter', 'reporterPubkey is required');
        $reported = isset($body['reportedPubkey']) && xg_valid_pubkey($body['reportedPubkey'])
            ? $body['reportedPubkey'] : null;
        $reason = isset($body['reason']) && is_string($body['reason'])
            ? substr(trim((string)preg_replace('/[\x00-\x1F\x7F]/u', '', $body['reason'])), 0, 280) : '';
        $st = $pdo->prepare(
            'INSERT INTO reports (room, reported_pubkey, reporter_pubkey, reason, created_at)
             VALUES (?, ?, ?, ?, ?)');
        $st->execute(array($room, $reported, $reporter, $reason, time()));
        xg_json(array('ok' => true));
    }

    /* GET /api/announcements — latest owner broadcast. */
    if ($method === 'GET' && $head === 'announcements' && $seg(1) === null) {
        $items = array();
        if (xg_table_exists('broadcasts')) {
            $st = $pdo->query('SELECT id, text, created_at FROM broadcasts ORDER BY id DESC LIMIT 5');
            foreach ($st->fetchAll() as $row) {
                $items[] = array('id' => (int)$row['id'], 'text' => $row['text'],
                                 'createdAt' => (int)$row['created_at']);
            }
        }
        xg_json(array('ok' => true, 'announcements' => $items));
    }

    /* POST /api/admin/login — owner only, rate-limited,
       fail-closed without a real password hash in config. */
    if ($method === 'POST' && $head === 'admin' && $seg(1) === 'login') {
        $body = xg_input();
        if (!xg_rate_limit('owner:ip:' . xg_client_ip(), 10, 300)) {
            xg_error(429, 'rate_limited', 'too many attempts. Wait a few minutes.');
        }
        $c = xg_config();
        $hash = isset($c['owner_password_hash']) ? (string)$c['owner_password_hash'] : '';
        $password = isset($body['password']) && is_string($body['password']) ? $body['password'] : '';
        if ($hash === '' || strpos($hash, 'REPLACE') === 0 || $password === ''
            || !password_verify($password, $hash)) {
            xg_error(401, 'owner_only', 'incorrect owner password');
        }
        $token = xg_df_owner_token_issue();
        if ($token === null) xg_error(503, 'owner_unconfigured', 'owner session secret is not configured');
        xg_df_audit($pdo, 'owner_login', '');
        xg_json(array('ok' => true, 'token' => $token, 'expiresInSec' => 12 * 3600));
    }

    /* GET /api/admin/stats — DAU/MAU/groups/relay/disk.
       Metadata only; no message content exists to show. */
    if ($method === 'GET' && $head === 'admin' && $seg(1) === 'stats') {
        xg_df_require_owner();
        $one = function ($sql, $params = array()) use ($pdo) {
            try {
                $st = $pdo->prepare($sql);
                $st->execute($params);
                $row = $st->fetch();
                return $row ? (int)array_values($row)[0] : 0;
            } catch (Throwable $e) { return 0; }
        };
        $dau = $one('SELECT COUNT(DISTINCT sender_pubkey) FROM messages WHERE created_at >= DATE_SUB(NOW(), INTERVAL 1 DAY)');
        $mau = $one('SELECT COUNT(DISTINCT sender_pubkey) FROM messages WHERE created_at >= DATE_SUB(NOW(), INTERVAL 30 DAY)');
        $groups = $one("SELECT COUNT(DISTINCT room) FROM messages WHERE room LIKE 'gc-%'");
        $publicGroups = xg_df_ready()
            ? $one("SELECT COUNT(*) FROM group_relay_settings WHERE visibility = 'public' AND suspended = 0") : 0;
        $relayMessages = $one('SELECT COUNT(*) FROM messages');
        $relayChunks = xg_table_exists('media_chunks') ? $one('SELECT COUNT(*) FROM media_chunks') : 0;
        $openReports = xg_table_exists('reports')
            ? $one("SELECT COUNT(*) FROM reports WHERE status = 'open'") : 0;
        $diskBytes = $one(
            'SELECT COALESCE(SUM(data_length + index_length), 0) FROM information_schema.TABLES WHERE table_schema = DATABASE()');
        xg_json(array(
            'ok' => true, 'dau' => $dau, 'mau' => $mau,
            'groups' => $groups, 'publicGroups' => $publicGroups,
            'relayMessages' => $relayMessages, 'relayChunks' => $relayChunks,
            'diskBytes' => $diskBytes,
            'diskFreeBytes' => (int)@disk_free_space(__DIR__),
            'openReports' => $openReports,
            'monetization' => xg_df_monetization($pdo),
            'e2eeNote' => 'Metadata only. E2EE message content cannot be read by the owner or the server.',
        ));
    }

    /* POST /api/admin/action — moderation + controls.
       verify/suspend group, ban/unban pubkey, resolve report,
       cleanup, TTL default, broadcast, monetization hooks.
       Metadata only; cannot read/decrypt E2EE content. */
    if ($method === 'POST' && $head === 'admin' && $seg(1) === 'action') {
        xg_df_require_owner();
        $body = xg_input();
        $action = isset($body['action']) && is_string($body['action']) ? $body['action'] : '';
        $target = isset($body['target']) && is_string($body['target']) ? trim($body['target']) : '';
        $message = 'Done.';
        $extra = array();
        if ($action === 'cleanup') {
            $extra['cleaned'] = xg_df_cleanup($pdo);
            $message = 'Cleanup finished.';
        } elseif ($action === 'broadcast') {
            $text = isset($body['text']) && is_string($body['text'])
                ? substr(trim((string)preg_replace('/[\x00-\x1F\x7F]/u', '', $body['text'])), 0, 280) : '';
            if ($text === '') xg_error(400, 'bad_text', 'announcement text is required');
            $st = $pdo->prepare('INSERT INTO broadcasts (text, created_at) VALUES (?, ?)');
            $st->execute(array($text, time()));
            $message = 'Announcement published.';
        } elseif ($action === 'set_monetization') {
            /* Hooks only (verified/featured/sponsor in explore).
               No payments exist to enable. */
            $on = !empty($body['enabled']) ? '1' : '0';
            $st = $pdo->prepare(
                "INSERT INTO owner_settings (k, v) VALUES ('monetization_enabled', ?)
                 ON DUPLICATE KEY UPDATE v = VALUES(v)");
            $st->execute(array($on));
            $message = $on === '1' ? 'Explore hooks on. Payments remain disabled.'
                                   : 'Explore hooks off.';
        } elseif ($action === 'set_default_ttl') {
            $ttl = xg_df_clamp_ttl(isset($body['ttlHours']) ? $body['ttlHours'] : 48);
            $st = $pdo->prepare(
                "INSERT INTO owner_settings (k, v) VALUES ('default_group_ttl_hours', ?)
                 ON DUPLICATE KEY UPDATE v = VALUES(v)");
            $st->execute(array((string)$ttl));
            $message = 'Default group relay TTL set to ' . $ttl . 'h.';
        } elseif (in_array($action, array('verify_group','feature_group','sponsor_group','suspend_group','unsuspend_group'), true)) {
            if (!xg_valid_room($target) || xg_is_dm_room($target)) xg_error(400, 'bad_room', 'target must be a group room');
            $col = array('verify_group' => 'verified', 'feature_group' => 'featured',
                         'sponsor_group' => 'sponsored', 'suspend_group' => 'suspended',
                         'unsuspend_group' => 'suspended');
            $val = $action === 'unsuspend_group' ? 0 : 1;
            $st = $pdo->prepare(
                'INSERT INTO group_relay_settings (room, ' . $col[$action] . ', updated_at) VALUES (?, ?, ?)
                 ON DUPLICATE KEY UPDATE ' . $col[$action] . ' = VALUES(' . $col[$action] . '), updated_at = VALUES(updated_at)');
            $st->execute(array($target, $val, time()));
            $message = 'Group updated.';
        } elseif ($action === 'ban_pubkey' || $action === 'unban_pubkey') {
            if (!xg_valid_pubkey($target)) xg_error(400, 'bad_pubkey', 'target must be a pubkey');
            if ($action === 'ban_pubkey') {
                $st = $pdo->prepare(
                    'INSERT INTO banned_pubkeys (pubkey, reason, created_at) VALUES (?, ?, ?)
                     ON DUPLICATE KEY UPDATE reason = VALUES(reason)');
                $st->execute(array($target, 'owner action', time()));
                $message = 'Pubkey banned from server relay.';
            } else {
                $st = $pdo->prepare('DELETE FROM banned_pubkeys WHERE pubkey = ?');
                $st->execute(array($target));
                $message = 'Pubkey unbanned.';
            }
        } elseif ($action === 'resolve_report' || $action === 'dismiss_report') {
            $id = isset($body['id']) ? (int)$body['id'] : 0;
            if ($id < 1) xg_error(400, 'bad_id', 'report id is required');
            $st = $pdo->prepare('UPDATE reports SET status = ?, resolved_at = ? WHERE id = ?');
            $st->execute(array($action === 'resolve_report' ? 'resolved' : 'dismissed', time(), $id));
            $message = 'Report updated.';
        } else {
            xg_error(400, 'bad_action', 'unknown admin action');
        }
        xg_df_audit($pdo, $action, $target);
        xg_json(array_merge(array('ok' => true, 'message' => $message), $extra));
    }

    return false;
}
