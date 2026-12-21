-- Migration 0022: Thread reaction triggers for external agents (#112).

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        WHERE t.relname = 'agent_triggers'
          AND pg_table_is_visible(t.oid)
          AND c.conname = 'agent_triggers_kind_check'
          AND pg_get_constraintdef(c.oid) LIKE '%thread_reaction%'
    ) THEN
        ALTER TABLE agent_triggers DROP CONSTRAINT IF EXISTS agent_triggers_kind_check;
        ALTER TABLE agent_triggers ADD CONSTRAINT agent_triggers_kind_check
            CHECK (kind IN (
                'mention',
                'dm',
                'thread_reply',
                'thread_reaction',
                'suggestion_accepted',
                'automation_run',
                'channel_activity',
                'sync_mention',
                'sync_ended'
            ));
    END IF;
END $$;

ALTER TABLE agent_triggers
    ADD COLUMN IF NOT EXISTS reaction_actor_id TEXT REFERENCES actors(id) ON DELETE SET NULL;

ALTER TABLE agent_triggers
    ADD COLUMN IF NOT EXISTS reaction_emoji TEXT NOT NULL DEFAULT '';

ALTER TABLE agent_triggers
    ADD COLUMN IF NOT EXISTS reaction_action TEXT NOT NULL DEFAULT ''
    CHECK (reaction_action IN ('', 'added', 'removed'));

-- Narrow the per-(agent, message) dedup index so multiple reactions (different emoji,
-- remove+re-add, or different reacting users) on the same root message are not blocked.
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_index ix
        JOIN pg_class i ON i.oid = ix.indexrelid
        JOIN pg_class t ON t.oid = ix.indrelid
        WHERE t.relname = 'agent_triggers'
          AND pg_table_is_visible(t.oid)
          AND i.relname = 'idx_agent_triggers_dedup'
          AND pg_get_indexdef(i.oid) LIKE '%thread_reaction%'
    ) THEN
        DROP INDEX IF EXISTS idx_agent_triggers_dedup;
        CREATE UNIQUE INDEX idx_agent_triggers_dedup
            ON agent_triggers (agent_actor_id, message_id)
            WHERE message_id IS NOT NULL AND kind <> 'thread_reaction';
    END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS idx_agent_triggers_reaction_dedup
    ON agent_triggers (agent_actor_id, message_id, reaction_actor_id, reaction_emoji, source_seq)
    WHERE message_id IS NOT NULL AND kind = 'thread_reaction';
