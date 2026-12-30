-- VoltDex pgTAP Tests — Company Logos Storage, RLS & RPC Security
-- Run locally with: npx supabase test db

BEGIN;
SELECT plan(20);

INSERT INTO auth.users (id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
VALUES
    ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', 'authenticated', 'authenticated', 'owner-logo-test@example.invalid', '', now(), '{}', '{}', now(), now()),
    ('bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb', 'authenticated', 'authenticated', 'user-logo-test@example.invalid', '', now(), '{}', '{}', now(), now())
ON CONFLICT (id) DO NOTHING;

DELETE FROM private.app_owner;
INSERT INTO private.app_owner (singleton, user_id) VALUES (TRUE, 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa');

-- 1. Bucket privacy and function privileges
SELECT is((SELECT public FROM storage.buckets WHERE id = 'company-logos'), FALSE, 'company-logos bucket must be private');
SELECT ok(NOT has_function_privilege('anon', 'public.list_active_company_logos()', 'EXECUTE'), 'anon denied list_active_company_logos');
SELECT ok(NOT has_function_privilege('anon', 'public.admin_set_company_logo(text,text,text,integer)', 'EXECUTE'), 'anon denied admin_set_company_logo');
SELECT ok(NOT has_function_privilege('anon', 'public.admin_remove_company_logo(text,integer)', 'EXECUTE'), 'anon denied admin_remove_company_logo');

-- Create active and inactive synthetic companies + fake storage objects
INSERT INTO public.companies (id, display_name, active)
VALUES
    ('logo-active-co', 'Logo Active Co', TRUE),
    ('logo-inactive-co', 'Logo Inactive Co', FALSE);

INSERT INTO storage.objects (bucket_id, name, owner, metadata)
VALUES
    ('company-logos', 'logo-active-co/v1-test.webp', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', '{}'::JSONB),
    ('company-logos', 'logo-active-co/v2-test.webp', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', '{}'::JSONB),
    ('company-logos', 'logo-inactive-co/v1-test.webp', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', '{}'::JSONB);

-- 2. Regular user denied all owner logo RPCs
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb', true);
SELECT set_config('request.jwt.claims', '{"sub":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","role":"authenticated"}', true);
SELECT throws_ok($$SELECT * FROM public.admin_list_company_logos()$$, '42501', NULL, 'Regular user denied admin_list_company_logos');
SELECT throws_ok($$SELECT public.admin_set_company_logo('logo-active-co', 'logo-active-co/v1-test.webp', repeat('a', 64), 0)$$, '42501', NULL, 'Regular user denied admin_set_company_logo');
SELECT throws_ok($$SELECT public.admin_remove_company_logo('logo-active-co', 0)$$, '42501', NULL, 'Regular user denied admin_remove_company_logo');

-- 3. Owner rejects missing storage file & cross-company prefix
RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', true);
SELECT set_config('request.jwt.claims', '{"sub":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","role":"authenticated"}', true);
SELECT throws_ok(
    $$SELECT public.admin_set_company_logo('logo-active-co', 'logo-active-co/missing.webp', repeat('a', 64), 0)$$,
    'P0002', NULL, 'Cannot publish logo metadata before uploading object'
);
SELECT throws_ok(
    $$SELECT public.admin_set_company_logo('logo-active-co', 'logo-inactive-co/v1-test.webp', repeat('a', 64), 0)$$,
    '22023', NULL, 'Rejects storage key belonging to another company'
);

-- 4. Owner sets active and inactive logos without bumping catalogue_version
SELECT set_config('voltdex.ver_before', (SELECT version::TEXT FROM public.get_catalogue_version()), true);
SELECT is(
    ((public.admin_set_company_logo('logo-active-co', 'logo-active-co/v1-test.webp', repeat('a', 64), 0)) ->> 'logo_version')::INT,
    1, 'First publish sets logo_version = 1'
);
SELECT lives_ok(
    $$SELECT public.admin_set_company_logo('logo-inactive-co', 'logo-inactive-co/v1-test.webp', repeat('b', 64), 0)$$,
    'Owner sets logo for inactive company'
);
SELECT is(
    (SELECT version::TEXT FROM public.get_catalogue_version()),
    current_setting('voltdex.ver_before'),
    'Setting company logo does not bump product catalogue_version'
);

-- 5. Optimistic concurrency rejects stale expected_logo_version
SELECT throws_ok(
    $$SELECT public.admin_set_company_logo('logo-active-co', 'logo-active-co/v2-test.webp', repeat('c', 64), 0)$$,
    '40001', NULL, 'Stale expected_logo_version rejected on replace'
);

-- 6. Owner replaces logo cleanly and gets previous_storage_key
SELECT is(
    (public.admin_set_company_logo('logo-active-co', 'logo-active-co/v2-test.webp', repeat('c', 64), 1)) ->> 'previous_storage_key',
    'logo-active-co/v1-test.webp',
    'Replace returns previous_storage_key for cleanup'
);

-- 7. Regular user sees ONLY published active-company logo (not old v1 or inactive company)
RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb', true);
SELECT set_config('request.jwt.claims', '{"sub":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","role":"authenticated"}', true);
SELECT is(
    (SELECT COUNT(*)::INT FROM public.list_active_company_logos() WHERE company_id IN ('logo-active-co', 'logo-inactive-co')),
    1, 'Regular user sees only active company logo via RPC'
);
SELECT is(
    (SELECT COUNT(*)::INT FROM storage.objects WHERE bucket_id = 'company-logos' AND name IN ('logo-active-co/v1-test.webp', 'logo-active-co/v2-test.webp', 'logo-inactive-co/v1-test.webp')),
    1, 'Regular user storage RLS permits only published active company logo'
);
SELECT is(
    (SELECT name FROM storage.objects WHERE bucket_id = 'company-logos' AND name IN ('logo-active-co/v1-test.webp', 'logo-active-co/v2-test.webp', 'logo-inactive-co/v1-test.webp')),
    'logo-active-co/v2-test.webp',
    'Regular user sees latest published v2 object'
);

-- 8. Owner removes logo and regular user sees 0 rows & 0 objects
RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', true);
SELECT set_config('request.jwt.claims', '{"sub":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","role":"authenticated"}', true);
SELECT is(
    (public.admin_remove_company_logo('logo-active-co', 2)) ->> 'removed_storage_key',
    'logo-active-co/v2-test.webp',
    'Remove returns removed_storage_key for cleanup'
);

RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb', true);
SELECT set_config('request.jwt.claims', '{"sub":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","role":"authenticated"}', true);
SELECT is(
    (SELECT COUNT(*)::INT FROM public.list_active_company_logos() WHERE company_id = 'logo-active-co'),
    0, 'Regular user sees 0 logos after removal'
);
SELECT is(
    (SELECT COUNT(*)::INT FROM storage.objects WHERE bucket_id = 'company-logos' AND name = 'logo-active-co/v2-test.webp'),
    0, 'Regular user loses storage read access after removal'
);

SELECT * FROM finish();
ROLLBACK;
