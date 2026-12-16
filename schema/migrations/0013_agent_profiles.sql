-- Agent profiles: 1:1 behavioral configuration for agent actors.
CREATE TABLE IF NOT EXISTS agent_profiles (
    actor_id          TEXT PRIMARY KEY REFERENCES actors(id) ON DELETE CASCADE,
    workspace_id      TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    instructions      TEXT NOT NULL DEFAULT '',
    model             TEXT,
    autonomy          TEXT NOT NULL DEFAULT 'on_request' CHECK (autonomy IN ('on_request', 'suggest', 'act')),
    send_mode         TEXT NOT NULL DEFAULT 'draft' CHECK (send_mode IN ('draft', 'direct')),
    runtime           TEXT NOT NULL DEFAULT 'hosted' CHECK (runtime IN ('hosted', 'external')),
    enabled           BOOLEAN NOT NULL DEFAULT TRUE,
    daily_turn_budget INTEGER CHECK (daily_turn_budget IS NULL OR daily_turn_budget >= 0),
    allowed_tools     JSONB,
    created_at        BIGINT NOT NULL,
    updated_at        BIGINT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_agent_profiles_workspace
    ON agent_profiles (workspace_id, runtime, enabled);
