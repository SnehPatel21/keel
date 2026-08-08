# End-to-end acceptance for `keel checkpoint` and `keel verify`.
#
# Uses FIXTURE_B, which the SQL suite never touches. Tenant A carries a
# deliberately bogus checkpoint signature from test A7 (which exists to prove
# a signed checkpoint becomes immutable), so verifying tenant A with a real
# key correctly reports a mismatch and would make this script misleading.
#
# The gate: sign a real checkpoint, verify it, then attack the chain as a
# superuser and confirm the CLI reports tampering with exit code 3.

[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'dev-env.ps1')
$ErrorActionPreference = 'Continue'

$repoRoot = Split-Path $PSScriptRoot -Parent
$TENANT   = '00000000-0000-7000-8000-00000000000b'
$ACTOR    = '00000000-0000-7000-8000-0000000000fe'
$keyDir   = Join-Path $env:TEMP 'keel-e2e-keys'
$failures = 0

function Step($n) { Write-Host "`n===== $n =====" -ForegroundColor Cyan }
function Fail($m) { Write-Host "FAIL: $m" -ForegroundColor Red; $script:failures++ }
function Pass($m) { Write-Host "PASS: $m" -ForegroundColor Green }

Push-Location $repoRoot
try {
    Step '0. seed audit events on the clean tenant'
    $seed = @"
begin;
set local app.tenant_id = '$TENANT';
set local app.actor_id  = '$ACTOR';
set local app.actor_printed_name = 'E2E Harness';
insert into keel.asset (tenant_id, level_role, code, name, created_by)
select '$TENANT', 'WORK_UNIT',
       'E2E-' || to_char(clock_timestamp(),'HH24MISSUS') || '-' || g, 'E2E ' || g, '$ACTOR'
from generate_series(1,5) g;
commit;
"@
    $env:PGUSER = 'keel_app'
    $seed | & psql -h $env:PGHOST -p $env:PGPORT -U keel_app -d $env:PGDATABASE -X -q -v ON_ERROR_STOP=1
    if ($LASTEXITCODE -ne 0) { Fail 'seeding failed'; return }

    Step '1. keygen (reused across runs)'
    # The key is generated once and kept. Regenerating it every run would make
    # this script fail against an existing database, because checkpoints signed
    # by a previous run's key would correctly no longer verify -- which is the
    # signing scheme working, not a defect. A real site also keeps one signing
    # key across many checkpoints.
    if (-not (Test-Path $keyDir) -or -not (Get-ChildItem "$keyDir\*.key.pem" -ErrorAction SilentlyContinue)) {
        dotnet run --project src/Keel.Cli --no-build -- keygen --out $keyDir
        if ($LASTEXITCODE -ne 0) { Fail 'keygen failed'; return }
    } else {
        Write-Host "reusing existing key in $keyDir" -ForegroundColor DarkGray
    }
    $priv = (Get-ChildItem "$keyDir\*.key.pem").FullName
    $pub  = (Get-ChildItem "$keyDir\*.pub.pem").FullName

    Step '2. chain + cut + sign a checkpoint'
    dotnet run --project src/Keel.Cli --no-build -- checkpoint --tenant $TENANT --key $priv
    if ($LASTEXITCODE -ne 0) { Fail 'checkpoint failed' } else { Pass 'checkpoint signed' }

    Step '3. verify with the correct public key (expect intact, exit 0)'
    dotnet run --project src/Keel.Cli --no-build -- verify --tenant $TENANT --pubkey $pub
    if ($LASTEXITCODE -eq 0) { Pass 'verify reports intact' } else { Fail "expected exit 0, got $LASTEXITCODE" }

    Step '4. verify with a DIFFERENT key (expect rejection)'
    $otherDir = Join-Path $env:TEMP 'keel-e2e-otherkey'
    Remove-Item $otherDir -Recurse -Force -ErrorAction SilentlyContinue
    dotnet run --project src/Keel.Cli --no-build -- keygen --out $otherDir | Out-Null
    $otherPub = (Get-ChildItem "$otherDir\*.pub.pem").FullName
    dotnet run --project src/Keel.Cli --no-build -- verify --tenant $TENANT --pubkey $otherPub
    if ($LASTEXITCODE -eq 3) { Pass 'wrong key rejected' } else { Fail "expected exit 3, got $LASTEXITCODE" }

    Step '5. tamper with a chained event as a SUPERUSER, then verify'
    # The threat model: a privileged operator with direct database access who
    # disables the trigger, edits history, and puts everything back.
    $tamper = @"
alter table keel.audit_event disable trigger audit_event_immutable;
update keel.audit_event
   set actor_printed_name = 'Someone Else'
 where tenant_id = '$TENANT' and chain_ordinal = 2;
alter table keel.audit_event enable trigger audit_event_immutable;
"@
    $tamper | & psql -h $env:PGHOST -p $env:PGPORT -U postgres -d $env:PGDATABASE -X -q -v ON_ERROR_STOP=1
    if ($LASTEXITCODE -ne 0) { Fail 'tampering setup failed'; return }

    $env:PGUSER = 'keel_app'
    dotnet run --project src/Keel.Cli --no-build -- verify --tenant $TENANT --pubkey $pub
    if ($LASTEXITCODE -eq 3) { Pass 'tampering detected, exit 3' } else { Fail "expected exit 3, got $LASTEXITCODE" }

    Step '5b. the sophisticated attack: edit AND recompute the whole chain forward'
    # This is the attack the hash chain alone does NOT catch. After rewriting
    # every hash from the edit point on, verify_audit_chain() is satisfied --
    # the chain is internally consistent again. What betrays it is that the
    # chain now ends on a different head than the signed checkpoint committed
    # to, and the attacker cannot re-sign without the private key.
    $recompute = @"
alter table keel.audit_event disable trigger audit_event_immutable;
update keel.audit_event set actor_printed_name = 'Ghost'
 where tenant_id = '$TENANT' and chain_ordinal = 2;
do `$`$
declare e keel.audit_event%rowtype; prev bytea;
begin
    select a.hash into prev from keel.audit_event a
     where a.tenant_id = '$TENANT' and a.chain_ordinal = 1;
    for e in select * from keel.audit_event a
              where a.tenant_id = '$TENANT' and a.chain_ordinal >= 2
              order by a.chain_ordinal loop
        update keel.audit_event
           set prev_hash = prev,
               hash = sha256(keel.audit_digest_input(e) || prev)
         where id = e.id;
        select a.hash into prev from keel.audit_event a where a.id = e.id;
    end loop;
end `$`$;
alter table keel.audit_event enable trigger audit_event_immutable;
"@
    $recompute | & psql -h $env:PGHOST -p $env:PGPORT -U postgres -d $env:PGDATABASE -X -q -v ON_ERROR_STOP=1
    if ($LASTEXITCODE -ne 0) { Fail 'recompute attack setup failed'; return }

    $env:PGUSER = 'keel_app'
    $out = dotnet run --project src/Keel.Cli --no-build -- verify --tenant $TENANT --pubkey $pub
    $out | Write-Host
    $code = $LASTEXITCODE
    if ($code -ne 3) {
        Fail "recomputed-chain forgery went UNDETECTED (exit $code)"
    } elseif ($out -match 'chain head has moved') {
        Pass 'recomputed-chain forgery caught by the signed head hash'
    } else {
        Fail 'detected, but not via the head-hash check - verify the reason'
    }

    Step '6. restore and confirm the chain verifies again'
    # Restore the content, then rebuild the chain so it matches the signed
    # head again -- proving the head-hash check is what moved, not luck.
    $restore = @"
alter table keel.audit_event disable trigger audit_event_immutable;
update keel.audit_event set actor_printed_name = 'E2E Harness'
 where tenant_id = '$TENANT' and chain_ordinal = 2;
do `$`$
declare e keel.audit_event%rowtype; prev bytea;
begin
    select a.hash into prev from keel.audit_event a
     where a.tenant_id = '$TENANT' and a.chain_ordinal = 1;
    for e in select * from keel.audit_event a
              where a.tenant_id = '$TENANT' and a.chain_ordinal >= 2
              order by a.chain_ordinal loop
        update keel.audit_event
           set prev_hash = prev,
               hash = sha256(keel.audit_digest_input(e) || prev)
         where id = e.id;
        select a.hash into prev from keel.audit_event a where a.id = e.id;
    end loop;
end `$`$;
alter table keel.audit_event enable trigger audit_event_immutable;
"@
    $restore | & psql -h $env:PGHOST -p $env:PGPORT -U postgres -d $env:PGDATABASE -X -q -v ON_ERROR_STOP=1
    $env:PGUSER = 'keel_app'
    dotnet run --project src/Keel.Cli --no-build -- verify --tenant $TENANT --pubkey $pub
    if ($LASTEXITCODE -eq 0) { Pass 'chain intact after restore' } else { Fail "expected exit 0, got $LASTEXITCODE" }
}
finally {
    Pop-Location
    $env:PGUSER = 'postgres'
}

Write-Host ''
if ($failures -gt 0) { Write-Host "$failures CLI e2e check(s) FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'CLI END-TO-END PASSED' -ForegroundColor Green
# Explicit: steps 4, 5 and 5b deliberately end in exit code 3. Without this
# the script would report those intended detections as its own failure.
exit 0
