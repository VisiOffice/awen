-- Migration 0005: Channel Pinned Messages

CREATE TABLE IF NOT EXISTS channel_pins (
    workspace_id TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    channel_id   TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE,
    message_id   TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
    pinned_by    TEXT NOT NULL REFERENCES actors(id),
    pinned_at    BIGINT NOT NULL,
    PRIMARY KEY (channel_id, message_id)
);

CREATE INDEX IF NOT EXISTS idx_channel_pins_channel
    ON channel_pins (channel_id, pinned_at DESC);
