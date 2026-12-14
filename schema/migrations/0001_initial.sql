-- Awen v1 PostgreSQL 17 Schema
-- Humans and AI agents share the exact same actor, membership, event, and search tables.

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- 1. Workspaces (multi-tenant boundary)
CREATE TABLE IF NOT EXISTS workspaces (
    id          TEXT PRIMARY KEY,
    slug        TEXT NOT NULL UNIQUE,
    name        TEXT NOT NULL,
    created_at  BIGINT NOT NULL
);

-- 2. Actors (first-class humans AND AI agents)
CREATE TABLE IF NOT EXISTS actors (
    id              TEXT PRIMARY KEY,
    workspace_id    TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    kind            TEXT NOT NULL CHECK (kind IN ('human', 'agent')),
    handle          TEXT NOT NULL,
    display_name    TEXT NOT NULL,
    avatar_url      TEXT NOT NULL DEFAULT '',
    owner_actor_id  TEXT REFERENCES actors(id) ON DELETE SET NULL,
    status          TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'revoked')),
    agent_profile   JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at      BIGINT NOT NULL,
    UNIQUE (workspace_id, handle),
    CHECK ((kind = 'human' AND owner_actor_id IS NULL) OR (kind = 'agent' AND owner_actor_id IS NOT NULL))
);
CREATE INDEX IF NOT EXISTS idx_actors_workspace ON actors (workspace_id, kind, status);
CREATE INDEX IF NOT EXISTS idx_actors_owner ON actors (owner_actor_id) WHERE owner_actor_id IS NOT NULL;

-- 3. Bearer Tokens (hashed SHA-256)
CREATE TABLE IF NOT EXISTS actor_tokens (
    id              TEXT PRIMARY KEY,
    workspace_id    TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    actor_id        TEXT NOT NULL REFERENCES actors(id) ON DELETE CASCADE,
    token_hash      TEXT NOT NULL UNIQUE,
    label           TEXT NOT NULL DEFAULT '',
    scopes          TEXT[] NOT NULL DEFAULT ARRAY['*'],
    expires_at      BIGINT,
    revoked_at      BIGINT,
    created_at      BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_actor_tokens_actor ON actor_tokens (actor_id);

-- 4. Channels & DMs
CREATE TABLE IF NOT EXISTS channels (
    id              TEXT PRIMARY KEY,
    workspace_id    TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    kind            TEXT NOT NULL CHECK (kind IN ('public', 'private', 'dm', 'group_dm')),
    name            TEXT NOT NULL,
    topic           TEXT NOT NULL DEFAULT '',
    dm_key          TEXT,
    created_by      TEXT NOT NULL REFERENCES actors(id),
    archived_at     BIGINT,
    created_at      BIGINT NOT NULL,
    UNIQUE (workspace_id, dm_key)
);
CREATE INDEX IF NOT EXISTS idx_channels_workspace ON channels (workspace_id, kind);

-- 5. Channel Memberships (uniform for humans and agents)
CREATE TABLE IF NOT EXISTS channel_members (
    workspace_id    TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    channel_id      TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE,
    actor_id        TEXT NOT NULL REFERENCES actors(id) ON DELETE CASCADE,
    role            TEXT NOT NULL DEFAULT 'member' CHECK (role IN ('owner', 'admin', 'member', 'guest')),
    muted           BOOLEAN NOT NULL DEFAULT FALSE,
    joined_at       BIGINT NOT NULL,
    PRIMARY KEY (channel_id, actor_id)
);
CREATE INDEX IF NOT EXISTS idx_channel_members_actor ON channel_members (actor_id, workspace_id);

-- 6. Monotonic Event Log (source of truth for WS fan-out & reconnect sync)
CREATE TABLE IF NOT EXISTS events (
    seq             BIGSERIAL PRIMARY KEY,
    id              TEXT NOT NULL UNIQUE,
    workspace_id    TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    channel_id      TEXT REFERENCES channels(id) ON DELETE CASCADE,
    actor_id        TEXT NOT NULL REFERENCES actors(id),
    type            TEXT NOT NULL,
    payload         JSONB NOT NULL,
    created_at      BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_events_workspace_seq ON events (workspace_id, seq);
CREATE INDEX IF NOT EXISTS idx_events_channel_seq ON events (channel_id, seq) WHERE channel_id IS NOT NULL;

-- 7. Messages & Threads (with generated Postgres FTS vector)
CREATE TABLE IF NOT EXISTS messages (
    id              TEXT PRIMARY KEY,
    seq             BIGINT NOT NULL DEFAULT 0,
    workspace_id    TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    channel_id      TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE,
    thread_root_id  TEXT REFERENCES messages(id) ON DELETE CASCADE,
    author_id       TEXT NOT NULL REFERENCES actors(id),
    body            TEXT NOT NULL,
    blocks          JSONB NOT NULL DEFAULT '[]'::jsonb,
    client_nonce    TEXT,
    reply_count     INTEGER NOT NULL DEFAULT 0,
    last_reply_at   BIGINT,
    edited_at       BIGINT,
    deleted_at      BIGINT,
    created_at      BIGINT NOT NULL,
    search_tsv      TSVECTOR GENERATED ALWAYS AS (to_tsvector('english', coalesce(body, ''))) STORED
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_messages_nonce ON messages (author_id, client_nonce) WHERE client_nonce IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_messages_channel_timeline ON messages (channel_id, seq DESC) WHERE thread_root_id IS NULL AND deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_messages_thread ON messages (thread_root_id, seq ASC) WHERE thread_root_id IS NOT NULL AND deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_messages_fts ON messages USING GIN (search_tsv);

-- 8. Reactions
CREATE TABLE IF NOT EXISTS reactions (
    workspace_id    TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    channel_id      TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE,
    message_id      TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
    actor_id        TEXT NOT NULL REFERENCES actors(id) ON DELETE CASCADE,
    emoji           TEXT NOT NULL,
    created_at      BIGINT NOT NULL,
    PRIMARY KEY (message_id, actor_id, emoji)
);

-- 9. Read Cursors (cross-device unread sync)
CREATE TABLE IF NOT EXISTS read_cursors (
    workspace_id    TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    actor_id        TEXT NOT NULL REFERENCES actors(id) ON DELETE CASCADE,
    channel_id      TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE,
    last_read_seq   BIGINT NOT NULL DEFAULT 0,
    manual_unread   BOOLEAN NOT NULL DEFAULT FALSE,
    updated_at      BIGINT NOT NULL,
    PRIMARY KEY (actor_id, channel_id)
);

-- 10. Media Attachments (stored in S3/MinIO/R2 via presigned URLs)
CREATE TABLE IF NOT EXISTS attachments (
    id              TEXT PRIMARY KEY,
    workspace_id    TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    channel_id      TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE,
    message_id      TEXT REFERENCES messages(id) ON DELETE SET NULL,
    uploader_id     TEXT NOT NULL REFERENCES actors(id),
    object_key      TEXT NOT NULL,
    filename        TEXT NOT NULL,
    mime_type       TEXT NOT NULL,
    byte_size       BIGINT NOT NULL,
    width           INTEGER,
    height          INTEGER,
    blurhash        TEXT NOT NULL DEFAULT '',
    created_at      BIGINT NOT NULL
);

-- 11. Jams (LiveKit Audio/Video Calls)
CREATE TABLE IF NOT EXISTS jams (
    id                  TEXT PRIMARY KEY,
    workspace_id        TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    channel_id          TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE,
    livekit_room        TEXT NOT NULL UNIQUE,
    title               TEXT NOT NULL DEFAULT '',
    status              TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'ended')),
    started_by          TEXT NOT NULL REFERENCES actors(id),
    started_at          BIGINT NOT NULL,
    ended_at            BIGINT,
    summary_message_id  TEXT REFERENCES messages(id) ON DELETE SET NULL
);
CREATE INDEX IF NOT EXISTS idx_jams_channel_active ON jams (channel_id, status);

-- 12. Live Jam Transcripts (searchable by both humans and AI agents)
CREATE TABLE IF NOT EXISTS jam_transcripts (
    id                  TEXT PRIMARY KEY,
    jam_id              TEXT NOT NULL REFERENCES jams(id) ON DELETE CASCADE,
    workspace_id        TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    channel_id          TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE,
    speaker_actor_id    TEXT REFERENCES actors(id) ON DELETE SET NULL,
    speaker_label       TEXT NOT NULL,
    text                TEXT NOT NULL,
    start_ms            BIGINT NOT NULL DEFAULT 0,
    end_ms              BIGINT NOT NULL DEFAULT 0,
    is_final            BOOLEAN NOT NULL DEFAULT TRUE,
    created_at          BIGINT NOT NULL,
    search_tsv          TSVECTOR GENERATED ALWAYS AS (to_tsvector('english', coalesce(text, ''))) STORED
);
CREATE INDEX IF NOT EXISTS idx_jam_transcripts_jam ON jam_transcripts (jam_id, start_ms ASC);
CREATE INDEX IF NOT EXISTS idx_jam_transcripts_fts ON jam_transcripts USING GIN (search_tsv);

-- 13. Blind-Wake Push Devices (APNs / FCM)
CREATE TABLE IF NOT EXISTS push_devices (
    id              TEXT PRIMARY KEY,
    workspace_id    TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    actor_id        TEXT NOT NULL REFERENCES actors(id) ON DELETE CASCADE,
    platform        TEXT NOT NULL CHECK (platform IN ('apns', 'fcm')),
    device_token    TEXT NOT NULL,
    blind_wake      BOOLEAN NOT NULL DEFAULT TRUE,
    created_at      BIGINT NOT NULL,
    UNIQUE (platform, device_token)
);
