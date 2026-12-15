-- Migration 0006: Saved "Later" bookmarks per actor

CREATE TABLE IF NOT EXISTS bookmarks (
    workspace_id TEXT NOT NULL,
    actor_id     TEXT NOT NULL,
    message_id   TEXT NOT NULL,
    channel_id   TEXT NOT NULL,
    created_at   BIGINT NOT NULL,
    PRIMARY KEY (actor_id, message_id)
);

CREATE INDEX IF NOT EXISTS idx_bookmarks_actor_created
    ON bookmarks (actor_id, created_at DESC);
