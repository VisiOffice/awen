CREATE TABLE IF NOT EXISTS reminders (
    id TEXT PRIMARY KEY,
    workspace_id TEXT NOT NULL,
    channel_id TEXT NOT NULL,
    actor_id TEXT NOT NULL,
    text TEXT NOT NULL,
    remind_at BIGINT NOT NULL,
    delivered_at BIGINT NOT NULL DEFAULT 0,
    created_at BIGINT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_reminders_actor_pending
    ON reminders (actor_id, delivered_at, remind_at);

CREATE INDEX IF NOT EXISTS idx_reminders_due
    ON reminders (delivered_at, remind_at);

CREATE TABLE IF NOT EXISTS scheduled_messages (
    id TEXT PRIMARY KEY,
    workspace_id TEXT NOT NULL,
    channel_id TEXT NOT NULL,
    thread_root_id TEXT NOT NULL DEFAULT '',
    author_id TEXT NOT NULL,
    body TEXT NOT NULL,
    send_at BIGINT NOT NULL,
    sent_at BIGINT NOT NULL DEFAULT 0,
    canceled_at BIGINT NOT NULL DEFAULT 0,
    created_at BIGINT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_scheduled_messages_author_pending
    ON scheduled_messages (author_id, sent_at, canceled_at, send_at);

CREATE INDEX IF NOT EXISTS idx_scheduled_messages_due
    ON scheduled_messages (sent_at, canceled_at, send_at);
