-- Awen v1.1 Migration: OIDC Identity, Browser Sessions, Native Device Tokens,
-- VisiOffice Organisation Mapping, and DMs/Push Device Linkage.

-- 1. Global identity keyed strictly by (issuer, subject), never by email.
CREATE TABLE IF NOT EXISTS users (
    id                TEXT PRIMARY KEY,
    issuer            TEXT NOT NULL,
    subject           TEXT NOT NULL,
    email             TEXT NOT NULL DEFAULT '',
    display_name      TEXT NOT NULL DEFAULT '',
    entitlement_json  JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at        BIGINT NOT NULL,
    updated_at        BIGINT NOT NULL,
    UNIQUE (issuer, subject)
);

-- 2. Opaque server-side browser sessions (id = SHA-256 hex of raw cookie; raw cookie never stored).
CREATE TABLE IF NOT EXISTS browser_sessions (
    id          TEXT PRIMARY KEY,
    user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    issuer      TEXT NOT NULL,
    subject     TEXT NOT NULL,
    sid         TEXT NOT NULL DEFAULT '',
    auth_time   BIGINT NOT NULL DEFAULT 0,
    expires_at  BIGINT NOT NULL,
    revoked_at  BIGINT,
    created_at  BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_browser_sessions_sub ON browser_sessions (issuer, subject) WHERE revoked_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_browser_sessions_sid ON browser_sessions (issuer, sid) WHERE sid <> '' AND revoked_at IS NULL;

-- 3. Native client device tokens & one-time handoff codes (desktop, iOS, Android).
CREATE TABLE IF NOT EXISTS device_tokens (
    id          TEXT PRIMARY KEY,
    user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    token_hash  TEXT NOT NULL UNIQUE,
    platform    TEXT NOT NULL DEFAULT 'unknown',
    label       TEXT NOT NULL DEFAULT '',
    expires_at  BIGINT,
    revoked_at  BIGINT,
    created_at  BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_device_tokens_user ON device_tokens (user_id) WHERE revoked_at IS NULL;

CREATE TABLE IF NOT EXISTS native_auth_codes (
    code_hash     TEXT PRIMARY KEY,
    user_id       TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    sid           TEXT NOT NULL DEFAULT '',
    redirect_uri  TEXT NOT NULL,
    expires_at    BIGINT NOT NULL,
    used_at       BIGINT,
    created_at    BIGINT NOT NULL
);

-- 4. Organisation mapping on workspaces & user linkage on actors.
ALTER TABLE workspaces ADD COLUMN IF NOT EXISTS external_org_id TEXT;
ALTER TABLE workspaces ADD COLUMN IF NOT EXISTS storage_limit_bytes BIGINT NOT NULL DEFAULT 0;
ALTER TABLE workspaces ADD COLUMN IF NOT EXISTS session_max_age BIGINT NOT NULL DEFAULT 0;
CREATE UNIQUE INDEX IF NOT EXISTS idx_workspaces_external_org ON workspaces (external_org_id) WHERE external_org_id IS NOT NULL;

ALTER TABLE actors ADD COLUMN IF NOT EXISTS user_id TEXT REFERENCES users(id) ON DELETE SET NULL;
CREATE INDEX IF NOT EXISTS idx_actors_user ON actors (user_id) WHERE user_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS workspace_members (
    workspace_id      TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    user_id           TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    actor_id          TEXT NOT NULL REFERENCES actors(id) ON DELETE CASCADE,
    role              TEXT NOT NULL DEFAULT 'member' CHECK (role IN ('owner', 'admin', 'member')),
    last_verified_at  BIGINT NOT NULL DEFAULT 0,
    revoked_at        BIGINT,
    PRIMARY KEY (workspace_id, user_id)
);
CREATE INDEX IF NOT EXISTS idx_workspace_members_user ON workspace_members (user_id) WHERE revoked_at IS NULL;

-- 5. Tie push devices to native device_tokens (nullable for web/token registrations).
ALTER TABLE push_devices ADD COLUMN IF NOT EXISTS device_token_id TEXT REFERENCES device_tokens(id) ON DELETE CASCADE;
