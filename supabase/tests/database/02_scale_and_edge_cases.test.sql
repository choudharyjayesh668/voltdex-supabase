-- VoltDex pgTAP Scale & Precision Test (10,000 synthetic rows staged in 20 batches of 500)
-- Run locally with: npx supabase test db

BEGIN;
SELECT plan(5);

INSERT INTO auth.users (id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
VALUES ('cccccccc-cccc-4ccc-8ccc-cccccccccccc', 'authenticated', 'authenticated', 'scale-owner@example.invalid', '', now(), '{}', '{}', now(), now())
ON CONFLICT (id) DO NOTHING;

SELECT set_config('voltdex.base_staging_rows', (SELECT COUNT(*)::TEXT FROM private.import_staging_rows), true);

INSERT INTO private.app_owner (singleton, user_id) VALUES (TRUE, 'cccccccc-cccc-4ccc-8ccc-cccccccccccc')
ON CONFLICT (singleton) DO UPDATE SET user_id = EXCLUDED.user_id;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'cccccccc-cccc-4ccc-8ccc-cccccccccccc', true);
SELECT set_config('request.jwt.claims', '{"sub":"cccccccc-cccc-4ccc-8ccc-cccccccccccc","role":"authenticated"}', true);

SELECT lives_ok($$SELECT * FROM public.admin_create_company('scale-co', 'Scale Test Co', TRUE)$$, 'Create scale company');

DO $$
DECLARE
    v_pid UUID;
    v_batch INT;
    v_rows JSONB;
    v_fin JSONB;
    v_pub JSONB;
    v_t0 TIMESTAMPTZ;
    v_t1 TIMESTAMPTZ;
BEGIN
    v_t0 := clock_timestamp();
    v_pid := (public.admin_start_import_preview('scale-co', 'scale-10k.xlsx', repeat('7', 64), ARRAY['colour'], 20) ->> 'preview_id')::UUID;

    FOR v_batch IN 0..19 LOOP
        SELECT jsonb_agg(
            jsonb_build_object(
                'row_number', (v_batch * 500) + g + 1,
                'variant_key', 'SCL-' || LPAD(((v_batch * 500) + g)::TEXT, 5, '0'),
                'product_code', 'P' || LPAD((((v_batch * 500) + g) / 2)::TEXT, 5, '0'),
                'product_name', 'Synthetic Scale Product ' || ((v_batch * 500) + g),
                'category', CASE WHEN g % 3 = 0 THEN 'Switches' WHEN g % 3 = 1 THEN 'Sockets' ELSE 'MCBs' END,
                'colour', CASE WHEN g % 2 = 0 THEN 'White' ELSE 'Black' END,
                'price_inr', ((100 + g) || '.' || LPAD((g % 100)::TEXT, 2, '0')),
                'price_type', 'DEMO_MRP',
                'unit', 'Pcs',
                'pack_quantity', '10'
            )
        )
        INTO v_rows
        FROM generate_series(1, 500) AS g;

        PERFORM public.admin_stage_import_batch(
            v_pid,
            v_batch,
            encode(digest(v_batch::TEXT, 'sha256'), 'hex'),
            v_rows
        );
    END LOOP;

    v_fin := public.admin_finalize_import_preview(v_pid);
    ASSERT (v_fin ->> 'status') = 'READY', '10k preview must be READY';
    ASSERT (v_fin ->> 'new_count')::INT = 10000, '10k preview must detect 10,000 NEW rows';

    v_pub := public.admin_publish_import_preview(v_pid, gen_random_uuid());
    ASSERT (v_pub ->> 'added_count')::INT = 10000, '10k publish must insert 10,000 rows';
    v_t1 := clock_timestamp();
    RAISE NOTICE '10,000 rows staged+finalized+published in % ms', EXTRACT(EPOCH FROM (v_t1 - v_t0)) * 1000;
END $$;

SELECT is(
    (SELECT COUNT(*)::INT FROM public.product_variants WHERE company_id = 'scale-co'),
    10000,
    '10,000 variants present in live table'
);

SELECT is(
    (SELECT price_inr FROM public.product_variants WHERE company_id = 'scale-co' AND variant_key = 'SCL-00001'),
    101.01::NUMERIC(12,2),
    'Exact decimal INR precision preserved'
);

SELECT is(
    (SELECT COUNT(*)::INT FROM public.get_products_page(NULL, 100)),
    100,
    'Keyset page returns capped 100 rows'
);

RESET ROLE;
SELECT is(
    (SELECT COUNT(*)::INT FROM private.import_staging_rows),
    current_setting('voltdex.base_staging_rows')::INT,
    'Staging rows cleaned up immediately after publish'
);

SELECT * FROM finish();
ROLLBACK;
