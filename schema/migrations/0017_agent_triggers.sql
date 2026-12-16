-- Migration 0017: Durable agent trigger inbox (#62)
CREATE TABLE IF NOT EXISTS agent_triggers (
    id              TEXT PRIMARY KEY,
    workspace_id    TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    agent_actor_id  TEXT NOT NULL REFERENCES actors(id) ON DELETE CASCADE,
    kind            TEXT NOT NULL CHECK (kind IN ('mention', 'dm', 'thread_reply', 'suggestion_accepted', 'automation_run')),
    channel_id      TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE,
    thread_root_id  TEXT NOT NULL DEFAULT '',
    message_id      TEXT REFERENCES messages(id) ON DELETE SET NULL,
    automation_id   TEXT REFERENCES agent_automations(id) ON DELETE SET NULL,
    prompt          TEXT NOT NULL DEFAULT '',
    source_seq      BIGINT NOT NULL DEFAULT 0,
    hop_count       INTEGER NOT NULL DEFAULT 0,
    state           TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'claimed', 'done', 'failed', 'dropped')),
    claimed_at      BIGINT NOT NULL DEFAULT 0,
    completed_at    BIGINT NOT NULL DEFAULT 0,
    created_at      BIGINT NOT NULL
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_agent_triggers_dedup
    ON agent_triggers (agent_actor_id, message_id)
    WHERE message_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_agent_triggers_agent_pending
    ON agent_triggers (agent_actor_id, state, created_at ASC);

CREATE INDEX IF NOT EXISTS idx_agent_triggers_agent_budget
    ON agent_triggers (agent_actor_id, created_at DESC)
    WHERE state <> 'dropped';

CREATE INDEX IF NOT EXISTS idx_agent_triggers_workspace_thread
    ON agent_triggers (workspace_id, channel_id, thread_root_id, source_seq DESC);
