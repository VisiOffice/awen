-- Record which Accounts sign-in (OIDC sid) minted each native device token, so
-- back-channel logout from accounts.visioffice.app can end desktop and mobile
-- sign-ins as well as browser sessions.
ALTER TABLE device_tokens ADD COLUMN IF NOT EXISTS sid TEXT NOT NULL DEFAULT '';
CREATE INDEX IF NOT EXISTS idx_device_tokens_sid ON device_tokens (sid) WHERE revoked_at IS NULL AND sid <> '';
