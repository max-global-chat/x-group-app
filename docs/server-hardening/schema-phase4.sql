-- X Group phase-4 schema — STAGED, NOT IMPORTED.
-- Import in phpMyAdmin when deploying hardening.php +
-- routes-phase4.php (see INTEGRATION.md). Code feature-detects
-- every table, so import order vs PHP upload is safe either way.
-- ALTERs are not re-runnable on MySQL 8; a duplicate-key error on
-- re-import means it already ran. Nothing here deletes user data.

-- Atomic 5,000 cap (room_members + locked counter row).
CREATE TABLE IF NOT EXISTS room_members (
    room VARCHAR(128) NOT NULL,
    pubkey CHAR(64) NOT NULL,
    joined_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (room, pubkey),
    KEY idx_room_members_pubkey (pubkey)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
CREATE TABLE IF NOT EXISTS room_counters (
    room VARCHAR(128) NOT NULL PRIMARY KEY,
    member_count INT UNSIGNED NOT NULL DEFAULT 0
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
-- Backfill + reconcile (idempotent, safe to re-run): roster
-- from existing distinct senders, counter = roster COUNT.
-- xg_cap_admit also does this per-room on first sight and
-- xg_cap_reconcile() in cron keeps counters equal to COUNT(*)
-- (leave/ban decrement via xg_cap_release). A legacy room
-- already past 5,000 distinct senders keeps its members;
-- only NEW senders are refused until it drops below the cap.
INSERT IGNORE INTO room_members (room, pubkey)
  SELECT DISTINCT room, sender_pubkey FROM messages
  WHERE room LIKE 'gc-%';
INSERT INTO room_counters (room, member_count)
  SELECT room, COUNT(*) FROM room_members GROUP BY room
  ON DUPLICATE KEY UPDATE member_count = VALUES(member_count);

-- Delivery ACK cursors (monotonic per device+room).
CREATE TABLE IF NOT EXISTS device_acks (
    device_hash CHAR(64) NOT NULL,
    room VARCHAR(128) NOT NULL,
    ack_cursor BIGINT UNSIGNED NOT NULL DEFAULT 0,
    updated_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
        ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (device_hash, room)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Resumable upload sessions/chunks (1-day TTL, cron-swept).
CREATE TABLE IF NOT EXISTS upload_sessions (
    id CHAR(32) NOT NULL PRIMARY KEY,
    size_bytes BIGINT UNSIGNED NOT NULL,
    sha256 CHAR(64) NOT NULL,
    declared_mime VARCHAR(100) NOT NULL DEFAULT '',
    verdict VARCHAR(16) NULL,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    expires_at DATETIME NOT NULL,
    KEY idx_upload_expires (expires_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
CREATE TABLE IF NOT EXISTS upload_chunks (
    session_id CHAR(32) NOT NULL,
    chunk_index INT UNSIGNED NOT NULL,
    data MEDIUMBLOB NOT NULL,
    PRIMARY KEY (session_id, chunk_index)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Hot-path indexes (cap count, TTL cron, fanout, token sweep).
-- Skip any that already exist under another name (check
-- SHOW INDEX first; duplicate-index errors are harmless).
ALTER TABLE messages ADD INDEX idx_messages_room_sender (room, sender_pubkey);
ALTER TABLE messages ADD INDEX idx_messages_expires (expires_at);
ALTER TABLE messages ADD INDEX idx_messages_created (created_at);
ALTER TABLE push_jobs ADD INDEX idx_push_jobs_processed (processed_at, created_at);
ALTER TABLE push_subscriptions ADD INDEX idx_push_subs_room (room);
ALTER TABLE account_tokens ADD INDEX idx_account_tokens_expires (expires_at);
ALTER TABLE view_once_deliveries ADD INDEX idx_view_once_delivered (delivered_at);
