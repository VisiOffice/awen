-- Link Awen agent profiles to VisiOffice Accounts agent identities (#81).
ALTER TABLE agent_profiles
    ADD COLUMN IF NOT EXISTS accounts_agent_id TEXT;

CREATE INDEX IF NOT EXISTS idx_agent_profiles_accounts_agent_id
    ON agent_profiles (accounts_agent_id)
    WHERE accounts_agent_id IS NOT NULL;
