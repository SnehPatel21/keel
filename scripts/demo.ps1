# Runs the whole thing so you can watch it.
#
#   .\scripts\demo.ps1              -> Windows desktop. The full flow.
#   .\scripts\demo.ps1 -Target chrome
#        In a browser. Capture, the outbox and the ledger all work; syncing
#        says plainly that it needs the desktop build, because keel_core has
#        no runtime dependencies and dart:io does not exist on the web. The
#        alternative was a second transport implementation that could drift
#        from the one scripts/api-e2e.ps1 actually proves.
#   .\scripts\demo.ps1 -KeepData    -> reuse the existing database
#
# What it does:
#   1. Makes sure the database is migrated, and seeds a small plant:
#      a boiler, a steam-pressure parameter with limits, a published
#      template, an operator, and a registered device with a token.
#   2. Starts the API.
#   3. Launches the operator app pointed at it.
#
# Then, in the app:
#   - Type a reading and Save. It says SAVED ON THIS DEVICE, not sent.
#   - Go to Sync. Press Sync now. Watch it go.
#   - Turn your network off (or stop the API window), save three more,
#     press Sync now: it says nothing was lost, and the count stays.
#   - Turn it back on, sync: they all arrive, and none arrives twice.
#
# Readings above 9.5 breach the alert limit and above 10.5 the action
# limit, so the process-safety side has something to show too.

[CmdletBinding()]
param(
    [ValidateSet('chrome', 'edge', 'windows')]
    [string]$Target = 'windows',
    [switch]$KeepData,
    [int]$Port = 5199
)

. (Join-Path $PSScriptRoot 'dev-env.ps1')
$ErrorActionPreference = 'Continue'

$repoRoot = Split-Path $PSScriptRoot -Parent
$TENANT   = '00000000-0000-7000-8000-00000000000a'
$ADMIN    = '00000000-0000-7000-8000-0000000000f1'
$APPROVER = '00000000-0000-7000-8000-0000000000f2'
$baseUrl  = "http://127.0.0.1:$Port"
$flutter  = 'D:\Downloads\flutter_windows_3.24.3-stable\flutter\bin\flutter.bat'

# Stable ids, so re-running the demo reuses the same plant rather than
# accumulating a new one each time.
$deviceId   = '00000000-0000-7000-8000-de1200000001'
$userId     = '00000000-0000-7000-8000-de1200000002'
$assetId    = '00000000-0000-7000-8000-de1200000003'
$paramDefId = '00000000-0000-7000-8000-de1200000004'
$templateId = '00000000-0000-7000-8000-de1200000005'
$tvId       = '00000000-0000-7000-8000-de1200000006'
$sectionId  = '00000000-0000-7000-8000-de1200000007'
$tpId       = '00000000-0000-7000-8000-de1200000008'

function Say($m) { Write-Host $m -ForegroundColor Cyan }

Push-Location $repoRoot
$apiJob = $null
try {
    Say "`n[1/4] Database"
    if (-not $KeepData) {
        & (Join-Path $PSScriptRoot 'db-migrate.ps1') | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'migration failed' }
    }
    Write-Host '      migrated'

    Say "`n[2/4] Seeding a plant"
    # A fresh token every run; only its SHA-256 ever reaches the database.
    $tokenBytes = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($tokenBytes)
    $token = [Convert]::ToBase64String($tokenBytes).Replace('+','-').Replace('/','_').TrimEnd('=')
    $sha = [Security.Cryptography.SHA256]::Create().ComputeHash(
               [Text.Encoding]::UTF8.GetBytes($token))
    $shaHex = ($sha | ForEach-Object { $_.ToString('x2') }) -join ''

    & psql -h $env:PGHOST -p $env:PGPORT -U $env:PGUSER -d $env:PGDATABASE `
           -X -q -v ON_ERROR_STOP=1 -c @"
insert into keel.tenant (id, code, name, default_tz_id, created_by)
values ('$TENANT','FIXTURE_A','Demo Plant','Asia/Kolkata',
        '00000000-0000-7000-8000-0000000000ff')
on conflict (id) do nothing;
"@ | Out-Null

    $env:PGUSER = 'keel_app'
    $seed = @"
begin;
set local app.tenant_id = '$TENANT';
set local app.actor_id  = '$ADMIN';
set local app.actor_printed_name = 'Demo Setup';

insert into keel.app_user (id, tenant_id, username, printed_name, created_by,
                           identity_verified_at, identity_verified_by,
                           esig_policy_version, esig_policy_accepted_at)
values ('$userId', '$TENANT', 'demo.operator', 'Demo Operator', '$ADMIN',
        now(), '$ADMIN', 'v1', now())
on conflict (id) do nothing;

insert into keel.asset (id, tenant_id, level_role, asset_type, code, name,
                        tz_id, created_by)
values ('$assetId', '$TENANT', 'WORK_UNIT', 'BOILER', 'BLR-01', 'Boiler 1',
        'Asia/Kolkata', '$ADMIN')
on conflict (id) do nothing;

insert into keel.parameter_def (id, tenant_id, code, name, data_type,
                                lsl, usl, alert_hi, action_hi, synonyms, created_by)
values ('$paramDefId', '$TENANT', 'steam_pressure', 'Main steam pressure',
        'NUMERIC', 0, 12, 9.5, 10.5,
        array['MS pressure','header pressure'], '$ADMIN')
on conflict (id) do nothing;

insert into keel.template (id, tenant_id, code, name, category, created_by)
values ('$templateId', '$TENANT', 'boiler-hourly-round',
        'Boiler House - Hourly Round', 'Operations', '$ADMIN')
on conflict (id) do nothing;

insert into keel.template_version (id, tenant_id, template_id, version,
                                   created_by, source_hash)
values ('$tvId', '$TENANT', '$templateId', 1, '$ADMIN', sha256('demo'::bytea))
on conflict (id) do nothing;

insert into keel.section (id, tenant_id, template_version_id, ordinal, code, title)
values ('$sectionId', '$TENANT', '$tvId', 1, 'main', 'General')
on conflict (id) do nothing;

insert into keel.template_parameter (id, tenant_id, section_id, parameter_def_id,
                                     ordinal)
values ('$tpId', '$TENANT', '$sectionId', '$paramDefId', 1)
on conflict (id) do nothing;

do \$\$
begin
    if (select status from keel.template_version where id = '$tvId') = 'DRAFT' then
        update keel.template_version set status='IN_REVIEW' where id='$tvId';
        -- A DIFFERENT approver: the two-person rule is a constraint, and a
        -- demo that sidestepped it would be demonstrating something else.
        update keel.template_version
           set status='APPROVED', approved_by='$APPROVER', approved_at=now()
         where id='$tvId';
        perform keel.publish_template_version('$tvId'::uuid, '$APPROVER'::uuid,
                                              '2026-01-01T00:00:00Z');
    end if;
end \$\$;

insert into keel.device (id, tenant_id, label, platform, assigned_asset_id,
                         registered_by)
values ('$deviceId', '$TENANT', 'Demo Tablet', 'web', '$assetId', '$ADMIN')
on conflict (id) do update set status = 'ACTIVE', suspend_reason = null;

select keel.issue_device_token('$deviceId'::uuid, decode('$shaHex','hex'),
       '$userId'::uuid, '$ADMIN'::uuid);
commit;
"@
    $out = $seed | & psql -h $env:PGHOST -p $env:PGPORT -U keel_app -d $env:PGDATABASE `
              -X -q -t -A -v ON_ERROR_STOP=1
    $env:PGUSER = 'postgres'
    if ($LASTEXITCODE -ne 0) { throw "seeding failed: $out" }
    Write-Host '      Boiler 1, main steam pressure (alert 9.5, action 10.5), 1 device'

    Say "`n[3/4] Starting the API on $baseUrl"
    $apiJob = Start-Job -ScriptBlock {
        param($root, $port, $dotnetRoot)
        $env:PATH = "$dotnetRoot;$env:PATH"
        $env:DOTNET_ROOT = $dotnetRoot
        $env:KEEL_DB = 'Host=localhost;Port=5433;Database=keel_dev;Username=keel_app;Password=keel_dev_only_pw'
        $env:ASPNETCORE_URLS = "http://127.0.0.1:$port"
        # The Flutter web build is served from a random localhost port, so the
        # dev origin is not known ahead of time. Localhost only, dev only.
        $env:KEEL_DEV_CORS = 'localhost'
        Set-Location $root
        dotnet run --project src/Keel.Api --no-launch-profile 2>&1
    } -ArgumentList $repoRoot, $Port, (Join-Path $env:LOCALAPPDATA 'Microsoft\dotnet')

    $ready = $false
    foreach ($i in 1..60) {
        Start-Sleep -Milliseconds 700
        try {
            if ((Invoke-RestMethod "$baseUrl/health" -TimeoutSec 3).status -eq 'ok') {
                $ready = $true; break
            }
        } catch { }
    }
    if (-not $ready) {
        Receive-Job $apiJob | Select-Object -Last 25 | ForEach-Object { Write-Host "  $_" }
        throw 'the API did not become healthy'
    }
    Write-Host '      healthy'

    Say "`n[4/4] Launching the operator app on $Target"
    Write-Host ''
    Write-Host '  Try this:' -ForegroundColor Yellow
    Write-Host '    1. Type 9.2 and Save. It says SAVED ON THIS DEVICE, not sent.'
    Write-Host '    2. Tap Sync, then Sync now. Watch it go.'
    Write-Host '    3. Close the API window (or pull your network), save 3 more,'
    Write-Host '       and Sync now: it tells you nothing was lost.'
    Write-Host '    4. Bring it back and sync: all 3 arrive, none arrives twice.'
    Write-Host '    5. Try 10.8 - above the action limit - then look at the'
    Write-Host '       server side with:  keel replay / the AI tools.'
    Write-Host ''
    Write-Host "  Device token (this run only): $token" -ForegroundColor DarkGray
    Write-Host ''

    Push-Location (Join-Path $repoRoot 'dart\keel_app')
    & $flutter run -d $Target `
        --dart-define=KEEL_SERVER=$baseUrl `
        --dart-define=KEEL_TOKEN=$token `
        --dart-define=KEEL_DEVICE_ID=$deviceId `
        --dart-define=KEEL_TEMPLATE_VERSION_ID=$tvId `
        --dart-define=KEEL_ASSET_ID=$assetId `
        --dart-define=KEEL_TEMPLATE_PARAMETER_ID=$tpId `
        --dart-define=KEEL_ACTOR_ID=$userId `
        --dart-define=KEEL_PARAMETER_NAME='Main steam pressure' `
        --dart-define=KEEL_UNIT=bar
    Pop-Location
}
finally {
    Pop-Location -ErrorAction SilentlyContinue
    if ($apiJob) {
        Say "`nStopping the API"
        Stop-Job $apiJob -ErrorAction SilentlyContinue
        Remove-Job $apiJob -Force -ErrorAction SilentlyContinue
    }
    $env:PGUSER = 'postgres'
}
