# End-to-end acceptance for the sync API.
#
# THE GATE: a real Dart client, over real HTTP, against the real API, against
# the real database — capturing offline and syncing with zero loss and zero
# duplicates.
#
# Everything before this was proven against fakes, correctly: a fake can drop
# a connection at a moment a real network cannot, which is how row 3 of the
# §C.8 matrix gets covered at all. But a fake cannot prove the wire format is
# right. Only this can.

[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'dev-env.ps1')
$ErrorActionPreference = 'Continue'

$repoRoot = Split-Path $PSScriptRoot -Parent
$TENANT   = '00000000-0000-7000-8000-00000000000a'
$ADMIN    = '00000000-0000-7000-8000-0000000000f1'
$APPROVER = '00000000-0000-7000-8000-0000000000f2'
$runTag   = -join ((1..6) | ForEach-Object { '{0:x}' -f (Get-Random -Maximum 16) })
# The final UUID group is exactly 12 hex characters: 2 + 6 (the run tag) + 4.
$deviceId   = "00000000-0000-7000-8000-d0${runTag}0000"
$userId     = "00000000-0000-7000-8000-e2${runTag}0000"
$assetId    = "00000000-0000-7000-8000-a1${runTag}0000"
$paramDefId = "00000000-0000-7000-8000-b1${runTag}0000"
$templateId = "00000000-0000-7000-8000-c1${runTag}0000"
$tvId       = "00000000-0000-7000-8000-d1${runTag}0000"
$sectionId  = "00000000-0000-7000-8000-e1${runTag}0000"
$tpId       = "00000000-0000-7000-8000-f1${runTag}0000"
$work     = Join-Path $env:TEMP "keel-api-e2e-$runTag"
$port     = 5199
$baseUrl  = "http://127.0.0.1:$port"
$dartExe  = 'D:\Downloads\flutter_windows_3.24.3-stable\flutter\bin\dart.bat'
$failures = 0
$apiJob   = $null

function Step($n) { Write-Host "`n===== $n =====" -ForegroundColor Cyan }
function Fail($m) { Write-Host "FAIL: $m" -ForegroundColor Red; $script:failures++ }
function Pass($m) { Write-Host "PASS: $m" -ForegroundColor Green }

Push-Location $repoRoot
try {
    New-Item -ItemType Directory -Force -Path $work | Out-Null

    Step '1. register a device and issue it a token'
    # The token is generated here and only its SHA-256 reaches the database.
    $tokenBytes = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($tokenBytes)
    $token = [Convert]::ToBase64String($tokenBytes).Replace('+','-').Replace('/','_').TrimEnd('=')
    $sha = [Security.Cryptography.SHA256]::Create().ComputeHash(
               [Text.Encoding]::UTF8.GetBytes($token))
    $shaHex = ($sha | ForEach-Object { $_.ToString('x2') }) -join ''

    # Self-sufficient: this script must pass on a freshly recreated database,
    # not only after db-test.ps1 has happened to seed a tenant. A test that
    # depends on another test having run first is a test that fails
    # mysteriously the day somebody runs it alone.
    & psql -h $env:PGHOST -p $env:PGPORT -U $env:PGUSER -d $env:PGDATABASE `
           -X -q -v ON_ERROR_STOP=1 -c @"
insert into keel.tenant (id, code, name, default_tz_id, created_by)
values ('$TENANT','FIXTURE_A','Fixture Tenant A','Asia/Kolkata',
        '00000000-0000-7000-8000-0000000000ff')
on conflict (id) do nothing;
"@
    if ($LASTEXITCODE -ne 0) { Fail 'could not seed the fixture tenant'; return }

    $env:PGUSER = 'keel_app'
    $seed = @"
begin;
set local app.tenant_id = '$TENANT';
set local app.actor_id  = '$ADMIN';
set local app.actor_printed_name = 'API E2E';

insert into keel.app_user (id, tenant_id, username, printed_name, created_by,
                           identity_verified_at, identity_verified_by,
                           esig_policy_version, esig_policy_accepted_at)
values ('$userId', '$TENANT', 'e2e.$runTag',
        'E2E Operator', '$ADMIN', now(), '$ADMIN', 'v1', now())
on conflict do nothing;

insert into keel.device (id, tenant_id, label, platform, registered_by)
values ('$deviceId', '$TENANT', 'E2E Device $runTag', 'android', '$ADMIN');

select keel.issue_device_token('$deviceId'::uuid, decode('$shaHex','hex'),
       '$userId'::uuid, '$ADMIN'::uuid);

-- A published template for the device to capture against. The client sends
-- the real ENTRY_SUBMIT payload shape, so all of this has to exist.
insert into keel.asset (id, tenant_id, level_role, code, name, tz_id, created_by)
values ('$assetId', '$TENANT', 'WORK_UNIT', 'API-BLR-$runTag', 'API Boiler',
        'Asia/Kolkata', '$ADMIN');
insert into keel.parameter_def (id, tenant_id, code, name, data_type, lsl, usl,
                                alert_hi, created_by)
values ('$paramDefId', '$TENANT', 'api_pressure_$runTag', 'Pressure', 'NUMERIC',
        0, 20, 10.5, '$ADMIN');
insert into keel.template (id, tenant_id, code, name, created_by)
values ('$templateId', '$TENANT', 'api-tpl-$runTag', 'API Template', '$ADMIN');
insert into keel.template_version (id, tenant_id, template_id, version, created_by,
                                   source_hash)
values ('$tvId', '$TENANT', '$templateId', 1, '$ADMIN', sha256('api'::bytea));
insert into keel.section (id, tenant_id, template_version_id, ordinal, code, title)
values ('$sectionId', '$TENANT', '$tvId', 1, 'main', 'Main');
insert into keel.template_parameter (id, tenant_id, section_id, parameter_def_id, ordinal)
values ('$tpId', '$TENANT', '$sectionId', '$paramDefId', 1);
update keel.template_version set status='IN_REVIEW' where id='$tvId';
-- A DIFFERENT approver: the two-person rule is enforced by constraint, and
-- a fixture that sidesteps it would be testing a system nobody ships.
update keel.template_version set status='APPROVED', approved_by='$APPROVER', approved_at=now()
 where id='$tvId';
select keel.publish_template_version('$tvId'::uuid, '$APPROVER'::uuid,
                                     '2026-01-01T00:00:00Z');
commit;
"@
    $out = $seed | & psql -h $env:PGHOST -p $env:PGPORT -U keel_app -d $env:PGDATABASE `
              -X -q -t -A -v ON_ERROR_STOP=1
    if ($LASTEXITCODE -ne 0) { Fail "device registration failed: $out"; return }
    Pass 'device registered, token issued (only its hash is stored)'

    Step '2. start the API'
    $env:PGUSER = 'postgres'
    $apiJob = Start-Job -ScriptBlock {
        param($root, $port, $dotnetRoot)
        $env:PATH = "$dotnetRoot;$env:PATH"
        $env:DOTNET_ROOT = $dotnetRoot
        $env:KEEL_DB = 'Host=localhost;Port=5433;Database=keel_dev;Username=keel_app;Password=keel_dev_only_pw'
        $env:ASPNETCORE_URLS = "http://127.0.0.1:$port"
        Set-Location $root
        dotnet run --project src/Keel.Api --no-launch-profile 2>&1
    } -ArgumentList $repoRoot, $port, (Join-Path $env:LOCALAPPDATA 'Microsoft\dotnet')

    $ready = $false
    foreach ($i in 1..60) {
        Start-Sleep -Milliseconds 700
        try {
            $h = Invoke-RestMethod -Uri "$baseUrl/health" -TimeoutSec 3
            if ($h.status -eq 'ok') { $ready = $true; break }
        } catch { }
    }
    if (-not $ready) {
        Fail 'the API did not become healthy'
        Receive-Job $apiJob | Select-Object -Last 20 | ForEach-Object { Write-Host "  $_" }
        return
    }
    Pass 'API healthy and connected to the database'

    Step '3. an unauthenticated request is refused'
    try {
        Invoke-RestMethod -Uri "$baseUrl/sync/operations" -Method Post `
            -Body '{"operations":[]}' -ContentType 'application/json' -TimeoutSec 5 | Out-Null
        Fail 'an unauthenticated sync was accepted'
    } catch {
        if ($_.Exception.Response.StatusCode.value__ -eq 401) {
            Pass 'refused with 401'
        } else {
            Fail "expected 401, got $($_.Exception.Response.StatusCode.value__)"
        }
    }

    Step '4. THE GATE: capture 120 operations offline, then sync over real HTTP'
    $env:KEEL_OUTBOX = Join-Path $work 'outbox.jsonl'
    $env:KEEL_TEMPLATE_VERSION_ID   = $tvId
    $env:KEEL_ASSET_ID              = $assetId
    $env:KEEL_TEMPLATE_PARAMETER_ID = $tpId
    $env:KEEL_ACTOR_ID              = $userId
    Push-Location (Join-Path $repoRoot 'dart\keel_core')

    $cap = & $dartExe tool/sync_client.dart $baseUrl $token $deviceId capture 120 | Out-String
    Write-Host "  $($cap.Trim())"
    if ($LASTEXITCODE -ne 0) { Pop-Location; Fail 'capture failed'; return }

    $syncOut = & $dartExe tool/sync_client.dart $baseUrl $token $deviceId sync | Out-String
    Write-Host "  $($syncOut.Trim())"
    $r = $syncOut | ConvertFrom-Json
    Pop-Location

    if ($r.accepted -eq 120 -and $r.failed -eq 0 -and $r.pending -eq 0) {
        Pass '120 accepted, 0 failed, 0 still pending — zero loss over the wire'
    } else {
        Fail "expected 120 accepted / 0 pending, got $($r.accepted) / $($r.pending)"
    }

    Step '5. the server holds exactly 120 receipts for this device'
    $env:PGUSER = 'keel_app'
    $count = @"
begin;
set local app.tenant_id = '$TENANT';
select count(*) from keel.operation_receipt where device_id = '$deviceId';
rollback;
"@ | & psql -h $env:PGHOST -p $env:PGPORT -U keel_app -d $env:PGDATABASE -X -q -t -A
    $count = ($count | Where-Object { $_ -match '^\d+$' } | Select-Object -First 1)
    if ($count -eq '120') { Pass "$count receipts, one per operation" }
    else { Fail "expected 120 receipts, found $count" }

    Step '6. replaying the whole outbox produces zero duplicates'
    Push-Location (Join-Path $repoRoot 'dart\keel_core')
    $replayOut = & $dartExe tool/sync_client.dart $baseUrl $token $deviceId replay | Out-String
    Write-Host "  $($replayOut.Trim())"
    $rr = $replayOut | ConvertFrom-Json
    Pop-Location

    $after = @"
begin;
set local app.tenant_id = '$TENANT';
select count(*) from keel.operation_receipt where device_id = '$deviceId';
rollback;
"@ | & psql -h $env:PGHOST -p $env:PGPORT -U keel_app -d $env:PGDATABASE -X -q -t -A
    $after = ($after | Where-Object { $_ -match '^\d+$' } | Select-Object -First 1)

    if ($rr.duplicate -eq 120 -and $after -eq '120') {
        Pass 'all 120 came back DUPLICATE and the server still holds 120'
    } else {
        Fail ("expected 120 duplicates and 120 receipts, got $($rr.duplicate) and $after. " +
              "If duplicates is 0 while receipts is 120, de-duplication is working but " +
              "the server is not REPORTING it - see migration 0027.")
    }

    Step '7. a revoked token stops the device, and says why'
    @"
begin;
set local app.tenant_id = '$TENANT';
set local app.actor_id  = '$ADMIN';
set local app.actor_printed_name = 'API E2E';
select keel.revoke_device_tokens('$deviceId'::uuid, '$ADMIN'::uuid, 'E2E revocation');
commit;
"@ | & psql -h $env:PGHOST -p $env:PGPORT -U keel_app -d $env:PGDATABASE -X -q -t -A | Out-Null

    Push-Location (Join-Path $repoRoot 'dart\keel_core')
    & $dartExe tool/sync_client.dart $baseUrl $token $deviceId capture 3 | Out-Null
    # Assigned directly, NOT through a pipeline: piping to Out-String runs a
    # further command and $LASTEXITCODE then reports that one's result.
    $deniedLines = & $dartExe tool/sync_client.dart $baseUrl $token $deviceId sync
    $code = $LASTEXITCODE
    $denied = ($deniedLines | Out-String)
    $status = (& $dartExe tool/sync_client.dart $baseUrl $token $deviceId status | Out-String)
    Pop-Location
    Write-Host "  $($denied.Trim())"

    if ($code -eq 4 -and $denied -match 'AUTH') {
        Pass 'refused with a terminal auth error, not retried in a loop'
    } else {
        Fail "expected an auth refusal (exit 4), got exit $code"
    }

    Step '8. and nothing was lost when it was refused'
    $s = $status | ConvertFrom-Json
    if ($s.pending -eq 3) {
        Pass "the 3 unsent operations are still on the device"
    } else {
        Fail "expected 3 pending after refusal, got $($s.pending)"
    }
}
finally {
    Pop-Location
    if ($apiJob) { Stop-Job $apiJob -ErrorAction SilentlyContinue; Remove-Job $apiJob -Force -ErrorAction SilentlyContinue }
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item Env:\KEEL_OUTBOX -ErrorAction SilentlyContinue
    $env:PGUSER = 'postgres'
}

Write-Host ''
if ($failures -gt 0) { Write-Host "$failures API e2e check(s) FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'SYNC API END-TO-END PASSED' -ForegroundColor Green
exit 0
