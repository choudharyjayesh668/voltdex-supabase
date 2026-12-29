-- VoltDex Supabase Migration 0002 — Explicit Grants & Row Level Security
--
-- Security model:
--   - Default-deny everything for PUBLIC and anon.
--   - `private` schema and all objects inside it are completely revoked from API roles.
--   - Ordinary authenticated users have SELECT-only access to active published catalogue rows
--     and authorized product image metadata.
--   - Zero direct INSERT / UPDATE / DELETE privileges are granted on any catalogue table.
--   - All writes and privileged reads execute exclusively through owner-checked RPCs.

-- 1. Lock down private schema completely.
REVOKE ALL ON SCHEMA private FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL TABLES IN SCHEMA private FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA private FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA private FROM PUBLIC, anon, authenticated;

-- 2. Revoke all default table/sequence privileges in public from API roles.
REVOKE ALL ON TABLE public.companies FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.catalogue_versions FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.product_images FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.product_variants FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.import_history FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.fcm_catalogue_outbox FROM PUBLIC, anon, authenticated;

-- 3. Grant minimal read-only SELECT privileges strictly to authenticated users.
--    anon receives ZERO table privileges.
GRANT SELECT ON TABLE public.companies TO authenticated;
GRANT SELECT ON TABLE public.catalogue_versions TO authenticated;
GRANT SELECT ON TABLE public.product_images TO authenticated;
GRANT SELECT ON TABLE public.product_variants TO authenticated;
-- import_history and fcm_catalogue_outbox are owner-only; RLS further restricts them to private.is_owner().
GRANT SELECT ON TABLE public.import_history TO authenticated;
GRANT SELECT ON TABLE public.fcm_catalogue_outbox TO authenticated;

-- 4. Enable & force RLS on every exposed table and private table (defense-in-depth).
ALTER TABLE public.companies ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.companies FORCE ROW LEVEL SECURITY;

ALTER TABLE public.catalogue_versions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.catalogue_versions FORCE ROW LEVEL SECURITY;

ALTER TABLE public.product_images ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_images FORCE ROW LEVEL SECURITY;

ALTER TABLE public.product_variants ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_variants FORCE ROW LEVEL SECURITY;

ALTER TABLE public.import_history ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.import_history FORCE ROW LEVEL SECURITY;

ALTER TABLE public.fcm_catalogue_outbox ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.fcm_catalogue_outbox FORCE ROW LEVEL SECURITY;

ALTER TABLE private.app_owner ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.app_owner FORCE ROW LEVEL SECURITY;
ALTER TABLE private.app_config ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.app_config FORCE ROW LEVEL SECURITY;
ALTER TABLE private.audit_log ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.audit_log FORCE ROW LEVEL SECURITY;
ALTER TABLE private.import_previews ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.import_previews FORCE ROW LEVEL SECURITY;
ALTER TABLE private.import_preview_batches ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.import_preview_batches FORCE ROW LEVEL SECURITY;
ALTER TABLE private.import_staging_rows ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.import_staging_rows FORCE ROW LEVEL SECURITY;
ALTER TABLE private.import_staging_errors ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.import_staging_errors FORCE ROW LEVEL SECURITY;

-- 4b. Exposed narrow boolean owner check (evaluates strictly against auth.uid() via private.is_owner()).
--     Defining it before policies allows RLS to stay decoupled from the private schema so
--     neither `anon` nor `authenticated` ever needs USAGE or EXECUTE inside `private`.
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

REVOKE ALL ON FUNCTION public.is_current_user_owner() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_current_user_owner() TO authenticated;

-- 5. Read policies for exposed public tables (authenticated only).
--    (SELECT public.is_current_user_owner()) avoids per-row re-evaluation (initPlan).
CREATE POLICY companies_select_authenticated
    ON public.companies
    FOR SELECT
    TO authenticated
    USING (active = TRUE OR (SELECT public.is_current_user_owner()));

CREATE POLICY catalogue_versions_select_authenticated
    ON public.catalogue_versions
    FOR SELECT
    TO authenticated
    USING ((SELECT auth.uid()) IS NOT NULL);

CREATE POLICY product_variants_select_authenticated
    ON public.product_variants
    FOR SELECT
    TO authenticated
    USING (
        (SELECT public.is_current_user_owner())
        OR (
            active = TRUE
            AND EXISTS (
                SELECT 1
                FROM public.companies AS c
                WHERE c.id = product_variants.company_id
                  AND c.active = TRUE
            )
        )
    );

CREATE POLICY product_images_select_authenticated
    ON public.product_images
    FOR SELECT
    TO authenticated
    USING (
        (SELECT public.is_current_user_owner())
        OR EXISTS (
            SELECT 1
            FROM public.product_variants AS pv
            INNER JOIN public.companies AS c ON c.id = pv.company_id
            WHERE pv.image_asset_id = product_images.id
              AND pv.active = TRUE
              AND c.active = TRUE
        )
    );

CREATE POLICY import_history_select_owner_only
    ON public.import_history
    FOR SELECT
    TO authenticated
    USING ((SELECT public.is_current_user_owner()));

CREATE POLICY fcm_outbox_select_owner_only
    ON public.fcm_catalogue_outbox
    FOR SELECT
    TO authenticated
    USING ((SELECT public.is_current_user_owner()));
