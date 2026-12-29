-- VoltDex Local Development Seed (Synthetic Data ONLY)
--
-- Contains ZERO owner bindings, ZERO personal emails, ZERO real manufacturer prices.
-- Safe for public repositories and disposable local Supabase stacks.

INSERT INTO public.catalogue_versions (version, published_at, change_summary)
VALUES (1, '2026-01-15T10:00:00Z', 'Synthetic local seed catalogue')
ON CONFLICT (version) DO NOTHING;

INSERT INTO public.companies (id, display_name, active, created_at, updated_at)
VALUES
    ('voltline-demo', 'VoltLine Demo', TRUE, '2026-01-15T10:00:00Z', '2026-01-15T10:00:00Z'),
    ('guarddemo', 'GuardDemo Electricals', TRUE, '2026-01-15T10:00:00Z', '2026-01-15T10:00:00Z'),
    ('lumina-syn', 'Lumina Synthetic', TRUE, '2026-01-15T10:00:00Z', '2026-01-15T10:00:00Z')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.product_variants (
    id, company_id, variant_key, product_code, product_name, category, series,
    description, colour, current_rating, voltage, modules, price_inr, price_type,
    unit, pack_quantity, image_asset_id, thumbnail_url, image_url, image_version,
    active, catalogue_version, created_at, updated_at
)
VALUES
    ('11111111-1111-4111-8111-000000000001', 'voltline-demo', 'SYN-SW-001-WHT', '00101', 'Synthetic 6A 1-Way Switch', 'Switches', 'VoltLine Core', 'Synthetic demo switch — not real pricing', 'White', '6A', '240V', 1, 115.00, 'DEMO_MRP', 'Pcs', 20, NULL, NULL, NULL, 1, TRUE, 1, '2026-01-15T10:00:00Z', '2026-01-15T10:00:00Z'),
    ('11111111-1111-4111-8111-000000000002', 'voltline-demo', 'SYN-SW-001-BLK', '00101', 'Synthetic 6A 1-Way Switch', 'Switches', 'VoltLine Core', 'Synthetic demo switch — black variant', 'Black', '6A', '240V', 1, 128.50, 'DEMO_MRP', 'Pcs', 20, NULL, NULL, NULL, 1, TRUE, 1, '2026-01-15T10:00:00Z', '2026-01-15T10:00:00Z'),
    ('11111111-1111-4111-8111-000000000003', 'voltline-demo', 'SYN-SK-016-WHT', '00216', 'Synthetic 16A Shuttered Socket', 'Sockets', 'VoltLine Core', 'Synthetic demo power socket', 'White', '16A', '240V', 2, 245.75, 'DEMO_MRP', 'Pcs', 10, NULL, NULL, NULL, 1, TRUE, 1, '2026-01-15T10:00:00Z', '2026-01-15T10:00:00Z'),
    ('11111111-1111-4111-8111-000000000004', 'voltline-demo', 'SYN-PLT-004-WHT', '00404', 'Synthetic 4-Module Cover Plate', 'Modular Plates', 'VoltLine Core', 'Synthetic demo modular cover plate', 'White', NULL, NULL, 4, 180.00, 'DEMO_MRP', 'Set', 10, NULL, NULL, NULL, 1, TRUE, 1, '2026-01-15T10:00:00Z', '2026-01-15T10:00:00Z'),
    ('11111111-1111-4111-8111-000000000005', 'guarddemo', 'GRD-MCB-C32-SP', 'MCB-032-SP', 'Synthetic 32A C-Curve MCB', 'MCBs', 'GuardPro', 'Synthetic demo single-pole MCB', NULL, '32A', '240V', 1, 310.00, 'DEMO_LP', 'Pcs', 12, NULL, NULL, NULL, 1, TRUE, 1, '2026-01-15T10:00:00Z', '2026-01-15T10:00:00Z'),
    ('11111111-1111-4111-8111-000000000006', 'guarddemo', 'GRD-RCCB-40-DP', 'RCCB-040-DP', 'Synthetic 40A 30mA RCCB', 'RCCBs', 'GuardPro', 'Synthetic demo double-pole RCCB', NULL, '40A', '240V', 2, 2490.00, 'DEMO_LP', 'Pcs', 4, NULL, NULL, NULL, 1, TRUE, 1, '2026-01-15T10:00:00Z', '2026-01-15T10:00:00Z'),
    ('11111111-1111-4111-8111-000000000007', 'lumina-syn', 'LUM-LED-9W-CDL', 'LED-009-CDL', 'Synthetic 9W LED Bulb', 'LED Lights', 'GlowDemo', 'Synthetic demo cool daylight LED bulb', 'White', NULL, '240V', NULL, 125.00, 'DEMO_MRP', 'Pcs', 50, NULL, NULL, NULL, 1, TRUE, 1, '2026-01-15T10:00:00Z', '2026-01-15T10:00:00Z'),
    ('11111111-1111-4111-8111-000000000008', 'lumina-syn', 'LUM-WIRE-2.5-RED', 'WIR-025-R', 'Synthetic 2.5 sq mm FR Wire', 'Wires', 'SafeCoil', 'Synthetic demo copper wire coil 90m', 'Red', '18A', '1100V', NULL, 2875.50, 'DEMO_LP', 'Coil', 1, NULL, NULL, NULL, 1, TRUE, 1, '2026-01-15T10:00:00Z', '2026-01-15T10:00:00Z')
ON CONFLICT (id) DO NOTHING;
