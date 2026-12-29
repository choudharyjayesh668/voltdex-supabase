-- VoltDex pgTAP Security, RLS, Owner Binding & Import/Image Workflow Tests
-- Run locally with: npx supabase test db

BEGIN;
SELECT plan(42);

-- Helper UUIDs for synthetic auth users
INSERT INTO auth.users (id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
VALUES
    ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', 'authenticated', 'authenticated', 'owner-test@example.invalid', '', now(), '{}', '{}', now(), now()),
    ('bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb', 'authenticated', 'authenticated', 'tester-test@example.invalid', '', now(), '{}', '{}', now(), now())
ON CONFLICT (id) DO NOTHING;

-- Isolate owner-binding and image-count checks inside this rolled-back transaction so tests
-- pass identically on both fresh databases and pre-populated local dev databases without
-- weakening assertions or modifying state outside the transaction.
SELECT set_config('voltdex.base_assets', (SELECT COUNT(*)::TEXT FROM public.product_images), true);
SELECT set_config(
    'voltdex.base_orphans',
    (
        SELECT COUNT(*)::TEXT
        FROM public.product_images AS pi
        WHERE NOT EXISTS (
            SELECT 1
            FROM public.product_variants AS pv
            WHERE pv.image_asset_id = pi.id
        )
    ),
    true
);
DELETE FROM private.app_owner;

-- 1. Absent owner binding denies everyone
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', true);
SELECT set_config('request.jwt.claims', '{"sub":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","role":"authenticated"}', true);
SELECT is(public.is_current_user_owner(), FALSE, 'No owner binding denies even target user');
SELECT throws_ok($$SELECT public.admin_get_dashboard_summary()$$, '42501', NULL, 'Admin RPC denied when owner unbound');

-- Bind owner as postgres
RESET ROLE;
INSERT INTO private.app_owner (singleton, user_id) VALUES (TRUE, 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa');

-- 2. Verify private schema is inaccessible to anon and authenticated
SELECT ok(NOT has_schema_privilege('anon', 'private', 'USAGE'), 'anon cannot access private schema');
SELECT ok(NOT has_schema_privilege('authenticated', 'private', 'USAGE'), 'authenticated cannot access private schema');
SELECT ok(NOT has_table_privilege('anon', 'public.product_variants', 'SELECT'), 'anon has no SELECT on product_variants');
SELECT ok(NOT has_table_privilege('authenticated', 'public.product_variants', 'INSERT'), 'authenticated has no INSERT on product_variants');
SELECT ok(NOT has_table_privilege('authenticated', 'public.product_variants', 'UPDATE'), 'authenticated has no UPDATE on product_variants');
SELECT ok(NOT has_table_privilege('authenticated', 'public.product_variants', 'DELETE'), 'authenticated has no DELETE on product_variants');
SELECT ok(NOT has_function_privilege('anon', 'public.get_catalogue_version()', 'EXECUTE'), 'anon cannot execute get_catalogue_version');
SELECT ok(NOT has_function_privilege('anon', 'public.is_current_user_owner()', 'EXECUTE'), 'anon cannot execute is_current_user_owner');

-- 3. Verify anonymous user denied
SET LOCAL ROLE anon;
SELECT set_config('request.jwt.claim.sub', '', true);
SELECT set_config('request.jwt.claims', '{"role":"anon"}', true);
SELECT throws_ok($$SELECT * FROM public.companies$$, '42501', NULL, 'anon SELECT companies denied');
SELECT throws_ok($$SELECT * FROM public.product_variants$$, '42501', NULL, 'anon SELECT product_variants denied');

-- 4. Verify tester cannot access admin, private tables, or direct writes
RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb', true);
SELECT set_config('request.jwt.claims', '{"sub":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","role":"authenticated"}', true);
SELECT is(public.is_current_user_owner(), FALSE, 'Tester is not owner');
SELECT throws_ok($$SELECT public.admin_get_dashboard_summary()$$, '42501', NULL, 'Tester denied admin_get_dashboard_summary');
SELECT throws_ok($$SELECT * FROM public.admin_list_companies()$$, '42501', NULL, 'Tester denied admin_list_companies');
SELECT throws_ok($$SELECT public.admin_create_company('evil', 'Evil Co', TRUE)$$, '42501', NULL, 'Tester denied admin_create_company');
SELECT throws_ok($$SELECT public.admin_start_import_preview('voltline-demo', 'a.xlsx', repeat('a', 64), ARRAY[]::TEXT[], 1)$$, '42501', NULL, 'Tester denied import staging');
SELECT throws_ok($$SELECT * FROM private.app_owner$$, '42501', NULL, 'Tester denied private.app_owner');
SELECT is((SELECT COUNT(*)::INT FROM public.import_history), 0, 'Tester sees 0 import_history rows via RLS');
SELECT is((SELECT COUNT(*)::INT FROM public.fcm_catalogue_outbox), 0, 'Tester sees 0 fcm_catalogue_outbox rows via RLS');
SELECT throws_ok($$INSERT INTO public.companies (id, display_name) VALUES ('hack', 'Hack')$$, '42501', NULL, 'Tester cannot direct INSERT companies');

-- 5. Verify owner flows: create company, import staging/validation/publish/replay/no-op/stale
RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', true);
SELECT set_config('request.jwt.claims', '{"sub":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","role":"authenticated"}', true);
SELECT is(public.is_current_user_owner(), TRUE, 'Bound owner returns TRUE');

SELECT lives_ok($$SELECT * FROM public.admin_create_company('pgtap-co', 'pgTAP Synthetic Co', TRUE)$$, 'Owner creates company');

-- Stage 2-batch import with one NEW row and one NEW row with Indian-grouped price
DO $$
DECLARE
    v_start JSONB;
    v_pid UUID;
    v_b0 JSONB;
    v_b1 JSONB;
    v_fin JSONB;
    v_pub JSONB;
    v_replay JSONB;
    v_tok UUID := '99999999-9999-4999-8999-999999999999';
BEGIN
    v_start := public.admin_start_import_preview('pgtap-co', 'test.xlsx', repeat('1', 64), ARRAY['colour'], 2);
    v_pid := (v_start ->> 'preview_id')::UUID;

    v_b0 := public.admin_stage_import_batch(
        v_pid, 0, repeat('a', 64),
        jsonb_build_array(jsonb_build_object(
            'row_number', 2, 'variant_key', 'PT-001-WHT', 'product_code', '001',
            'product_name', 'Test Switch', 'category', 'Switches', 'colour', 'White',
            'price_inr', '1,25,000.50', 'price_type', 'DEMO_MRP', 'unit', 'Pcs', 'pack_quantity', '10'
        ))
    );
    ASSERT (v_b0 ->> 'valid_rows')::INT = 1, 'Batch 0 valid_rows should be 1';

    -- Idempotent retry of batch 0 succeeds
    v_b0 := public.admin_stage_import_batch(v_pid, 0, repeat('a', 64), '[]'::JSONB);
    ASSERT (v_b0 ->> 'duplicate_retry')::BOOLEAN = TRUE, 'Retry of batch 0 should return duplicate_retry=true';

    v_b1 := public.admin_stage_import_batch(
        v_pid, 1, repeat('b', 64),
        jsonb_build_array(jsonb_build_object(
            'row_number', 3, 'variant_key', 'PT-002-BLK', 'product_code', '002',
            'product_name', 'Test Socket', 'category', 'Sockets', 'colour', 'Black',
            'price_inr', '200.00', 'price_type', 'DEMO_MRP', 'unit', 'Pcs', 'pack_quantity', '5'
        ))
    );
    ASSERT (v_b1 ->> 'valid_rows')::INT = 1, 'Batch 1 valid_rows should be 1';

    v_fin := public.admin_finalize_import_preview(v_pid);
    ASSERT (v_fin ->> 'status') = 'READY', 'Finalized preview should be READY';
    ASSERT (v_fin ->> 'new_count')::INT = 2, 'Should detect 2 NEW rows';

    v_pub := public.admin_publish_import_preview(v_pid, v_tok);
    ASSERT (v_pub ->> 'version_incremented')::BOOLEAN = TRUE, 'Publish should bump version';
    ASSERT (v_pub ->> 'added_count')::INT = 2, 'Publish should add 2 rows';

    v_replay := public.admin_publish_import_preview(v_pid, v_tok);
    ASSERT (v_replay ->> 'was_replay')::BOOLEAN = TRUE, 'Same token replay returns prior result';
END $$;

SELECT is(
    (SELECT price_inr FROM public.product_variants WHERE company_id = 'pgtap-co' AND variant_key = 'PT-001-WHT'),
    125000.50::NUMERIC(12,2),
    'Indian grouped price stored with exact scale 2'
);

-- Verify different token cannot re-publish already published preview
DO $$
DECLARE
    v_pid UUID;
BEGIN
    v_pid := (public.admin_start_import_preview('pgtap-co', 'repub-check.xlsx', repeat('8', 64), ARRAY[]::TEXT[], 1) ->> 'preview_id')::UUID;
    PERFORM public.admin_stage_import_batch(v_pid, 0, repeat('8', 64),
        jsonb_build_array(jsonb_build_object(
            'row_number', 2, 'variant_key', 'PT-001-WHT', 'product_code', '001',
            'product_name', 'Test Switch', 'category', 'Switches',
            'price_inr', '125000.50', 'price_type', 'DEMO_MRP', 'unit', 'Pcs', 'pack_quantity', '10'
        )));
    PERFORM public.admin_finalize_import_preview(v_pid);
    PERFORM public.admin_publish_import_preview(v_pid, '12345678-1234-4234-8234-123456789012'::UUID);
    BEGIN
        PERFORM public.admin_publish_import_preview(v_pid, '87654321-1234-4234-8234-123456789012'::UUID);
        RAISE EXCEPTION 'Expected already-published preview to reject different token';
    EXCEPTION WHEN SQLSTATE '22023' THEN
        -- Expected rejection
    END;
END $$;
SELECT pass('Different publish token rejected for already-published preview');

SELECT lives_ok(
    $$
    SELECT public.admin_start_import_preview('pgtap-co', 'dup.xlsx', repeat('2', 64), ARRAY[]::TEXT[], 1)
    $$,
    'Can start second preview for duplicate/optional/no-op test'
);

-- Verify cross-batch duplicate variant_key detection
DO $$
DECLARE
    v_pid UUID;
    v_fin JSONB;
BEGIN
    v_pid := (public.admin_start_import_preview('pgtap-co', 'dupkey.xlsx', repeat('3', 64), ARRAY[]::TEXT[], 2) ->> 'preview_id')::UUID;
    PERFORM public.admin_stage_import_batch(v_pid, 0, repeat('c', 64),
        jsonb_build_array(jsonb_build_object(
            'row_number', 2, 'variant_key', 'DUP-KEY', 'product_code', '01',
            'product_name', 'Item A', 'category', 'Switches',
            'price_inr', '10.00', 'price_type', 'DEMO_MRP', 'unit', 'Pcs', 'pack_quantity', '1'
        )));
    PERFORM public.admin_stage_import_batch(v_pid, 1, repeat('d', 64),
        jsonb_build_array(jsonb_build_object(
            'row_number', 3, 'variant_key', 'dup-key', 'product_code', '02',
            'product_name', 'Item B', 'category', 'Switches',
            'price_inr', '20.00', 'price_type', 'DEMO_MRP', 'unit', 'Pcs', 'pack_quantity', '1'
        )));
    v_fin := public.admin_finalize_import_preview(v_pid);
    ASSERT (v_fin ->> 'status') = 'HAS_ERRORS', 'Cross-batch duplicate must block publish';
    ASSERT (v_fin ->> 'error_count')::INT = 1, 'Cross-batch duplicate must record 1 error';
END $$;

-- Verify NO_CHANGES does not bump version and omitted optional column preserves colour
DO $$
DECLARE
    v_ver_before BIGINT;
    v_ver_after BIGINT;
    v_pid UUID;
    v_pub JSONB;
    v_colour TEXT;
BEGIN
    SELECT version INTO v_ver_before FROM public.get_catalogue_version();
    v_pid := (public.admin_start_import_preview('pgtap-co', 'noop.xlsx', repeat('4', 64), ARRAY[]::TEXT[], 1) ->> 'preview_id')::UUID;
    PERFORM public.admin_stage_import_batch(v_pid, 0, repeat('e', 64),
        jsonb_build_array(jsonb_build_object(
            'row_number', 2, 'variant_key', 'PT-001-WHT', 'product_code', '001',
            'product_name', 'Test Switch', 'category', 'Switches',
            'price_inr', '125000.50', 'price_type', 'DEMO_MRP', 'unit', 'Pcs', 'pack_quantity', '10'
        )));
    PERFORM public.admin_finalize_import_preview(v_pid);
    v_pub := public.admin_publish_import_preview(v_pid, gen_random_uuid());
    SELECT version INTO v_ver_after FROM public.get_catalogue_version();
    ASSERT (v_pub ->> 'version_incremented')::BOOLEAN = FALSE, 'NO_CHANGES must not bump version';
    ASSERT v_ver_after = v_ver_before, 'Catalogue version unchanged on NO_CHANGES';
    SELECT colour INTO v_colour FROM public.product_variants WHERE company_id = 'pgtap-co' AND variant_key = 'PT-001-WHT';
    ASSERT v_colour = 'White', 'Omitted optional column must preserve existing value';
END $$;

-- Verify present blank optional column clears value
DO $$
DECLARE
    v_pid UUID;
    v_colour TEXT;
BEGIN
    v_pid := (public.admin_start_import_preview('pgtap-co', 'clear.xlsx', repeat('5', 64), ARRAY['colour'], 1) ->> 'preview_id')::UUID;
    PERFORM public.admin_stage_import_batch(v_pid, 0, repeat('f', 64),
        jsonb_build_array(jsonb_build_object(
            'row_number', 2, 'variant_key', 'PT-001-WHT', 'product_code', '001',
            'product_name', 'Test Switch', 'category', 'Switches', 'colour', '',
            'price_inr', '125000.50', 'price_type', 'DEMO_MRP', 'unit', 'Pcs', 'pack_quantity', '10'
        )));
    PERFORM public.admin_finalize_import_preview(v_pid);
    PERFORM public.admin_publish_import_preview(v_pid, gen_random_uuid());
    SELECT colour INTO v_colour FROM public.product_variants WHERE company_id = 'pgtap-co' AND variant_key = 'PT-001-WHT';
    ASSERT v_colour IS NULL, 'Present blank optional column must clear value to NULL';
END $$;

-- Verify tester can read active published product but NOT retired product directly
SELECT ok(
    (SELECT active FROM public.product_variants WHERE company_id = 'pgtap-co' AND variant_key = 'PT-001-WHT'),
    'Published variant is active'
);

-- Retire PT-002-BLK and check incremental cursor feed returns RETIRED
DO $$
DECLARE
    v_id UUID;
    v_ver_before BIGINT;
    v_ret JSONB;
    v_change_type TEXT;
BEGIN
    SELECT id INTO v_id FROM public.product_variants WHERE company_id = 'pgtap-co' AND variant_key = 'PT-002-BLK';
    SELECT version INTO v_ver_before FROM public.get_catalogue_version();
    v_ret := public.admin_retire_products('pgtap-co', ARRAY[v_id], 'Test retire');
    ASSERT (v_ret ->> 'retired_count')::INT = 1, 'Should retire 1 variant';
    SELECT change_type INTO v_change_type
    FROM public.get_product_changes_cursor(v_ver_before, (v_ret ->> 'catalogue_version')::BIGINT, NULL, NULL, 10)
    WHERE id = v_id;
    ASSERT v_change_type = 'RETIRED', 'Cursor changes feed should expose RETIRED';
END $$;

-- Tester sees active count exclude retired product
RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb', true);
SELECT set_config('request.jwt.claims', '{"sub":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","role":"authenticated"}', true);
SELECT is(
    (SELECT COUNT(*)::INT FROM public.product_variants WHERE company_id = 'pgtap-co'),
    1,
    'Tester sees only 1 active product after retirement'
);
SELECT ok(
    (SELECT COUNT(*)::INT FROM public.get_products_page(NULL, 100)) >= 1,
    'Tester can read keyset products page'
);

-- Image policies: owner inserts asset, tester sees only when attached to active variant
RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', true);
SELECT set_config('request.jwt.claims', '{"sub":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","role":"authenticated"}', true);
DO $$
DECLARE
    v_vid UUID;
    v_img JSONB;
BEGIN
    SELECT id INTO v_vid FROM public.product_variants WHERE company_id = 'pgtap-co' AND variant_key = 'PT-001-WHT';
    v_img := public.admin_publish_single_image(
        v_vid, NULL, 1, FALSE,
        jsonb_build_object(
            'asset_id', '77777777-7777-4777-8777-777777777777',
            'content_sha256', repeat('9', 64),
            'thumb_storage_key', '77/77/77777777-7777-4777-8777-777777777777-thumb.webp',
            'detail_storage_key', '77/77/77777777-7777-4777-8777-777777777777-detail.webp',
            'thumb_bytes', 1024, 'detail_bytes', 8192, 'original_bytes', 24000,
            'original_format', 'JPEG', 'source_width', 1000, 'source_height', 1000,
            'thumb_width', 128, 'thumb_height', 128, 'detail_width', 1000, 'detail_height', 1000,
            'has_alpha', FALSE
        )
    );
    ASSERT (v_img ->> 'version_incremented')::BOOLEAN = TRUE, 'Image publish bumps version';
END $$;

-- Verify storage usage RPC reports exactly +1 image asset over baseline
SELECT is(
    ((public.admin_get_storage_usage()) ->> 'asset_count')::INT - current_setting('voltdex.base_assets')::INT,
    1,
    'Storage usage reports exactly 1 new image asset'
);

-- Verify private bucket exists and is NOT public
RESET ROLE;
SELECT is(
    (SELECT public FROM storage.buckets WHERE id = 'product-images'),
    FALSE,
    'product-images bucket must be private'
);

-- Revoking owner immediately blocks next privileged operation
DELETE FROM private.app_owner WHERE singleton = TRUE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', true);
SELECT set_config('request.jwt.claims', '{"sub":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","role":"authenticated"}', true);
SELECT is(public.is_current_user_owner(), FALSE, 'Revoked owner returns FALSE immediately');
SELECT throws_ok($$SELECT public.admin_get_dashboard_summary()$$, '42501', NULL, 'Revoked owner denied admin RPC');

-- Verify additional RLS & RPC invariants
RESET ROLE;
INSERT INTO private.app_owner (singleton, user_id) VALUES (TRUE, 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa');

-- Verify tester cannot see private/orphan images
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb', true);
SELECT set_config('request.jwt.claims', '{"sub":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","role":"authenticated"}', true);
SELECT is((SELECT COUNT(*)::INT FROM public.product_images WHERE id = '77777777-7777-4777-8777-777777777777'), 1, 'Tester can see image attached to active variant');
SELECT throws_ok($$SELECT public.admin_cleanup_orphan_image_records()$$, '42501', NULL, 'Tester denied orphan cleanup RPC');
SELECT throws_ok($$SELECT public.admin_get_storage_usage()$$, '42501', NULL, 'Tester denied storage usage RPC');
SELECT throws_ok($$SELECT * FROM public.admin_list_live_storage_keys()$$, '42501', NULL, 'Tester denied live storage keys RPC');

-- Verify owner can remove image, turning asset into orphan, and tester can no longer see it
RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', true);
SELECT set_config('request.jwt.claims', '{"sub":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","role":"authenticated"}', true);
SELECT lives_ok(
    $$SELECT public.admin_remove_product_image(
        (SELECT id FROM public.product_variants WHERE company_id = 'pgtap-co' AND variant_key = 'PT-001-WHT'),
        '77777777-7777-4777-8777-777777777777'::UUID,
        2
    )$$,
    'Owner removes product image cleanly'
);
SELECT is(
    ((public.admin_get_storage_usage()) ->> 'orphan_count')::INT - current_setting('voltdex.base_orphans')::INT,
    1,
    'Removed image becomes orphan'
);

-- Verify tester cannot see unreferenced orphan image metadata
RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb', true);
SELECT set_config('request.jwt.claims', '{"sub":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","role":"authenticated"}', true);
SELECT is((SELECT COUNT(*)::INT FROM public.product_images WHERE id = '77777777-7777-4777-8777-777777777777'), 0, 'Tester cannot see unreferenced orphan image');

-- Verify owner cleanup deletes orphan record and returns keys for storage deletion
RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', true);
SELECT set_config('request.jwt.claims', '{"sub":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","role":"authenticated"}', true);
SELECT is(
    ((public.admin_cleanup_orphan_image_records()) ->> 'db_records_removed')::INT,
    current_setting('voltdex.base_orphans')::INT + 1,
    'Orphan cleanup removes test orphan DB record'
);
SELECT is(
    ((public.admin_get_storage_usage()) ->> 'asset_count')::INT,
    current_setting('voltdex.base_assets')::INT - current_setting('voltdex.base_orphans')::INT,
    'Zero test assets and zero orphans remain after orphan cleanup'
);

SELECT * FROM finish();
ROLLBACK;
