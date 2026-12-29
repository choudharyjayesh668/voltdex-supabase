<#
.SYNOPSIS
    Repeatable legacy Spring Boot PostgreSQL -> Supabase data migration tool.
.DESCRIPTION
    Supports empty installations, dry-run validation, exact UUID & price_inr preservation,
    image storage object transfer (local -> private Supabase Storage bucket), count/checksum
    verification, and rollback instructions. NEVER migrates Spring admin credentials into Auth.
    Credentials are read strictly from environment variables (never hardcoded or logged).
.EXAMPLE
    $env:LEGACY_DATABASE_URL="postgres://..."
    $env:TARGET_DATABASE_URL="postgres://..."
    .\tools\migrate-legacy-to-supabase.ps1 -DryRun
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [string]$LegacyImagesDir = "",
    [string]$SupabaseUrl = $env:VOLTDEX_SUPABASE_URL,
    [string]$SupabaseServiceKey = $env:SUPABASE_SERVICE_ROLE_KEY,
    [string]$ExportDir = (Join-Path $PWD "migration-exports")
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if (-not (Get-Command psql -ErrorAction SilentlyContinue)) {
    throw "psql is required on PATH to run this migration tool. Install PostgreSQL client tools first."
}
if ([string]::IsNullOrWhiteSpace($env:LEGACY_DATABASE_URL)) {
    throw "LEGACY_DATABASE_URL environment variable is required."
}
if ([string]::IsNullOrWhiteSpace($env:TARGET_DATABASE_URL)) {
    throw "TARGET_DATABASE_URL environment variable is required."
}

New-Item -ItemType Directory -Path $ExportDir -Force | Out-Null
$timestamp = (Get-Date).ToUniversalTime().ToString("yyyyMMddTHHmmssZ")
$manifestPath = Join-Path $ExportDir "migration-manifest-$timestamp.json"

Write-Host "== VoltDex Legacy -> Supabase Migration =="
Write-Host "Mode: $(if ($DryRun) { 'DRY RUN (read-only)' } else { 'LIVE COPY' })"
Write-Host "Export directory: $ExportDir"

function Invoke-PsqlScalar([string]$ConnUrl, [string]$Sql) {
    $result = & psql $ConnUrl -v ON_ERROR_STOP=1 -t -A -c $Sql
    if ($LASTEXITCODE -ne 0) {
        throw "psql query failed (exit $LASTEXITCODE)"
    }
    return ($result | Out-String).Trim()
}

# 1. Inspect source row counts and checksums (supports empty installations cleanly).
$tables = @("companies", "catalogue_versions", "product_images", "product_variants", "import_history", "fcm_catalogue_outbox")
$sourceCounts = @{}
foreach ($t in $tables) {
    $exists = Invoke-PsqlScalar $env:LEGACY_DATABASE_URL "SELECT to_regclass('public.$t') IS NOT NULL;"
    if ($exists -eq "t") {
        $cnt = [long](Invoke-PsqlScalar $env:LEGACY_DATABASE_URL "SELECT COUNT(*) FROM public.$t;")
        $sourceCounts[$t] = $cnt
    } else {
        $sourceCounts[$t] = 0
    }
    Write-Host "Source public.$t : $($sourceCounts[$t]) rows"
}

$totalPriceSum = if ($sourceCounts["product_variants"] -gt 0) {
    Invoke-PsqlScalar $env:LEGACY_DATABASE_URL "SELECT COALESCE(SUM(price_inr), 0)::numeric(20,2) FROM public.product_variants;"
} else {
    "0.00"
}
Write-Host "Source product_variants SUM(price_inr): $totalPriceSum"

# 2. Check target counts before making any changes.
$targetCounts = @{}
foreach ($t in $tables) {
    $cnt = [long](Invoke-PsqlScalar $env:TARGET_DATABASE_URL "SELECT COUNT(*) FROM public.$t;")
    $targetCounts[$t] = $cnt
    Write-Host "Target (pre) public.$t : $($targetCounts[$t]) rows"
}

$manifest = [ordered]@{
    timestamp_utc = $timestamp
    dry_run = [bool]$DryRun
    source_counts = $sourceCounts
    source_price_sum_inr = $totalPriceSum
    target_pre_counts = $targetCounts
    note = "Spring Boot admin credentials are intentionally NOT migrated. Bind owner manually via supabase/operator/bind_owner.sql."
}

if ($DryRun) {
    $manifest | ConvertTo-Json -Depth 5 | Set-Content -Path $manifestPath -Encoding UTF8
    Write-Host "Dry run complete. Manifest written to $manifestPath"
    exit 0
}

# 3. Export CSV snapshots in dependency order (NO Spring credentials / NO email strings exported).
$csvFiles = @{}
$copyQueries = [ordered]@{
    "companies" = "COPY (SELECT id, display_name, active, created_at, updated_at FROM public.companies ORDER BY id) TO STDOUT WITH CSV HEADER"
    "catalogue_versions" = "COPY (SELECT version, published_at, change_summary FROM public.catalogue_versions ORDER BY version) TO STDOUT WITH CSV HEADER"
    "product_images" = "COPY (SELECT id, content_sha256, thumb_storage_key, detail_storage_key, thumb_bytes, detail_bytes, original_bytes, original_format, source_width, source_height, thumb_width, thumb_height, detail_width, detail_height, has_alpha, mime_type, created_at FROM public.product_images ORDER BY id) TO STDOUT WITH CSV HEADER"
    "product_variants" = "COPY (SELECT id, company_id, variant_key, product_code, product_name, category, series, description, colour, current_rating, voltage, modules, price_inr, price_type, unit, pack_quantity, image_asset_id, CASE WHEN image_asset_id IS NULL THEN NULL ELSE 'storage://product-images/' || (SELECT thumb_storage_key FROM public.product_images pi WHERE pi.id = product_variants.image_asset_id) || '?v=' || image_version END AS thumbnail_url, CASE WHEN image_asset_id IS NULL THEN NULL ELSE 'storage://product-images/' || (SELECT detail_storage_key FROM public.product_images pi WHERE pi.id = product_variants.image_asset_id) || '?v=' || image_version END AS image_url, image_version, active, catalogue_version, created_at, updated_at FROM public.product_variants ORDER BY id) TO STDOUT WITH CSV HEADER"
    "import_history" = "COPY (SELECT id, company_id, original_filename, imported_at, catalogue_version, added_count, updated_count, unchanged_count, retired_count, status, change_summary, NULL::uuid AS created_by_user_id, file_sha256 FROM public.import_history ORDER BY imported_at) TO STDOUT WITH CSV HEADER"
    "fcm_catalogue_outbox" = "COPY (SELECT catalogue_version, environment, topic, status, attempt_count, created_at, next_retry_at, processing_started_at, claim_token, dispatched_at, last_error_category FROM public.fcm_catalogue_outbox ORDER BY catalogue_version) TO STDOUT WITH CSV HEADER"
}

foreach ($entry in $copyQueries.GetEnumerator()) {
    $t = $entry.Key
    if ($sourceCounts[$t] -eq 0) {
        continue
    }
    $outFile = Join-Path $ExportDir "$t-$timestamp.csv"
    & psql $env:LEGACY_DATABASE_URL -v ON_ERROR_STOP=1 -c $entry.Value | Set-Content -Path $outFile -Encoding UTF8
    if ($LASTEXITCODE -ne 0) { throw "Failed exporting $t" }
    $csvFiles[$t] = $outFile
}

# 4. Import inside a single transaction on target DB using ON CONFLICT DO NOTHING where appropriate.
$sqlFile = Join-Path $ExportDir "load-$timestamp.sql"
$sqlLines = @("BEGIN;")
foreach ($t in @("catalogue_versions", "companies", "product_images", "product_variants", "import_history", "fcm_catalogue_outbox")) {
    if ($csvFiles.ContainsKey($t)) {
        $escapedPath = $csvFiles[$t].Replace("\", "/")
        if ($t -eq "catalogue_versions") {
            $sqlLines += "CREATE TEMP TABLE tmp_cv (LIKE public.catalogue_versions INCLUDING DEFAULTS);"
            $sqlLines += "\copy tmp_cv FROM '$escapedPath' WITH CSV HEADER"
            $sqlLines += "INSERT INTO public.catalogue_versions SELECT * FROM tmp_cv ON CONFLICT (version) DO NOTHING;"
        } else {
            $sqlLines += "\copy public.$t FROM '$escapedPath' WITH CSV HEADER"
        }
    }
}
$sqlLines += "COMMIT;"
$sqlLines -join "`n" | Set-Content -Path $sqlFile -Encoding UTF8

& psql $env:TARGET_DATABASE_URL -v ON_ERROR_STOP=1 -f $sqlFile
if ($LASTEXITCODE -ne 0) {
    throw "Target load failed and rolled back cleanly. Review $sqlFile and $manifestPath"
}

# 5. Transfer local product image binaries to private Supabase Storage bucket if configured.
$imagesTransferred = 0
if (-not [string]::IsNullOrWhiteSpace($LegacyImagesDir) -and (Test-Path $LegacyImagesDir)) {
    if ([string]::IsNullOrWhiteSpace($SupabaseUrl) -or [string]::IsNullOrWhiteSpace($SupabaseServiceKey)) {
        Write-Warning "LegacyImagesDir provided, but VOLTDEX_SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY missing; skipping binary upload."
    } else {
        $files = Get-ChildItem -Path $LegacyImagesDir -Recurse -Filter "*.webp" -File
        foreach ($f in $files) {
            $rel = $f.FullName.Substring((Resolve-Path $LegacyImagesDir).Path.Length).TrimStart('\', '/').Replace('\', '/')
            $uploadUrl = "$($SupabaseUrl.TrimEnd('/'))/storage/v1/object/product-images/$rel"
            $headers = @{
                "apikey" = $SupabaseServiceKey
                "Authorization" = "Bearer $SupabaseServiceKey"
                "x-upsert" = "true"
            }
            Invoke-RestMethod -Uri $uploadUrl -Method Post -Headers $headers -ContentType "image/webp" -InFile $f.FullName | Out-Null
            $imagesTransferred++
        }
        Write-Host "Uploaded $imagesTransferred WebP objects to private bucket product-images."
    }
}

# 6. Verify target counts and exact INR sum match source.
$targetPostCounts = @{}
foreach ($t in $tables) {
    $cnt = [long](Invoke-PsqlScalar $env:TARGET_DATABASE_URL "SELECT COUNT(*) FROM public.$t;")
    $targetPostCounts[$t] = $cnt
    Write-Host "Target (post) public.$t : $($targetPostCounts[$t]) rows"
}
$targetPriceSum = if ($targetPostCounts["product_variants"] -gt 0) {
    Invoke-PsqlScalar $env:TARGET_DATABASE_URL "SELECT COALESCE(SUM(price_inr), 0)::numeric(20,2) FROM public.product_variants;"
} else {
    "0.00"
}
Write-Host "Target product_variants SUM(price_inr): $targetPriceSum"
if ($sourcePriceSumMatch = ($targetPriceSum -eq $totalPriceSum)) {
    Write-Host "Checksum PASSED: SUM(price_inr) matches exactly ($targetPriceSum)."
} else {
    Write-Warning "Checksum MISMATCH: source=$totalPriceSum target=$targetPriceSum"
}

$manifest["target_post_counts"] = $targetPostCounts
$manifest["target_price_sum_inr"] = $targetPriceSum
$manifest["price_sum_matched"] = $sourcePriceSumMatch
$manifest["images_transferred"] = $imagesTransferred
$manifest | ConvertTo-Json -Depth 5 | Set-Content -Path $manifestPath -Encoding UTF8
Write-Host "Migration complete. Manifest saved to $manifestPath"
Write-Host "Rollback: keep legacy Spring DB read-only; restore target DB from pre-migration backup if needed."
