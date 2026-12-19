-- X Group — auth phase 2 migration (STAGED, not deployed).
-- Import in phpMyAdmin, or skip: auth.php creates these tables /
-- columns opportunistically (xg_auth2_ensure_schema). Safe to run
-- twice for the CREATE TABLEs. The ALTERs at the bottom are for
-- reference; auth.php checks information_schema before adding
-- columns (MySQL 8 has no ADD COLUMN IF NOT EXISTS), so prefer
-- letting it run them. Back up the database first either way.
--
-- What is stored: account email + verification state, Google
-- subject id, session/device rows (token HASHES only), one-time
-- email token/OTP HASHES, lockout counters (HMAC keys), the
-- outgoing email queue (bodies scrubbed after send), and bug
-- report tickets. Passwords: Argon2id/bcrypt hashes only.
-- The E2EE identity bundle stays opaque ciphertext as before.

CREATE TABLE IF NOT EXISTS auth_sessions (
    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    account_id INT UNSIGNED NOT NULL,
    family_id CHAR(32) NOT NULL,
    refresh_hash CHAR(64) NOT NULL,
    access_hash CHAR(64) NULL,
    device_id VARCHAR(128) NULL,
    device_label VARCHAR(80) NOT NULL DEFAULT 'Device',
    platform VARCHAR(24) NOT NULL DEFAULT '',
    ip_hash CHAR(64) NULL,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    last_seen_at DATETIME NULL,
    expires_at DATETIME NOT NULL,
    revoked_at DATETIME NULL,
    PRIMARY KEY (id),
    UNIQUE KEY uq_refresh_hash (refresh_hash),
    KEY idx_account (account_id),
    KEY idx_family (family_id),
    CONSTRAINT fk_auth_sessions_account FOREIGN KEY (account_id)
        REFERENCES accounts (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS auth_refresh_reuse (
    refresh_hash CHAR(64) NOT NULL,
    family_id CHAR(32) NOT NULL,
    expires_at DATETIME NOT NULL,
    PRIMARY KEY (refresh_hash),
    KEY idx_family (family_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS auth_email_tokens (
    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    account_id INT UNSIGNED NOT NULL,
    purpose VARCHAR(24) NOT NULL,
    email VARCHAR(254) NOT NULL,
    token_hash CHAR(64) NULL,
    otp_hash CHAR(64) NULL,
    attempts INT UNSIGNED NOT NULL DEFAULT 0,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    expires_at DATETIME NOT NULL,
    used_at DATETIME NULL,
    PRIMARY KEY (id),
    KEY idx_account_purpose (account_id, purpose),
    KEY idx_token_hash (token_hash),
    CONSTRAINT fk_auth_email_tokens_account FOREIGN KEY (account_id)
        REFERENCES accounts (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS auth_login_attempts (
    k CHAR(64) NOT NULL,
    fails INT UNSIGNED NOT NULL DEFAULT 0,
    locked_until INT UNSIGNED NOT NULL DEFAULT 0,
    updated_at INT UNSIGNED NOT NULL DEFAULT 0,
    PRIMARY KEY (k)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS email_outbox (
    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    to_email VARCHAR(254) NOT NULL,
    subject VARCHAR(200) NOT NULL,
    body TEXT NOT NULL,
    kind VARCHAR(32) NOT NULL DEFAULT 'auth',
    status VARCHAR(16) NOT NULL DEFAULT 'queued',
    attempts INT UNSIGNED NOT NULL DEFAULT 0,
    last_error VARCHAR(200) NULL,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    sent_at DATETIME NULL,
    PRIMARY KEY (id),
    KEY idx_status (status, id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS support_tickets (
    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    ticket_id VARCHAR(16) NOT NULL,
    account_id INT UNSIGNED NULL,
    title VARCHAR(120) NOT NULL,
    description TEXT NOT NULL,
    contact_email VARCHAR(254) NULL,
    app_version VARCHAR(32) NULL,
    platform VARCHAR(24) NULL,
    screenshot MEDIUMBLOB NULL,
    screenshot_mime VARCHAR(32) NULL,
    status VARCHAR(16) NOT NULL DEFAULT 'open',
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    UNIQUE KEY uq_ticket_id (ticket_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- accounts columns added by auth.php when missing:
--   email VARCHAR(254) NULL (+ UNIQUE), email_verified_at DATETIME NULL,
--   pending_email VARCHAR(254) NULL, google_sub VARCHAR(64) NULL (+ UNIQUE),
--   status VARCHAR(16) NOT NULL DEFAULT 'active',
--   deactivated_at DATETIME NULL, delete_after DATETIME NULL,
--   bundle_password_stale TINYINT(1) NOT NULL DEFAULT 0,
--   google_wrap_enabled TINYINT(1) NOT NULL DEFAULT 0,
--   google_wrap_pepper_enc TEXT NULL
-- and password_hash becomes NULLable (Google-only accounts).

CREATE TABLE IF NOT EXISTS username_aliases (
    alias VARCHAR(32) NOT NULL,
    account_id INT UNSIGNED NOT NULL,
    expires_at DATETIME NOT NULL,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (alias),
    KEY idx_account (account_id),
    CONSTRAINT fk_username_aliases_account FOREIGN KEY (account_id)
        REFERENCES accounts (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
-- accounts also gains username_changed_at DATETIME NULL and
-- profile_photo MEDIUMTEXT NULL (added by auth.php when missing).
