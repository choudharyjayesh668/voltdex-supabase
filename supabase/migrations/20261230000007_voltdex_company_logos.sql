-- VoltDex Supabase Migration 0007 — Centralized Company Logo Storage & Policies
--
-- Backward-compatible additive migration for cross-device company logo sync:
--   - Adds nullable/defaulted logo metadata columns to `public.companies`.
--   - Leaves all existing rows, products, prices, images, accounts, and existing RPC
--     signatures (`list_active_companies`, `admin_list_companies`, etc.) completely unchanged
--     so v1.2 installations continue working seamlessly.
--   - Creates private Storage bucket `company-logos` (WebP only, 5 MB cap, public = false).
--   - Enforces read-only access to published active-company logos for authenticated users,
--     zero access for `anon`, and owner-only upload/replace/delete via RLS + RPCs.
--   - Does NOT bump `catalogue_versions` when logos change, so clients sync logos without
--     re-downloading the product catalogue.

-- 1. Additive logo metadata columns on public.companies
ALTER TABLE public.companies
    ADD COLUMN IF NOT EXISTS logo_storage_key VARCHAR(255),
    ADD COLUMN IF NOT EXISTS logo_sha256 VARCHAR(64),
    ADD COLUMN IF NOT EXISTS logo_version INTEGER NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS logo_updated_at TIMESTAMPTZ;

DO $$
BEGIN
    ALTER TABLE public.companies
        ADD CONSTRAINT chk_companies_logo_version_non_neg
        CHECK (logo_version >= 0);
EXCEPTION
    WHEN duplicate_object THEN NULL;
END $$;

DO $$
BEGIN
    ALTER TABLE public.companies
        ADD CONSTRAINT chk_companies_logo_sha256_hex
        CHECK (logo_sha256 IS NULL OR logo_sha256 ~ '^[0-9a-f]{64}$');
EXCEPTION
    WHEN duplicate_object THEN NULL;
END $$;

DO $$
BEGIN
    ALTER TABLE public.companies
        ADD CONSTRAINT chk_companies_logo_key_safe
        CHECK (
            logo_storage_key IS NULL
            OR (
                logo_storage_key ~ '^[a-z0-9][a-z0-9-]{0,63}/[a-z0-9][a-z0-9._-]{0,180}\.webp$'
                AND logo_storage_key NOT LIKE '%..%'
            )
        );
EXCEPTION
    WHEN duplicate_object THEN NULL;
END $$;

DO $$
BEGIN
    ALTER TABLE public.companies
        ADD CONSTRAINT chk_companies_logo_meta_pair
        CHECK ((logo_storage_key IS NULL) = (logo_sha256 IS NULL));
EXCEPTION
    WHEN duplicate_object THEN NULL;
END $$;

CREATE INDEX IF NOT EXISTS idx_companies_logo_storage_key
    ON public.companies (logo_storage_key)
    WHERE logo_storage_key IS NOT NULL;

-- 2. Private Storage bucket: company-logos (WebP only, max 5 MB)
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
    'company-logos',
    'company-logos',
    FALSE,
    5242880,
    ARRAY['image/webp']
)
ON CONFLICT (id) DO UPDATE
SET public = FALSE,
    file_size_limit = EXCLUDED.file_size_limit,
    allowed_mime_types = EXCLUDED.allowed_mime_types;

-- 3. Storage RLS policies (default-deny for anon; read-only active published logos for authenticated)
DROP POLICY IF EXISTS voltdex_company_logos_select_authenticated ON storage.objects;
DROP POLICY IF EXISTS voltdex_company_logos_insert_owner ON storage.objects;
DROP POLICY IF EXISTS voltdex_company_logos_update_owner ON storage.objects;
DROP POLICY IF EXISTS voltdex_company_logos_delete_owner ON storage.objects;

CREATE POLICY voltdex_company_logos_select_authenticated
    ON storage.objects
    FOR SELECT
    TO authenticated
    USING (
        bucket_id = 'company-logos'
        AND (
            (SELECT public.is_current_user_owner())
            OR EXISTS (
                SELECT 1
                FROM public.companies AS c
                WHERE c.active = TRUE
                  AND c.logo_storage_key = storage.objects.name
            )
        )
    );

CREATE POLICY voltdex_company_logos_insert_owner
    ON storage.objects
    FOR INSERT
    TO authenticated
    WITH CHECK (
        bucket_id = 'company-logos'
        AND (SELECT public.is_current_user_owner())
    );

CREATE POLICY voltdex_company_logos_update_owner
    ON storage.objects
    FOR UPDATE
    TO authenticated
    USING (
        bucket_id = 'company-logos'
        AND (SELECT public.is_current_user_owner())
    )
    WITH CHECK (
        bucket_id = 'company-logos'
        AND (SELECT public.is_current_user_owner())
    );

CREATE POLICY voltdex_company_logos_delete_owner
    ON storage.objects
    FOR DELETE
    TO authenticated
    USING (
        bucket_id = 'company-logos'
        AND (SELECT public.is_current_user_owner())
    );

-- 4. Authenticated read RPC for active companies' published logos
CREATE OR REPLACE FUNCTION public.list_active_company_logos()
RETURNS TABLE (
    company_id VARCHAR(64),
    logo_storage_key VARCHAR(255),
    logo_version INTEGER,
    logo_sha256 VARCHAR(64),
    logo_updated_at TIMESTAMPTZ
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
        c.id,
        c.logo_storage_key,
        c.logo_version,
        c.logo_sha256,
        c.logo_updated_at
    FROM public.companies AS c
    WHERE c.active = TRUE
      AND c.logo_storage_key IS NOT NULL
      AND c.logo_sha256 IS NOT NULL
    ORDER BY c.id ASC;
END;
$$;

-- 5. Owner-only read RPC (includes inactive companies so Admin stays consistent)
CREATE OR REPLACE FUNCTION public.admin_list_company_logos()
RETURNS TABLE (
    company_id VARCHAR(64),
    logo_storage_key VARCHAR(255),
    logo_version INTEGER,
    logo_sha256 VARCHAR(64),
    logo_updated_at TIMESTAMPTZ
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
        c.logo_storage_key,
        c.logo_version,
        c.logo_sha256,
        c.logo_updated_at
    FROM public.companies AS c
    WHERE c.logo_storage_key IS NOT NULL
      AND c.logo_sha256 IS NOT NULL
    ORDER BY c.id ASC;
END;
$$;

-- 6. Owner-only publish/replace company logo metadata (requires uploaded object in Storage)
CREATE OR REPLACE FUNCTION public.admin_set_company_logo(
    p_company_id TEXT,
    p_storage_key TEXT,
    p_sha256 TEXT,
    p_expected_logo_version INTEGER DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_id TEXT;
    v_key TEXT;
    v_sha TEXT;
    v_existing public.companies%ROWTYPE;
    v_previous_key TEXT;
    v_next_version INTEGER;
    v_now TIMESTAMPTZ := pg_catalog.now();
BEGIN
    v_actor := private.require_owner();

    v_id := LOWER(pg_catalog.btrim(COALESCE(p_company_id, '')));
    v_key := pg_catalog.btrim(COALESCE(p_storage_key, ''));
    v_sha := LOWER(pg_catalog.btrim(COALESCE(p_sha256, '')));

    IF v_id = '' THEN
        RAISE EXCEPTION 'Company ID is required.' USING ERRCODE = '22023';
    END IF;
    IF v_key = ''
       OR v_key LIKE '%..%'
       OR v_key LIKE '%\\%'
       OR LEFT(v_key, 1) = '/'
       OR LEFT(v_key, pg_catalog.char_length(v_id) + 1) <> (v_id || '/')
       OR v_key !~ '^[a-z0-9][a-z0-9-]{0,63}/[a-z0-9][a-z0-9._-]{0,180}\.webp$' THEN
        RAISE EXCEPTION 'Invalid company logo storage key.' USING ERRCODE = '22023';
    END IF;
    IF v_sha !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'Invalid logo SHA-256 digest.' USING ERRCODE = '22023';
    END IF;

    SELECT * INTO v_existing
    FROM public.companies AS c
    WHERE c.id = v_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Company not found: %', v_id USING ERRCODE = 'P0002';
    END IF;

    IF p_expected_logo_version IS NOT NULL AND v_existing.logo_version <> p_expected_logo_version THEN
        RAISE EXCEPTION 'Company logo for ''%'' was updated concurrently (expected v%, actual v%).',
            v_id, p_expected_logo_version, v_existing.logo_version
            USING ERRCODE = '40001';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM storage.objects AS o
        WHERE o.bucket_id = 'company-logos'
          AND o.name = v_key
    ) THEN
        RAISE EXCEPTION 'Logo file must be uploaded to company-logos storage before publishing.'
            USING ERRCODE = 'P0002';
    END IF;

    v_previous_key := v_existing.logo_storage_key;
    v_next_version := v_existing.logo_version + 1;

    UPDATE public.companies
    SET logo_storage_key = v_key,
        logo_sha256 = v_sha,
        logo_version = v_next_version,
        logo_updated_at = v_now,
        updated_at = v_now
    WHERE id = v_id;

    INSERT INTO private.audit_log (actor_user_id, action, target_type, target_id, details)
    VALUES (
        v_actor,
        CASE WHEN v_previous_key IS NULL THEN 'COMPANY_LOGO_SET' ELSE 'COMPANY_LOGO_REPLACED' END,
        'company',
        v_id,
        jsonb_build_object(
            'logo_version', v_next_version,
            'logo_storage_key', v_key,
            'replaced_previous', v_previous_key IS NOT NULL
        )
    );

    RETURN jsonb_build_object(
        'company_id', v_id,
        'logo_storage_key', v_key,
        'logo_version', v_next_version,
        'logo_sha256', v_sha,
        'logo_updated_at', v_now,
        'previous_storage_key', v_previous_key
    );
END;
$$;

-- 7. Owner-only remove company logo metadata
CREATE OR REPLACE FUNCTION public.admin_remove_company_logo(
    p_company_id TEXT,
    p_expected_logo_version INTEGER DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_id TEXT;
    v_existing public.companies%ROWTYPE;
    v_removed_key TEXT;
    v_next_version INTEGER;
    v_now TIMESTAMPTZ := pg_catalog.now();
BEGIN
    v_actor := private.require_owner();

    v_id := LOWER(pg_catalog.btrim(COALESCE(p_company_id, '')));
    IF v_id = '' THEN
        RAISE EXCEPTION 'Company ID is required.' USING ERRCODE = '22023';
    END IF;

    SELECT * INTO v_existing
    FROM public.companies AS c
    WHERE c.id = v_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Company not found: %', v_id USING ERRCODE = 'P0002';
    END IF;

    IF p_expected_logo_version IS NOT NULL AND v_existing.logo_version <> p_expected_logo_version THEN
        RAISE EXCEPTION 'Company logo for ''%'' was updated concurrently (expected v%, actual v%).',
            v_id, p_expected_logo_version, v_existing.logo_version
            USING ERRCODE = '40001';
    END IF;

    IF v_existing.logo_storage_key IS NULL THEN
        RETURN jsonb_build_object(
            'company_id', v_id,
            'removed', FALSE,
            'logo_version', v_existing.logo_version,
            'logo_updated_at', v_existing.logo_updated_at,
            'removed_storage_key', NULL
        );
    END IF;

    v_removed_key := v_existing.logo_storage_key;
    v_next_version := v_existing.logo_version + 1;

    UPDATE public.companies
    SET logo_storage_key = NULL,
        logo_sha256 = NULL,
        logo_version = v_next_version,
        logo_updated_at = v_now,
        updated_at = v_now
    WHERE id = v_id;

    INSERT INTO private.audit_log (actor_user_id, action, target_type, target_id, details)
    VALUES (
        v_actor,
        'COMPANY_LOGO_REMOVED',
        'company',
        v_id,
        jsonb_build_object('logo_version', v_next_version, 'removed_storage_key', v_removed_key)
    );

    RETURN jsonb_build_object(
        'company_id', v_id,
        'removed', TRUE,
        'logo_version', v_next_version,
        'logo_updated_at', v_now,
        'removed_storage_key', v_removed_key
    );
END;
$$;

-- 8. Explicit function privileges (zero access for PUBLIC / anon)
REVOKE ALL ON FUNCTION public.list_active_company_logos() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_list_company_logos() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_set_company_logo(TEXT, TEXT, TEXT, INTEGER) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_remove_company_logo(TEXT, INTEGER) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.list_active_company_logos() TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_list_company_logos() TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_set_company_logo(TEXT, TEXT, TEXT, INTEGER) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_remove_company_logo(TEXT, INTEGER) TO authenticated;
