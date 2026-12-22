<?php
/* X Group — server API entry point (tools/server-api/api.php).
 *
 * Deploy: upload the modules beside api.php FIRST (lib.php,
 * webpush.php, schnorr.php, unfurl.php, fcm.php, auth.php,
 * hardening.php, device_first.php — see the deploy order in
 * server/tools-server-api/README.md), api.php last, plus
 * .htaccess into public_html/api/ on the API site; create
 * config.php there from config.php.example, import schema.sql
 * in phpMyAdmin, then hit GET /api/health. No shell step, no
 * Composer, no framework. Omitting auth.php (or an api.php
 * without its hook) 404s every /auth/v2 sign-in.
 *
 * What the API does: it is an ADDITIONAL transport for the chat
 * app, not a replacement for Nostr/MQTT/Blossom. The app posts
 * the SAME signed kind-1 event it would publish to a relay; the
 * server stores the envelope bytes as-is and never decrypts.
 * Joining, reading and publishing stay login-free — the sender is
 * identified by the device's Nostr pubkey, exactly as on the
 * relays. Accounts are opt-in only.
 *
 * What the server enforces (for server-routed messages ONLY —
 * the Nostr/MQTT paths remain honest-users, see README.md):
 *  - the 5,000-member cap (distinct sender pubkeys per room),
 *  - admin delete-for-everyone (the server's own admin list),
 *  - disappearing messages (expired rows are deleted by the cron),
 *  - view-once (per-recipient delivery, then expiry),
 *  - signature verification (BIP340 Schnorr, schnorr.php) and
 *    room binding on publish, signed group-meta writes, generic
 *    push payloads, and SSRF-guarded link unfurl (unfurl.php).
 *    Hardening round 12 Dec 2026 (audit #5/#6/#7/#8/#14).
 *  - the user directory (code -> pubkey/name/country for
 *    add-by-code), with signed-proof writes on the group-meta
 *    model (12 Dec 2026). Discoverability is MANDATORY
 *    (21 Dec 2026): every identity publishes its directory row
 *    and is searchable by name/@username/code through the
 *    search-only people endpoint below — there is no opt-out
 *    and no list endpoint; DELETE /directory is rejected and
 *    only account/identity deletion removes a row.
 *  - unique usernames (@name -> pubkey, one per pubkey, 7-day
 *    hold on released/changed-away names), with signed-proof
 *    claim/change/release (13 Dec 2026; schema-usernames.sql).
 *  - account recovery bundles: the client's encrypted identity
 *    export stored opaque per account (register/login/bundle),
 *    returned at login for restore on a new device; the server
 *    cannot decrypt it and never logs it (17 Dec 2026;
 *    account_bundles, created opportunistically).
 *  - recovery codes + password change/reset + account deletion
 *    (18 Dec 2026): a client-generated recovery code is stored
 *    only as a password_hash(); the bundle key is wrapped under
 *    BOTH the password and the code client-side, so a forgotten
 *    password can be reset with the code and the bundle re-wrapped
 *    without the server ever seeing plaintext. See LOCAL-FIRST.md
 *    for everything this server stores and for how long.
 */
require_once __DIR__ . '/lib.php';
require_once __DIR__ . '/webpush.php';
/* Optional hardening modules: deployed alongside api.php. The
   file_exists guard keeps the API up (with reduced checks,
   reported by /health) if an upload is partial — never a fatal. */
if (is_file(__DIR__ . '/schnorr.php')) require_once __DIR__ . '/schnorr.php';
if (is_file(__DIR__ . '/unfurl.php')) require_once __DIR__ . '/unfurl.php';
/* FCM wake-up push (native app, slice 8): guarded like the other
   optional modules — a partial upload keeps the API up with
   web push only, and /health reports fcm:false. */
if (is_file(__DIR__ . '/fcm.php')) require_once __DIR__ . '/fcm.php';
/* Phase-3/4 staged modules (device-first relay/explore/owner,
   hardening cap/proofs/routes): same guarded pattern — a
   partial upload keeps the API up with those routes absent
   (404) instead of fataling. Deploy order uploads them
   BEFORE this file (server/tools-server-api/README.md). */
if (is_file(__DIR__ . '/hardening.php')) require_once __DIR__ . '/hardening.php';
if (is_file(__DIR__ . '/device_first.php')) require_once __DIR__ . '/device_first.php';
/* Auth phase 2 (Google/email, /auth/v2/*): MUST stay wired —
   the 22 Dec 2026 FCM deploy overwrote api.php without this
   hook and every sign-in returned 404 unknown endpoint.
   Guarded so a partial upload degrades, never fatals. */
if (is_file(__DIR__ . '/auth.php')) require_once __DIR__ . '/auth.php';

/* Unique-username constants (contract below, by the directory):
   a released/changed-away name is held 7 days, a claim/change/
   release proof's signed ts must be within 10 minutes, and a
   batch availability check takes at most 20 names. Defined up
   here because /health (which exits before the usernames block
   runs) reports the usernames capability flag. */
define('XG_USERNAME_HOLD_SECONDS', 7 * 86400);
define('XG_USERNAME_PROOF_FRESH_SECONDS', 600);
define('XG_USERNAME_BATCH_MAX', 20);

/* Mandatory-discoverability people-search bounds (21 Dec 2026):
   search-only (no list endpoint anywhere), minimum 3-character
   query (exact @username/code are >= 3 by construction, so no
   exact identifier is lost), at most 10 people per answer.
   Anti-enumeration rate buckets live in the handler. */
define('XG_PEOPLE_SEARCH_MIN', 3);
define('XG_PEOPLE_SEARCH_MAX_Q', 30);
define('XG_PEOPLE_SEARCH_CAP', 10);

xg_cors();
$method = $_SERVER['REQUEST_METHOD'] ?? 'GET';

/* Path resolution: .htaccess rewrites /api/<path> to
   api.php?__path=<path>. PATH_INFO and the raw URI are fallbacks
   so the file also works when served without the rewrite. */
$path = '';
if (isset($_GET['__path']) && is_string($_GET['__path'])) $path = $_GET['__path'];
elseif (isset($_SERVER['PATH_INFO']) && is_string($_SERVER['PATH_INFO'])) $path = $_SERVER['PATH_INFO'];
else {
    $uri = parse_url($_SERVER['REQUEST_URI'] ?? '/', PHP_URL_PATH);
    $scriptDir = rtrim(dirname($_SERVER['SCRIPT_NAME'] ?? '/api.php'), '/');
    if ($scriptDir !== '' && strpos($uri, $scriptDir) === 0) $uri = substr($uri, strlen($scriptDir));
    $path = $uri;
}
$path = trim($path, '/');
$parts = $path === '' ? array() : explode('/', $path);
$seg = function ($i) use ($parts) { return isset($parts[$i]) ? $parts[$i] : null; };

/* ------------------------------------------------------------------ */
/* GET /api/health — liveness.                                        */
/* ------------------------------------------------------------------ */
if ($method === 'GET' && $seg(0) === 'health') {
    /* Public health is MINIMAL: liveness + server time (client
       clock-skew sync) only. Capability flags fingerprint the
       deployment (which hardening modules/extensions landed,
       whether FCM/usernames are configured, cron age), so they
       sit behind the cron secret: GET /health?detail=1 with
       header X-Cron-Secret. Deploy verification uses that;
       clients only ever need ok/time. */
    $detail = isset($_GET['detail']) && (string)$_GET['detail'] === '1';
    if ($detail) {
        $c = xg_config_try();
        $secret = is_array($c) && isset($c['cron_secret']) ? (string)$c['cron_secret'] : '';
        $given = isset($_SERVER['HTTP_X_CRON_SECRET']) ? (string)$_SERVER['HTTP_X_CRON_SECRET'] : '';
        if (strlen($secret) < 16 || $secret === 'REPLACE-WITH-A-LONG-RANDOM-STRING'
            || $given === '' || !hash_equals($secret, $given)) {
            xg_error(403, 'forbidden', 'bad cron secret');
        }
        xg_json(array(
            'ok' => true, 'version' => 1, 'time' => time(),
            'sigVerify' => function_exists('xg_verify_nostr_event') && (extension_loaded('gmp') || extension_loaded('bcmath')),
            'unfurl' => function_exists('xg_unfurl_url') && function_exists('curl_init'),
            'gd' => function_exists('imagecreatefromstring'),
            'usernames' => xg_usernames_health_flag(),
            'pushCronAgeSec' => xg_cron_last_run_age(),
            'fcm' => function_exists('xg_fcm_configured') && xg_fcm_configured(),
            /* auth.php loaded + hooked (the 22 Dec deploy that
               dropped it 404'd every sign-in while health stayed
               green). Module presence only — Google/SMTP/secret
               detail lives on GET /auth/v2/health. */
            'auth' => function_exists('xg_auth2_handle'),
            'hardening' => function_exists('xg_cap_admit'),
            'deviceFirst' => function_exists('xg_df_route'),
        ));
    }
    xg_json(array('ok' => true, 'version' => 1, 'time' => time()));
}

/* ------------------------------------------------------------------ */
/* GET /api/vapid — the server's Web Push public key, so the app can
   subscribe under it. Null when no key is configured (push is
   then unavailable, everything else still works).                  */
/* ------------------------------------------------------------------ */
if ($method === 'GET' && $seg(0) === 'vapid') {
    $c = xg_config();
    $pub = isset($c['vapid_public']) && is_string($c['vapid_public']) ? $c['vapid_public'] : null;
    xg_json(array('ok' => true, 'vapidPublicKey' => $pub));
}

/* ------------------------------------------------------------------ */
/* POST /api/codes — allocate the next 4-char user code.
   Body: ignored entirely (like the Cloudflare worker before it).
   Returns {"ok": true, "seq": N}; the app turns the seq into the
   code with the same permutation the worker used (seq 1 -> "1NTP").
   Anonymous — no account, no token, no personal data is read or
   stored; the only state is one integer (see counter_state).
   Rate-limited per IP (a device needs one code, ever). 409 when
   the 4-char namespace is exhausted; 500 when the counter is not
   seeded (import schema-codes.sql and seed it — see README).      */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'codes' && $seg(1) === null) {
    if (!xg_rate_limit('codes:ip:' . xg_client_ip(), 10, 60)) xg_error(429, 'rate_limited', 'too many code requests from this address');
    $pdo = xg_db();
    $got = xg_alloc_code_seq($pdo);
    if ($got === null) xg_error(500, 'counter_unavailable', 'the code counter is not available');
    if (isset($got['exhausted'])) xg_error(409, 'exhausted', 'the 4-character code namespace is exhausted');
    xg_json(array('ok' => true, 'seq' => (int)$got['seq']));
}

/* ------------------------------------------------------------------ */
/* POST /api/messages — publish an envelope to a room.
   Body: {"room": "...", "event": {...},
          "viewOnce": bool?, "deviceId": "...?", "token": "...?"}
   "pushPreview": {"from","group","kind","text"} is the
   sender-generated lock-screen snippet (see
   xg_clean_push_preview in lib.php for the honest privacy
   note). It is validated/capped here and held ONLY in this
   request's memory for the immediate fanout — the server
   stores no preview plaintext anywhere (push_jobs.preview
   and sender_name stay NULL/'', messages.preview NULL,
   never logged). Cron/retry sends go generic.
   The token is optional and only links the publish to an account
   (for the admin list); transport never requires it.

   Hardening (audit #5/#7/#14, 12 Dec 2026):
   - The event signature AND recomputed id are verified
     (schnorr.php). A forged or tampered event is a 400, and
     verification FAILS CLOSED (503) when schnorr.php or a
     bigint extension is missing (audit track B: shape-only
     acceptance let anyone forge any sender, fill the member
     cap and resurrect deleted messages). The client treats
     a non-2xx as "not confirmed" and the relay transports
     still carry the message, so this degrades, not breaks.
   - The body's room must equal the event's signed g tag (and
     the v2 envelope's room field when present): no cross-room
     replay/injection.
   - pushPreview/viewOnce/deviceId sit OUTSIDE the signed event,
     so they are never trusted for anything but the sender's own
     notification snippet: accepted only after the event
     signature verifies (and DM party check), capped/sanitised,
     stripped for preview-off recipients, and forced label-only
     for signed view-once. A sender can only preview their OWN
     message this way. View-once itself is derived from the
     SIGNED v1 content only.
   - Duplicate publish of the same event is idempotent: same
     row id back, NO second push job (replay != push spam).
     A different event reusing a message id is a 409, never a
     silent swallow.
   - Rate limits are per-endpoint keys: publish IP, publish
     pubkey, publish room.                               */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'messages' && $seg(1) === null) {
    $body = xg_input();
    if (!xg_rate_limit('publish:ip:' . xg_client_ip(), 240, 60)) xg_error(429, 'rate_limited', 'too many requests from this address');
    $room = $body['room'] ?? null;
    $event = $body['event'] ?? null;
    if (!xg_valid_room($room)) xg_error(400, 'bad_room', 'room is missing or invalid');
    $err = xg_validate_event($event);
    if ($err !== null) xg_error(400, 'bad_event', $err);
    /* Room binding: body room == signed g tag. */
    if (xg_event_room_tag($event) !== $room) xg_error(400, 'room_mismatch', 'event room tag does not match the publish room');
    $content = json_decode($event['content'], true);
    if (!is_array($content)) xg_error(400, 'bad_event', 'envelope content is not a JSON object');
    $mid = (isset($content['id']) && is_string($content['id'])) ? $content['id'] : null;
    if ($mid === null || $mid === '' || strlen($mid) > 128) xg_error(400, 'bad_event', 'envelope content has no valid message id');
    /* v2 envelope binding: its room field (when present) and its
       sender must agree with the signed event around it. */
    if (($content['v'] ?? null) === 2) {
        if (isset($content['room']) && $content['room'] !== $room) xg_error(400, 'room_mismatch', 'envelope room does not match the publish room');
        if (($content['from'] ?? null) !== $event['pubkey']) xg_error(400, 'bad_event', 'envelope sender does not match the event signer');
    }
    $sender = $event['pubkey'];
    if (!xg_rate_limit('publish:pub:' . $sender, 120, 60)) xg_error(429, 'rate_limited', 'too many messages from this device');
    if (!xg_rate_limit('publish:room:' . $room, 3000, 60)) xg_error(429, 'rate_limited', 'this group is sending too fast');
    /* Signature + id verification (before any state is touched,
       so a squatted message id cannot block the real message).
       Fail closed: no verifier, no server-routed publish. */
    if (!function_exists('xg_verify_nostr_event')) xg_error(503, 'proof_unverifiable', 'signature verification is not available on this server');
    $verified = xg_verify_nostr_event($event);
    if ($verified === null) xg_error(503, 'proof_unverifiable', 'signature verification is not available on this server');
    if ($verified !== true) xg_error(400, 'bad_signature', 'event signature does not verify');
    /* C1: a DM room only accepts publishes from one of its two
       parties. Without this, anyone could publish into
       dm-<victim>-<friend>, queue a push to the victim, and the
       tap would open a DM with the ATTACKER (sender pubkey in
       the #d= url) — a stranger redirect dressed as a friend. */
    if (xg_is_dm_room($room) && !xg_dm_sender_is_party($room, $sender)) {
        xg_error(403, 'not_party', 'sender is not a party to this direct-message room');
    }
    /* An already-expired envelope is never stored and never
       queues a push: replaying a disappearing message after
       its timer (it is public on the relays) must not wake
       every phone again. */
    $expiresMsEarly = xg_event_expires_at_ms($event);
    if ($expiresMsEarly !== null && $expiresMsEarly <= time() * 1000) {
        xg_error(400, 'expired_event', 'this message has already expired');
    }
    $pdo = xg_db();
    /* Idempotent duplicate / message-id conflict / same-sender
       replacement. A sender re-encrypting the SAME message id
       under a healed key (resendDmPending: the first copy was
       encrypted before the peer's bundle was known, so the peer
       can never open it) must replace the stored envelope, not
       409 — otherwise the server leg keeps serving the dead
       ciphertext forever and the DM stays a locked placeholder.
       Replacement is same verified sender + same room + same id
       only, never for view-once rows (a consumed view-once must
       not resurrect), and the tombstone check below still runs
       before anything is replaced. The row is re-inserted with
       a NEW row id inside the transaction, so poll cursors that
       already passed the dead copy fetch the healed one; the
       existing push job is kept (INSERT IGNORE), so a heal
       never re-notifies. */
    $replaceRowId = 0;
    $st = $pdo->prepare('SELECT id, event, sender_pubkey, view_once FROM messages WHERE room = ? AND message_id = ? LIMIT 1');
    $st->execute(array($room, $mid));
    $existing = $st->fetch();
    if ($existing) {
        $existingEvent = json_decode((string)$existing['event'], true);
        $existingId = (is_array($existingEvent) && isset($existingEvent['id'])) ? $existingEvent['id'] : null;
        if ($existingId === $event['id'] && $existing['sender_pubkey'] === $sender) {
            xg_json(array('ok' => true, 'id' => (int)$existing['id'], 'storedAt' => (int)(microtime(true) * 1000), 'duplicate' => true), 200);
        }
        $newViewOnce = ((($content['v'] ?? null) !== 2) && !empty($content['viewOnce'])) ? 1 : 0;
        if ($existing['sender_pubkey'] === $sender && (int)$existing['view_once'] === 0 && $newViewOnce === 0) {
            $replaceRowId = (int)$existing['id'];
        } else {
            xg_error(409, 'message_id_conflict', 'a different message already uses this id in this group');
        }
    }
    /* Delete-for-everyone tombstone (schema-security.sql,
       feature-detected): an admin-deleted (or legacy view-once
       consumed) message id can never be resurrected by
       replaying its public signed envelope. Without the table
       this degrades to the old behaviour. */
    if (xg_table_exists('message_tombstones')) {
        $st = $pdo->prepare('SELECT 1 FROM message_tombstones WHERE room = ? AND message_id = ? LIMIT 1');
        $st->execute(array($room, $mid));
        if ($st->fetch()) xg_error(410, 'deleted_message', 'this message was deleted');
    }
    /* Owner ban (device-first moderation): a banned pubkey is
       refused by the server relay. Honest-users limit: relays/
       MQTT still carry them; honest clients drop banned
       senders via group safety. */
    if (xg_table_exists('banned_pubkeys')) {
        $bst = $pdo->prepare('SELECT 1 FROM banned_pubkeys WHERE pubkey = ? LIMIT 1');
        $bst->execute(array($sender));
        if ($bst->fetch()) xg_error(403, 'banned', 'this device is suspended from the server relay');
    }
    /* The 5,000-member cap, atomically: xg_cap_admit locks the
       room counter row, backfills/reconciles the roster COUNT
       on first sight, admits existing members always, and
       FAILS CLOSED for a new sender it cannot verify. Without
       the phase-4 schema it returns null and the legacy
       distinct-sender count applies (also fail-closed now).
       Filling the cap needs 5,000 real keypairs publishing
       signed events, rate-limited above — Sybil resistance is
       still not claimed. */
    $capVerdict = function_exists('xg_cap_admit')
        ? xg_cap_admit($pdo, $room, $sender) : null;
    if ($capVerdict === false) xg_error(403, 'room_full', 'This group is full');
    if ($capVerdict === null && strpos($room, 'gc-') === 0) {
        $st = $pdo->prepare('SELECT 1 FROM messages WHERE room = ? AND sender_pubkey = ? LIMIT 1');
        $st->execute(array($room, $sender));
        if (!$st->fetch()) {
            if (xg_room_sender_count($room) >= 5000) xg_error(403, 'room_full', 'This group is full');
        }
    }
    $expiresMs = xg_event_expires_at_ms($event);
    /* Clamp absurd expiries to the 30-day retention window. */
    if ($expiresMs !== null) $expiresMs = min($expiresMs, (time() + 31 * 86400) * 1000);
    $expiresAt = ($expiresMs !== null) ? gmdate('Y-m-d H:i:s', (int)($expiresMs / 1000)) : null;
    /* View-once from the signed v1 content only (see header). */
    $viewOnce = ((($content['v'] ?? null) !== 2) && !empty($content['viewOnce'])) ? 1 : 0;
    $eventJson = json_encode($event, JSON_UNESCAPED_SLASHES);
    $nowMs = (int)(microtime(true) * 1000);
    $rowId = 0;
    $pushJobId = 0;
    $pushWorthy = false;
    $pushPreview = null; /* in-memory only; never persisted */
    $senderDevice = null;
    try {
        $pdo->beginTransaction();
        if ($replaceRowId > 0) {
            /* Same-sender replacement: drop the dead row so the
               healed envelope lands with a fresh row id (poll
               cursors past the old row still fetch it). */
            $del = $pdo->prepare('DELETE FROM messages WHERE id = ? AND room = ? AND message_id = ? AND sender_pubkey = ?');
            $del->execute(array($replaceRowId, $room, $mid, $sender));
        }
        $st = $pdo->prepare('INSERT INTO messages (room, message_id, event, sender_pubkey, event_created_at, expires_at, view_once, preview) VALUES (?, ?, ?, ?, ?, ?, ?, NULL) ON DUPLICATE KEY UPDATE id = LAST_INSERT_ID(id)');
        $st->execute(array($room, $mid, $eventJson, $sender, (int)$event['created_at'], $expiresAt, $viewOnce));
        $rowId = (int)$pdo->lastInsertId();
        /* Race re-check inside the transaction: a concurrent
           publish of a DIFFERENT event under the same message
           id may have won the unique key between the duplicate
           check above and this insert (ON DUPLICATE KEY then
           silently returned the winner's row). Verify the
           stored row really is this event; otherwise 409 and
           no push job is queued for the loser. */
        $st = $pdo->prepare('SELECT id, event, sender_pubkey FROM messages WHERE room = ? AND message_id = ? LIMIT 1 FOR UPDATE');
        $st->execute(array($room, $mid));
        $stored = $st->fetch();
        $storedEvent = $stored ? json_decode((string)$stored['event'], true) : null;
        if (!$stored || !is_array($storedEvent) || ($storedEvent['id'] ?? null) !== $event['id'] || $stored['sender_pubkey'] !== $sender) {
            $pdo->rollBack();
            xg_error(409, 'message_id_conflict', 'a different message already uses this id in this group');
        }
        $rowId = (int)$stored['id'];
        /* Creator-admin: only the room's FIRST-EVER publisher
           (this insert is its first server message) with a
           signed-in account becomes its first admin. Before
           this, ANY later publisher became admin of a room
           whose creator had no account (or whose admins were
           all removed) — a delete-for-everyone hijack. */
        $st = $pdo->prepare('SELECT COUNT(*) AS c FROM messages WHERE room = ?');
        $st->execute(array($room));
        $mc = $st->fetch();
        $st = $pdo->prepare('SELECT COUNT(*) AS c FROM room_admins WHERE room = ?');
        $st->execute(array($room));
        $ac = $st->fetch();
        if ($mc && (int)$mc['c'] === 1 && $ac && (int)$ac['c'] === 0) {
            $acct = xg_token_account($body);
            if ($acct) {
                $st = $pdo->prepare('INSERT IGNORE INTO room_admins (room, account_id, added_by) VALUES (?, ?, ?)');
                $st->execute(array($room, (int)$acct['id'], (int)$acct['id']));
            }
        }
        /* Queue ONE push job. INSERT IGNORE + the unique
           (room, message_id) key from schema-hardening.sql make
           it idempotent even under concurrent duplicate posts;
           before that import, the duplicate check above already
           stops replays. The snippet (if any) is stored only
           here, never in messages, and nulled after fanout. The
           sender's device id rides along so push can skip the
           sender's own devices. After commit, immediate fanout
           is attempted for small recipient counts (a dead/slow
           cron must not eat the push); the cron remains the
           path for large rooms and retries. */
        $senderDevice = (isset($body['deviceId']) && is_string($body['deviceId']) && preg_match('/^[A-Za-z0-9._-]{1,128}$/', $body['deviceId']) === 1) ? $body['deviceId'] : null;
        /* C3: system traffic (location-update / p2p-signal /
           group-note / notice, via the signed push flag) is
           stored for history/sync but NEVER queues a push. */
        $pushWorthy = xg_push_worthy($event, $content);
        if ($pushWorthy) {
            $pushPreview = xg_clean_push_preview($body['pushPreview'] ?? null);
            if ($viewOnce) {
                /* Signed view-once: label only, whatever the
                   sender claimed — no caption, no content. */
                $voKind = ($pushPreview && ($pushPreview['kind'] ?? '') === 'view-once-video')
                    ? 'view-once-video' : 'view-once-photo';
                $pushPreview = array('from' => $pushPreview['from'] ?? '', 'group' => '',
                    'kind' => $voKind, 'text' => '');
            } elseif ((($content['v'] ?? null) !== 2) && isset($content['expiresAt'])
                && is_numeric($content['expiresAt'])) {
                /* Disappearing (v1-visible timer; a legacy
                   sentAt+retention stamp is not a timer): generic.
                   E2EE clients simply omit the preview. */
                $cts = (isset($content['ts']) && is_numeric($content['ts'])) ? (float)$content['ts'] : 0;
                if ($cts <= 0 || abs((float)$content['expiresAt'] - ($cts + 30 * 86400 * 1000)) > 60000) {
                    $pushPreview = null;
                }
            }
            /* No preview plaintext at rest: sender_name/preview
               are written empty, always. $pushPreview rides to
               the immediate fanout in memory below. */
            $st = $pdo->prepare('INSERT IGNORE INTO push_jobs (message_id, room, sender_pubkey, sender_name, preview, sender_device_id) VALUES (?, ?, ?, ?, ?, ?)');
            $st->execute(array($mid, $room, $sender, '', null, $senderDevice));
            /* rowCount 1 = this publish inserted the job;
               0 = INSERT IGNORE swallowed a duplicate, and
               lastInsertId() must not be trusted then (it can
               still hold the message row id from above). Only
               a job THIS publish inserted gets immediate
               fanout — a replay never re-pushes. */
            $pushJobId = ((int)$st->rowCount() === 1) ? (int)$pdo->lastInsertId() : 0;
        }
        $pdo->commit();
    } catch (PDOException $e) {
        try { if ($pdo->inTransaction()) $pdo->rollBack(); } catch (Exception $e2) {}
        error_log('x-group api: publish failed: ' . $e->getMessage());
        xg_error(500, 'store_failed', 'could not store the message');
    }
    /* Immediate push fanout (<=200 recipients in parallel,
       atomically claimed; larger/failing jobs stay with the
       cron). On PHP-FPM the publish response is flushed FIRST
       (fastcgi_finish_request) and fanout runs right after in
       the same request: the sender is not held for the fanout,
       cannot abort it by closing the tab, and delivery still
       does not wait for the cron. Without FPM, fanout runs
       before the response exactly as before. Either way push
       can never break a publish that already committed. */
    $publishResponse = array('ok' => true, 'id' => $rowId, 'storedAt' => $nowMs, 'replaced' => $replaceRowId > 0);
    /* FCM wake (native closed app) runs BEFORE Web Push fanout:
       a 200-recipient web fanout must not delay the phone wake.
       Exactly once per queued job (INSERT IGNORE dedupes
       replays) — plus once for a same-sender HEAL replacement:
       the first copy may have woken the phone into a locked
       placeholder, and without a second wake the healed copy
       sits unread until the app is opened. Heal wakes carry
       the same message id; the phone dedupes by filing. */
    $fcmWake = ($pushJobId > 0 || ($replaceRowId > 0 && $pushWorthy));
    if (($pushJobId > 0 || $fcmWake) && function_exists('fastcgi_finish_request')) {
        http_response_code(201);
        header('Content-Type: application/json; charset=utf-8');
        header('Cache-Control: no-store');
        header('X-Content-Type-Options: nosniff');
        echo json_encode($publishResponse, JSON_UNESCAPED_SLASHES | JSON_INVALID_UTF8_SUBSTITUTE);
        if (function_exists('ignore_user_abort')) ignore_user_abort(true);
        fastcgi_finish_request();
        if ($fcmWake && function_exists('xg_fcm_wake')) {
            xg_fcm_wake($pdo, $room, $sender, $senderDevice, $mid);
        }
        if ($pushJobId > 0) {
            try {
                xg_push_immediate_fanout($pdo, $pushJobId, $room, $sender, $senderDevice, $pushPreview);
            } catch (Throwable $e) {
                error_log('x-group api: immediate push fanout failed: ' . $e->getMessage());
            }
        }
        exit;
    }
    if ($fcmWake && function_exists('xg_fcm_wake')) {
        xg_fcm_wake($pdo, $room, $sender, $senderDevice, $mid);
    }
    if ($pushJobId > 0) {
        try {
            xg_push_immediate_fanout($pdo, $pushJobId, $room, $sender, $senderDevice, $pushPreview);
        } catch (Throwable $e) {
            error_log('x-group api: immediate push fanout failed: ' . $e->getMessage());
        }
    }
    xg_json($publishResponse, 201);
}

/* ------------------------------------------------------------------ */
/* GET /api/messages — poll / backfill envelopes in a room.
   Cursors are server row ids. Two paging directions:

   Forward (poll + new-member backfill):
     ?room=...&since=<rowId>&limit=100&pub=<myPubkey>
     Rows with id > since, OLDEST FIRST, at most `limit` (<=100).
     since=0 is the OLDEST page in the room — this is the
     backfill fix (audit #6): the old since=0 returned the most
     recent page, so a new member paging forward from it skipped
     all older history permanently. Response `next` is the last
     row id returned (feed it back as `since`); `hasMore` says
     whether another page exists after this one.

   Backward (older history):
     ?room=...&before=<rowId>&limit=100&pub=<myPubkey>
     The page IMMEDIATELY OLDER than `before` (id < before),
     returned oldest-first. Response `prev` is the first row id
     returned (feed it back as `before` for the next older
     page); `hasMoreBefore` says whether older rows remain.
     Legacy form: before >= 1000000000 is read as a unix-seconds
     event_created_at cursor (the pre-hardening client sent
     that); row ids will not reach that range in practice.

   Expired rows are never returned. View-once rows are delivered
   PER RECIPIENT (audit #6): with view_once_deliveries imported
   (schema-hardening.sql) each pubkey gets a view-once row at
   most once and the row survives for other recipients until
   expiry; without the table, the legacy deliver-once-then-
   delete applies. Either way a poll with no valid `pub`, or
   from the sender, never consumes a view-once row. Honest
   limit: `pub` is a claimed identity (no signed read proof in
   the deployed client), so rotating pubkeys can re-fetch —
   the app's own view-once rules remain the real gate.
   Read rate limits: per IP+room and per IP (audit #6/#14).   */
/* ------------------------------------------------------------------ */
if ($method === 'GET' && $seg(0) === 'messages' && $seg(1) === null) {
    $room = $_GET['room'] ?? null;
    if (!xg_valid_room($room)) xg_error(400, 'bad_room', 'room is missing or invalid');
    if (!xg_rate_limit('poll:iproom:' . xg_client_ip() . ':' . $room, 180, 60)) xg_error(429, 'rate_limited', 'polling too fast');
    if (!xg_rate_limit('poll:ip:' . xg_client_ip(), 900, 60)) xg_error(429, 'rate_limited', 'polling too fast');
    $since = isset($_GET['since']) ? (int)$_GET['since'] : 0;
    if ($since < 0) $since = 0;
    $before = isset($_GET['before']) ? (int)$_GET['before'] : 0;
    if ($before < 0) $before = 0;
    $limit = isset($_GET['limit']) ? (int)$_GET['limit'] : 100;
    if ($limit < 1) $limit = 1;
    if ($limit > 100) $limit = 100;
    $myPub = (isset($_GET['pub']) && xg_valid_pubkey($_GET['pub'])) ? $_GET['pub'] : null;
    /* View-once identity must be PROVEN, not claimed: pub is
       honoured only with a fresh signed proof binding pub+room
       (header X-XG-Proof: base64 JSON event, or ?proof=).
       Without it the poll is anonymous and view-once rows are
       withheld — a claimed pub used to let anyone consume a
       victim's view-once deliveries. DM rooms additionally
       require pub to be a party. Fail-closed when the
       hardening module (proof verifier) is absent. */
    if ($myPub !== null) {
        $proofRaw = null;
        $proofHeader = isset($_SERVER['HTTP_X_XG_PROOF']) ? (string)$_SERVER['HTTP_X_XG_PROOF'] : '';
        if ($proofHeader !== '' && strlen($proofHeader) <= 8192) {
            $decoded = base64_decode(strtr($proofHeader, '-_', '+/'), true);
            if (is_string($decoded)) $proofRaw = json_decode($decoded, true);
        } elseif (isset($_GET['proof']) && is_string($_GET['proof']) && strlen($_GET['proof']) <= 8192) {
            $decoded = base64_decode(strtr($_GET['proof'], '-_', '+/'), true);
            if (is_string($decoded)) $proofRaw = json_decode($decoded, true);
        }
        $proofOk = function_exists('xg_pub_proof_ok')
            && xg_pub_proof_ok($myPub, $room, $proofRaw);
        if (!$proofOk) $myPub = null;
        if ($myPub !== null && xg_is_dm_room($room)
            && !xg_dm_sender_is_party($room, $myPub)) $myPub = null;
    }
    $pdo = xg_db();
    $fetch = $limit + 1; /* one extra row answers hasMore exactly */
    $hasMore = false;
    $hasMoreBefore = false;
    if ($before > 0) {
        if ($before >= 1000000000) {
            /* Legacy created_at cursor (see header). */
            $st = $pdo->prepare('SELECT id, message_id, event, sender_pubkey, view_once FROM messages WHERE room = ? AND event_created_at < ? AND (expires_at IS NULL OR expires_at > NOW()) ORDER BY id DESC LIMIT ?');
            $st->bindValue(1, $room, PDO::PARAM_STR);
            $st->bindValue(2, $before, PDO::PARAM_INT);
            $st->bindValue(3, $fetch, PDO::PARAM_INT);
        } else {
            $st = $pdo->prepare('SELECT id, message_id, event, sender_pubkey, view_once FROM messages WHERE room = ? AND id < ? AND (expires_at IS NULL OR expires_at > NOW()) ORDER BY id DESC LIMIT ?');
            $st->bindValue(1, $room, PDO::PARAM_STR);
            $st->bindValue(2, $before, PDO::PARAM_INT);
            $st->bindValue(3, $fetch, PDO::PARAM_INT);
        }
        $st->execute();
        $rows = $st->fetchAll();
        if (count($rows) > $limit) { $hasMoreBefore = true; $rows = array_slice($rows, 0, $limit); }
        $rows = array_reverse($rows); /* oldest-first on the wire */
    } else {
        $st = $pdo->prepare('SELECT id, message_id, event, sender_pubkey, view_once FROM messages WHERE room = ? AND id > ? AND (expires_at IS NULL OR expires_at > NOW()) ORDER BY id ASC LIMIT ?');
        $st->bindValue(1, $room, PDO::PARAM_STR);
        $st->bindValue(2, $since, PDO::PARAM_INT);
        $st->bindValue(3, $fetch, PDO::PARAM_INT);
        $st->execute();
        $rows = $st->fetchAll();
        if (count($rows) > $limit) { $hasMore = true; $rows = array_slice($rows, 0, $limit); }
    }
    $perRecipient = xg_table_exists('view_once_deliveries');
    $out = array();
    $next = ($before > 0 && $before < 1000000000) ? $before : $since;
    $prev = null;
    $consumeIds = array();
    foreach ($rows as $r) {
        $id = (int)$r['id'];
        if ($prev === null || $id < $prev) $prev = $id;
        if ($before === 0 && $id > $next) $next = $id;
        if ($before > 0 && $id > $next && $before >= 1000000000) $next = $id;
        if ((int)$r['view_once'] === 1) {
            if ($myPub === null) continue; /* anonymous poll never consumes view-once */
            if ($r['sender_pubkey'] === $myPub) continue; /* my own: leave it for recipients */
            if ($perRecipient) {
                try {
                    $ins = $pdo->prepare('INSERT IGNORE INTO view_once_deliveries (message_row_id, recipient_pubkey) VALUES (?, ?)');
                    $ins->execute(array($id, $myPub));
                    if ((int)$ins->rowCount() === 0) continue; /* already delivered to this recipient */
                } catch (PDOException $e) {
                    continue; /* fail closed: do not deliver view-once twice */
                }
            } else {
                $consumeIds[] = $id; /* legacy: delivered once, then gone */
            }
        }
        $ev = json_decode($r['event'], true);
        if (!is_array($ev)) continue;
        $out[] = $ev;
    }
    if ($consumeIds) {
        /* Tombstone legacy-consumed view-once ids first (when
           the table exists) so a replay cannot resurrect them. */
        if (xg_table_exists('message_tombstones')) {
            try {
                $ins = $pdo->prepare('INSERT IGNORE INTO message_tombstones (room, message_id, deleted_at) SELECT room, message_id, ? FROM messages WHERE id IN (' . implode(',', array_fill(0, count($consumeIds), '?')) . ')');
                $ins->execute(array_merge(array(time()), $consumeIds));
            } catch (PDOException $e) { /* best-effort */ }
        }
        $placeholders = implode(',', array_fill(0, count($consumeIds), '?'));
        $st = $pdo->prepare('DELETE FROM messages WHERE id IN (' . $placeholders . ')');
        $st->execute($consumeIds);
    }
    xg_json(array(
        'ok' => true, 'messages' => $out, 'next' => $next,
        'prev' => $prev, 'hasMore' => $hasMore, 'hasMoreBefore' => $hasMoreBefore,
    ));
}

/* ------------------------------------------------------------------ */
/* DELETE /api/messages — admin-only delete-for-everyone.
   Body: {"token": "...", "room": "...", "messageId": "..."}
   The caller's account must be in the room's server admin list.
   The row is removed; the app still sends its normal Nostr
   delete event as well, so wss-only copies disappear too.         */
/* ------------------------------------------------------------------ */
if ($method === 'DELETE' && $seg(0) === 'messages' && $seg(1) === null) {
    $body = xg_input();
    if (!xg_rate_limit('delete:ip:' . xg_client_ip(), 60, 60)) xg_error(429, 'rate_limited', 'too many requests from this address');
    $acct = xg_token_account($body);
    if (!$acct) xg_error(401, 'auth_required', 'a signed-in server account is required');
    $room = $body['room'] ?? null;
    $mid = $body['messageId'] ?? null;
    if (!xg_valid_room($room)) xg_error(400, 'bad_room', 'room is missing or invalid');
    if (!is_string($mid) || $mid === '' || strlen($mid) > 128) xg_error(400, 'bad_message', 'messageId is missing or invalid');
    if (!xg_is_room_admin((int)$acct['id'], $room)) xg_error(403, 'not_admin', 'only a room admin can delete for everyone');
    $pdo = xg_db();
    /* Tombstone even when no row exists yet, so the envelope
       cannot be (re)published after the delete. */
    if (xg_table_exists('message_tombstones')) {
        $st = $pdo->prepare('INSERT IGNORE INTO message_tombstones (room, message_id, deleted_at) VALUES (?, ?, ?)');
        $st->execute(array($room, $mid, time()));
    }
    $st = $pdo->prepare('DELETE FROM messages WHERE room = ? AND message_id = ?');
    $st->execute(array($room, $mid));
    $deleted = (int)$st->rowCount();
    $st = $pdo->prepare('DELETE FROM push_jobs WHERE room = ? AND message_id = ? AND processed_at IS NULL');
    $st->execute(array($room, $mid));
    xg_json(array('ok' => true, 'deleted' => $deleted));
}

/* ------------------------------------------------------------------ */
/* POST /api/rooms/admins — add or remove a room admin.
   Body: {"token": "...", "room": "...", "username": "...",
          "action": "add"|"remove"} — caller must already be an
   admin of the room.                                                */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'rooms' && $seg(1) === 'admins') {
    $body = xg_input();
    if (!xg_rate_limit('admins:ip:' . xg_client_ip(), 30, 60)) xg_error(429, 'rate_limited', 'too many requests from this address');
    $acct = xg_token_account($body);
    if (!$acct) xg_error(401, 'auth_required', 'a signed-in server account is required');
    $room = $body['room'] ?? null;
    $username = $body['username'] ?? null;
    $action = $body['action'] ?? null;
    if (!xg_valid_room($room)) xg_error(400, 'bad_room', 'room is missing or invalid');
    if (!is_string($username) || $username === '') xg_error(400, 'bad_username', 'username is missing');
    if ($action !== 'add' && $action !== 'remove') xg_error(400, 'bad_action', 'action must be add or remove');
    if (!xg_is_room_admin((int)$acct['id'], $room)) xg_error(403, 'not_admin', 'only a room admin can change admins');
    $pdo = xg_db();
    $st = $pdo->prepare('SELECT id FROM accounts WHERE username = ? LIMIT 1');
    $st->execute(array($username));
    $target = $st->fetch();
    if (!$target) xg_error(404, 'no_such_account', 'no account with that username');
    if ($action === 'add') {
        $st = $pdo->prepare('INSERT IGNORE INTO room_admins (room, account_id, added_by) VALUES (?, ?, ?)');
        $st->execute(array($room, (int)$target['id'], (int)$acct['id']));
    } else {
        /* Never remove the last admin: an admin-less room was
           claimable by its next publisher. */
        $st = $pdo->prepare('SELECT COUNT(*) AS c FROM room_admins WHERE room = ?');
        $st->execute(array($room));
        $ac = $st->fetch();
        if ($ac && (int)$ac['c'] <= 1) xg_error(409, 'last_admin', 'a group must keep at least one admin');
        $st = $pdo->prepare('DELETE FROM room_admins WHERE room = ? AND account_id = ?');
        $st->execute(array($room, (int)$target['id']));
    }
    xg_json(array('ok' => true));
}

/* ------------------------------------------------------------------ */
/* Account recovery bundles (17 Dec 2026).
   A bundle is the client's OWN encrypted identity export
   (kind x-group-identity-encrypted or
   x-group-recovery-encrypted), stored OPAQUE: the server
   cannot decrypt it, never tries, and never logs it — only
   its kind + version are checked so junk cannot be parked
   here. Signing in on a new device returns the bundle, the
   client decrypts it locally (password-derived key), and
   the identity is restored. One bundle per account;
   POST /api/auth/bundle replaces it, login only ever fills
   an EMPTY slot (first backup) and never overwrites.
   The table is created opportunistically (the xg_meta
   heartbeat pattern), so deploying api.php + lib.php is
   enough — no manual schema import;
   schema-account-recovery.sql carries the same CREATE for
   phpMyAdmin. bundleUpdatedAt is epoch milliseconds.
   Future Google sign-in plugs in HERE, beside password
   login: verify the Google ID token, map its subject to an
   accounts row (an auth_provider column defaulting to
   'password' plus a provider-subject column, added then),
   mint the same session token, and bundle storage/return
   below is reused unchanged. No provider column exists yet
   — password is the only provider today.                   */
/* ------------------------------------------------------------------ */
define('XG_BUNDLE_MAX_CHARS', 1500000);
/* Wire cap for auth bodies: a max-size bundle (1.5M chars)
   JSON-escaped inside the request object, plus headroom. */
define('XG_AUTH_BODY_MAX_BYTES', 3500 * 1024);

function xg_bundle_valid($bundle) {
    if (!is_string($bundle)) return false;
    $len = function_exists('mb_strlen') ? mb_strlen($bundle, 'UTF-8') : strlen($bundle);
    if ($len < 1 || $len > XG_BUNDLE_MAX_CHARS) return false;
    $d = json_decode($bundle);
    if (!($d instanceof stdClass)) return false;
    $kind = $d->kind ?? null;
    if ($kind !== 'x-group-identity-encrypted' && $kind !== 'x-group-recovery-encrypted') return false;
    $v = $d->v ?? null;
    if (is_int($v)) return $v >= 1;
    return is_string($v) && preg_match('/^[0-9]+$/', $v) === 1 && (int)$v >= 1;
}

/* The optional "bundle" field of register/login (and the
   required field of /auth/bundle): absent or null means
   "none supplied"; anything supplied must validate, else
   400 bad_bundle. The bundle value itself is never logged
   or echoed in an error. */
function xg_optional_bundle($body) {
    if (!array_key_exists('bundle', $body) || $body['bundle'] === null) return null;
    if (!xg_bundle_valid($body['bundle'])) xg_error(400, 'bad_bundle', 'bundle must be an encrypted identity bundle');
    return $body['bundle'];
}

/* Create account_bundles if needed (opportunistic, like
   xg_meta). Returns false only when the table is genuinely
   unavailable: a failed CREATE on an EXISTING table (no
   CREATE privilege) still counts as ready. */
function xg_account_bundles_ensure($pdo) {
    static $ready = null;
    if ($ready !== null) return $ready;
    try {
        $pdo->exec("CREATE TABLE IF NOT EXISTS account_bundles (account_id INT UNSIGNED NOT NULL, bundle MEDIUMTEXT NOT NULL, has_recovery_wrap TINYINT(1) NULL, updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP, PRIMARY KEY (account_id), CONSTRAINT fk_account_bundles_account FOREIGN KEY (account_id) REFERENCES accounts (id) ON DELETE CASCADE) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $ready = true;
    } catch (Throwable $e) {
        /* FK creation can fail on schema drift (accounts.id type
           or engine differs on an older install). The bundle
           table is still perfectly usable without the FK —
           account deletion removes bundles explicitly — so retry
           without it before giving up. */
        try {
            $pdo->exec("CREATE TABLE IF NOT EXISTS account_bundles (account_id INT UNSIGNED NOT NULL, bundle MEDIUMTEXT NOT NULL, has_recovery_wrap TINYINT(1) NULL, updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP, PRIMARY KEY (account_id)) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
            $ready = true;
        } catch (Throwable $e2) {
            xg_schema_cache_forget('account_bundles');
            $ready = xg_table_exists('account_bundles');
        }
    }
    if ($ready) xg_schema_cache_forget('account_bundles');
    if ($ready && !xg_table_has_column('account_bundles', 'has_recovery_wrap')) {
        /* Existing installs: add the wrap flag column in place.
           NULL = unknown (bundle predates the flag); every bundle
           write from now on sets it, so it self-heals on the next
           backup. A failed ALTER (no privilege) is not fatal:
           writes feature-detect the column (xg_bundle_write). */
        try {
            $pdo->exec('ALTER TABLE account_bundles ADD COLUMN has_recovery_wrap TINYINT(1) NULL');
            xg_schema_cache_forget('account_bundles', 'has_recovery_wrap');
        } catch (Throwable $e) { /* flag stays unavailable */ }
    }
    return $ready;
}

/* Does this bundle envelope carry a recovery-code wrap? The
   server reads ONLY the envelope shape (kind/v/wraps keys) —
   never the ciphertext, which it cannot decrypt anyway. */
function xg_bundle_has_recovery_wrap($bundle) {
    if (!is_string($bundle) || $bundle === '') return false;
    $d = json_decode($bundle);
    return $d instanceof stdClass && isset($d->wraps) && $d->wraps instanceof stdClass
        && isset($d->wraps->recovery) && $d->wraps->recovery instanceof stdClass;
}

/* Write/replace a bundle, recording the recovery-wrap flag when
   the column exists. $ignore=true is login's first-backup-only
   INSERT IGNORE (never overwrites). */
function xg_bundle_write($pdo, $accountId, $bundle, $ignore) {
    /* Returns true when stored, false on any failure — never
       throws. Callers decide: register/login degrade (account
       still works, flags say no backup), while recovery-code /
       change-password / forgot roll back so the stored hash and
       the stored wrap can never disagree. A stale probe cache
       (flag column believed present/absent wrongly) retries in
       the other shape before giving up. */
    $wrap = xg_bundle_has_recovery_wrap($bundle) ? 1 : 0;
    $shapes = xg_table_has_column('account_bundles', 'has_recovery_wrap') ? array(true, false) : array(false, true);
    foreach ($shapes as $withFlag) {
        try {
            if ($withFlag) {
                $sql = $ignore
                    ? 'INSERT IGNORE INTO account_bundles (account_id, bundle, has_recovery_wrap) VALUES (?, ?, ?)'
                    : 'INSERT INTO account_bundles (account_id, bundle, has_recovery_wrap) VALUES (?, ?, ?) ON DUPLICATE KEY UPDATE bundle = VALUES(bundle), has_recovery_wrap = VALUES(has_recovery_wrap), updated_at = CURRENT_TIMESTAMP';
                $st = $pdo->prepare($sql);
                $st->execute(array($accountId, $bundle, $wrap));
            } else {
                $sql = $ignore
                    ? 'INSERT IGNORE INTO account_bundles (account_id, bundle) VALUES (?, ?)'
                    : 'INSERT INTO account_bundles (account_id, bundle) VALUES (?, ?) ON DUPLICATE KEY UPDATE bundle = VALUES(bundle), updated_at = CURRENT_TIMESTAMP';
                $st = $pdo->prepare($sql);
                $st->execute(array($accountId, $bundle));
            }
            return true;
        } catch (Throwable $e) {
            xg_schema_cache_forget('account_bundles', 'has_recovery_wrap');
            /* try the other shape */
        }
    }
    return false;
}

/* The stored wrap flag (true/false), or null when unknown
   (no bundle, pre-flag bundle, or no flag column). */
function xg_bundle_wrap_flag($pdo, $accountId) {
    if (!xg_table_has_column('account_bundles', 'has_recovery_wrap')) return null;
    try {
        $st = $pdo->prepare('SELECT has_recovery_wrap FROM account_bundles WHERE account_id = ? LIMIT 1');
        $st->execute(array($accountId));
        $row = $st->fetch();
        if (!$row || $row['has_recovery_wrap'] === null) return null;
        return (int)$row['has_recovery_wrap'] === 1;
    } catch (Throwable $e) { return null; }
}

/* ---- Recovery codes (18 Dec 2026) ----
   The client generates a 120-bit code (24 Crockford-base32
   chars, grouped XXXX-...), shows it once, and sends it here
   only to be hashed: accounts.recovery_code_hash is a
   password_hash() of the NORMALISED code (uppercase, separators
   stripped), never the code itself, and the code is never
   logged. The column is added opportunistically, like
   account_bundles, so deploying api.php alone is enough.
   Forgot-password attempts are locked out with exponential
   backoff per username and per username+IP (attempt rows store
   only SHA-256 hashes of those keys, never raw IPs/usernames),
   on top of the fixed-window rate limits. Every failure answers
   the same generic error, and a dummy bcrypt verify runs when
   the account/code does not exist, so neither the response nor
   its timing reveals whether a username is registered. */
function xg_recovery_ensure($pdo) {
    static $ready = null;
    if ($ready !== null) return $ready;
    $ready = xg_table_has_column('accounts', 'recovery_code_hash');
    if (!$ready) {
        try {
            $pdo->exec('ALTER TABLE accounts ADD COLUMN recovery_code_hash VARCHAR(255) NULL');
            xg_schema_cache_forget('accounts', 'recovery_code_hash');
            $ready = true;
        } catch (Throwable $e) {
            xg_schema_cache_forget('accounts', 'recovery_code_hash');
            $ready = xg_table_has_column('accounts', 'recovery_code_hash');
        }
    }
    return $ready;
}
function xg_recovery_normalize($code) {
    if (!is_string($code)) return null;
    $norm = strtoupper(preg_replace('/[^A-Za-z0-9]/', '', $code));
    return preg_match('/^[0-9A-HJKMNP-TV-Z]{24}$/', $norm) === 1 ? $norm : null;
}
/* The optional recoveryCode field: absent/null = none supplied;
   supplied but malformed = 400 (register/set only — the forgot
   routes answer generically instead, see below). */
function xg_optional_recovery_code($body) {
    if (!array_key_exists('recoveryCode', $body) || $body['recoveryCode'] === null) return null;
    $norm = xg_recovery_normalize($body['recoveryCode']);
    if ($norm === null) xg_error(400, 'bad_recovery_code', 'recovery code is malformed');
    return $norm;
}
function xg_account_has_recovery_code($pdo, $accountId) {
    if (!xg_recovery_ensure($pdo)) return false;
    try {
        $st = $pdo->prepare('SELECT recovery_code_hash FROM accounts WHERE id = ? LIMIT 1');
        $st->execute(array($accountId));
        $row = $st->fetch();
        return $row && is_string($row['recovery_code_hash']) && $row['recovery_code_hash'] !== '';
    } catch (Throwable $e) { return false; }
}
function xg_recovery_attempts_ensure($pdo) {
    static $ready = null;
    if ($ready !== null) return $ready;
    try {
        $pdo->exec("CREATE TABLE IF NOT EXISTS account_recovery_attempts (k CHAR(64) NOT NULL, fails INT UNSIGNED NOT NULL DEFAULT 0, locked_until INT UNSIGNED NOT NULL DEFAULT 0, updated_at INT UNSIGNED NOT NULL DEFAULT 0, PRIMARY KEY (k)) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci");
        $ready = true;
    } catch (Throwable $e) {
        $ready = xg_table_exists('account_recovery_attempts');
    }
    return $ready;
}
function xg_recovery_attempt_keys($username) {
    $u = strtolower((string)$username);
    return array(
        hash('sha256', 'forgot:user:' . $u),
        hash('sha256', 'forgot:userip:' . $u . ':' . xg_client_ip()),
    );
}
/* True when either attempt row is inside its lockout window. */
function xg_recovery_locked($pdo, $username) {
    if (!xg_recovery_attempts_ensure($pdo)) return false;
    try {
        $keys = xg_recovery_attempt_keys($username);
        $st = $pdo->prepare('SELECT locked_until FROM account_recovery_attempts WHERE k IN (?, ?)');
        $st->execute($keys);
        foreach ($st->fetchAll() as $row) {
            if ((int)$row['locked_until'] > time()) return true;
        }
    } catch (Throwable $e) { /* lockout storage down: rate limits still apply */ }
    return false;
}
function xg_recovery_record_fail($pdo, $username) {
    if (!xg_recovery_attempts_ensure($pdo)) return;
    try {
        foreach (xg_recovery_attempt_keys($username) as $k) {
            $st = $pdo->prepare('SELECT fails FROM account_recovery_attempts WHERE k = ? LIMIT 1');
            $st->execute(array($k));
            $row = $st->fetch();
            $fails = ($row ? (int)$row['fails'] : 0) + 1;
            /* Exponential backoff: free for the first 4 misses
               (typos), then 1, 2, 4 ... minutes, capped at 1 h. */
            $lock = 0;
            if ($fails >= 5) $lock = time() + min(3600, 60 * (1 << min(6, $fails - 5)));
            $st = $pdo->prepare('INSERT INTO account_recovery_attempts (k, fails, locked_until, updated_at) VALUES (?, ?, ?, ?) ON DUPLICATE KEY UPDATE fails = VALUES(fails), locked_until = VALUES(locked_until), updated_at = VALUES(updated_at)');
            $st->execute(array($k, $fails, $lock, time()));
        }
    } catch (Throwable $e) { /* best-effort */ }
}
function xg_recovery_record_success($pdo, $username) {
    if (!xg_recovery_attempts_ensure($pdo)) return;
    try {
        $keys = xg_recovery_attempt_keys($username);
        $st = $pdo->prepare('DELETE FROM account_recovery_attempts WHERE k IN (?, ?)');
        $st->execute($keys);
    } catch (Throwable $e) { /* best-effort */ }
}
/* Verify username + recovery code. Returns the account row
   (id, username) or null; the caller answers generically and
   records the failure. A dummy verify keeps timing flat. */
function xg_verify_recovery($pdo, $username, $codeNorm) {
    $acct = null;
    if (is_string($username) && $codeNorm !== null && xg_recovery_ensure($pdo)) {
        /* Never throw: a drifted accounts table answers the same
           generic mismatch as a wrong code, not a 500. */
        try {
            $st = $pdo->prepare('SELECT id, username, recovery_code_hash FROM accounts WHERE username = ? LIMIT 1');
            $st->execute(array($username));
            $row = $st->fetch();
            if ($row) $acct = $row;
        } catch (Throwable $e) { $acct = null; }
    }
    $hashToCheck = ($acct && is_string($acct['recovery_code_hash']) && $acct['recovery_code_hash'] !== '')
        ? $acct['recovery_code_hash']
        : '$2y$10$usesomesillystringfore7hnbRJHxXVLeakoG8K30oukPsA.ztMG';
    $ok = $codeNorm !== null && password_verify($codeNorm, $hashToCheck);
    if (!$acct || !$ok) return null;
    return array('id' => (int)$acct['id'], 'username' => $acct['username']);
}

/* The stored bundle + when it was stored, or null. */
function xg_bundle_fetch($pdo, $accountId) {
    /* Never throw: missing table/column reads as "no bundle". */
    try {
        $st = $pdo->prepare('SELECT bundle, UNIX_TIMESTAMP(updated_at) AS updated_sec FROM account_bundles WHERE account_id = ? LIMIT 1');
        $st->execute(array($accountId));
        $row = $st->fetch();
        if (!$row) return null;
        return array('bundle' => $row['bundle'], 'bundleUpdatedAt' => (int)$row['updated_sec'] * 1000);
    } catch (Throwable $e) {
        return null;
    }
}

/* Just the stored-at time (epoch ms), or null — /auth/me and
   the bundle replace never need to load the bundle itself. */
function xg_bundle_updated_ms($pdo, $accountId) {
    try {
        $st = $pdo->prepare('SELECT UNIX_TIMESTAMP(updated_at) AS updated_sec FROM account_bundles WHERE account_id = ? LIMIT 1');
        $st->execute(array($accountId));
        $row = $st->fetch();
        return $row ? (int)$row['updated_sec'] * 1000 : null;
    } catch (Throwable $e) {
        return null;
    }
}

/* The raw Bearer token (header only), or null. Logout needs
   the token itself, not the account: deleting by hash also
   clears an expired row, and a missing/garbage token is a
   no-op success (idempotent). */
function xg_bearer_token() {
    $auth = $_SERVER['HTTP_AUTHORIZATION'] ?? '';
    if (!is_string($auth) || stripos($auth, 'Bearer ') !== 0) return null;
    $token = trim(substr($auth, 7));
    return preg_match('/^[0-9a-f]{64}$/', $token) === 1 ? $token : null;
}

/* ------------------------------------------------------------------ */
/* POST /api/auth/register — create an OPTIONAL account.
   Body: {"username": "...", "password": "...",
          "bundle": "<encrypted identity bundle>?",
          "pubkey": "...?", "deviceId": "...?"}
   Usernames are unique, 3–32 chars. NEW passwords are
   8–72 chars (existing accounts keep logging in with their
   old shorter password — the minimum is register-only).
   The password is stored ONLY as a password_hash() (bcrypt)
   hash, never plaintext. A supplied bundle is stored with
   the account in one transaction, so a failed bundle write
   never leaves a bundle-less account behind. Returns a
   token (plaintext, once) plus hasBundle/bundleUpdatedAt.
   Transport never requires a token.                        */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'auth' && $seg(1) === 'register') {
    /* Own namespace, not shared with login: a burst of sign-in
       attempts (or repeated create taps) must not lock the other
       flow out for the rest of the minute. */
    if (!xg_rate_limit('authreg:ip:' . xg_client_ip(), 10, 60)) xg_error(429, 'rate_limited', 'too many attempts from this address');
    $body = xg_input(XG_AUTH_BODY_MAX_BYTES);
    $username = $body['username'] ?? null;
    $password = $body['password'] ?? null;
    if (!is_string($username) || !preg_match('/^[A-Za-z0-9._-]{3,32}$/', $username)) xg_error(400, 'bad_username', 'username must be 3–32 letters, digits, . _ or -');
    /* bcrypt silently ignores bytes past 72, so longer passwords would collide with their own prefix. */
    if (!is_string($password) || strlen($password) < 8 || strlen($password) > 72 || strpos($password, "\0") !== false) xg_error(400, 'bad_password', 'password must be 8-72 characters');
    $bundle = xg_optional_bundle($body);
    $recoveryCode = xg_optional_recovery_code($body);
    $pdo = xg_db();
    /* Optional storage must never 500 a valid registration: if
       the bundle table / recovery column cannot be created on
       this install, the account is still created and the
       response flags (hasBundle/hasRecoveryCode) say plainly
       what was NOT stored, so the client prompts/retries
       instead of believing a backup exists. */
    $bundleReady = $bundle !== null && xg_account_bundles_ensure($pdo);
    $recoveryReady = $recoveryCode !== null && xg_recovery_ensure($pdo);
    try {
        $st = $pdo->prepare('SELECT id FROM accounts WHERE username = ? LIMIT 1');
        $st->execute(array($username));
        if ($st->fetch()) xg_error(409, 'username_taken', 'that username is already taken');
    } catch (PDOException $e) {
        xg_error(503, 'register_unavailable', 'could not create the account right now');
    }
    $hash = password_hash($password, PASSWORD_BCRYPT);
    if ($hash === false) xg_error(503, 'hash_failed', 'could not hash the password');
    $recoveryHash = null;
    if ($recoveryReady) {
        $recoveryHash = password_hash($recoveryCode, PASSWORD_BCRYPT);
        if ($recoveryHash === false) $recoveryHash = null;
    }
    $accountId = 0;
    $bundleStored = false;
    $recoveryStored = false;
    $pdo->beginTransaction();
    try {
        if ($recoveryHash !== null) {
            try {
                $st = $pdo->prepare('INSERT INTO accounts (username, password_hash, recovery_code_hash) VALUES (?, ?, ?)');
                $st->execute(array($username, $hash, $recoveryHash));
                $recoveryStored = true;
            } catch (PDOException $e) {
                if ((string)$e->getCode() === '23000' && isset($e->errorInfo[1]) && (int)$e->errorInfo[1] === 1062) throw $e;
                /* Recovery column drifted away between probe and
                   insert: create the account without it (flagged
                   in the response), never a 500. */
                xg_schema_cache_forget('accounts', 'recovery_code_hash');
                $st = $pdo->prepare('INSERT INTO accounts (username, password_hash) VALUES (?, ?)');
                $st->execute(array($username, $hash));
            }
        } else {
            $st = $pdo->prepare('INSERT INTO accounts (username, password_hash) VALUES (?, ?)');
            $st->execute(array($username, $hash));
        }
        $accountId = (int)$pdo->lastInsertId();
        if ($bundleReady) $bundleStored = xg_bundle_write($pdo, $accountId, $bundle, false);
        $pdo->commit();
    } catch (PDOException $e) {
        if ($pdo->inTransaction()) $pdo->rollBack();
        /* Concurrent register of the same name: 409, not a 500.
           Only a duplicate-key (1062) means taken — other 23000s
           (FK/NOT NULL drift) are a clean 503. */
        if ((string)$e->getCode() === '23000' && isset($e->errorInfo[1]) && (int)$e->errorInfo[1] === 1062) xg_error(409, 'username_taken', 'that username is already taken');
        xg_error(503, 'register_unavailable', 'could not create the account right now');
    } catch (Throwable $e) {
        if ($pdo->inTransaction()) $pdo->rollBack();
        xg_error(503, 'register_unavailable', 'could not create the account right now');
    }
    $deviceId = (isset($body['deviceId']) && is_string($body['deviceId'])) ? substr($body['deviceId'], 0, 128) : null;
    $pubkey = (isset($body['pubkey']) && xg_valid_pubkey($body['pubkey'])) ? $body['pubkey'] : null;
    $token = xg_mint_token($accountId, $deviceId, $pubkey);
    if ($token === null) xg_error(503, 'token_failed', 'account created, but could not create a session — sign in');
    xg_json(array(
        'ok' => true, 'username' => $username, 'token' => $token,
        'hasBundle' => $bundleStored,
        'bundleUpdatedAt' => $bundleStored ? xg_bundle_updated_ms($pdo, $accountId) : null,
        'hasRecoveryCode' => $recoveryStored,
        'hasRecoveryWrap' => $bundleStored ? xg_bundle_has_recovery_wrap($bundle) : null,
    ), 201);
}

/* ------------------------------------------------------------------ */
/* POST /api/auth/login — same shape as register. A wrong
   password is a 401; nothing about the account leaks in the
   error. The response carries the stored bundle +
   bundleUpdatedAt (both null when none is stored) so a new
   device can restore the identity. A bundle supplied WITH
   the login is stored only when the account has none yet
   (first backup, INSERT IGNORE so a race's first writer
   wins) — login NEVER overwrites an existing bundle;
   replacing one is POST /api/auth/bundle's job.            */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'auth' && $seg(1) === 'login') {
    if (!xg_rate_limit('authlogin:ip:' . xg_client_ip(), 10, 60)) xg_error(429, 'rate_limited', 'too many attempts from this address');
    $body = xg_input(XG_AUTH_BODY_MAX_BYTES);
    $username = $body['username'] ?? null;
    $password = $body['password'] ?? null;
    if (!is_string($username) || !is_string($password) || strlen($password) > 128) xg_error(400, 'bad_credentials', 'username and password are required');
    /* Per-account budget as well as per-IP, so a distributed
       guessing run against one account is still bounded. */
    if (!xg_rate_limit('auth:user:' . hash('sha256', strtolower($username)), 30, 600)) xg_error(429, 'rate_limited', 'too many attempts for this account');
    $pdo = xg_db();
    $acct = null;
    try {
        $st = $pdo->prepare('SELECT id, username, password_hash FROM accounts WHERE username = ? LIMIT 1');
        $st->execute(array($username));
        $row = $st->fetch();
        if ($row) $acct = $row;
    } catch (Throwable $e) {
        xg_error(503, 'login_unavailable', 'could not sign in right now');
    }
    /* Always run a bcrypt verify — against a dummy hash when
       the account does not exist (or its stored hash drifted to
       a non-string) — so response timing does not reveal
       whether the username is registered. */
    $hashToCheck = ($acct && is_string($acct['password_hash']) && $acct['password_hash'] !== '')
        ? $acct['password_hash']
        : '$2y$10$usesomesillystringfore7hnbRJHxXVLeakoG8K30oukPsA.ztMG';
    $passwordOk = false;
    try { $passwordOk = password_verify($password, $hashToCheck); } catch (Throwable $e) { $passwordOk = false; }
    if (!$acct || !$passwordOk) {
        xg_error(401, 'bad_credentials', 'wrong username or password');
    }
    /* Bundle validation AFTER the password check: a bad
       bundle is a 400 and mints no session. */
    $bundle = xg_optional_bundle($body);
    $accountId = (int)$acct['id'];
    /* Optional bundle storage never blocks a correct-password
       login: unavailable storage degrades to bundle:null +
       hasBundle:false (the client retries the backup later;
       INSERT IGNORE first-backup semantics mean a transient
       miss can never overwrite the real backup). */
    $stored = null;
    if (xg_account_bundles_ensure($pdo)) {
        $stored = xg_bundle_fetch($pdo, $accountId);
        if ($stored === null && $bundle !== null && xg_bundle_write($pdo, $accountId, $bundle, true)) {
            $stored = xg_bundle_fetch($pdo, $accountId);
        }
    }
    $deviceId = (isset($body['deviceId']) && is_string($body['deviceId'])) ? substr($body['deviceId'], 0, 128) : null;
    $pubkey = (isset($body['pubkey']) && xg_valid_pubkey($body['pubkey'])) ? $body['pubkey'] : null;
    $token = xg_mint_token($accountId, $deviceId, $pubkey);
    if ($token === null) xg_error(503, 'token_failed', 'could not create a session');
    xg_json(array(
        'ok' => true, 'username' => $acct['username'], 'token' => $token,
        'hasBundle' => $stored !== null,
        'bundle' => $stored !== null ? $stored['bundle'] : null,
        'bundleUpdatedAt' => $stored !== null ? $stored['bundleUpdatedAt'] : null,
        'hasRecoveryCode' => xg_account_has_recovery_code($pdo, $accountId),
        'hasRecoveryWrap' => $stored !== null ? xg_bundle_has_recovery_wrap($stored['bundle']) : null,
    ));
}

/* ------------------------------------------------------------------ */
/* GET /api/auth/me — who is this token? (Authorization header
   only; tokens are never accepted in a URL). Also reports
   whether a recovery bundle is stored and when, without
   returning the bundle itself.                             */
/* ------------------------------------------------------------------ */
if ($method === 'GET' && $seg(0) === 'auth' && $seg(1) === 'me') {
    if (!xg_rate_limit('authme:ip:' . xg_client_ip(), 120, 60)) xg_error(429, 'rate_limited', 'too many requests from this address');
    $acct = xg_token_account(null);
    if (!$acct) xg_error(401, 'auth_required', 'invalid or expired token');
    $pdo = xg_db();
    $updatedMs = xg_account_bundles_ensure($pdo) ? xg_bundle_updated_ms($pdo, (int)$acct['id']) : null;
    xg_json(array(
        'ok' => true, 'username' => $acct['username'],
        'hasBundle' => $updatedMs !== null, 'bundleUpdatedAt' => $updatedMs,
        'hasRecoveryCode' => xg_account_has_recovery_code($pdo, (int)$acct['id']),
        'hasRecoveryWrap' => $updatedMs !== null ? xg_bundle_wrap_flag($pdo, (int)$acct['id']) : null,
    ));
}

/* ------------------------------------------------------------------ */
/* POST /api/auth/bundle — replace the account's recovery
   bundle. Body: {"bundle": "<encrypted identity bundle>"}
   with Authorization: Bearer <token> (header only, never a
   body token). Returns {ok, bundleUpdatedAt}. Auth and the
   per-IP+account rate limit run BEFORE the (potentially
   1.5M-char) body is read.                                 */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'auth' && $seg(1) === 'bundle') {
    if (!xg_rate_limit('bundle:ip:' . xg_client_ip(), 30, 60)) xg_error(429, 'rate_limited', 'too many requests from this address');
    $acct = xg_token_account(null);
    if (!$acct) xg_error(401, 'auth_required', 'a signed-in server account is required');
    if (!xg_rate_limit('bundle:ipacct:' . xg_client_ip() . ':' . (int)$acct['id'], 10, 60)) xg_error(429, 'rate_limited', 'too many bundle updates from this address');
    $body = xg_input(XG_AUTH_BODY_MAX_BYTES);
    $bundle = xg_optional_bundle($body);
    if ($bundle === null) xg_error(400, 'bad_bundle', 'bundle must be an encrypted identity bundle');
    $pdo = xg_db();
    if (!xg_account_bundles_ensure($pdo)) xg_error(503, 'bundle_unavailable', 'recovery bundle storage is unavailable');
    if (!xg_bundle_write($pdo, (int)$acct['id'], $bundle, false)) xg_error(503, 'bundle_unavailable', 'recovery bundle storage is unavailable');
    xg_json(array('ok' => true, 'bundleUpdatedAt' => xg_bundle_updated_ms($pdo, (int)$acct['id']),
        'hasRecoveryWrap' => xg_bundle_has_recovery_wrap($bundle)));
}

/* ------------------------------------------------------------------ */
/* POST /api/auth/logout — delete THIS session token
   (Authorization: Bearer <token>). Idempotent: a missing,
   malformed, expired or already-deleted token is still
   {ok:true} — the desired end state already holds, and the
   response must not become a token-validity oracle. Other
   sessions of the account are untouched.                   */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'auth' && $seg(1) === 'logout') {
    if (!xg_rate_limit('logout:ip:' . xg_client_ip(), 30, 60)) xg_error(429, 'rate_limited', 'too many requests from this address');
    $token = xg_bearer_token();
    if ($token !== null) {
        /* Idempotent even under schema drift / DB hiccup: the
           desired end state (no session) is reported either way. */
        try {
            $pdo = xg_db_try();
            if ($pdo !== null) {
                $st = $pdo->prepare('DELETE FROM account_tokens WHERE token_hash = ?');
                $st->execute(array(hash('sha256', $token)));
            }
        } catch (Throwable $e) { /* already signed out, effectively */ }
    }
    xg_json(array('ok' => true));
}

/* ------------------------------------------------------------------ */
/* POST /api/auth/recovery-code — set or regenerate the recovery
   code (Authorization: Bearer <token>). Body:
   {"recoveryCode": "...", "bundle": "<re-wrapped bundle>?"}
   The new code's hash replaces the old one, so the old code
   stops working immediately. The client re-wraps the bundle
   key under the new code and sends the updated bundle in the
   same call; both writes land in one transaction so the stored
   hash and the stored wrap can never disagree.              */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'auth' && $seg(1) === 'recovery-code') {
    if (!xg_rate_limit('recoverycode:ip:' . xg_client_ip(), 10, 60)) xg_error(429, 'rate_limited', 'too many requests from this address');
    $acct = xg_token_account(null);
    if (!$acct) xg_error(401, 'auth_required', 'a signed-in server account is required');
    $body = xg_input(XG_AUTH_BODY_MAX_BYTES);
    $recoveryCode = xg_optional_recovery_code($body);
    if ($recoveryCode === null) xg_error(400, 'bad_recovery_code', 'recovery code is malformed');
    $bundle = xg_optional_bundle($body);
    $pdo = xg_db();
    if (!xg_recovery_ensure($pdo)) xg_error(503, 'recovery_unavailable', 'recovery code storage is unavailable');
    if ($bundle !== null && !xg_account_bundles_ensure($pdo)) xg_error(503, 'bundle_unavailable', 'recovery bundle storage is unavailable');
    $recoveryHash = password_hash($recoveryCode, PASSWORD_BCRYPT);
    if ($recoveryHash === false) xg_error(503, 'hash_failed', 'could not hash the recovery code');
    try {
        $pdo->beginTransaction();
        $st = $pdo->prepare('UPDATE accounts SET recovery_code_hash = ? WHERE id = ?');
        $st->execute(array($recoveryHash, (int)$acct['id']));
        /* Hash and wrap land together or not at all. */
        if ($bundle !== null && !xg_bundle_write($pdo, (int)$acct['id'], $bundle, false)) {
            throw new Exception('bundle_write_failed');
        }
        $pdo->commit();
    } catch (Throwable $e) {
        try { if ($pdo->inTransaction()) $pdo->rollBack(); } catch (Throwable $e2) { /* already rolled back */ }
        xg_error(503, 'recovery_unavailable', 'could not save the recovery code right now');
    }
    xg_json(array('ok' => true, 'hasRecoveryCode' => true,
        'hasRecoveryWrap' => $bundle !== null ? xg_bundle_has_recovery_wrap($bundle) : xg_bundle_wrap_flag($pdo, (int)$acct['id']),
        'bundleUpdatedAt' => $bundle !== null ? xg_bundle_updated_ms($pdo, (int)$acct['id']) : null));
}

/* ------------------------------------------------------------------ */
/* POST /api/auth/change-password — signed-in password change
   (Authorization: Bearer <token>). Body:
   {"currentPassword": "...", "newPassword": "...",
    "bundle": "<re-wrapped bundle>?"}
   The current password is verified, the new hash and the
   client-re-wrapped bundle land in one transaction, and every
   OTHER session is revoked (this device stays signed in).   */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'auth' && $seg(1) === 'change-password') {
    if (!xg_rate_limit('changepw:ip:' . xg_client_ip(), 10, 60)) xg_error(429, 'rate_limited', 'too many requests from this address');
    $acct = xg_token_account(null);
    if (!$acct) xg_error(401, 'auth_required', 'a signed-in server account is required');
    if (!xg_rate_limit('changepw:acct:' . (int)$acct['id'], 10, 600)) xg_error(429, 'rate_limited', 'too many attempts for this account');
    $body = xg_input(XG_AUTH_BODY_MAX_BYTES);
    $current = $body['currentPassword'] ?? null;
    $newPassword = $body['newPassword'] ?? null;
    if (!is_string($current) || strlen($current) > 128) xg_error(400, 'bad_credentials', 'current password is required');
    if (!is_string($newPassword) || strlen($newPassword) < 8 || strlen($newPassword) > 72 || strpos($newPassword, "\0") !== false) xg_error(400, 'bad_password', 'password must be 8-72 characters');
    $bundle = xg_optional_bundle($body);
    $pdo = xg_db();
    if ($bundle !== null && !xg_account_bundles_ensure($pdo)) xg_error(503, 'bundle_unavailable', 'recovery bundle storage is unavailable');
    $row = null;
    try {
        $st = $pdo->prepare('SELECT password_hash FROM accounts WHERE id = ? LIMIT 1');
        $st->execute(array((int)$acct['id']));
        $row = $st->fetch() ?: null;
    } catch (Throwable $e) {
        xg_error(503, 'login_unavailable', 'could not change the password right now');
    }
    $currentOk = false;
    if ($row && is_string($row['password_hash']) && $row['password_hash'] !== '') {
        try { $currentOk = password_verify($current, $row['password_hash']); } catch (Throwable $e) { $currentOk = false; }
    }
    if (!$currentOk) {
        xg_error(401, 'bad_credentials', 'wrong username or password');
    }
    $hash = password_hash($newPassword, PASSWORD_BCRYPT);
    if ($hash === false) xg_error(503, 'hash_failed', 'could not hash the password');
    $keepHash = hash('sha256', (string)xg_bearer_token());
    try {
        $pdo->beginTransaction();
        $st = $pdo->prepare('UPDATE accounts SET password_hash = ? WHERE id = ?');
        $st->execute(array($hash, (int)$acct['id']));
        if ($bundle !== null && !xg_bundle_write($pdo, (int)$acct['id'], $bundle, false)) {
            throw new Exception('bundle_write_failed');
        }
        try {
            $st = $pdo->prepare('DELETE FROM account_tokens WHERE account_id = ? AND token_hash <> ?');
            $st->execute(array((int)$acct['id'], $keepHash));
        } catch (Throwable $e) { /* session table drift: password change still stands */ }
        $pdo->commit();
    } catch (Throwable $e) {
        try { if ($pdo->inTransaction()) $pdo->rollBack(); } catch (Throwable $e2) { /* already rolled back */ }
        xg_error(503, 'login_unavailable', 'could not change the password right now');
    }
    xg_json(array('ok' => true,
        'hasRecoveryCode' => xg_account_has_recovery_code($pdo, (int)$acct['id']),
        'hasRecoveryWrap' => $bundle !== null ? xg_bundle_has_recovery_wrap($bundle) : xg_bundle_wrap_flag($pdo, (int)$acct['id']),
        'bundleUpdatedAt' => $bundle !== null ? xg_bundle_updated_ms($pdo, (int)$acct['id']) : null));
}

/* ------------------------------------------------------------------ */
/* POST /api/auth/forgot/bundle — step 1 of forgot-password:
   username + recovery code -> the stored encrypted bundle, so
   the client can decrypt it with the code locally and re-wrap
   it under a new password. The bundle is ciphertext the server
   cannot read; handing it to whoever proves the recovery code
   is the point of the code. Generic error + lockout, exactly
   like step 2.                                               */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'auth' && $seg(1) === 'forgot' && $seg(2) === 'bundle') {
    if (!xg_rate_limit('forgot:ip:' . xg_client_ip(), 10, 600)) xg_error(429, 'rate_limited', 'too many attempts from this address');
    $body = xg_input();
    $username = $body['username'] ?? null;
    $codeNorm = xg_recovery_normalize($body['recoveryCode'] ?? null);
    if (!is_string($username) || $username === '' || strlen($username) > 64) {
        xg_error(401, 'bad_recovery', 'that username and recovery code do not match');
    }
    if (!xg_rate_limit('forgot:userip:' . hash('sha256', strtolower($username)) . ':' . xg_client_ip(), 10, 600)) xg_error(429, 'rate_limited', 'too many attempts, try again later');
    $pdo = xg_db();
    if (xg_recovery_locked($pdo, $username)) xg_error(429, 'rate_limited', 'too many attempts, try again later');
    $acct = xg_verify_recovery($pdo, $username, $codeNorm);
    if (!$acct) {
        xg_recovery_record_fail($pdo, $username);
        xg_error(401, 'bad_recovery', 'that username and recovery code do not match');
    }
    xg_recovery_record_success($pdo, $username);
    $stored = xg_account_bundles_ensure($pdo) ? xg_bundle_fetch($pdo, $acct['id']) : null;
    xg_json(array('ok' => true, 'username' => $acct['username'],
        'bundle' => $stored !== null ? $stored['bundle'] : null,
        'bundleUpdatedAt' => $stored !== null ? $stored['bundleUpdatedAt'] : null,
        'hasRecoveryCode' => true,
        'hasRecoveryWrap' => $stored !== null ? xg_bundle_has_recovery_wrap($stored['bundle']) : null));
}

/* ------------------------------------------------------------------ */
/* POST /api/auth/forgot — step 2: username + recovery code +
   new password (+ the bundle re-wrapped under the new
   password by the client). Verifies the code again, updates
   the password hash, replaces the bundle when supplied, and
   revokes ALL existing sessions before minting a fresh one
   for this device. Generic error + lockout as above.        */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'auth' && $seg(1) === 'forgot' && $seg(2) === null) {
    if (!xg_rate_limit('forgot:ip:' . xg_client_ip(), 10, 600)) xg_error(429, 'rate_limited', 'too many attempts from this address');
    $body = xg_input(XG_AUTH_BODY_MAX_BYTES);
    $username = $body['username'] ?? null;
    $codeNorm = xg_recovery_normalize($body['recoveryCode'] ?? null);
    $newPassword = $body['newPassword'] ?? null;
    if (!is_string($newPassword) || strlen($newPassword) < 8 || strlen($newPassword) > 72 || strpos($newPassword, "\0") !== false) xg_error(400, 'bad_password', 'password must be 8-72 characters');
    if (!is_string($username) || $username === '' || strlen($username) > 64) {
        xg_error(401, 'bad_recovery', 'that username and recovery code do not match');
    }
    if (!xg_rate_limit('forgot:userip:' . hash('sha256', strtolower($username)) . ':' . xg_client_ip(), 10, 600)) xg_error(429, 'rate_limited', 'too many attempts, try again later');
    $bundle = xg_optional_bundle($body);
    $pdo = xg_db();
    /* Bundle table unavailable must not lock the user out of a
       password reset they proved with the recovery code: reset
       password-only (the old bundle stays wrapped under the
       recovery code, so a later forgot can still re-wrap it). */
    $bundleReady = $bundle !== null && xg_account_bundles_ensure($pdo);
    if (xg_recovery_locked($pdo, $username)) xg_error(429, 'rate_limited', 'too many attempts, try again later');
    $acct = xg_verify_recovery($pdo, $username, $codeNorm);
    if (!$acct) {
        xg_recovery_record_fail($pdo, $username);
        xg_error(401, 'bad_recovery', 'that username and recovery code do not match');
    }
    $hash = password_hash($newPassword, PASSWORD_BCRYPT);
    if ($hash === false) xg_error(503, 'hash_failed', 'could not hash the password');
    try {
        $pdo->beginTransaction();
        $st = $pdo->prepare('UPDATE accounts SET password_hash = ? WHERE id = ?');
        $st->execute(array($hash, $acct['id']));
        if ($bundleReady && !xg_bundle_write($pdo, $acct['id'], $bundle, false)) {
            throw new Exception('bundle_write_failed');
        }
        try {
            $st = $pdo->prepare('DELETE FROM account_tokens WHERE account_id = ?');
            $st->execute(array($acct['id']));
        } catch (Throwable $e) { /* session table drift */ }
        $pdo->commit();
    } catch (Throwable $e) {
        try { if ($pdo->inTransaction()) $pdo->rollBack(); } catch (Throwable $e2) { /* already rolled back */ }
        xg_error(503, 'recovery_unavailable', 'could not reset the password right now');
    }
    xg_recovery_record_success($pdo, $username);
    $stored = xg_account_bundles_ensure($pdo) ? xg_bundle_fetch($pdo, $acct['id']) : null;
    $deviceId = (isset($body['deviceId']) && is_string($body['deviceId'])) ? substr($body['deviceId'], 0, 128) : null;
    $pubkey = (isset($body['pubkey']) && xg_valid_pubkey($body['pubkey'])) ? $body['pubkey'] : null;
    $token = xg_mint_token($acct['id'], $deviceId, $pubkey);
    if ($token === null) xg_error(503, 'token_failed', 'password reset, but could not create a session — sign in');
    xg_json(array('ok' => true, 'username' => $acct['username'], 'token' => $token,
        'bundle' => $stored !== null ? $stored['bundle'] : null,
        'bundleUpdatedAt' => $stored !== null ? $stored['bundleUpdatedAt'] : null,
        'hasRecoveryCode' => true,
        'hasRecoveryWrap' => $stored !== null ? xg_bundle_has_recovery_wrap($stored['bundle']) : null));
}

/* ------------------------------------------------------------------ */
/* DELETE /api/auth/account — delete the account itself
   (Authorization: Bearer <token>). Removes the account row
   (freeing the login username), its recovery bundle, every
   session token and its room-admin rows; push subscriptions
   are unlinked from the account (the device keeps its push
   registration, which is not account data). When this session
   is bound to a device pubkey that owns an @username, that
   name is released into the usual 7-day hold (never freed
   instantly for impersonation) AND its directory row is
   deleted, so the identity stops being searchable — account
   deletion is the ONLY way out of mandatory discoverability
   (DELETE /directory alone is rejected, see below). Chats/
   identity on the user's devices are untouched — this
   deletes only the optional server account, its encrypted
   backup and the bound pubkey's public directory row.       */
/* ------------------------------------------------------------------ */
if ($method === 'DELETE' && $seg(0) === 'auth' && $seg(1) === 'account') {
    if (!xg_rate_limit('deleteacct:ip:' . xg_client_ip(), 10, 60)) xg_error(429, 'rate_limited', 'too many requests from this address');
    $acct = xg_token_account(null);
    if (!$acct) xg_error(401, 'auth_required', 'a signed-in server account is required');
    $pdo = xg_db();
    $accountId = (int)$acct['id'];
    $tokenHash = hash('sha256', (string)xg_bearer_token());
    $pubkey = null;
    try {
        $st = $pdo->prepare('SELECT pubkey FROM account_tokens WHERE token_hash = ? LIMIT 1');
        $st->execute(array($tokenHash));
        $row = $st->fetch();
        if ($row && xg_valid_pubkey($row['pubkey'] ?? null)) $pubkey = $row['pubkey'];
    } catch (Throwable $e) { /* pubkey column drift: skip the @username release */ }
    try {
        $pdo->beginTransaction();
        /* Optional tables are best-effort (existence is not
           shape); accounts + tokens are the strict core. */
        try {
            $st = $pdo->prepare('DELETE FROM account_bundles WHERE account_id = ?');
            $st->execute(array($accountId));
        } catch (Throwable $e) { /* bundle table drift */ }
        try {
            $st = $pdo->prepare('DELETE FROM account_tokens WHERE account_id = ?');
            $st->execute(array($accountId));
        } catch (Throwable $e) { /* token table drift: account delete still proceeds */ }
        try {
            $st = $pdo->prepare('DELETE FROM room_admins WHERE account_id = ?');
            $st->execute(array($accountId));
        } catch (Throwable $e) { /* room_admins drift */ }
        try {
            $st = $pdo->prepare('UPDATE push_subscriptions SET account_id = NULL WHERE account_id = ?');
            $st->execute(array($accountId));
        } catch (Throwable $e) { /* account_id column drift */ }
        if ($pubkey !== null && xg_table_exists('usernames')) {
            try {
                $st = $pdo->prepare('UPDATE usernames SET pubkey = NULL, prev_pubkey = ?, held_until = ? WHERE pubkey = ?');
                $st->execute(array($pubkey, time() + XG_USERNAME_HOLD_SECONDS, $pubkey));
            } catch (Throwable $e) { /* usernames shape drift */ }
        }
        if ($pubkey !== null && xg_table_exists('directory')) {
            /* Mandatory discoverability ends only here (or by
               the 180-day stale-row cron for account-free
               identities that never return): deleting the
               account unpublishes the bound identity. */
            try {
                $st = $pdo->prepare('DELETE FROM directory WHERE pubkey = ?');
                $st->execute(array($pubkey));
            } catch (Throwable $e) { /* directory shape drift */ }
        }
        $st = $pdo->prepare('DELETE FROM accounts WHERE id = ?');
        $st->execute(array($accountId));
        $pdo->commit();
    } catch (Throwable $e) {
        try { if ($pdo->inTransaction()) $pdo->rollBack(); } catch (Throwable $e2) { /* already rolled back */ }
        xg_error(503, 'delete_unavailable', 'could not delete the account right now');
    }
    xg_json(array('ok' => true, 'deleted' => true));
}

/* ------------------------------------------------------------------ */
/* POST /api/push/subscribe — register ONE device subscription.
   Body v3: {"v":3, "endpoint": "...", "keys": {"p256dh": "...",
          "auth": "..."}, "rooms": ["gc-...", "dm-...", ...],
          "muted": [...], "quiet": {"enabled":bool,
          "start":"22:00","end":"07:00","offsetMin":330},
          "pub": "<device Nostr pubkey hex>?", "deviceId": "...?",
          "oldEndpoint": "...?", "token": "...?",
          "proof": {...signed event...}?}
   Single server VAPID (GET /api/vapid): the browser holds one
   subscription per registration, made under the server key for
   ALL rooms. `rooms` is the device's authoritative interest
   list: rows for this endpoint outside it are deleted
   (left/muted rooms stop waking the device), each listed room
   is upserted — one row per (endpoint, room). An empty list
   keeps one sentinel row (room='') carrying the pubkey, so a
   first-contact DM can still reach a device in no room yet.
   Muted rooms ride as '!room' marker rows; quiet hours ride as
   columns (H2, feature-detected) so the cron suppresses
   server-side instead of the worker dropping silently.
   C2 signed proof: content binds pub + sha256(endpoint) +
   sha256(interest JSON: sorted rooms/muted + quiet + old
   endpoint hash), tag c=pushsub, fresh within 5 minutes,
   BIP340-verified (fail closed). The pubkey is stored ONLY
   with a valid proof — an unsigned legacy registration keeps
   room-interest push (graceful compat) but can never claim
   someone else's pubkey for first-contact DM matching, and
   its oldEndpoint is ignored (stale rows die on 404/410).
   A present-but-invalid proof is a 403, never a downgrade.
   Legacy body {room: "..."} still works as a single-room
   upsert and never wipes other rooms. Endpoints are
   allowlisted to real push services and the keys
   shape-checked, so this endpoint + cron cannot be used as an
   SSRF POST cannon.                                */
/* ------------------------------------------------------------------ */
function xg_push_subscribe_proof($body, $endpoint, $rooms, $mutedRaw, $quiet, $oldEndpoint, $preview = null) {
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
            if (is_array($t) && ($t[0] ?? '') === 'c' && ($t[1] ?? '') === 'pushsub') $chanOk = true;
        }
    }
    if (!$chanOk) xg_error(403, 'bad_proof', 'proof tags do not bind push subscribe');
    $sortedRooms = array_values(array_unique($rooms)); sort($sortedRooms, SORT_STRING);
    $sortedMuted = array_values(array_unique($mutedRaw)); sort($sortedMuted, SORT_STRING);
    $interestArr = array(
        'rooms' => $sortedRooms, 'muted' => $sortedMuted,
        'quiet' => array('enabled' => $quiet['enabled'], 'start' => $quiet['start'],
            'end' => $quiet['end'], 'offsetMin' => $quiet['offsetMin']),
    );
    /* Preview pref joins the signed interest only when the client
       sent it, so pre-preview clients' proofs still verify. */
    if ($preview !== null) $interestArr['preview'] = $preview;
    $interestArr['old'] = ($oldEndpoint !== null && $oldEndpoint !== '') ? hash('sha256', $oldEndpoint) : '';
    $interest = json_encode($interestArr, JSON_UNESCAPED_SLASHES);
    $content = (isset($proof['content']) && is_string($proof['content']) && strlen($proof['content']) <= 1024)
        ? json_decode($proof['content'], true) : null;
    if (!is_array($content)
        || ($content['type'] ?? null) !== 'push-subscribe'
        || ($content['pub'] ?? null) !== $proof['pubkey']
        || ($content['endpointHash'] ?? null) !== hash('sha256', $endpoint)
        || ($content['interestHash'] ?? null) !== hash('sha256', $interest)) {
        xg_error(403, 'bad_proof', 'proof content does not bind this subscription');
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
if ($method === 'POST' && $seg(0) === 'push' && $seg(1) === 'subscribe') {
    $body = xg_input();
    if (!xg_rate_limit('subscribe:ip:' . xg_client_ip(), 30, 60)) xg_error(429, 'rate_limited', 'too many subscriptions from this address');
    $endpoint = $body['endpoint'] ?? null;
    $keys = $body['keys'] ?? null;
    if (!xg_push_endpoint_allowed($endpoint)) xg_error(400, 'bad_endpoint', 'endpoint is not a recognised push service');
    if (!xg_rate_limit('subscribe:endpoint:' . hash('sha256', $endpoint), 30, 60)) xg_error(429, 'rate_limited', 'too many subscriptions for this endpoint');
    if (!is_array($keys) || !is_string($keys['p256dh'] ?? null) || !is_string($keys['auth'] ?? null)) xg_error(400, 'bad_keys', 'keys.p256dh and keys.auth are required');
    $b64url = function ($v) {
        if (strlen($v) > 256 || preg_match('/^[A-Za-z0-9_-]+={0,2}$/', $v) !== 1) return null;
        $bin = base64_decode(strtr($v, '-_', '+/'), true);
        return ($bin === false) ? null : $bin;
    };
    $p256 = $b64url($keys['p256dh']);
    $auth = $b64url($keys['auth']);
    if ($p256 === null || strlen($p256) !== 65 || ord($p256[0]) !== 0x04) xg_error(400, 'bad_keys', 'keys.p256dh is not a P-256 public key');
    if ($auth === null || strlen($auth) < 16 || strlen($auth) > 64) xg_error(400, 'bad_keys', 'keys.auth is malformed');
    $authoritative = isset($body['rooms']) && is_array($body['rooms']);
    $rooms = array();
    if ($authoritative) {
        foreach ($body['rooms'] as $r) {
            if (xg_valid_room($r) && $r !== 'max-global-chat-v1' && !in_array($r, $rooms, true)) $rooms[] = $r;
            if (count($rooms) >= 100) break;
        }
    } else {
        $room = $body['room'] ?? null;
        if (!xg_valid_room($room) || $room === 'max-global-chat-v1') xg_error(400, 'bad_room', 'room is missing or invalid');
        $rooms = array($room);
    }
    $mutedRaw = array();
    if (isset($body['muted']) && is_array($body['muted'])) {
        foreach ($body['muted'] as $r) {
            if (xg_valid_room($r) && $r !== 'max-global-chat-v1' && !in_array($r, $rooms, true)
                && !in_array($r, $mutedRaw, true)) $mutedRaw[] = $r;
            if (count($mutedRaw) >= 100) break;
        }
    }
    if (($body['enabled'] ?? null) === false && !isset($body['proof'])) { $rooms = array(); $mutedRaw = array(); }
    $quiet = xg_clean_quiet($body['quiet'] ?? null);
    $oldEndpoint = $body['oldEndpoint'] ?? null;
    if (!is_string($oldEndpoint) || $oldEndpoint === $endpoint || !xg_push_endpoint_allowed($oldEndpoint)) $oldEndpoint = null;
    /* C2: proof present -> must verify, pubkey from the signer.
       No proof -> legacy room interest only, no pubkey claim,
       oldEndpoint ignored. */
    $previewPref = isset($body['preview']) ? ($body['preview'] !== false) : null;
    $proofVerified = false;
    $pub = null;
    if (isset($body['proof'])) {
        $pub = xg_push_subscribe_proof($body, $endpoint, $rooms, $mutedRaw, $quiet, $oldEndpoint, $previewPref);
        $proofVerified = true;
    }
    $deviceId = (isset($body['deviceId']) && is_string($body['deviceId']) && preg_match('/^[A-Za-z0-9._-]{1,128}$/', $body['deviceId']) === 1) ? $body['deviceId'] : null;
    $acct = xg_token_account($body);
    $pdo = xg_db();
    $hash = hash('sha256', $endpoint);
    $hasPub = xg_table_has_column('push_subscriptions', 'pubkey');
    $hasQuiet = xg_table_has_column('push_subscriptions', 'quiet_enabled');
    $hasLastUsed = xg_table_has_column('push_subscriptions', 'last_used_at');
    $pdo->beginTransaction();
    try {
    if ($proofVerified && $oldEndpoint !== null) {
        $del = $pdo->prepare('DELETE FROM push_subscriptions WHERE endpoint_hash = ?');
        $del->execute(array(hash('sha256', $oldEndpoint)));
    }
    $mutedRooms = array();
    foreach ($mutedRaw as $r) $mutedRooms[] = '!' . $r;
    /* Recipient preview-off rides as a '!preview-off' marker row
       (like '!room' mutes — no schema change): fanout strips the
       snippet for endpoints carrying it. Turning previews back
       on re-registers without the marker and the authoritative
       delete below removes it. */
    if ($authoritative && $previewPref === false) $mutedRooms[] = '!preview-off';
    /* Strict 5,000 cap (server leg): drop full gc rooms this
       device is not already registered for; report them. */
    $fullRooms = array();
    $keptRooms = array();
    foreach ($rooms as $r) {
        if (xg_room_full_for_new_device($pdo, $r, $hash, 'endpoint_hash')) $fullRooms[] = $r;
        else $keptRooms[] = $r;
    }
    $rooms = $keptRooms;
    $storeRooms = array_merge($rooms ? $rooms : array(''), $mutedRooms);
    if ($authoritative) {
        $ph = implode(',', array_fill(0, count($storeRooms), '?'));
        $del = $pdo->prepare('DELETE FROM push_subscriptions WHERE endpoint_hash = ? AND room NOT IN (' . $ph . ')');
        $del->execute(array_merge(array($hash), $storeRooms));
    }
    $cols = array('endpoint', 'endpoint_hash', 'p256dh', 'auth', 'room', 'device_id', 'account_id');
    if ($hasPub) $cols[] = 'pubkey';
    if ($hasQuiet) { $cols[] = 'quiet_enabled'; $cols[] = 'quiet_start_min'; $cols[] = 'quiet_end_min'; $cols[] = 'tz_offset_min'; }
    $updates = array();
    foreach ($cols as $c) {
        if ($c === 'endpoint_hash' || $c === 'room') continue;
        /* Preserve identity linkage: an unsigned/legacy re-register
           (null pubkey/device/account) must not wipe what a signed
           registration stored. */
        if (in_array($c, array('pubkey', 'device_id', 'account_id'), true)) {
            $updates[] = $c . ' = COALESCE(VALUES(' . $c . '), ' . $c . ')';
        } else {
            $updates[] = $c . ' = VALUES(' . $c . ')';
        }
    }
    if ($hasLastUsed) $updates[] = 'last_used_at = NOW()';
    $sql = 'INSERT INTO push_subscriptions (' . implode(', ', $cols) . ') VALUES ('
        . implode(', ', array_fill(0, count($cols), '?')) . ') ON DUPLICATE KEY UPDATE '
        . implode(', ', $updates);
    $st = $pdo->prepare($sql);
    foreach ($storeRooms as $r) {
        $vals = array($endpoint, $hash, $keys['p256dh'], $keys['auth'], $r, $deviceId, $acct ? (int)$acct['id'] : null);
        if ($hasPub) $vals[] = $pub;
        if ($hasQuiet) {
            $vals[] = $quiet['enabled'] ? 1 : 0;
            $vals[] = xg_quiet_minutes($quiet['start']);
            $vals[] = xg_quiet_minutes($quiet['end']);
            $vals[] = $quiet['offsetMin'];
        }
        $st->execute($vals);
    }
    $pdo->commit();
    } catch (Throwable $e) {
        if ($pdo->inTransaction()) $pdo->rollBack();
        throw $e;
    }
    xg_json(array('ok' => true, 'rooms' => count($rooms), 'fullRooms' => $fullRooms,
        'proofVerified' => $proofVerified, 'pubStored' => ($hasPub && $pub !== null),
        'time' => time(), 'serverTime' => time()));
}


/* ------------------------------------------------------------------ */
/* POST /api/push/register-device — native (FCM) wake-up push.
   Body: {"token": "...", "targetKind": "fid"|"token"?,
   "deviceId": "...?", "platform": "android"|"ios",
   "rooms": [...], "muted": [...],
   "pub": "<device Nostr pubkey hex>?", "proof": {...}?}
   "token" is the wake target identifier; targetKind says
   whether it is a Firebase Installation ID (client
   register()/onRegistered) or a legacy registration token
   (getToken()/onTokenRefresh). The wake is sent with the
   matching HTTP v1 field — an FID sent as message.token
   never wakes the phone. Absent targetKind (old clients)
   is inferred by shape in xg_fcm_target_kind.
   Wake payload is DATA-ONLY {room, kind:"wake"} — no message
   text, sender or preview ever reaches Google; the phone pulls
   ciphertext, decrypts on-device and notifies locally.
   Signed proof (tag c=fcmreg, binds pub + sha256(token) +
   sha256(interest)) is required to store the pubkey (first-
   contact DM matching); without it, room-interest only.
   Registration succeeds before Firebase is configured (tokens
   are stored; sends no-op) so the app can register from day
   one and push lights up when config lands.               */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'push' && $seg(1) === 'register-device') {
    if (!function_exists('xg_fcm_register')) xg_error(503, 'fcm_unavailable', 'native push is not available on this server');
    $body = xg_input();
    if (!xg_rate_limit('fcmreg:ip:' . xg_client_ip(), 30, 60)) xg_error(429, 'rate_limited', 'too many registrations from this address');
    $token = $body['token'] ?? null;
    if (!is_string($token) || strlen($token) < 20 || strlen($token) > 4096
        || preg_match('/^[A-Za-z0-9._:\-]+$/', $token) !== 1) {
        xg_error(400, 'bad_token', 'token is missing or malformed');
    }
    if (!xg_rate_limit('fcmreg:token:' . hash('sha256', $token), 30, 60)) xg_error(429, 'rate_limited', 'too many registrations for this device');
    $platform = $body['platform'] ?? 'android';
    if ($platform !== 'android' && $platform !== 'ios') xg_error(400, 'bad_platform', 'platform must be android or ios');
    $targetKindRaw = $body['targetKind'] ?? null;
    if ($targetKindRaw !== null && $targetKindRaw !== 'fid' && $targetKindRaw !== 'token') {
        xg_error(400, 'bad_token', 'targetKind must be fid or token');
    }
    $targetKind = function_exists('xg_fcm_target_kind')
        ? xg_fcm_target_kind($token, $targetKindRaw) : 'token';
    if ($targetKind === null) xg_error(400, 'bad_token', 'push target kind does not match the target');
    $deviceId = (isset($body['deviceId']) && is_string($body['deviceId']) && preg_match('/^[A-Za-z0-9._-]{1,128}$/', $body['deviceId']) === 1) ? $body['deviceId'] : null;
    /* Raw interest exactly as submitted: the signed proof binds
       THIS list. Verifying against the filtered list below
       broke every proof whose raw list held an entry the
       filter drops (the old client's 'saved' marker, >cap
       rooms) — registration then 403'd or stored no pubkey,
       so first-contact DMs could never wake the phone. */
    $rawRooms = array();
    if (isset($body['rooms']) && is_array($body['rooms'])) {
        foreach ($body['rooms'] as $r) {
            if (is_string($r) && strlen($r) <= 128) $rawRooms[] = $r;
        }
    }
    $rawMuted = array();
    if (isset($body['muted']) && is_array($body['muted'])) {
        foreach ($body['muted'] as $r) {
            if (is_string($r) && strlen($r) <= 128) $rawMuted[] = $r;
        }
    }
    $rooms = array();
    foreach ($rawRooms as $r) {
        if (xg_valid_room($r) && $r !== 'max-global-chat-v1' && !in_array($r, $rooms, true)) $rooms[] = $r;
        if (count($rooms) >= 500) break;
    }
    $muted = array();
    foreach ($rawMuted as $r) {
        /* Muted is a SUBSET of rooms by design (client registers
           every joined room + the muted ones). The old filter
           dropped any muted room also in rooms — i.e. all of
           them — so muted chats still woke closed phones. */
        if (xg_valid_room($r) && $r !== 'max-global-chat-v1'
            && !in_array($r, $muted, true)) $muted[] = $r;
        if (count($muted) >= 500) break;
    }
    $pub = null;
    if (isset($body['proof'])) {
        $pub = xg_fcm_register_proof($body, $token, $rawRooms, $rawMuted, $platform, $deviceId);
    }
    $pdo = xg_db();
    $regResult = xg_fcm_register($pdo, $token, $deviceId, $platform, $rooms, $muted, $pub, $targetKind);
    $regResult['time'] = time();
    $regResult['serverTime'] = time();
    xg_json($regResult);
}

/* ------------------------------------------------------------------ */
/* POST /api/push/unregister-device — notifications off / sign
   out on this device. Body: {"token": "..."}. The token itself
   is the capability, as with Web Push unsubscribe.        */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'push' && $seg(1) === 'unregister-device') {
    if (!function_exists('xg_fcm_unregister')) xg_error(503, 'fcm_unavailable', 'native push is not available on this server');
    $body = xg_input();
    if (!xg_rate_limit('fcmunreg:ip:' . xg_client_ip(), 30, 60)) xg_error(429, 'rate_limited', 'too many requests from this address');
    $token = $body['token'] ?? null;
    if (!is_string($token) || strlen($token) < 20 || strlen($token) > 4096
        || preg_match('/^[A-Za-z0-9._:\-]+$/', $token) !== 1) {
        xg_error(400, 'bad_token', 'token is missing or malformed');
    }
    $pdo = xg_db();
    xg_json(array('ok' => true, 'removed' => xg_fcm_unregister($pdo, $token)));
}

/* ------------------------------------------------------------------ */
/* POST /api/push/unsubscribe — notifications off on this device.
   Body: {"endpoint": "..."}. Deletes every room row for the
   endpoint (the endpoint itself is the capability, as with
   subscribe). Rate-limited like subscribe.                    */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'push' && $seg(1) === 'unsubscribe') {
    $body = xg_input();
    if (!xg_rate_limit('unsubscribe:ip:' . xg_client_ip(), 30, 60)) xg_error(429, 'rate_limited', 'too many requests from this address');
    $endpoint = $body['endpoint'] ?? null;
    if (!xg_push_endpoint_allowed($endpoint)) xg_error(400, 'bad_endpoint', 'endpoint is not a recognised push service');
    $pdo = xg_db();
    $del = $pdo->prepare('DELETE FROM push_subscriptions WHERE endpoint_hash = ?');
    $del->execute(array(hash('sha256', $endpoint)));
    xg_json(array('ok' => true, 'removed' => (int)$del->rowCount()));
}

/* ------------------------------------------------------------------ */
/* POST /api/push/test — send ONE test push to this device, now.
   Body: {"endpoint": "..."}. Diagnostics for "notifications
   don't arrive": proves server VAPID + encryption + the push
   service accept a payload for this exact subscription,
   without waiting for a message or the cron.
   Registered-only: the endpoint must already have a
   subscription row (looked up by endpoint_hash) and the send
   goes to the STORED endpoint/keys from that row — never to
   an arbitrary caller-supplied URL, so this cannot be used
   as a push cannon. The endpoint itself is the capability,
   as with unsubscribe. Rate-limited 5/min per IP and per
   endpoint. Answers:
     200 {"ok":bool, "status":int|null, "class":string,
         "retryable":bool, "retryAfterSec":int|null,
         "urgency":"high", "ttl":3600, "topic":"xg-test",
         "service":string, "endpointHost":string,
         "payloadBytes":int, "encryptedBytes":int,
         "latencyMs":int, "vapidKeyMatch":bool|null,
         "subscriptionRows":int, "rooms":int,
         "cronLastRunAgeSec":int|null}  test attempted;
         ok = push service answered 2xx, status = its HTTP
         code (null = request could not be made). No full
         endpoint, keys or JWT are ever returned. A 404/410
         also deletes the dead subscription rows, like the
         cron, so the client knows to re-subscribe.
     400 bad_endpoint    not a recognised push service
     404 not_registered  no subscription row for this endpoint
     429 rate_limited
     503 push_unavailable  server VAPID keys not configured
   Payload is generic (title "X Group", test body, url '/',
   tag gc-test, test:true, declarative twin).              */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'push' && $seg(1) === 'test' && $seg(2) === null) {
    $body = xg_input();
    if (!xg_rate_limit('pushtest:ip:' . xg_client_ip(), 5, 60)) xg_error(429, 'rate_limited', 'too many test notifications from this address');
    $endpoint = $body['endpoint'] ?? null;
    if (!xg_push_endpoint_allowed($endpoint)) xg_error(400, 'bad_endpoint', 'endpoint is not a recognised push service');
    if (!xg_rate_limit('pushtest:endpoint:' . hash('sha256', $endpoint), 5, 60)) xg_error(429, 'rate_limited', 'too many test notifications for this endpoint');
    $pdo = xg_db();
    $st = $pdo->prepare('SELECT endpoint, endpoint_hash, p256dh, auth, room FROM push_subscriptions WHERE endpoint_hash = ?');
    $st->execute(array(hash('sha256', $endpoint)));
    $rows = $st->fetchAll();
    if (!$rows) xg_error(404, 'not_registered', 'this device is not registered for notifications');
    /* Any row carries the same endpoint/keys; prefer a real
       room row over the '' sentinel / '!room' muted markers. */
    $row = $rows[0];
    foreach ($rows as $r) {
        if ($r['room'] !== '' && $r['room'][0] !== '!') { $row = $r; break; }
    }
    $vapid = xg_vapid_config();
    if ($vapid === null) xg_error(503, 'push_unavailable', 'push is not configured on this server');
    $payload = xg_push_test_payload();
    /* TTL 3600, not 300: a dozing phone may not be woken inside
       5 minutes, and an expired test push looks exactly like a
       broken pipeline. Urgency high + Topic xg-test, same
       policy as message pushes. Detailed result (class,
       Retry-After, sizes, latency, service/host only — never
       the full endpoint, keys or JWT) so "notifications don't
       arrive" can be diagnosed from the response alone:
       ok+2xx = push service accepted it (problem is on-device
       / quota / worker), 401/403 = VAPID, 404/410 = dead
       subscription (deleted below), 429 = throttled. */
    $detail = is_string($payload)
        ? wp_send_detailed($row['endpoint'], $row['p256dh'], $row['auth'], $payload, $vapid['private'], $vapid['subject'], array(
            'ttl' => 3600, 'urgency' => 'high', 'topic' => 'xg-test',
        ))
        : null;
    $code = $detail ? $detail['code'] : null;
    if ($code === 404 || $code === 410) {
        /* Dead subscription: delete every room row, like the
           cron, so status/subscribe start clean. */
        try {
            $del = $pdo->prepare('DELETE FROM push_subscriptions WHERE endpoint_hash = ?');
            $del->execute(array($row['endpoint_hash']));
        } catch (Throwable $e) { /* cron will delete it later */ }
    } elseif ($code !== null && $code >= 200 && $code < 300) {
        try {
            if (xg_table_has_column('push_subscriptions', 'last_used_at')) {
                $upd = $pdo->prepare('UPDATE push_subscriptions SET last_used_at = NOW() WHERE endpoint_hash = ?');
                $upd->execute(array($row['endpoint_hash']));
            }
        } catch (Throwable $e) { /* cosmetic */ }
    }
    $roomRows = 0;
    foreach ($rows as $r) {
        if ($r['room'] !== '' && $r['room'][0] !== '!') $roomRows++;
    }
    xg_json(array(
        'ok' => ($code !== null && $code >= 200 && $code < 300),
        'status' => $code,
        'class' => $detail ? $detail['class'] : 'bad_request',
        'retryable' => $detail ? $detail['retryable'] : false,
        'retryAfterSec' => $detail ? $detail['retryAfterSec'] : null,
        'urgency' => $detail ? $detail['urgency'] : 'high',
        'ttl' => $detail ? $detail['ttl'] : 3600,
        'topic' => $detail ? $detail['topic'] : 'xg-test',
        'service' => $detail ? $detail['service'] : null,
        'endpointHost' => $detail ? $detail['endpointHost'] : null,
        'payloadBytes' => $detail ? $detail['payloadBytes'] : 0,
        'encryptedBytes' => $detail ? $detail['encryptedBytes'] : 0,
        'latencyMs' => $detail ? $detail['latencyMs'] : null,
        'vapidKeyMatch' => $vapid['keyMatch'] ?? null,
        'subscriptionRows' => count($rows),
        'rooms' => $roomRows,
        'cronLastRunAgeSec' => xg_cron_last_run_age(),
    ));
}

/* ------------------------------------------------------------------ */
/* POST /api/push/status — is this device registered, and is
   the push pipeline alive? Body: {"endpoint": "..."}.
   Answers 200 {"ok":true, "registered":bool, "rooms":int,
   "pubStored":bool, "vapidConfigured":bool,
   "cronLastRunAgeSec":int|null}:
   - registered: any subscription row exists for the endpoint
     (including the '' sentinel / muted-only rows).
   - rooms: rows that actually wake the device — real rooms,
     excluding the '' sentinel and '!room' muted markers.
   - pubStored: a proof-bound pubkey is stored (first-contact
     DM push can reach this device); false before the
     schema-push.sql pubkey column exists.
   - cronLastRunAgeSec: heartbeat age, null when unknown
     (cron never ran since deploy / DB unreachable).
   Read-only; endpoint is the capability, as with
   unsubscribe. 400 bad_endpoint, 429 rate_limited.        */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'push' && $seg(1) === 'status' && $seg(2) === null) {
    $body = xg_input();
    if (!xg_rate_limit('pushstatus:ip:' . xg_client_ip(), 30, 60)) xg_error(429, 'rate_limited', 'too many requests from this address');
    $endpoint = $body['endpoint'] ?? null;
    if (!xg_push_endpoint_allowed($endpoint)) xg_error(400, 'bad_endpoint', 'endpoint is not a recognised push service');
    if (!xg_rate_limit('pushstatus:endpoint:' . hash('sha256', $endpoint), 30, 60)) xg_error(429, 'rate_limited', 'too many requests for this endpoint');
    $pdo = xg_db();
    $hasPub = xg_schema_has($pdo, 'column', 'push_subscriptions', 'pubkey');
    $st = $pdo->prepare('SELECT room' . ($hasPub ? ', pubkey' : '') . ' FROM push_subscriptions WHERE endpoint_hash = ?');
    $st->execute(array(hash('sha256', $endpoint)));
    $rows = $st->fetchAll();
    $rooms = 0; $pubStored = false;
    foreach ($rows as $r) {
        if ($r['room'] !== '' && $r['room'][0] !== '!') $rooms++;
        if ($hasPub && !empty($r['pubkey'])) $pubStored = true;
    }
    xg_json(array(
        'ok' => true,
        'registered' => count($rows) > 0,
        'rooms' => $rooms,
        'pubStored' => $pubStored,
        'vapidConfigured' => xg_vapid_config() !== null,
        'vapidKeyMatch' => ($vc = xg_vapid_config()) !== null ? ($vc['keyMatch'] ?? null) : null,
        'cronLastRunAgeSec' => xg_cron_last_run_age(),
    ));
}

/* ------------------------------------------------------------------ */
/* POST /api/cron/run — the Hostinger cron hits this every minute
   with the cron secret (header X-Cron-Secret, or {"secret": ...}
   in the body). Jobs:
   1. Cleanup: expired rows, rows older than 30 days (the app's
      30-day rule, enforced server-side), processed push jobs,
      expired account tokens, stale view-once delivery records,
      expired link-unfurl cache + thumbnails, and a per-room
      storage trim so one room cannot grow without bound.
   2. Push: send queued jobs (at most 100 per run) to every
      subscription for the message's room except the sender's
      own device. Payload carries the sender-generated snippet
      (WhatsApp-style) inside the per-recipient encrypted push,
      stripped for preview-off recipients; the snippet is nulled
      from push_jobs when the job is consumed and stale
      remainders are swept below. Dead endpoints
      (404/410) are deleted in full; a job that fails three
      times is dropped.
   A MySQL named lock (GET_LOCK) makes overlapping cron runs
   harmless: the second run reports skipped instead of
   double-sending. The secret is compared with hash_equals();
   a wrong secret is a 403 and reveals nothing.               */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'cron' && $seg(1) === 'run') {
    $body = xg_input();
    $c = xg_config();
    $secret = isset($c['cron_secret']) ? (string)$c['cron_secret'] : '';
    $given = isset($_SERVER['HTTP_X_CRON_SECRET']) ? (string)$_SERVER['HTTP_X_CRON_SECRET'] : (isset($body['secret']) ? (string)$body['secret'] : '');
    /* Reject the example placeholder and short secrets: a
       config copied without editing must not leave a publicly
       known cron secret live. hash_equals for the compare. */
    if (strlen($secret) < 16 || $secret === 'REPLACE-WITH-A-LONG-RANDOM-STRING' || $given === '' || !hash_equals($secret, $given)) xg_error(403, 'forbidden', 'bad cron secret');
    $pdo = xg_db();
    /* Cron lock: one runner at a time (audit #7). */
    $lockSt = $pdo->query("SELECT GET_LOCK('xg_cron', 0) AS got");
    $lockRow = $lockSt ? $lockSt->fetch() : null;
    if (!$lockRow || (int)$lockRow['got'] !== 1) {
        xg_json(array('ok' => true, 'skipped' => 'locked', 'cleaned' => 0, 'sent' => 0, 'failed' => 0, 'deadSubscriptionsRemoved' => 0));
    }
    $releaseLock = function () use ($pdo) {
        try { $pdo->query("SELECT RELEASE_LOCK('xg_cron')"); } catch (Exception $e) {}
    };
    /* Heartbeat: this run reached the server with a valid
       secret and took the lock. Written up front (a run that
       dies mid-cleanup still proves the cron fires), into
       xg_meta created opportunistically here — no schema
       import needed. Surfaced as pushCronAgeSec on /health
       and cronLastRunAgeSec on /push/status. A locked/skipped
       run writes nothing: the lock holder's heartbeat stands. */
    xg_cron_heartbeat_write($pdo);
    if (function_exists('xg_auth2_cron')) {
        try { xg_auth2_cron(); } catch (Throwable $e) { /* best-effort */ }
    }
    $cronStartedAt = time();
    /* Prune burst-coalescing clocks (xg_meta 'ps:*', written by
       immediate fanout) older than a day. */
    try {
        $st = $pdo->prepare("DELETE FROM xg_meta WHERE k LIKE 'ps:%' AND CAST(v AS UNSIGNED) < ?");
        $st->execute(array(time() - 86400));
    } catch (Throwable $e) { /* xg_meta absent yet: nothing to prune */ }
    /* 1. Cleanup (light part). The heavy part — unfurl cache
       cleanup and the per-room GROUP BY storage trim — runs
       AFTER the push drain below: it used to sit in front of
       push, so on a busy database the cron could spend its
       whole minute (or hit the host timeout) cleaning while
       queued pushes aged out unsent. Push first, trim after. */
    /* Batched deletes under a short deadline: an unbounded
       DELETE over a month of backlog locks rows through the
       sweep and stalls publishes/push behind it. */
    $batchDelete = function ($sql) use ($pdo, $cronStartedAt) {
        $total = 0;
        for ($i = 0; $i < 20 && time() < $cronStartedAt + 10; $i++) {
            $st = $pdo->prepare($sql);
            $st->execute();
            $n = (int)$st->rowCount();
            $total += $n;
            if ($n < 1000) break;
        }
        return $total;
    };
    $cleaned = $batchDelete('DELETE FROM messages WHERE (expires_at IS NOT NULL AND expires_at <= NOW()) OR created_at < DATE_SUB(NOW(), INTERVAL 30 DAY) LIMIT 1000');
    $batchDelete('DELETE FROM push_jobs WHERE processed_at IS NOT NULL AND processed_at < DATE_SUB(NOW(), INTERVAL 1 DAY) LIMIT 1000');
    /* Device-first TTL purge + cap-counter reconcile ride the
       same lock/heartbeat/deadline budget (best-effort). */
    if (function_exists('xg_df_cleanup')) {
        try { xg_df_cleanup($pdo, $cronStartedAt + 20); } catch (Throwable $e) { /* best-effort */ }
    }
    if (function_exists('xg_cap_reconcile')) {
        try { xg_cap_reconcile($pdo, 20, $cronStartedAt + 25); } catch (Throwable $e) { /* best-effort */ }
    }
    /* Snippet sweep: a processed job must never retain its
       preview/sender name (fanout nulls them; this catches any
       path that missed). Never logged. */
    try {
        $st = $pdo->prepare("UPDATE push_jobs SET preview = NULL, sender_name = '' WHERE processed_at IS NOT NULL AND (preview IS NOT NULL OR sender_name <> '')");
        $st->execute();
    } catch (PDOException $e) { /* best-effort */ }
    $st = $pdo->prepare('DELETE FROM account_tokens WHERE expires_at <= NOW()');
    $st->execute();
    /* Stale unprocessed push jobs are dropped, never sent
       late: a backlog must not wake phones about old
       messages. Rate-limit windows and tombstones older
       than the replay window are pruned globally here. */
    try {
        $st = $pdo->prepare('DELETE FROM push_jobs WHERE processed_at IS NULL AND created_at < DATE_SUB(NOW(), INTERVAL 15 MINUTE)');
        $st->execute();
        $st = $pdo->prepare('DELETE FROM rate_limits WHERE window_start < ?');
        $st->execute(array(time() - 86400));
        if (xg_table_exists('message_tombstones')) {
            $st = $pdo->prepare('DELETE FROM message_tombstones WHERE deleted_at < ?');
            $st->execute(array(time() - 40 * 86400));
        }
    } catch (PDOException $e) { /* housekeeping is best-effort */ }
    /* Local-first retention sweeps (18 Dec 2026): stale public
       registry / push rows do not live forever. Each sweep is
       feature-detected and best-effort — a missing table or
       column skips it, never fails the cron. Message retention
       is deliberately NOT shortened here: new-member backfill
       depends on the stored envelopes (see LOCAL-FIRST.md). */
    try {
        if (xg_table_exists('usernames')) {
            /* prev_pubkey only matters while a released name is
               held (7 days) plus a grace month for reclaim
               disputes; after that the previous owner is forgotten. */
            $st = $pdo->prepare('UPDATE usernames SET prev_pubkey = NULL WHERE prev_pubkey IS NOT NULL AND held_until IS NOT NULL AND held_until < ?');
            $st->execute(array(time() - 30 * 86400));
        }
    } catch (Throwable $e) { /* best-effort */ }
    try {
        if (xg_table_exists('directory')) {
            /* Directory rows not republished for 180 days are
               stale (publishing is mandatory and the app
               republishes on open, so only abandoned/deleted
               account-free identities age out this way);
               updated_at is unix seconds, 0 = unknown age, kept. */
            $st = $pdo->prepare('DELETE FROM directory WHERE updated_at > 0 AND updated_at < ?');
            $st->execute(array(time() - 180 * 86400));
        }
    } catch (Throwable $e) { /* best-effort */ }
    try {
        if (xg_table_has_column('push_subscriptions', 'last_used_at')) {
            /* Subscriptions unused for 180 days: the client
               re-registers its full room list on open, so an
               active device is never swept. */
            $st = $pdo->prepare('DELETE FROM push_subscriptions WHERE COALESCE(last_used_at, created_at) < DATE_SUB(NOW(), INTERVAL 180 DAY)');
            $st->execute();
        }
    } catch (Throwable $e) { /* best-effort */ }
    try {
        if (xg_table_exists('account_recovery_attempts')) {
            $st = $pdo->prepare('DELETE FROM account_recovery_attempts WHERE updated_at < ?');
            $st->execute(array(time() - 86400));
        }
    } catch (Throwable $e) { /* best-effort */ }
    if (xg_table_exists('view_once_deliveries')) {
        try {
            $st = $pdo->prepare('DELETE d FROM view_once_deliveries d LEFT JOIN messages m ON m.id = d.message_row_id WHERE m.id IS NULL');
            $st->execute();
        } catch (PDOException $e) { /* deliveries table shape drift: never fail the cron */ }
    }
    $heavyCleanup = function () use ($pdo, &$cleaned) {
        if (function_exists('xg_unfurl_cleanup')) {
            try { xg_unfurl_cleanup(100); } catch (Throwable $e) {}
        }
        /* Per-room storage trim (audit #14): a room holding more
           than 200,000 envelopes sheds its oldest rows, at most
           10,000 per room per run, so no single room can fill the
           shared database inside the 30-day window. */
        try {
            $st = $pdo->query('SELECT room, COUNT(*) AS c FROM messages GROUP BY room HAVING c > 200000 LIMIT 5');
            $fatRooms = $st ? $st->fetchAll() : array();
            foreach ($fatRooms as $fat) {
                $excess = min(10000, (int)$fat['c'] - 200000);
                if ($excess < 1) continue;
                $sel = $pdo->prepare('SELECT id FROM messages WHERE room = ? ORDER BY id ASC LIMIT ?');
                $sel->bindValue(1, $fat['room'], PDO::PARAM_STR);
                $sel->bindValue(2, $excess, PDO::PARAM_INT);
                $sel->execute();
                $ids = array();
                foreach ($sel->fetchAll() as $r) $ids[] = (int)$r['id'];
                if ($ids) {
                    $del = $pdo->prepare('DELETE FROM messages WHERE id IN (' . implode(',', array_fill(0, count($ids), '?')) . ')');
                    $del->execute($ids);
                    $cleaned += (int)$del->rowCount();
                }
            }
        } catch (PDOException $e) { /* trim is best-effort */ }
    };
    /* 2. Push. Nothing to do without the server VAPID key.
       Track N (H4): jobs are coalesced per room per run (one
       wake per recipient per room, count in the payload), then
       fanned into per-recipient delivery rows (push_deliveries,
       feature-detected) so one failing endpoint retries alone
       with backoff and never re-notifies the reached. Jobs
       older than 15 minutes are dropped, never sent late.
       Quiet/muted recipients are suppressed here, server-side
       (H2). Payload carries the latest job's snippet (stripped
       for preview-off recipients) + a Declarative Web Push
       twin. Without the deliveries table the send is direct
       and best-effort (a failed recipient is not retried, but
       nobody is double-notified). */
    /* FCM wake retries (native): transient send failures queue
       in fcm_wake_queue; drain here so a failed immediate wake
       is not lost until the next message. */
    if (function_exists('xg_fcm_drain_queue')) {
        try {
            /* Deadline-bounded: overflow from a 5,000-member
               publish drains 500/minute in parallel chunks and
               must not eat the web-push window behind it. */
            xg_fcm_drain_queue($pdo, 500, $cronStartedAt + 35);
        } catch (Throwable $e) {
            error_log('x-group api: fcm queue drain failed: ' . $e->getMessage());
        }
    }
    $vapidPub = isset($c['vapid_public']) ? (string)$c['vapid_public'] : '';
    $vapidPriv = isset($c['vapid_private']) ? (string)$c['vapid_private'] : '';
    $vapidSub = xg_vapid_subject_clean($c['vapid_subject'] ?? null);
    $sent = 0; $failed = 0; $dead = 0; $suppressed = 0; $coalesced = 0;
    if ($vapidPub !== '' && $vapidPriv !== '') {
        /* 50 s from cron START (not from here): cleanup before
           this point must not extend the run past the host's
           cron timeout with pushes still queued. Anything not
           drained stays due for the next minute's run. */
        $deadline = $cronStartedAt + 50;
        $sendBudget = 500;
        $nameCache = array();
        $hasPub = xg_table_has_column('push_subscriptions', 'pubkey');
        $hasQuiet = xg_table_has_column('push_subscriptions', 'quiet_enabled');
        $hasDeliveries = xg_table_exists('push_deliveries');
        $hasLastUsed = xg_table_has_column('push_subscriptions', 'last_used_at');
        $quietCols = $hasQuiet ? ', ps.quiet_enabled, ps.quiet_start_min, ps.quiet_end_min, ps.tz_offset_min' : '';
        $titleFor = function ($room) use ($pdo, &$nameCache) {
            if (!isset($nameCache[$room])) {
                $title = 'X Group';
                if (!xg_is_dm_room($room)) {
                    try {
                        $nst = $pdo->prepare('SELECT name FROM group_meta WHERE room = ? LIMIT 1');
                        $nst->execute(array($room));
                        $nrow = $nst->fetch();
                        if ($nrow && is_string($nrow['name']) && trim($nrow['name']) !== '') $title = trim($nrow['name']);
                    } catch (PDOException $e) { /* group_meta absent: app-name title */ }
                }
                $nameCache[$room] = $title;
            }
            return $nameCache[$room];
        };
        $payloadFor = function ($room, $senderPubkey, $count, $preview = null, $previewOff = false, $mid = '', $tsMs = 0, $senderDeviceId = '') use ($titleFor) {
            $url = '/';
            if (xg_is_dm_room($room)) {
                if (xg_valid_pubkey($senderPubkey) && xg_dm_sender_is_party($room, $senderPubkey)) $url = '/#d=' . $senderPubkey;
            } elseif (preg_match('/^gc-[a-z0-9]{10}$/', $room) === 1) {
                $url = '/#g=' . $room;
            }
            $title = $titleFor($room);
            $composed = xg_push_compose($room, $title, $count, $preview, $previewOff);
            return xg_push_payload_fit(array(
                'v' => 2, 'from' => $composed['from'], 'preview' => $composed['preview'],
                'kind' => $composed['kind'], 'group' => $composed['group'],
                'g' => $room, 't' => $composed['title'], 'u' => $url, 'n' => $count,
                'mid' => is_string($mid) ? substr($mid, 0, 128) : '',
                'ts' => $tsMs > 0 ? (int)$tsMs : time() * 1000,
                'sp' => xg_valid_pubkey($senderPubkey) ? $senderPubkey : '',
                'sd' => is_string($senderDeviceId) ? substr($senderDeviceId, 0, 128) : '',
                /* Declarative Web Push twin: browsers that support
                   it show this if the worker cannot; the worker
                   shows the same tag, so no double banner. */
                'web_push' => 8030,
                'notification' => array(
                    'title' => $composed['title'], 'body' => $composed['body'],
                    'navigate' => 'https://x-group.is-a.dev' . $url,
                    'tag' => 'gc-' . $room,
                    'icon' => 'https://x-group.is-a.dev/icons/icon-192.png',
                ),
            ));
        };
        /* Detailed send: same header policy as immediate fanout
           (Urgency high, TTL 14400, per-room Topic) plus the
           failure class / Retry-After the retry logic needs. */
        $sendOne = function ($endpoint, $p256dh, $auth, $room, $payload) use ($vapidPriv, $vapidSub) {
            return wp_send_detailed($endpoint, $p256dh, $auth, $payload, $vapidPriv, $vapidSub,
                xg_push_opts($room));
        };
        /* Drop stale work first: >15 min old jobs/deliveries are
           never sent late (H4). */
        try {
            $st = $pdo->prepare('DELETE FROM push_jobs WHERE processed_at IS NULL AND created_at < DATE_SUB(NOW(), INTERVAL 15 MINUTE)');
            $st->execute();
            if ($hasDeliveries) {
                /* Deliveries get 60 min, not 15: backoff
                   (60/180/420 s) plus a honoured Retry-After can
                   legitimately schedule the last attempt past
                   15 min, and the old sweep deleted it first. */
                $st = $pdo->prepare('DELETE FROM push_deliveries WHERE done_at IS NULL AND created_at < DATE_SUB(NOW(), INTERVAL 60 MINUTE)');
                $st->execute();
                $st = $pdo->prepare('DELETE FROM push_deliveries WHERE done_at IS NOT NULL AND done_at < DATE_SUB(NOW(), INTERVAL 1 DAY)');
                $st->execute();
            }
        } catch (PDOException $e) { /* best-effort */ }
        /* Coalesce this run's jobs per room. */
        $st = $pdo->prepare('SELECT id, message_id, room, sender_pubkey, sender_device_id, UNIX_TIMESTAMP(created_at) AS created_ts FROM push_jobs WHERE processed_at IS NULL AND attempts < 3 ORDER BY id ASC LIMIT 500');
        $st->execute();
        /* Atomic claim per job: immediate fanout may be racing this
           cron — only jobs this run actually claims are sent here. */
        $jobs = array();
        $claim = $pdo->prepare('UPDATE push_jobs SET processed_at = NOW() WHERE id = ? AND processed_at IS NULL');
        foreach ($st->fetchAll() as $job) {
            $claim->execute(array((int)$job['id']));
            if ((int)$claim->rowCount() === 1) $jobs[] = $job;
        }
        $byRoom = array();
        foreach ($jobs as $job) {
            $room = $job['room'];
            if (!isset($byRoom[$room])) {
                $byRoom[$room] = array('ids' => array(), 'count' => 0, 'preview' => null, 'jobs' => array(),
                    'sender' => $job['sender_pubkey'], 'senders' => array(), 'devices' => array());
            }
            $byRoom[$room]['ids'][] = (int)$job['id'];
            $byRoom[$room]['jobs'][] = $job;
            $byRoom[$room]['count']++;
            $byRoom[$room]['sender'] = $job['sender_pubkey'];
            /* No stored preview plaintext: cron sends generic. */
            $jobPreview = null;
            $byRoom[$room]['senders'][$job['sender_pubkey']] = true;
            if (!empty($job['sender_device_id'])) $byRoom[$room]['devices'][$job['sender_device_id']] = true;
        }
        $coalesced = count($jobs) - count($byRoom);
        $roomPreviews = array();   /* in-memory only: same-run deliveries may use the snippet; retries go generic */
        foreach ($byRoom as $room => $grp) {
            /* C1 defence in depth: a DM job whose sender is not a
               party (queued before the publish gate, or forged
               into the table) wakes nobody. */
            $subs = array();
            if (xg_is_dm_room($room)) {
                if ($hasPub && xg_dm_sender_is_party($room, $grp['sender'])) {
                    $halves = explode('-', substr($room, 3));
                    $senderHalf = substr($grp['sender'], 0, 24);
                    $rcptHalf = ($halves[0] === $senderHalf) ? $halves[1] : $halves[0];
                    $st2 = $pdo->prepare('SELECT ps.id, ps.endpoint, ps.endpoint_hash, ps.p256dh, ps.auth, ps.device_id' . ($hasPub ? ', ps.pubkey' : '') . ", (EXISTS (SELECT 1 FROM push_subscriptions pm WHERE pm.endpoint_hash = ps.endpoint_hash AND pm.room = '!preview-off')) AS preview_off" . $quietCols . ' FROM push_subscriptions ps WHERE (ps.room = ? OR LEFT(ps.pubkey, 24) = ?) AND NOT EXISTS (SELECT 1 FROM push_subscriptions m WHERE m.endpoint_hash = ps.endpoint_hash AND m.room = ?)');
                    $st2->execute(array($room, $rcptHalf, '!' . $room));
                    $subs = $st2->fetchAll();
                } elseif (!$hasPub && xg_dm_sender_is_party($room, $grp['sender'])) {
                    $st2 = $pdo->prepare('SELECT ps.id, ps.endpoint, ps.endpoint_hash, ps.p256dh, ps.auth, ps.device_id' . ", (EXISTS (SELECT 1 FROM push_subscriptions pm WHERE pm.endpoint_hash = ps.endpoint_hash AND pm.room = '!preview-off')) AS preview_off" . $quietCols . ' FROM push_subscriptions ps WHERE ps.room = ? AND NOT EXISTS (SELECT 1 FROM push_subscriptions m WHERE m.endpoint_hash = ps.endpoint_hash AND m.room = ?)');
                    $st2->execute(array($room, '!' . $room));
                    $subs = $st2->fetchAll();
                }
            } else {
                /* Membership-ish gate for groups: only devices that
                   registered interest in this room (and did not
                   mute it) are woken. */
                $st2 = $pdo->prepare('SELECT ps.id, ps.endpoint, ps.endpoint_hash, ps.p256dh, ps.auth, ps.device_id' . ($hasPub ? ', ps.pubkey' : '') . ", (EXISTS (SELECT 1 FROM push_subscriptions pm WHERE pm.endpoint_hash = ps.endpoint_hash AND pm.room = '!preview-off')) AS preview_off" . $quietCols . ' FROM push_subscriptions ps WHERE ps.room = ? AND NOT EXISTS (SELECT 1 FROM push_subscriptions m WHERE m.endpoint_hash = ps.endpoint_hash AND m.room = ?)');
                $st2->execute(array($room, '!' . $room));
                $subs = $st2->fetchAll();
            }
            $seenEp = array(); $deduped = array();
            foreach ($subs as $sub) {
                if (isset($seenEp[$sub['endpoint_hash']])) continue;
                $seenEp[$sub['endpoint_hash']] = true; $deduped[] = $sub;
            }
            $roomPreviews[$room] = $grp['preview'];
            foreach ($deduped as $sub) {
                /* Per-recipient own-message exclusion: subtract this
                   recipient's own jobs from the coalesced group;
                   count/preview/sender/mid come from the latest
                   job that is not theirs. */
                $mine = array();
                foreach ($grp['jobs'] as $job) {
                    $ownPub = !empty($sub['pubkey']) && ($job['sender_pubkey'] ?? '') === $sub['pubkey'];
                    $ownDev = !empty($sub['device_id']) && !empty($job['sender_device_id'])
                        && $job['sender_device_id'] === $sub['device_id'];
                    if (!$ownPub && !$ownDev) $mine[] = $job;
                }
                if (!$mine) continue;
                $latest = $mine[count($mine) - 1];
                $adjPreview = null; /* cron never reads stored preview plaintext */
                $adjCount = count($mine);
                $adjSender = $latest['sender_pubkey'];
                $payloadOn = $payloadFor($room, $adjSender, $adjCount, $adjPreview, false,
                    (string)($latest['message_id'] ?? ''), ((int)($latest['created_ts'] ?? 0)) * 1000,
                    (string)($latest['sender_device_id'] ?? ''));
                $payloadOff = $payloadFor($room, $adjSender, $adjCount, $adjPreview, true,
                    (string)($latest['message_id'] ?? ''), ((int)($latest['created_ts'] ?? 0)) * 1000,
                    (string)($latest['sender_device_id'] ?? ''));
                if ($hasQuiet && xg_quiet_active_row($sub)) { $suppressed++; continue; }
                if ($hasDeliveries) {
                    $pendingKey = hash('sha256', $room . '|' . $sub['endpoint_hash']);
                    $ins = $pdo->prepare('INSERT INTO push_deliveries (room, endpoint_hash, endpoint, p256dh, auth, sender_pubkey, msg_count, pending_key, next_attempt_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, NOW()) ON DUPLICATE KEY UPDATE msg_count = msg_count + VALUES(msg_count), sender_pubkey = VALUES(sender_pubkey), endpoint = VALUES(endpoint), p256dh = VALUES(p256dh), auth = VALUES(auth)');
                    $ins->execute(array($room, $sub['endpoint_hash'], $sub['endpoint'], $sub['p256dh'], $sub['auth'], $adjSender, $adjCount, $pendingKey));
                } else {
                    if ($sendBudget <= 0 || time() >= $deadline) { $failed++; continue; }
                    $sendBudget--;
                    $detail = $sendOne($sub['endpoint'], $sub['p256dh'], $sub['auth'], $room, !empty($sub['preview_off']) ? $payloadOff : $payloadOn);
                    if ($detail['class'] === 'dead') {
                        $del = $pdo->prepare('DELETE FROM push_subscriptions WHERE endpoint_hash = ?');
                        $del->execute(array($sub['endpoint_hash']));
                        $dead += (int)$del->rowCount();
                    } elseif ($detail['class'] === 'ok') {
                        $sent++;
                        if ($hasLastUsed) {
                            $upd = $pdo->prepare('UPDATE push_subscriptions SET last_used_at = NOW() WHERE id = ?');
                            $upd->execute(array((int)$sub['id']));
                        }
                    } else { $failed++; }
                }
            }
            /* Jobs are consumed into deliveries (or attempted
               direct): mark processed so they never re-coalesce. */
            $ph = implode(',', array_fill(0, count($grp['ids']), '?'));
            $st3 = $pdo->prepare("UPDATE push_jobs SET attempts = attempts + 1, preview = NULL, sender_name = '' WHERE id IN (" . $ph . ')');
            $st3->execute($grp['ids']);
        }
        /* Send due per-recipient deliveries with backoff, in
           parallel waves (serial sends meant one slow endpoint
           ate the whole cron minute and the rest aged out).
           Permanent classes (400/401/403/413) finish the row
           immediately — retrying identical bytes/JWT cannot
           succeed. Retryable failures back off 60/180/420 s,
           raised to Retry-After when the push service asks
           (capped 900 s so the 60-min stale sweep still fits
           the attempt schedule). */
        if ($hasDeliveries) {
            $st = $pdo->prepare('SELECT id, room, endpoint_hash, endpoint, p256dh, auth, sender_pubkey, msg_count, attempts, UNIX_TIMESTAMP(created_at) AS created_ts FROM push_deliveries WHERE done_at IS NULL AND next_attempt_at <= NOW() ORDER BY id ASC LIMIT 500');
            $st->execute();
            $due = array();
            foreach ($st->fetchAll() as $d) {
                if (count($due) >= $sendBudget) break;
                if ($hasQuiet) {
                    /* Quiet may have started since the delivery was
                       queued: suppress the retry too, server-side. */
                    $qst = $pdo->prepare('SELECT quiet_enabled, quiet_start_min, quiet_end_min, tz_offset_min FROM push_subscriptions WHERE endpoint_hash = ? LIMIT 1');
                    $qst->execute(array($d['endpoint_hash']));
                    $qrow = $qst->fetch();
                    if ($qrow && xg_quiet_active_row($qrow)) {
                        $suppressed++;
                        $upd = $pdo->prepare('UPDATE push_deliveries SET done_at = NOW(), pending_key = NULL WHERE id = ?');
                        $upd->execute(array((int)$d['id']));
                        continue;
                    }
                }
                $dPreviewOff = false;
                try {
                    $pst = $pdo->prepare("SELECT 1 FROM push_subscriptions WHERE endpoint_hash = ? AND room = '!preview-off' LIMIT 1");
                    $pst->execute(array($d['endpoint_hash']));
                    $dPreviewOff = (bool)$pst->fetch();
                } catch (Throwable $e) { $dPreviewOff = false; }
                $d['_payload'] = $payloadFor($d['room'], $d['sender_pubkey'], (int)$d['msg_count'],
                    $roomPreviews[$d['room']] ?? null, $dPreviewOff, '',
                    ((int)($d['created_ts'] ?? 0)) * 1000, '');
                $due[] = $d;
            }
            foreach (array_chunk($due, 50) as $chunk) {
                if (time() >= $deadline) break;   /* rest stay due next minute */
                $items = array();
                foreach ($chunk as $i => $d) {
                    $items[$i] = array('endpoint' => $d['endpoint'], 'p256dh' => $d['p256dh'],
                        'auth' => $d['auth'], 'payload' => $d['_payload'],
                        'opts' => xg_push_opts($d['room']));
                }
                $results = wp_send_many($items, $vapidPriv, $vapidSub, array());
                foreach ($chunk as $i => $d) {
                    $sendBudget--;
                    $detail = $results[$i] ?? array('class' => 'transient', 'retryable' => true, 'retryAfterSec' => null);
                    if ($detail['class'] === 'dead') {
                        $del = $pdo->prepare('DELETE FROM push_subscriptions WHERE endpoint_hash = ?');
                        $del->execute(array($d['endpoint_hash']));
                        $dead += (int)$del->rowCount();
                        $upd = $pdo->prepare('UPDATE push_deliveries SET done_at = NOW(), pending_key = NULL, attempts = attempts + 1 WHERE id = ?');
                        $upd->execute(array((int)$d['id']));
                    } elseif ($detail['class'] === 'ok') {
                        $sent++;
                        $upd = $pdo->prepare('UPDATE push_deliveries SET done_at = NOW(), pending_key = NULL, attempts = attempts + 1 WHERE id = ?');
                        $upd->execute(array((int)$d['id']));
                        if ($hasLastUsed) {
                            $upd = $pdo->prepare('UPDATE push_subscriptions SET last_used_at = NOW() WHERE endpoint_hash = ?');
                            $upd->execute(array($d['endpoint_hash']));
                        }
                    } elseif (empty($detail['retryable'])) {
                        $failed++;
                        error_log('x-group api: push delivery permanent failure class=' . $detail['class']
                            . ' code=' . var_export($detail['code'] ?? null, true)
                            . ' service=' . ($detail['service'] ?? 'other'));
                        $upd = $pdo->prepare('UPDATE push_deliveries SET done_at = NOW(), pending_key = NULL, attempts = attempts + 1 WHERE id = ?');
                        $upd->execute(array((int)$d['id']));
                    } else {
                        $failed++;
                        $attempts = (int)$d['attempts'] + 1;
                        if ($attempts >= 4) {
                            $upd = $pdo->prepare('UPDATE push_deliveries SET done_at = NOW(), pending_key = NULL, attempts = ? WHERE id = ?');
                            $upd->execute(array($attempts, (int)$d['id']));
                        } else {
                            $delay = array(60, 180, 420)[$attempts - 1] ?? 420;
                            if (($detail['retryAfterSec'] ?? null) !== null) {
                                $delay = max($delay, min(900, (int)$detail['retryAfterSec']));
                            }
                            $upd = $pdo->prepare('UPDATE push_deliveries SET attempts = ?, next_attempt_at = DATE_ADD(NOW(), INTERVAL ? SECOND) WHERE id = ?');
                            $upd->bindValue(1, $attempts, PDO::PARAM_INT);
                            $upd->bindValue(2, $delay, PDO::PARAM_INT);
                            $upd->bindValue(3, (int)$d['id'], PDO::PARAM_INT);
                            $upd->execute();
                        }
                    }
                }
            }
        }
    }
    /* Heavy cleanup only after push has drained (see above);
       bounded so it cannot hold the cron lock indefinitely. */
    try { $heavyCleanup(); } catch (Throwable $e) { /* best-effort */ }
    $releaseLock();
    xg_json(array('ok' => true, 'cleaned' => $cleaned, 'sent' => $sent, 'failed' => $failed, 'deadSubscriptionsRemoved' => $dead, 'suppressedQuiet' => $suppressed ?? 0, 'coalesced' => $coalesced ?? 0));
}

/* ------------------------------------------------------------------ */
/* POST /api/groups/meta — publish a group's live name/logo for the
   per-group share preview (see go.php).
   Body: {"room", "name", "logo", "proof": {...signed event...}}
   logo is a data-URL image (or "" to clear it).

   Write auth (audit #8): the proof is a signed Nostr kind-1
   event binding this exact write —
     tags:    [["g", room], ["c", "groupmeta"]]
     content: JSON {"type":"group-meta","room":room,
                    "name":name,"logoHash":sha256hex(logo)}
     created_at within 5 minutes of server time.
   The signature and recomputed id are verified server-side
   (schnorr.php); a write without a valid proof is refused, so
   strangers can no longer overwrite any group's preview. The
   signer must additionally be a KNOWN member where that is
   determinable: they have published a server-routed message in
   the room, or they are the recorded previous meta publisher.
   Bootstrap: a room with no server messages and no recorded
   publisher may be claimed by its first signed writer (a brand
   new group has no server history yet). Honest limit: a member
   who has only ever used the relay transports may need to send
   one server-routed message before their preview update is
   accepted. GET stays public — the name/logo are what anyone
   opening the invite sees. DM rooms have no preview, ever.   */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'groups' && $seg(1) === 'meta' && $seg(2) === null) {
    $body = xg_input();
    if (!xg_rate_limit('meta:ip:' . xg_client_ip(), 30, 60)) xg_error(429, 'rate_limited', 'too many requests from this address');
    $room = $body['room'] ?? null;
    if (!xg_valid_room($room) || xg_is_dm_room($room)) xg_error(400, 'bad_room', 'room is missing or invalid');
    if (!xg_rate_limit('meta:room:' . $room, 10, 60)) xg_error(429, 'rate_limited', 'too many meta updates for this group');
    $name = $body['name'] ?? null;
    if (!is_string($name)) xg_error(400, 'bad_name', 'name is missing');
    $name = trim((string)preg_replace('/[\x00-\x1F\x7F]/u', '', $name));
    $nameLen = function_exists('mb_strlen') ? mb_strlen($name, 'UTF-8') : strlen($name);
    if ($name === '' || $nameLen > 40) xg_error(400, 'bad_name', 'name must be 1-40 characters');
    $logo = $body['logo'] ?? null;
    if ($logo === null) $logo = '';
    if (!is_string($logo)) xg_error(400, 'bad_logo', 'logo must be a string');
    /* Proof shape + binding to this exact write. */
    $proof = $body['proof'] ?? null;
    if (!is_array($proof)) xg_error(403, 'proof_required', 'a signed proof is required to publish group meta');
    if (($proof['kind'] ?? null) !== 1 || !xg_valid_pubkey($proof['pubkey'] ?? '') || !xg_valid_hex64($proof['id'] ?? '') || !xg_valid_hex128($proof['sig'] ?? '')) {
        xg_error(403, 'bad_proof', 'proof event is malformed');
    }
    $proofCreated = $proof['created_at'] ?? null;
    if (!xg_proof_fresh($proofCreated)) xg_error(403, 'stale_proof', 'proof is not fresh');
    $proofTagsOk = false; $proofChanOk = false;
    if (is_array($proof['tags'] ?? null)) {
        foreach ($proof['tags'] as $t) {
            if (!is_array($t)) continue;
            if (($t[0] ?? '') === 'g' && ($t[1] ?? '') === $room) $proofTagsOk = true;
            if (($t[0] ?? '') === 'c' && ($t[1] ?? '') === 'groupmeta') $proofChanOk = true;
        }
    }
    if (!$proofTagsOk || !$proofChanOk) xg_error(403, 'bad_proof', 'proof tags do not bind this group');
    $proofContent = (isset($proof['content']) && is_string($proof['content'])) ? json_decode($proof['content'], true) : null;
    if (!is_array($proofContent)
        || ($proofContent['type'] ?? null) !== 'group-meta'
        || ($proofContent['room'] ?? null) !== $room
        || ($proofContent['name'] ?? null) !== $name
        || ($proofContent['logoHash'] ?? null) !== hash('sha256', $logo)) {
        xg_error(403, 'bad_proof', 'proof content does not match this write');
    }
    $signer = $proof['pubkey'];
    if (!xg_rate_limit('meta:pub:' . $signer, 30, 60)) xg_error(429, 'rate_limited', 'too many meta updates from this device');
    /* Signature verification fails CLOSED here: the preview is
       non-core, and unauthenticated preview writes were the
       audit finding. */
    if (!function_exists('xg_verify_nostr_event')) xg_error(503, 'proof_unverifiable', 'signature verification is not available on this server');
    $verified = xg_verify_nostr_event($proof);
    if ($verified === null) xg_error(503, 'proof_unverifiable', 'signature verification is not available on this server');
    if ($verified !== true) xg_error(403, 'bad_proof', 'proof signature does not verify');
    /* Logo: magic-checked + normalised (audit #8). */
    $storedLogo = xg_normalize_logo_data_url($logo);
    if ($storedLogo === null) xg_error(400, 'bad_logo', 'logo must be a real jpeg/png/gif/webp image within the size limit');
    $pdo = xg_db();
    $hasPublisher = xg_table_has_column('group_meta', 'publisher_pubkey');
    $existing = null;
    try {
        $st = $pdo->prepare($hasPublisher
            ? 'SELECT room, publisher_pubkey FROM group_meta WHERE room = ? LIMIT 1'
            : 'SELECT room FROM group_meta WHERE room = ? LIMIT 1');
        $st->execute(array($room));
        $existing = $st->fetch() ?: null;
    } catch (PDOException $e) {
        xg_error(503, 'meta_unavailable', 'group meta storage is not available');
    }
    $st = $pdo->prepare('SELECT 1 FROM messages WHERE room = ? AND sender_pubkey = ? LIMIT 1');
    $st->execute(array($room, $signer));
    $isMember = (bool)$st->fetch();
    $isPrevPublisher = $existing !== null && $hasPublisher && ($existing['publisher_pubkey'] ?? null) === $signer;
    if (!$isMember && !$isPrevPublisher) {
        $st = $pdo->prepare('SELECT 1 FROM messages WHERE room = ? LIMIT 1');
        $st->execute(array($room));
        $roomHasMessages = (bool)$st->fetch();
        $claimed = $existing !== null && $hasPublisher && !empty($existing['publisher_pubkey']);
        if ($roomHasMessages || $claimed) {
            xg_error(403, 'not_member', 'only a known member of this group can publish its preview');
        }
        /* Bootstrap: first signed writer of a room with no server
           history claims the preview and becomes its publisher. */
    }
    if ($hasPublisher) {
        $st = $pdo->prepare('INSERT INTO group_meta (room, name, logo, updated_at, publisher_pubkey) VALUES (?, ?, ?, ?, ?) ON DUPLICATE KEY UPDATE name = VALUES(name), logo = VALUES(logo), updated_at = VALUES(updated_at), publisher_pubkey = VALUES(publisher_pubkey)');
        $st->execute(array($room, $name, ($storedLogo === '' ? null : $storedLogo), time(), $signer));
    } else {
        $st = $pdo->prepare('INSERT INTO group_meta (room, name, logo, updated_at) VALUES (?, ?, ?, ?) ON DUPLICATE KEY UPDATE name = VALUES(name), logo = VALUES(logo), updated_at = VALUES(updated_at)');
        $st->execute(array($room, $name, ($storedLogo === '' ? null : $storedLogo), time()));
    }
    xg_json(array('ok' => true, 'room' => $room));
}

/* ------------------------------------------------------------------ */
/* GET /api/groups/meta?room=... — read a group's live name/logo
   (the preview page's source). Public: it is exactly what an
   invite recipient sees. 404 when the group has never published
   its meta. Rate-limited generously (the app probes this).     */
/* ------------------------------------------------------------------ */
if ($method === 'GET' && $seg(0) === 'groups' && $seg(1) === 'meta' && $seg(2) === null) {
    $room = $_GET['room'] ?? null;
    if (!xg_valid_room($room) || xg_is_dm_room($room)) xg_error(400, 'bad_room', 'room is missing or invalid');
    if (!xg_rate_limit('meta:get:ip:' . xg_client_ip(), 300, 60)) xg_error(429, 'rate_limited', 'too many requests from this address');
    $pdo = xg_db();
    try {
        $st = $pdo->prepare('SELECT room, name, logo, updated_at FROM group_meta WHERE room = ? LIMIT 1');
        $st->execute(array($room));
        $row = $st->fetch();
    } catch (PDOException $e) {
        xg_error(404, 'not_found', 'no meta for this group yet');
    }
    if (!$row) xg_error(404, 'not_found', 'no meta for this group yet');
    xg_json(array('ok' => true, 'room' => $row['room'], 'name' => $row['name'], 'logo' => $row['logo'], 'updated_at' => (int)$row['updated_at']));
}

/* ------------------------------------------------------------------ */
/* GET /api/groups/logo?room=... — serve a group's logo image bytes
   (the og:image URL the preview page uses). The stored data URL
   is magic-byte checked before serving and the response carries
   nosniff + a sandbox CSP, so a stored logo can never be
   sniffed or executed as anything but an image (audit #8).
   404 when the group has no logo. Raw image, no JSON wrapper.  */
/* ------------------------------------------------------------------ */
if ($method === 'GET' && $seg(0) === 'groups' && $seg(1) === 'logo' && $seg(2) === null) {
    $room = $_GET['room'] ?? null;
    $logo404 = function () {
        http_response_code(404);
        header('Content-Type: text/plain; charset=utf-8');
        header('X-Content-Type-Options: nosniff');
        echo 'no logo for this group';
        exit;
    };
    if (!xg_valid_room($room) || xg_is_dm_room($room)) $logo404();
    if (!xg_rate_limit('logo:get:ip:' . xg_client_ip(), 300, 60)) {
        http_response_code(429);
        header('Content-Type: text/plain; charset=utf-8');
        header('X-Content-Type-Options: nosniff');
        echo 'rate limited';
        exit;
    }
    $pdo = xg_db();
    try {
        $st = $pdo->prepare('SELECT logo FROM group_meta WHERE room = ? LIMIT 1');
        $st->execute(array($room));
        $row = $st->fetch();
    } catch (PDOException $e) {
        $logo404();
    }
    $logo = ($row && is_string($row['logo'])) ? $row['logo'] : '';
    if ($logo === '' || preg_match('/^data:image\/(jpeg|png|gif|webp);base64,([A-Za-z0-9+\/=]+)$/', $logo, $m) !== 1) $logo404();
    $bin = base64_decode($m[2], true);
    if ($bin === false || $bin === '') $logo404();
    $mime = xg_image_magic_mime($bin);
    if ($mime === null || $mime !== 'image/' . $m[1]) $logo404();
    $ext = ($mime === 'image/jpeg') ? 'jpg' : substr($mime, 6);
    header('Content-Type: ' . $mime);
    header('Content-Length: ' . strlen($bin));
    header('Cache-Control: public, max-age=3600');
    header('X-Content-Type-Options: nosniff');
    header("Content-Security-Policy: default-src 'none'; sandbox");
    header('Content-Disposition: inline; filename="logo.' . $ext . '"');
    echo $bin;
    exit;
}

/* ------------------------------------------------------------------ */
/* Directory — resolve a member's 4-char code to their identity.
   POST   /api/directory {code, pubkey, name, country, proof}
   GET    /api/directory?code=XXXX
   DELETE /api/directory {proof} -> 403 directory_mandatory

   Discoverability is MANDATORY (21 Dec 2026, superseding the
   opt-in "let people find me" toggle): every identity MUST
   publish its directory row on creation/profile change and on
   open, and every published row (plus every active @username)
   is searchable by name/@username/code via GET /people/search.
   There is no opt-out: DELETE is rejected (never silently
   ignored — a client must not believe it unlisted itself while
   it is still searchable), a POST carrying findable:false is
   rejected the same way, and the only removal paths are
   account deletion (DELETE /auth/account, above) and the
   180-day stale-row cron for abandoned account-free
   identities. Clients must show the discoverability
   disclaimer instead of a toggle (web/discoverability/).

   "Add by code" needs code -> pubkey, so the app publishes a
   directory row for its own identity and anyone can look a code
   up to start a 1-to-1 chat. Writes are authenticated exactly
   like group-meta (audit #8 model): proof is a signed Nostr
   kind-1 event binding the write —
     tags:    [["c", "directory"]]
     content: JSON {"type":"directory","code":code,
                    "pubkey":pubkey,"name":name}
     created_at within 5 minutes of server time,
   and the signer pubkey must equal the pubkey field, so nobody
   can publish or move another identity's row. Signature
   verification fails CLOSED (503) when it is unavailable, same
   as group-meta: the directory is non-core, and an unverified
   code -> pubkey binding would be an impersonation vector.

   Two client shapes are accepted for the publish (both bind
   code+name to the signer; the stored row is identical):
   canonical top-level {code, pubkey, name, country, proof}
   with proof content {"type":"directory",...}, and the
   shipped native shape {proof, profile:{code, pubkey, name},
   findable:true} with proof content
   {"action":"directory-publish","code":...,"name":...}.
   Accepting both keeps mandatory publishing working on
   already-installed builds; new clients should send the
   canonical shape.

   Upsert rules: one row per code, one code per pubkey. A code
   owned by a DIFFERENT pubkey is 409 code_taken, never taken
   over; a pubkey publishing under a new code MOVES its row
   (the old code stops resolving). country is the one unsigned
   field (contract v1) — only the key holder can write their
   own row, so the worst case is a 5-minute proof replay
   restoring a previous country/name/code for that same key.

   The table is feature-detected (schema-directory.sql), so
   deploy order is flexible: before the import, GET answers
   404 and POST answers 503 directory_unavailable instead of
   erroring (DELETE still answers 403 directory_mandatory —
   the policy does not depend on storage). GET is public,
   exact-code only (no code, a partial code, or any list
   variant answers the same 404 — there is deliberately no
   endpoint that enumerates the directory) and returns ONLY
   code/pubkey/name/country/username — never updated_at or
   anything else. Rate limits (per-endpoint keys): writes
   10/min/IP, exact-code lookups 30/min/IP.                      */
/* ------------------------------------------------------------------ */

/* Shared directory proof check: shape, channel tag, freshness,
   content binding basics, and the BIP340 signature (fail
   closed). Returns array($signerPubkey, $proofContent); every
   failure exits via xg_error, mirroring the group-meta errors.
   Callers still bind the content to their exact write. */
function xg_directory_proof($proof) {
    if (!is_array($proof)) xg_error(403, 'proof_required', 'a signed proof is required');
    if (($proof['kind'] ?? null) !== 1 || !xg_valid_pubkey($proof['pubkey'] ?? '') || !xg_valid_hex64($proof['id'] ?? '') || !xg_valid_hex128($proof['sig'] ?? '')) {
        xg_error(403, 'bad_proof', 'proof event is malformed');
    }
    $proofCreated = $proof['created_at'] ?? null;
    if (!xg_proof_fresh($proofCreated)) xg_error(403, 'stale_proof', 'proof is not fresh');
    $proofChanOk = false;
    if (is_array($proof['tags'] ?? null)) {
        foreach ($proof['tags'] as $t) {
            if (!is_array($t)) continue;
            if (($t[0] ?? '') === 'c' && ($t[1] ?? '') === 'directory') $proofChanOk = true;
        }
    }
    if (!$proofChanOk) xg_error(403, 'bad_proof', 'proof tags do not bind the directory');
    $proofContent = (isset($proof['content']) && is_string($proof['content']) && strlen($proof['content']) <= 1024)
        ? json_decode($proof['content'], true) : null;
    /* Canonical content {"type":"directory","pubkey":signer,...}
       or shipped-native content {"action":"directory-publish"|
       "directory-remove",...} (no pubkey field — the verified
       signer IS the identity; a pubkey field, when present,
       must still equal the signer). Callers bind code/name to
       the exact write either way. */
    $proofAction = is_array($proofContent) ? ($proofContent['action'] ?? null) : null;
    $proofKindOk = is_array($proofContent)
        && (($proofContent['type'] ?? null) === 'directory'
            || $proofAction === 'directory-publish'
            || $proofAction === 'directory-remove');
    if (!$proofKindOk
        || (isset($proofContent['pubkey']) && $proofContent['pubkey'] !== $proof['pubkey'])
        || (($proofContent['type'] ?? null) === 'directory'
            && ($proofContent['pubkey'] ?? null) !== $proof['pubkey'])) {
        xg_error(403, 'bad_proof', 'proof content does not bind this identity');
    }
    if (!function_exists('xg_verify_nostr_event')) xg_error(503, 'proof_unverifiable', 'signature verification is not available on this server');
    $verified = xg_verify_nostr_event($proof);
    if ($verified === null) xg_error(503, 'proof_unverifiable', 'signature verification is not available on this server');
    if ($verified !== true) xg_error(403, 'bad_proof', 'proof signature does not verify');
    return array($proof['pubkey'], $proofContent);
}

if ($method === 'POST' && $seg(0) === 'directory' && $seg(1) === null) {
    $body = xg_input();
    if (!xg_rate_limit('directory:write:ip:' . xg_client_ip(), 10, 60)) xg_error(429, 'rate_limited', 'too many directory writes from this address');
    /* Mandatory discoverability: an explicit opt-out attempt
       is rejected, never stored or silently ignored. */
    if (isset($body['findable']) && $body['findable'] === false) {
        xg_error(403, 'directory_mandatory', 'profiles are searchable by name, @username and code; there is no opt-out — delete the account to be removed');
    }
    /* Shipped-native shape: fields nested under profile{}.
       Top-level fields win when both are sent. */
    if (isset($body['profile']) && is_array($body['profile'])) {
        foreach (array('code', 'pubkey', 'name', 'country') as $f) {
            if (!isset($body[$f]) && isset($body['profile'][$f])) $body[$f] = $body['profile'][$f];
        }
        if (isset($body['profile']['findable']) && $body['profile']['findable'] === false) {
            xg_error(403, 'directory_mandatory', 'profiles are searchable by name, @username and code; there is no opt-out — delete the account to be removed');
        }
    }
    $code = $body['code'] ?? null;
    if (!is_string($code) || preg_match('/^[0-9A-Z]{4}$/', $code) !== 1 || xg_code_is_rude($code)) xg_error(400, 'bad_code', 'code must be 4 uppercase letters/digits');
    $pubkey = $body['pubkey'] ?? null;
    if (!xg_valid_pubkey($pubkey)) xg_error(400, 'bad_pubkey', 'pubkey must be 64 hex characters');
    $rawName = $body['name'] ?? null;
    if (!is_string($rawName)) xg_error(400, 'bad_name', 'name is missing');
    $name = trim((string)preg_replace('/[\x00-\x1F\x7F]/u', '', $rawName));
    $nameLen = function_exists('mb_strlen') ? mb_strlen($name, 'UTF-8') : strlen($name);
    if ($nameLen > 30) xg_error(400, 'bad_name', 'name must be at most 30 characters');
    $country = $body['country'] ?? '';
    if ($country === null) $country = '';
    if (!is_string($country) || ($country !== '' && preg_match('/^[A-Za-z]{2}$/', $country) !== 1)) {
        xg_error(400, 'bad_country', 'country must be 2 letters or empty');
    }
    $country = strtoupper($country);
    /* Proof must bind this exact code/pubkey/name; the signer
       must be the pubkey being published (checked inside the
       helper against the content, here against the body). The
       signed name may be the name as sent or its sanitised
       form — the stored value is always the sanitised one. */
    list($signer, $proofContent) = xg_directory_proof($body['proof'] ?? null);
    if ($signer !== $pubkey
        || (isset($proofContent['action']) && $proofContent['action'] !== 'directory-publish')
        || (isset($proofContent['findable']) && $proofContent['findable'] === false)
        || ($proofContent['code'] ?? null) !== $code
        || (($proofContent['name'] ?? null) !== $rawName && ($proofContent['name'] ?? null) !== $name)
        || (isset($proofContent['country']) && (!is_string($proofContent['country']) || strtoupper($proofContent['country']) !== $country))) {
        xg_error(403, 'bad_proof', 'proof content does not match this write');
    }
    if (!xg_table_exists('directory')) xg_error(503, 'directory_unavailable', 'directory storage is not available');
    $pdo = xg_db();
    try {
        $pdo->beginTransaction();
        $st = $pdo->prepare('SELECT code, pubkey FROM directory WHERE code = ? OR pubkey = ? FOR UPDATE');
        $st->execute(array($code, $pubkey));
        $codeOwner = null;
        $myRow = null;
        foreach ($st->fetchAll() as $r) {
            if ($r['code'] === $code) $codeOwner = $r;
            if ($r['pubkey'] === $pubkey) $myRow = $r;
        }
        if ($codeOwner !== null && $codeOwner['pubkey'] !== $pubkey) {
            $pdo->rollBack();
            xg_error(409, 'code_taken', 'that code belongs to a different identity');
        }
        if ($myRow !== null && $myRow['code'] !== $code) {
            /* This identity moved to a new code: its old code
               stops resolving. */
            $st = $pdo->prepare('DELETE FROM directory WHERE pubkey = ?');
            $st->execute(array($pubkey));
        }
        $st = $pdo->prepare('INSERT INTO directory (code, pubkey, name, country, updated_at) VALUES (?, ?, ?, ?, ?) ON DUPLICATE KEY UPDATE pubkey = VALUES(pubkey), name = VALUES(name), country = VALUES(country), updated_at = VALUES(updated_at)');
        $st->execute(array($code, $pubkey, $name, $country, time()));
        $pdo->commit();
    } catch (PDOException $e) {
        try { if ($pdo->inTransaction()) $pdo->rollBack(); } catch (Exception $e2) {}
        /* A concurrent claim of the same code loses on the
           primary/unique key — that is a conflict, not a 500. */
        if ((string)$e->getCode() === '23000') xg_error(409, 'code_taken', 'that code belongs to a different identity');
        error_log('x-group api: directory publish failed: ' . $e->getMessage());
        xg_error(500, 'store_failed', 'could not store the directory entry');
    }
    xg_json(array('ok' => true, 'code' => $code, 'pubkey' => $pubkey, 'name' => $name, 'country' => $country));
}

if ($method === 'GET' && $seg(0) === 'directory' && $seg(1) === null) {
    if (!xg_rate_limit('directory:get:ip:' . xg_client_ip(), 30, 60)) xg_error(429, 'rate_limited', 'too many directory lookups from this address');
    $code = $_GET['code'] ?? null;
    /* A malformed code resolves to nothing, same as an unknown
       one: 404 either way, no distinction to probe. Codes are
       exact uppercase — the client uppercases what was typed. */
    if (!is_string($code) || preg_match('/^[0-9A-Z]{4}$/', $code) !== 1) xg_error(404, 'not_found', 'no directory entry for that code');
    if (!xg_table_exists('directory')) xg_error(404, 'not_found', 'no directory entry for that code');
    $pdo = xg_db();
    try {
        $st = $pdo->prepare('SELECT code, pubkey, name, country FROM directory WHERE code = ? LIMIT 1');
        $st->execute(array($code));
        $row = $st->fetch();
    } catch (PDOException $e) {
        xg_error(404, 'not_found', 'no directory entry for that code');
    }
    if (!$row) xg_error(404, 'not_found', 'no directory entry for that code');
    /* Enrich with the active @username when there is one (public
       identifier, same as /usernames/lookup). Absent table/row
       answers null — the code lookup never fails for it. */
    $username = null;
    if (xg_table_exists('usernames')) {
        try {
            $st = $pdo->prepare('SELECT username FROM usernames WHERE pubkey = ? AND held_until IS NULL LIMIT 1');
            $st->execute(array($row['pubkey']));
            $uRow = $st->fetch() ?: null;
            if ($uRow !== null && is_string($uRow['username']) && $uRow['username'] !== '') $username = $uRow['username'];
        } catch (PDOException $e) { $username = null; }
    }
    xg_json(array(
        'ok' => true,
        'code' => (string)$row['code'],
        'pubkey' => (string)$row['pubkey'],
        'name' => (string)$row['name'],
        'country' => (string)($row['country'] ?? ''),
        'username' => $username,
    ));
}

if ($method === 'DELETE' && $seg(0) === 'directory' && $seg(1) === null) {
    $body = xg_input();
    if (!xg_rate_limit('directory:write:ip:' . xg_client_ip(), 10, 60)) xg_error(429, 'rate_limited', 'too many directory writes from this address');
    /* Mandatory discoverability (21 Dec 2026): unpublishing is
       REJECTED, not ignored — answering ok while the row stays
       searchable would let a client show "not findable" for a
       profile anyone can still find. The signed proof is still
       verified first (same format as publish, including the
       shipped-native directory-remove content), so the 403 is
       only ever handed to the identity owner and this route
       cannot be used as an unauthenticated oracle. Removal is
       account deletion (DELETE /auth/account deletes the row
       for the bound pubkey) or the 180-day stale-row cron. */
    list($signer, $proofContent) = xg_directory_proof($body['proof'] ?? null);
    if (isset($proofContent['code']) && (!is_string($proofContent['code']) || preg_match('/^[0-9A-Z]{4}$/', $proofContent['code']) !== 1)) {
        xg_error(403, 'bad_proof', 'proof content does not match this write');
    }
    if (isset($proofContent['name']) && !is_string($proofContent['name'])) {
        xg_error(403, 'bad_proof', 'proof content does not match this write');
    }
    xg_error(403, 'directory_mandatory', 'profiles are searchable by name, @username and code; there is no opt-out — delete the account to be removed');
}

/* ------------------------------------------------------------------ */
/* People search — Instagram-style profile search for Home.
   GET /api/people/search?q=<name|@username|code>

   Mandatory-discoverability model (21 Dec 2026, superseding
   the opt-in directory): EVERY directory row and EVERY active
   @username is searchable — by display name (contains), by
   @username (prefix; exact first), and by exact 4-char code.
   A username-only identity with no directory row yet (older
   build that never published) is still found by @username,
   with name/code/country null until it publishes. There is
   no opt-out and no way to be unlisted while the identity
   exists (see the directory block above).

   Search-only, anti-enumeration by construction:
   - This is the ONLY people endpoint. GET /people, /people/
     list, /directory/list and friends answer the same 404 as
     any unknown route (explicit guard below, so a future
     staged module cannot accidentally add a list route);
     GET /directory without an exact code is a 404 too.
   - Minimum query XG_PEOPLE_SEARCH_MIN (3) characters after
     trimming a leading '@'; shorter/longer-than-30 queries
     answer an empty list, indistinguishable from no match.
     Exact @username (>= 3) and exact code (4) still resolve.
   - Codes match EXACTLY only — no code-prefix search, so the
     4-char code space cannot be walked 3 chars at a time.
   - @usernames match by prefix only (no substring harvest);
     display names match by contains (surname search works).
   - At most XG_PEOPLE_SEARCH_CAP (10) people per answer,
     exact identifier first, then name-prefix, username-
     prefix, name-contains; no pagination, no total count.
   - Layered rate limits (all must pass): 30/min/IP overall,
     200/hour/IP sustained, 10/min/IP for repeats of the same
     normalized query, 20/min/IP per 2-char query prefix
     (walking aaa/aab/aac... trips one bucket), and 12/min/IP
     for minimum-length (broadest) queries. Query text enters
     rate keys only as a SHA-256 hash (xg_rate_limit HMACs
     keys again before storage), never raw.

   Returns {ok:true, people:[{pubkey,name,username,code,
   country}]} — public profile fields only, never updated_at,
   prev_pubkey, held_until or anything account-shaped. LIKE
   wildcards in q are escaped (ESCAPE '!'), so % and _ are
   literal. Feature-detected tables: with only one of
   directory/usernames imported, the half that can answer
   does; with neither, 503 people_search_unavailable —
   older servers 404 this route and the client degrades to
   local people + the exact-identifier endpoints.              */
/* ------------------------------------------------------------------ */
if ($seg(0) === 'people' && !($method === 'GET' && $seg(1) === 'search' && $seg(2) === null)) {
    /* No list endpoint, ever — same indistinguishable 404. */
    xg_error(404, 'not_found', 'unknown endpoint');
}
if ($seg(0) === 'directory' && $seg(1) !== null) {
    xg_error(404, 'not_found', 'unknown endpoint');
}
if ($method === 'GET' && $seg(0) === 'people' && $seg(1) === 'search' && $seg(2) === null) {
    $ip = xg_client_ip();
    if (!xg_rate_limit('people:search:ip:' . $ip, 30, 60)) xg_error(429, 'rate_limited', 'too many people searches from this address');
    $qRaw = $_GET['q'] ?? null;
    $q = is_string($qRaw) ? trim((string)preg_replace('/\s+/u', ' ', $qRaw)) : '';
    $bare = ltrim($q, '@');
    $bareLen = function_exists('mb_strlen') ? mb_strlen($bare, 'UTF-8') : strlen($bare);
    if ($bareLen < XG_PEOPLE_SEARCH_MIN || $bareLen > XG_PEOPLE_SEARCH_MAX_Q) {
        xg_json(array('ok' => true, 'people' => array()));
    }
    /* Anti-enumeration buckets keyed by IP + query pattern.
       Normalization (lowercase, collapsed spaces, no leading
       '@') means case/@ variants of one probe share a bucket. */
    $norm = function_exists('mb_strtolower') ? mb_strtolower($bare, 'UTF-8') : strtolower($bare);
    if (!xg_rate_limit('people:search:hour:' . $ip, 200, 3600)) xg_error(429, 'rate_limited', 'too many people searches from this address');
    if (!xg_rate_limit('people:search:q:' . $ip . ':' . hash('sha256', $norm), 10, 60)) xg_error(429, 'rate_limited', 'too many people searches from this address');
    $prefix2 = function_exists('mb_substr') ? mb_substr($norm, 0, 2, 'UTF-8') : substr($norm, 0, 2);
    if (!xg_rate_limit('people:search:p2:' . $ip . ':' . hash('sha256', $prefix2), 20, 60)) xg_error(429, 'rate_limited', 'too many people searches from this address');
    if ($bareLen === XG_PEOPLE_SEARCH_MIN
        && !xg_rate_limit('people:search:min:' . $ip, 12, 60)) {
        xg_error(429, 'rate_limited', 'too many people searches from this address');
    }
    $hasDirectory = xg_table_exists('directory');
    $hasUsernames = xg_table_exists('usernames');
    if (!$hasDirectory && !$hasUsernames) xg_error(503, 'people_search_unavailable', 'people search is not available on this server yet');
    $pdo = xg_db();
    $people = array();   /* pubkey -> array(rank, person) */
    $addPerson = function ($rank, $person) use (&$people) {
        $pk = $person['pubkey'];
        if (!isset($people[$pk]) || $rank < $people[$pk][0]) {
            /* Keep the richer row on a tie (directory fields
               beat a username-only row for the same person). */
            if (isset($people[$pk]) && $rank === $people[$pk][0]
                && $people[$pk][1]['code'] !== null && $person['code'] === null) {
                return;
            }
            $people[$pk] = array($rank, $person);
        }
    };
    try {
        /* Exact @username: every active username, published or
           not — mandatory discoverability. */
        if ($hasUsernames) {
            $u = xg_username_normalize($bare);
            if ($u !== null && xg_username_format_ok($u) && !xg_username_is_reserved($u)) {
                $st = $pdo->prepare('SELECT username, pubkey FROM usernames WHERE username = ? AND held_until IS NULL LIMIT 1');
                $st->execute(array($u));
                $row = $st->fetch() ?: null;
                if ($row !== null && xg_valid_pubkey($row['pubkey'] ?? '')) {
                    $person = array('pubkey' => (string)$row['pubkey'], 'name' => null,
                        'username' => (string)$row['username'], 'code' => null, 'country' => '');
                    if ($hasDirectory) {
                        $st = $pdo->prepare('SELECT code, name, country FROM directory WHERE pubkey = ? LIMIT 1');
                        $st->execute(array($row['pubkey']));
                        $dir = $st->fetch() ?: null;
                        if ($dir !== null) {
                            $person['code'] = (string)$dir['code'];
                            $person['name'] = ($dir['name'] !== '') ? (string)$dir['name'] : null;
                            $person['country'] = (string)($dir['country'] ?? '');
                        }
                    }
                    $addPerson(0, $person);
                }
            }
        }
        $like = str_replace(array('!', '%', '_'), array('!!', '!%', '!_'), $q);
        $likeBare = str_replace(array('!', '%', '_'), array('!!', '!%', '!_'), $bare);
        $codeQ = strtoupper($bare);
        if (preg_match('/^[0-9A-Z]{4}$/', $codeQ) !== 1) $codeQ = '';
        /* Directory half: name contains, exact code, and the
           joined @username by prefix — every published row. */
        if ($hasDirectory) {
            $usernameSelect = $hasUsernames ? 'u.username AS username' : 'NULL AS username';
            $usernameJoin = $hasUsernames
                ? ' LEFT JOIN usernames u ON u.pubkey = d.pubkey AND u.held_until IS NULL' : '';
            $usernameWhere = $hasUsernames ? " OR u.username LIKE ? ESCAPE '!'" : '';
            $sql = 'SELECT d.code, d.pubkey, d.name, d.country, ' . $usernameSelect
                . ' FROM directory d' . $usernameJoin
                . " WHERE (d.name LIKE ? ESCAPE '!' OR d.code = ?" . $usernameWhere . ')'
                . " ORDER BY (d.code = ?) DESC, (d.name LIKE ? ESCAPE '!') DESC, d.name ASC, d.code ASC LIMIT " . XG_PEOPLE_SEARCH_CAP;
            $params = array('%' . $like . '%', $codeQ);
            if ($hasUsernames) $params[] = $likeBare . '%';
            $params[] = $codeQ;
            $params[] = $like . '%';
            $st = $pdo->prepare($sql);
            $st->execute($params);
            foreach ($st->fetchAll() as $r) {
                if (!xg_valid_pubkey($r['pubkey'] ?? '')) continue;
                $uname = (isset($r['username']) && $r['username'] !== null && $r['username'] !== '')
                    ? (string)$r['username'] : null;
                $rank = 4;
                if ($codeQ !== '' && (string)$r['code'] === $codeQ) $rank = 1;
                elseif ($r['name'] !== '' && stripos((string)$r['name'], $q) === 0) $rank = 2;
                elseif ($uname !== null && stripos($uname, $bare) === 0) $rank = 3;
                $addPerson($rank, array(
                    'pubkey' => (string)$r['pubkey'],
                    'name' => ($r['name'] !== '') ? (string)$r['name'] : null,
                    'username' => $uname,
                    'code' => (string)$r['code'],
                    'country' => (string)($r['country'] ?? ''),
                ));
            }
        }
        /* Username half: EVERY active @username by prefix,
           including identities with no directory row yet
           (name/code/country stay null until they publish —
           publish is mandatory, so this is a legacy-build
           bridge, not an opt-out). */
        if ($hasUsernames) {
            $dirSelect = $hasDirectory
                ? 'd.code AS code, d.name AS name, d.country AS country'
                : 'NULL AS code, NULL AS name, NULL AS country';
            $dirJoin = $hasDirectory
                ? ' LEFT JOIN directory d ON d.pubkey = u.pubkey' : '';
            $sql = 'SELECT u.username, u.pubkey, ' . $dirSelect
                . ' FROM usernames u' . $dirJoin
                . " WHERE u.held_until IS NULL AND u.username LIKE ? ESCAPE '!'"
                . ' ORDER BY u.username ASC LIMIT ' . XG_PEOPLE_SEARCH_CAP;
            $st = $pdo->prepare($sql);
            $st->execute(array($likeBare . '%'));
            foreach ($st->fetchAll() as $r) {
                if (!xg_valid_pubkey($r['pubkey'] ?? '')) continue;
                $addPerson(3, array(
                    'pubkey' => (string)$r['pubkey'],
                    'name' => (isset($r['name']) && $r['name'] !== null && $r['name'] !== '')
                        ? (string)$r['name'] : null,
                    'username' => (string)$r['username'],
                    'code' => (isset($r['code']) && $r['code'] !== null && $r['code'] !== '')
                        ? (string)$r['code'] : null,
                    'country' => (isset($r['country']) && $r['country'] !== null)
                        ? (string)$r['country'] : '',
                ));
            }
        }
    } catch (PDOException $e) {
        xg_error(503, 'people_search_unavailable', 'people search is not available on this server yet');
    }
    $ranked = array_values($people);
    usort($ranked, function ($a, $b) {
        if ($a[0] !== $b[0]) return $a[0] < $b[0] ? -1 : 1;
        $an = strtolower((string)($a[1]['name'] ?? $a[1]['username'] ?? ''));
        $bn = strtolower((string)($b[1]['name'] ?? $b[1]['username'] ?? ''));
        return strcmp($an, $bn);
    });
    $out = array();
    foreach ($ranked as $entry) {
        $out[] = $entry[1];
        if (count($out) >= XG_PEOPLE_SEARCH_CAP) break;
    }
    xg_json(array('ok' => true, 'people' => $out));
}

/* ------------------------------------------------------------------ */
/* Usernames — one unique @name per device pubkey.
   GET  /api/usernames/check?u=<name>
        -> 200 {ok, username, available, reason}
           reason: null | 'taken' | 'reserved' | 'invalid' | 'held'
   POST /api/usernames/check {usernames:[<=20]}
        -> 200 {ok, results:{<as sent>:{available, reason}}}
   POST /api/usernames/claim   {username, proof}
        -> 201 {ok, username, pubkey} (200 if already yours)
   POST /api/usernames/change  {username:<new>, proof}
        -> 200 {ok, username:<new>, previousUsername, heldUntil}
   POST /api/usernames/release {username, proof}
        -> 200 {ok, username, heldUntil}
   GET  /api/usernames/lookup?u=<name>
        -> 200 {ok, username, pubkey, code, name} | 404
   GET  /api/usernames/mine?pubkey=<64hex>
        -> 200 {ok, username:<name|null>}

   Rules: 3-20 chars, lowercase a-z 0-9 . _ only, no leading/
   trailing dot, no consecutive dots, at least one letter/digit.
   Input is normalised (trim + lowercase) before every check, so
   "Alice" and "alice" are the same name and only the lowercase
   form is ever stored. Reserved names (xg_username_reserved)
   are refused as 'reserved': the list itself, any name whose
   separators-stripped form is on the list (x.group, x_group,
   a_dmin), any name with a strong impersonation token as a
   dot/underscore segment (official.team, xgroup_support), and
   any name containing "xgroup". It is deliberately NOT a
   substring blocklist beyond that (admin123, supportive stay
   claimable): a username binds a name to a key, it is not a
   trust badge, and display-name impersonation remains possible
   exactly as before.

   Ownership: the usernames table (schema-usernames.sql) holds
   one row per name — active (pubkey = owner, held_until NULL)
   or held (pubkey NULL, prev_pubkey = previous owner,
   held_until = end of the 7-day hold). A released or
   changed-away name is 'held' for everyone except its previous
   owner, who may reclaim it during the hold; once the hold
   expires anyone may claim it and the row is reused. One
   ACTIVE name per pubkey is a database UNIQUE KEY on pubkey
   (held rows are NULL there), so racing claims cannot both
   win: the loser gets 409 'taken' (or 'already_have_username'
   with currentUsername when the same pubkey raced itself).
   Claim/change run in one transaction with the target and
   own rows locked FOR UPDATE; change holds the old name and
   activates the new one atomically, so a failed change never
   strands the member nameless.

   Write auth is the group-meta/directory model: proof is a
   signed Nostr kind-1 event whose content is JSON binding the
   write —
     claim:   {"action":"username-claim","username":name,"ts":s}
     change:  {"action":"username-change","username":old,
               "newUsername":new,"ts":s}
     release: {"action":"username-release","username":name,"ts":s}
   ts is unix seconds (milliseconds tolerated) within
   XG_USERNAME_PROOF_FRESH_SECONDS of server time; the signer
   pubkey IS the owner (there is no pubkey body field to spoof).
   No tags are required. Signature + recomputed id are verified
   via schnorr.php and fail CLOSED (503 proof_unverifiable)
   when verification is unavailable — an unverified name->key
   binding would be an impersonation vector. Worst case for a
   captured proof is a replay inside its 10-minute window
   restoring the SIGNER's own previous state; it can never
   move a name to a different key.

   The table is feature-detected: before schema-usernames.sql
   is imported, every /usernames/* endpoint answers
   503 {ok:false,error:'usernames_unavailable'} — check never
   answers a false green — and /health reports
   usernames:false. Rate limits (per-endpoint keys): check
   300/min/IP, batch check 60/min/IP, lookup/mine 120/min/IP,
   writes 10/min/IP + 10/min/signer-pubkey. Availability is
   public by design (that is what a check is); the limits
   bound enumeration, they do not prevent it.                  */
/* ------------------------------------------------------------------ */

/* Normalise a candidate username: trim + lowercase. Returns
   null for non-strings. Byte-safe: non-ASCII bytes survive
   strtolower and then fail the format check as 'invalid'. */
function xg_username_normalize($v) {
    if (!is_string($v)) return null;
    return strtolower(trim($v));
}

/* Format only (not reserved, not taken): 3-20 chars of
   [a-z0-9._], dots only between non-dot runs (which is exactly
   no leading/trailing/consecutive dots), at least one
   letter or digit (so "___" and "_._" are invalid). */
function xg_username_format_ok($u) {
    if (!is_string($u)) return false;
    $len = strlen($u);
    if ($len < 3 || $len > 20) return false;
    if (preg_match('/^[a-z0-9_]+(\.[a-z0-9_]+)*$/', $u) !== 1) return false;
    if (preg_match('/[a-z0-9]/', $u) !== 1) return false;
    return true;
}

/* The reserved list. Sensible, documented, impersonation- and
   route-focused: brand/official roles, support/security
   channels, auth/settings/profile routes, app nouns a member
   could mistake for the app itself, and placeholder identities
   (null/undefined/anonymous/guest/...). Country or place names
   are NOT reserved. Names under 3 chars (dm, me, x) can never
   pass the format check anyway; they are listed so the segment
   and stripped-form rules below stay obvious. */
function xg_username_reserved_list() {
    return array(
        'admin', 'administrator', 'xgroup', 'xgroups', 'support',
        'help', 'official', 'system', 'root', 'mod', 'moderator',
        'moderators', 'staff', 'team', 'security', 'abuse',
        'postmaster', 'webmaster', 'info', 'contact', 'api',
        'www', 'app', 'login', 'signup', 'signin', 'register',
        'settings', 'profile', 'group', 'groups', 'chat', 'chats',
        'dm', 'saved', 'everyone', 'all', 'null', 'undefined',
        'anonymous', 'guest', 'user', 'users', 'owner', 'founder',
        'ceo', 'account', 'accounts', 'auth', 'password',
        'username', 'usernames', 'directory', 'codes', 'message',
        'messages', 'push', 'vapid', 'unfurl', 'cron', 'health',
        'topic', 'topics', 'channel', 'channels', 'member',
        'members', 'verified', 'verify', 'billing', 'privacy',
        'terms', 'legal', 'safety', 'report', 'reports', 'spam',
        'bot', 'bots', 'server', 'meta', 'nostr', 'relay',
        'invite', 'join', 'search', 'explore', 'home', 'about',
        'news', 'hello', 'welcome', 'notification',
        'notifications', 'inbox', 'archive', 'blocked', 'deleted',
        'nobody', 'someone', 'self', 'you', 'me', 'x',
    );
}

/* Reserved test for a format-valid, normalised name: exact
   list hit, separators-stripped list hit (x.group -> xgroup,
   a_dmin -> admin, _admin -> admin), a strong impersonation
   token as a dot/underscore segment (official.team,
   xgroup_support, the.admin), or "xgroup" anywhere
   (officialxgroup). Ordinary words that merely contain a
   reserved string (supportive, admin123, rootbeer) pass. */
function xg_username_is_reserved($u) {
    static $set = null;
    if ($set === null) $set = array_flip(xg_username_reserved_list());
    if (isset($set[$u])) return true;
    $stripped = str_replace(array('.', '_'), '', $u);
    if (isset($set[$stripped])) return true;
    if (strpos($u, 'xgroup') !== false) return true;
    static $strong = null;
    if ($strong === null) {
        $strong = array_flip(array(
            'admin', 'administrator', 'xgroup', 'xgroups',
            'support', 'official', 'system', 'moderator',
            'moderators', 'staff', 'security', 'abuse',
            'postmaster', 'webmaster', 'everyone', 'anonymous',
            'owner', 'founder', 'verified',
        ));
    }
    foreach (preg_split('/[._]/', $u) as $segment) {
        if ($segment !== '' && isset($strong[$segment])) return true;
    }
    return false;
}

/* Availability verdict for a normalised name and its table row
   (or null): array($available, $reason). Format and reserved
   are decided without the table; an active row is 'taken', an
   unexpired hold is 'held', an expired hold is available. */
function xg_username_verdict($u, $row, $now) {
    if (!xg_username_format_ok($u)) return array(false, 'invalid');
    if (xg_username_is_reserved($u)) return array(false, 'reserved');
    if ($row === null) return array(true, null);
    $heldUntil = isset($row['held_until']) && $row['held_until'] !== null
        ? (int)$row['held_until'] : null;
    if ($heldUntil === null) return array(false, 'taken');
    if ($heldUntil > $now) return array(false, 'held');
    return array(true, null);
}

/* Every /usernames/* endpoint fails the same honest way before
   schema-usernames.sql is imported: 503, never a false green. */
function xg_usernames_ready_or_503() {
    if (!xg_table_exists('usernames')) {
        xg_error(503, 'usernames_unavailable', 'usernames are not available on this server yet');
    }
}

/* /health capability probe. Unlike xg_table_exists (which goes
   through xg_db and exits 500 when the DB is unreachable), this
   must never break /health's liveness answer: no config, bad
   config, DB down and table absent all simply report false. */
function xg_usernames_health_flag() {
    /* Cache the probe for 60s when APCu is available: /health
       is unauthenticated and should not open a fresh DB
       connection on every hit. (No temp-file cache: shared
       /tmp + predictable name is a symlink hazard.) */
    if (function_exists('apcu_fetch') && function_exists('apcu_store')) {
        $hit = false;
        $cached = apcu_fetch('xg_health_usernames', $hit);
        if ($hit) return (bool)$cached;
        $result = xg_usernames_health_probe();
        apcu_store('xg_health_usernames', $result ? 1 : 0, 60);
        return $result;
    }
    return xg_usernames_health_probe();
}

function xg_usernames_health_probe() {
    try {
        /* Shared once-per-request loader — never a second
           require of config.php (see xg_config_try in lib.php). */
        $c = xg_config_try();
        if (!is_array($c)
            || !isset($c['db_host'], $c['db_name'], $c['db_user'], $c['db_pass'])
            || !is_string($c['db_host']) || !is_string($c['db_name'])
            || !is_string($c['db_user']) || !is_string($c['db_pass'])) {
            return false;
        }
        $pdo = new PDO(
            'mysql:host=' . $c['db_host'] . ';dbname=' . $c['db_name'] . ';charset=utf8mb4',
            $c['db_user'], $c['db_pass'],
            array(
                PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,
                PDO::ATTR_TIMEOUT => 2,
            )
        );
        $st = $pdo->prepare('SELECT 1 FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? LIMIT 1');
        $st->execute(array('usernames'));
        return (bool)$st->fetch();
    } catch (Throwable $e) {
        return false;
    }
}

/* Error with extra contract fields (currentUsername, heldUntil)
   alongside the usual {ok:false,error,message} shape. */
function xg_username_error($status, $code, $msg, $extra = array()) {
    xg_json(array_merge(
        array('ok' => false, 'error' => $code, 'message' => $msg),
        $extra
    ), $status);
}

/* Shared username proof check: shape, signer rate limit,
   content action + ts freshness, and the BIP340 signature
   (fail closed), mirroring xg_directory_proof. Returns
   array($signerPubkey, $proofContent); callers still bind the
   content names to their exact write. */
function xg_username_proof($proof, $action) {
    if (!is_array($proof)) xg_error(403, 'proof_required', 'a signed proof is required');
    if (($proof['kind'] ?? null) !== 1 || !xg_valid_pubkey($proof['pubkey'] ?? '') || !xg_valid_hex64($proof['id'] ?? '') || !xg_valid_hex128($proof['sig'] ?? '')
        || !is_int($proof['created_at'] ?? null) || !is_array($proof['tags'] ?? null)) {
        xg_error(403, 'bad_proof', 'proof event is malformed');
    }
    /* The signed event itself must be fresh and channel-bound
       (the client signs tags [["c","username"]] with a current
       created_at), not only the ts inside its content — so a
       proof cannot be lifted from another context. */
    if (abs(time() - $proof['created_at']) > XG_USERNAME_PROOF_FRESH_SECONDS) {
        xg_error(403, 'stale_proof', 'proof is not fresh');
    }
    $proofChanOk = false;
    foreach ($proof['tags'] as $t) {
        if (is_array($t) && ($t[0] ?? '') === 'c' && ($t[1] ?? '') === 'username') $proofChanOk = true;
    }
    if (!$proofChanOk) xg_error(403, 'bad_proof', 'proof tags do not bind this write');
    $signer = $proof['pubkey'];
    if (!xg_rate_limit('usernames:write:pub:' . $signer, 10, 60)) {
        xg_error(429, 'rate_limited', 'too many username changes from this device');
    }
    $proofContent = (isset($proof['content']) && is_string($proof['content']) && strlen($proof['content']) <= 1024)
        ? json_decode($proof['content'], true) : null;
    if (!is_array($proofContent) || ($proofContent['action'] ?? null) !== $action) {
        xg_error(403, 'bad_proof', 'proof content does not bind this write');
    }
    $ts = $proofContent['ts'] ?? null;
    if (is_float($ts) && floor($ts) === $ts) $ts = (int)$ts;
    if (!is_int($ts)) xg_error(403, 'bad_proof', 'proof content does not bind this write');
    if ($ts > 4102444800) $ts = intdiv($ts, 1000); /* milliseconds tolerated */
    if (abs(time() - $ts) > XG_USERNAME_PROOF_FRESH_SECONDS) {
        xg_error(403, 'stale_proof', 'proof is not fresh');
    }
    if (!function_exists('xg_verify_nostr_event')) xg_error(503, 'proof_unverifiable', 'signature verification is not available on this server');
    $verified = xg_verify_nostr_event($proof);
    if ($verified === null) xg_error(503, 'proof_unverifiable', 'signature verification is not available on this server');
    if ($verified !== true) xg_error(403, 'bad_proof', 'proof signature does not verify');
    return array($signer, $proofContent);
}

/* A racing claim/change lost on a unique key (or deadlocked):
   the transaction is already rolled back, so classify from
   what is actually stored now and answer the contract error.
   Always exits. */
function xg_username_race_response($pdo, $username, $signer, $isClaim) {
    $target = null; $own = null;
    try {
        $st = $pdo->prepare('SELECT username, pubkey, prev_pubkey, held_until FROM usernames WHERE username = ? OR pubkey = ?');
        $st->execute(array($username, $signer));
        foreach ($st->fetchAll() as $r) {
            if ($r['username'] === $username) $target = $r;
            if ($r['pubkey'] === $signer) $own = $r;
        }
    } catch (PDOException $e) { /* fall through to generic taken */ }
    if ($own !== null && $own['username'] === $username) {
        /* The same signer won the race with the same name:
           this request is the idempotent repeat. */
        xg_json(array('ok' => true, 'username' => $username, 'pubkey' => $signer));
    }
    if ($isClaim && $own !== null) {
        xg_username_error(409, 'already_have_username', 'this device already has a username',
            array('currentUsername' => (string)$own['username']));
    }
    if ($target !== null && $target['held_until'] !== null
        && (int)$target['held_until'] > time()
        && $target['prev_pubkey'] !== $signer) {
        xg_username_error(409, 'held', 'that username is held for its previous owner',
            array('heldUntil' => (int)$target['held_until']));
    }
    xg_error(409, 'taken', 'that username is taken');
}

if ($method === 'GET' && $seg(0) === 'usernames' && $seg(1) === 'check' && $seg(2) === null) {
    if (!xg_rate_limit('usernames:check:ip:' . xg_client_ip(), 300, 60)) xg_error(429, 'rate_limited', 'too many username checks from this address');
    xg_usernames_ready_or_503();
    $u = xg_username_normalize($_GET['u'] ?? null);
    if ($u === null) $u = '';
    $row = null;
    if (xg_username_format_ok($u) && !xg_username_is_reserved($u)) {
        try {
            $st = xg_db()->prepare('SELECT username, pubkey, prev_pubkey, held_until FROM usernames WHERE username = ? LIMIT 1');
            $st->execute(array($u));
            $row = $st->fetch() ?: null;
        } catch (PDOException $e) {
            xg_error(503, 'usernames_unavailable', 'usernames are not available on this server yet');
        }
    }
    list($available, $reason) = xg_username_verdict($u, $row, time());
    xg_json(array(
        'ok' => true,
        'username' => $u,
        'available' => $available,
        'reason' => $reason,
    ));
}

if ($method === 'POST' && $seg(0) === 'usernames' && $seg(1) === 'check' && $seg(2) === null) {
    $body = xg_input();
    if (!xg_rate_limit('usernames:checkbatch:ip:' . xg_client_ip(), 60, 60)) xg_error(429, 'rate_limited', 'too many username checks from this address');
    xg_usernames_ready_or_503();
    $names = $body['usernames'] ?? null;
    if (!is_array($names)) xg_error(400, 'bad_request', 'usernames must be an array');
    if (count($names) > XG_USERNAME_BATCH_MAX) xg_error(400, 'too_many_usernames', 'at most 20 usernames per check');
    foreach ($names as $n) {
        if (!is_string($n)) xg_error(400, 'bad_request', 'usernames must be strings');
    }
    /* One query for every name that could be available; format
       and reserved verdicts need no table. Results are keyed by
       the name exactly as sent, so the client can look its own
       strings back up. */
    $queryable = array();
    foreach ($names as $n) {
        $u = xg_username_normalize($n);
        if (xg_username_format_ok($u) && !xg_username_is_reserved($u)) {
            $queryable[$u] = true;
        }
    }
    $rows = array();
    if (count($queryable) > 0) {
        $keys = array_keys($queryable);
        $marks = implode(',', array_fill(0, count($keys), '?'));
        try {
            $st = xg_db()->prepare('SELECT username, pubkey, prev_pubkey, held_until FROM usernames WHERE username IN (' . $marks . ')');
            $st->execute($keys);
            foreach ($st->fetchAll() as $r) $rows[$r['username']] = $r;
        } catch (PDOException $e) {
            xg_error(503, 'usernames_unavailable', 'usernames are not available on this server yet');
        }
    }
    $now = time();
    $results = array();
    foreach ($names as $n) {
        $u = xg_username_normalize($n);
        list($available, $reason) = xg_username_verdict(
            $u, isset($rows[$u]) ? $rows[$u] : null, $now);
        $results[$n] = array('available' => $available, 'reason' => $reason);
    }
    xg_json(array('ok' => true, 'results' => (object)$results));
}

if ($method === 'POST' && $seg(0) === 'usernames' && $seg(1) === 'claim' && $seg(2) === null) {
    $body = xg_input();
    if (!xg_rate_limit('usernames:write:ip:' . xg_client_ip(), 10, 60)) xg_error(429, 'rate_limited', 'too many username changes from this address');
    xg_usernames_ready_or_503();
    $u = xg_username_normalize($body['username'] ?? null);
    if ($u === null || !xg_username_format_ok($u)) xg_error(400, 'invalid_username', 'username must be 3-20 characters of a-z 0-9 . _ with no leading, trailing or consecutive dots');
    if (xg_username_is_reserved($u)) xg_error(400, 'reserved_username', 'that username is reserved');
    list($signer, $proofContent) = xg_username_proof($body['proof'] ?? null, 'username-claim');
    if (xg_username_normalize($proofContent['username'] ?? null) !== $u) {
        xg_error(403, 'bad_proof', 'proof content does not match this write');
    }
    $pdo = xg_db();
    $now = time();
    try {
        $pdo->beginTransaction();
        /* Lock the target row and the signer's own row (if any)
           together: the one-name-per-pubkey and taken/held
           decisions below are then race-free, and the UNIQUE
           KEY on pubkey + PRIMARY KEY on username catch any
           insert race the locks could not serialise. */
        $st = $pdo->prepare('SELECT username, pubkey, prev_pubkey, claimed_at, held_until FROM usernames WHERE username = ? OR pubkey = ? FOR UPDATE');
        $st->execute(array($u, $signer));
        $target = null; $own = null;
        foreach ($st->fetchAll() as $r) {
            if ($r['username'] === $u) $target = $r;
            if ($r['pubkey'] === $signer) $own = $r;
        }
        if ($own !== null) {
            $pdo->rollBack();
            if ($own['username'] === $u) {
                /* Idempotent: claiming the name you already own. */
                xg_json(array('ok' => true, 'username' => $u, 'pubkey' => $signer));
            }
            xg_username_error(409, 'already_have_username', 'this device already has a username',
                array('currentUsername' => (string)$own['username']));
        }
        if ($target !== null && $target['held_until'] === null) {
            $pdo->rollBack();
            xg_error(409, 'taken', 'that username is taken');
        }
        if ($target !== null && (int)$target['held_until'] > $now
            && $target['prev_pubkey'] !== $signer) {
            $heldUntil = (int)$target['held_until'];
            $pdo->rollBack();
            xg_username_error(409, 'held', 'that username is held for its previous owner',
                array('heldUntil' => $heldUntil));
        }
        /* Claimable: no row, an expired hold, or the signer's
           own unexpired hold being reclaimed. */
        if ($target === null) {
            $st = $pdo->prepare('INSERT INTO usernames (username, pubkey, prev_pubkey, claimed_at, held_until) VALUES (?, ?, NULL, ?, NULL)');
            $st->execute(array($u, $signer, $now));
        } else {
            $st = $pdo->prepare('UPDATE usernames SET pubkey = ?, prev_pubkey = NULL, claimed_at = ?, held_until = NULL WHERE username = ?');
            $st->execute(array($signer, $now, $u));
        }
        $pdo->commit();
    } catch (PDOException $e) {
        try { if ($pdo->inTransaction()) $pdo->rollBack(); } catch (Exception $e2) {}
        /* A concurrent claim won a unique key (or the pair
           deadlocked): that is a conflict, not a 500. */
        if ((string)$e->getCode() === '23000' || (string)$e->getCode() === '40001') {
            xg_username_race_response($pdo, $u, $signer, true);
        }
        error_log('x-group api: username claim failed: ' . $e->getMessage());
        xg_error(500, 'store_failed', 'could not claim that username');
    }
    xg_json(array('ok' => true, 'username' => $u, 'pubkey' => $signer), 201);
}

if ($method === 'POST' && $seg(0) === 'usernames' && $seg(1) === 'change' && $seg(2) === null) {
    $body = xg_input();
    if (!xg_rate_limit('usernames:write:ip:' . xg_client_ip(), 10, 60)) xg_error(429, 'rate_limited', 'too many username changes from this address');
    xg_usernames_ready_or_503();
    $new = xg_username_normalize($body['username'] ?? null);
    if ($new === null || !xg_username_format_ok($new)) xg_error(400, 'invalid_username', 'username must be 3-20 characters of a-z 0-9 . _ with no leading, trailing or consecutive dots');
    if (xg_username_is_reserved($new)) xg_error(400, 'reserved_username', 'that username is reserved');
    list($signer, $proofContent) = xg_username_proof($body['proof'] ?? null, 'username-change');
    $old = xg_username_normalize($proofContent['username'] ?? null);
    if ($old === null || xg_username_normalize($proofContent['newUsername'] ?? null) !== $new) {
        xg_error(403, 'bad_proof', 'proof content does not match this write');
    }
    $pdo = xg_db();
    $now = time();
    $heldUntil = $now + XG_USERNAME_HOLD_SECONDS;
    try {
        $pdo->beginTransaction();
        $st = $pdo->prepare('SELECT username, pubkey, prev_pubkey, claimed_at, held_until FROM usernames WHERE username IN (?, ?) OR pubkey = ? FOR UPDATE');
        $st->execute(array($old, $new, $signer));
        $target = null; $own = null;
        foreach ($st->fetchAll() as $r) {
            if ($r['username'] === $new) $target = $r;
            if ($r['pubkey'] === $signer) $own = $r;
        }
        if ($own === null || $own['username'] !== $old) {
            /* Only the owner of the proof's old name may change
               away from it. */
            $current = $own !== null ? (string)$own['username'] : null;
            $pdo->rollBack();
            xg_username_error(403, 'not_owner', 'that username does not belong to this device',
                $current !== null ? array('currentUsername' => $current) : array());
        }
        if ($new === $old) {
            $pdo->rollBack();
            xg_json(array(
                'ok' => true, 'username' => $new,
                'previousUsername' => $old, 'heldUntil' => null,
            ));
        }
        if ($target !== null && $target['held_until'] === null) {
            $pdo->rollBack();
            xg_error(409, 'taken', 'that username is taken');
        }
        if ($target !== null && (int)$target['held_until'] > $now
            && $target['prev_pubkey'] !== $signer) {
            $targetHeldUntil = (int)$target['held_until'];
            $pdo->rollBack();
            xg_username_error(409, 'held', 'that username is held for its previous owner',
                array('heldUntil' => $targetHeldUntil));
        }
        /* Atomic swap: hold the old name first (freeing the
           signer's UNIQUE pubkey slot), then activate the new
           name — a name the signer previously held, an expired
           hold, or a fresh row. Any failure rolls both back,
           so the member is never left nameless. */
        $st = $pdo->prepare('UPDATE usernames SET pubkey = NULL, prev_pubkey = ?, held_until = ? WHERE username = ?');
        $st->execute(array($signer, $heldUntil, $old));
        if ($target === null) {
            $st = $pdo->prepare('INSERT INTO usernames (username, pubkey, prev_pubkey, claimed_at, held_until) VALUES (?, ?, NULL, ?, NULL)');
            $st->execute(array($new, $signer, $now));
        } else {
            $st = $pdo->prepare('UPDATE usernames SET pubkey = ?, prev_pubkey = NULL, claimed_at = ?, held_until = NULL WHERE username = ?');
            $st->execute(array($signer, $now, $new));
        }
        $pdo->commit();
    } catch (PDOException $e) {
        try { if ($pdo->inTransaction()) $pdo->rollBack(); } catch (Exception $e2) {}
        if ((string)$e->getCode() === '23000' || (string)$e->getCode() === '40001') {
            xg_username_race_response($pdo, $new, $signer, false);
        }
        error_log('x-group api: username change failed: ' . $e->getMessage());
        xg_error(500, 'store_failed', 'could not change that username');
    }
    xg_json(array(
        'ok' => true, 'username' => $new,
        'previousUsername' => $old, 'heldUntil' => $heldUntil,
    ));
}

if ($method === 'POST' && $seg(0) === 'usernames' && $seg(1) === 'release' && $seg(2) === null) {
    $body = xg_input();
    if (!xg_rate_limit('usernames:write:ip:' . xg_client_ip(), 10, 60)) xg_error(429, 'rate_limited', 'too many username changes from this address');
    xg_usernames_ready_or_503();
    $u = xg_username_normalize($body['username'] ?? null);
    if ($u === null || !xg_username_format_ok($u)) xg_error(400, 'invalid_username', 'username must be 3-20 characters of a-z 0-9 . _ with no leading, trailing or consecutive dots');
    list($signer, $proofContent) = xg_username_proof($body['proof'] ?? null, 'username-release');
    if (xg_username_normalize($proofContent['username'] ?? null) !== $u) {
        xg_error(403, 'bad_proof', 'proof content does not match this write');
    }
    $pdo = xg_db();
    $now = time();
    try {
        $pdo->beginTransaction();
        $st = $pdo->prepare('SELECT username, pubkey, prev_pubkey, claimed_at, held_until FROM usernames WHERE username = ? FOR UPDATE');
        $st->execute(array($u));
        $row = $st->fetch() ?: null;
        if ($row === null) {
            $pdo->rollBack();
            xg_error(404, 'not_found', 'no such username');
        }
        if ($row['held_until'] !== null) {
            /* Already released: the previous owner repeating
               the release is idempotent and does NOT extend
               the hold; anyone else is not the owner. */
            $existingHeldUntil = (int)$row['held_until'];
            $wasMine = $row['prev_pubkey'] === $signer;
            $pdo->rollBack();
            if ($wasMine) {
                xg_json(array('ok' => true, 'username' => $u, 'heldUntil' => $existingHeldUntil));
            }
            xg_error(403, 'not_owner', 'that username does not belong to this device');
        }
        if ($row['pubkey'] !== $signer) {
            $pdo->rollBack();
            xg_error(403, 'not_owner', 'that username does not belong to this device');
        }
        $heldUntil = $now + XG_USERNAME_HOLD_SECONDS;
        $st = $pdo->prepare('UPDATE usernames SET pubkey = NULL, prev_pubkey = ?, held_until = ? WHERE username = ?');
        $st->execute(array($signer, $heldUntil, $u));
        $pdo->commit();
    } catch (PDOException $e) {
        try { if ($pdo->inTransaction()) $pdo->rollBack(); } catch (Exception $e2) {}
        error_log('x-group api: username release failed: ' . $e->getMessage());
        xg_error(500, 'store_failed', 'could not release that username');
    }
    xg_json(array('ok' => true, 'username' => $u, 'heldUntil' => $heldUntil));
}

if ($method === 'GET' && $seg(0) === 'usernames' && $seg(1) === 'lookup' && $seg(2) === null) {
    if (!xg_rate_limit('usernames:lookup:ip:' . xg_client_ip(), 120, 60)) xg_error(429, 'rate_limited', 'too many username lookups from this address');
    xg_usernames_ready_or_503();
    $u = xg_username_normalize($_GET['u'] ?? null);
    /* A malformed/reserved name resolves to nothing, same as an
       unknown or held one: 404 either way. */
    if ($u === null || !xg_username_format_ok($u) || xg_username_is_reserved($u)) {
        xg_error(404, 'not_found', 'no such username');
    }
    $pdo = xg_db();
    try {
        $st = $pdo->prepare('SELECT username, pubkey, held_until FROM usernames WHERE username = ? LIMIT 1');
        $st->execute(array($u));
        $row = $st->fetch() ?: null;
    } catch (PDOException $e) {
        xg_error(503, 'usernames_unavailable', 'usernames are not available on this server yet');
    }
    if ($row === null || $row['held_until'] !== null || !xg_valid_pubkey($row['pubkey'] ?? '')) {
        xg_error(404, 'not_found', 'no such username');
    }
    /* Enrich from the directory when that table/row exists:
       the member's 4-char code and display name. Absent table,
       absent row and empty name all answer null — a lookup
       never fails because the directory did. */
    $code = null; $name = null; $country = null;
    if (xg_table_exists('directory')) {
        try {
            $st = $pdo->prepare('SELECT code, name, country FROM directory WHERE pubkey = ? LIMIT 1');
            $st->execute(array($row['pubkey']));
            $dir = $st->fetch() ?: null;
            if ($dir !== null) {
                if (is_string($dir['code']) && preg_match('/^[0-9A-Z]{4}$/', $dir['code']) === 1) {
                    $code = $dir['code'];
                }
                if (is_string($dir['name']) && $dir['name'] !== '') {
                    $name = $dir['name'];
                }
                if (is_string($dir['country'] ?? null) && $dir['country'] !== '') {
                    $country = $dir['country'];
                }
            }
        } catch (PDOException $e) { $code = null; $name = null; $country = null; }
    }
    xg_json(array(
        'ok' => true,
        'username' => $u,
        'pubkey' => (string)$row['pubkey'],
        'code' => $code,
        'name' => $name,
        'country' => $country,
    ));
}

if ($method === 'GET' && $seg(0) === 'usernames' && $seg(1) === 'mine' && $seg(2) === null) {
    if (!xg_rate_limit('usernames:mine:ip:' . xg_client_ip(), 120, 60)) xg_error(429, 'rate_limited', 'too many username lookups from this address');
    xg_usernames_ready_or_503();
    $pubkey = isset($_GET['pubkey']) && is_string($_GET['pubkey'])
        ? strtolower(trim($_GET['pubkey'])) : null;
    if (!xg_valid_pubkey($pubkey)) xg_error(400, 'bad_pubkey', 'pubkey must be 64 hex characters');
    try {
        /* Held rows carry pubkey NULL, so this only ever finds
           the ACTIVE name — a held former name is not "mine". */
        $st = xg_db()->prepare('SELECT username FROM usernames WHERE pubkey = ? LIMIT 1');
        $st->execute(array($pubkey));
        $row = $st->fetch() ?: null;
    } catch (PDOException $e) {
        xg_error(503, 'usernames_unavailable', 'usernames are not available on this server yet');
    }
    xg_json(array(
        'ok' => true,
        'username' => $row !== null ? (string)$row['username'] : null,
    ));
}

/* ------------------------------------------------------------------ */
/* POST /api/unfurl — privacy-first link preview.
   Body: {"url": "https://..."} ->
   {"ok":true,"title":"...","description":"...","image":url|null}
   or {"ok":false,"error":"unfurl_failed"}.
   The fetch is server-side so recipients' browsers never touch
   the linked site (no IP leak, no tracker pixels); the og:image
   is re-hosted as a resized JPEG under /thumbs/, never
   hotlinked. Full SSRF guards live in unfurl.php: http/https
   only, private/reserved IPs blocked on every redirect hop
   with DNS pinning, 5s timeout, 512 KB HTML cap, no cookies or
   auth headers forwarded, invite/token URLs refused. Results
   are cached by URL hash for 7 days. Rate limit 30/min/IP.    */
/* ------------------------------------------------------------------ */
if ($method === 'POST' && $seg(0) === 'unfurl' && $seg(1) === null) {
    $body = xg_input();
    if (!xg_rate_limit('unfurl:ip:' . xg_client_ip(), 30, 60)) xg_error(429, 'rate_limited', 'too many link previews from this address');
    $url = $body['url'] ?? null;
    if (!is_string($url) || $url === '' || strlen($url) > 2048) xg_json(array('ok' => false, 'error' => 'unfurl_failed'));
    if (!function_exists('xg_unfurl_url')) xg_json(array('ok' => false, 'error' => 'unfurl_failed'));
    try {
        $result = xg_unfurl_url($url);
    } catch (Throwable $e) {
        $result = null;
    }
    if (!is_array($result) || empty($result['ok'])) xg_json(array('ok' => false, 'error' => 'unfurl_failed'));
    $image = null;
    if (isset($result['image']) && is_string($result['image']) && preg_match('#^thumbs/[a-f0-9]{32}\.jpg$#', $result['image']) === 1) {
        $base = xg_site_base();
        if ($base !== '') $image = $base . '/' . $result['image'];
    }
    xg_json(array(
        'ok' => true,
        'title' => (isset($result['title']) && is_string($result['title'])) ? $result['title'] : '',
        'description' => (isset($result['description']) && is_string($result['description'])) ? $result['description'] : '',
        'image' => $image,
    ));
}

/* Phase-4 routes + device-first routes (staged modules,
   guarded): each answers and exits on a match; no match
   falls through to the same indistinguishable 404. */
if (is_file(__DIR__ . '/routes-phase4.php')) {
    include __DIR__ . '/routes-phase4.php';
}
if (function_exists('xg_df_route') && xg_df_route($method, $seg)) exit;

/* Auth phase 2 routes (/auth/v2/*, /support/bug-report). */
if (function_exists('xg_auth2_handle') && xg_auth2_handle($method, $parts)) exit;

/* No route matched. */
xg_error(404, 'not_found', 'unknown endpoint');
