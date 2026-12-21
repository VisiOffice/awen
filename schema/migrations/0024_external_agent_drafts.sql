-- Migration 0024: External-delivery agent drafts (approve/edit/discard callback and voiding, #115)

-- 1. Extend agent_drafts with external delivery metadata and widen state CHECK idempotently.
ALTER TABLE agent_drafts
    ADD COLUMN IF NOT EXISTS delivery_mode TEXT NOT NULL DEFAULT 'awen' CHECK (delivery_mode IN ('awen', 'external'));

ALTER TABLE agent_drafts
    ADD COLUMN IF NOT EXISTS external_ref TEXT NOT NULL DEFAULT '';

ALTER TABLE agent_drafts
    ADD COLUMN IF NOT EXISTS edited BOOLEAN NOT NULL DEFAULT FALSE;

ALTER TABLE agent_drafts
    ADD COLUMN IF NOT EXISTS delivery_error TEXT NOT NULL DEFAULT '';

ALTER TABLE agent_drafts
    ADD COLUMN IF NOT EXISTS void_reason TEXT NOT NULL DEFAULT '';

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        WHERE t.relname = 'agent_drafts'
          AND pg_table_is_visible(t.oid)
          AND c.conname = 'agent_drafts_state_check'
          AND pg_get_constraintdef(c.oid) LIKE '%sending%'
          AND pg_get_constraintdef(c.oid) LIKE '%failed%'
          AND pg_get_constraintdef(c.oid) LIKE '%voided%'
    ) THEN
        ALTER TABLE agent_drafts DROP CONSTRAINT IF EXISTS agent_drafts_state_check;
        ALTER TABLE agent_drafts ADD CONSTRAINT agent_drafts_state_check
            CHECK (state IN ('pending', 'sending', 'sent', 'edited_sent', 'discarded', 'failed', 'voided'));
    END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_agent_drafts_channel_active
    ON agent_drafts (channel_id, created_at ASC)
    WHERE state IN ('pending', 'sending', 'failed');

-- 2. Extend agent_triggers to support `draft_resolved` triggers (keeping `thread_reaction`
--    in the allowed set so this migration merges cleanly with 0022_thread_reaction_triggers.sql).
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        WHERE t.relname = 'agent_triggers'
          AND pg_table_is_visible(t.oid)
          AND c.conname = 'agent_triggers_kind_check'
          AND pg_get_constraintdef(c.oid) LIKE '%draft_resolved%'
          AND pg_get_constraintdef(c.oid) LIKE '%thread_reaction%'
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
                'sync_ended',
                'thread_reaction',
                'draft_resolved'
            ));
    END IF;
END $$;

ALTER TABLE agent_triggers
    ADD COLUMN IF NOT EXISTS draft_id TEXT REFERENCES agent_drafts(id) ON DELETE SET NULL;

ALTER TABLE agent_triggers
    ADD COLUMN IF NOT EXISTS draft_decision TEXT NOT NULL DEFAULT '';

ALTER TABLE agent_triggers
    ADD COLUMN IF NOT EXISTS draft_edited BOOLEAN NOT NULL DEFAULT FALSE;

ALTER TABLE agent_triggers
    ADD COLUMN IF NOT EXISTS draft_body TEXT NOT NULL DEFAULT '';

ALTER TABLE agent_triggers
    ADD COLUMN IF NOT EXISTS external_ref TEXT NOT NULL DEFAULT '';

ALTER TABLE agent_triggers
    ADD COLUMN IF NOT EXISTS resolver_actor_id TEXT NOT NULL DEFAULT '';

ALTER TABLE agent_triggers
    ADD COLUMN IF NOT EXISTS resolver_accounts_subject TEXT NOT NULL DEFAULT '';

CREATE INDEX IF NOT EXISTS idx_agent_triggers_draft
    ON agent_triggers (draft_id)
    WHERE draft_id IS NOT NULL;
