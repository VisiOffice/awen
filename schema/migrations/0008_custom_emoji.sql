-- Migration 0008: Custom workspace emoji

CREATE TABLE IF NOT EXISTS custom_emoji (
    id           TEXT PRIMARY KEY,
    workspace_id TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    shortcode    TEXT NOT NULL,
    object_key   TEXT NOT NULL DEFAULT '',
    image_url    TEXT NOT NULL DEFAULT '',
    created_by   TEXT NOT NULL,
    created_at   BIGINT NOT NULL,
    UNIQUE (workspace_id, shortcode)
);

CREATE INDEX IF NOT EXISTS idx_custom_emoji_workspace
    ON custom_emoji (workspace_id, shortcode);
