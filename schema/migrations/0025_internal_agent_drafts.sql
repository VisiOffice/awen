-- Migration 0025: Allow internal-note agent drafts on external threads
ALTER TABLE agent_drafts
    ADD COLUMN IF NOT EXISTS internal BOOLEAN NOT NULL DEFAULT FALSE;
