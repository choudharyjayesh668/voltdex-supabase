-- VoltDex Supabase Migration 0004 — Excel Import Staging/Publish & Image Management RPCs
--
-- Excel import flow (all owner-checked via private.require_owner()):
--   1. admin_start_import_preview(...)       -> creates STAGING preview (30 min TTL)
--   2. admin_stage_import_batch(...)         -> retry-safe batched staging + full server-side validation
--   3. admin_finalize_import_preview(...)    -> manifest check, cross-batch duplicate check, diff calc, seal
--   4. admin_get_import_preview*(...)        -> summary, diffs, errors
--   5. admin_publish_import_preview(...)     -> single atomic transaction w/ advisory lock, set-based writes
--   6. admin_cancel_import_preview(...)      -> atomic cancel & staging cleanup
--
-- Image management flow (all owner-checked via private.require_owner()):
--   - Content-addressed SHA-256 deduplication
--   - Single, bulk, shared assignment, removal, orphan cleanup, and storage usage stats
--   - Shared advisory publish lock guarantees consistency with Excel imports

-- ============================================================================
-- Helper: clean up expired staging previews
-- ============================================================================
CREATE OR REPLACE FUNCTION private.cleanup_expired_previews_internal()
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_deleted INTEGER;
BEGIN
    WITH doomed AS (
        DELETE FROM private.import_previews AS p
        WHERE p.status IN ('STAGING', 'READY', 'HAS_ERRORS', 'EXPIRED', 'CANCELLED')
          AND p.expires_at < pg_catalog.now()
        RETURNING 1
    )
    SELECT COUNT(*) INTO v_deleted FROM doomed;
    RETURN COALESCE(v_deleted, 0);
END;
$$;

-- ============================================================================
-- Excel Import RPCs
-- ============================================================================
CREATE OR REPLACE FUNCTION public.admin_start_import_preview(
    p_company_id TEXT,
    p_original_filename TEXT,
    p_file_sha256 TEXT,
    p_present_optional_columns TEXT[],
    p_expected_batch_count INTEGER
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_company public.companies%ROWTYPE;
    v_sha TEXT;
    v_filename TEXT;
    v_base_ver BIGINT;
    v_now TIMESTAMPTZ := pg_catalog.now();
    v_expires TIMESTAMPTZ := v_now + INTERVAL '30 minutes';
    v_allowed_optional TEXT[] := ARRAY['series', 'description', 'colour', 'current_rating', 'voltage', 'modules'];
    v_clean_optional TEXT[] := ARRAY[]::TEXT[];
    v_col TEXT;
    v_preview_id UUID;
BEGIN
    v_actor := private.require_owner();
    PERFORM private.cleanup_expired_previews_internal();

    SELECT * INTO v_company FROM public.companies AS c WHERE c.id = p_company_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Company not found: %', p_company_id USING ERRCODE = 'P0002';
    END IF;
    IF NOT v_company.active THEN
        RAISE EXCEPTION 'Cannot import into an inactive company. Reactivate it first.' USING ERRCODE = '22023';
    END IF;

    v_sha := LOWER(pg_catalog.btrim(COALESCE(p_file_sha256, '')));
    IF v_sha !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'Invalid workbook SHA-256 digest.' USING ERRCODE = '22023';
    END IF;

    IF p_expected_batch_count IS NULL OR p_expected_batch_count < 0 OR p_expected_batch_count > 2000 THEN
        RAISE EXCEPTION 'Expected batch count out of bounds.' USING ERRCODE = '22023';
    END IF;

    v_filename := LEFT(
        COALESCE(
            NULLIF(pg_catalog.regexp_replace(COALESCE(p_original_filename, ''), '.*[\\/]', ''), ''),
            'upload.xlsx'
        ),
        255
    );
    v_filename := pg_catalog.regexp_replace(v_filename, E'[\\r\\n\\t]', '', 'g');

    IF p_present_optional_columns IS NOT NULL THEN
        FOREACH v_col IN ARRAY p_present_optional_columns LOOP
            v_col := LOWER(pg_catalog.btrim(COALESCE(v_col, '')));
            IF v_col = ANY(v_allowed_optional) AND NOT (v_col = ANY(v_clean_optional)) THEN
                v_clean_optional := pg_catalog.array_append(v_clean_optional, v_col);
            END IF;
        END LOOP;
    END IF;

    SELECT cv.version INTO v_base_ver
    FROM public.catalogue_versions AS cv
    ORDER BY cv.version DESC
    LIMIT 1;
    v_base_ver := COALESCE(v_base_ver, 0);

    INSERT INTO private.import_previews (
        owner_user_id, company_id, company_display_name, original_filename,
        file_sha256, base_catalogue_version, present_optional_columns,
        expected_batch_count, status, created_at, expires_at
    )
    VALUES (
        v_actor, v_company.id, v_company.display_name, v_filename,
        v_sha, v_base_ver, v_clean_optional,
        p_expected_batch_count, 'STAGING', v_now, v_expires
    )
    RETURNING id INTO v_preview_id;

    RETURN jsonb_build_object(
        'preview_id', v_preview_id,
        'company_id', v_company.id,
        'company_display_name', v_company.display_name,
        'base_catalogue_version', v_base_ver,
        'expires_at', v_expires,
        'status', 'STAGING'
    );
END;
$$;

-- Retry-safe idempotent batch ingestion with full server-side validation.
CREATE OR REPLACE FUNCTION public.admin_stage_import_batch(
    p_preview_id UUID,
    p_batch_index INTEGER,
    p_batch_sha256 TEXT,
    p_rows JSONB
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_preview private.import_previews%ROWTYPE;
    v_sha TEXT;
    v_existing_sha TEXT;
    v_elem JSONB;
    v_batch_row_count INTEGER := 0;
    v_row_num INTEGER;
    v_variant_key TEXT;
    v_product_code TEXT;
    v_product_name TEXT;
    v_category TEXT;
    v_series TEXT;
    v_description TEXT;
    v_colour TEXT;
    v_current_rating TEXT;
    v_voltage TEXT;
    v_modules_raw TEXT;
    v_modules INTEGER;
    v_price_raw TEXT;
    v_price NUMERIC(12, 2);
    v_price_type TEXT;
    v_unit TEXT;
    v_pack_raw TEXT;
    v_pack_qty INTEGER;
    v_err_before INTEGER;
    v_err_total INTEGER := 0;
    v_invalid_rows INTEGER := 0;
    v_valid_rows INTEGER := 0;
    v_first_seen_row INTEGER;
BEGIN
    v_actor := private.require_owner();

    SELECT * INTO v_preview
    FROM private.import_previews AS p
    WHERE p.id = p_preview_id
    FOR UPDATE;

    IF NOT FOUND OR v_preview.owner_user_id <> v_actor THEN
        RAISE EXCEPTION 'Import preview not found.' USING ERRCODE = 'P0002';
    END IF;
    IF v_preview.expires_at < pg_catalog.now() THEN
        UPDATE private.import_previews SET status = 'EXPIRED' WHERE id = p_preview_id AND status = 'STAGING';
        RAISE EXCEPTION 'Import preview has expired.' USING ERRCODE = '22023';
    END IF;
    IF v_preview.status <> 'STAGING' THEN
        RAISE EXCEPTION 'Import preview is sealed and cannot accept more batches.' USING ERRCODE = '22023';
    END IF;
    IF p_batch_index IS NULL OR p_batch_index < 0 OR p_batch_index >= v_preview.expected_batch_count THEN
        RAISE EXCEPTION 'Batch index % out of range [0, %).', p_batch_index, v_preview.expected_batch_count
            USING ERRCODE = '22023';
    END IF;

    v_sha := LOWER(pg_catalog.btrim(COALESCE(p_batch_sha256, '')));
    IF v_sha !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'Invalid batch SHA-256 digest.' USING ERRCODE = '22023';
    END IF;

    -- Idempotency check for safe client retries.
    SELECT b.batch_sha256 INTO v_existing_sha
    FROM private.import_preview_batches AS b
    WHERE b.preview_id = p_preview_id AND b.batch_index = p_batch_index;

    IF FOUND THEN
        IF v_existing_sha = v_sha THEN
            RETURN jsonb_build_object('accepted', TRUE, 'duplicate_retry', TRUE, 'batch_index', p_batch_index);
        ELSE
            RAISE EXCEPTION 'Batch % already staged with a different digest.', p_batch_index
                USING ERRCODE = '23505';
        END IF;
    END IF;

    IF p_rows IS NULL OR pg_catalog.jsonb_typeof(p_rows) <> 'array' THEN
        RAISE EXCEPTION 'Batch payload must be a JSON array.' USING ERRCODE = '22023';
    END IF;
    v_batch_row_count := pg_catalog.jsonb_array_length(p_rows);
    IF v_batch_row_count > 1000 THEN
        RAISE EXCEPTION 'Batch exceeds maximum size of 1000 rows.' USING ERRCODE = '22023';
    END IF;
    IF v_preview.total_data_rows + v_batch_row_count > 60000 THEN
        RAISE EXCEPTION 'Import exceeds maximum allowed row count of 60,000 products.' USING ERRCODE = '22023';
    END IF;

    INSERT INTO private.import_preview_batches (preview_id, batch_index, row_count, batch_sha256)
    VALUES (p_preview_id, p_batch_index, v_batch_row_count, v_sha);

    FOR v_elem IN SELECT value FROM pg_catalog.jsonb_array_elements(p_rows) LOOP
        v_err_before := v_err_total;
        v_row_num := COALESCE((v_elem ->> 'row_number')::INTEGER, 0);
        IF v_row_num < 2 THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message)
            VALUES (p_preview_id, GREATEST(v_row_num, 1), 'row', 'Invalid Excel row number.');
            v_err_total := v_err_total + 1;
            v_invalid_rows := v_invalid_rows + 1;
            CONTINUE;
        END IF;

        v_variant_key := NULLIF(pg_catalog.btrim(COALESCE(v_elem ->> 'variant_key', '')), '');
        v_product_code := NULLIF(pg_catalog.btrim(COALESCE(v_elem ->> 'product_code', '')), '');
        v_product_name := NULLIF(pg_catalog.btrim(COALESCE(v_elem ->> 'product_name', '')), '');
        v_category := NULLIF(pg_catalog.btrim(COALESCE(v_elem ->> 'category', '')), '');
        v_series := NULLIF(pg_catalog.btrim(COALESCE(v_elem ->> 'series', '')), '');
        v_description := NULLIF(pg_catalog.btrim(COALESCE(v_elem ->> 'description', '')), '');
        v_colour := NULLIF(pg_catalog.btrim(COALESCE(v_elem ->> 'colour', '')), '');
        v_current_rating := NULLIF(pg_catalog.btrim(COALESCE(v_elem ->> 'current_rating', '')), '');
        v_voltage := NULLIF(pg_catalog.btrim(COALESCE(v_elem ->> 'voltage', '')), '');
        v_modules_raw := NULLIF(pg_catalog.btrim(COALESCE(v_elem ->> 'modules', '')), '');
        v_price_raw := NULLIF(pg_catalog.btrim(COALESCE(v_elem ->> 'price_inr', '')), '');
        v_price_type := UPPER(NULLIF(pg_catalog.btrim(COALESCE(v_elem ->> 'price_type', '')), ''));
        v_unit := NULLIF(pg_catalog.btrim(COALESCE(v_elem ->> 'unit', '')), '');
        v_pack_raw := NULLIF(pg_catalog.btrim(COALESCE(v_elem ->> 'pack_quantity', '')), '');

        -- Required & length checks matching ExcelColumns.java exactly
        IF v_variant_key IS NULL THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'variant_key', 'Required field ''variant_key'' is missing.');
            v_err_total := v_err_total + 1;
        ELSIF pg_catalog.char_length(v_variant_key) > 128 THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'variant_key', 'Exceeds maximum length of 128 characters.');
            v_err_total := v_err_total + 1;
        END IF;

        IF v_product_code IS NULL THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'product_code', 'Required field ''product_code'' is missing.');
            v_err_total := v_err_total + 1;
        ELSIF pg_catalog.char_length(v_product_code) > 100 THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'product_code', 'Exceeds maximum length of 100 characters.');
            v_err_total := v_err_total + 1;
        END IF;

        IF v_product_name IS NULL THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'product_name', 'Required field ''product_name'' is missing.');
            v_err_total := v_err_total + 1;
        ELSIF pg_catalog.char_length(v_product_name) > 255 THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'product_name', 'Exceeds maximum length of 255 characters.');
            v_err_total := v_err_total + 1;
        END IF;

        IF v_category IS NULL THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'category', 'Required field ''category'' is missing.');
            v_err_total := v_err_total + 1;
        ELSIF pg_catalog.char_length(v_category) > 120 THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'category', 'Exceeds maximum length of 120 characters.');
            v_err_total := v_err_total + 1;
        END IF;

        IF v_series IS NOT NULL AND pg_catalog.char_length(v_series) > 120 THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'series', 'Exceeds maximum length of 120 characters.');
            v_err_total := v_err_total + 1;
        END IF;
        IF v_description IS NOT NULL AND pg_catalog.char_length(v_description) > 10000 THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'description', 'Exceeds maximum length of 10000 characters.');
            v_err_total := v_err_total + 1;
        END IF;
        IF v_colour IS NOT NULL AND pg_catalog.char_length(v_colour) > 80 THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'colour', 'Exceeds maximum length of 80 characters.');
            v_err_total := v_err_total + 1;
        END IF;
        IF v_current_rating IS NOT NULL AND pg_catalog.char_length(v_current_rating) > 40 THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'current_rating', 'Exceeds maximum length of 40 characters.');
            v_err_total := v_err_total + 1;
        END IF;
        IF v_voltage IS NOT NULL AND pg_catalog.char_length(v_voltage) > 40 THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'voltage', 'Exceeds maximum length of 40 characters.');
            v_err_total := v_err_total + 1;
        END IF;

        IF v_unit IS NULL THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'unit', 'Required field ''unit'' is missing.');
            v_err_total := v_err_total + 1;
        ELSIF pg_catalog.char_length(v_unit) > 40 THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'unit', 'Exceeds maximum length of 40 characters.');
            v_err_total := v_err_total + 1;
        END IF;

        -- Exact price_inr validation (plain, international grouping, or Indian grouping; scale <= 2)
        v_price := NULL;
        IF v_price_raw IS NULL THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'price_inr', 'Required field ''price_inr'' is missing.');
            v_err_total := v_err_total + 1;
        ELSIF v_price_raw LIKE '-%' THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'price_inr', 'Price cannot be negative.');
            v_err_total := v_err_total + 1;
        ELSIF NOT (
            v_price_raw ~ '^\d+(?:\.\d+)?$'
            OR v_price_raw ~ '^\d{1,3}(?:,\d{3})+(?:\.\d+)?$'
            OR v_price_raw ~ '^\d{1,2}(?:,\d{2})*,\d{3}(?:\.\d+)?$'
        ) THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message)
            VALUES (p_preview_id, v_row_num, 'price_inr', 'Invalid price format or grouping.');
            v_err_total := v_err_total + 1;
        ELSE
            DECLARE
                v_cleaned TEXT := pg_catalog.replace(v_price_raw, ',', '');
                v_num NUMERIC;
            BEGIN
                v_num := v_cleaned::NUMERIC;
                IF v_num < 0 THEN
                    INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'price_inr', 'Price cannot be negative.');
                    v_err_total := v_err_total + 1;
                ELSIF v_num > 9999999999.99 THEN
                    INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'price_inr', 'Price exceeds maximum allowed value (9999999999.99).');
                    v_err_total := v_err_total + 1;
                ELSIF v_cleaned ~ '\.\d{3,}$' AND pg_catalog.regexp_replace(v_cleaned, '\.(\d*?)0+$', '.\1') ~ '\.\d{3,}$' THEN
                    INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'price_inr', 'Price supports at most 2 decimal places.');
                    v_err_total := v_err_total + 1;
                ELSE
                    v_price := ROUND(v_num, 2);
                END IF;
            EXCEPTION WHEN OTHERS THEN
                INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'price_inr', 'Invalid numeric price.');
                v_err_total := v_err_total + 1;
            END;
        END IF;

        IF v_price_type IS NULL THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'price_type', 'Required field ''price_type'' is missing.');
            v_err_total := v_err_total + 1;
        ELSIF NOT (v_price_type = ANY(ARRAY['MRP', 'LP', 'NET', 'DEMO_MRP', 'DEMO_LP'])) THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'price_type', 'Invalid price_type. Allowed: MRP, LP, NET, DEMO_MRP, DEMO_LP.');
            v_err_total := v_err_total + 1;
        END IF;

        v_modules := NULL;
        IF v_modules_raw IS NOT NULL THEN
            IF v_modules_raw ~ '^[1-9]\d*$' AND v_modules_raw::NUMERIC <= 2147483647 THEN
                v_modules := v_modules_raw::INTEGER;
            ELSE
                INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'modules', 'modules must be a positive whole number.');
                v_err_total := v_err_total + 1;
            END IF;
        END IF;

        v_pack_qty := NULL;
        IF v_pack_raw IS NULL THEN
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'pack_quantity', 'Required field ''pack_quantity'' is missing.');
            v_err_total := v_err_total + 1;
        ELSIF v_pack_raw ~ '^[1-9]\d*$' AND v_pack_raw::NUMERIC <= 2147483647 THEN
            v_pack_qty := v_pack_raw::INTEGER;
        ELSE
            INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message) VALUES (p_preview_id, v_row_num, 'pack_quantity', 'pack_quantity must be a positive whole number.');
            v_err_total := v_err_total + 1;
        END IF;

        -- Duplicate detection across AND within batches
        IF v_variant_key IS NOT NULL THEN
            SELECT r.row_number INTO v_first_seen_row
            FROM private.import_staging_rows AS r
            WHERE r.preview_id = p_preview_id
              AND r.variant_key_norm = LOWER(v_variant_key)
            ORDER BY r.row_number ASC
            LIMIT 1;
            IF FOUND THEN
                INSERT INTO private.import_staging_errors (preview_id, row_number, column_name, message)
                VALUES (
                    p_preview_id, v_row_num, 'variant_key',
                    'Duplicate variant_key ''' || v_variant_key || ''' (first seen in row ' || v_first_seen_row || ').'
                );
                v_err_total := v_err_total + 1;
            END IF;
        END IF;

        IF v_err_total > v_err_before THEN
            v_invalid_rows := v_invalid_rows + 1;
        ELSE
            INSERT INTO private.import_staging_rows (
                preview_id, batch_index, row_number, variant_key, variant_key_norm,
                product_code, product_name, category, series, description, colour,
                current_rating, voltage, modules, price_inr, price_type, unit, pack_quantity, is_valid
            )
            VALUES (
                p_preview_id, p_batch_index, v_row_num, v_variant_key, LOWER(v_variant_key),
                v_product_code, v_product_name, v_category, v_series, v_description, v_colour,
                v_current_rating, v_voltage, v_modules, v_price, v_price_type, v_unit, v_pack_qty, TRUE
            );
            v_valid_rows := v_valid_rows + 1;
        END IF;
    END LOOP;

    UPDATE private.import_previews
    SET received_batch_count = received_batch_count + 1,
        total_data_rows = total_data_rows + v_batch_row_count,
        invalid_row_count = invalid_row_count + v_invalid_rows,
        error_count = error_count + v_err_total
    WHERE id = p_preview_id;

    RETURN jsonb_build_object(
        'accepted', TRUE,
        'duplicate_retry', FALSE,
        'batch_index', p_batch_index,
        'valid_rows', v_valid_rows,
        'invalid_rows', v_invalid_rows,
        'error_count', v_err_total
    );
END;
$$;

-- Seals preview, verifies complete batch manifest, merges absent optional columns,
-- computes authoritative server-side diff (New, Updated, Unchanged, Missing, Large >= 20%).
CREATE OR REPLACE FUNCTION public.admin_finalize_import_preview(
    p_preview_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_preview private.import_previews%ROWTYPE;
    v_distinct_batches INTEGER;
    v_has_series BOOLEAN;
    v_has_desc BOOLEAN;
    v_has_colour BOOLEAN;
    v_has_rating BOOLEAN;
    v_has_voltage BOOLEAN;
    v_has_modules BOOLEAN;
    v_new_cnt INTEGER := 0;
    v_upd_cnt INTEGER := 0;
    v_unc_cnt INTEGER := 0;
    v_mis_cnt INTEGER := 0;
    v_large_cnt INTEGER := 0;
    v_dup_at TIMESTAMPTZ;
    v_final_status TEXT;
BEGIN
    v_actor := private.require_owner();

    SELECT * INTO v_preview
    FROM private.import_previews AS p
    WHERE p.id = p_preview_id
    FOR UPDATE;

    IF NOT FOUND OR v_preview.owner_user_id <> v_actor THEN
        RAISE EXCEPTION 'Import preview not found.' USING ERRCODE = 'P0002';
    END IF;
    IF v_preview.status IN ('READY', 'HAS_ERRORS') THEN
        RETURN public.admin_get_import_preview(p_preview_id);
    END IF;
    IF v_preview.status <> 'STAGING' THEN
        RAISE EXCEPTION 'Import preview cannot be finalized in state %.', v_preview.status USING ERRCODE = '22023';
    END IF;
    IF v_preview.expires_at < pg_catalog.now() THEN
        UPDATE private.import_previews SET status = 'EXPIRED' WHERE id = p_preview_id;
        RAISE EXCEPTION 'Import preview has expired.' USING ERRCODE = '22023';
    END IF;

    SELECT COUNT(*) INTO v_distinct_batches
    FROM private.import_preview_batches AS b
    WHERE b.preview_id = p_preview_id;

    IF v_distinct_batches <> v_preview.expected_batch_count THEN
        RAISE EXCEPTION 'Incomplete upload manifest (received % of % batches).',
            v_distinct_batches, v_preview.expected_batch_count
            USING ERRCODE = '22023';
    END IF;

    v_has_series := 'series' = ANY(v_preview.present_optional_columns);
    v_has_desc := 'description' = ANY(v_preview.present_optional_columns);
    v_has_colour := 'colour' = ANY(v_preview.present_optional_columns);
    v_has_rating := 'current_rating' = ANY(v_preview.present_optional_columns);
    v_has_voltage := 'voltage' = ANY(v_preview.present_optional_columns);
    v_has_modules := 'modules' = ANY(v_preview.present_optional_columns);

    -- Merge absent optional columns so omitted headers preserve existing DB values
    -- while present blank cells intentionally clear fields to NULL.
    UPDATE private.import_staging_rows AS sr
    SET series = CASE WHEN v_has_series THEN sr.series ELSE pv.series END,
        description = CASE WHEN v_has_desc THEN sr.description ELSE pv.description END,
        colour = CASE WHEN v_has_colour THEN sr.colour ELSE pv.colour END,
        current_rating = CASE WHEN v_has_rating THEN sr.current_rating ELSE pv.current_rating END,
        voltage = CASE WHEN v_has_voltage THEN sr.voltage ELSE pv.voltage END,
        modules = CASE WHEN v_has_modules THEN sr.modules ELSE pv.modules END,
        existing_variant_id = pv.id,
        old_price_inr = pv.price_inr,
        price_change_percent = CASE
            WHEN pv.price_inr = sr.price_inr THEN 0.00
            WHEN pv.price_inr = 0 THEN NULL
            ELSE ROUND(((sr.price_inr - pv.price_inr) * 100.0) / pv.price_inr, 2)
        END,
        large_price_change = CASE
            WHEN pv.price_inr = sr.price_inr THEN FALSE
            WHEN pv.price_inr = 0 THEN TRUE
            ELSE ABS(ROUND(((sr.price_inr - pv.price_inr) * 100.0) / pv.price_inr, 2)) >= 20.00
        END,
        reactivated = (NOT pv.active)
    FROM public.product_variants AS pv
    WHERE sr.preview_id = p_preview_id
      AND pv.company_id = v_preview.company_id
      AND LOWER(pv.variant_key) = sr.variant_key_norm;

    -- Classify NEW vs UPDATED vs UNCHANGED set-based.
    UPDATE private.import_staging_rows AS sr
    SET change_kind = CASE
        WHEN sr.existing_variant_id IS NULL THEN 'NEW'
        WHEN sr.reactivated THEN 'UPDATED'
        WHEN EXISTS (
            SELECT 1
            FROM public.product_variants AS pv
            WHERE pv.id = sr.existing_variant_id
              AND (
                  pv.variant_key IS DISTINCT FROM sr.variant_key
                  OR pv.product_code IS DISTINCT FROM sr.product_code
                  OR pv.product_name IS DISTINCT FROM sr.product_name
                  OR pv.category IS DISTINCT FROM sr.category
                  OR pv.series IS DISTINCT FROM sr.series
                  OR pv.description IS DISTINCT FROM sr.description
                  OR pv.colour IS DISTINCT FROM sr.colour
                  OR pv.current_rating IS DISTINCT FROM sr.current_rating
                  OR pv.voltage IS DISTINCT FROM sr.voltage
                  OR pv.modules IS DISTINCT FROM sr.modules
                  OR pv.price_inr <> sr.price_inr
                  OR pv.price_type IS DISTINCT FROM sr.price_type
                  OR pv.unit IS DISTINCT FROM sr.unit
                  OR pv.pack_quantity IS DISTINCT FROM sr.pack_quantity
              )
        ) THEN 'UPDATED'
        ELSE 'UNCHANGED'
    END
    WHERE sr.preview_id = p_preview_id;

    SELECT
        COUNT(*) FILTER (WHERE change_kind = 'NEW'),
        COUNT(*) FILTER (WHERE change_kind = 'UPDATED'),
        COUNT(*) FILTER (WHERE change_kind = 'UNCHANGED'),
        COUNT(*) FILTER (WHERE large_price_change = TRUE)
    INTO v_new_cnt, v_upd_cnt, v_unc_cnt, v_large_cnt
    FROM private.import_staging_rows
    WHERE preview_id = p_preview_id;

    -- Count active existing variants missing from this upload (never auto-retired).
    SELECT COUNT(*)
    INTO v_mis_cnt
    FROM public.product_variants AS pv
    WHERE pv.company_id = v_preview.company_id
      AND pv.active = TRUE
      AND NOT EXISTS (
          SELECT 1
          FROM private.import_staging_rows AS sr
          WHERE sr.preview_id = p_preview_id
            AND sr.variant_key_norm = LOWER(pv.variant_key)
      );

    SELECT ih.imported_at
    INTO v_dup_at
    FROM public.import_history AS ih
    WHERE ih.company_id = v_preview.company_id
      AND ih.file_sha256 = v_preview.file_sha256
      AND ih.status = 'PUBLISHED'
    ORDER BY ih.imported_at DESC
    LIMIT 1;

    v_final_status := CASE
        WHEN v_preview.error_count > 0 OR v_preview.invalid_row_count > 0 THEN 'HAS_ERRORS'
        ELSE 'READY'
    END;

    UPDATE private.import_previews
    SET new_count = COALESCE(v_new_cnt, 0),
        updated_count = COALESCE(v_upd_cnt, 0),
        unchanged_count = COALESCE(v_unc_cnt, 0),
        missing_count = COALESCE(v_mis_cnt, 0),
        large_price_change_count = COALESCE(v_large_cnt, 0),
        previous_duplicate_import_at = v_dup_at,
        status = v_final_status,
        sealed_at = pg_catalog.now()
    WHERE id = p_preview_id;

    RETURN public.admin_get_import_preview(p_preview_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_get_import_preview(p_preview_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_p private.import_previews%ROWTYPE;
BEGIN
    v_actor := private.require_owner();

    SELECT * INTO v_p
    FROM private.import_previews AS p
    WHERE p.id = p_preview_id;

    IF NOT FOUND OR v_p.owner_user_id <> v_actor THEN
        RAISE EXCEPTION 'Import preview not found or expired.' USING ERRCODE = 'P0002';
    END IF;

    RETURN jsonb_build_object(
        'preview_id', v_p.id,
        'company_id', v_p.company_id,
        'company_display_name', v_p.company_display_name,
        'original_filename', v_p.original_filename,
        'file_sha256', v_p.file_sha256,
        'base_catalogue_version', v_p.base_catalogue_version,
        'expected_batch_count', v_p.expected_batch_count,
        'received_batch_count', v_p.received_batch_count,
        'total_data_rows', v_p.total_data_rows,
        'new_count', v_p.new_count,
        'updated_count', v_p.updated_count,
        'unchanged_count', v_p.unchanged_count,
        'missing_count', v_p.missing_count,
        'invalid_row_count', v_p.invalid_row_count,
        'error_count', v_p.error_count,
        'large_price_change_count', v_p.large_price_change_count,
        'previous_duplicate_import_at', v_p.previous_duplicate_import_at,
        'status', CASE WHEN v_p.expires_at < pg_catalog.now() AND v_p.status IN ('STAGING', 'READY', 'HAS_ERRORS') THEN 'EXPIRED' ELSE v_p.status END,
        'created_at', v_p.created_at,
        'expires_at', v_p.expires_at,
        'published_catalogue_version', v_p.published_catalogue_version,
        'published_history_id', v_p.published_history_id
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_get_import_preview_diffs(
    p_preview_id UUID,
    p_filter TEXT DEFAULT 'CHANGES',
    p_limit INTEGER DEFAULT 50,
    p_offset INTEGER DEFAULT 0
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_p private.import_previews%ROWTYPE;
    v_mode TEXT := UPPER(pg_catalog.btrim(COALESCE(p_filter, 'CHANGES')));
    v_limit INTEGER := LEAST(GREATEST(COALESCE(p_limit, 50), 1), 100);
    v_offset INTEGER := GREATEST(COALESCE(p_offset, 0), 0);
    v_items JSONB;
    v_total BIGINT;
BEGIN
    v_actor := private.require_owner();

    SELECT * INTO v_p FROM private.import_previews WHERE id = p_preview_id;
    IF NOT FOUND OR v_p.owner_user_id <> v_actor THEN
        RAISE EXCEPTION 'Import preview not found.' USING ERRCODE = 'P0002';
    END IF;

    IF v_mode = 'MISSING' THEN
        SELECT COUNT(*)
        INTO v_total
        FROM public.product_variants AS pv
        WHERE pv.company_id = v_p.company_id
          AND pv.active = TRUE
          AND NOT EXISTS (
              SELECT 1 FROM private.import_staging_rows AS sr
              WHERE sr.preview_id = p_preview_id AND sr.variant_key_norm = LOWER(pv.variant_key)
          );

        SELECT COALESCE(jsonb_agg(row_obj), '[]'::JSONB)
        INTO v_items
        FROM (
            SELECT jsonb_build_object(
                'kind', 'MISSING',
                'existing_variant_id', pv.id,
                'row_number', 0,
                'variant_key', pv.variant_key,
                'product_code', pv.product_code,
                'product_name', pv.product_name,
                'category', pv.category,
                'colour', pv.colour,
                'old_price_inr', pv.price_inr,
                'new_price_inr', NULL,
                'price_change_percent', NULL,
                'large_price_change', FALSE,
                'reactivated', FALSE
            ) AS row_obj
            FROM public.product_variants AS pv
            WHERE pv.company_id = v_p.company_id
              AND pv.active = TRUE
              AND NOT EXISTS (
                  SELECT 1 FROM private.import_staging_rows AS sr
                  WHERE sr.preview_id = p_preview_id AND sr.variant_key_norm = LOWER(pv.variant_key)
              )
            ORDER BY pv.product_code ASC, pv.variant_key ASC
            LIMIT v_limit OFFSET v_offset
        ) AS t;
    ELSE
        SELECT COUNT(*)
        INTO v_total
        FROM private.import_staging_rows AS sr
        WHERE sr.preview_id = p_preview_id
          AND (
              (v_mode = 'NEW' AND sr.change_kind = 'NEW')
              OR (v_mode = 'UPDATED' AND sr.change_kind = 'UPDATED')
              OR (v_mode = 'LARGE' AND sr.large_price_change = TRUE)
              OR (v_mode = 'UNCHANGED' AND sr.change_kind = 'UNCHANGED')
              OR (v_mode = 'ALL')
              OR (v_mode NOT IN ('NEW', 'UPDATED', 'LARGE', 'UNCHANGED', 'ALL') AND sr.change_kind IN ('NEW', 'UPDATED'))
          );

        SELECT COALESCE(jsonb_agg(row_obj), '[]'::JSONB)
        INTO v_items
        FROM (
            SELECT jsonb_build_object(
                'kind', sr.change_kind,
                'existing_variant_id', sr.existing_variant_id,
                'row_number', sr.row_number,
                'variant_key', sr.variant_key,
                'product_code', sr.product_code,
                'product_name', sr.product_name,
                'category', sr.category,
                'colour', sr.colour,
                'old_price_inr', sr.old_price_inr,
                'new_price_inr', sr.price_inr,
                'price_change_percent', sr.price_change_percent,
                'large_price_change', sr.large_price_change,
                'reactivated', sr.reactivated
            ) AS row_obj
            FROM private.import_staging_rows AS sr
            WHERE sr.preview_id = p_preview_id
              AND (
                  (v_mode = 'NEW' AND sr.change_kind = 'NEW')
                  OR (v_mode = 'UPDATED' AND sr.change_kind = 'UPDATED')
                  OR (v_mode = 'LARGE' AND sr.large_price_change = TRUE)
                  OR (v_mode = 'UNCHANGED' AND sr.change_kind = 'UNCHANGED')
                  OR (v_mode = 'ALL')
                  OR (v_mode NOT IN ('NEW', 'UPDATED', 'LARGE', 'UNCHANGED', 'ALL') AND sr.change_kind IN ('NEW', 'UPDATED'))
              )
            ORDER BY sr.row_number ASC
            LIMIT v_limit OFFSET v_offset
        ) AS t;
    END IF;

    RETURN jsonb_build_object('items', v_items, 'total_elements', COALESCE(v_total, 0));
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_get_import_preview_errors(
    p_preview_id UUID,
    p_limit INTEGER DEFAULT 100,
    p_offset INTEGER DEFAULT 0
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_p private.import_previews%ROWTYPE;
    v_limit INTEGER := LEAST(GREATEST(COALESCE(p_limit, 100), 1), 500);
    v_offset INTEGER := GREATEST(COALESCE(p_offset, 0), 0);
    v_items JSONB;
    v_total BIGINT;
BEGIN
    v_actor := private.require_owner();

    SELECT * INTO v_p FROM private.import_previews WHERE id = p_preview_id;
    IF NOT FOUND OR v_p.owner_user_id <> v_actor THEN
        RAISE EXCEPTION 'Import preview not found.' USING ERRCODE = 'P0002';
    END IF;

    SELECT COUNT(*) INTO v_total FROM private.import_staging_errors WHERE preview_id = p_preview_id;

    SELECT COALESCE(jsonb_agg(row_obj), '[]'::JSONB)
    INTO v_items
    FROM (
        SELECT jsonb_build_object(
            'row_number', e.row_number,
            'column_name', e.column_name,
            'message', e.message
        ) AS row_obj
        FROM private.import_staging_errors AS e
        WHERE e.preview_id = p_preview_id
        ORDER BY e.row_number ASC, e.id ASC
        LIMIT v_limit OFFSET v_offset
    ) AS t;

    RETURN jsonb_build_object('items', v_items, 'total_elements', COALESCE(v_total, 0));
END;
$$;

-- Atomic set-based publication with advisory lock, stale check, and replay protection.
CREATE OR REPLACE FUNCTION public.admin_publish_import_preview(
    p_preview_id UUID,
    p_publish_token UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_preview private.import_previews%ROWTYPE;
    v_company_active BOOLEAN;
    v_cur_ver BIGINT;
    v_next_ver BIGINT;
    v_now TIMESTAMPTZ := pg_catalog.now();
    v_history_id UUID := gen_random_uuid();
    v_inserted INTEGER := 0;
    v_updated INTEGER := 0;
    v_summary TEXT;
BEGIN
    v_actor := private.require_owner();
    PERFORM private.acquire_publish_lock();

    SELECT * INTO v_preview
    FROM private.import_previews AS p
    WHERE p.id = p_preview_id
    FOR UPDATE;

    IF NOT FOUND OR v_preview.owner_user_id <> v_actor THEN
        RAISE EXCEPTION 'Import preview not found or expired.' USING ERRCODE = 'P0002';
    END IF;

    -- Safe idempotent replay ONLY when exact publish_token matches an already-committed publish.
    IF v_preview.status = 'PUBLISHED' THEN
        IF p_publish_token IS NOT NULL AND v_preview.publish_token = p_publish_token THEN
            RETURN jsonb_build_object(
                'was_replay', TRUE,
                'version_incremented', (v_preview.new_count > 0 OR v_preview.updated_count > 0),
                'catalogue_version', v_preview.published_catalogue_version,
                'added_count', v_preview.new_count,
                'updated_count', v_preview.updated_count,
                'unchanged_count', v_preview.unchanged_count,
                'missing_count', v_preview.missing_count,
                'history_id', v_preview.published_history_id
            );
        END IF;
        RAISE EXCEPTION 'This import preview has already been published.' USING ERRCODE = '22023';
    END IF;

    IF v_preview.status = 'CANCELLED' THEN
        RAISE EXCEPTION 'This import preview was cancelled and cannot be published.' USING ERRCODE = '22023';
    END IF;
    IF v_preview.status = 'STAGING' THEN
        RAISE EXCEPTION 'Import preview is incomplete and has not been finalized.' USING ERRCODE = '22023';
    END IF;
    IF v_preview.status = 'HAS_ERRORS' OR v_preview.error_count > 0 OR v_preview.invalid_row_count > 0 THEN
        RAISE EXCEPTION 'Cannot publish an import containing validation errors.' USING ERRCODE = '22023';
    END IF;
    IF v_preview.expires_at < v_now THEN
        UPDATE private.import_previews SET status = 'EXPIRED' WHERE id = p_preview_id;
        RAISE EXCEPTION 'This import preview has expired. Please re-upload the Excel file.' USING ERRCODE = '22023';
    END IF;

    SELECT c.active INTO v_company_active
    FROM public.companies AS c
    WHERE c.id = v_preview.company_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Company not found: %', v_preview.company_id USING ERRCODE = 'P0002';
    END IF;
    IF NOT v_company_active THEN
        RAISE EXCEPTION 'Cannot publish imports into an inactive company. Reactivate the company first.'
            USING ERRCODE = '22023';
    END IF;

    SELECT cv.version INTO v_cur_ver
    FROM public.catalogue_versions AS cv
    ORDER BY cv.version DESC
    LIMIT 1;
    v_cur_ver := COALESCE(v_cur_ver, 0);

    IF v_cur_ver <> v_preview.base_catalogue_version THEN
        RAISE EXCEPTION 'Catalogue version changed from v% to v% since this preview was generated. Re-upload to preview fresh diffs.',
            v_preview.base_catalogue_version, v_cur_ver
            USING ERRCODE = '40001';
    END IF;

    IF v_preview.new_count = 0 AND v_preview.updated_count = 0 THEN
        v_summary := LEFT(
            'No changes detected for ' || v_preview.company_display_name
                || ' (' || v_preview.unchanged_count || ' unchanged)',
            500
        );
        INSERT INTO public.import_history (
            id, company_id, original_filename, imported_at, catalogue_version,
            added_count, updated_count, unchanged_count, retired_count,
            status, change_summary, created_by_user_id, file_sha256
        )
        VALUES (
            v_history_id, v_preview.company_id, v_preview.original_filename, v_now, NULL,
            0, 0, v_preview.unchanged_count, 0,
            'NO_CHANGES', v_summary, v_actor, v_preview.file_sha256
        );

        UPDATE private.import_previews
        SET status = 'PUBLISHED',
            publish_token = p_publish_token,
            published_history_id = v_history_id,
            published_catalogue_version = v_cur_ver,
            published_at = v_now
        WHERE id = p_preview_id;

        DELETE FROM private.import_staging_rows WHERE preview_id = p_preview_id;
        DELETE FROM private.import_staging_errors WHERE preview_id = p_preview_id;
        DELETE FROM private.import_preview_batches WHERE preview_id = p_preview_id;

        RETURN jsonb_build_object(
            'was_replay', FALSE,
            'version_incremented', FALSE,
            'catalogue_version', v_cur_ver,
            'added_count', 0,
            'updated_count', 0,
            'unchanged_count', v_preview.unchanged_count,
            'missing_count', v_preview.missing_count,
            'history_id', v_history_id
        );
    END IF;

    v_next_ver := v_cur_ver + 1;
    v_summary := LEFT(
        'Imported ' || v_preview.company_display_name || ': '
            || v_preview.new_count || ' added, '
            || v_preview.updated_count || ' updated, '
            || v_preview.unchanged_count || ' unchanged',
        500
    );
    PERFORM private.insert_catalogue_version_with_outbox(v_next_ver, v_now, v_summary);

    -- Set-based insert for NEW variants.
    WITH ins AS (
        INSERT INTO public.product_variants (
            id, company_id, variant_key, product_code, product_name, category,
            series, description, colour, current_rating, voltage, modules,
            price_inr, price_type, unit, pack_quantity,
            image_asset_id, thumbnail_url, image_url, image_version,
            active, catalogue_version, created_at, updated_at
        )
        SELECT
            gen_random_uuid(),
            v_preview.company_id,
            sr.variant_key,
            sr.product_code,
            sr.product_name,
            sr.category,
            sr.series,
            sr.description,
            sr.colour,
            sr.current_rating,
            sr.voltage,
            sr.modules,
            sr.price_inr,
            sr.price_type,
            sr.unit,
            sr.pack_quantity,
            NULL, NULL, NULL, 1,
            TRUE,
            v_next_ver,
            v_now,
            v_now
        FROM private.import_staging_rows AS sr
        WHERE sr.preview_id = p_preview_id
          AND sr.change_kind = 'NEW'
        RETURNING 1
    )
    SELECT COUNT(*) INTO v_inserted FROM ins;

    -- Set-based update for UPDATED variants — preserves id, images, image_version, created_at.
    WITH upd AS (
        UPDATE public.product_variants AS pv
        SET variant_key = sr.variant_key,
            product_code = sr.product_code,
            product_name = sr.product_name,
            category = sr.category,
            series = sr.series,
            description = sr.description,
            colour = sr.colour,
            current_rating = sr.current_rating,
            voltage = sr.voltage,
            modules = sr.modules,
            price_inr = sr.price_inr,
            price_type = sr.price_type,
            unit = sr.unit,
            pack_quantity = sr.pack_quantity,
            active = TRUE,
            catalogue_version = v_next_ver,
            updated_at = v_now
        FROM private.import_staging_rows AS sr
        WHERE sr.preview_id = p_preview_id
          AND sr.change_kind = 'UPDATED'
          AND pv.id = sr.existing_variant_id
          AND pv.company_id = v_preview.company_id
        RETURNING 1
    )
    SELECT COUNT(*) INTO v_updated FROM upd;

    INSERT INTO public.import_history (
        id, company_id, original_filename, imported_at, catalogue_version,
        added_count, updated_count, unchanged_count, retired_count,
        status, change_summary, created_by_user_id, file_sha256
    )
    VALUES (
        v_history_id, v_preview.company_id, v_preview.original_filename, v_now, v_next_ver,
        v_inserted, v_updated, v_preview.unchanged_count, 0,
        'PUBLISHED', v_summary, v_actor, v_preview.file_sha256
    );

    INSERT INTO private.audit_log (actor_user_id, action, target_type, target_id, details)
    VALUES (
        v_actor,
        'IMPORT_PUBLISHED',
        'company',
        v_preview.company_id,
        jsonb_build_object('added', v_inserted, 'updated', v_updated, 'catalogue_version', v_next_ver, 'history_id', v_history_id)
    );

    UPDATE private.import_previews
    SET status = 'PUBLISHED',
        publish_token = p_publish_token,
        published_history_id = v_history_id,
        published_catalogue_version = v_next_ver,
        new_count = v_inserted,
        updated_count = v_updated,
        published_at = v_now
    WHERE id = p_preview_id;

    -- Clean up staging payloads immediately while preserving replay metadata until TTL expiry.
    DELETE FROM private.import_staging_rows WHERE preview_id = p_preview_id;
    DELETE FROM private.import_staging_errors WHERE preview_id = p_preview_id;
    DELETE FROM private.import_preview_batches WHERE preview_id = p_preview_id;

    RETURN jsonb_build_object(
        'was_replay', FALSE,
        'version_incremented', TRUE,
        'catalogue_version', v_next_ver,
        'added_count', v_inserted,
        'updated_count', v_updated,
        'unchanged_count', v_preview.unchanged_count,
        'missing_count', v_preview.missing_count,
        'history_id', v_history_id
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_cancel_import_preview(p_preview_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_preview private.import_previews%ROWTYPE;
BEGIN
    v_actor := private.require_owner();

    SELECT * INTO v_preview
    FROM private.import_previews AS p
    WHERE p.id = p_preview_id
    FOR UPDATE;

    IF NOT FOUND OR v_preview.owner_user_id <> v_actor THEN
        RETURN jsonb_build_object('result', 'NOT_FOUND');
    END IF;
    IF v_preview.status = 'PUBLISHED' THEN
        RETURN jsonb_build_object('result', 'ALREADY_PUBLISHED');
    END IF;
    IF v_preview.status = 'PUBLISHING' THEN
        RETURN jsonb_build_object('result', 'ALREADY_PUBLISHING');
    END IF;
    IF v_preview.status = 'CANCELLED' THEN
        RETURN jsonb_build_object('result', 'ALREADY_CANCELLED');
    END IF;

    UPDATE private.import_previews SET status = 'CANCELLED' WHERE id = p_preview_id;
    DELETE FROM private.import_staging_rows WHERE preview_id = p_preview_id;
    DELETE FROM private.import_staging_errors WHERE preview_id = p_preview_id;
    DELETE FROM private.import_preview_batches WHERE preview_id = p_preview_id;

    RETURN jsonb_build_object('result', 'CANCELLED');
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_cleanup_expired_previews()
RETURNS INTEGER
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    PERFORM private.require_owner();
    RETURN private.cleanup_expired_previews_internal();
END;
$$;

-- ============================================================================
-- Image Management RPCs (owner-only, private Storage references)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.admin_check_image_sha256(p_sha256 TEXT)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_sha TEXT := LOWER(pg_catalog.btrim(COALESCE(p_sha256, '')));
    v_img public.product_images%ROWTYPE;
BEGIN
    PERFORM private.require_owner();
    IF v_sha !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'Invalid SHA-256 digest.' USING ERRCODE = '22023';
    END IF;

    SELECT * INTO v_img FROM public.product_images WHERE content_sha256 = v_sha;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('exists', FALSE);
    END IF;

    RETURN jsonb_build_object(
        'exists', TRUE,
        'id', v_img.id,
        'thumb_storage_key', v_img.thumb_storage_key,
        'detail_storage_key', v_img.detail_storage_key,
        'thumb_bytes', v_img.thumb_bytes,
        'detail_bytes', v_img.detail_bytes
    );
END;
$$;

CREATE OR REPLACE FUNCTION private.format_storage_image_url(p_storage_key TEXT, p_version INTEGER)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
    SELECT 'storage://product-images/' || p_storage_key || '?v=' || GREATEST(COALESCE(p_version, 1), 1)::TEXT;
$$;

CREATE OR REPLACE FUNCTION public.admin_publish_single_image(
    p_variant_id UUID,
    p_expected_image_asset_id UUID,
    p_expected_image_version INTEGER,
    p_confirm_replace BOOLEAN,
    p_asset_meta JSONB
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_variant public.product_variants%ROWTYPE;
    v_sha TEXT;
    v_asset_id UUID;
    v_thumb_key TEXT;
    v_detail_key TEXT;
    v_newly_created BOOLEAN := FALSE;
    v_now TIMESTAMPTZ := pg_catalog.now();
    v_cur_ver BIGINT;
    v_next_ver BIGINT;
    v_new_img_ver INTEGER;
BEGIN
    v_actor := private.require_owner();
    IF p_expected_image_version IS NULL OR p_expected_image_version < 1 THEN
        RAISE EXCEPTION 'Missing or invalid expected image version.' USING ERRCODE = '22023';
    END IF;

    PERFORM private.acquire_publish_lock();

    SELECT * INTO v_variant
    FROM public.product_variants
    WHERE id = p_variant_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Product variant not found.' USING ERRCODE = 'P0002';
    END IF;

    IF v_variant.image_asset_id IS DISTINCT FROM p_expected_image_asset_id
       OR v_variant.image_version <> p_expected_image_version THEN
        RAISE EXCEPTION 'Product image changed since preview was created. Refresh and try again.'
            USING ERRCODE = '40001';
    END IF;

    IF v_variant.image_asset_id IS NOT NULL AND NOT COALESCE(p_confirm_replace, FALSE) THEN
        RAISE EXCEPTION 'Please confirm replacing the existing product image.' USING ERRCODE = '22023';
    END IF;

    v_sha := LOWER(pg_catalog.btrim(COALESCE(p_asset_meta ->> 'content_sha256', '')));
    IF v_sha !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'Invalid image SHA-256 digest.' USING ERRCODE = '22023';
    END IF;

    SELECT id, thumb_storage_key, detail_storage_key
    INTO v_asset_id, v_thumb_key, v_detail_key
    FROM public.product_images
    WHERE content_sha256 = v_sha;

    IF NOT FOUND THEN
        v_asset_id := COALESCE(NULLIF(p_asset_meta ->> 'asset_id', '')::UUID, gen_random_uuid());
        v_thumb_key := pg_catalog.btrim(COALESCE(p_asset_meta ->> 'thumb_storage_key', ''));
        v_detail_key := pg_catalog.btrim(COALESCE(p_asset_meta ->> 'detail_storage_key', ''));
        IF v_thumb_key = '' OR v_detail_key = '' OR v_thumb_key LIKE '%..%' OR v_detail_key LIKE '%..%' THEN
            RAISE EXCEPTION 'Invalid storage keys.' USING ERRCODE = '22023';
        END IF;

        INSERT INTO public.product_images (
            id, content_sha256, thumb_storage_key, detail_storage_key,
            thumb_bytes, detail_bytes, original_bytes, original_format,
            source_width, source_height, thumb_width, thumb_height,
            detail_width, detail_height, has_alpha, mime_type, created_at
        )
        VALUES (
            v_asset_id,
            v_sha,
            v_thumb_key,
            v_detail_key,
            (p_asset_meta ->> 'thumb_bytes')::INTEGER,
            (p_asset_meta ->> 'detail_bytes')::INTEGER,
            (p_asset_meta ->> 'original_bytes')::INTEGER,
            UPPER(p_asset_meta ->> 'original_format'),
            (p_asset_meta ->> 'source_width')::INTEGER,
            (p_asset_meta ->> 'source_height')::INTEGER,
            (p_asset_meta ->> 'thumb_width')::INTEGER,
            (p_asset_meta ->> 'thumb_height')::INTEGER,
            (p_asset_meta ->> 'detail_width')::INTEGER,
            (p_asset_meta ->> 'detail_height')::INTEGER,
            COALESCE((p_asset_meta ->> 'has_alpha')::BOOLEAN, FALSE),
            'image/webp',
            v_now
        );
        v_newly_created := TRUE;
    END IF;

    SELECT cv.version INTO v_cur_ver
    FROM public.catalogue_versions AS cv
    ORDER BY cv.version DESC
    LIMIT 1;
    v_cur_ver := COALESCE(v_cur_ver, 0);

    IF v_asset_id = v_variant.image_asset_id THEN
        RETURN jsonb_build_object(
            'version_incremented', FALSE,
            'catalogue_version', v_cur_ver,
            'updated_count', 0,
            'skipped_identical_count', 1,
            'asset_id', v_asset_id,
            'newly_created', v_newly_created
        );
    END IF;

    v_next_ver := v_cur_ver + 1;
    v_new_img_ver := v_variant.image_version + 1;
    PERFORM private.insert_catalogue_version_with_outbox(
        v_next_ver, v_now, 'Image updated for ' || v_variant.variant_key
    );

    UPDATE public.product_variants
    SET image_asset_id = v_asset_id,
        thumbnail_url = private.format_storage_image_url(v_thumb_key, v_new_img_ver),
        image_url = private.format_storage_image_url(v_detail_key, v_new_img_ver),
        image_version = v_new_img_ver,
        catalogue_version = v_next_ver,
        updated_at = v_now
    WHERE id = p_variant_id;

    INSERT INTO private.audit_log (actor_user_id, action, target_type, target_id, details)
    VALUES (
        v_actor, 'IMAGE_UPDATED', 'product_variant', p_variant_id::TEXT,
        jsonb_build_object('asset_id', v_asset_id, 'catalogue_version', v_next_ver, 'newly_created', v_newly_created)
    );

    RETURN jsonb_build_object(
        'version_incremented', TRUE,
        'catalogue_version', v_next_ver,
        'updated_count', 1,
        'skipped_identical_count', 0,
        'asset_id', v_asset_id,
        'newly_created', v_newly_created
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_assign_shared_image(
    p_asset_id UUID,
    p_targets JSONB,
    p_confirm_replace BOOLEAN DEFAULT FALSE
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_img public.product_images%ROWTYPE;
    v_elem JSONB;
    v_vid UUID;
    v_exp_asset UUID;
    v_exp_ver INTEGER;
    v_variant public.product_variants%ROWTYPE;
    v_to_update UUID[] := ARRAY[]::UUID[];
    v_skipped INTEGER := 0;
    v_replace_cnt INTEGER := 0;
    v_now TIMESTAMPTZ := pg_catalog.now();
    v_cur_ver BIGINT;
    v_next_ver BIGINT;
BEGIN
    v_actor := private.require_owner();
    IF p_targets IS NULL OR pg_catalog.jsonb_typeof(p_targets) <> 'array' OR pg_catalog.jsonb_array_length(p_targets) = 0 THEN
        RAISE EXCEPTION 'Select at least one product variant.' USING ERRCODE = '22023';
    END IF;

    PERFORM private.acquire_publish_lock();

    SELECT * INTO v_img FROM public.product_images WHERE id = p_asset_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Image asset not found.' USING ERRCODE = 'P0002';
    END IF;

    FOR v_elem IN SELECT value FROM pg_catalog.jsonb_array_elements(p_targets) LOOP
        v_vid := (v_elem ->> 'variant_id')::UUID;
        v_exp_asset := NULLIF(v_elem ->> 'expected_image_asset_id', '')::UUID;
        v_exp_ver := (v_elem ->> 'expected_image_version')::INTEGER;
        IF v_exp_ver IS NULL OR v_exp_ver < 1 THEN
            RAISE EXCEPTION 'Missing or invalid expected image version.' USING ERRCODE = '22023';
        END IF;

        SELECT * INTO v_variant FROM public.product_variants WHERE id = v_vid FOR UPDATE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Product variant not found: %', v_vid USING ERRCODE = 'P0002';
        END IF;
        IF v_variant.image_asset_id IS DISTINCT FROM v_exp_asset OR v_variant.image_version <> v_exp_ver THEN
            RAISE EXCEPTION 'Product image for ''%'' changed since selection. Refresh and try again.', v_variant.variant_key
                USING ERRCODE = '40001';
        END IF;

        IF v_variant.image_asset_id = p_asset_id THEN
            v_skipped := v_skipped + 1;
        ELSE
            IF v_variant.image_asset_id IS NOT NULL THEN
                v_replace_cnt := v_replace_cnt + 1;
            END IF;
            IF NOT (v_vid = ANY(v_to_update)) THEN
                v_to_update := pg_catalog.array_append(v_to_update, v_vid);
            END IF;
        END IF;
    END LOOP;

    IF v_replace_cnt > 0 AND NOT COALESCE(p_confirm_replace, FALSE) THEN
        RAISE EXCEPTION 'Please confirm replacing existing images on % product variant(s).', v_replace_cnt
            USING ERRCODE = '22023';
    END IF;

    SELECT cv.version INTO v_cur_ver FROM public.catalogue_versions AS cv ORDER BY cv.version DESC LIMIT 1;
    v_cur_ver := COALESCE(v_cur_ver, 0);

    IF COALESCE(pg_catalog.array_length(v_to_update, 1), 0) = 0 THEN
        RETURN jsonb_build_object(
            'version_incremented', FALSE,
            'catalogue_version', v_cur_ver,
            'updated_count', 0,
            'skipped_identical_count', v_skipped
        );
    END IF;

    v_next_ver := v_cur_ver + 1;
    PERFORM private.insert_catalogue_version_with_outbox(
        v_next_ver, v_now,
        'Assigned shared image to ' || pg_catalog.array_length(v_to_update, 1) || ' variant(s)'
    );

    UPDATE public.product_variants AS pv
    SET image_asset_id = p_asset_id,
        thumbnail_url = private.format_storage_image_url(v_img.thumb_storage_key, pv.image_version + 1),
        image_url = private.format_storage_image_url(v_img.detail_storage_key, pv.image_version + 1),
        image_version = pv.image_version + 1,
        catalogue_version = v_next_ver,
        updated_at = v_now
    WHERE pv.id = ANY(v_to_update);

    INSERT INTO private.audit_log (actor_user_id, action, target_type, target_id, details)
    VALUES (
        v_actor, 'SHARED_IMAGE_ASSIGNED', 'product_image', p_asset_id::TEXT,
        jsonb_build_object('updated_count', pg_catalog.array_length(v_to_update, 1), 'catalogue_version', v_next_ver)
    );

    RETURN jsonb_build_object(
        'version_incremented', TRUE,
        'catalogue_version', v_next_ver,
        'updated_count', pg_catalog.array_length(v_to_update, 1),
        'skipped_identical_count', v_skipped
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_remove_product_image(
    p_variant_id UUID,
    p_expected_image_asset_id UUID,
    p_expected_image_version INTEGER
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_variant public.product_variants%ROWTYPE;
    v_now TIMESTAMPTZ := pg_catalog.now();
    v_next_ver BIGINT;
BEGIN
    v_actor := private.require_owner();
    IF p_expected_image_asset_id IS NULL OR p_expected_image_version IS NULL OR p_expected_image_version < 1 THEN
        RAISE EXCEPTION 'Missing expected image asset ID or version.' USING ERRCODE = '22023';
    END IF;

    PERFORM private.acquire_publish_lock();

    SELECT * INTO v_variant FROM public.product_variants WHERE id = p_variant_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Product variant not found.' USING ERRCODE = 'P0002';
    END IF;
    IF v_variant.image_asset_id IS DISTINCT FROM p_expected_image_asset_id
       OR v_variant.image_version <> p_expected_image_version THEN
        RAISE EXCEPTION 'Product image changed since page loaded. Refresh and try again.'
            USING ERRCODE = '40001';
    END IF;

    SELECT COALESCE(MAX(version), 0) + 1 INTO v_next_ver FROM public.catalogue_versions;
    PERFORM private.insert_catalogue_version_with_outbox(
        v_next_ver, v_now, 'Removed product image for variant ' || v_variant.variant_key
    );

    UPDATE public.product_variants
    SET image_asset_id = NULL,
        thumbnail_url = NULL,
        image_url = NULL,
        image_version = image_version + 1,
        catalogue_version = v_next_ver,
        updated_at = v_now
    WHERE id = p_variant_id;

    INSERT INTO private.audit_log (actor_user_id, action, target_type, target_id, details)
    VALUES (
        v_actor, 'IMAGE_REMOVED', 'product_variant', p_variant_id::TEXT,
        jsonb_build_object('removed_asset_id', p_expected_image_asset_id, 'catalogue_version', v_next_ver)
    );

    RETURN jsonb_build_object(
        'version_incremented', TRUE,
        'catalogue_version', v_next_ver,
        'updated_count', 1
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_list_shared_assets(
    p_search TEXT DEFAULT NULL,
    p_limit INTEGER DEFAULT 40,
    p_offset INTEGER DEFAULT 0
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_limit INTEGER := LEAST(GREATEST(COALESCE(p_limit, 40), 1), 100);
    v_offset INTEGER := GREATEST(COALESCE(p_offset, 0), 0);
    v_pattern TEXT := CASE
        WHEN p_search IS NULL OR pg_catalog.btrim(p_search) = '' THEN NULL
        ELSE '%' || LOWER(pg_catalog.btrim(p_search)) || '%'
    END;
    v_items JSONB;
    v_total BIGINT;
BEGIN
    PERFORM private.require_owner();

    SELECT COUNT(*)
    INTO v_total
    FROM public.product_images AS pi
    WHERE v_pattern IS NULL
       OR EXISTS (
           SELECT 1
           FROM public.product_variants AS pv
           INNER JOIN public.companies AS c ON c.id = pv.company_id
           WHERE pv.image_asset_id = pi.id
             AND (
                 LOWER(pv.variant_key) LIKE v_pattern
                 OR LOWER(pv.product_name) LIKE v_pattern
                 OR LOWER(pv.product_code) LIKE v_pattern
                 OR LOWER(c.display_name) LIKE v_pattern
             )
       );

    SELECT COALESCE(jsonb_agg(obj), '[]'::JSONB)
    INTO v_items
    FROM (
        SELECT jsonb_build_object(
            'id', pi.id,
            'thumb_storage_key', pi.thumb_storage_key,
            'detail_storage_key', pi.detail_storage_key,
            'thumb_bytes', pi.thumb_bytes,
            'detail_bytes', pi.detail_bytes,
            'thumb_width', pi.thumb_width,
            'thumb_height', pi.thumb_height,
            'detail_width', pi.detail_width,
            'detail_height', pi.detail_height,
            'created_at', pi.created_at,
            'ref_count', (SELECT COUNT(*) FROM public.product_variants AS r WHERE r.image_asset_id = pi.id),
            'sample_product_name', (
                SELECT pv2.product_name FROM public.product_variants AS pv2
                WHERE pv2.image_asset_id = pi.id ORDER BY pv2.updated_at DESC LIMIT 1
            ),
            'companies', COALESCE(
                (SELECT jsonb_agg(DISTINCT c2.display_name)
                 FROM public.product_variants AS pv3
                 INNER JOIN public.companies AS c2 ON c2.id = pv3.company_id
                 WHERE pv3.image_asset_id = pi.id),
                '[]'::JSONB
            )
        ) AS obj
        FROM public.product_images AS pi
        WHERE v_pattern IS NULL
           OR EXISTS (
               SELECT 1
               FROM public.product_variants AS pv
               INNER JOIN public.companies AS c ON c.id = pv.company_id
               WHERE pv.image_asset_id = pi.id
                 AND (
                     LOWER(pv.variant_key) LIKE v_pattern
                     OR LOWER(pv.product_name) LIKE v_pattern
                     OR LOWER(pv.product_code) LIKE v_pattern
                     OR LOWER(c.display_name) LIKE v_pattern
                 )
           )
        ORDER BY pi.created_at DESC
        LIMIT v_limit OFFSET v_offset
    ) AS s;

    RETURN jsonb_build_object('items', v_items, 'total_elements', COALESCE(v_total, 0));
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_cleanup_orphan_image_records()
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_removed INTEGER := 0;
    v_keys TEXT[] := ARRAY[]::TEXT[];
    v_rec RECORD;
BEGIN
    v_actor := private.require_owner();
    PERFORM private.acquire_publish_lock();

    FOR v_rec IN
        SELECT pi.id, pi.thumb_storage_key, pi.detail_storage_key
        FROM public.product_images AS pi
        WHERE NOT EXISTS (
            SELECT 1 FROM public.product_variants AS pv WHERE pv.image_asset_id = pi.id
        )
    LOOP
        v_keys := pg_catalog.array_append(v_keys, v_rec.thumb_storage_key);
        v_keys := pg_catalog.array_append(v_keys, v_rec.detail_storage_key);
        DELETE FROM public.product_images WHERE id = v_rec.id;
        v_removed := v_removed + 1;
    END LOOP;

    INSERT INTO private.audit_log (actor_user_id, action, target_type, target_id, details)
    VALUES (v_actor, 'ORPHAN_IMAGES_CLEANED', 'storage', 'product-images', jsonb_build_object('db_records_removed', v_removed));

    RETURN jsonb_build_object(
        'db_records_removed', v_removed,
        'storage_keys_to_delete', to_jsonb(v_keys)
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_get_storage_usage()
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_asset_count BIGINT;
    v_thumb_bytes BIGINT;
    v_detail_bytes BIGINT;
    v_orphan_count BIGINT;
    v_db_bytes BIGINT;
BEGIN
    PERFORM private.require_owner();

    SELECT
        COUNT(*),
        COALESCE(SUM(thumb_bytes::BIGINT), 0),
        COALESCE(SUM(detail_bytes::BIGINT), 0)
    INTO v_asset_count, v_thumb_bytes, v_detail_bytes
    FROM public.product_images;

    SELECT COUNT(*) INTO v_orphan_count
    FROM public.product_images AS pi
    WHERE NOT EXISTS (SELECT 1 FROM public.product_variants AS pv WHERE pv.image_asset_id = pi.id);

    SELECT pg_catalog.pg_database_size(pg_catalog.current_database()) INTO v_db_bytes;

    RETURN jsonb_build_object(
        'asset_count', COALESCE(v_asset_count, 0),
        'thumb_bytes', COALESCE(v_thumb_bytes, 0),
        'detail_bytes', COALESCE(v_detail_bytes, 0),
        'total_image_bytes', COALESCE(v_thumb_bytes, 0) + COALESCE(v_detail_bytes, 0),
        'orphan_count', COALESCE(v_orphan_count, 0),
        'storage_quota_bytes', 1073741824::BIGINT,
        'database_size_bytes', COALESCE(v_db_bytes, 0),
        'database_quota_bytes', 524288000::BIGINT
    );
END;
$$;

-- Revoke PUBLIC & anon; grant authenticated.
REVOKE ALL ON FUNCTION public.admin_start_import_preview(TEXT, TEXT, TEXT, TEXT[], INTEGER) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_stage_import_batch(UUID, INTEGER, TEXT, JSONB) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_finalize_import_preview(UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_get_import_preview(UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_get_import_preview_diffs(UUID, TEXT, INTEGER, INTEGER) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_get_import_preview_errors(UUID, INTEGER, INTEGER) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_publish_import_preview(UUID, UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_cancel_import_preview(UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_cleanup_expired_previews() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_check_image_sha256(TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_publish_single_image(UUID, UUID, INTEGER, BOOLEAN, JSONB) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_assign_shared_image(UUID, JSONB, BOOLEAN) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_remove_product_image(UUID, UUID, INTEGER) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_list_shared_assets(TEXT, INTEGER, INTEGER) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_cleanup_orphan_image_records() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_get_storage_usage() FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.admin_start_import_preview(TEXT, TEXT, TEXT, TEXT[], INTEGER) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_stage_import_batch(UUID, INTEGER, TEXT, JSONB) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_finalize_import_preview(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_import_preview(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_import_preview_diffs(UUID, TEXT, INTEGER, INTEGER) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_import_preview_errors(UUID, INTEGER, INTEGER) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_publish_import_preview(UUID, UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_cancel_import_preview(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_cleanup_expired_previews() TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_check_image_sha256(TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_publish_single_image(UUID, UUID, INTEGER, BOOLEAN, JSONB) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_assign_shared_image(UUID, JSONB, BOOLEAN) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_remove_product_image(UUID, UUID, INTEGER) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_list_shared_assets(TEXT, INTEGER, INTEGER) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_cleanup_orphan_image_records() TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_storage_usage() TO authenticated;

-- Defense in depth: revoke PUBLIC/anon/authenticated on private helper functions added in 0004.
REVOKE ALL ON FUNCTION private.cleanup_expired_previews_internal() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.format_storage_image_url(TEXT, INTEGER) FROM PUBLIC, anon, authenticated;
