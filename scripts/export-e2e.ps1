# End-to-end acceptance for the Inspection Export.
#
# THE GATE: a signature made BY THE DATABASE must verify against a canonical
# form REBUILT INDEPENDENTLY IN .NET from the exported data alone. That only
# works if keel.entry_canonical() (SQL) and EntryCanonical (C#) agree byte for
# byte through KCF. Nothing else in the system proves that.
#
# It also proves the claim that matters to an inspector: the verifier needs no
# database, no network, and no knowledge of the system that produced the file.

[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'dev-env.ps1')
$ErrorActionPreference = 'Continue'

$repoRoot = Split-Path $PSScriptRoot -Parent
$TENANT   = '00000000-0000-7000-8000-00000000000a'
$runTag   = -join ((1..6) | ForEach-Object { '{0:x}' -f (Get-Random -Maximum 16) })
$work     = Join-Path $env:TEMP "keel-export-e2e-$runTag"
$keyDir   = Join-Path $env:TEMP 'keel-e2e-keys'
$failures = 0

function Step($n) { Write-Host "`n===== $n =====" -ForegroundColor Cyan }
function Fail($m) { Write-Host "FAIL: $m" -ForegroundColor Red; $script:failures++ }
function Pass($m) { Write-Host "PASS: $m" -ForegroundColor Green }

# Rewrites checksums.sha256 to match the (altered) contents and removes
# manifest.sig. This is the forger doing their homework: after this, the file
# hashes agree and there is no signature left to contradict them, so the ONLY
# thing that can still catch the alteration is the audit chain itself. That is
# exactly what these steps are here to prove.
function Reseal($path) {
    $zip = [IO.Compression.ZipFile]::Open($path, 'Update')
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        $lines = @()
        foreach ($en in $zip.Entries) {
            if ($en.FullName -eq 'checksums.sha256' -or $en.FullName -eq 'manifest.sig') { continue }
            $ms = New-Object IO.MemoryStream
            $st = $en.Open(); $st.CopyTo($ms); $st.Dispose()
            $hex = -join ($sha.ComputeHash($ms.ToArray()) | ForEach-Object { $_.ToString('x2') })
            $lines += "$hex  $($en.FullName)"
        }
        $cs = $zip.Entries | Where-Object { $_.FullName -eq 'checksums.sha256' }
        $st = $cs.Open(); $st.SetLength(0)
        $sw = New-Object IO.StreamWriter($st); $sw.Write((($lines -join "`n") + "`n")); $sw.Dispose()
        $sig = $zip.Entries | Where-Object { $_.FullName -eq 'manifest.sig' }
        if ($sig) { $sig.Delete() }
    } finally { $zip.Dispose() }
}

function ReadEntry($path, $name) {
    $zip = [IO.Compression.ZipFile]::OpenRead($path)
    try {
        $en = $zip.Entries | Where-Object { $_.FullName -eq $name }
        $sr = New-Object IO.StreamReader($en.Open())
        return $sr.ReadToEnd()
    } finally { $zip.Dispose() }
}

function WriteEntry($path, $name, $content) {
    $zip = [IO.Compression.ZipFile]::Open($path, 'Update')
    try {
        $en = $zip.Entries | Where-Object { $_.FullName -eq $name }
        $st = $en.Open(); $st.SetLength(0)
        $sw = New-Object IO.StreamWriter($st); $sw.Write($content); $sw.Dispose()
    } finally { $zip.Dispose() }
}

Push-Location $repoRoot
try {
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    $env:PGUSER = 'keel_app'
    $bundle = Join-Path $work 'inspection.zip'
    $priv = (Get-ChildItem "$keyDir\*.key.pem" -ErrorAction SilentlyContinue).FullName
    $pub  = (Get-ChildItem "$keyDir\*.pub.pem" -ErrorAction SilentlyContinue).FullName
    if (-not $priv) {
        dotnet run --project src/Keel.Cli --no-build -- keygen --out $keyDir | Out-Null
        $priv = (Get-ChildItem "$keyDir\*.key.pem").FullName
        $pub  = (Get-ChildItem "$keyDir\*.pub.pem").FullName
    }

    Step '1. capture and SIGN a real entry'
    # Committed, not rolled back: the export has to read it back.
    $seed = @"
begin;
set local app.tenant_id = '$TENANT';
set local app.actor_id  = '00000000-0000-7000-8000-0000000000f1';
set local app.actor_printed_name = 'Export Seed';

select keel.seed_default_uoms('$TENANT');

insert into keel.app_user (id, tenant_id, username, printed_name, created_by,
                           identity_verified_at, identity_verified_by,
                           esig_policy_version, esig_policy_accepted_at)
values ('00000000-0000-7000-8000-e00000$runTag'::uuid, '$TENANT', 'x.exporter-$runTag',
        'Export Operator', '00000000-0000-7000-8000-0000000000f1', now(),
        '00000000-0000-7000-8000-0000000000f1', 'v1', now())
on conflict do nothing;

insert into keel.role (id, tenant_id, code, name)
values ('00000000-0000-7000-8000-f00000$runTag'::uuid, '$TENANT', 'EXP-$runTag', 'Exporter');
insert into keel.role_permission (role_id, permission_code)
values ('00000000-0000-7000-8000-f00000$runTag'::uuid, 'signature.perform');
insert into keel.user_role (tenant_id, user_id, role_id, granted_by)
values ('$TENANT', '00000000-0000-7000-8000-e00000$runTag'::uuid,
        '00000000-0000-7000-8000-f00000$runTag'::uuid,
        '00000000-0000-7000-8000-0000000000f1');

insert into keel.asset (id, tenant_id, level_role, code, name, tz_id, created_by)
values ('00000000-0000-7000-8000-a00000$runTag'::uuid, '$TENANT', 'WORK_UNIT',
        'EXP-$runTag', 'Export Boiler', 'Asia/Kolkata',
        '00000000-0000-7000-8000-0000000000f1');
insert into keel.parameter_def (id, tenant_id, code, name, data_type, lsl, usl, alert_hi, created_by)
values ('00000000-0000-7000-8000-b00000$runTag'::uuid, '$TENANT', 'exp_pressure_$runTag',
        'Pressure', 'NUMERIC', 0, 12, 9.5, '00000000-0000-7000-8000-0000000000f1');
insert into keel.template (id, tenant_id, code, name, created_by)
values ('00000000-0000-7000-8000-c00000$runTag'::uuid, '$TENANT', 'exp-tpl-$runTag',
        'Export Template', '00000000-0000-7000-8000-0000000000f1');
insert into keel.template_version (id, tenant_id, template_id, version, created_by, source_hash)
values ('00000000-0000-7000-8000-d00000$runTag'::uuid, '$TENANT',
        '00000000-0000-7000-8000-c00000$runTag'::uuid, 1,
        '00000000-0000-7000-8000-0000000000f1', sha256('exp'::bytea));
insert into keel.section (id, tenant_id, template_version_id, ordinal, code, title)
values ('00000000-0000-7000-8000-e10000$runTag'::uuid, '$TENANT',
        '00000000-0000-7000-8000-d00000$runTag'::uuid, 1, 'main', 'Main');
insert into keel.template_parameter (id, tenant_id, section_id, parameter_def_id, ordinal)
values ('00000000-0000-7000-8000-a10000$runTag'::uuid, '$TENANT',
        '00000000-0000-7000-8000-e10000$runTag'::uuid,
        '00000000-0000-7000-8000-b00000$runTag'::uuid, 1);
update keel.template_version set status='IN_REVIEW'
 where id='00000000-0000-7000-8000-d00000$runTag'::uuid;
update keel.template_version set status='APPROVED',
       approved_by='00000000-0000-7000-8000-0000000000f2', approved_at=now()
 where id='00000000-0000-7000-8000-d00000$runTag'::uuid;
select keel.publish_template_version('00000000-0000-7000-8000-d00000$runTag'::uuid,
                                     '00000000-0000-7000-8000-0000000000f2',
                                     '2026-01-01T00:00:00Z');

select keel.ensure_value_partition('2026-08-01T06:00:00Z');
insert into keel.log_entry (id, tenant_id, template_version_id, asset_id,
                            observed_at_utc, observed_offset_min, observed_tz,
                            entered_by, entered_by_printed_name, status)
values ('01900000-0000-7000-8000-a20000$runTag'::uuid, '$TENANT',
        '00000000-0000-7000-8000-d00000$runTag'::uuid,
        '00000000-0000-7000-8000-a00000$runTag'::uuid,
        '2026-08-01T06:00:00Z', 330, 'Asia/Kolkata',
        '00000000-0000-7000-8000-e00000$runTag'::uuid, 'Export Operator', 'SUBMITTED');
insert into keel.parameter_value (tenant_id, entry_id, template_parameter_id, num_value, observed_at_utc)
values ('$TENANT', '01900000-0000-7000-8000-a20000$runTag'::uuid,
        '00000000-0000-7000-8000-a10000$runTag'::uuid, 10.25, '2026-08-01T06:00:00Z');

select (keel.sign_entry('01900000-0000-7000-8000-a20000$runTag'::uuid,
                        '00000000-0000-7000-8000-e00000$runTag'::uuid,
                        'PERFORM', 'PASSWORD', array['userid','password'])).status;
commit;
"@
    $out = $seed | & psql -h $env:PGHOST -p $env:PGPORT -U keel_app -d $env:PGDATABASE `
              -X -q -t -A -v ON_ERROR_STOP=1
    if ($LASTEXITCODE -ne 0) { Fail 'seeding failed'; return }
    if ($out -notcontains 'SIGNED') { Fail "entry was not signed: $out"; return }
    Pass 'entry captured and signed by the database'

    Step '1b. chain the audit trail and cut a SIGNED checkpoint'
    # The checkpoint is signed by a key the database never holds. Without one
    # the exported chain is only self-consistent; with one it is anchored to a
    # statement made outside the system under audit.
    dotnet run --project src/Keel.Cli --no-build -- checkpoint --tenant $TENANT --key $priv
    if ($LASTEXITCODE -ne 0) { Fail 'checkpoint failed'; return }
    Pass 'audit chain checkpointed and signed'

    Step '2. export an Inspection Export bundle'
    dotnet run --project src/Keel.Cli --no-build -- export `
        --tenant $TENANT --from '2026-08-01T00:00:00Z' --to '2026-09-01T00:00:00Z' `
        --out $bundle --key $priv --actor-name 'QA Inspector'
    if ($LASTEXITCODE -ne 0) { Fail 'export failed'; return }
    if (-not (Test-Path $bundle)) { Fail 'no bundle produced'; return }
    Pass ("bundle written, {0:N0} bytes" -f (Get-Item $bundle).Length)

    Step '3. THE GATE: verify with NO database connection'
    # Deliberately point the connection settings at nothing. The verifier must
    # not care - it never opens a connection.
    $savedHost = $env:PGHOST; $savedDb = $env:PGDATABASE
    $env:PGHOST = 'no-such-host.invalid'; $env:PGDATABASE = 'no-such-db'
    dotnet run --project src/Keel.Cli --no-build -- verify-bundle --bundle $bundle --pubkey $pub
    $code = $LASTEXITCODE
    $env:PGHOST = $savedHost; $env:PGDATABASE = $savedDb
    if ($code -eq 0) {
        Pass 'verified offline - the DB signature re-derived from exported data alone'
    } else {
        Fail "offline verification failed (exit $code)"
    }

    Step '4. the bundle contains the audit trail and a readable rendition'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($bundle)
    $names = $zip.Entries | ForEach-Object { $_.FullName }
    $zip.Dispose()
    $required = @('manifest.json','README.txt','checksums.sha256','manifest.sig',
                  'data/entries.jsonl','data/parameter_values.jsonl',
                  'data/signatures.jsonl','data/audit_events.jsonl',
                  'data/audit_checkpoints.jsonl','data/template_versions.jsonl')
    $missing = $required | Where-Object { $names -notcontains $_ }
    $renditions = @($names | Where-Object { $_ -like 'renditions/*.html' })
    if ($missing) { Fail "missing from bundle: $($missing -join ', ')" }
    elseif ($renditions.Count -lt 1) { Fail 'no human-readable rendition' }
    else { Pass "$($names.Count) files incl. audit trail and $($renditions.Count) HTML rendition(s)" }

    Step '5. altering a data file is detected'
    $tampered = Join-Path $work 'tampered.zip'
    Copy-Item $bundle $tampered
    $zip = [IO.Compression.ZipFile]::Open($tampered, 'Update')
    $entry = $zip.Entries | Where-Object { $_.FullName -eq 'data/parameter_values.jsonl' }
    $sr = New-Object IO.StreamReader($entry.Open()); $content = $sr.ReadToEnd(); $sr.Dispose()
    $content = $content.Replace('10.25', '9.10')   # a reading quietly improved
    $s = $entry.Open(); $s.SetLength(0)
    $sw = New-Object IO.StreamWriter($s); $sw.Write($content); $sw.Dispose()
    $zip.Dispose()

    dotnet run --project src/Keel.Cli --no-build -- verify-bundle --bundle $tampered --pubkey $pub
    if ($LASTEXITCODE -eq 3) { Pass 'altered reading detected' }
    else { Fail "expected exit 3, got $LASTEXITCODE" }

    Step '6. a bundle signed by a different key is rejected'
    $otherDir = Join-Path $env:TEMP "keel-export-otherkey-$runTag"
    dotnet run --project src/Keel.Cli --no-build -- keygen --out $otherDir | Out-Null
    $otherPub = (Get-ChildItem "$otherDir\*.pub.pem").FullName
    dotnet run --project src/Keel.Cli --no-build -- verify-bundle --bundle $bundle --pubkey $otherPub
    if ($LASTEXITCODE -eq 3) { Pass 'wrong public key rejected' }
    else { Fail "expected exit 3, got $LASTEXITCODE" }
    Remove-Item $otherDir -Recurse -Force -ErrorAction SilentlyContinue

    # ---------------------------------------------------------------------
    # Steps 7 and 8 are the point of the audit-chain verifier. Both RESEAL the
    # bundle after tampering, so the checksum list agrees and there is no
    # signature left to fail. Nothing but recomputing the chain can catch them.
    # ---------------------------------------------------------------------

    Step '7. re-attributing an audit event is caught by the chain, after resealing'
    $reattributed = Join-Path $work 'reattributed.zip'
    Copy-Item $bundle $reattributed
    $audit = ReadEntry $reattributed 'data/audit_events.jsonl'
    $forged = $audit -replace '"actor_printed_name": "[^"]*"',
                              '"actor_printed_name": "Someone Who Was Not There"'
    if ($forged -eq $audit) {
        Fail 'no actor_printed_name found to alter - the export may be missing digest fields'
    } else {
        WriteEntry $reattributed 'data/audit_events.jsonl' $forged
        Reseal $reattributed
        $out = dotnet run --project src/Keel.Cli --no-build -- verify-bundle --bundle $reattributed | Out-String
        $code = $LASTEXITCODE
        Write-Host $out
        if ($code -eq 3 -and $out -match 'ALTERED') {
            Pass 'the chain rejected an event whose actor had been changed'
        } else {
            Fail "expected exit 3 naming an ALTERED event, got $code"
        }
    }

    Step '8. deleting an audit event is caught as an ordinal gap, after resealing'
    $redacted = Join-Path $work 'redacted.zip'
    Copy-Item $bundle $redacted
    $audit = ReadEntry $redacted 'data/audit_events.jsonl'
    $lines = @($audit -split "`n" | Where-Object { $_.Trim() })
    if ($lines.Count -lt 3) {
        Fail "need at least 3 audit events to test deletion, have $($lines.Count)"
    } else {
        # Remove one from the middle: 11.10(e) says record changes shall not
        # obscure previously recorded information, and a quiet deletion is the
        # purest form of obscuring.
        $kept = @($lines[0..($lines.Count - 3)] + $lines[$lines.Count - 1])
        WriteEntry $redacted 'data/audit_events.jsonl' (($kept -join "`n") + "`n")
        Reseal $redacted
        $out = dotnet run --project src/Keel.Cli --no-build -- verify-bundle --bundle $redacted | Out-String
        $code = $LASTEXITCODE
        Write-Host $out
        if ($code -eq 3 -and $out -match 'missing from this export') {
            Pass 'the chain reported the removed event as an ordinal gap'
        } else {
            Fail "expected exit 3 naming a missing event, got $code"
        }
    }
}
finally {
    Pop-Location
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
    $env:PGUSER = 'postgres'
}

Write-Host ''
if ($failures -gt 0) { Write-Host "$failures export e2e check(s) FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'INSPECTION EXPORT END-TO-END PASSED' -ForegroundColor Green
# Steps 5-8 deliberately end in exit 3.
exit 0
