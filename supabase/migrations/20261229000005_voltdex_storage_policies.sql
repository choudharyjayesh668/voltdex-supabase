-- VoltDex Supabase Migration 0005 — Private Storage Buckets & RLS Policies
--
-- Security model:
--   - `product-images` bucket is STRICTLY PRIVATE (`public = false`).
--   - No permanent public URLs are permitted.
--   - Anonymous users (`anon`) have ZERO access.
--   - Ordinary authenticated users may SELECT only WebP objects referenced by at least one
--     active product variant belonging to an active company.
--   - INSERT, UPDATE, and DELETE on `product-images` are strictly owner-only.

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
    'product-images',
    'product-images',
    FALSE,
    5242880, -- 5 MB cap (detail target is 200 KB, thumb target is 15 KB)
    ARRAY['image/webp']
)
ON CONFLICT (id) DO UPDATE
SET public = FALSE,
    file_size_limit = EXCLUDED.file_size_limit,
    allowed_mime_types = EXCLUDED.allowed_mime_types;

-- Drop existing policies cleanly if re-run in disposable environments.
DROP POLICY IF EXISTS voltdex_product_images_select_authenticated ON storage.objects;
DROP POLICY IF EXISTS voltdex_product_images_insert_owner ON storage.objects;
DROP POLICY IF EXISTS voltdex_product_images_update_owner ON storage.objects;
DROP POLICY IF EXISTS voltdex_product_images_delete_owner ON storage.objects;

CREATE POLICY voltdex_product_images_select_authenticated
    ON storage.objects
    FOR SELECT
    TO authenticated
    USING (
        bucket_id = 'product-images'
        AND (
            (SELECT public.is_current_user_owner())
            OR EXISTS (
                SELECT 1
                FROM public.product_images AS pi
                INNER JOIN public.product_variants AS pv ON pv.image_asset_id = pi.id
                INNER JOIN public.companies AS c ON c.id = pv.company_id
                WHERE pv.active = TRUE
                  AND c.active = TRUE
                  AND (pi.thumb_storage_key = storage.objects.name OR pi.detail_storage_key = storage.objects.name)
            )
        )
    );

CREATE POLICY voltdex_product_images_insert_owner
    ON storage.objects
    FOR INSERT
    TO authenticated
    WITH CHECK (
        bucket_id = 'product-images'
        AND (SELECT public.is_current_user_owner())
    );

CREATE POLICY voltdex_product_images_update_owner
    ON storage.objects
    FOR UPDATE
    TO authenticated
    USING (
        bucket_id = 'product-images'
        AND (SELECT public.is_current_user_owner())
    )
    WITH CHECK (
        bucket_id = 'product-images'
        AND (SELECT public.is_current_user_owner())
    );

CREATE POLICY voltdex_product_images_delete_owner
    ON storage.objects
    FOR DELETE
    TO authenticated
    USING (
        bucket_id = 'product-images'
        AND (SELECT public.is_current_user_owner())
    );
