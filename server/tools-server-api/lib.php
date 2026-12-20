<?php
/* X Group — server API shared library (tools/server-api/lib.php).
 *
 * Plain PHP 8.3 + PDO MySQL. No framework, no Composer, no
 * external dependency. Only lib.php, api.php and webpush.php are
 * uploaded to the server, plus config.php (created ON THE SERVER
 * from config.php.example — never committed to the repo).
 *
 * Security rules this file enforces:
 *  - Prepared statements everywhere (no interpolated SQL, ever).
 *  - Passwords only as password_hash() (bcrypt) hashes.
 *  - Account tokens are random_bytes(32), stored only as SHA-256
 *    hashes, with an expiry. The plaintext token is returned once,
 *    at register/login, and never stored or logged.
 *  - The cron secret is compared with hash_equals().
 *  - Envelope contents are NEVER logged (only metadata: room,
 *    sender pubkey, sizes, ids).
 *  - JSON in, JSON out. CORS allows the app origin only.
 *  - Security audit track B (13 Dec 2026): errors never leak
 *    internals (display_errors off + a generic exception
 *    handler), rate limits are one atomic upsert (no parallel
 *    race past the limit), tokens are header/body only (never
 *    in a URL, where they would land in logs and history).
 */

/* Never render PHP errors/warnings to a client: they leak file
   paths and SQL. Log them instead. An uncaught exception (e.g.
   a PDO failure on a path without its own try/catch) answers a
   generic 500 — for go.php (HTML) a plain line, for the API
   the usual JSON error shape. */
ini_set('display_errors', '0');
ini_set('log_errors', '1');
set_exception_handler(function ($e) {
    error_log('x-group api: uncaught ' . get_class($e) . ': ' . $e->getMessage());
    if (!headers_sent()) {
        http_response_code(500);
        header('X-Content-Type-Options: nosniff');
        header('Cache-Control: no-store');
        $script = isset($_SERVER['SCRIPT_FILENAME']) ? basename((string)$_SERVER['SCRIPT_FILENAME']) : '';
        if ($script === 'go.php') {
            header('Content-Type: text/plain; charset=utf-8');
            echo 'temporarily unavailable';
        } else {
            header('Content-Type: application/json; charset=utf-8');
            echo json_encode(array('ok' => false, 'error' => 'server_error', 'message' => 'internal error'));
        }
    }
});

/* Load config.php ONCE per request and cache it. Every reader
   (xg_config, xg_db_try, xg_rate_key) shares this loader: the
   file must never be require()d twice in one request — a
   config that declares constants/functions/classes fatals on
   the second include, and that is exactly what broke every
   rate-limited route (register/login included) when
   xg_rate_key() started requiring config.php on top of
   xg_db_try()'s require (18 Dec 2026 live bug: health/vapid,
   which never rate-limit, stayed up; everything else 500'd).
   Returns the config array, or null when missing/unreadable/
   not an array — never exits, never throws. */
function xg_config_try() {
    static $cfg = null;
    static $tried = false;
    if ($tried) return $cfg;
    $tried = true;
    try {
        $file = __DIR__ . '/config.php';
        if (!is_file($file)) return null;
        $c = require $file;
        if (is_array($c)) $cfg = $c;
    } catch (Throwable $e) {
        error_log('x-group api: config load failed: ' . $e->getMessage());
        $cfg = null;
    }
    return $cfg;
}

function xg_config() {
    $cfg = xg_config_try();
    if ($cfg === null) xg_error(500, 'server_misconfigured', 'server is not configured');
    return $cfg;
}

/* Connect, or return null (never exits). go.php uses this so a
   database outage still redirects the visitor to the app with
   default preview tags instead of a JSON 500. The handle is
   cached and shared with xg_db(). */
function xg_db_try() {
    static $pdo = null;
    static $tried = false;
    if ($tried) return $pdo;
    $tried = true;
    try {
        $c = xg_config_try();
        if (!is_array($c) || !isset($c['db_host'], $c['db_name'], $c['db_user'], $c['db_pass'])) return null;
        $dsn = 'mysql:host=' . $c['db_host'] . ';dbname=' . $c['db_name'] . ';charset=utf8mb4';
        $pdo = new PDO($dsn, $c['db_user'], $c['db_pass'], array(
            PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,
            PDO::ATTR_DEFAULT_FETCH_MODE => PDO::FETCH_ASSOC,
            PDO::ATTR_EMULATE_PREPARES => false,
            PDO::ATTR_TIMEOUT => 5,
        ));
    } catch (Throwable $e) {
        error_log('x-group api: db connect failed: ' . $e->getMessage());
        $pdo = null;
    }
    return $pdo;
}

function xg_db() {
    $pdo = xg_db_try();
    if ($pdo === null) xg_error(500, 'db_unavailable', 'database unavailable');
    return $pdo;
}

function xg_json($data, $status = 200) {
    http_response_code($status);
    header('Content-Type: application/json; charset=utf-8');
    header('Cache-Control: no-store');
    header('X-Content-Type-Options: nosniff');
    header('Referrer-Policy: no-referrer');
    header("Content-Security-Policy: default-src 'none'; sandbox");
    echo json_encode($data, JSON_UNESCAPED_SLASHES | JSON_INVALID_UTF8_SUBSTITUTE);
    exit;
}

function xg_error($status, $code, $msg) {
    /* time/serverTime on EVERY error: a client whose clock is
       skewed past the proof-freshness window can resync from
       the stale_proof answer itself and retry once with a
       server-adjusted created_at, instead of failing every
       registration forever. Additive; old clients ignore it. */
    xg_json(array('ok' => false, 'error' => $code, 'message' => $msg,
        'time' => time(), 'serverTime' => time()), $status);
}

/* Signed-proof freshness, one window everywhere (push/FCM
   registration, group meta, relay ACK, directory, usernames
   keep their own longer window): at most 5 minutes old (replay
   bound), at most 10 minutes in the future (device clocks run
   ahead; the publish-event window already allows +600s).
   A proof outside this is stale_proof and the error carries
   server time for resync (see xg_error). */
function xg_proof_fresh($created) {
    if (!is_int($created)) return false;
    $now = time();
    return $created >= $now - 300 && $created <= $now + 600;
}

/* CORS: the app origins only, nothing else. The API is a
   same-project backend, not a public API — a browser from any
   other origin gets no CORS headers and the preflight fails. */
function xg_cors() {
    /* ONLY the permanent app origin. The retired
       global-chat.is-a.dev registration was deleted, so that
       subdomain could one day be re-registered by someone else;
       it must not stay CORS-trusted. */
    $allowed = array('https://x-group.is-a.dev');
    header('Vary: Origin');
    $origin = isset($_SERVER['HTTP_ORIGIN']) ? $_SERVER['HTTP_ORIGIN'] : '';
    if (in_array($origin, $allowed, true)) {
        header('Access-Control-Allow-Origin: ' . $origin);
        header('Access-Control-Allow-Methods: GET, POST, DELETE, OPTIONS');
        header('Access-Control-Allow-Headers: Content-Type, Authorization, X-Cron-Secret, X-XG-Proof');
        header('Access-Control-Max-Age: 86400');
    }
    if (($_SERVER['REQUEST_METHOD'] ?? 'GET') === 'OPTIONS') {
        http_response_code(204);
        exit;
    }
}

/* Decode a JSON request body. Returns [] for an empty body.
   Enforces a 256 KB cap so a flood cannot fill memory. The
   account-recovery routes pass a larger cap: an encrypted
   identity bundle may be up to 1,500,000 chars, and JSON
   string escaping makes the wire body larger still. Those
   routes rate-limit (and, for /auth/bundle, authenticate)
   BEFORE reading the body. */
function xg_input($maxBytes = 256 * 1024) {
    /* Reject on the declared length BEFORE reading the body
       into memory (a chunked body is still capped below). */
    $declared = isset($_SERVER['CONTENT_LENGTH']) ? (int)$_SERVER['CONTENT_LENGTH'] : 0;
    if ($declared > $maxBytes) xg_error(413, 'too_large', 'request body too large');
    $raw = file_get_contents('php://input');
    if ($raw === false || $raw === '') return array();
    if (strlen($raw) > $maxBytes) xg_error(413, 'too_large', 'request body too large');
    $d = json_decode($raw, true);
    if (!is_array($d)) xg_error(400, 'bad_json', 'request body is not valid JSON');
    return $d;
}

/* Room ids are the app's own ids ONLY, exact formats (audit #5:
   the old loose pattern accepted almost anything, so junk rooms
   could be created and filled):
   - the default group 'max-global-chat-v1',
   - created groups 'gc-' + exactly 10 lowercase base-36 chars
     (what newGroupId() produces),
   - 1-to-1 rooms 'dm-<24hex>-<24hex>'.
   Anything else is rejected everywhere (publish, poll, meta,
   subscribe, go.php). */
function xg_valid_room($room) {
    if (!is_string($room)) return false;
    if ($room === 'max-global-chat-v1') return true;
    if (preg_match('/^gc-[a-z0-9]{10}$/', $room) === 1) return true;
    if (preg_match('/^dm-[0-9a-f]{24}-[0-9a-f]{24}$/', $room) === 1) return true;
    return false;
}

/* Strict group cap: 5,000 members maximum, exactly. No >5,000
   mode. The server has no roster; its enforceable surface is
   push registration — a room may have at most 5,000 distinct
   registered devices across Web Push + FCM. A device already
   registered for the room always re-registers (existing members
   are never locked out); a NEW device beyond the cap has that
   room dropped from its registration and reported in fullRooms.
   Client meta memberCount enforcement covers join/invite. */
define('XG_GROUP_MEMBER_CAP', 5000);
function xg_room_registered_device_count($pdo, $room) {
    $count = 0;
    try {
        if (xg_table_exists('push_subscriptions')) {
            $st = $pdo->prepare('SELECT COUNT(DISTINCT endpoint_hash) FROM push_subscriptions WHERE room = ?');
            $st->execute(array($room));
            $count += (int)$st->fetchColumn();
        }
    } catch (Throwable $e) { return XG_GROUP_MEMBER_CAP; /* fail closed: an unreadable count must not admit past the cap */ }
    try {
        if (xg_table_exists('fcm_device_rooms')) {
            $st = $pdo->prepare('SELECT COUNT(DISTINCT token_hash) FROM fcm_device_rooms WHERE room = ?');
            $st->execute(array($room));
            $count += (int)$st->fetchColumn();
        }
    } catch (Throwable $e) { return XG_GROUP_MEMBER_CAP; }
    return $count;
}
function xg_room_full_for_new_device($pdo, $room, $deviceHash, $hashColumn) {
    if (!is_string($room) || strpos($room, 'gc-') !== 0) return false;
    /* Already registered (either push system) = existing member. */
    try {
        if (xg_table_exists('push_subscriptions')) {
            $st = $pdo->prepare('SELECT 1 FROM push_subscriptions WHERE room = ? AND endpoint_hash = ? LIMIT 1');
            $st->execute(array($room, $deviceHash));
            if ($st->fetchColumn()) return false;
        }
        if (xg_table_exists('fcm_device_rooms')) {
            $st = $pdo->prepare('SELECT 1 FROM fcm_device_rooms WHERE room = ? AND token_hash = ? LIMIT 1');
            $st->execute(array($room, $deviceHash));
            if ($st->fetchColumn()) return false;
        }
    } catch (Throwable $e) { return true; /* fail closed for a device we cannot prove is existing */ }
    return xg_room_registered_device_count($pdo, $room) >= XG_GROUP_MEMBER_CAP;
}

function xg_is_dm_room($room) {
    return is_string($room) && preg_match('/^dm-[0-9a-f]{24}-[0-9a-f]{24}$/', $room) === 1;
}

function xg_valid_pubkey($pk) {
    return is_string($pk) && preg_match('/^[0-9a-f]{64}$/', $pk) === 1;
}

function xg_valid_hex64($s) {
    return is_string($s) && preg_match('/^[0-9a-f]{64}$/', $s) === 1;
}

/* A Schnorr signature is 64 bytes = 128 hex characters. (The id and
   pubkey are 32 bytes = 64 hex.) Requiring 64 hex for the sig would
   reject every real signed event the app posts. */
function xg_valid_hex128($s) {
    return is_string($s) && preg_match('/^[0-9a-f]{128}$/', $s) === 1;
}

/* Validate a Nostr event envelope the way the app's own transports
   do: kind 1, a tags array carrying a room (g) and a channel (c),
   a string content, a 64-hex id and a 128-hex Schnorr signature.
   Shape only — the SIGNATURE and the recomputed id are verified
   separately (xg_verify_nostr_event in schnorr.php, audit #5);
   callers that store or trust the event must run that too.
   The server NEVER decrypts: it stores the envelope bytes as-is. */
function xg_validate_event($ev) {
    if (!is_array($ev)) return 'event must be an object';
    if (($ev['kind'] ?? null) !== 1) return 'event kind must be 1';
    if (!xg_valid_hex64($ev['id'] ?? '')) return 'event id must be 64 hex';
    if (!xg_valid_hex128($ev['sig'] ?? '')) return 'event sig must be 128 hex';
    if (!xg_valid_pubkey($ev['pubkey'] ?? '')) return 'event pubkey must be 64 hex';
    if (!is_string($ev['content'] ?? null)) return 'event content must be a string';
    if (strlen($ev['content']) > 100000) return 'event content exceeds the 100 KB relay cap';
    $created = $ev['created_at'] ?? null;
    if (!is_int($created)) return 'event created_at must be an integer';
    /* Freshness window: a live publish or an outbox retry is never
       weeks old, and a future-dated event would poison ordering
       and expiry. 35 days back (30-day rule + slack), 10 minutes
       of clock skew forward. */
    $now = time();
    if ($created < $now - 35 * 86400 || $created > $now + 600) return 'event created_at is outside the accepted window';
    if (!is_array($ev['tags'] ?? null)) return 'event tags must be an array';
    if (count($ev['tags']) > 32) return 'event has too many tags';
    $g = null; $c = null; $seen = array();
    foreach ($ev['tags'] as $t) {
        if (!is_array($t) || count($t) < 1 || count($t) > 8) return 'event tag is malformed';
        foreach ($t as $part) {
            if (!is_string($part) || strlen($part) > 512) return 'event tag is malformed';
        }
        if (!isset($t[0])) return 'event tag is malformed';
        /* Exactly one g / c / expiration tag: with duplicates,
           different readers (first-wins here, last-wins in a
           client) could disagree about the room, channel or
           expiry of the same signed event — a cross-room /
           expiry confusion vector. */
        if (in_array($t[0], array('g', 'c', 'expiration', 'push'), true)) {
            if (isset($seen[$t[0]])) return 'event has duplicate ' . $t[0] . ' tags';
            $seen[$t[0]] = true;
        }
        if ($t[0] === 'g' && isset($t[1])) $g = $t[1];
        if ($t[0] === 'c' && isset($t[1])) $c = $t[1];
    }
    if ($g === null || $g === '') return 'event is missing its room tag (g)';
    if ($c !== 'messages') return 'only the messages channel is stored by this API';
    $len = strlen(json_encode($ev));
    if ($len > 100000) return 'event exceeds the 100 KB relay cap';
    return null;
}

/* The room (g) tag of a validated event, or null. Publish binds
   the body's room to this tag (audit #5 cross-room replay). */
function xg_event_room_tag($ev) {
    if (!is_array($ev['tags'] ?? null)) return null;
    foreach ($ev['tags'] as $t) {
        if (is_array($t) && ($t[0] ?? '') === 'g' && isset($t[1]) && is_string($t[1])) return $t[1];
    }
    return null;
}

/* Expiry from the event's NIP-40 expiration tag (seconds) — the
   tag sits OUTSIDE the encrypted content, so it works for v1 and
   v2 alike. Returns milliseconds since epoch, or null. */
function xg_event_expires_at_ms($ev) {
    if (!is_array($ev['tags'] ?? null)) return null;
    foreach ($ev['tags'] as $t) {
        if (is_array($t) && ($t[0] ?? '') === 'expiration' && isset($t[1]) && is_numeric($t[1])) {
            $s = (int)$t[1];
            if ($s > 0) return $s * 1000;
        }
    }
    return null;
}

/* The message id inside the envelope content (v1 plaintext and v2
   both carry it). Returns null when the content is not a JSON
   object with a string id — the caller treats that as invalid. */
function xg_event_message_id($ev) {
    $d = json_decode($ev['content'] ?? '', true);
    if (!is_array($d)) return null;
    if (!isset($d['id']) || !is_string($d['id']) || $d['id'] === '') return null;
    return $d['id'];
}

/* A push preview is sender-supplied, optional, and never trusted:
   at most 120 chars, control characters stripped. */
/* Track N (C3): may this envelope wake phones? The signed
   server-visible flag wins (a 'push' tag, or push:0/1 inside a
   v2 envelope — the server learns wake/do-not-wake, never the
   type). Legacy clients send no flag: fall back to the visible
   v1 type, otherwise push (graceful compat). System traffic
   (live-location updates, P2P signalling, shared-note edits,
   notices) never queues a push job. */
function xg_push_worthy($event, $content) {
    if (is_array($event['tags'] ?? null)) {
        foreach ($event['tags'] as $t) {
            if (is_array($t) && ($t[0] ?? '') === 'push') {
                if (($t[1] ?? '') === '0') return false;
                if (($t[1] ?? '') === '1') return true;
            }
        }
    }
    if (is_array($content)) {
        if (($content['push'] ?? null) === 0) return false;
        if (($content['push'] ?? null) === 1) return true;
        $type = $content['type'] ?? null;
        if (is_string($type) && in_array($type, array('location-update', 'p2p-signal', 'group-note', 'notice'), true)) return false;
    }
    return true;
}

/* Track N (C1): is this sender actually a party to the DM room?
   A DM room id is dm-<24hex>-<24hex> of the two sorted pubkeys,
   so the signer's truncated key must be one half. Anyone else
   publishing into the room is an attacker trying to wake the
   victim with a tap that opens the attacker's DM. */
function xg_dm_sender_is_party($room, $senderPubkey) {
    if (!xg_is_dm_room($room) || !xg_valid_pubkey($senderPubkey)) return false;
    $halves = explode('-', substr($room, 3));
    $half = substr($senderPubkey, 0, 24);
    return $halves[0] === $half || $halves[1] === $half;
}

/* Track N (H2): quiet hours are registered with the subscription
   (window + device UTC offset, minutes east) and judged HERE,
   so the cron simply does not send — the worker never silently
   drops a userVisibleOnly push. */
function xg_clean_quiet($v) {
    $out = array('enabled' => false, 'start' => '22:00', 'end' => '07:00', 'offsetMin' => 0);
    if (!is_array($v)) return $out;
    $out['enabled'] = (($v['enabled'] ?? null) === true);
    foreach (array('start', 'end') as $k) {
        if (is_string($v[$k] ?? null) && preg_match('/^([01]\d|2[0-3]):[0-5]\d$/', $v[$k]) === 1) $out[$k] = $v[$k];
    }
    $off = $v['offsetMin'] ?? 0;
    if (is_int($off) || (is_string($off) && preg_match('/^-?\d+$/', $off) === 1)) {
        $out['offsetMin'] = max(-840, min(840, (int)$off));
    }
    return $out;
}
function xg_quiet_minutes($hhmm) {
    $p = explode(':', (string)$hhmm);
    return ((int)($p[0] ?? 0)) * 60 + ((int)($p[1] ?? 0));
}
function xg_quiet_active_row($row, $nowTs = null) {
    if (empty($row['quiet_enabled'])) return false;
    $start = isset($row['quiet_start_min']) && $row['quiet_start_min'] !== null ? (int)$row['quiet_start_min'] : null;
    $end = isset($row['quiet_end_min']) && $row['quiet_end_min'] !== null ? (int)$row['quiet_end_min'] : null;
    if ($start === null || $end === null || $start === $end) return false;
    $offset = isset($row['tz_offset_min']) && $row['tz_offset_min'] !== null ? (int)$row['tz_offset_min'] : 0;
    $local = ($nowTs === null ? time() : $nowTs) + $offset * 60;
    $mins = (int)gmdate('G', $local) * 60 + (int)gmdate('i', $local);
    return $start < $end ? ($mins >= $start && $mins < $end) : ($mins >= $start || $mins < $end);
}

function xg_preview($s) {
    if (!is_string($s) || $s === '') return null;
    $s = preg_replace('/[\x00-\x1F\x7F]/u', '', $s);
    $s = trim($s);
    if ($s === '') return null;
    if (function_exists('mb_substr')) $s = mb_substr($s, 0, 120, 'UTF-8');
    else $s = substr($s, 0, 120);
    return $s;
}

/* Sender-generated push preview (WhatsApp-style lock screen).
   HONEST PRIVACY NOTE: for E2EE messages the snippet is NOT in
   the encrypted envelope — the sender's device voluntarily
   shares {from, group, kind, text<=120} in the publish body so
   it can ride inside the per-recipient encrypted Web Push
   payload (webpush.php aes128gcm). It is accepted ONLY on the
   signed publish path (event signature verified first, DM
   sender party-checked), validated/capped/sanitised here,
   NEVER stored anywhere server-side (not in messages, not in
   push_jobs, not logged): it lives only in the publish
   request's memory and is handed straight to the immediate
   fanout. A job the cron picks up later (large room, retry)
   therefore goes out GENERIC — privacy beats a late snippet.
   Recipients who turned previews
   off ('!preview-off' subscription marker) get a generic
   payload. View-once kinds carry no text/caption, ever. */
function xg_clean_push_text($s, $max) {
    if (!is_string($s)) return '';
    $s = preg_replace('/[\x00-\x1F\x7F]/u', ' ', $s);
    $s = preg_replace('/\s+/u', ' ', (string)$s);
    $s = trim($s);
    if (function_exists('mb_substr')) $s = mb_substr($s, 0, $max, 'UTF-8');
    else $s = substr($s, 0, $max);
    return trim($s);
}
function xg_clean_push_preview($v) {
    if (!is_array($v)) return null;
    $kinds = array('text','photo','video','voice','file','poll','sticker','location','event','view-once-photo','view-once-video');
    $kind = (isset($v['kind']) && is_string($v['kind']) && in_array($v['kind'], $kinds, true)) ? $v['kind'] : 'text';
    $from = xg_clean_push_text($v['from'] ?? '', 60);
    $group = xg_clean_push_text($v['group'] ?? '', 60);
    $text = xg_clean_push_text($v['text'] ?? '', 120);
    if ($kind === 'view-once-photo' || $kind === 'view-once-video') $text = '';
    if ($kind === 'text' && $text === '') return null;
    if ($from === '' && $group === '' && $text === '' && $kind === 'text') return null;
    return array('from' => $from, 'group' => $group, 'kind' => $kind, 'text' => $text);
}
/* The server must not store push-preview plaintext at rest.
   These two helpers keep their old signatures so callers do
   not break, but encode now ALWAYS returns the empty stored
   form and decode ALWAYS returns null — including for legacy
   rows written before this change, whose stored snippet is
   ignored here and nulled by the cron sweep. The live preview
   travels in request memory only (publish -> immediate
   fanout parameter); cron/retry sends are generic. */
function xg_push_preview_encode($preview) {
    return array('', null);
}
function xg_push_preview_decode($senderName, $stored) {
    return null;
}
/* Compose title/body (English for the declarative twin; the
   worker re-composes in the recipient's language from
   from/preview/kind). DM: title=sender, body=snippet. Group:
   title=group, body="Sender: snippet". Generic when there is
   no preview or the recipient turned previews off. */
function xg_push_compose($room, $groupTitle, $count, $preview, $previewOff) {
    $genericBody = $count > 1 ? ($count . ' new messages') : 'New message';
    if ($previewOff || !is_array($preview)) {
        /* Generic body; chat title still shows (WhatsApp
           hide-preview style). Sender name only for a DM title. */
        $gFrom = is_array($preview) ? xg_clean_push_text($preview['from'] ?? '', 60) : '';
        $gTitle = xg_is_dm_room($room)
            ? ($gFrom !== '' ? $gFrom : 'X Group')
            : (($groupTitle !== '' && $groupTitle !== 'X Group') ? $groupTitle : 'X Group');
        return array('title' => $gTitle, 'body' => $genericBody,
            'from' => 'X Group', 'preview' => 'New message', 'kind' => 'text', 'group' => '');
    }
    $labels = array('photo'=>'Photo','video'=>'Video','voice'=>'Voice note','file'=>'File',
        'poll'=>'Poll','sticker'=>'Sticker','location'=>'Location','event'=>'Event',
        'view-once-photo'=>'View once photo','view-once-video'=>'View once video');
    $kind = $preview['kind'] ?? 'text';
    $text = xg_clean_push_text($preview['text'] ?? '', 120);
    if ($kind === 'text') $snippet = $text;
    elseif (isset($labels[$kind])) $snippet = $labels[$kind] . ($text !== '' ? ': ' . $text : '');
    else $snippet = $text;
    if ($snippet === '') $snippet = 'New message';
    $from = xg_clean_push_text($preview['from'] ?? '', 60);
    $group = xg_clean_push_text($preview['group'] ?? '', 60);
    if (xg_is_dm_room($room)) {
        $title = $from !== '' ? $from : 'X Group';
        $base = $snippet;
    } else {
        $title = ($groupTitle !== '' && $groupTitle !== 'X Group') ? $groupTitle : ($group !== '' ? $group : 'X Group');
        $base = ($from !== '' ? $from . ': ' : '') . $snippet;
    }
    $body = $count > 1 ? ($count . ' new messages · ' . $base) : $base;
    return array('title' => xg_clean_push_text($title, 60), 'body' => xg_clean_push_text($body, 180),
        'from' => $from !== '' ? $from : 'X Group', 'preview' => $text,
        'kind' => $kind, 'group' => $group);
}

/* Simple per-key rate limit, stored in MySQL so it survives
   across PHP processes (shared hosting has no shared memory).
   Returns true when the call is allowed.
   Keys are PER-ENDPOINT (audit #14): every caller prefixes its
   own namespace ('publish:ip:', 'auth:ip:', 'codes:ip:', ...)
   so one endpoint's traffic can never exhaust another's budget
   — the old shared 'ip:<addr>' key meant >10 publishes/minute
   also blocked code allocation and sign-in from that address.
   Long keys (room ids) are hashed to fit the VARCHAR(128). */
/* Rate-limit keys are HMAC-hashed before storage (local-first
   audit, 18 Dec 2026): callers build keys from raw client IPs,
   usernames and room ids ('auth:ip:203.0.113.9'), and none of
   that may sit in rate_limits in plaintext. Only the namespace
   prefix before the first ':' survives (for debugging counts);
   the rest is HMAC-SHA256 under a server-side secret from
   config.php (rate_hmac_secret, else the cron secret, else the
   VAPID private key — all already server-only secrets). With
   none configured the hash is unkeyed: still no raw IP at rest,
   but an IPv4 address could be brute-forced from the hash, so
   a configured secret is the real protection. Rotating the
   secret simply starts fresh windows (old rows prune in a day). */
function xg_rate_key($key) {
    $secret = '';
    /* Shared once-per-request config loader (not xg_config(),
       which exits, and never a second require of config.php —
       see xg_config_try): a missing config degrades to the
       unkeyed hash, never a config error. */
    $cfgCache = xg_config_try();
    if (!is_array($cfgCache)) $cfgCache = array();
    foreach (array('rate_hmac_secret', 'cron_secret', 'vapid_private') as $k) {
        if (isset($cfgCache[$k]) && is_string($cfgCache[$k]) && strlen($cfgCache[$k]) >= 16) { $secret = $cfgCache[$k]; break; }
    }
    $ns = $key;
    $pos = strpos($key, ':');
    if ($pos !== false) $ns = substr($key, 0, $pos);
    $ns = preg_replace('/[^A-Za-z0-9_-]/', '', $ns);
    if ($ns === '' || $ns === null) $ns = 'rl';
    $digest = $secret !== '' ? hash_hmac('sha256', $key, $secret) : hash('sha256', $key);
    return substr($ns, 0, 24) . ':' . substr($digest, 0, 48);
}
function xg_rate_limit($key, $limit, $windowSec) {
    /* Fail OPEN on ANY failure, key derivation included: a
       rate-limit check must never 500 the endpoint it guards
       (18 Dec 2026: key derivation sat outside the try, so one
       config-loading fault took down register/login and every
       other rate-limited route while /health stayed green). */
    try {
        $key = xg_rate_key((string)$key);
        $pdo = xg_db_try();
        if ($pdo === null) return true;
        $now = time();
        $windowStart = $now - ($now % max(1, (int)$windowSec));
        /* ONE atomic upsert (audit track B): the old
           SELECT ... FOR UPDATE + INSERT had no row to lock on
           first use, so parallel requests raced the insert,
           the losers threw, and the fail-open catch let them
           all through — the limit could be burst past. The
           upsert serialises on the primary key; the count is
           then read back on this connection. Counts keep
           rising past the limit inside the window, which is
           fine: the next window starts fresh. */
        $st = $pdo->prepare('INSERT INTO rate_limits (k, window_start, cnt) VALUES (?, ?, 1) ON DUPLICATE KEY UPDATE cnt = cnt + 1');
        $st->execute(array($key, $windowStart));
        $st = $pdo->prepare('SELECT cnt FROM rate_limits WHERE k = ? AND window_start = ?');
        $st->execute(array($key, $windowStart));
        $row = $st->fetch();
        $cnt = $row ? (int)$row['cnt'] : 1;
        if ($cnt === 1) {
            /* Prune this key's old windows (the cron prunes
               globally) so the table never grows. */
            $st = $pdo->prepare('DELETE FROM rate_limits WHERE k = ? AND window_start < ?');
            $st->execute(array($key, $windowStart - $windowSec));
        }
        return $cnt <= $limit;
    } catch (Throwable $e) {
        /* A rate-limit failure must never block the API itself
           (e.g. table not imported yet on a partial deploy).
           With the atomic upsert this path is a genuine DB
           failure, in which case the endpoint's own queries
           fail too — except unfurl, which is separately
           SSRF-guarded. */
        return true;
    }
}
function xg_client_ip() {
    $ip = $_SERVER['REMOTE_ADDR'] ?? 'unknown';
    if (!is_string($ip) || $ip === '') return 'unknown';
    /* IPv6: rate-limit the /64, not the single address — a
       host typically owns the whole /64 and could otherwise
       rotate addresses to mint a fresh budget per request.
       REMOTE_ADDR only: forwarding headers are attacker-
       controlled and are never trusted here. (If the host
       ever puts a proxy in front, every visitor would share
       one budget — verify REMOTE_ADDR is the real client.) */
    if (strpos($ip, ':') !== false) {
        /* @ does not suppress PHP 8 ValueErrors from inet_* —
           this runs while EVALUATING rate-limit arguments, so a
           throw here would 500 the route before the fail-open
           rate limiter even starts. Never throw. */
        try {
            $bin = @inet_pton($ip);
            if ($bin !== false && strlen($bin) === 16) {
                $masked = substr($bin, 0, 8) . str_repeat("\x00", 8);
                $net = defined('AF_INET6') ? @inet_ntop(AF_INET6, $masked) : false;
                if (is_string($net) && $net !== '') return $net . '/64';
            }
        } catch (Throwable $e) { /* fall through to the raw address */ }
    }
    return substr($ip, 0, 64);
}

/* The account token: 'Authorization: Bearer <token>' or a
   'token' field in the JSON body — NEVER ?token= (URLs land
   in server logs, browser history and Referer headers; the
   client has always used header/body). The token is looked
   up by its SHA-256 hash and must not be expired. Returns the
   account row (id, username) or null. Transport never requires
   a token; account features do. */
function xg_token_account($body = null) {
    $token = null;
    $auth = $_SERVER['HTTP_AUTHORIZATION'] ?? '';
    if (is_string($auth) && stripos($auth, 'Bearer ') === 0) $token = trim(substr($auth, 7));
    if ($token === null && is_array($body) && isset($body['token']) && is_string($body['token'])) $token = $body['token'];
    if ($token === null || preg_match('/^[0-9a-f]{64}$/', $token) !== 1) return null;
    $hash = hash('sha256', $token);
    /* Never throw: a schema-drifted account_tokens (missing
       expires_at) or a DB hiccup answers "no session" (401 at
       the caller), not a 500. */
    try {
        $pdo = xg_db_try();
        if ($pdo === null) return null;
        $expiry = xg_table_has_column('account_tokens', 'expires_at') ? ' AND t.expires_at > NOW()' : '';
        $st = $pdo->prepare('SELECT a.id, a.username FROM account_tokens t JOIN accounts a ON a.id = t.account_id WHERE t.token_hash = ?' . $expiry . ' LIMIT 1');
        $st->execute(array($hash));
        $row = $st->fetch();
        return $row ? $row : null;
    } catch (Throwable $e) {
        return null;
    }
}

/* Mint a new token for an account: random_bytes(32), stored only
   as a SHA-256 hash, 30-day expiry. Returns the PLAINTEXT token
   (the only time it exists) or null on failure. */
function xg_mint_token($accountId, $deviceId, $pubkey) {
    /* Never throw (callers turn null into a clean error, and a
       register that already created the account must not 500
       here). Column-drift tolerant: device_id/pubkey/expires_at
       are included only when the live table has them, with a
       minimal-insert retry if the probe cache was stale. */
    try {
        $token = bin2hex(random_bytes(32));
    } catch (Throwable $e) {
        return null;
    }
    $hash = hash('sha256', $token);
    $pdo = xg_db_try();
    if ($pdo === null) return null;
    $cols = array('account_id', 'token_hash');
    $vals = array($accountId, $hash);
    $marks = array('?', '?');
    if (xg_table_has_column('account_tokens', 'device_id')) { $cols[] = 'device_id'; $vals[] = $deviceId; $marks[] = '?'; }
    if (xg_table_has_column('account_tokens', 'pubkey')) { $cols[] = 'pubkey'; $vals[] = $pubkey; $marks[] = '?'; }
    if (xg_table_has_column('account_tokens', 'expires_at')) { $cols[] = 'expires_at'; $marks[] = 'DATE_ADD(NOW(), INTERVAL 30 DAY)'; }
    try {
        $st = $pdo->prepare('INSERT INTO account_tokens (' . implode(', ', $cols) . ') VALUES (' . implode(', ', $marks) . ')');
        if (!$st->execute($vals)) return null;
    } catch (Throwable $e) {
        try {
            $st = $pdo->prepare('INSERT INTO account_tokens (account_id, token_hash) VALUES (?, ?)');
            if (!$st->execute(array($accountId, $hash))) return null;
        } catch (Throwable $e2) {
            return null;
        }
    }
    /* Bound token rows per account: drop expired ones and keep
       only the newest 20 sessions, so repeated logins cannot
       grow the table (or leave a pile of live tokens) forever. */
    try {
        $st = $pdo->prepare('DELETE FROM account_tokens WHERE account_id = ? AND expires_at <= NOW()');
        $st->execute(array($accountId));
        $st = $pdo->prepare('SELECT id FROM account_tokens WHERE account_id = ? ORDER BY id DESC LIMIT 1000 OFFSET 20');
        $st->execute(array($accountId));
        $old = array();
        foreach ($st->fetchAll() as $r) $old[] = (int)$r['id'];
        if ($old) {
            $st = $pdo->prepare('DELETE FROM account_tokens WHERE id IN (' . implode(',', array_fill(0, count($old), '?')) . ')');
            $st->execute($old);
        }
    } catch (Throwable $e) { /* pruning is best-effort */ }
    return $token;
}

/* Is this account an admin of this room? The server keeps its OWN
   admin list (room_admins), seeded by the room's first publisher
   (creator-admin) and managed by admins via /api/rooms/admins.
   This is separate from the app's in-meta admin list — the two can
   drift; the server enforces its own list, for server-routed
   messages only. */
function xg_is_room_admin($accountId, $room) {
    try {
        $pdo = xg_db_try();
        if ($pdo === null) return false;
        $st = $pdo->prepare('SELECT 1 FROM room_admins WHERE room = ? AND account_id = ? LIMIT 1');
        $st->execute(array($room, $accountId));
        return (bool)$st->fetch();
    } catch (Throwable $e) {
        return false;
    }
}

/* Distinct senders in a room (server-routed messages only, last
   30 days — older rows are cleaned by the cron). Used for the
   5,000-member cap. */
function xg_room_sender_count($room) {
    try {
        $pdo = xg_db_try();
        /* Fail closed for NEW senders (the only caller checks
           existing senders first): an unreadable count must
           refuse, never wave a 5,001st member in. */
        if ($pdo === null) return XG_GROUP_MEMBER_CAP;
        $st = $pdo->prepare('SELECT COUNT(DISTINCT sender_pubkey) AS c FROM messages WHERE room = ?');
        $st->execute(array($room));
        $row = $st->fetch();
        return $row ? (int)$row['c'] : XG_GROUP_MEMBER_CAP;
    } catch (Throwable $e) {
        return XG_GROUP_MEMBER_CAP;
    }
}

/* ------------------------------------------------------------------ */
/* Schema feature-detection (hardening round, 12 Dec 2026).          */
/*                                                                    */
/* The hardening schema (schema-hardening.sql / schema-unfurl.sql)    */
/* adds columns/tables the code can use when present. Code must       */
/* keep working BEFORE the import and AFTER it, in either deploy      */
/* order, so optional schema is detected once per request instead     */
/* of assumed. A failed probe answers "absent" (legacy behaviour),    */
/* never an error.                                                    */
/* ------------------------------------------------------------------ */
/* One shared probe cache (in $GLOBALS so the opportunistic
   CREATE/ALTER helpers can invalidate it — a stale "absent"
   cached before an ALTER in the same request otherwise makes
   later writes feature-detect against yesterday's schema). */
function xg_schema_cache_forget($table, $column = null) {
    if (!isset($GLOBALS['xg_schema_cache']) || !is_array($GLOBALS['xg_schema_cache'])) return;
    if ($column !== null) {
        unset($GLOBALS['xg_schema_cache'][$table . '.' . $column]);
        return;
    }
    foreach (array_keys($GLOBALS['xg_schema_cache']) as $k) {
        if ($k === $table || strpos($k, $table . '.') === 0) unset($GLOBALS['xg_schema_cache'][$k]);
    }
}

function xg_table_exists($table) {
    if (!isset($GLOBALS['xg_schema_cache']) || !is_array($GLOBALS['xg_schema_cache'])) $GLOBALS['xg_schema_cache'] = array();
    if (isset($GLOBALS['xg_schema_cache'][$table])) return $GLOBALS['xg_schema_cache'][$table];
    $ok = false;
    try {
        $pdo = xg_db_try();
        if ($pdo !== null) {
            $st = $pdo->prepare('SELECT 1 FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? LIMIT 1');
            $st->execute(array($table));
            $ok = (bool)$st->fetch();
        }
    } catch (Throwable $e) { $ok = false; }
    $GLOBALS['xg_schema_cache'][$table] = $ok;
    return $ok;
}

function xg_table_has_column($table, $column) {
    if (!isset($GLOBALS['xg_schema_cache']) || !is_array($GLOBALS['xg_schema_cache'])) $GLOBALS['xg_schema_cache'] = array();
    $k = $table . '.' . $column;
    if (isset($GLOBALS['xg_schema_cache'][$k])) return $GLOBALS['xg_schema_cache'][$k];
    $ok = false;
    try {
        $pdo = xg_db_try();
        if ($pdo !== null) {
            $st = $pdo->prepare('SELECT 1 FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? AND COLUMN_NAME = ? LIMIT 1');
            $st->execute(array($table, $column));
            $ok = (bool)$st->fetch();
        }
    } catch (Throwable $e) { $ok = false; }
    $GLOBALS['xg_schema_cache'][$k] = $ok;
    return $ok;
}

/* The API site's own public base URL ('https://host', no trailing
   slash), for building logo/thumb URLs. Prefer the configured
   'site_base' (config.php) — the Host header is attacker-
   controlled and must never be reflected into og:image or a
   cached URL (audit #8). Without config, accept only a plausible
   Hostinger site host; anything else returns '' and callers fall
   back to defaults instead of trusting the header. */
function xg_site_base() {
    try {
        $c = xg_config_try();
        if (is_array($c) && isset($c['site_base']) && is_string($c['site_base'])) {
            $b = rtrim(trim($c['site_base']), '/');
            if (preg_match('#^https://[A-Za-z0-9.-]+(?::443)?$#', $b) === 1) return $b;
        }
    } catch (Throwable $e) { /* fall through to host check */ }
    $host = isset($_SERVER['HTTP_HOST']) ? strtolower((string)$_SERVER['HTTP_HOST']) : '';
    if (preg_match('/^[a-z0-9-]+\.hostingersite\.com$/', $host) === 1) return 'https://' . $host;
    return '';
}

/* Magic-byte image sniffing (audit #8): the declared MIME of an
   uploaded logo is never trusted — the bytes must actually be
   the image type claimed. Returns the real MIME or null. */
function xg_image_magic_mime($bin) {
    if (!is_string($bin) || strlen($bin) < 12) return null;
    if (substr($bin, 0, 3) === "\xFF\xD8\xFF") return 'image/jpeg';
    if (substr($bin, 0, 8) === "\x89PNG\r\n\x1A\n") return 'image/png';
    if (substr($bin, 0, 6) === 'GIF87a' || substr($bin, 0, 6) === 'GIF89a') return 'image/gif';
    if (substr($bin, 0, 4) === 'RIFF' && substr($bin, 8, 4) === 'WEBP') return 'image/webp';
    return null;
}

/* Validate + normalise a group logo data URL for storage.
   Returns the data URL to store ('' to clear), or null when the
   logo is invalid. Checks: data-URL shape, 200 KB cap, base64
   decodes, magic bytes match the declared type, real image
   dimensions within sane bounds (decompression-bomb guard).
   When GD is available the image is re-encoded (max 1200px,
   metadata stripped by the re-encode) so nothing but pixels is
   stored or later served; without GD the magic-checked bytes
   are stored as-is. */
function xg_normalize_logo_data_url($logo) {
    if ($logo === null || $logo === '') return '';
    if (!is_string($logo)) return null;
    if (strlen($logo) > 200 * 1024) return null;
    if (preg_match('/^data:image\/(jpeg|png|gif|webp);base64,([A-Za-z0-9+\/=]+)$/', $logo, $m) !== 1) return null;
    $bin = base64_decode($m[2], true);
    if ($bin === false || $bin === '' || strlen($bin) > 200 * 1024) return null;
    $declared = 'image/' . $m[1];
    if (xg_image_magic_mime($bin) !== $declared) return null;
    $info = @getimagesizefromstring($bin);
    if ($info === false) return null;
    $w = (int)$info[0]; $h = (int)$info[1];
    if ($w < 1 || $h < 1 || $w > 4096 || $h > 4096 || $w * $h > 16777216) return null;
    if (!function_exists('imagecreatefromstring')) return $logo; /* magic-checked; no GD to re-encode with */
    $img = @imagecreatefromstring($bin);
    if ($img === false) return null;
    try {
        $max = 1200;
        if ($w > $max || $h > $max) {
            $scale = min($max / $w, $max / $h);
            $nw = max(1, (int)round($w * $scale));
            $nh = max(1, (int)round($h * $scale));
            $resized = imagecreatetruecolor($nw, $nh);
            if ($resized === false) return null;
            if ($declared === 'image/png' || $declared === 'image/gif' || $declared === 'image/webp') {
                imagealphablending($resized, false);
                imagesavealpha($resized, true);
            }
            imagecopyresampled($resized, $img, 0, 0, 0, 0, $nw, $nh, $w, $h);
            $img = $resized;
        }
        /* PNG stays PNG (alpha); everything else becomes JPEG. */
        ob_start();
        if ($declared === 'image/png') { $ok = imagepng($img); $mime = 'image/png'; }
        else { $ok = imagejpeg($img, null, 85); $mime = 'image/jpeg'; }
        $out = ob_get_clean();
        if (!$ok || !is_string($out) || $out === '') return null;
        $dataUrl = 'data:' . $mime . ';base64,' . base64_encode($out);
        if (strlen($dataUrl) > 200 * 1024) return null;
        return $dataUrl;
    } catch (Throwable $e) {
        return null;
    }
}

/* Web Push endpoint allowlist (audit #7): subscriptions may only
   point at real push services. Without this, /push/subscribe +
   the cron is an SSRF-ish POST cannon at arbitrary https URLs.
   Known services: FCM (Chrome/Opera), Mozilla autopush
   (Firefox), WNS (Edge), Apple (Safari). https only, no
   userinfo, default port only, no IP literals. */
function xg_push_endpoint_allowed($endpoint) {
    if (!is_string($endpoint) || $endpoint === '' || strlen($endpoint) > 1024) return false;
    $p = parse_url($endpoint);
    if (!is_array($p)) return false;
    if (($p['scheme'] ?? '') !== 'https') return false;
    if (isset($p['user']) || isset($p['pass'])) return false;
    if (isset($p['port']) && (int)$p['port'] !== 443) return false;
    $host = strtolower((string)($p['host'] ?? ''));
    if ($host === '' || filter_var($host, FILTER_VALIDATE_IP) !== false) return false;
    $exact = array('fcm.googleapis.com', 'updates.push.services.mozilla.com', 'web.push.apple.com');
    if (in_array($host, $exact, true)) return true;
    $suffixes = array('.notify.windows.com', '.push.apple.com', '.push.services.mozilla.com');
    foreach ($suffixes as $s) {
        if (strlen($host) > strlen($s) && substr($host, -strlen($s)) === $s) return true;
    }
    return false;
}

/* ------------------------------------------------------------------ */
/* Push diagnostics + immediate fanout (17 Dec 2026).                 */
/*                                                                    */
/* Closed-app push failed on a real phone: the aes128gcm CEK/nonce  */
/* derivation in webpush.php was wrong (every push undecryptable),  */
/* and delivery depended entirely on the every-minute cron, so a   */
/* dead/slow cron silently ate pushes (jobs dropped stale at 15     */
/* minutes). These helpers back three fixes: a cron heartbeat       */
/* (xg_meta, surfaced by /health + /push/status), a registered-     */
/* only /push/test, and immediate fanout at publish time for small  */
/* recipient counts (the cron remains the path for large rooms,     */
/* coalescing and per-recipient retry).                             */
/* ------------------------------------------------------------------ */

/* Server VAPID config, or null when push is not configured.
   Reads config.php directly and NEVER exits (unlike xg_config):
   the publish path calls this after the message is stored, and
   a push misconfiguration must not turn a stored message into
   a 500. */
/* RFC 8292: sub must be a mailto: or https: URI. Anything else
   (bare domain, http:, placeholder text) earns a 400/403 from
   push services, so fall back to the app origin. */
function xg_vapid_subject_clean($sub) {
    if (is_string($sub)) {
        $sub = trim($sub);
        if (preg_match('#^(mailto:[^@\s]+@[^@\s]+|https://[^\s]+)$#', $sub) === 1) return $sub;
    }
    return 'https://x-group.is-a.dev/';
}

/* One place for the push header policy so immediate fanout, the
   cron and the test push can never drift apart again:
   Urgency high + TTL 4 h (14400) + per-room Topic collapse. */
function xg_push_topic($room) {
    return 'xg-' . substr(hash('sha256', (string)$room), 0, 24);
}
function xg_push_opts($room) {
    return array('ttl' => 14400, 'urgency' => 'high', 'topic' => xg_push_topic($room));
}

/* Encode a payload array, shrinking it under a hard byte cap.
   FCM refuses encrypted bodies over 4096 bytes (plaintext cap
   ~3993); the old code had no guard at all, so a long group
   title + emoji-heavy preview could cross it and every push
   for that room 400'd (treated as transient, retried, dropped
   — the phone only "notified" on open via poll). 3400 leaves
   margin. Invalid UTF-8 (e.g. a mangled group name in
   group_meta) is substituted instead of making json_encode
   return false and killing the whole fanout. */
function xg_push_payload_fit($arr) {
    $flags = JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_INVALID_UTF8_SUBSTITUTE;
    $json = json_encode($arr, $flags);
    if (!is_string($json)) return null;
    if (strlen($json) <= 3400) return $json;
    $cut = function ($v, $max) {
        $v = is_string($v) ? $v : '';
        return function_exists('mb_substr') ? mb_substr($v, 0, $max, 'UTF-8') : substr($v, 0, $max);
    };
    foreach (array(60, 30, 0) as $keep) {
        if (isset($arr['preview'])) $arr['preview'] = $cut($arr['preview'], $keep);
        if (isset($arr['notification']['body'])) $arr['notification']['body'] = $cut($arr['notification']['body'], $keep + 20);
        if ($keep === 0) {
            if (isset($arr['from'])) $arr['from'] = $cut($arr['from'], 30);
            if (isset($arr['group'])) $arr['group'] = $cut($arr['group'], 30);
            if (isset($arr['t'])) $arr['t'] = $cut($arr['t'], 30);
            if (isset($arr['notification']['title'])) $arr['notification']['title'] = $cut($arr['notification']['title'], 30);
        }
        $json = json_encode($arr, $flags);
        if (is_string($json) && strlen($json) <= 3400) return $json;
    }
    /* Last resort: minimal generic wake-up. The worker shows
       its generic banner and the tap still opens the chat. */
    $min = array('v' => 2, 'from' => 'X Group', 'preview' => 'New message',
        'kind' => 'text', 'group' => '', 'g' => $arr['g'] ?? '',
        't' => 'X Group', 'u' => $arr['u'] ?? '/', 'n' => $arr['n'] ?? 1);
    $json = json_encode($min, $flags);
    return is_string($json) ? $json : null;
}

function xg_vapid_config() {
    try {
        /* Shared once-per-request loader — never a second
           require of config.php (see xg_config_try). */
        $c = xg_config_try();
        if (!is_array($c)) return null;
        $pub = isset($c['vapid_public']) && is_string($c['vapid_public']) ? trim($c['vapid_public']) : '';
        $priv = isset($c['vapid_private']) && is_string($c['vapid_private']) ? trim($c['vapid_private']) : '';
        if ($pub === '' || $priv === '') return null;
        $sub = xg_vapid_subject_clean($c['vapid_subject'] ?? null);
        /* Does config's public key match the private key that
           signs the JWTs? A mismatch (e.g. one half replaced
           during a deploy) makes every push service answer
           401/403 while subscriptions look healthy — closed-app
           push silently dead. Surfaced via /push/test+status;
           keys are NEVER regenerated here (existing
           subscriptions are bound to the current public key). */
        $keyMatch = null;
        if (function_exists('wp_vapid_public_from_private')) {
            $derived = wp_vapid_public_from_private($priv);
            $keyMatch = ($derived !== null)
                ? hash_equals(rtrim($pub, '='), rtrim($derived, '=')) : null;
        }
        return array('public' => $pub, 'private' => $priv, 'subject' => $sub,
            'keyMatch' => $keyMatch);
    } catch (Throwable $e) {
        return null;
    }
}

/* xg_meta: tiny key/value store for server diagnostics (today:
   the cron heartbeat). The cron creates it opportunistically
   (CREATE TABLE IF NOT EXISTS), so no schema import is strictly
   required for the heartbeat to start working; schema-push.sql
   and schema.sql also carry the CREATE for fresh installs. */
function xg_meta_ensure($pdo) {
    try {
        $pdo->exec("CREATE TABLE IF NOT EXISTS xg_meta (k VARCHAR(64) NOT NULL, v VARCHAR(255) NOT NULL, PRIMARY KEY (k)) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        return true;
    } catch (Throwable $e) { return false; }
}
function xg_cron_heartbeat_write($pdo) {
    try {
        if (!xg_meta_ensure($pdo)) return;
        $st = $pdo->prepare('INSERT INTO xg_meta (k, v) VALUES (?, ?) ON DUPLICATE KEY UPDATE v = VALUES(v)');
        $st->execute(array('cron_last_run', (string)time()));
    } catch (Throwable $e) { /* heartbeat is diagnostic only, never fail the cron */ }
}
/* Seconds since the cron last ran, or null when unknown (no
   config, DB down, table/row absent — e.g. before the first
   cron run after deploy). DB-safe: never exits, never throws,
   so /health and /push/status stay answerable. */
function xg_cron_last_run_age() {
    try {
        $pdo = xg_db_try();
        if ($pdo === null) return null;
        $st = $pdo->prepare('SELECT v FROM xg_meta WHERE k = ? LIMIT 1');
        $st->execute(array('cron_last_run'));
        $row = $st->fetch();
        if (!$row || !is_numeric($row['v'])) return null;
        $age = time() - (int)$row['v'];
        return $age < 0 ? 0 : $age;
    } catch (Throwable $e) { return null; }
}

/* Feature-detection on an EXISTING handle that never exits
   (xg_table_exists goes through xg_db, which 500s when the DB
   is unreachable — unusable after a publish has committed).
   Table/column names are hardcoded at every call site and
   shape-checked here; values are still bound parameters. */
function xg_schema_has($pdo, $kind, $table, $column = null) {
    if (preg_match('/^[a-z_]+$/', $table) !== 1) return false;
    if ($column !== null && preg_match('/^[a-z_]+$/', $column) !== 1) return false;
    try {
        if ($kind === 'column') {
            $st = $pdo->prepare('SELECT 1 FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? AND COLUMN_NAME = ? LIMIT 1');
            $st->execute(array($table, $column));
        } else {
            $st = $pdo->prepare('SELECT 1 FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? LIMIT 1');
            $st->execute(array($table));
        }
        return (bool)$st->fetch();
    } catch (Throwable $e) { return false; }
}

/* Push payload — MUST stay in sync with the cron's payloadFor
   closure in api.php (same fields, same declarative twin, room
   hint + exact-chat url). With a validated sender preview and a
   preview-on recipient it carries sender + snippet; otherwise
   fully generic. The whole payload is encrypted per recipient
   by wp_send (aes128gcm); it is never logged. */
function xg_push_payload($pdo, $room, $senderPubkey, $count, $preview = null, $previewOff = false, $mid = '', $tsMs = 0, $senderDeviceId = '') {
    $url = '/';
    if (xg_is_dm_room($room)) {
        if (xg_valid_pubkey($senderPubkey) && xg_dm_sender_is_party($room, $senderPubkey)) $url = '/#d=' . $senderPubkey;
    } elseif (preg_match('/^gc-[a-z0-9]{10}$/', $room) === 1) {
        $url = '/#g=' . $room;
    }
    $title = 'X Group';
    if (!xg_is_dm_room($room)) {
        try {
            $st = $pdo->prepare('SELECT name FROM group_meta WHERE room = ? LIMIT 1');
            $st->execute(array($room));
            $row = $st->fetch();
            if ($row && is_string($row['name']) && trim($row['name']) !== '') $title = trim($row['name']);
        } catch (Throwable $e) { /* group_meta absent: app-name title */ }
    }
    $composed = xg_push_compose($room, $title, $count, $preview, $previewOff);
    return xg_push_payload_fit(array(
        'v' => 2, 'from' => $composed['from'], 'preview' => $composed['preview'],
        'kind' => $composed['kind'], 'group' => $composed['group'],
        'g' => $room, 't' => $composed['title'], 'u' => $url, 'n' => $count,
        'mid' => is_string($mid) ? substr($mid, 0, 128) : '',
        'ts' => $tsMs > 0 ? (int)$tsMs : time() * 1000,
        'sp' => xg_valid_pubkey($senderPubkey) ? $senderPubkey : '',
        'sd' => is_string($senderDeviceId) ? substr($senderDeviceId, 0, 128) : '',
        'web_push' => 8030,
        'notification' => array(
            'title' => $composed['title'], 'body' => $composed['body'],
            'navigate' => 'https://x-group.is-a.dev' . $url,
            'tag' => 'gc-' . $room,
            'icon' => 'https://x-group.is-a.dev/icons/icon-192.png',
        ),
    ));
}

/* The /push/test payload: no room, url '/', tag gc-test,
   test:true so the worker shows it as sent. The body is an
   explicit preview sample (kind text) — if the phone shows only
   a generic line, previews are not reaching it, which is exactly
   what this test exists to reveal. The worker also increments
   the app-icon badge for it (cleared on tap/open). Declarative
   twin included, same as message pushes. */
function xg_push_test_payload() {
    return xg_push_payload_fit(array(
        'v' => 2, 'from' => 'X Group',
        'preview' => 'Preview test — this text should show in the notification.',
        'kind' => 'text',
        'g' => '', 't' => 'X Group', 'u' => '/', 'n' => 1, 'test' => true,
        'web_push' => 8030,
        'notification' => array(
            'title' => 'X Group',
            'body' => 'Preview test — this text should show in the notification.',
            'navigate' => 'https://x-group.is-a.dev/',
            'tag' => 'gc-test',
            'icon' => 'https://x-group.is-a.dev/icons/icon-192.png',
        ),
    ));
}

/* Recipients for one room's push, mirroring the cron's lookup
   rules exactly: DM = room rows OR first-contact pubkey-half
   match (sender party-checked, C1), group = registered
   interest only; muted ('!room') excluded in SQL; deduped by
   endpoint; the sender's own pubkey/device and quiet-hours
   devices removed. Throws on DB error — the caller decides
   (immediate fanout unclaims the job for the cron). */
function xg_push_recipients($pdo, $room, $senderPubkey, $senderDeviceId) {
    $hasPub = xg_schema_has($pdo, 'column', 'push_subscriptions', 'pubkey');
    $hasQuiet = xg_schema_has($pdo, 'column', 'push_subscriptions', 'quiet_enabled');
    $quietCols = $hasQuiet ? ', ps.quiet_enabled, ps.quiet_start_min, ps.quiet_end_min, ps.tz_offset_min' : '';
    $subs = array();
    if (xg_is_dm_room($room)) {
        if (!xg_dm_sender_is_party($room, $senderPubkey)) return array();
        if ($hasPub) {
            $halves = explode('-', substr($room, 3));
            $senderHalf = substr($senderPubkey, 0, 24);
            $rcptHalf = ($halves[0] === $senderHalf) ? $halves[1] : $halves[0];
            $st = $pdo->prepare('SELECT ps.id, ps.endpoint, ps.endpoint_hash, ps.p256dh, ps.auth, ps.device_id, ps.pubkey' . ", (EXISTS (SELECT 1 FROM push_subscriptions pm WHERE pm.endpoint_hash = ps.endpoint_hash AND pm.room = '!preview-off')) AS preview_off" . $quietCols . ' FROM push_subscriptions ps WHERE (ps.room = ? OR LEFT(ps.pubkey, 24) = ?) AND NOT EXISTS (SELECT 1 FROM push_subscriptions m WHERE m.endpoint_hash = ps.endpoint_hash AND m.room = ?)');
            $st->execute(array($room, $rcptHalf, '!' . $room));
            $subs = $st->fetchAll();
        } else {
            $st = $pdo->prepare('SELECT ps.id, ps.endpoint, ps.endpoint_hash, ps.p256dh, ps.auth, ps.device_id' . ", (EXISTS (SELECT 1 FROM push_subscriptions pm WHERE pm.endpoint_hash = ps.endpoint_hash AND pm.room = '!preview-off')) AS preview_off" . $quietCols . ' FROM push_subscriptions ps WHERE ps.room = ? AND NOT EXISTS (SELECT 1 FROM push_subscriptions m WHERE m.endpoint_hash = ps.endpoint_hash AND m.room = ?)');
            $st->execute(array($room, '!' . $room));
            $subs = $st->fetchAll();
        }
    } else {
        $st = $pdo->prepare('SELECT ps.id, ps.endpoint, ps.endpoint_hash, ps.p256dh, ps.auth, ps.device_id' . ($hasPub ? ', ps.pubkey' : '') . ", (EXISTS (SELECT 1 FROM push_subscriptions pm WHERE pm.endpoint_hash = ps.endpoint_hash AND pm.room = '!preview-off')) AS preview_off" . $quietCols . ' FROM push_subscriptions ps WHERE ps.room = ? AND NOT EXISTS (SELECT 1 FROM push_subscriptions m WHERE m.endpoint_hash = ps.endpoint_hash AND m.room = ?)');
        $st->execute(array($room, '!' . $room));
        $subs = $st->fetchAll();
    }
    $seen = array(); $out = array();
    foreach ($subs as $sub) {
        if (isset($seen[$sub['endpoint_hash']])) continue;
        $seen[$sub['endpoint_hash']] = true;
        /* Never push back to the sender's own device. The
           pubkey is proof-bound at subscribe; device_id is a
           claim, but a false claim only suppresses the
           claimant's own push. */
        if (!empty($sub['pubkey']) && $sub['pubkey'] === $senderPubkey) continue;
        if ($senderDeviceId !== null && $senderDeviceId !== ''
            && !empty($sub['device_id']) && $sub['device_id'] === $senderDeviceId) continue;
        if ($hasQuiet && xg_quiet_active_row($sub)) continue;
        $out[] = $sub;
    }
    return $out;
}

/* Immediate fanout for ONE freshly queued push job, attempted
   inside the publish request (after the response is flushed
   when PHP-FPM allows, see api.php) so delivery never depends
   on the every-minute cron for ordinary rooms. The job is
   claimed atomically (processed_at set only while still NULL).
   Up to 200 recipients are sent IN PARALLEL (wp_send_many,
   waves of 25) inside a 10 s budget; only a bigger room hands
   the job back to the cron untouched (it coalesces per room).
   The old shape — serial sends, 20-recipient cap — meant most
   group pushes waited for cron, and cron waited behind its
   cleanup section: phones notified when they next woke.

   Burst coalescing (FCM high-urgency quota): Android/FCM
   downgrade high-priority pushes to normal (delivered on next
   device wake) once an app exceeds its high-priority quota,
   which is earned by user engagement. Sending one high push
   per message in a burst burns that quota and later messages
   arrive only when Chrome/the app opens. So: at most one
   immediate high push per (room, endpoint) per 20 s — the
   first message wakes the phone; follow-ups inside the window
   coalesce into a push_deliveries row (msg_count grows, same
   Topic/tag) that the cron sends as ONE push. The last-send
   clock lives in xg_meta ('ps:<hash>' -> unix ts); without the
   deliveries table or xg_meta this degrades to send-always
   (never lose a push to save quota).

   Failure classes (wp_send_detailed): dead (404/410) deletes
   the subscription; permanent (400/401/403/413 — bad payload
   or VAPID problem) is NOT queued for retry, retrying the same
   bytes/JWT cannot succeed and only burns quota; retryable
   (429/5xx/network) queues a per-recipient delivery honouring
   Retry-After. Never throws, never exits: push must never
   break a publish that already committed. Known race: the
   cron selects unprocessed jobs without claiming them, so a
   cron run already in flight when this claims may also send
   for the same job — the duplicate carries the same Topic/tag
   and replaces the first banner. */
function xg_push_immediate_fanout($pdo, $jobId, $room, $senderPubkey, $senderDeviceId, $preview = null) {
    $claimed = false; $sentOk = 0; $previewWiped = false;
    /* $preview is the publish request's in-memory snippet
       (already cleaned by xg_clean_push_preview). It is never
       read back from push_jobs: the server stores no preview
       plaintext, so a fanout without this parameter (cron,
       retry, heal) sends the generic payload. */
    /* Legacy-row hygiene only: new jobs store no snippet, but
       a row written before that rule may still carry one —
       null it on any fanout attempt. The cron sweep catches
       the rest. (A hand-back to the cron sends generic: the
       in-memory preview does not survive the request.) */
    $wipePreview = function () use ($pdo, $jobId, &$previewWiped) {
        if ($previewWiped) return;
        $previewWiped = true;
        try {
            $st = $pdo->prepare("UPDATE push_jobs SET preview = NULL, sender_name = '' WHERE id = ?");
            $st->execute(array((int)$jobId));
        } catch (Throwable $e) { /* cron sweep nulls it */ }
    };
    try {
        if (!function_exists('wp_send')) return;
        /* Sender closing the tab / aborting the publish request
           must not kill fanout halfway through the recipients. */
        if (function_exists('ignore_user_abort')) ignore_user_abort(true);
        $vapid = xg_vapid_config();
        if ($vapid === null) return; /* leave queued: a config fix + cron may still deliver inside the stale window */
        $st = $pdo->prepare('UPDATE push_jobs SET processed_at = NOW() WHERE id = ? AND processed_at IS NULL');
        $st->execute(array((int)$jobId));
        if ((int)$st->rowCount() !== 1) return; /* already taken */
        $claimed = true;
        $prow = null;
        try {
            $pst = $pdo->prepare('SELECT message_id, UNIX_TIMESTAMP(created_at) AS created_ts FROM push_jobs WHERE id = ? LIMIT 1');
            $pst->execute(array((int)$jobId));
            $prow = $pst->fetch() ?: null;
        } catch (Throwable $e) { $prow = null; }
        $recipients = xg_push_recipients($pdo, $room, $senderPubkey, $senderDeviceId);
        if (count($recipients) > 200) {
            /* Too many for a publish request: hand back to the
               cron untouched. Attempts is NOT incremented —
               this was not a failed attempt, and the cron
               skips jobs at attempts >= 3. */
            $st = $pdo->prepare('UPDATE push_jobs SET processed_at = NULL WHERE id = ? AND processed_at IS NOT NULL');
            $st->execute(array((int)$jobId));
            $claimed = false;
            return;
        }
        if (!$recipients) { $wipePreview(); return; } /* only sender/muted/quiet: done, stays claimed */
        $jobMid = isset($prow['message_id']) ? (string)$prow['message_id'] : '';
        $jobTs = isset($prow['created_ts']) ? ((int)$prow['created_ts'] * 1000) : 0;
        $payloadOn = xg_push_payload($pdo, $room, $senderPubkey, 1, $preview, false, $jobMid, $jobTs, (string)$senderDeviceId);
        $payloadOff = xg_push_payload($pdo, $room, $senderPubkey, 1, $preview, true, $jobMid, $jobTs, (string)$senderDeviceId);
        if (!is_string($payloadOn) || !is_string($payloadOff)) throw new Exception('push payload encode failed');
        $hasDeliveries = xg_schema_has($pdo, 'table', 'push_deliveries');
        $queueDelivery = function ($sub, $delaySec, $respectDelay) use ($pdo, $room, $senderPubkey) {
            /* One pending row per (room, endpoint): bursts and
               retries coalesce into msg_count instead of a
               push per message. $respectDelay (429 Retry-After)
               pushes next_attempt_at out; otherwise the sooner
               of existing/new wins so a due row stays due. */
            $pendingKey = hash('sha256', $room . '|' . $sub['endpoint_hash']);
            $when = $respectDelay
                ? 'next_attempt_at = GREATEST(next_attempt_at, DATE_ADD(NOW(), INTERVAL ? SECOND))'
                : 'next_attempt_at = LEAST(next_attempt_at, DATE_ADD(NOW(), INTERVAL ? SECOND))';
            $ins = $pdo->prepare('INSERT INTO push_deliveries (room, endpoint_hash, endpoint, p256dh, auth, sender_pubkey, msg_count, pending_key, next_attempt_at) VALUES (?, ?, ?, ?, ?, ?, 1, ?, DATE_ADD(NOW(), INTERVAL ? SECOND)) ON DUPLICATE KEY UPDATE msg_count = msg_count + 1, sender_pubkey = VALUES(sender_pubkey), endpoint = VALUES(endpoint), p256dh = VALUES(p256dh), auth = VALUES(auth), ' . $when);
            $delaySec = max(0, min(900, (int)$delaySec));
            $ins->execute(array($room, $sub['endpoint_hash'], $sub['endpoint'], $sub['p256dh'],
                $sub['auth'], $senderPubkey, $pendingKey, $delaySec, $delaySec));
        };
        /* Burst gate: one immediate high push per (room,
           endpoint) per 20 s (see header). */
        $toSend = array(); $coalesced = 0;
        $metaOk = $hasDeliveries && xg_meta_ensure($pdo);
        if ($metaOk) {
            /* Batched clock read/write: one SELECT + one upsert
               for the whole room, not two queries per recipient
               in front of the sends. Any failure = send all. */
            try {
                $clockKeys = array();
                foreach ($recipients as $i => $sub) {
                    $clockKeys[$i] = 'ps:' . substr(hash('sha256', $room . '|' . $sub['endpoint_hash']), 0, 40);
                }
                $ph = implode(',', array_fill(0, count($clockKeys), '?'));
                $cst = $pdo->prepare('SELECT k, v FROM xg_meta WHERE k IN (' . $ph . ')');
                $cst->execute(array_values($clockKeys));
                $clocks = array();
                foreach ($cst->fetchAll() as $crow) {
                    if (is_numeric($crow['v'])) $clocks[$crow['k']] = (int)$crow['v'];
                }
                $now = time(); $markRows = array(); $markParams = array(); $gateDone = 0;
                foreach ($recipients as $i => $sub) {
                    $gateDone++;
                    $last = $clocks[$clockKeys[$i]] ?? 0;
                    $age = $now - $last;
                    if ($last > 0 && $age >= 0 && $age < 20) {
                        try {
                            $queueDelivery($sub, 20 - $age, false);
                            $coalesced++;
                            continue;
                        } catch (Throwable $e) { /* queue failed: send instead */ }
                    }
                    $markRows[] = '(?, ?)';
                    $markParams[] = $clockKeys[$i];
                    $markParams[] = (string)$now;
                    $toSend[] = $sub;
                }
                if ($markRows) {
                    $ust = $pdo->prepare('INSERT INTO xg_meta (k, v) VALUES ' . implode(',', $markRows)
                        . ' ON DUPLICATE KEY UPDATE v = VALUES(v)');
                    $ust->execute($markParams);
                }
            } catch (Throwable $e) {
                /* Gate is best-effort, but never double-send a
                   recipient already coalesced into a delivery
                   row and never drop one the gate had not
                   reached yet. */
                if (!isset($gateDone) || $gateDone === 0) {
                    $toSend = $recipients; $coalesced = 0;
                } elseif ($gateDone < count($recipients)) {
                    $toSend = array_merge($toSend, array_slice($recipients, $gateDone));
                }
            }
        } else {
            $toSend = $recipients;
        }
        $deadline = microtime(true) + 10; /* publish-path budget; unsent remainder retries below */
        $transient = array();   /* retryable failures: array(sub, delaySec) */
        $dead = 0; $permanent = 0;
        $opts = xg_push_opts($room);
        foreach (array_chunk($toSend, 50) as $chunk) {
            if (microtime(true) >= $deadline) {
                foreach ($chunk as $sub) $transient[] = array($sub, 0);
                continue;
            }
            $items = array();
            foreach ($chunk as $i => $sub) {
                $items[$i] = array('endpoint' => $sub['endpoint'], 'p256dh' => $sub['p256dh'],
                    'auth' => $sub['auth'],
                    'payload' => !empty($sub['preview_off']) ? $payloadOff : $payloadOn);
            }
            $results = function_exists('wp_send_many')
                ? wp_send_many($items, $vapid['private'], $vapid['subject'], $opts)
                : array();
            foreach ($chunk as $i => $sub) {
                $r = $results[$i] ?? null;
                if (!is_array($r)) { $transient[] = array($sub, 0); continue; }
                if ($r['class'] === 'dead') {
                    $dead++;
                    try {
                        $del = $pdo->prepare('DELETE FROM push_subscriptions WHERE endpoint_hash = ?');
                        $del->execute(array($sub['endpoint_hash']));
                    } catch (Throwable $e) { /* cron will delete it on its next attempt */ }
                } elseif ($r['class'] === 'ok') {
                    $sentOk++;
                    try {
                        if (xg_schema_has($pdo, 'column', 'push_subscriptions', 'last_used_at')) {
                            $upd = $pdo->prepare('UPDATE push_subscriptions SET last_used_at = NOW() WHERE id = ?');
                            $upd->execute(array((int)$sub['id']));
                        }
                    } catch (Throwable $e) { /* cosmetic */ }
                } elseif (!empty($r['retryable'])) {
                    $delay = ($r['retryAfterSec'] !== null) ? (int)$r['retryAfterSec'] : 60;
                    $transient[] = array($sub, $delay);
                } else {
                    /* 400/401/403/413: same bytes/JWT will fail
                       again. Count + log the class (never the
                       endpoint/preview) so /push/test diagnosis
                       has a server-side counterpart. */
                    $permanent++;
                    error_log('x-group api: push permanent failure class=' . $r['class']
                        . ' code=' . var_export($r['code'], true) . ' service=' . $r['service']);
                }
            }
        }
        $wipePreview();   /* fanout attempted: snippet must not linger (retries go generic) */
        $queued = 0;
        if ($hasDeliveries) {
            foreach ($transient as $t) {
                try { $queueDelivery($t[0], $t[1], $t[1] > 60); $queued++; }
                catch (Throwable $e) { /* fall through to the unclaim logic */ }
            }
        }
        error_log('x-group api: push fanout job=' . (int)$jobId
            . ' recipients=' . count($recipients) . ' sent=' . $sentOk
            . ' coalesced=' . $coalesced . ' dead=' . $dead
            . ' permanent=' . $permanent . ' retryQueued=' . $queued
            . ' retryUnqueued=' . (count($transient) - $queued));
        if (!$transient || $queued === count($transient)) return;
        if ($sentOk === 0 && $queued === 0 && $coalesced === 0 && $permanent === 0) {
            /* Every send failed retryably and no per-recipient
               retry was queued: hand the whole job back to the
               cron (attempts+1, so a permanently failing job
               still drops after 3 like cron-handled jobs).
               Permanent failures stay claimed — re-running the
               job would only re-fail identically. */
            $st = $pdo->prepare('UPDATE push_jobs SET processed_at = NULL, attempts = attempts + 1 WHERE id = ? AND processed_at IS NOT NULL');
            $st->execute(array((int)$jobId));
            $claimed = false;
        }
        /* Partial success without delivery rows: stay claimed.
           Re-running the whole job would duplicate to the
           reached devices; the failed remainder is best-effort
           lost, same as the cron's direct-send mode. */
    } catch (Throwable $e) {
        error_log('x-group api: immediate push fanout failed: ' . $e->getMessage());
        if ($claimed) $wipePreview();
        if ($claimed && $sentOk === 0) {
            try {
                $st = $pdo->prepare('UPDATE push_jobs SET processed_at = NULL, attempts = attempts + 1 WHERE id = ? AND processed_at IS NOT NULL');
                $st->execute(array((int)$jobId));
            } catch (Throwable $e2) { /* stays claimed; stale cleanup drops it */ }
        }
    }
}

/* ------------------------------------------------------------------ */
/* 4-char user codes (the counter, POST /api/codes).                  */
/*                                                                    */
/* The encoding is the SAME permutation the Cloudflare worker used    */
/* (tools/counter-worker/worker.js) — and the same one the app uses   */
/* (seqToCode in index.html) — so existing codes stay valid and new   */
/* codes continue the same namespace:                                 */
/*   MOD = 36^4 = 1679616, MULTIPLIER = 1138573, OFFSET = 618576,     */
/*   code = base36((seq * MULTIPLIER + OFFSET) % MOD), zero-padded    */
/*   to 4 chars, alphabet 0-9A-Z. seq 1 maps to "1NTP". The           */
/*   permutation is a bijection, so every seq maps to a distinct      */
/*   code. Rude codes are never handed out: their seq is burned       */
/*   (skipped) and the next seq is taken instead.                     */
/* ------------------------------------------------------------------ */
define('XG_CODE_MOD', 1679616);
define('XG_CODE_MULTIPLIER', 1138573);
define('XG_CODE_OFFSET', 618576);
define('XG_CODE_ALPHABET', '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ');
/* Must stay in sync with worker.js and the app's CODE_RUDE. */
$xg_code_rude = array(
    'ANAL', 'ANUS', 'ARSE', 'CLIT', 'COCK', 'CRAP', 'CUNT', 'DICK',
    'DYKE', 'FUCK', 'FUKK', 'GOOK', 'JIZZ', 'KIKE', 'PISS', 'PORN',
    'SHIT', 'SLUT', 'SPIC', 'TWAT', 'WANK', 'WHOR', 'SH1T', '5HIT',
    'F0CK', 'C0CK', 'D1CK', 'P1SS', 'TW4T', 'SLU7', 'CUN7', 'FUKC',
    /* '0000' is not rude, but seq 1214832 maps to it and an
       all-zero code looks like a missing/unset code — burn it too. */
    '0000',
);

function xg_code_for_seq($seq) {
    $n = ($seq * XG_CODE_MULTIPLIER + XG_CODE_OFFSET) % XG_CODE_MOD;
    $s = '';
    do {
        $s = XG_CODE_ALPHABET[$n % 36] . $s;
        $n = (int)($n / 36);
    } while ($n > 0);
    return str_pad($s, 4, '0', STR_PAD_LEFT);
}

function xg_code_is_rude($code) {
    global $xg_code_rude;
    return in_array($code, $xg_code_rude, true);
}

/* Allocate the next code sequence, atomically.
   One UPDATE statement, row-locked: two simultaneous callers can
   never receive the same seq (the MySQL LAST_INSERT_ID trick —
   the UPDATE sets the session's last-insert-id to the new value,
   and the SELECT reads it back before anything else can run on
   this connection). A rude code burns its seq and the loop takes
   the next one. Returns array('seq' => N), array('exhausted' =>
   true) when the 4-char namespace is used up, or null when the
   counter is not usable (the counter_state row is missing — the
   table is seeded by schema-codes.sql at deploy time and is NEVER
   auto-created at 0 here, because seq 1 ("1NTP") is already taken
   by the first member; auto-seeding at 0 would hand out a
   duplicate). */
function xg_alloc_code_seq($pdo) {
    for ($i = 0; $i < 1000; $i++) {
        try {
            $st = $pdo->prepare('UPDATE counter_state SET seq = LAST_INSERT_ID(seq + 1) WHERE id = 1');
            $st->execute();
            if ($st->rowCount() === 0) return null; /* counter row missing — not seeded */
            $row = $pdo->query('SELECT LAST_INSERT_ID() AS s')->fetch();
            $seq = $row ? (int)$row['s'] : 0;
        } catch (PDOException $e) {
            error_log('x-group api: counter alloc failed: ' . $e->getMessage());
            return null;
        }
        if ($seq < 1) return null;
        if ($seq >= XG_CODE_MOD) return array('exhausted' => true);
        if (!xg_code_is_rude(xg_code_for_seq($seq))) return array('seq' => $seq);
        /* rude code — burn this seq and take the next one */
    }
    error_log('x-group api: counter alloc gave up after 1000 rude seqs in a row');
    return null;
}
