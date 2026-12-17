-- Migration 0020: Agents in Syncs — sync_mention and sync_ended triggers (#60).

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        WHERE t.relname = 'agent_triggers'
          AND pg_table_is_visible(t.oid)
          AND c.conname = 'agent_triggers_kind_check'
          AND pg_get_constraintdef(c.oid) LIKE '%sync_mention%'
          AND pg_get_constraintdef(c.oid) LIKE '%sync_ended%'
    ) THEN
        ALTER TABLE agent_triggers DROP CONSTRAINT IF EXISTS agent_triggers_kind_check;
        ALTER TABLE agent_triggers ADD CONSTRAINT agent_triggers_kind_check
            CHECK (kind IN (
                'mention',
                'dm',
                'thread_reply',
                'suggestion_accepted',
                'automation_run',
                'channel_activity',
                'sync_mention',
                'sync_ended'
            ));
    END IF;
END $$;

ALTER TABLE agent_triggers
    ADD COLUMN IF NOT EXISTS jam_id TEXT REFERENCES jams(id) ON DELETE SET NULL;

ALTER TABLE agent_triggers
    ADD COLUMN IF NOT EXISTS transcript_id TEXT REFERENCES jam_transcripts(id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS idx_agent_triggers_agent_jam_kind
    ON agent_triggers (agent_actor_id, jam_id, kind, created_at DESC)
    WHERE jam_id IS NOT NULL;
