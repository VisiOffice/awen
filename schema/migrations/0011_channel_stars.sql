-- Migration 0011: Starred / Favorite channels and DMs per actor

CREATE TABLE IF NOT EXISTS channel_stars (
    actor_id   TEXT NOT NULL,
    channel_id TEXT NOT NULL,
    created_at BIGINT NOT NULL,
    PRIMARY KEY (actor_id, channel_id)
);

CREATE INDEX IF NOT EXISTS idx_channel_stars_actor
    ON channel_stars (actor_id, created_at DESC);
