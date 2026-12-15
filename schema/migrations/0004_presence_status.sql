-- Migration 0004: Custom actor status (text + emoji) for real-time presence

ALTER TABLE actors
    ADD COLUMN IF NOT EXISTS status_text TEXT NOT NULL DEFAULT '';

ALTER TABLE actors
    ADD COLUMN IF NOT EXISTS status_emoji TEXT NOT NULL DEFAULT '';
