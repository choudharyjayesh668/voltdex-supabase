<#
.SYNOPSIS
    Runs live HTTP Auth, PostgREST, RPC, and private Storage security tests against a disposable local Supabase stack.
.DESCRIPTION
    Never run against production data. Requires `npx supabase start` running locally.
#>
[CmdletBinding()]
param(
    [string]$SupabaseUrl = "http://127.0.0.1:54321",
    [string]$PublishableKey = $env:VOLTDEX_SUPABASE_PUBLISHABLE_KEY,
    [string]$OwnerEmail = $env:VOLTDEX_TEST_OWNER_EMAIL,
    [string]$OwnerPassword = $env:VOLTDEX_TEST_OWNER_PASSWORD
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# The test creates accounts and uploads objects. Reject hosted targets.
$testUrl = [uri]$SupabaseUrl
if (-not $testUrl.IsAbsoluteUri -or $testUrl.Scheme -notin @("http","https") -or
    $testUrl.Host -notin @("127.0.0.1","localhost","[::1]") -or $testUrl.UserInfo -or
    $testUrl.Query -or $testUrl.Fragment -or $testUrl.AbsolutePath -ne "/") {
    throw "Use only a disposable local Supabase API URL."
}

if ([string]::IsNullOrWhiteSpace($PublishableKey)) {
    throw "Set VOLTDEX_SUPABASE_PUBLISHABLE_KEY (from 'npx supabase status') before running."
}

$base = $SupabaseUrl.TrimEnd('/')
$passed = 0
$failed = 0

function Assert-Test([string]$Name, [bool]$Condition, [string]$Detail = "") {
    if ($Condition) {
        Write-Host "PASS: $Name" -ForegroundColor Green
        $script:passed++
    } else {
        Write-Host "FAIL: $Name ($Detail)" -ForegroundColor Red
        $script:failed++
    }
}

# 1. Anonymous requests must be denied on catalogue tables and RPCs.
foreach ($path in @(
    "/rest/v1/companies?select=*",
    "/rest/v1/product_variants?select=*",
    "/rest/v1/rpc/get_catalogue_version",
    "/rest/v1/rpc/admin_get_dashboard_summary"
)) {
    $status = 0
    try {
        Invoke-WebRequest -Uri "$base$path" -Headers @{ apikey = $PublishableKey } -Method Get -ErrorAction Stop | Out-Null
        $status = 200
    } catch {
        if ($_.Exception.Response) {
            $status = [int]$_.Exception.Response.StatusCode
        }
    }
    Assert-Test "Anon denied on $path" ($status -in 401, 403, 404, 405) "HTTP $status"
}

# 2. Sign up disposable tester account & verify tester permissions.
$rand = [guid]::NewGuid().ToString("N").Substring(0, 8)
$testerEmail = "tester-$rand@example.invalid"
$testerPassword = "Test!$rand#A1"

$signupBody = @{ email = $testerEmail; password = $testerPassword } | ConvertTo-Json
$testerSession = Invoke-RestMethod -Uri "$base/auth/v1/signup" -Method Post -Headers @{ apikey = $PublishableKey } -ContentType "application/json" -Body $signupBody
Assert-Test "Tester signup returns access_token" (-not [string]::IsNullOrWhiteSpace($testerSession.access_token))

$testerHeaders = @{
    apikey = $PublishableKey
    Authorization = "Bearer $($testerSession.access_token)"
}

$isOwner = Invoke-RestMethod -Uri "$base/rest/v1/rpc/is_current_user_owner" -Method Post -Headers $testerHeaders -ContentType "application/json" -Body "{}"
Assert-Test "Tester is_current_user_owner is false" ($isOwner -eq $false)

$version = Invoke-RestMethod -Uri "$base/rest/v1/rpc/get_catalogue_version" -Method Post -Headers $testerHeaders -ContentType "application/json" -Body "{}"
Assert-Test "Tester can read catalogue version" ($null -ne $version)

$testerAdminStatus = 0
try {
    Invoke-WebRequest -Uri "$base/rest/v1/rpc/admin_get_dashboard_summary" -Method Post -Headers $testerHeaders -ContentType "application/json" -Body "{}" -ErrorAction Stop | Out-Null
    $testerAdminStatus = 200
} catch {
    if ($_.Exception.Response) { $testerAdminStatus = [int]$_.Exception.Response.StatusCode }
}
Assert-Test "Tester denied admin_get_dashboard_summary" ($testerAdminStatus -in 401, 403) "HTTP $testerAdminStatus"

# 3. Verify private schema is not exposed via PostgREST.
$privateStatus = 0
try {
    Invoke-WebRequest -Uri "$base/rest/v1/app_owner?select=*" -Headers ($testerHeaders + @{ "Accept-Profile" = "private" }) -Method Get -ErrorAction Stop | Out-Null
    $privateStatus = 200
} catch {
    if ($_.Exception.Response) { $privateStatus = [int]$_.Exception.Response.StatusCode }
}
Assert-Test "private schema not exposed" ($privateStatus -in 400, 401, 403, 404, 406) "HTTP $privateStatus"

# 4. Wrong password rejected with non-revealing error.
$badLoginStatus = 0
try {
    Invoke-WebRequest -Uri "$base/auth/v1/token?grant_type=password" -Method Post -Headers @{ apikey = $PublishableKey } -ContentType "application/json" -Body (@{ email = $testerEmail; password = "WrongPassword1!" } | ConvertTo-Json) -ErrorAction Stop | Out-Null
    $badLoginStatus = 200
} catch {
    if ($_.Exception.Response) { $badLoginStatus = [int]$_.Exception.Response.StatusCode }
}
Assert-Test "Invalid password rejected" ($badLoginStatus -eq 400) "HTTP $badLoginStatus"

function Invoke-HttpCapture {
    param(
        [string]$Uri,
        [string]$Method = "Get",
        [hashtable]$Headers = @{},
        [object]$Body = $null
    )
    try {
        $params = @{
            Uri = $Uri
            Method = $Method
            Headers = $Headers
            ErrorAction = "Stop"
        }
        if ($null -ne $Body) {
            $params["Body"] = $Body
        }
        # UseBasicParsing is required in PowerShell 5.1 (ignored harmlessly in PS 7+ or omitted on PS 7).
        if ($PSVersionTable.PSVersion.Major -lt 6) {
            $params["UseBasicParsing"] = $true
        }
        $resp = Invoke-WebRequest @params
        return @{
            Status = [int]$resp.StatusCode
            Body = [string]$resp.Content
            Bytes = if ($resp.RawContentStream) {
                $ms = New-Object System.IO.MemoryStream
                $resp.RawContentStream.Position = 0
                $resp.RawContentStream.CopyTo($ms)
                $ms.ToArray()
            } else {
                [byte[]]@()
            }
        }
    } catch {
        $status = 0
        $errBody = ""
        if ($_.Exception.Response) {
            $status = [int]$_.Exception.Response.StatusCode
            if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
                $errBody = [string]$_.ErrorDetails.Message
            } elseif ($_.Exception.Response -is [System.Net.HttpWebResponse]) {
                try {
                    $stream = $_.Exception.Response.GetResponseStream()
                    if ($stream) {
                        $reader = New-Object System.IO.StreamReader($stream)
                        $errBody = $reader.ReadToEnd()
                        $reader.Close()
                    }
                } catch {}
            } else {
                try {
                    $errBody = $_.Exception.Response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                } catch {}
            }
        }
        return @{
            Status = $status
            Body = $errBody
            Bytes = [byte[]]@()
        }
    }
}

# Valid 1x1 lossless WebP (RIFF/WEBP/VP8L, 38 bytes) used for owner upload, read-back, and tester denial tests.
# Verified by owner upload succeeding with HTTP 200 and exact byte-for-byte download match.
$validWebpBytes = [Convert]::FromBase64String("UklGRh4AAABXRUJQVlA4TBEAAAAvAAAAAAfQ//73v/+BiOh/AAA=")

# 4b. Verify unauthorized tester cannot upload a valid WebP to private Storage due to RLS/auth policy.
$testerProbeKey = "ci-probe/tester-probe-$rand.webp"
$testerUpload = Invoke-HttpCapture `
    -Uri "$base/storage/v1/object/product-images/$testerProbeKey" `
    -Method "Post" `
    -Headers ($testerHeaders + @{ "Content-Type" = "image/webp" }) `
    -Body $validWebpBytes
$testerUploadAuthDenied = ($testerUpload.Status -in 400, 401, 403) -and `
    ($testerUpload.Body -match '(?i)(row-level security|violates.*policy|unauthorized|forbidden|access denied|not authorized)')
Assert-Test "Tester denied valid WebP upload by authorization policy" $testerUploadAuthDenied "HTTP $($testerUpload.Status) body=$($testerUpload.Body)"

# 5. Owner auth & private Storage end-to-end checks (when synthetic local owner credentials are provided).
if (-not [string]::IsNullOrWhiteSpace($OwnerEmail) -and -not [string]::IsNullOrWhiteSpace($OwnerPassword)) {
    $ownerBody = @{ email = $OwnerEmail; password = $OwnerPassword } | ConvertTo-Json
    $ownerSession = Invoke-RestMethod -Uri "$base/auth/v1/token?grant_type=password" -Method Post -Headers @{ apikey = $PublishableKey } -ContentType "application/json" -Body $ownerBody
    $ownerHeaders = @{ apikey = $PublishableKey; Authorization = "Bearer $($ownerSession.access_token)" }
    $ownerCheck = Invoke-RestMethod -Uri "$base/rest/v1/rpc/is_current_user_owner" -Method Post -Headers $ownerHeaders -ContentType "application/json" -Body "{}"
    Assert-Test "Owner is_current_user_owner is true" ($ownerCheck -eq $true)
    $summary = Invoke-RestMethod -Uri "$base/rest/v1/rpc/admin_get_dashboard_summary" -Method Post -Headers $ownerHeaders -ContentType "application/json" -Body "{}"
    Assert-Test "Owner can fetch dashboard summary" ($null -ne $summary.catalogue_version)

    $ownerObjectKey = "ci-probe/owner-valid-$rand.webp"
    $uploaded = $false
    try {
        # 5a. Owner uploads a real valid WebP image to private Storage.
        $ownerUpload = Invoke-HttpCapture `
            -Uri "$base/storage/v1/object/product-images/$ownerObjectKey" `
            -Method "Post" `
            -Headers ($ownerHeaders + @{ "Content-Type" = "image/webp" }) `
            -Body $validWebpBytes
        Assert-Test "Owner can upload valid WebP to product-images" ($ownerUpload.Status -in 200, 201) "HTTP $($ownerUpload.Status) body=$($ownerUpload.Body)"
        $uploaded = ($ownerUpload.Status -in 200, 201)

        if ($uploaded) {
            # 5b. Owner can read back the exact uploaded WebP bytes via authenticated endpoint.
            $ownerRead = Invoke-HttpCapture `
                -Uri "$base/storage/v1/object/authenticated/product-images/$ownerObjectKey" `
                -Method "Get" `
                -Headers $ownerHeaders
            $sameBytes = ($ownerRead.Bytes.Length -eq $validWebpBytes.Length) -and `
                ([Convert]::ToBase64String($ownerRead.Bytes) -ceq [Convert]::ToBase64String($validWebpBytes))
            Assert-Test "Owner can read uploaded WebP with exact bytes" (($ownerRead.Status -eq 200) -and $sameBytes) "HTTP $($ownerRead.Status) len=$($ownerRead.Bytes.Length)"

            # 5c. Anonymous access to the EXISTING uploaded image must be denied on every Storage endpoint.
            $anonPublic = Invoke-HttpCapture `
                -Uri "$base/storage/v1/object/public/product-images/$ownerObjectKey" `
                -Method "Get" `
                -Headers @{ apikey = $PublishableKey }
            Assert-Test "Anon denied public URL for existing private image" ($anonPublic.Status -in 400, 401, 403, 404) "HTTP $($anonPublic.Status) body=$($anonPublic.Body)"

            $anonAuth = Invoke-HttpCapture `
                -Uri "$base/storage/v1/object/authenticated/product-images/$ownerObjectKey" `
                -Method "Get" `
                -Headers @{ apikey = $PublishableKey }
            $anonAuthDenied = ($anonAuth.Status -in 400, 401, 403) -and ($anonAuth.Body -match '(?i)(unauthorized|jwt|signature|access denied|not found|policy|forbidden)')
            Assert-Test "Anon denied authenticated URL for existing private image" $anonAuthDenied "HTTP $($anonAuth.Status) body=$($anonAuth.Body)"

            # 5d. Unauthorized tester cannot read an unreferenced owner-uploaded image.
            $testerRead = Invoke-HttpCapture `
                -Uri "$base/storage/v1/object/authenticated/product-images/$ownerObjectKey" `
                -Method "Get" `
                -Headers $testerHeaders
            Assert-Test "Tester denied unreferenced private image read" ($testerRead.Status -in 400, 401, 403, 404) "HTTP $($testerRead.Status) body=$($testerRead.Body)"
        }
    } finally {
        if ($uploaded) {
            $ownerDelete = Invoke-HttpCapture `
                -Uri "$base/storage/v1/object/product-images/$ownerObjectKey" `
                -Method "Delete" `
                -Headers $ownerHeaders
            Assert-Test "Owner cleanup deletes synthetic probe image" ($ownerDelete.Status -in 200, 204) "HTTP $($ownerDelete.Status) body=$($ownerDelete.Body)"
        }
    }
}

Write-Host "`nIntegration Results: $passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
