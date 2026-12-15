-- Migration 0003: Slack-style broadcast thread replies ("Also send to #channel")

ALTER TABLE messages
    ADD COLUMN IF NOT EXISTS also_send_to_channel BOOLEAN NOT NULL DEFAULT FALSE;

CREATE INDEX IF NOT EXISTS idx_messages_channel_broadcast
    ON messages (channel_id, seq DESC)
    WHERE also_send_to_channel = TRUE AND deleted_at IS NULL;
