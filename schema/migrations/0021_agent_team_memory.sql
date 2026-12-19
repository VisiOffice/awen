-- Migration 0021: Team memory — agent memory pages (#77) and nightly summary (#79).

ALTER TABLE agent_profiles
    ADD COLUMN IF NOT EXISTS index_page_ids JSONB NOT NULL DEFAULT '[]'::jsonb,
    ADD COLUMN IF NOT EXISTS playbook_page_ids JSONB NOT NULL DEFAULT '[]'::jsonb,
    ADD COLUMN IF NOT EXISTS daily_log_enabled BOOLEAN NOT NULL DEFAULT FALSE;

CREATE TABLE IF NOT EXISTS nightly_summary_configs (
    workspace_id          TEXT PRIMARY KEY REFERENCES workspaces(id) ON DELETE CASCADE,
    enabled               BOOLEAN NOT NULL DEFAULT FALSE,
    agent_actor_id        TEXT REFERENCES actors(id) ON DELETE SET NULL,
    automation_id         TEXT REFERENCES agent_automations(id) ON DELETE SET NULL,
    cron_expr             TEXT NOT NULL DEFAULT '0 2 * * *',
    timezone              TEXT NOT NULL DEFAULT 'UTC',
    max_tokens_per_run    INTEGER NOT NULL DEFAULT 40000,
    max_tokens_per_channel INTEGER NOT NULL DEFAULT 8000,
    last_run_at           BIGINT NOT NULL DEFAULT 0,
    last_message_cutoff_at BIGINT NOT NULL DEFAULT 0,
    updated_at            BIGINT NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS nightly_summary_runs (
    id                TEXT PRIMARY KEY,
    workspace_id      TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    agent_actor_id    TEXT NOT NULL DEFAULT '',
    trigger_id        TEXT NOT NULL DEFAULT '',
    status            TEXT NOT NULL DEFAULT 'running',
    started_at        BIGINT NOT NULL,
    finished_at       BIGINT NOT NULL DEFAULT 0,
    cutoff_from       BIGINT NOT NULL DEFAULT 0,
    cutoff_to         BIGINT NOT NULL DEFAULT 0,
    channels_scanned  INTEGER NOT NULL DEFAULT 0,
    channels_skipped  INTEGER NOT NULL DEFAULT 0,
    tokens_used       INTEGER NOT NULL DEFAULT 0,
    changes           JSONB NOT NULL DEFAULT '[]'::jsonb,
    errors            JSONB NOT NULL DEFAULT '[]'::jsonb
);

CREATE INDEX IF NOT EXISTS idx_nightly_summary_runs_ws_started
    ON nightly_summary_runs (workspace_id, started_at DESC);
