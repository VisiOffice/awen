CREATE TABLE IF NOT EXISTS agent_automations (
    id TEXT PRIMARY KEY,
    workspace_id TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    agent_actor_id TEXT NOT NULL REFERENCES actors(id) ON DELETE CASCADE,
    schedule TEXT NOT NULL,
    timezone TEXT NOT NULL DEFAULT 'UTC',
    channel_id TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE,
    prompt TEXT NOT NULL,
    enabled BOOLEAN NOT NULL DEFAULT TRUE,
    next_run_at BIGINT NOT NULL DEFAULT 0,
    last_run_at BIGINT NOT NULL DEFAULT 0,
    last_result TEXT NOT NULL DEFAULT '',
    created_by TEXT NOT NULL REFERENCES actors(id),
    created_at BIGINT NOT NULL,
    updated_at BIGINT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_agent_automations_workspace
    ON agent_automations (workspace_id, agent_actor_id);

CREATE INDEX IF NOT EXISTS idx_agent_automations_due
    ON agent_automations (enabled, next_run_at);
