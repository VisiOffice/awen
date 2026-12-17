-- Migration 0018: Proactive agents — suggestions, per-channel autonomy overrides,
-- noise budget tracking, and debounced channel_activity triggers (#56).

CREATE TABLE IF NOT EXISTS agent_suggestions (
    id              TEXT PRIMARY KEY,
    workspace_id    TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    channel_id      TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE,
    thread_root_id  TEXT NOT NULL DEFAULT '',
    agent_actor_id  TEXT NOT NULL REFERENCES actors(id) ON DELETE CASCADE,
    summary         TEXT NOT NULL,
    proposed_action TEXT NOT NULL,
    state           TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'accepted', 'dismissed', 'expired')),
    resolved_by     TEXT REFERENCES actors(id) ON DELETE SET NULL,
    resolved_at     BIGINT NOT NULL DEFAULT 0,
    created_at      BIGINT NOT NULL,
    expires_at      BIGINT NOT NULL DEFAULT 0
);

CREATE INDEX IF NOT EXISTS idx_agent_suggestions_channel_pending
    ON agent_suggestions (channel_id, created_at ASC)
    WHERE state = 'pending';

CREATE INDEX IF NOT EXISTS idx_agent_suggestions_agent_channel_day
    ON agent_suggestions (agent_actor_id, channel_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_agent_suggestions_dismissed_thread
    ON agent_suggestions (agent_actor_id, channel_id, thread_root_id)
    WHERE state = 'dismissed';

CREATE TABLE IF NOT EXISTS agent_channel_autonomy (
    workspace_id    TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    agent_actor_id  TEXT NOT NULL REFERENCES actors(id) ON DELETE CASCADE,
    channel_id      TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE,
    autonomy        TEXT NOT NULL CHECK (autonomy IN ('on_request', 'suggest', 'act')),
    updated_by      TEXT REFERENCES actors(id) ON DELETE SET NULL,
    updated_at      BIGINT NOT NULL,
    PRIMARY KEY (agent_actor_id, channel_id)
);

CREATE INDEX IF NOT EXISTS idx_agent_channel_autonomy_workspace
    ON agent_channel_autonomy (workspace_id, agent_actor_id);

CREATE TABLE IF NOT EXISTS agent_proactive_posts (
    id              TEXT PRIMARY KEY,
    workspace_id    TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    agent_actor_id  TEXT NOT NULL REFERENCES actors(id) ON DELETE CASCADE,
    channel_id      TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE,
    thread_root_id  TEXT NOT NULL DEFAULT '',
    kind            TEXT NOT NULL CHECK (kind IN ('message', 'draft')),
    target_id       TEXT NOT NULL,
    created_at      BIGINT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_agent_proactive_posts_agent_channel_day
    ON agent_proactive_posts (agent_actor_id, channel_id, created_at DESC);

-- Extend agent_triggers to support debounced `channel_activity` triggers and link `suggestion_id`.
-- Guarded so re-running migrations on startup never narrows a constraint already widened by a later migration.
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        WHERE t.relname = 'agent_triggers'
          AND pg_table_is_visible(t.oid)
          AND c.conname = 'agent_triggers_kind_check'
          AND pg_get_constraintdef(c.oid) LIKE '%channel_activity%'
    ) THEN
        ALTER TABLE agent_triggers DROP CONSTRAINT IF EXISTS agent_triggers_kind_check;
        ALTER TABLE agent_triggers ADD CONSTRAINT agent_triggers_kind_check
            CHECK (kind IN ('mention', 'dm', 'thread_reply', 'suggestion_accepted', 'automation_run', 'channel_activity'));
    END IF;
END $$;

ALTER TABLE agent_triggers
    ADD COLUMN IF NOT EXISTS suggestion_id TEXT REFERENCES agent_suggestions(id) ON DELETE SET NULL;

ALTER TABLE agent_triggers
    ADD COLUMN IF NOT EXISTS message_ids JSONB;
