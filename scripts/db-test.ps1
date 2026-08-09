# Runs the SQL acceptance tests.
#
# Seeding runs as the migrator (superuser). The tests themselves run as
# keel_app, because a superuser bypasses RLS and a tenant-isolation test that
# passes as postgres proves nothing at all.

[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'dev-env.ps1')
$ErrorActionPreference = 'Continue'

$repoRoot = Split-Path $PSScriptRoot -Parent
$testDir  = Join-Path $repoRoot 'db\tests'

# Passed to every test file as :fixture. Forward slashes so psql's \copy does
# not treat backslashes as escapes.
$canonFixture = (Join-Path $repoRoot 'spec\canon-conformance.csv') -replace '\\', '/'
if (-not (Test-Path $canonFixture)) {
    throw "Missing $canonFixture - regenerate with: python spec\tools\gen_canon_fixture.py"
}

$digestFixture = (Join-Path $repoRoot 'spec\audit-digest-conformance.csv') -replace '\\', '/'
if (-not (Test-Path $digestFixture)) {
    throw "Missing $digestFixture - regenerate with: python spec\tools\gen_audit_digest_fixture.py"
}

$TENANT_A = '00000000-0000-7000-8000-00000000000a'
$TENANT_B = '00000000-0000-7000-8000-00000000000b'
$ACTOR    = '00000000-0000-7000-8000-0000000000ff'

# --- seed the two fixture tenants as the migrator -------------------------
$seed = @"
insert into keel.tenant (id, code, name, default_tz_id, created_by)
values ('$TENANT_A','FIXTURE_A','Fixture Tenant A','Asia/Kolkata','$ACTOR'),
       ('$TENANT_B','FIXTURE_B','Fixture Tenant B','UTC','$ACTOR')
on conflict (id) do nothing;
"@

& psql -h $env:PGHOST -p $env:PGPORT -U $env:PGUSER -d $env:PGDATABASE `
       -v ON_ERROR_STOP=1 -X -q -c $seed
if ($LASTEXITCODE -ne 0) { throw "Seeding fixture tenants failed (exit $LASTEXITCODE)" }

# --- load the KCF conformance fixture --------------------------------------
# Done here rather than inside the test file: \copy is a psql meta-command and
# does not interpolate :'variables', so the path cannot be passed to it.
$env:PGPASSWORD = 'keel_dev_only_pw'
& psql -h $env:PGHOST -p $env:PGPORT -U 'keel_app' -d $env:PGDATABASE -X -q `
       -v ON_ERROR_STOP=1 `
       -c 'delete from keel.kcf_conformance;' `
       -c "\copy keel.kcf_conformance (name, input, expected, expected_sha256) from '$canonFixture' with (format csv)"
if ($LASTEXITCODE -ne 0) { throw "Loading the KCF conformance fixture failed (exit $LASTEXITCODE)" }

# --- load the audit digest conformance fixture -----------------------------
# Empty CSV fields become NULL, not '', so the fixture can distinguish a null
# column from an empty string. The digest renders them identically -- which is
# itself one of the cases -- but the loader must not decide that for it.
& psql -h $env:PGHOST -p $env:PGPORT -U 'keel_app' -d $env:PGDATABASE -X -q `
       -v ON_ERROR_STOP=1 `
       -c 'delete from keel.audit_digest_conformance;' `
       -c "\copy keel.audit_digest_conformance (name, id, event_tenant_id, entity, entity_id, entity_version, field, action, old_val, new_val, reason_code, reason_text, actor_id, actor_printed_name, actor_username, actor_role, source, device_id, ip, app_version, signature_ref, occurred_at_utc, utc_offset_min, tz_id, expected, expected_sha256, prev_hash_hex, expected_chain_hash) from '$digestFixture' with (format csv)"
if ($LASTEXITCODE -ne 0) { throw "Loading the audit digest conformance fixture failed (exit $LASTEXITCODE)" }

# --- run each test file ---------------------------------------------------
# Files named *_asroot.sql run as the superuser. That is reserved for tests
# that must simulate a privileged operator attacking the data directly (see
# db/tests/0003). Everything else runs as keel_app, because a superuser
# bypasses RLS and would make isolation tests meaningless.
$env:PGPASSWORD = 'keel_dev_only_pw'
$failed = 0

foreach ($f in (Get-ChildItem $testDir -Filter '*.sql' | Sort-Object Name)) {
    $asRoot = $f.BaseName -like '*_asroot'
    $role   = if ($asRoot) { $env:PGUSER } else { 'keel_app' }
    $tag    = if ($asRoot) { ' [superuser]' } else { '' }

    Write-Host "`n===== $($f.Name)$tag =====" -ForegroundColor Cyan
    & psql -h $env:PGHOST -p $env:PGPORT -U $role -d $env:PGDATABASE `
           -v ON_ERROR_STOP=1 -v fixture=$canonFixture -X -q -f $f.FullName
    if ($LASTEXITCODE -ne 0) {
        Write-Host "FAILED: $($f.Name) (exit $LASTEXITCODE)" -ForegroundColor Red
        $failed++
    }
}

# restore migrator password for subsequent tooling in this session
$env:PGPASSWORD = 'keel_dev_only_pw'

if ($failed -gt 0) {
    Write-Host "`n$failed test file(s) failed." -ForegroundColor Red
    exit 1
}
Write-Host "`nAll SQL acceptance tests passed." -ForegroundColor Green
