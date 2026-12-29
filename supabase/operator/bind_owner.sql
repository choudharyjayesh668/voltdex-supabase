-- ============================================================================
-- VoltDex Operator-Only Owner Binding Template
-- ============================================================================
-- DO NOT place this file inside supabase/migrations/.
-- DO NOT commit a real UUID, email, password, or token into Git.
--
-- Procedure for initial hosted test setup:
--   1. Keep public signups DISABLED in Supabase Auth.
--   2. In Supabase Dashboard -> Authentication -> Users -> Add user, create the
--      owner account manually with a unique VoltDex password.
--   3. Copy the new user's exact UUID directly from the Users table.
--   4. Run ONLY the INSERT statement below in the Supabase SQL Editor after
--      replacing <OWNER_AUTH_USER_UUID>.
--      If an owner binding already exists, this statement intentionally fails
--      with a primary-key conflict for manual review.
--   5. Sign into the VoltDex Android app as the owner and verify Admin appears.
--   6. Only AFTER verification, enable tester signups for isolated testing.

-- Bind initial owner (fails closed if a binding already exists):
INSERT INTO private.app_owner (singleton, user_id)
VALUES (TRUE, '<OWNER_AUTH_USER_UUID>'::UUID);

-- ----------------------------------------------------------------------------
-- Verify current binding (operator SQL editor only):
-- ----------------------------------------------------------------------------
-- SELECT singleton, user_id, bound_at FROM private.app_owner;

-- ----------------------------------------------------------------------------
-- Emergency revoke owner access (blocks the next privileged call immediately):
-- ----------------------------------------------------------------------------
-- DELETE FROM private.app_owner WHERE singleton = TRUE;

-- ----------------------------------------------------------------------------
-- Controlled owner transfer (replace BOTH placeholders manually):
-- ----------------------------------------------------------------------------
-- BEGIN;
--   DELETE FROM private.app_owner
--    WHERE singleton = TRUE
--      AND user_id = '<OLD_OWNER_AUTH_USER_UUID>'::UUID;
--   INSERT INTO private.app_owner (singleton, user_id)
--   VALUES (TRUE, '<NEW_OWNER_AUTH_USER_UUID>'::UUID);
-- COMMIT;
