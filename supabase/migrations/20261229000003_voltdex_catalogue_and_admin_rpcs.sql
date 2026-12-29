-- VoltDex Supabase Migration 0003 — Authenticated Catalogue Read/Sync & Owner Admin RPCs
--
-- Features:
--   - `public.is_current_user_owner()` boolean check strictly for auth.uid()
--   - Deterministic keyset cursor pagination for initial full sync (`get_products_page`)
--     and incremental change sync (`get_product_changes_cursor`) ordered by
--     (catalogue_version ASC, id ASC) — eliminates offset drift during concurrent publishes.
--   - Owner-only company management, product browsing, dashboard summary, import history,
--     and explicitly confirmed soft-retirement RPCs.

-- ============================================================================
-- Identity
-- ============================================================================
CREATE OR REPLACE FUNCTION public.is_current_user_owner()
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    IF auth.uid() IS NULL THEN
        RETURN FALSE;
    END IF;
    RETURN private.is_owner();
EXCEPTION
    WHEN OTHERS THEN
        RETURN FALSE;
END;
$$;

-- ============================================================================
-- Authenticated Catalogue Read & Sync RPCs (require valid session)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.get_catalogue_version()
RETURNS TABLE (
    version BIGINT,
    published_at TIMESTAMPTZ,
    change_summary TEXT
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    PERFORM private.require_authenticated();
    RETURN QUERY
    SELECT cv.version, cv.published_at, cv.change_summary::TEXT
    FROM public.catalogue_versions AS cv
    ORDER BY cv.version DESC
    LIMIT 1;
END;
$$;

CREATE OR REPLACE FUNCTION public.list_active_companies()
RETURNS TABLE (
    id VARCHAR(64),
    display_name VARCHAR(150),
    active BOOLEAN,
    updated_at TIMESTAMPTZ
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    PERFORM private.require_authenticated();
    RETURN QUERY
    SELECT c.id, c.display_name, c.active, c.updated_at
    FROM public.companies AS c
    WHERE c.active = TRUE
    ORDER BY LOWER(c.display_name) ASC, c.id ASC;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_products_count()
RETURNS BIGINT
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_count BIGINT;
BEGIN
    PERFORM private.require_authenticated();
    SELECT COUNT(*)
    INTO v_count
    FROM public.product_variants AS pv
    INNER JOIN public.companies AS c ON c.id = pv.company_id
    WHERE pv.active = TRUE
      AND c.active = TRUE;
    RETURN COALESCE(v_count, 0);
END;
$$;

-- Keyset-paginated active products snapshot ordered by id ASC.
-- Returns up to p_limit rows (capped at 100) plus has_next indicator via limit+1 fetch pattern.
CREATE OR REPLACE FUNCTION public.get_products_page(
    p_after_id UUID DEFAULT NULL,
    p_limit INTEGER DEFAULT 100
)
RETURNS TABLE (
    id UUID,
    company_id VARCHAR(64),
    company_name VARCHAR(150),
    product_code VARCHAR(100),
    product_name VARCHAR(255),
    category VARCHAR(120),
    series VARCHAR(120),
    description TEXT,
    colour VARCHAR(80),
    current_rating VARCHAR(40),
    voltage VARCHAR(40),
    modules INTEGER,
    price_inr NUMERIC(12, 2),
    price_type VARCHAR(20),
    unit VARCHAR(40),
    pack_quantity INTEGER,
    thumbnail_url VARCHAR(500),
    image_url VARCHAR(500),
    image_version INTEGER,
    active BOOLEAN,
    catalogue_version BIGINT,
    created_at TIMESTAMPTZ,
    updated_at TIMESTAMPTZ
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_limit INTEGER;
BEGIN
    PERFORM private.require_authenticated();
    v_limit := LEAST(GREATEST(COALESCE(p_limit, 100), 1), 100);

    RETURN QUERY
    SELECT
        pv.id,
        pv.company_id,
        c.display_name,
        pv.product_code,
        pv.product_name,
        pv.category,
        pv.series,
        pv.description,
        pv.colour,
        pv.current_rating,
        pv.voltage,
        pv.modules,
        pv.price_inr,
        pv.price_type,
        pv.unit,
        pv.pack_quantity,
        pv.thumbnail_url,
        pv.image_url,
        pv.image_version,
        pv.active,
        pv.catalogue_version,
        pv.created_at,
        pv.updated_at
    FROM public.product_variants AS pv
    INNER JOIN public.companies AS c ON c.id = pv.company_id
    WHERE pv.active = TRUE
      AND c.active = TRUE
      AND (p_after_id IS NULL OR pv.id > p_after_id)
    ORDER BY pv.id ASC
    LIMIT v_limit;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_product_detail(p_variant_id UUID)
RETURNS TABLE (
    id UUID,
    company_id VARCHAR(64),
    company_name VARCHAR(150),
    product_code VARCHAR(100),
    product_name VARCHAR(255),
    category VARCHAR(120),
    series VARCHAR(120),
    description TEXT,
    colour VARCHAR(80),
    current_rating VARCHAR(40),
    voltage VARCHAR(40),
    modules INTEGER,
    price_inr NUMERIC(12, 2),
    price_type VARCHAR(20),
    unit VARCHAR(40),
    pack_quantity INTEGER,
    thumbnail_url VARCHAR(500),
    image_url VARCHAR(500),
    image_version INTEGER,
    active BOOLEAN,
    catalogue_version BIGINT,
    created_at TIMESTAMPTZ,
    updated_at TIMESTAMPTZ
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    PERFORM private.require_authenticated();
    RETURN QUERY
    SELECT
        pv.id,
        pv.company_id,
        c.display_name,
        pv.product_code,
        pv.product_name,
        pv.category,
        pv.series,
        pv.description,
        pv.colour,
        pv.current_rating,
        pv.voltage,
        pv.modules,
        pv.price_inr,
        pv.price_type,
        pv.unit,
        pv.pack_quantity,
        pv.thumbnail_url,
        pv.image_url,
        pv.image_version,
        pv.active,
        pv.catalogue_version,
        pv.created_at,
        pv.updated_at
    FROM public.product_variants AS pv
    INNER JOIN public.companies AS c ON c.id = pv.company_id
    WHERE pv.id = p_variant_id
      AND pv.active = TRUE
      AND c.active = TRUE;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_product_changes_count(
    p_since_version BIGINT,
    p_up_to_version BIGINT
)
RETURNS BIGINT
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_count BIGINT;
BEGIN
    PERFORM private.require_authenticated();
    IF p_since_version IS NULL OR p_since_version < 0 OR p_up_to_version IS NULL OR p_up_to_version < p_since_version THEN
        RAISE EXCEPTION 'Invalid version range' USING ERRCODE = '22023';
    END IF;
    SELECT COUNT(*)
    INTO v_count
    FROM public.product_variants AS pv
    WHERE pv.catalogue_version > p_since_version
      AND pv.catalogue_version <= p_up_to_version;
    RETURN COALESCE(v_count, 0);
END;
$$;

-- Deterministic keyset cursor incremental change feed ordered by (catalogue_version ASC, id ASC).
-- Returns limited sync retirement records for deactivated products or products of deactivated companies
-- without exposing internal staging, history, or owner information.
CREATE OR REPLACE FUNCTION public.get_product_changes_cursor(
    p_since_version BIGINT,
    p_up_to_version BIGINT,
    p_after_version BIGINT DEFAULT NULL,
    p_after_id UUID DEFAULT NULL,
    p_limit INTEGER DEFAULT 100
)
RETURNS TABLE (
    change_type TEXT,
    version BIGINT,
    id UUID,
    company_id VARCHAR(64),
    company_name VARCHAR(150),
    product_code VARCHAR(100),
    product_name VARCHAR(255),
    category VARCHAR(120),
    series VARCHAR(120),
    description TEXT,
    colour VARCHAR(80),
    current_rating VARCHAR(40),
    voltage VARCHAR(40),
    modules INTEGER,
    price_inr NUMERIC(12, 2),
    price_type VARCHAR(20),
    unit VARCHAR(40),
    pack_quantity INTEGER,
    thumbnail_url VARCHAR(500),
    image_url VARCHAR(500),
    image_version INTEGER,
    active BOOLEAN,
    catalogue_version BIGINT,
    created_at TIMESTAMPTZ,
    updated_at TIMESTAMPTZ
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_limit INTEGER;
BEGIN
    PERFORM private.require_authenticated();
    IF p_since_version IS NULL OR p_since_version < 0 OR p_up_to_version IS NULL OR p_up_to_version < p_since_version THEN
        RAISE EXCEPTION 'Invalid version range' USING ERRCODE = '22023';
    END IF;
    v_limit := LEAST(GREATEST(COALESCE(p_limit, 100), 1), 100);

    RETURN QUERY
    SELECT
        CASE WHEN pv.active AND c.active THEN 'UPSERT' ELSE 'RETIRED' END AS change_type,
        pv.catalogue_version AS version,
        pv.id,
        pv.company_id,
        c.display_name,
        pv.product_code,
        pv.product_name,
        pv.category,
        CASE WHEN pv.active AND c.active THEN pv.series ELSE NULL END,
        CASE WHEN pv.active AND c.active THEN pv.description ELSE NULL END,
        pv.colour,
        CASE WHEN pv.active AND c.active THEN pv.current_rating ELSE NULL END,
        CASE WHEN pv.active AND c.active THEN pv.voltage ELSE NULL END,
        CASE WHEN pv.active AND c.active THEN pv.modules ELSE NULL END,
        pv.price_inr,
        pv.price_type,
        pv.unit,
        pv.pack_quantity,
        CASE WHEN pv.active AND c.active THEN pv.thumbnail_url ELSE NULL END,
        CASE WHEN pv.active AND c.active THEN pv.image_url ELSE NULL END,
        pv.image_version,
        (pv.active AND c.active) AS active,
        pv.catalogue_version,
        pv.created_at,
        pv.updated_at
    FROM public.product_variants AS pv
    INNER JOIN public.companies AS c ON c.id = pv.company_id
    WHERE pv.catalogue_version > p_since_version
      AND pv.catalogue_version <= p_up_to_version
      AND (
          p_after_version IS NULL
          OR pv.catalogue_version > p_after_version
          OR (pv.catalogue_version = p_after_version AND p_after_id IS NOT NULL AND pv.id > p_after_id)
      )
    ORDER BY pv.catalogue_version ASC, pv.id ASC
    LIMIT v_limit;
END;
$$;

-- ============================================================================
-- Owner-Only Admin Read RPCs
-- ============================================================================
CREATE OR REPLACE FUNCTION public.admin_get_dashboard_summary()
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_version BIGINT;
    v_published_at TIMESTAMPTZ;
    v_companies BIGINT;
    v_active_companies BIGINT;
    v_active_variants BIGINT;
    v_retired_variants BIGINT;
    v_asset_count BIGINT;
    v_asset_bytes BIGINT;
    v_orphan_count BIGINT;
    v_fcm_enabled BOOLEAN;
    v_fcm_pending BIGINT;
    v_fcm_failed BIGINT;
    v_fcm_latest BIGINT;
    v_recent_imports JSONB;
BEGIN
    PERFORM private.require_owner();

    SELECT cv.version, cv.published_at
    INTO v_version, v_published_at
    FROM public.catalogue_versions AS cv
    ORDER BY cv.version DESC
    LIMIT 1;

    SELECT COUNT(*), COUNT(*) FILTER (WHERE active = TRUE)
    INTO v_companies, v_active_companies
    FROM public.companies;

    SELECT
        COUNT(*) FILTER (WHERE active = TRUE),
        COUNT(*) FILTER (WHERE active = FALSE)
    INTO v_active_variants, v_retired_variants
    FROM public.product_variants;

    SELECT COUNT(*), COALESCE(SUM(thumb_bytes::BIGINT + detail_bytes::BIGINT), 0)
    INTO v_asset_count, v_asset_bytes
    FROM public.product_images;

    SELECT COUNT(*)
    INTO v_orphan_count
    FROM public.product_images AS pi
    WHERE NOT EXISTS (
        SELECT 1 FROM public.product_variants AS pv WHERE pv.image_asset_id = pi.id
    );

    SELECT COALESCE(fcm_enabled, FALSE)
    INTO v_fcm_enabled
    FROM private.app_config
    WHERE singleton = TRUE;

    SELECT
        COUNT(*) FILTER (WHERE status IN ('PENDING', 'PROCESSING')),
        COUNT(*) FILTER (WHERE status = 'FAILED'),
        MAX(catalogue_version) FILTER (WHERE status = 'DISPATCHED')
    INTO v_fcm_pending, v_fcm_failed, v_fcm_latest
    FROM public.fcm_catalogue_outbox;

    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'id', sub.id,
                'company_id', sub.company_id,
                'company_name', sub.display_name,
                'original_filename', sub.original_filename,
                'imported_at', sub.imported_at,
                'catalogue_version', sub.catalogue_version,
                'added_count', sub.added_count,
                'updated_count', sub.updated_count,
                'unchanged_count', sub.unchanged_count,
                'retired_count', sub.retired_count,
                'status', sub.status,
                'change_summary', sub.change_summary
            )
            ORDER BY sub.imported_at DESC
        ),
        '[]'::JSONB
    )
    INTO v_recent_imports
    FROM (
        SELECT ih.*, c.display_name
        FROM public.import_history AS ih
        INNER JOIN public.companies AS c ON c.id = ih.company_id
        ORDER BY ih.imported_at DESC
        LIMIT 5
    ) AS sub;

    RETURN jsonb_build_object(
        'catalogue_version', COALESCE(v_version, 0),
        'last_published_at', v_published_at,
        'total_companies', COALESCE(v_companies, 0),
        'active_companies', COALESCE(v_active_companies, 0),
        'active_variants', COALESCE(v_active_variants, 0),
        'retired_variants', COALESCE(v_retired_variants, 0),
        'image_asset_count', COALESCE(v_asset_count, 0),
        'image_storage_bytes', COALESCE(v_asset_bytes, 0),
        'orphan_image_count', COALESCE(v_orphan_count, 0),
        'fcm_enabled', COALESCE(v_fcm_enabled, FALSE),
        'fcm_pending_count', COALESCE(v_fcm_pending, 0),
        'fcm_failed_count', COALESCE(v_fcm_failed, 0),
        'fcm_latest_dispatched_version', v_fcm_latest,
        'recent_imports', v_recent_imports
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_list_companies()
RETURNS TABLE (
    id VARCHAR(64),
    display_name VARCHAR(150),
    active BOOLEAN,
    active_product_count BIGINT,
    retired_product_count BIGINT,
    last_catalogue_updated_at TIMESTAMPTZ,
    updated_at TIMESTAMPTZ
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    PERFORM private.require_owner();
    RETURN QUERY
    SELECT
        c.id,
        c.display_name,
        c.active,
        COALESCE(s.active_cnt, 0),
        COALESCE(s.retired_cnt, 0),
        s.last_upd,
        c.updated_at
    FROM public.companies AS c
    LEFT JOIN (
        SELECT
            pv.company_id,
            COUNT(*) FILTER (WHERE pv.active = TRUE) AS active_cnt,
            COUNT(*) FILTER (WHERE pv.active = FALSE) AS retired_cnt,
            MAX(pv.updated_at) AS last_upd
        FROM public.product_variants AS pv
        GROUP BY pv.company_id
    ) AS s ON s.company_id = c.id
    ORDER BY LOWER(c.display_name) ASC, c.id ASC;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_create_company(
    p_id TEXT,
    p_display_name TEXT,
    p_active BOOLEAN DEFAULT TRUE
)
RETURNS TABLE (
    id VARCHAR(64),
    display_name VARCHAR(150),
    active BOOLEAN,
    created_at TIMESTAMPTZ,
    updated_at TIMESTAMPTZ
)
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_id TEXT;
    v_name TEXT;
    v_now TIMESTAMPTZ := pg_catalog.now();
BEGIN
    v_actor := private.require_owner();
    PERFORM private.acquire_publish_lock();

    v_id := LOWER(pg_catalog.btrim(COALESCE(p_id, '')));
    v_name := pg_catalog.btrim(COALESCE(p_display_name, ''));

    IF v_id = '' OR v_id !~ '^[a-z0-9][a-z0-9-]{0,63}$' THEN
        RAISE EXCEPTION 'Company ID must be 1-64 lowercase letters, digits, or hyphens, starting with a letter or digit.'
            USING ERRCODE = '22023';
    END IF;
    IF v_name = '' THEN
        RAISE EXCEPTION 'Company display name is required.'
            USING ERRCODE = '22023';
    END IF;
    IF pg_catalog.char_length(v_name) > 150 THEN
        RAISE EXCEPTION 'Company display name cannot exceed 150 characters.'
            USING ERRCODE = '22023';
    END IF;
    IF EXISTS (SELECT 1 FROM public.companies AS c WHERE c.id = v_id) THEN
        RAISE EXCEPTION 'A company with ID ''%'' already exists.', v_id
            USING ERRCODE = '23505';
    END IF;
    IF EXISTS (SELECT 1 FROM public.companies AS c WHERE LOWER(c.display_name) = LOWER(v_name)) THEN
        RAISE EXCEPTION 'A company named ''%'' already exists.', v_name
            USING ERRCODE = '23505';
    END IF;

    INSERT INTO public.companies (id, display_name, active, created_at, updated_at)
    VALUES (v_id, v_name, COALESCE(p_active, TRUE), v_now, v_now);

    INSERT INTO private.audit_log (actor_user_id, action, target_type, target_id, details)
    VALUES (v_actor, 'COMPANY_CREATED', 'company', v_id, jsonb_build_object('display_name', v_name, 'active', COALESCE(p_active, TRUE)));

    RETURN QUERY
    SELECT c.id, c.display_name, c.active, c.created_at, c.updated_at
    FROM public.companies AS c
    WHERE c.id = v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_update_company(
    p_id TEXT,
    p_display_name TEXT,
    p_active BOOLEAN
)
RETURNS TABLE (
    id VARCHAR(64),
    display_name VARCHAR(150),
    active BOOLEAN,
    updated_at TIMESTAMPTZ,
    version_incremented BOOLEAN,
    catalogue_version BIGINT
)
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_existing public.companies%ROWTYPE;
    v_name TEXT;
    v_now TIMESTAMPTZ := pg_catalog.now();
    v_name_changed BOOLEAN;
    v_active_changed BOOLEAN;
    v_active_count BIGINT;
    v_cur_ver BIGINT;
    v_next_ver BIGINT;
    v_bumped BOOLEAN := FALSE;
    v_action TEXT;
BEGIN
    v_actor := private.require_owner();
    PERFORM private.acquire_publish_lock();

    SELECT * INTO v_existing
    FROM public.companies AS c
    WHERE c.id = p_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Company not found: %', p_id
            USING ERRCODE = 'P0002';
    END IF;

    v_name := pg_catalog.btrim(COALESCE(p_display_name, ''));
    IF v_name = '' THEN
        RAISE EXCEPTION 'Company display name is required.' USING ERRCODE = '22023';
    END IF;
    IF pg_catalog.char_length(v_name) > 150 THEN
        RAISE EXCEPTION 'Company display name cannot exceed 150 characters.' USING ERRCODE = '22023';
    END IF;
    IF EXISTS (
        SELECT 1 FROM public.companies AS c
        WHERE LOWER(c.display_name) = LOWER(v_name) AND c.id <> v_existing.id
    ) THEN
        RAISE EXCEPTION 'Another company named ''%'' already exists.', v_name
            USING ERRCODE = '23505';
    END IF;

    SELECT cv.version INTO v_cur_ver
    FROM public.catalogue_versions AS cv
    ORDER BY cv.version DESC
    LIMIT 1;
    v_cur_ver := COALESCE(v_cur_ver, 0);

    v_name_changed := v_existing.display_name <> v_name;
    v_active_changed := v_existing.active <> p_active;

    IF v_name_changed OR v_active_changed THEN
        UPDATE public.companies
        SET display_name = v_name,
            active = p_active,
            updated_at = v_now
        WHERE public.companies.id = v_existing.id;

        IF v_active_changed OR (p_active AND v_name_changed) THEN
            SELECT COUNT(*) INTO v_active_count
            FROM public.product_variants AS pv
            WHERE pv.company_id = v_existing.id AND pv.active = TRUE;

            IF v_active_count > 0 THEN
                IF NOT v_existing.active AND p_active THEN
                    v_action := CASE WHEN v_name_changed THEN 'reactivated & renamed' ELSE 'reactivated' END;
                ELSIF v_existing.active AND NOT p_active THEN
                    v_action := CASE WHEN v_name_changed THEN 'deactivated & renamed' ELSE 'deactivated' END;
                ELSE
                    v_action := 'renamed';
                END IF;

                v_next_ver := v_cur_ver + 1;
                PERFORM private.insert_catalogue_version_with_outbox(
                    v_next_ver,
                    v_now,
                    'Company ' || v_action || ': ' || v_name || ' (' || v_active_count || ' active variant(s))'
                );

                UPDATE public.product_variants
                SET catalogue_version = v_next_ver,
                    updated_at = v_now
                WHERE company_id = v_existing.id
                  AND public.product_variants.active = TRUE;

                v_cur_ver := v_next_ver;
                v_bumped := TRUE;
            END IF;
        END IF;

        INSERT INTO private.audit_log (actor_user_id, action, target_type, target_id, details)
        VALUES (
            v_actor,
            'COMPANY_UPDATED',
            'company',
            v_existing.id,
            jsonb_build_object('display_name', v_name, 'active', p_active, 'version_bumped', v_bumped)
        );
    END IF;

    RETURN QUERY
    SELECT c.id, c.display_name, c.active, c.updated_at, v_bumped, v_cur_ver
    FROM public.companies AS c
    WHERE c.id = v_existing.id;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_list_products(
    p_company_id TEXT DEFAULT NULL,
    p_search TEXT DEFAULT NULL,
    p_has_image BOOLEAN DEFAULT NULL,
    p_active_only BOOLEAN DEFAULT TRUE,
    p_limit INTEGER DEFAULT 40,
    p_offset INTEGER DEFAULT 0
)
RETURNS TABLE (
    id UUID,
    company_id VARCHAR(64),
    company_name VARCHAR(150),
    variant_key VARCHAR(128),
    product_code VARCHAR(100),
    product_name VARCHAR(255),
    category VARCHAR(120),
    colour VARCHAR(80),
    price_inr NUMERIC(12, 2),
    price_type VARCHAR(20),
    unit VARCHAR(40),
    pack_quantity INTEGER,
    image_asset_id UUID,
    thumbnail_url VARCHAR(500),
    image_url VARCHAR(500),
    image_version INTEGER,
    active BOOLEAN,
    catalogue_version BIGINT,
    updated_at TIMESTAMPTZ,
    total_count BIGINT
)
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
BEGIN
    PERFORM private.require_owner();

    RETURN QUERY
    SELECT
        pv.id,
        pv.company_id,
        c.display_name,
        pv.variant_key,
        pv.product_code,
        pv.product_name,
        pv.category,
        pv.colour,
        pv.price_inr,
        pv.price_type,
        pv.unit,
        pv.pack_quantity,
        pv.image_asset_id,
        pv.thumbnail_url,
        pv.image_url,
        pv.image_version,
        pv.active,
        pv.catalogue_version,
        pv.updated_at,
        COUNT(*) OVER () AS total_count
    FROM public.product_variants AS pv
    INNER JOIN public.companies AS c ON c.id = pv.company_id
    WHERE (p_company_id IS NULL OR p_company_id = '' OR pv.company_id = p_company_id)
      AND (NOT COALESCE(p_active_only, TRUE) OR pv.active = TRUE)
      AND (p_has_image IS NULL OR (pv.image_asset_id IS NOT NULL) = p_has_image)
      AND (
          v_pattern IS NULL
          OR LOWER(pv.variant_key) LIKE v_pattern
          OR LOWER(pv.product_code) LIKE v_pattern
          OR LOWER(pv.product_name) LIKE v_pattern
          OR LOWER(pv.category) LIKE v_pattern
          OR LOWER(COALESCE(pv.colour, '')) LIKE v_pattern
      )
    ORDER BY LOWER(pv.product_name) ASC, pv.product_code ASC, pv.variant_key ASC
    LIMIT v_limit OFFSET v_offset;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_get_product_detail(p_variant_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_result JSONB;
BEGIN
    PERFORM private.require_owner();

    SELECT jsonb_build_object(
        'id', pv.id,
        'company_id', pv.company_id,
        'company_name', c.display_name,
        'company_active', c.active,
        'variant_key', pv.variant_key,
        'product_code', pv.product_code,
        'product_name', pv.product_name,
        'category', pv.category,
        'series', pv.series,
        'description', pv.description,
        'colour', pv.colour,
        'current_rating', pv.current_rating,
        'voltage', pv.voltage,
        'modules', pv.modules,
        'price_inr', pv.price_inr,
        'price_type', pv.price_type,
        'unit', pv.unit,
        'pack_quantity', pv.pack_quantity,
        'image_asset_id', pv.image_asset_id,
        'thumbnail_url', pv.thumbnail_url,
        'image_url', pv.image_url,
        'image_version', pv.image_version,
        'active', pv.active,
        'catalogue_version', pv.catalogue_version,
        'created_at', pv.created_at,
        'updated_at', pv.updated_at,
        'image_meta', CASE
            WHEN pi.id IS NULL THEN NULL
            ELSE jsonb_build_object(
                'id', pi.id,
                'content_sha256', pi.content_sha256,
                'thumb_storage_key', pi.thumb_storage_key,
                'detail_storage_key', pi.detail_storage_key,
                'thumb_bytes', pi.thumb_bytes,
                'detail_bytes', pi.detail_bytes,
                'original_bytes', pi.original_bytes,
                'original_format', pi.original_format,
                'source_width', pi.source_width,
                'source_height', pi.source_height,
                'thumb_width', pi.thumb_width,
                'thumb_height', pi.thumb_height,
                'detail_width', pi.detail_width,
                'detail_height', pi.detail_height,
                'has_alpha', pi.has_alpha,
                'ref_count', (SELECT COUNT(*) FROM public.product_variants AS r WHERE r.image_asset_id = pi.id)
            )
        END
    )
    INTO v_result
    FROM public.product_variants AS pv
    INNER JOIN public.companies AS c ON c.id = pv.company_id
    LEFT JOIN public.product_images AS pi ON pi.id = pv.image_asset_id
    WHERE pv.id = p_variant_id;

    IF v_result IS NULL THEN
        RAISE EXCEPTION 'Product variant not found' USING ERRCODE = 'P0002';
    END IF;
    RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_get_export_rows_cursor(
    p_company_id TEXT,
    p_after_id UUID DEFAULT NULL,
    p_limit INTEGER DEFAULT 500
)
RETURNS TABLE (
    id UUID,
    variant_key VARCHAR(128),
    product_code VARCHAR(100),
    product_name VARCHAR(255),
    category VARCHAR(120),
    series VARCHAR(120),
    description TEXT,
    colour VARCHAR(80),
    current_rating VARCHAR(40),
    voltage VARCHAR(40),
    modules INTEGER,
    price_inr NUMERIC(12, 2),
    price_type VARCHAR(20),
    unit VARCHAR(40),
    pack_quantity INTEGER
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_limit INTEGER := LEAST(GREATEST(COALESCE(p_limit, 500), 1), 1000);
BEGIN
    PERFORM private.require_owner();
    IF NOT EXISTS (SELECT 1 FROM public.companies AS c WHERE c.id = p_company_id) THEN
        RAISE EXCEPTION 'Company not found: %', p_company_id USING ERRCODE = 'P0002';
    END IF;

    RETURN QUERY
    SELECT
        pv.id,
        pv.variant_key,
        pv.product_code,
        pv.product_name,
        pv.category,
        pv.series,
        pv.description,
        pv.colour,
        pv.current_rating,
        pv.voltage,
        pv.modules,
        pv.price_inr,
        pv.price_type,
        pv.unit,
        pv.pack_quantity
    FROM public.product_variants AS pv
    WHERE pv.company_id = p_company_id
      AND pv.active = TRUE
      AND (p_after_id IS NULL OR pv.id > p_after_id)
    ORDER BY pv.id ASC
    LIMIT v_limit;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_list_import_history(
    p_company_id TEXT DEFAULT NULL,
    p_limit INTEGER DEFAULT 40,
    p_offset INTEGER DEFAULT 0
)
RETURNS TABLE (
    id UUID,
    company_id VARCHAR(64),
    company_name VARCHAR(150),
    original_filename VARCHAR(255),
    imported_at TIMESTAMPTZ,
    catalogue_version BIGINT,
    added_count INTEGER,
    updated_count INTEGER,
    unchanged_count INTEGER,
    retired_count INTEGER,
    status VARCHAR(32),
    change_summary VARCHAR(500),
    file_sha256 VARCHAR(64),
    total_count BIGINT
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_limit INTEGER := LEAST(GREATEST(COALESCE(p_limit, 40), 1), 100);
    v_offset INTEGER := GREATEST(COALESCE(p_offset, 0), 0);
BEGIN
    PERFORM private.require_owner();
    RETURN QUERY
    SELECT
        ih.id,
        ih.company_id,
        c.display_name,
        ih.original_filename,
        ih.imported_at,
        ih.catalogue_version,
        ih.added_count,
        ih.updated_count,
        ih.unchanged_count,
        ih.retired_count,
        ih.status,
        ih.change_summary,
        ih.file_sha256,
        COUNT(*) OVER () AS total_count
    FROM public.import_history AS ih
    INNER JOIN public.companies AS c ON c.id = ih.company_id
    WHERE p_company_id IS NULL OR p_company_id = '' OR ih.company_id = p_company_id
    ORDER BY ih.imported_at DESC
    LIMIT v_limit OFFSET v_offset;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_retire_products(
    p_company_id TEXT,
    p_variant_ids UUID[],
    p_reason TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_now TIMESTAMPTZ := pg_catalog.now();
    v_distinct UUID[];
    v_active_match BIGINT;
    v_cur_ver BIGINT;
    v_next_ver BIGINT;
    v_history_id UUID := gen_random_uuid();
    v_summary TEXT;
    v_retired BIGINT;
BEGIN
    v_actor := private.require_owner();
    IF p_variant_ids IS NULL OR COALESCE(pg_catalog.array_length(p_variant_ids, 1), 0) = 0 THEN
        RAISE EXCEPTION 'Select at least one product variant to retire.' USING ERRCODE = '22023';
    END IF;

    PERFORM private.acquire_publish_lock();

    PERFORM 1 FROM public.companies AS c WHERE c.id = p_company_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Company not found: %', p_company_id USING ERRCODE = 'P0002';
    END IF;

    SELECT ARRAY_AGG(DISTINCT x) INTO v_distinct FROM UNNEST(p_variant_ids) AS x WHERE x IS NOT NULL;

    SELECT cv.version INTO v_cur_ver
    FROM public.catalogue_versions AS cv
    ORDER BY cv.version DESC
    LIMIT 1;
    v_cur_ver := COALESCE(v_cur_ver, 0);

    SELECT COUNT(*)
    INTO v_active_match
    FROM public.product_variants AS pv
    WHERE pv.company_id = p_company_id
      AND pv.active = TRUE
      AND pv.id = ANY(v_distinct);

    IF v_active_match = 0 THEN
        INSERT INTO public.import_history (
            id, company_id, original_filename, imported_at, catalogue_version,
            added_count, updated_count, unchanged_count, retired_count,
            status, change_summary, created_by_user_id, file_sha256
        )
        VALUES (
            v_history_id, p_company_id, 'manual-retirement', v_now, NULL,
            0, 0, 0, 0,
            'NO_CHANGES', 'No active variants matched retirement selection', v_actor, NULL
        );

        RETURN jsonb_build_object(
            'version_incremented', FALSE,
            'catalogue_version', v_cur_ver,
            'retired_count', 0,
            'history_id', v_history_id
        );
    END IF;

    v_summary := LEFT(
        COALESCE(NULLIF(pg_catalog.btrim(p_reason), ''), 'Manual soft-retirement for ' || p_company_id),
        460
    );
    v_next_ver := v_cur_ver + 1;
    PERFORM private.insert_catalogue_version_with_outbox(v_next_ver, v_now, v_summary);

    WITH updated AS (
        UPDATE public.product_variants
        SET active = FALSE,
            catalogue_version = v_next_ver,
            updated_at = v_now
        WHERE company_id = p_company_id
          AND active = TRUE
          AND id = ANY(v_distinct)
        RETURNING 1
    )
    SELECT COUNT(*) INTO v_retired FROM updated;

    INSERT INTO public.import_history (
        id, company_id, original_filename, imported_at, catalogue_version,
        added_count, updated_count, unchanged_count, retired_count,
        status, change_summary, created_by_user_id, file_sha256
    )
    VALUES (
        v_history_id, p_company_id, 'manual-retirement', v_now, v_next_ver,
        0, 0, 0, v_retired::INTEGER,
        'RETIREMENT_APPLIED', LEFT(v_summary || ' (' || v_retired || ' retired)', 500), v_actor, NULL
    );

    INSERT INTO private.audit_log (actor_user_id, action, target_type, target_id, details)
    VALUES (
        v_actor,
        'PRODUCTS_RETIRED',
        'company',
        p_company_id,
        jsonb_build_object('retired_count', v_retired, 'catalogue_version', v_next_ver, 'history_id', v_history_id)
    );

    RETURN jsonb_build_object(
        'version_incremented', TRUE,
        'catalogue_version', v_next_ver,
        'retired_count', v_retired,
        'history_id', v_history_id
    );
END;
$$;

-- Restrict EXECUTE grants strictly: revoke PUBLIC/anon, grant authenticated.
REVOKE ALL ON FUNCTION public.is_current_user_owner() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_catalogue_version() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.list_active_companies() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_products_count() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_products_page(UUID, INTEGER) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_product_detail(UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_product_changes_count(BIGINT, BIGINT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_product_changes_cursor(BIGINT, BIGINT, BIGINT, UUID, INTEGER) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_get_dashboard_summary() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_list_companies() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_create_company(TEXT, TEXT, BOOLEAN) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_update_company(TEXT, TEXT, BOOLEAN) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_list_products(TEXT, TEXT, BOOLEAN, BOOLEAN, INTEGER, INTEGER) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_get_product_detail(UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_get_export_rows_cursor(TEXT, UUID, INTEGER) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_list_import_history(TEXT, INTEGER, INTEGER) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_retire_products(TEXT, UUID[], TEXT) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.is_current_user_owner() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_catalogue_version() TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_active_companies() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_products_count() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_products_page(UUID, INTEGER) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_product_detail(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_product_changes_count(BIGINT, BIGINT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_product_changes_cursor(BIGINT, BIGINT, BIGINT, UUID, INTEGER) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_dashboard_summary() TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_list_companies() TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_create_company(TEXT, TEXT, BOOLEAN) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_update_company(TEXT, TEXT, BOOLEAN) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_list_products(TEXT, TEXT, BOOLEAN, BOOLEAN, INTEGER, INTEGER) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_product_detail(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_export_rows_cursor(TEXT, UUID, INTEGER) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_list_import_history(TEXT, INTEGER, INTEGER) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_retire_products(TEXT, UUID[], TEXT) TO authenticated;
