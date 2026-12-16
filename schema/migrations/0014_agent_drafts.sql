-- Migration 0014: Agent drafts and approvals (agent.draft / agent.draft_resolved)

CREATE TABLE IF NOT EXISTS agent_drafts (
    id              TEXT PRIMARY KEY,
    workspace_id    TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    channel_id      TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE,
    thread_root_id  TEXT NOT NULL DEFAULT '',
    agent_actor_id  TEXT NOT NULL REFERENCES actors(id) ON DELETE CASCADE,
    body            TEXT NOT NULL,
    state           TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'sent', 'edited_sent', 'discarded')),
    resolved_by     TEXT REFERENCES actors(id) ON DELETE SET NULL,
    resolved_at     BIGINT NOT NULL DEFAULT 0,
    message_id      TEXT REFERENCES messages(id) ON DELETE SET NULL,
    created_at      BIGINT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_agent_drafts_channel_pending
    ON agent_drafts (channel_id, created_at ASC)
    WHERE state = 'pending';

CREATE INDEX IF NOT EXISTS idx_agent_drafts_workspace_agent
    ON agent_drafts (workspace_id, agent_actor_id, state);

ALTER TABLE messages
    ADD COLUMN IF NOT EXISTS approved_by TEXT REFERENCES actors(id) ON DELETE SET NULL;

ALTER TABLE messages
    ADD COLUMN IF NOT EXISTS approval_edited BOOLEAN NOT NULL DEFAULT FALSE;

ALTER TABLE messages
    ADD COLUMN IF NOT EXISTS approval_draft_id TEXT;
