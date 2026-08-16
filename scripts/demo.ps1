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

#   .\scripts\demo.ps1 -Target console
#        The web console instead of the operator app: sign in as an operator,
#        record a round, sign it, then sign in as a supervisor and verify it.
#        This is the one to show a client.
#
#   .\scripts\demo.ps1 -Target emulator-5554
#        On a running Android emulator or device. Any Flutter device id works.
#
[CmdletBinding()]
param(
    # 'console', 'windows', 'chrome', 'edge', or any Flutter device id
    # (`flutter devices` lists them, e.g. emulator-5554).
    [string]$Target = 'windows',
    [switch]$KeepData,
    # Rebuild the database from migrations before seeding.
    #
    # Needed whenever the seeded TEMPLATE changes, because a published
    # template version is immutable — the schema will not let this script
    # edit one, and it is right not to. Re-running without -Fresh finds the
    # old round and leaves it alone, which looks like the seed silently
    # failing. It did not; it obeyed a rule.
    [switch]$Fresh,
    [int]$Port = 5199,
    # Override the host the APP uses to reach the server. Needed for a
    # physical device on the same network â€” give it this machine's LAN address.
    [string]$ServerHost
)

. (Join-Path $PSScriptRoot 'dev-env.ps1')
$ErrorActionPreference = 'Continue'

$repoRoot = Split-Path $PSScriptRoot -Parent

# The demo gets its OWN tenant, not the acceptance fixture's.
#
# It used to share FIXTURE_A, and the collision was invisible only because
# demo.ps1 could not run at all (a PowerShell escaping bug in its seed). The
# moment it did run, it inserted BLR-01, steam_pressure and
# boiler-hourly-round into the tenant that db/tests/0001 and 0005 insert those
# same codes into, and both suites started failing on unique-constraint
# violations.
#
# Separating them is the fix, and it is also the honest arrangement: a demo
# plant is a different plant. It exercises multi-tenancy rather than pretending
# the fixture data and the demo data are the same site.
$TENANT   = '00000000-0000-7000-8000-00000000000d'
$ADMIN    = '00000000-0000-7000-8000-0000000000f1'
$APPROVER = '00000000-0000-7000-8000-0000000000f2'
$baseUrl  = "http://127.0.0.1:$Port"
$flutter  = 'D:\Downloads\flutter_windows_3.24.3-stable\flutter\bin\flutter.bat'

# Where the APP should look for the server, which is not always where the
# server is listening.
#
# On the Android emulator, 127.0.0.1 is the emulator itself â€” the loopback of
# a separate virtual machine â€” so an app pointed there talks to nothing and
# reports a connection refused that looks exactly like a server being down.
# 10.0.2.2 is the emulator's documented alias for the host's loopback:
# https://developer.android.com/studio/run/emulator-networking
#
# Desktop and web targets share the host's loopback, so they keep 127.0.0.1.
$isLocalTarget = $Target -in @('windows', 'chrome', 'edge', 'console')
if (-not $ServerHost) { $ServerHost = if ($isLocalTarget) { '127.0.0.1' } else { '10.0.2.2' } }
$appServerUrl = "http://${ServerHost}:$Port"

# Stable ids, so re-running the demo reuses the same plant rather than
# accumulating a new one each time.
$deviceId   = '00000000-0000-7000-8000-de1200000001'
$userId     = '00000000-0000-7000-8000-de1200000002'
$assetId    = '00000000-0000-7000-8000-de1200000003'
$paramDefId = '00000000-0000-7000-8000-de1200000004'
$templateId = '00000000-0000-7000-8000-de1200000005'
$tvId       = '00000000-0000-7000-8000-de1200000006'
$tpId       = '00000000-0000-7000-8000-de1200000008'
$supId      = '00000000-0000-7000-8000-de1200000009'
$roleId     = '00000000-0000-7000-8000-de120000000a'
$supRole    = '00000000-0000-7000-8000-de120000000b'

# A round with one numeric field is not a round, and a demo built on one
# teaches a client that the product only does one thing. Below is a plausible
# boiler-house hourly check: three sections, eleven parameters, five data
# types, three limit tiers, and two pick lists whose "wrong" option raises a
# deviation by itself.
$siteId     = '00000000-0000-7000-8000-de1200000101'
$areaId     = '00000000-0000-7000-8000-de1200000102'
$blr2Id     = '00000000-0000-7000-8000-de1200000103'
$utilArea   = '00000000-0000-7000-8000-de1200000104'
$ctId       = '00000000-0000-7000-8000-de1200000105'

$uomBar     = '00000000-0000-7000-8000-de1200000201'
$uomC       = '00000000-0000-7000-8000-de1200000202'
$uomPct     = '00000000-0000-7000-8000-de1200000203'
$uomTph     = '00000000-0000-7000-8000-de1200000204'

$dictCond   = '00000000-0000-7000-8000-de1200000301'
$dictPass   = '00000000-0000-7000-8000-de1200000302'

# parameters 4xx, sections 5xx, template parameters 6xx
$pSteamT    = '00000000-0000-7000-8000-de1200000401'
$pDrum      = '00000000-0000-7000-8000-de1200000402'
$pFeedT     = '00000000-0000-7000-8000-de1200000403'
$pFuel      = '00000000-0000-7000-8000-de1200000404'
$pO2        = '00000000-0000-7000-8000-de1200000405'
$pFlue      = '00000000-0000-7000-8000-de1200000406'
$pBlowdown  = '00000000-0000-7000-8000-de1200000407'
$pGlass     = '00000000-0000-7000-8000-de1200000408'
$pSafety    = '00000000-0000-7000-8000-de1200000409'
$pRemarks   = '00000000-0000-7000-8000-de120000040a'

$secSteam   = '00000000-0000-7000-8000-de1200000501'
$secComb    = '00000000-0000-7000-8000-de1200000502'
$secChecks  = '00000000-0000-7000-8000-de1200000503'

# Two people, because one person cannot both perform and verify. That is the
# whole point of the console demo, and it needs two accounts to show it.
$demoPassword = 'keel-demo-2026'

function Say($m) { Write-Host $m -ForegroundColor Cyan }

# The application owns password hashing; the database only ever stores the
# result. Generating it here with the same parameters Keel.Api uses means the
# demo signs in through the real verification path, not a bypass.
function New-PasswordHash($plain) {
    $iterations = 600000
    $salt = New-Object byte[] 16
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($salt)
    $kdf = New-Object Security.Cryptography.Rfc2898DeriveBytes(
        $plain, $salt, $iterations, [Security.Cryptography.HashAlgorithmName]::SHA256)
    return "pbkdf2-sha256`$$iterations`$$([Convert]::ToBase64String($salt))`$$([Convert]::ToBase64String($kdf.GetBytes(32)))"
}

Push-Location $repoRoot
$apiJob = $null
try {
    Say "`n[1/4] Database"
    if ($Fresh) {
        & (Join-Path $PSScriptRoot 'db-migrate.ps1') -Recreate | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'migration failed' }
        Write-Host '      rebuilt from migrations'
    }
    elseif (-not $KeepData) {
        & (Join-Path $PSScriptRoot 'db-migrate.ps1') | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'migration failed' }
        Write-Host '      migrated'
    }
    else { Write-Host '      left as it is' }

    Say "`n[2/4] Seeding a plant"
    # A fresh token every run; only its SHA-256 ever reaches the database.
    $tokenBytes = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($tokenBytes)
    $token = [Convert]::ToBase64String($tokenBytes).Replace('+','-').Replace('/','_').TrimEnd('=')
    $sha = [Security.Cryptography.SHA256]::Create().ComputeHash(
               [Text.Encoding]::UTF8.GetBytes($token))
    $shaHex = ($sha | ForEach-Object { $_.ToString('x2') }) -join ''

    # Two independent hashes of the same password: a shared salt would make
    # the two accounts distinguishable as "same password" from the stored
    # values alone, which is exactly what per-user salting exists to prevent.
    $opHash  = New-PasswordHash $demoPassword
    $supHash = New-PasswordHash $demoPassword

    & psql -h $env:PGHOST -p $env:PGPORT -U $env:PGUSER -d $env:PGDATABASE `
           -X -q -v ON_ERROR_STOP=1 -c @"
insert into keel.tenant (id, code, name, default_tz_id, created_by)
values ('$TENANT','DEMO','Kandla Demo Works','Asia/Kolkata',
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
values ('$userId', '$TENANT', 'demo.operator', 'Nadia Operator', '$ADMIN',
        now(), '$ADMIN', 'v1', now()),
       ('$supId', '$TENANT', 'demo.supervisor', 'Kavita Supervisor', '$ADMIN',
        now(), '$ADMIN', 'v1', now())
on conflict (id) do nothing;

-- Console sign-in. Set every run, so re-running the demo always leaves the
-- printed password working even if somebody changed it mid-session.
select keel.set_user_password('$userId'::uuid, '$opHash', false);
select keel.set_user_password('$supId'::uuid, '$supHash', false);

-- Two roles, not one. An operator records what they see and signs for it; a
-- supervisor verifies, corrects, and reads the configuration. Giving both
-- accounts the same rights would hide the thing worth showing, which is that
-- Correct this record is not on the operator's screen and its URL refuses
-- them if they type it.
insert into keel.role (id, tenant_id, code, name)
values ('$roleId',  '$TENANT', 'DEMO_OPERATOR',   'Demo operator'),
       ('$supRole', '$TENANT', 'DEMO_SUPERVISOR', 'Demo supervisor')
on conflict (id) do nothing;

insert into keel.role_permission (role_id, permission_code)
select '$roleId', code from keel.permission
 where code in ('console.access','console.capture','report.run',
                'signature.perform','signature.verify',
                'handover.give','handover.accept',
                'override.request','deviation.raise','template.author')
on conflict do nothing;

insert into keel.role_permission (role_id, permission_code)
select '$supRole', code from keel.permission
 where code in ('console.access','console.capture','console.config',
                'console.users','console.roles','console.devices',
                'report.run','entry.review','entry.correct','entry.approve',
                'signature.perform','signature.verify',
                'signature.review','signature.approve',
                'export.inspection','limit.replay','audit.read',
                'handover.give','handover.accept','handover.countersign',
                'override.request','override.authorise','override.extend','override.remove',
                'prooftest.perform','prooftest.verify','mi.inspect','mi.deficiency',
                'mi.authorise_temp','deviation.raise','deviation.investigate','deviation.close',
                'template.author','template.review','template.approve','config.promote')
on conflict do nothing;

insert into keel.user_role (tenant_id, user_id, role_id, granted_by)
values ('$TENANT', '$userId', '$roleId',  '$ADMIN'),
       ('$TENANT', '$supId',  '$supRole', '$ADMIN')
on conflict do nothing;

-- A tree, not a flat list: site, areas, and the units under them. The path is
-- built by the trigger from the parent chain, so the console can show
-- knd.area_boiler.blr_01 without anyone typing it.
insert into keel.asset (id, tenant_id, parent_id, level_role, asset_type,
                        code, name, tz_id, criticality, created_by)
values
 ('$siteId',   '$TENANT', null,       'SITE',      null,           'KND',         'Kandla Works',    'Asia/Kolkata', null, '$ADMIN'),
 ('$areaId',   '$TENANT', '$siteId',  'AREA',      null,           'AREA-BOILER', 'Boiler House',    null, null, '$ADMIN'),
 ('$assetId',  '$TENANT', '$areaId',  'WORK_UNIT', 'BOILER',       'BLR-01',      'Boiler 1',        null, 'A',  '$ADMIN'),
 ('$blr2Id',   '$TENANT', '$areaId',  'WORK_UNIT', 'BOILER',       'BLR-02',      'Boiler 2',        null, 'A',  '$ADMIN'),
 ('$utilArea', '$TENANT', '$siteId',  'AREA',      null,           'AREA-UTIL',   'Utilities',       null, null, '$ADMIN'),
 ('$ctId',     '$TENANT', '$utilArea','WORK_UNIT', 'COOLING_TOWER','CT-01',       'Cooling Tower 1', null, 'B',  '$ADMIN')
on conflict (id) do nothing;

-- si_factor / si_offset are what make bar to psi and degC to degF possible
-- for a report, and what let a config check catch a parameter whose limits
-- are in one unit and whose readings arrive in another.
insert into keel.uom (id, tenant_id, code, name, dimension, si_factor, si_offset)
values ('$uomBar', '$TENANT', 'bar',  'bar',             'PRESSURE',    100000, 0),
       ('$uomC',   '$TENANT', 'degC', 'degrees Celsius', 'TEMPERATURE', 1,      273.15),
       ('$uomPct', '$TENANT', '%',    'per cent',        'RATIO',       0.01,   0),
       ('$uomTph', '$TENANT', 't/h',  'tonnes per hour', 'FLOW',        0.2777778, 0)
on conflict (id) do nothing;

-- Pick lists. Options are never deleted, only deactivated, and every captured
-- value denormalises the label it was shown â€” so a record from 2027 still
-- reads correctly after somebody renames an option in 2031.
insert into keel.dictionary (id, tenant_id, code, name, created_by)
values ('$dictCond', '$TENANT', 'glass_condition', 'Sight glass condition', '$ADMIN'),
       ('$dictPass', '$TENANT', 'pass_fail',       'Pass / fail',           '$ADMIN')
on conflict (id) do nothing;

insert into keel.dictionary_option (tenant_id, dictionary_id, ordinal, key, label, is_deviation)
values ('$TENANT', '$dictCond', 1, 'CLEAR',   'Clear',           false),
       ('$TENANT', '$dictCond', 2, 'HAZY',    'Slightly fouled', false),
       ('$TENANT', '$dictCond', 3, 'FOULED',  'Fouled',          true),
       ('$TENANT', '$dictPass', 1, 'PASS',    'Pass',            false),
       ('$TENANT', '$dictPass', 2, 'FAIL',    'Fail',            true)
on conflict (dictionary_id, key) do nothing;

-- Three tiers on the numbers that have them. Alert says watch the trend,
-- action says document a response, spec says raise a deviation â€” and the
-- database decides which, on the way in.
insert into keel.parameter_def
  (id, tenant_id, code, name, data_type, uom_id, dictionary_id,
   lsl, usl, alert_lo, alert_hi, action_lo, action_hi,
   is_critical, synonyms, created_by)
values
 ('$paramDefId', '$TENANT', 'steam_pressure', 'Main steam pressure', 'NUMERIC', '$uomBar', null,
  0, 12, null, 9.5, null, 10.5, true, array['MS pressure','header pressure'], '$ADMIN'),
 ('$pSteamT', '$TENANT', 'steam_temp', 'Main steam temperature', 'NUMERIC', '$uomC', null,
  null, 560, null, 520, null, 540, true, array['MS temp'], '$ADMIN'),
 ('$pDrum', '$TENANT', 'drum_level', 'Drum level', 'NUMERIC', '$uomPct', null,
  25, 75, 35, 65, 30, 70, true, array['boiler drum level'], '$ADMIN'),
 ('$pFeedT', '$TENANT', 'feedwater_temp', 'Feedwater temperature', 'NUMERIC', '$uomC', null,
  null, null, 95, 145, null, 155, false, array['BFW temp'], '$ADMIN'),
 ('$pFuel', '$TENANT', 'fuel_flow', 'Fuel gas flow', 'NUMERIC', '$uomTph', null,
  null, null, null, null, null, null, false, array[]::text[], '$ADMIN'),
 ('$pO2', '$TENANT', 'o2_flue', 'Oxygen in flue gas', 'NUMERIC', '$uomPct', null,
  1, 9, 2, 6, 1.5, 7, false, array['excess O2'], '$ADMIN'),
 ('$pFlue', '$TENANT', 'flue_temp', 'Flue gas temperature', 'NUMERIC', '$uomC', null,
  null, 220, null, 180, null, 200, false, array[]::text[], '$ADMIN'),
 ('$pBlowdown', '$TENANT', 'blowdown_done', 'Blowdown carried out', 'BOOLEAN', null, null,
  null, null, null, null, null, null, false, array[]::text[], '$ADMIN'),
 ('$pGlass', '$TENANT', 'sight_glass', 'Gauge glass condition', 'SINGLE_SELECT', null, '$dictCond',
  null, null, null, null, null, null, false, array[]::text[], '$ADMIN'),
 ('$pSafety', '$TENANT', 'safety_valve_check', 'Safety valve visual check', 'SINGLE_SELECT', null, '$dictPass',
  null, null, null, null, null, null, true, array[]::text[], '$ADMIN'),
 ('$pRemarks', '$TENANT', 'remarks', 'Remarks', 'LONGTEXT', null, null,
  null, null, null, null, null, null, false, array[]::text[], '$ADMIN')
on conflict (id) do nothing;

insert into keel.template (id, tenant_id, code, name, category, frequency, created_by)
values ('$templateId', '$TENANT', 'boiler-hourly-round',
        'Boiler House - Hourly Round', 'Operations', 'HOURLY', '$ADMIN')
on conflict (id) do nothing;

insert into keel.template_version (id, tenant_id, template_id, version,
                                   created_by, source_hash)
values ('$tvId', '$TENANT', '$templateId', 1, '$ADMIN', sha256('demo'::bytea))
on conflict (id) do nothing;

-- Everything below builds the template's CONTENT, and content is frozen once
-- a version is published. ON CONFLICT DO NOTHING is not enough on its own:
-- the guard trigger fires on the insert attempt, before the conflict is even
-- detected, so a second run of this seed used to die with "is published and
-- its content is immutable" â€” the schema correctly refusing to let a script
-- edit a version that is in force.
--
-- So the whole block is skipped once the version is EFFECTIVE. That is the
-- right shape anyway: re-running the demo should find the plant it left, not
-- try to rebuild it.
--
-- The dollar-quote is backtick-escaped: `$`$ produces $$ for psql. A
-- backslash does nothing here â€” PowerShell's escape character is the
-- backtick â€” so \$\$ reaches psql as \$ and it reports "invalid command \$".
do `$`$
begin
    if (select status from keel.template_version where id = '$tvId') <> 'DRAFT' then
        return;   -- already built and published by an earlier run
    end if;

    insert into keel.section (id, tenant_id, template_version_id, ordinal, code, title)
    values ('$secSteam',  '$TENANT', '$tvId', 1, 'steam',  'Steam and water'),
           ('$secComb',   '$TENANT', '$tvId', 2, 'comb',   'Combustion'),
           ('$secChecks', '$TENANT', '$tvId', 3, 'checks', 'Checks and observations')
    on conflict (id) do nothing;

    -- help_text is the sentence a new operator needs at 03:00. It costs
    -- nothing to carry and it is the difference between a form somebody
    -- completes correctly and one they guess at.
    insert into keel.template_parameter
      (id, tenant_id, section_id, parameter_def_id, ordinal, required, help_text)
    values
     ('$tpId',                                  '$TENANT', '$secSteam',  '$paramDefId', 1, true,
      'Read at the main header gauge, not the drum gauge.'),
     ('00000000-0000-7000-8000-de1200000602', '$TENANT', '$secSteam',  '$pSteamT',    2, true, null),
     ('00000000-0000-7000-8000-de1200000603', '$TENANT', '$secSteam',  '$pDrum',      3, true,
      'Take the reading from the gauge glass, not the transmitter, if they disagree.'),
     ('00000000-0000-7000-8000-de1200000604', '$TENANT', '$secSteam',  '$pFeedT',     4, true, null),
     ('00000000-0000-7000-8000-de1200000605', '$TENANT', '$secComb',   '$pFuel',      1, true, null),
     ('00000000-0000-7000-8000-de1200000606', '$TENANT', '$secComb',   '$pO2',        2, true,
      'Below 2% risks incomplete combustion; above 6% wastes fuel.'),
     ('00000000-0000-7000-8000-de1200000607', '$TENANT', '$secComb',   '$pFlue',      3, true, null),
     ('00000000-0000-7000-8000-de1200000608', '$TENANT', '$secChecks', '$pBlowdown',  1, true, null),
     ('00000000-0000-7000-8000-de1200000609', '$TENANT', '$secChecks', '$pGlass',     2, true, null),
     ('00000000-0000-7000-8000-de120000060a', '$TENANT', '$secChecks', '$pSafety',    3, true,
      'Visual only. A lift test is a proof test and is recorded separately.'),
     ('00000000-0000-7000-8000-de120000060b', '$TENANT', '$secChecks', '$pRemarks',   4, false, null)
    on conflict (id) do nothing;

    update keel.template_version set status='IN_REVIEW' where id='$tvId';
    -- A DIFFERENT approver: the two-person rule is a constraint, and a demo
    -- that sidestepped it would be demonstrating something else.
    update keel.template_version
       set status='APPROVED', approved_by='$APPROVER', approved_at=now()
     where id='$tvId';
    perform keel.publish_template_version('$tvId'::uuid, '$APPROVER'::uuid,
                                          '2026-01-01T00:00:00Z');
    insert into keel.template_assignment
      (tenant_id, template_id, asset_id, user_id, assigned_by)
    values ('$TENANT', '$templateId', '$assetId', '$userId', '$userId')
    on conflict (tenant_id, template_id, asset_id, user_id) where revoked_at is null do nothing;
end `$`$;

insert into keel.device (id, tenant_id, label, platform, assigned_asset_id,
                         registered_by)
values ('$deviceId', '$TENANT', 'Demo Tablet', 'web', '$assetId', '$ADMIN')
on conflict (id) do update set status = 'ACTIVE', suspend_reason = null;

select keel.issue_device_token('$deviceId'::uuid, decode('$shaHex','hex'),
       '$userId'::uuid, '$ADMIN'::uuid);
commit;
"@
    # 2>&1, because psql writes the reason a statement failed to stderr and
    # without it this throws "seeding failed:" with nothing after the colon.
    $out = $seed | & psql -h $env:PGHOST -p $env:PGPORT -U keel_app -d $env:PGDATABASE `
              -X -q -t -A -v ON_ERROR_STOP=1 2>&1
    $env:PGUSER = 'postgres'
    if ($LASTEXITCODE -ne 0) { throw "seeding failed:`n$($out -join "`n")" }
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

    if ($Target -eq 'console') {
        Say "`n[4/4] The web console"
        Write-Host ''
        Write-Host '  Open:' -ForegroundColor Yellow
        Write-Host "    $baseUrl/"
        Write-Host ''
        Write-Host '  Sign in as:' -ForegroundColor Yellow
        Write-Host "    demo.operator    / $demoPassword   (Nadia Operator)"
        Write-Host '      capture, sign Performed By, run reports'
        Write-Host "    demo.supervisor  / $demoPassword   (Kavita Supervisor)"
        Write-Host '      all of the above, plus review, verify, CORRECT, and configuration'
        Write-Host ''
        Write-Host '  Walk it like this:' -ForegroundColor Yellow
        Write-Host '    1. Sign in as demo.operator. Capture -> Boiler 1 ->'
        Write-Host '       Boiler House - Hourly Round.'
        Write-Host '    2. Enter 10.8 bar and save. The form warns as you type;'
        Write-Host '       the database is what actually classifies it ACTION.'
        Write-Host '    3. On the entry, sign Performed By. It asks for the'
        Write-Host '       password again - both components, 21 CFR 11.200(a)(1).'
        Write-Host '    4. Now try to sign Verified By as the SAME person. It is'
        Write-Host '       refused, and the refusal is written to the audit trail.'
        Write-Host '    5. Notice there is no Correct button, and no Review or'
        Write-Host '       Configuration in the nav. Type /correct/<the entry id>'
        Write-Host '       anyway: it says which permission is missing.'
        Write-Host '    6. Sign out, sign in as demo.supervisor, open Review, and'
        Write-Host '       sign Verified By. Two signatures, two people.'
        Write-Host '    7. Correct this record -> change 10.8 to 10.2, give a reason.'
        Write-Host '       The old record is kept, marked AMENDED, and the two link'
        Write-Host '       to each other. Nothing was overwritten.'
        Write-Host '    8. Printable record -> print to PDF. Name, time and'
        Write-Host '       MEANING on every signature, with the trail attached.'
        Write-Host '    9. Reports -> Breaches. Excel, CSV, or print to PDF.'
        Write-Host ''
        Write-Host '  Ctrl+C here when you are done.' -ForegroundColor DarkGray
        Write-Host ''
        # Printed here too: the same seeded plant serves the operator app, and
        # having the token means a device can be pointed at this run without
        # reseeding and issuing a second one.
        Write-Host "  Device token (this run only): $token" -ForegroundColor DarkGray
        Write-Host ''
        Start-Process $baseUrl
        Wait-Job $apiJob | Out-Null
        return
    }

    Say "`n[4/4] Launching the operator app on $Target"
    Write-Host "      the app will reach the server at $appServerUrl"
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
        --dart-define=KEEL_SERVER=$appServerUrl `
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
