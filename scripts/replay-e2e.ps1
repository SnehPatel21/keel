# End-to-end acceptance for Limit Replay (build-order item 16).
#
# THE GATE: the replay matches a HAND-COMPUTED control period.
#
# db/tests/0016 proves the arithmetic against numbers worked out on paper.
# This proves the command a process engineer actually types produces those
# numbers, against a period seeded through the ordinary capture path.

[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'dev-env.ps1')
$ErrorActionPreference = 'Continue'

$repoRoot = Split-Path $PSScriptRoot -Parent
$TENANT   = '00000000-0000-7000-8000-00000000000a'
$runTag   = -join ((1..6) | ForEach-Object { '{0:x}' -f (Get-Random -Maximum 16) })
$failures = 0

function Step($n) { Write-Host "`n===== $n =====" -ForegroundColor Cyan }
function Fail($m) { Write-Host "FAIL: $m" -ForegroundColor Red; $script:failures++ }
function Pass($m) { Write-Host "PASS: $m" -ForegroundColor Green }

Push-Location $repoRoot
try {
    $env:PGUSER = 'keel_app'

    Step '1. seed a control period through the ordinary capture path'
    # Twelve readings, two boilers. Values chosen so the answer is arithmetic
    # anyone can check: under actionHi 10.5 there are 2 ACTION breaches, and
    # under 10.2 there are 4.
    $seed = @"
begin;
set local app.tenant_id = '$TENANT';
set local app.actor_id  = '00000000-0000-7000-8000-0000000000f1';
set local app.actor_printed_name = 'Replay Seed';

insert into keel.asset (id, tenant_id, level_role, code, name, tz_id, created_by)
values ('00000000-0000-7000-8000-c00000$runTag'::uuid, '$TENANT', 'WORK_UNIT',
        'RPE-A-$runTag', 'Replay Boiler A', 'Asia/Kolkata',
        '00000000-0000-7000-8000-0000000000f1'),
       ('00000000-0000-7000-8000-c10000$runTag'::uuid, '$TENANT', 'WORK_UNIT',
        'RPE-B-$runTag', 'Replay Boiler B', 'Asia/Kolkata',
        '00000000-0000-7000-8000-0000000000f1');

insert into keel.parameter_def
    (id, tenant_id, code, name, data_type, usl, action_hi, alert_hi, created_by)
values ('00000000-0000-7000-8000-c20000$runTag'::uuid, '$TENANT',
        'rpe_pressure_$runTag', 'Steam pressure', 'NUMERIC', 11.0, 10.5, 9.5,
        '00000000-0000-7000-8000-0000000000f1');

insert into keel.template (id, tenant_id, code, name, created_by)
values ('00000000-0000-7000-8000-c30000$runTag'::uuid, '$TENANT',
        'rpe-tpl-$runTag', 'Replay', '00000000-0000-7000-8000-0000000000f1');
insert into keel.template_version (id, tenant_id, template_id, version, created_by, source_hash)
values ('00000000-0000-7000-8000-c40000$runTag'::uuid, '$TENANT',
        '00000000-0000-7000-8000-c30000$runTag'::uuid, 1,
        '00000000-0000-7000-8000-0000000000f1', sha256('rpe'::bytea));
insert into keel.section (id, tenant_id, template_version_id, ordinal, code, title)
values ('00000000-0000-7000-8000-c50000$runTag'::uuid, '$TENANT',
        '00000000-0000-7000-8000-c40000$runTag'::uuid, 1, 'main', 'Main');
insert into keel.template_parameter (id, tenant_id, section_id, parameter_def_id, ordinal)
values ('00000000-0000-7000-8000-c60000$runTag'::uuid, '$TENANT',
        '00000000-0000-7000-8000-c50000$runTag'::uuid,
        '00000000-0000-7000-8000-c20000$runTag'::uuid, 1);

select keel.ensure_value_partition('2026-05-01T00:00:00Z');

insert into keel.log_entry
    (id, tenant_id, template_version_id, asset_id, observed_at_utc,
     observed_offset_min, observed_tz, entered_by, entered_by_printed_name, status)
select ('01900000-0000-7000-8000-c7' || lpad(n::text, 4, '0') || '$runTag')::uuid,
       '$TENANT', '00000000-0000-7000-8000-c40000$runTag'::uuid,
       case when n <= 6 then '00000000-0000-7000-8000-c00000$runTag'
                        else '00000000-0000-7000-8000-c10000$runTag' end::uuid,
       timestamptz '2026-05-01T00:00:00Z' + make_interval(hours => n),
       330, 'Asia/Kolkata', '00000000-0000-7000-8000-0000000000f1',
       'Replay Operator', 'SUBMITTED'
  from generate_series(1, 12) n;

insert into keel.parameter_value
    (tenant_id, entry_id, template_parameter_id, parameter_def_id, num_value, observed_at_utc)
select '$TENANT',
       ('01900000-0000-7000-8000-c7' || lpad(n::text, 4, '0') || '$runTag')::uuid,
       '00000000-0000-7000-8000-c60000$runTag'::uuid,
       '00000000-0000-7000-8000-c20000$runTag'::uuid,
       v, timestamptz '2026-05-01T00:00:00Z' + make_interval(hours => n)
  from (values (1, 8.0),(2, 9.0),(3, 9.6),(4, 10.0),(5, 10.3),(6, 10.6),
               (7, 8.5),(8, 9.4),(9, 10.1),(10, 10.4),(11, 10.9),(12, 11.4)
       ) as r(n, v);
commit;
"@
    $out = $seed | & psql -h $env:PGHOST -p $env:PGPORT -U keel_app -d $env:PGDATABASE `
              -X -q -t -A -v ON_ERROR_STOP=1
    if ($LASTEXITCODE -ne 0) { Fail 'seeding failed'; return }
    Pass '12 readings captured, limits alertHi 9.5 / actionHi 10.5 / usl 11.0'

    Step '2. replay a tighter action limit'
    $out = dotnet run --project src/Keel.Cli --no-build -- replay `
        --tenant $TENANT --param "rpe_pressure_$runTag" `
        --set actionHi=10.2 --over 2026-05-01..2026-05-01 | Out-String
    if ($LASTEXITCODE -ne 0) { Fail 'replay failed'; return }
    Write-Host $out

    # Worked out by hand:
    #   current  ALERT 5, ACTION 2, SPEC 1
    #   proposed ALERT 3, ACTION 4, SPEC 1
    if ($out -match 'ALERT\s+5\s+3\s+-2' -and $out -match 'ACTION\s+2\s+4\s+\+2') {
        Pass 'the command reports exactly the hand-computed numbers'
    } else {
        Fail 'the headline table does not match the hand-computed period'
    }

    Step '3. it says where the extra work lands'
    if ($out -match 'By asset' -and $out -match 'ACTION 1 -> 2') {
        Pass 'broken down by asset, so the argument is about a specific boiler'
    } else {
        Fail 'no per-asset breakdown'
    }

    Step '4. it reports the consequence, not just the count'
    if ($out -match 'Documented responses:\s+\+2') {
        Pass 'two more documented responses - the number a shift manager argues with'
    } else {
        Fail 'no consequence summary'
    }

    Step '5. a no-op proposal is refused rather than reported as no change'
    dotnet run --project src/Keel.Cli --no-build -- replay `
        --tenant $TENANT --param "rpe_pressure_$runTag" `
        --over 2026-05-01..2026-05-01 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Pass 'refused - a replay with nothing proposed measures nothing'
    } else {
        Fail 'a replay with no --set was accepted'
    }

    Step '6. an unknown limit name is refused'
    dotnet run --project src/Keel.Cli --no-build -- replay `
        --tenant $TENANT --param "rpe_pressure_$runTag" `
        --set upperLimit=10.2 --over 2026-05-01..2026-05-01 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Pass "refused - 'upperLimit' is not one of the six tiers"
    } else {
        Fail 'an unknown limit name was accepted'
    }
}
finally {
    Pop-Location
    $env:PGUSER = 'postgres'
}

Write-Host ''
if ($failures -gt 0) { Write-Host "$failures replay e2e check(s) FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'LIMIT REPLAY END-TO-END PASSED' -ForegroundColor Green
exit 0
