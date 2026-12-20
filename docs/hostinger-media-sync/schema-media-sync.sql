-- X Group — Worker 8 media/sync Hostinger migration (STAGED, NOT DEPLOYED).
-- Import in phpMyAdmin (API database > Import) only as part of a
-- reviewed deploy. RUN ONCE: ADD INDEX errors harmlessly on a
-- second import (duplicate key name). Nothing here deletes data.
-- Media bytes never live on Hostinger (Blossom ciphertext chunks);
-- this is envelope query/prune performance only.

-- History/backfill ordering (GET /api/messages before-cursor path
-- orders by event_created_at): room+time+id covering index.
ALTER TABLE messages ADD INDEX idx_room_created_id (room, event_created_at, id);

-- Cron prune of expired/disappearing envelopes per room.
ALTER TABLE messages ADD INDEX idx_room_expires (room, expires_at);

-- Push fanout: pending jobs oldest-first, preview nulling.
ALTER TABLE push_jobs ADD INDEX idx_pending_room (processed_at, room, created_at);

-- Bundle sync freshness checks without loading the bundle.
ALTER TABLE account_bundles ADD INDEX idx_bundle_updated (updated_at);

-- Rate-limit window prune.
ALTER TABLE rate_limits ADD INDEX idx_window (window_start);

-- LAST, and only once fcm.php has created its tables (it does
-- so opportunistically on first registration): if this errors
-- with "table doesn't exist", everything above still applied;
-- re-run just this line after the first FCM registration.
-- FCM wake queue due scan + dead-token cleanup by device.
ALTER TABLE fcm_wake_queue ADD INDEX idx_due_room (next_attempt_at, room);
