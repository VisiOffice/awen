-- Migration 0009: Granular per-channel notification preferences and Do Not Disturb (DND)

ALTER TABLE actors
    ADD COLUMN IF NOT EXISTS dnd_until BIGINT NOT NULL DEFAULT 0;

CREATE TABLE IF NOT EXISTS channel_notification_prefs (
    actor_id   TEXT NOT NULL,
    channel_id TEXT NOT NULL,
    level      TEXT NOT NULL DEFAULT 'all',
    updated_at BIGINT NOT NULL,
    PRIMARY KEY (actor_id, channel_id)
);

CREATE INDEX IF NOT EXISTS idx_channel_notification_prefs_actor
    ON channel_notification_prefs (actor_id);
