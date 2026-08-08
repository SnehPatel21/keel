# End-to-end acceptance for `keel apply` and `keel promote`.
#
# The claim being tested is the one you would make to a QA auditor:
# apply NEVER modifies a published template version, and publishing requires
# a distinct approver. Both must be properties of the code path, not promises
# in a procedure.
#
# Uses FIXTURE_B, which the SQL suite never touches. Tenant A carries a
# deliberately bogus checkpoint signature from audit test A7, so verifying it
# with a real key would report a mismatch and make this script misleading.
#
# The template code is tagged per run. Without that this script only passes
# against a freshly recreated database, because versions accumulate - and a
# test that only passes on a clean database hides exactly the ordering and
# accumulation bugs it should be catching.

[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'dev-env.ps1')
$ErrorActionPreference = 'Continue'

$repoRoot = Split-Path $PSScriptRoot -Parent
$TENANT   = '00000000-0000-7000-8000-00000000000b'
$AUTHOR   = '00000000-0000-7000-8000-0000000000c1'
$APPROVER = '00000000-0000-7000-8000-0000000000c2'
$runTag   = Get-Date -Format 'yyyyMMddHHmmss'
$TPL      = "boiler-round-$runTag"
$work     = Join-Path $env:TEMP "keel-config-e2e-$runTag"
$failures = 0

function Step($n) { Write-Host "`n===== $n =====" -ForegroundColor Cyan }
function Fail($m) { Write-Host "FAIL: $m" -ForegroundColor Red; $script:failures++ }
function Pass($m) { Write-Host "PASS: $m" -ForegroundColor Green }

function Q($sql) {
    $env:PGUSER = 'keel_app'
    $full = "begin; set local app.tenant_id = '$TENANT'; $sql; rollback;"
    ($full | & psql -h $env:PGHOST -p $env:PGPORT -U keel_app -d $env:PGDATABASE `
        -X -q -t -A -v ON_ERROR_STOP=1) -join ''
}

# All template queries go through this so the run tag is applied in one place.
function TplQ($selectExpr) {
    Q "$selectExpr from keel.template_version v join keel.template t on t.id=v.template_id where t.code='$TPL'"
}

Push-Location $repoRoot
try {
    $env:PGUSER = 'keel_app'
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
    Copy-Item (Join-Path $repoRoot 'config') $work -Recurse

    # Retag the template so repeated runs do not accumulate versions on one
    # template. Parameters and units are upserted and are naturally idempotent.
    $tplFile = Join-Path $work 'templates\boiler-hourly-round.yaml'
    $enc = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($tplFile,
        [IO.File]::ReadAllText($tplFile).Replace('code: boiler-hourly-round', "code: $TPL"), $enc)

    Step "1. apply a fresh config (template $TPL)"
    dotnet run --project src/Keel.Cli --no-build -- apply `
        --tenant $TENANT --actor $AUTHOR --config $work --reason 'initial import'
    if ($LASTEXITCODE -ne 0) { Fail 'apply failed'; return }

    $status = TplQ "select coalesce(string_agg(v.status::text, ','), 'NONE')"
    if ($status -eq 'DRAFT') { Pass "apply produced a DRAFT and nothing else ($status)" }
    else { Fail "expected DRAFT, got '$status'" }

    Step '2. apply is idempotent - no second draft'
    dotnet run --project src/Keel.Cli --no-build -- apply `
        --tenant $TENANT --actor $AUTHOR --config $work --reason 'rerun' | Out-Null
    $count = TplQ 'select count(*)'
    if ($count -eq '1') { Pass 'still exactly 1 version after re-applying' }
    else { Fail "expected 1 version, got $count" }

    Step '3. promote rejects self-approval'
    $out = dotnet run --project src/Keel.Cli --no-build -- promote `
        --tenant $TENANT --actor $AUTHOR --approver $AUTHOR --template $TPL 2>&1
    if ($LASTEXITCODE -ne 0) { Pass 'author cannot approve their own version' }
    else { Fail 'self-approval was allowed'; $out | Write-Host }

    Step '4. promote with a distinct approver'
    dotnet run --project src/Keel.Cli --no-build -- promote `
        --tenant $TENANT --actor $AUTHOR --approver $APPROVER `
        --template $TPL --effective-from '2026-01-01T00:00:00Z'
    if ($LASTEXITCODE -ne 0) { Fail 'promote failed'; return }

    $status = TplQ 'select v.status'
    if ($status -eq 'EFFECTIVE') { Pass 'v1 is EFFECTIVE' } else { Fail "expected EFFECTIVE, got '$status'" }

    Step '5. apply with no changes recognises the effective version'
    $out = dotnet run --project src/Keel.Cli --no-build -- apply `
        --tenant $TENANT --actor $AUTHOR --config $work
    $out | Write-Host
    if ($out -match 'unchanged') { Pass 'no new draft for identical config' }
    else { Fail 'expected the template to report unchanged' }

    Step '6. THE GATE: applying a change must NOT touch the effective version'
    $before = TplQ "select v.source_hash::text" # only one version exists, and it is EFFECTIVE

    [IO.File]::WriteAllText($tplFile,
        [IO.File]::ReadAllText($tplFile).Replace('alertHi: 9.2', 'alertHi: 8.8'), $enc)

    dotnet run --project src/Keel.Cli --no-build -- apply `
        --tenant $TENANT --actor $AUTHOR --config $work --reason 'CR-2214 tighten alert limit' | Out-Null

    $after  = Q "select v.source_hash::text from keel.template_version v join keel.template t on t.id=v.template_id where t.code='$TPL' and v.status='EFFECTIVE'"
    $states = TplQ "select string_agg(v.status::text || ':v' || v.version, ',' order by v.version)"

    if ($before -ne $after) { Fail 'the EFFECTIVE version was modified by apply' }
    elseif ($states -ne 'EFFECTIVE:v1,DRAFT:v2') { Fail "unexpected version states: $states" }
    else { Pass "effective version untouched; change landed as a new draft ($states)" }

    Step '7. promote v2 and confirm v1 is superseded, adjacent, one in force'
    dotnet run --project src/Keel.Cli --no-build -- promote `
        --tenant $TENANT --actor $AUTHOR --approver $APPROVER `
        --template $TPL --effective-from '2026-06-01T00:00:00Z' | Out-Null

    $states   = TplQ "select string_agg(v.status::text || ':v' || v.version, ',' order by v.version)"
    $inForce  = Q "select count(*) from keel.template_version v join keel.template t on t.id=v.template_id where t.code='$TPL' and v.status='EFFECTIVE'"
    $adjacent = Q "select (select upper(effective_period) from keel.template_version where version=1 and template_id=(select id from keel.template where code='$TPL')) = (select lower(effective_period) from keel.template_version where version=2 and template_id=(select id from keel.template where code='$TPL'))"

    if ($states -eq 'SUPERSEDED:v1,EFFECTIVE:v2' -and $inForce -eq '1' -and $adjacent -eq 't') {
        Pass "$states, exactly 1 in force, periods adjacent"
    } else {
        Fail "states=$states inForce=$inForce adjacent=$adjacent"
    }

    Step '8. as-of resolution picks the right version for each date'
    $march = Q "select v.version from keel.template_version v where v.id = keel.template_version_as_of((select id from keel.template where code='$TPL'), '2026-03-15T00:00:00Z')"
    $july  = Q "select v.version from keel.template_version v where v.id = keel.template_version_as_of((select id from keel.template where code='$TPL'), '2026-07-15T00:00:00Z')"
    if ($march -eq '1' -and $july -eq '2') { Pass "March resolves to v$march, July to v$july" }
    else { Fail "March=$march July=$july" }

    Step '9. apply refuses an invalid config outright'
    [IO.File]::WriteAllText($tplFile,
        [IO.File]::ReadAllText($tplFile).Replace('p.steam_pressure > 5', 'p.steam_pressur > 5'), $enc)
    dotnet run --project src/Keel.Cli --no-build -- apply `
        --tenant $TENANT --actor $AUTHOR --config $work 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 2) { Pass 'a typoed parameter code stopped the apply' }
    else { Fail "expected exit 2, got $LASTEXITCODE" }
}
finally {
    Pop-Location
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
    $env:PGUSER = 'postgres'
}

Write-Host ''
if ($failures -gt 0) { Write-Host "$failures config e2e check(s) FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'CONFIG END-TO-END PASSED' -ForegroundColor Green
# Explicit: several steps deliberately end in a non-zero $LASTEXITCODE (a
# rejected apply, a refused self-approval). Without this the script would
# report those intended failures as its own.
exit 0
