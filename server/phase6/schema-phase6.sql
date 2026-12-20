-- X Group — Phase 6 migration (STAGED, not deployed).
-- Import in phpMyAdmin, or skip: phase6.php creates these
-- tables opportunistically (xg_p6_ensure_schema). Safe to run
-- twice. Back up the database first either way.
-- Stored: channel metadata + membership (cap 5,000 enforced
-- in code, transactionally), opaque E2EE post envelopes,
-- business profile + display-only catalog (NO payments),
-- public profile, privacy audiences, passkey public keys and
-- hashed single-use challenges. No message plaintext, ever.

CREATE TABLE IF NOT EXISTS channels (
            id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
            handle VARCHAR(30) NOT NULL,
            owner_id INT UNSIGNED NOT NULL,
            name VARCHAR(80) NOT NULL,
            description VARCHAR(500) NOT NULL DEFAULT '',
            visibility VARCHAR(16) NOT NULL DEFAULT 'public',
            invite_hash CHAR(64) NULL,
            follower_count INT UNSIGNED NOT NULL DEFAULT 0,
            created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            deleted_at DATETIME NULL,
            PRIMARY KEY (id), UNIQUE KEY uq_handle (handle),
            KEY idx_owner (owner_id),
            CONSTRAINT fk_channels_owner FOREIGN KEY (owner_id)
                REFERENCES accounts (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS channel_members (
            channel_id BIGINT UNSIGNED NOT NULL,
            account_id INT UNSIGNED NOT NULL,
            role VARCHAR(16) NOT NULL DEFAULT 'follower',
            muted TINYINT(1) NOT NULL DEFAULT 0,
            joined_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            PRIMARY KEY (channel_id, account_id),
            KEY idx_account (account_id),
            CONSTRAINT fk_cm_channel FOREIGN KEY (channel_id)
                REFERENCES channels (id) ON DELETE CASCADE,
            CONSTRAINT fk_cm_account FOREIGN KEY (account_id)
                REFERENCES accounts (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS channel_posts (
            id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
            channel_id BIGINT UNSIGNED NOT NULL,
            author_id INT UNSIGNED NOT NULL,
            client_msg_id VARCHAR(64) NOT NULL,
            kind VARCHAR(16) NOT NULL DEFAULT 'text',
            envelope MEDIUMTEXT NOT NULL,
            created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            deleted_at DATETIME NULL,
            PRIMARY KEY (id),
            UNIQUE KEY uq_channel_msg (channel_id, client_msg_id),
            KEY idx_channel_time (channel_id, id),
            CONSTRAINT fk_cp_channel FOREIGN KEY (channel_id)
                REFERENCES channels (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS channel_reports (
            id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
            channel_id BIGINT UNSIGNED NOT NULL,
            post_id BIGINT UNSIGNED NULL,
            reporter_id INT UNSIGNED NOT NULL,
            reason VARCHAR(40) NOT NULL,
            created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            PRIMARY KEY (id), KEY idx_channel (channel_id)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS business_profiles (
            account_id INT UNSIGNED NOT NULL,
            category VARCHAR(60) NOT NULL DEFAULT '',
            description VARCHAR(500) NOT NULL DEFAULT '',
            address VARCHAR(300) NOT NULL DEFAULT '',
            website VARCHAR(300) NOT NULL DEFAULT '',
            email VARCHAR(254) NOT NULL DEFAULT '',
            hours_json TEXT NULL,
            greeting VARCHAR(500) NOT NULL DEFAULT '',
            away_message VARCHAR(500) NOT NULL DEFAULT '',
            visibility VARCHAR(16) NOT NULL DEFAULT 'public',
            updated_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
                ON UPDATE CURRENT_TIMESTAMP,
            PRIMARY KEY (account_id),
            CONSTRAINT fk_biz_account FOREIGN KEY (account_id)
                REFERENCES accounts (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS catalog_items (
            id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
            account_id INT UNSIGNED NOT NULL,
            name VARCHAR(120) NOT NULL,
            description VARCHAR(500) NOT NULL DEFAULT '',
            price_label VARCHAR(40) NOT NULL DEFAULT '',
            image_ref VARCHAR(300) NOT NULL DEFAULT '',
            sort_order INT NOT NULL DEFAULT 0,
            created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            PRIMARY KEY (id), KEY idx_account (account_id, sort_order),
            CONSTRAINT fk_cat_account FOREIGN KEY (account_id)
                REFERENCES accounts (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS public_profiles (
            account_id INT UNSIGNED NOT NULL,
            display_name VARCHAR(80) NOT NULL DEFAULT '',
            bio VARCHAR(300) NOT NULL DEFAULT '',
            links_json TEXT NULL,
            updated_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
                ON UPDATE CURRENT_TIMESTAMP,
            PRIMARY KEY (account_id),
            CONSTRAINT fk_pp_account FOREIGN KEY (account_id)
                REFERENCES accounts (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS privacy_settings (
            account_id INT UNSIGNED NOT NULL,
            field VARCHAR(32) NOT NULL,
            audience VARCHAR(16) NOT NULL DEFAULT 'everyone',
            allow_json TEXT NULL, deny_json TEXT NULL,
            updated_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
                ON UPDATE CURRENT_TIMESTAMP,
            PRIMARY KEY (account_id, field),
            CONSTRAINT fk_priv_account FOREIGN KEY (account_id)
                REFERENCES accounts (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS passkey_credentials (
            id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
            account_id INT UNSIGNED NOT NULL,
            credential_id VARBINARY(1024) NOT NULL,
            credential_id_hash CHAR(64) NOT NULL,
            public_key_pem TEXT NOT NULL,
            alg INT NOT NULL,
            sign_count BIGINT UNSIGNED NOT NULL DEFAULT 0,
            label VARCHAR(80) NOT NULL DEFAULT 'Passkey',
            created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            last_used_at DATETIME NULL,
            PRIMARY KEY (id),
            UNIQUE KEY uq_cred_hash (credential_id_hash),
            KEY idx_account (account_id),
            CONSTRAINT fk_pk_account FOREIGN KEY (account_id)
                REFERENCES accounts (id) ON DELETE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS passkey_challenges (
            challenge_hash CHAR(64) NOT NULL,
            account_id INT UNSIGNED NULL,
            purpose VARCHAR(16) NOT NULL,
            expires_at DATETIME NOT NULL,
            PRIMARY KEY (challenge_hash), KEY idx_expires (expires_at)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

