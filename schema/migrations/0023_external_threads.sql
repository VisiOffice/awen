-- Migration 0023: External conversation threads and internal notes (#114)

ALTER TABLE messages
    ADD COLUMN IF NOT EXISTS external_thread_json JSONB,
    ADD COLUMN IF NOT EXISTS internal BOOLEAN NOT NULL DEFAULT FALSE;

CREATE INDEX IF NOT EXISTS idx_messages_external_thread
    ON messages (workspace_id, channel_id)
    WHERE external_thread_json IS NOT NULL AND deleted_at IS NULL;
