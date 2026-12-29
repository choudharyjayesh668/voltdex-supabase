-- VoltDex Supabase Migration 0006 — Atomic Bulk Image Publishing & Orphan Storage Key Listing

CREATE OR REPLACE FUNCTION public.admin_publish_bulk_images(
    p_company_id TEXT,
    p_items JSONB,
    p_confirm_replacements BOOLEAN DEFAULT FALSE
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_elem JSONB;
    v_vid UUID;
    v_exp_asset UUID;
    v_exp_ver INTEGER;
    v_asset_meta JSONB;
    v_sha TEXT;
    v_asset_id UUID;
    v_thumb_key TEXT;
    v_detail_key TEXT;
    v_variant public.product_variants%ROWTYPE;
    v_seen_variants UUID[] := ARRAY[]::UUID[];
    v_any_replace BOOLEAN := FALSE;
    v_updated INTEGER := 0;
    v_skipped INTEGER := 0;
    v_new_assets INTEGER := 0;
    v_now TIMESTAMPTZ := pg_catalog.now();
    v_cur_ver BIGINT;
    v_next_ver BIGINT;
    v_to_apply JSONB := '[]'::JSONB;
    v_item JSONB;
BEGIN
    v_actor := private.require_owner();

    IF p_items IS NULL OR pg_catalog.jsonb_typeof(p_items) <> 'array' OR pg_catalog.jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'No matched or assigned images to publish.' USING ERRCODE = '22023';
    END IF;
    IF pg_catalog.jsonb_array_length(p_items) > 100 THEN
        RAISE EXCEPTION 'Bulk upload exceeds maximum of 100 images per batch.' USING ERRCODE = '22023';
    END IF;

    PERFORM private.acquire_publish_lock();

    -- Pass 1: lock and validate every target variant belongs to p_company_id and is not stale.
    FOR v_elem IN SELECT value FROM pg_catalog.jsonb_array_elements(p_items) LOOP
        v_vid := (v_elem ->> 'variant_id')::UUID;
        v_exp_asset := NULLIF(v_elem ->> 'expected_image_asset_id', '')::UUID;
        v_exp_ver := (v_elem ->> 'expected_image_version')::INTEGER;
        IF v_vid = ANY(v_seen_variants) THEN
            RAISE EXCEPTION 'Multiple uploaded files target the same product variant.' USING ERRCODE = '22023';
        END IF;
        v_seen_variants := pg_catalog.array_append(v_seen_variants, v_vid);

        IF v_exp_ver IS NULL OR v_exp_ver < 1 THEN
            RAISE EXCEPTION 'Missing or invalid expected image version.' USING ERRCODE = '22023';
        END IF;

        SELECT * INTO v_variant
        FROM public.product_variants
        WHERE id = v_vid
          AND company_id = p_company_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Selected product variant does not belong to company ''%''.', p_company_id
                USING ERRCODE = 'P0002';
        END IF;
        IF v_variant.image_asset_id IS DISTINCT FROM v_exp_asset OR v_variant.image_version <> v_exp_ver THEN
            RAISE EXCEPTION 'Product image for ''%'' changed since preview. Refresh and retry.', v_variant.variant_key
                USING ERRCODE = '40001';
        END IF;
        IF v_variant.image_asset_id IS NOT NULL THEN
            v_any_replace := TRUE;
        END IF;
    END LOOP;

    IF v_any_replace AND NOT COALESCE(p_confirm_replacements, FALSE) THEN
        RAISE EXCEPTION 'Please confirm replacing existing product images before publishing.' USING ERRCODE = '22023';
    END IF;

    -- Pass 2: ensure image assets exist (deduplicating by SHA-256) and collect updates.
    FOR v_elem IN SELECT value FROM pg_catalog.jsonb_array_elements(p_items) LOOP
        v_vid := (v_elem ->> 'variant_id')::UUID;
        v_asset_meta := v_elem -> 'asset_meta';
        v_sha := LOWER(pg_catalog.btrim(COALESCE(v_asset_meta ->> 'content_sha256', '')));
        IF v_sha !~ '^[0-9a-f]{64}$' THEN
            RAISE EXCEPTION 'Invalid image SHA-256 digest.' USING ERRCODE = '22023';
        END IF;

        SELECT id, thumb_storage_key, detail_storage_key
        INTO v_asset_id, v_thumb_key, v_detail_key
        FROM public.product_images
        WHERE content_sha256 = v_sha;

        IF NOT FOUND THEN
            v_asset_id := COALESCE(NULLIF(v_asset_meta ->> 'asset_id', '')::UUID, gen_random_uuid());
            v_thumb_key := pg_catalog.btrim(COALESCE(v_asset_meta ->> 'thumb_storage_key', ''));
            v_detail_key := pg_catalog.btrim(COALESCE(v_asset_meta ->> 'detail_storage_key', ''));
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
                v_asset_id, v_sha, v_thumb_key, v_detail_key,
                (v_asset_meta ->> 'thumb_bytes')::INTEGER,
                (v_asset_meta ->> 'detail_bytes')::INTEGER,
                (v_asset_meta ->> 'original_bytes')::INTEGER,
                UPPER(v_asset_meta ->> 'original_format'),
                (v_asset_meta ->> 'source_width')::INTEGER,
                (v_asset_meta ->> 'source_height')::INTEGER,
                (v_asset_meta ->> 'thumb_width')::INTEGER,
                (v_asset_meta ->> 'thumb_height')::INTEGER,
                (v_asset_meta ->> 'detail_width')::INTEGER,
                (v_asset_meta ->> 'detail_height')::INTEGER,
                COALESCE((v_asset_meta ->> 'has_alpha')::BOOLEAN, FALSE),
                'image/webp', v_now
            );
            v_new_assets := v_new_assets + 1;
        END IF;

        SELECT * INTO v_variant FROM public.product_variants WHERE id = v_vid;
        IF v_variant.image_asset_id = v_asset_id THEN
            v_skipped := v_skipped + 1;
        ELSE
            v_to_apply := v_to_apply || jsonb_build_array(
                jsonb_build_object(
                    'variant_id', v_vid,
                    'asset_id', v_asset_id,
                    'thumb_key', v_thumb_key,
                    'detail_key', v_detail_key,
                    'next_img_ver', v_variant.image_version + 1
                )
            );
        END IF;
    END LOOP;

    SELECT cv.version INTO v_cur_ver FROM public.catalogue_versions AS cv ORDER BY cv.version DESC LIMIT 1;
    v_cur_ver := COALESCE(v_cur_ver, 0);

    IF pg_catalog.jsonb_array_length(v_to_apply) = 0 THEN
        RETURN jsonb_build_object(
            'version_incremented', FALSE,
            'catalogue_version', v_cur_ver,
            'updated_count', 0,
            'skipped_identical_count', v_skipped,
            'new_assets_stored', v_new_assets
        );
    END IF;

    v_next_ver := v_cur_ver + 1;
    PERFORM private.insert_catalogue_version_with_outbox(
        v_next_ver,
        v_now,
        'Bulk image update for ' || p_company_id || ': ' || pg_catalog.jsonb_array_length(v_to_apply) || ' variant(s)'
    );

    FOR v_item IN SELECT value FROM pg_catalog.jsonb_array_elements(v_to_apply) LOOP
        UPDATE public.product_variants
        SET image_asset_id = (v_item ->> 'asset_id')::UUID,
            thumbnail_url = private.format_storage_image_url(v_item ->> 'thumb_key', (v_item ->> 'next_img_ver')::INTEGER),
            image_url = private.format_storage_image_url(v_item ->> 'detail_key', (v_item ->> 'next_img_ver')::INTEGER),
            image_version = (v_item ->> 'next_img_ver')::INTEGER,
            catalogue_version = v_next_ver,
            updated_at = v_now
        WHERE id = (v_item ->> 'variant_id')::UUID;
        v_updated := v_updated + 1;
    END LOOP;

    INSERT INTO private.audit_log (actor_user_id, action, target_type, target_id, details)
    VALUES (
        v_actor, 'BULK_IMAGES_PUBLISHED', 'company', p_company_id,
        jsonb_build_object('updated_count', v_updated, 'new_assets', v_new_assets, 'catalogue_version', v_next_ver)
    );

    RETURN jsonb_build_object(
        'version_incremented', TRUE,
        'catalogue_version', v_next_ver,
        'updated_count', v_updated,
        'skipped_identical_count', v_skipped,
        'new_assets_stored', v_new_assets
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_list_live_storage_keys()
RETURNS TABLE (storage_key VARCHAR(255))
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    PERFORM private.require_owner();
    RETURN QUERY
    SELECT pi.thumb_storage_key FROM public.product_images AS pi
    UNION
    SELECT pi.detail_storage_key FROM public.product_images AS pi;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_publish_bulk_images(TEXT, JSONB, BOOLEAN) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_list_live_storage_keys() FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.admin_publish_bulk_images(TEXT, JSONB, BOOLEAN) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_list_live_storage_keys() TO authenticated;
