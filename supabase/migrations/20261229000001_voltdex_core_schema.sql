-- VoltDex Supabase Migration 0001 — Core Schema & Private Owner Binding
--
-- Preserves exact parity with Spring Boot Flyway migrations V1-V5:
--   - UUID product variant IDs & string company IDs
--   - Exact INR prices stored as NUMERIC(12,2) (never floating point)
--   - UTC timestamps (TIMESTAMPTZ)
--   - Content-addressed WebP image deduplication (product_images)
--   - Versioned catalogue history & optional FCM transactional outbox
--
-- Security baseline:
--   - `private` schema is NEVER exposed through PostgREST (`config.toml` schemas = ["public", "storage"]).
--   - NO initial owner row is seeded in migrations. An operator binds the owner UUID manually
--     using `supabase/operator/bind_owner.sql`.

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ============================================================================
-- Private schema (never exposed via PostgREST / Data API)
-- ============================================================================
CREATE SCHEMA IF NOT EXISTS private;

REVOKE ALL ON SCHEMA private FROM PUBLIC;
REVOKE ALL ON SCHEMA private FROM anon;
REVOKE ALL ON SCHEMA private FROM authenticated;

-- Singleton owner binding referencing auth.users(id).
-- Deleting the auth user automatically cascades and revokes ownership.
CREATE TABLE private.app_owner (
    singleton BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (singleton = TRUE),
    user_id UUID UNIQUE NOT NULL REFERENCES auth.users (id) ON DELETE CASCADE,
    bound_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP
);

-- Narrow owner check based strictly on authenticated caller identity (auth.uid()).
-- Never trusts emails, metadata, client-supplied IDs, or embedded secrets.
CREATE OR REPLACE FUNCTION private.is_owner()
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid UUID;
BEGIN
    v_uid := auth.uid();
    IF v_uid IS NULL THEN
        RETURN FALSE;
    END IF;
    RETURN EXISTS (
        SELECT 1
        FROM private.app_owner AS o
        WHERE o.singleton = TRUE
          AND o.user_id = v_uid
    );
EXCEPTION
    WHEN OTHERS THEN
        RETURN FALSE;
END;
$$;

CREATE OR REPLACE FUNCTION private.require_owner()
RETURNS UUID
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid UUID;
BEGIN
    v_uid := auth.uid();
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Authentication required'
            USING ERRCODE = '28000';
    END IF;
    IF NOT private.is_owner() THEN
        RAISE EXCEPTION 'Owner access required'
            USING ERRCODE = '42501';
    END IF;
    RETURN v_uid;
END;
$$;

CREATE OR REPLACE FUNCTION private.require_authenticated()
RETURNS UUID
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid UUID;
BEGIN
    v_uid := auth.uid();
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Authentication required'
            USING ERRCODE = '28000';
    END IF;
    RETURN v_uid;
END;
$$;

-- Shared transaction-scoped advisory lock serializing all catalogue mutations
-- (Excel publishing, company updates, manual retirements, and image updates).
CREATE OR REPLACE FUNCTION private.acquire_publish_lock()
RETURNS VOID
LANGUAGE sql
VOLATILE
SET search_path = ''
AS $$
    SELECT pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended('voltdex:catalogue:publish', 0)
    );
$$;

-- Runtime configuration for optional FCM outbox enqueueing (off by default).
CREATE TABLE private.app_config (
    singleton BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (singleton = TRUE),
    fcm_enabled BOOLEAN NOT NULL DEFAULT FALSE,
    fcm_environment TEXT NOT NULL DEFAULT 'development'
        CHECK (fcm_environment IN ('development', 'production')),
    fcm_topic TEXT NOT NULL DEFAULT 'voltdex-catalogue-dev-v1'
        CHECK (pg_catalog.btrim(fcm_topic) <> ''),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP
);

INSERT INTO private.app_config (singleton, fcm_enabled, fcm_environment, fcm_topic)
VALUES (TRUE, FALSE, 'development', 'voltdex-catalogue-dev-v1')
ON CONFLICT (singleton) DO NOTHING;

-- Private audit log for privileged owner operations.
CREATE TABLE private.audit_log (
    id BIGSERIAL PRIMARY KEY,
    actor_user_id UUID NOT NULL,
    action TEXT NOT NULL CHECK (pg_catalog.btrim(action) <> ''),
    target_type TEXT NOT NULL,
    target_id TEXT,
    details JSONB NOT NULL DEFAULT '{}'::JSONB,
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE INDEX idx_private_audit_log_created_at
    ON private.audit_log (created_at DESC);

-- ============================================================================
-- Public Catalogue Schema (exact parity with Spring Boot V1-V5)
-- ============================================================================
CREATE TABLE public.companies (
    id VARCHAR(64) PRIMARY KEY,
    display_name VARCHAR(150) NOT NULL,
    active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT chk_companies_id_not_blank CHECK (pg_catalog.btrim(id) <> ''),
    CONSTRAINT chk_companies_id_format CHECK (id ~ '^[a-z0-9][a-z0-9-]{0,63}$'),
    CONSTRAINT chk_companies_name_not_blank CHECK (pg_catalog.btrim(display_name) <> '')
);

CREATE UNIQUE INDEX ux_companies_display_name_lower
    ON public.companies (LOWER(display_name));

CREATE INDEX idx_companies_active_name
    ON public.companies (active, LOWER(display_name), id);

CREATE TABLE public.catalogue_versions (
    version BIGINT PRIMARY KEY,
    published_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    change_summary VARCHAR(500),
    CONSTRAINT chk_catalogue_versions_non_negative CHECK (version >= 0)
);

-- Baseline empty catalogue version.
INSERT INTO public.catalogue_versions (version, change_summary)
VALUES (0, 'Initial catalogue schema')
ON CONFLICT (version) DO NOTHING;

CREATE TABLE public.product_images (
    id UUID PRIMARY KEY,
    content_sha256 VARCHAR(64) NOT NULL,
    thumb_storage_key VARCHAR(255) NOT NULL,
    detail_storage_key VARCHAR(255) NOT NULL,
    thumb_bytes INTEGER NOT NULL,
    detail_bytes INTEGER NOT NULL,
    original_bytes INTEGER NOT NULL,
    original_format VARCHAR(16) NOT NULL,
    source_width INTEGER NOT NULL,
    source_height INTEGER NOT NULL,
    thumb_width INTEGER NOT NULL,
    thumb_height INTEGER NOT NULL,
    detail_width INTEGER NOT NULL,
    detail_height INTEGER NOT NULL,
    has_alpha BOOLEAN NOT NULL DEFAULT FALSE,
    mime_type VARCHAR(32) NOT NULL DEFAULT 'image/webp',
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT ux_product_images_sha256 UNIQUE (content_sha256),
    CONSTRAINT chk_product_images_sha256_hex CHECK (content_sha256 ~ '^[0-9a-f]{64}$'),
    CONSTRAINT chk_product_images_thumb_key_not_blank CHECK (pg_catalog.btrim(thumb_storage_key) <> ''),
    CONSTRAINT chk_product_images_detail_key_not_blank CHECK (pg_catalog.btrim(detail_storage_key) <> ''),
    CONSTRAINT chk_product_images_thumb_bytes_pos CHECK (thumb_bytes > 0),
    CONSTRAINT chk_product_images_detail_bytes_pos CHECK (detail_bytes > 0),
    CONSTRAINT chk_product_images_original_bytes_pos CHECK (original_bytes > 0),
    CONSTRAINT chk_product_images_format CHECK (original_format IN ('JPEG', 'PNG', 'WEBP')),
    CONSTRAINT chk_product_images_dims_pos CHECK (
        source_width > 0 AND source_height > 0
        AND thumb_width > 0 AND thumb_height > 0
        AND detail_width > 0 AND detail_height > 0
    )
);

CREATE TABLE public.product_variants (
    id UUID PRIMARY KEY,
    company_id VARCHAR(64) NOT NULL,
    variant_key VARCHAR(128) NOT NULL,
    product_code VARCHAR(100) NOT NULL,
    product_name VARCHAR(255) NOT NULL,
    category VARCHAR(120) NOT NULL,
    series VARCHAR(120),
    description TEXT,
    colour VARCHAR(80),
    current_rating VARCHAR(40),
    voltage VARCHAR(40),
    modules INTEGER,
    price_inr NUMERIC(12, 2) NOT NULL,
    price_type VARCHAR(20) NOT NULL,
    unit VARCHAR(40) NOT NULL,
    pack_quantity INTEGER NOT NULL DEFAULT 1,
    image_asset_id UUID,
    thumbnail_url VARCHAR(500),
    image_url VARCHAR(500),
    image_version INTEGER NOT NULL DEFAULT 1,
    active BOOLEAN NOT NULL DEFAULT TRUE,
    catalogue_version BIGINT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT fk_product_variants_company
        FOREIGN KEY (company_id) REFERENCES public.companies (id) ON DELETE RESTRICT,
    CONSTRAINT fk_product_variants_catalogue_version
        FOREIGN KEY (catalogue_version) REFERENCES public.catalogue_versions (version) ON DELETE RESTRICT,
    CONSTRAINT fk_product_variants_image_asset
        FOREIGN KEY (image_asset_id) REFERENCES public.product_images (id) ON DELETE RESTRICT,
    CONSTRAINT chk_product_variants_variant_key_not_blank CHECK (pg_catalog.btrim(variant_key) <> ''),
    CONSTRAINT chk_product_variants_code_not_blank CHECK (pg_catalog.btrim(product_code) <> ''),
    CONSTRAINT chk_product_variants_name_not_blank CHECK (pg_catalog.btrim(product_name) <> ''),
    CONSTRAINT chk_product_variants_category_not_blank CHECK (pg_catalog.btrim(category) <> ''),
    CONSTRAINT chk_product_variants_unit_not_blank CHECK (pg_catalog.btrim(unit) <> ''),
    CONSTRAINT chk_product_variants_modules_positive CHECK (modules IS NULL OR modules > 0),
    CONSTRAINT chk_product_variants_price_non_negative CHECK (price_inr >= 0),
    CONSTRAINT chk_product_variants_price_type
        CHECK (price_type IN ('MRP', 'LP', 'NET', 'DEMO_MRP', 'DEMO_LP')),
    CONSTRAINT chk_product_variants_pack_qty_positive CHECK (pack_quantity > 0),
    CONSTRAINT chk_product_variants_image_version_positive CHECK (image_version >= 1)
);

CREATE UNIQUE INDEX ux_product_variants_company_variant_key
    ON public.product_variants (company_id, LOWER(variant_key));

CREATE INDEX idx_product_variants_company_id
    ON public.product_variants (company_id);

CREATE INDEX idx_product_variants_company_active
    ON public.product_variants (company_id, active);

CREATE INDEX idx_product_variants_company_has_image
    ON public.product_variants (company_id, active, (image_asset_id IS NOT NULL));

CREATE INDEX idx_product_variants_product_code
    ON public.product_variants (product_code);

CREATE INDEX idx_product_variants_category
    ON public.product_variants (category);

CREATE INDEX idx_product_variants_colour
    ON public.product_variants (colour);

CREATE INDEX idx_product_variants_active_name_lower
    ON public.product_variants (active, LOWER(product_name));

CREATE INDEX idx_product_variants_company_code_colour
    ON public.product_variants (company_id, product_code, colour);

CREATE INDEX idx_product_variants_version_id
    ON public.product_variants (catalogue_version, id);

CREATE INDEX idx_product_variants_active_id
    ON public.product_variants (active, id);

CREATE INDEX idx_product_variants_image_asset_id
    ON public.product_variants (image_asset_id);

-- Import history records actor UUID (never stores raw personal email addresses).
CREATE TABLE public.import_history (
    id UUID PRIMARY KEY,
    company_id VARCHAR(64) NOT NULL,
    original_filename VARCHAR(255) NOT NULL,
    imported_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    catalogue_version BIGINT,
    added_count INTEGER NOT NULL DEFAULT 0,
    updated_count INTEGER NOT NULL DEFAULT 0,
    unchanged_count INTEGER NOT NULL DEFAULT 0,
    retired_count INTEGER NOT NULL DEFAULT 0,
    status VARCHAR(32) NOT NULL,
    change_summary VARCHAR(500),
    created_by_user_id UUID,
    file_sha256 VARCHAR(64),
    CONSTRAINT fk_import_history_company
        FOREIGN KEY (company_id) REFERENCES public.companies (id) ON DELETE RESTRICT,
    CONSTRAINT fk_import_history_catalogue_version
        FOREIGN KEY (catalogue_version) REFERENCES public.catalogue_versions (version) ON DELETE RESTRICT,
    CONSTRAINT chk_import_history_filename_not_blank CHECK (pg_catalog.btrim(original_filename) <> ''),
    CONSTRAINT chk_import_history_added_non_negative CHECK (added_count >= 0),
    CONSTRAINT chk_import_history_updated_non_negative CHECK (updated_count >= 0),
    CONSTRAINT chk_import_history_unchanged_non_negative CHECK (unchanged_count >= 0),
    CONSTRAINT chk_import_history_retired_non_negative CHECK (retired_count >= 0),
    CONSTRAINT chk_import_history_status
        CHECK (status IN ('PUBLISHED', 'NO_CHANGES', 'RETIREMENT_APPLIED', 'FAILED'))
);

CREATE INDEX idx_import_history_company_imported_at
    ON public.import_history (company_id, imported_at DESC);

CREATE INDEX idx_import_history_imported_at
    ON public.import_history (imported_at DESC);

CREATE INDEX idx_import_history_company_sha256
    ON public.import_history (company_id, file_sha256, status);

-- Optional FCM transactional outbox (exact parity with Spring Boot V5).
CREATE TABLE public.fcm_catalogue_outbox (
    catalogue_version BIGINT PRIMARY KEY,
    environment VARCHAR(20) NOT NULL,
    topic VARCHAR(64) NOT NULL,
    status VARCHAR(20) NOT NULL,
    attempt_count INTEGER NOT NULL DEFAULT 0,
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    next_retry_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    processing_started_at TIMESTAMPTZ,
    claim_token UUID,
    dispatched_at TIMESTAMPTZ,
    last_error_category VARCHAR(64),
    CONSTRAINT fk_fcm_outbox_catalogue_version
        FOREIGN KEY (catalogue_version) REFERENCES public.catalogue_versions (version) ON DELETE RESTRICT,
    CONSTRAINT chk_fcm_outbox_environment
        CHECK (environment IN ('development', 'production')),
    CONSTRAINT chk_fcm_outbox_topic_non_blank
        CHECK (pg_catalog.btrim(topic) <> ''),
    CONSTRAINT chk_fcm_outbox_status
        CHECK (status IN ('PENDING', 'PROCESSING', 'DISPATCHED', 'FAILED', 'COALESCED')),
    CONSTRAINT chk_fcm_outbox_attempts_non_negative
        CHECK (attempt_count >= 0)
);

CREATE INDEX idx_fcm_outbox_dispatch_queue
    ON public.fcm_catalogue_outbox (environment, status, next_retry_at, catalogue_version);

CREATE INDEX idx_fcm_outbox_status_dispatched
    ON public.fcm_catalogue_outbox (environment, status, dispatched_at);

-- ============================================================================
-- Private Excel Import Staging Tables (owner-only via RPCs; invisible to API)
-- ============================================================================
CREATE TABLE private.import_previews (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    owner_user_id UUID NOT NULL REFERENCES auth.users (id) ON DELETE CASCADE,
    company_id VARCHAR(64) NOT NULL REFERENCES public.companies (id) ON DELETE RESTRICT,
    company_display_name VARCHAR(150) NOT NULL,
    original_filename VARCHAR(255) NOT NULL,
    file_sha256 VARCHAR(64) NOT NULL CHECK (file_sha256 ~ '^[0-9a-f]{64}$'),
    base_catalogue_version BIGINT NOT NULL,
    present_optional_columns TEXT[] NOT NULL DEFAULT ARRAY[]::TEXT[],
    expected_batch_count INTEGER NOT NULL CHECK (expected_batch_count >= 0 AND expected_batch_count <= 2000),
    received_batch_count INTEGER NOT NULL DEFAULT 0 CHECK (received_batch_count >= 0),
    total_data_rows INTEGER NOT NULL DEFAULT 0 CHECK (total_data_rows >= 0),
    new_count INTEGER NOT NULL DEFAULT 0 CHECK (new_count >= 0),
    updated_count INTEGER NOT NULL DEFAULT 0 CHECK (updated_count >= 0),
    unchanged_count INTEGER NOT NULL DEFAULT 0 CHECK (unchanged_count >= 0),
    missing_count INTEGER NOT NULL DEFAULT 0 CHECK (missing_count >= 0),
    invalid_row_count INTEGER NOT NULL DEFAULT 0 CHECK (invalid_row_count >= 0),
    error_count INTEGER NOT NULL DEFAULT 0 CHECK (error_count >= 0),
    large_price_change_count INTEGER NOT NULL DEFAULT 0 CHECK (large_price_change_count >= 0),
    previous_duplicate_import_at TIMESTAMPTZ,
    status VARCHAR(20) NOT NULL DEFAULT 'STAGING'
        CHECK (status IN ('STAGING', 'READY', 'HAS_ERRORS', 'PUBLISHING', 'PUBLISHED', 'CANCELLED', 'EXPIRED')),
    publish_token UUID,
    published_history_id UUID,
    published_catalogue_version BIGINT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    expires_at TIMESTAMPTZ NOT NULL,
    sealed_at TIMESTAMPTZ,
    published_at TIMESTAMPTZ
);

CREATE INDEX idx_private_import_previews_expires
    ON private.import_previews (status, expires_at);

CREATE TABLE private.import_preview_batches (
    preview_id UUID NOT NULL REFERENCES private.import_previews (id) ON DELETE CASCADE,
    batch_index INTEGER NOT NULL CHECK (batch_index >= 0),
    row_count INTEGER NOT NULL CHECK (row_count >= 0),
    batch_sha256 VARCHAR(64) NOT NULL CHECK (batch_sha256 ~ '^[0-9a-f]{64}$'),
    received_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (preview_id, batch_index)
);

CREATE TABLE private.import_staging_rows (
    id BIGSERIAL PRIMARY KEY,
    preview_id UUID NOT NULL REFERENCES private.import_previews (id) ON DELETE CASCADE,
    batch_index INTEGER NOT NULL,
    row_number INTEGER NOT NULL CHECK (row_number >= 2),
    variant_key VARCHAR(128) NOT NULL,
    variant_key_norm TEXT NOT NULL,
    product_code VARCHAR(100) NOT NULL,
    product_name VARCHAR(255) NOT NULL,
    category VARCHAR(120) NOT NULL,
    series VARCHAR(120),
    description TEXT,
    colour VARCHAR(80),
    current_rating VARCHAR(40),
    voltage VARCHAR(40),
    modules INTEGER,
    price_inr NUMERIC(12, 2) NOT NULL,
    price_type VARCHAR(20) NOT NULL,
    unit VARCHAR(40) NOT NULL,
    pack_quantity INTEGER NOT NULL,
    is_valid BOOLEAN NOT NULL DEFAULT TRUE,
    change_kind VARCHAR(16)
        CHECK (change_kind IS NULL OR change_kind IN ('NEW', 'UPDATED', 'UNCHANGED', 'MISSING')),
    existing_variant_id UUID,
    old_price_inr NUMERIC(12, 2),
    price_change_percent NUMERIC(18, 2),
    large_price_change BOOLEAN NOT NULL DEFAULT FALSE,
    reactivated BOOLEAN NOT NULL DEFAULT FALSE
);

CREATE INDEX idx_private_staging_rows_preview_key
    ON private.import_staging_rows (preview_id, variant_key_norm);

CREATE INDEX idx_private_staging_rows_preview_kind
    ON private.import_staging_rows (preview_id, change_kind, row_number);

CREATE INDEX idx_private_staging_rows_preview_large
    ON private.import_staging_rows (preview_id, large_price_change, row_number)
    WHERE large_price_change = TRUE;

CREATE TABLE private.import_staging_errors (
    id BIGSERIAL PRIMARY KEY,
    preview_id UUID NOT NULL REFERENCES private.import_previews (id) ON DELETE CASCADE,
    row_number INTEGER NOT NULL,
    column_name VARCHAR(128) NOT NULL,
    message TEXT NOT NULL
);

CREATE INDEX idx_private_staging_errors_preview_row
    ON private.import_staging_errors (preview_id, row_number, id);

-- Helper: insert catalogue version + optional FCM outbox row inside caller's transaction.
CREATE OR REPLACE FUNCTION private.insert_catalogue_version_with_outbox(
    p_version BIGINT,
    p_published_at TIMESTAMPTZ,
    p_change_summary VARCHAR(500)
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_cfg private.app_config%ROWTYPE;
BEGIN
    INSERT INTO public.catalogue_versions (version, published_at, change_summary)
    VALUES (p_version, p_published_at, LEFT(COALESCE(p_change_summary, 'Catalogue update'), 500));

    SELECT * INTO v_cfg FROM private.app_config WHERE singleton = TRUE;
    IF FOUND AND v_cfg.fcm_enabled THEN
        INSERT INTO public.fcm_catalogue_outbox (
            catalogue_version, environment, topic, status, attempt_count, created_at, next_retry_at
        )
        VALUES (
            p_version, v_cfg.fcm_environment, v_cfg.fcm_topic, 'PENDING', 0, p_published_at, p_published_at
        )
        ON CONFLICT (catalogue_version) DO NOTHING;
    END IF;
END;
$$;
