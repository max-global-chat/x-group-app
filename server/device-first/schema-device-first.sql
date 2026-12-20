-- X Group device-first relay + explore + owner admin (phase 3).
-- STAGED ONLY: import in phpMyAdmin when deploying; safe to run
-- twice (IF NOT EXISTS). The server is a relay only: rows here
-- are metadata/settings/reports, NEVER message content. E2EE
-- envelopes stay ciphertext in `messages` until ACK/TTL purge.

CREATE TABLE IF NOT EXISTS group_relay_settings (
    room VARCHAR(128) NOT NULL,
    ttl_hours INT UNSIGNED NOT NULL DEFAULT 48,
    visibility ENUM('private','public') NOT NULL DEFAULT 'private',
    category VARCHAR(32) NOT NULL DEFAULT 'community',
    slug VARCHAR(40) NULL,
    description VARCHAR(280) NOT NULL DEFAULT '',
    verified TINYINT(1) NOT NULL DEFAULT 0,
    featured TINYINT(1) NOT NULL DEFAULT 0,
    sponsored TINYINT(1) NOT NULL DEFAULT 0,
    suspended TINYINT(1) NOT NULL DEFAULT 0,
    updated_at INT UNSIGNED NOT NULL DEFAULT 0,
    PRIMARY KEY (room),
    UNIQUE KEY uq_slug (slug),
    KEY idx_explore (visibility, suspended, category)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- Who has stored a relay copy on their device (signed-proof
-- ACKs only). A DM copy is purged on the recipient's ACK; a
-- group copy is purged when every ROSTER member (room_members,
-- schema-phase4.sql) except the sender has ACKed, or at the
-- group TTL (24-72h). No roster = TTL purge only.
CREATE TABLE IF NOT EXISTS relay_acks (
    room VARCHAR(128) NOT NULL,
    message_id VARCHAR(128) NOT NULL,
    device_id VARCHAR(128) NOT NULL DEFAULT '',
    pubkey CHAR(64) NULL,
    acked_at INT UNSIGNED NOT NULL DEFAULT 0,
    PRIMARY KEY (room, message_id, device_id),
    KEY idx_acked (acked_at),
    KEY idx_ack_roster (room, message_id, pubkey)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- Encrypted media chunks awaiting download (ciphertext only).
CREATE TABLE IF NOT EXISTS media_chunks (
    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    room VARCHAR(128) NOT NULL,
    message_id VARCHAR(128) NOT NULL,
    chunk_index INT UNSIGNED NOT NULL DEFAULT 0,
    chunk_count INT UNSIGNED NOT NULL DEFAULT 1,
    bytes MEDIUMBLOB NULL,
    size_bytes INT UNSIGNED NOT NULL DEFAULT 0,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    expires_at DATETIME NULL,
    PRIMARY KEY (id),
    UNIQUE KEY uq_chunk (room, message_id, chunk_index),
    KEY idx_expires (expires_at),
    KEY idx_created (created_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- Status relay copies (24h TTL), ciphertext only.
CREATE TABLE IF NOT EXISTS status_relay (
    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    pubkey CHAR(64) NOT NULL,
    envelope JSON NOT NULL,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    expires_at DATETIME NULL,
    PRIMARY KEY (id),
    KEY idx_pubkey (pubkey),
    KEY idx_expires (expires_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS reports (
    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    room VARCHAR(128) NOT NULL,
    reported_pubkey CHAR(64) NULL,
    reporter_pubkey CHAR(64) NOT NULL,
    reason VARCHAR(280) NOT NULL DEFAULT '',
    status ENUM('open','resolved','dismissed') NOT NULL DEFAULT 'open',
    created_at INT UNSIGNED NOT NULL DEFAULT 0,
    resolved_at INT UNSIGNED NULL,
    PRIMARY KEY (id),
    KEY idx_status (status, created_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS banned_pubkeys (
    pubkey CHAR(64) NOT NULL,
    reason VARCHAR(280) NOT NULL DEFAULT '',
    created_at INT UNSIGNED NOT NULL DEFAULT 0,
    PRIMARY KEY (pubkey)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS moderation_actions (
    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    action VARCHAR(48) NOT NULL,
    target VARCHAR(160) NOT NULL DEFAULT '',
    detail VARCHAR(280) NOT NULL DEFAULT '',
    created_at INT UNSIGNED NOT NULL DEFAULT 0,
    PRIMARY KEY (id),
    KEY idx_created (created_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS broadcasts (
    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    text VARCHAR(280) NOT NULL,
    created_at INT UNSIGNED NOT NULL DEFAULT 0,
    PRIMARY KEY (id),
    KEY idx_created (created_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- Owner settings. Monetization hooks default OFF; there is no
-- payments setting at all in this phase.
CREATE TABLE IF NOT EXISTS owner_settings (
    k VARCHAR(64) NOT NULL,
    v VARCHAR(255) NOT NULL DEFAULT '',
    PRIMARY KEY (k)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

INSERT IGNORE INTO owner_settings (k, v) VALUES ('monetization_enabled', '0');
INSERT IGNORE INTO owner_settings (k, v) VALUES ('default_group_ttl_hours', '48');
