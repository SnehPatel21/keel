# Runs every suite. This is the command CI runs and the one to run before a
# commit.
#
# The KCF conformance fixture is executed by BOTH the PostgreSQL suite and the
# .NET suite. That is the point: one implementation passing proves nothing,
# because the whole purpose of the canonical form is that independent
# implementations agree byte-for-byte.

[CmdletBinding()]
param([switch]$Recreate)

. (Join-Path $PSScriptRoot 'dev-env.ps1')
$ErrorActionPreference = 'Continue'

$repoRoot = Split-Path $PSScriptRoot -Parent
$failed   = 0

Write-Host "`n########## 1/9  regenerate conformance fixtures ##########" -ForegroundColor Magenta
python (Join-Path $repoRoot 'spec\tools\gen_canon_fixture.py')
if ($LASTEXITCODE -ne 0) { Write-Host 'canon fixture generation FAILED' -ForegroundColor Red; $failed++ }
python (Join-Path $repoRoot 'spec\tools\gen_expr_fixture.py')
if ($LASTEXITCODE -ne 0) { Write-Host 'expr fixture generation FAILED' -ForegroundColor Red; $failed++ }
python (Join-Path $repoRoot 'spec\tools\gen_audit_digest_fixture.py')
if ($LASTEXITCODE -ne 0) { Write-Host 'audit digest fixture generation FAILED' -ForegroundColor Red; $failed++ }
python (Join-Path $repoRoot 'evals\tools\gen_eval_sets.py')
if ($LASTEXITCODE -ne 0) { Write-Host 'eval set generation FAILED' -ForegroundColor Red; $failed++ }

# Compare the regenerated fixtures against the committed ones CASE BY CASE.
# The specs allow adding a case but not silently changing an existing
# expectation, and a plain `git diff` cannot tell those apart -- it flags both,
# which trains people to ignore it.
Push-Location $repoRoot
python (Join-Path $repoRoot 'spec\tools\check_fixture_drift.py')
if ($LASTEXITCODE -ne 0) { $failed++ }
Pop-Location

Write-Host "`n########## 2/9  database suite ##########" -ForegroundColor Magenta
if ($Recreate) {
    & (Join-Path $PSScriptRoot 'db-migrate.ps1') -Recreate
} else {
    & (Join-Path $PSScriptRoot 'db-migrate.ps1')
}
if ($LASTEXITCODE -ne 0) { $failed++ }

& (Join-Path $PSScriptRoot 'db-test.ps1')
if ($LASTEXITCODE -ne 0) { $failed++ }

Write-Host "`n########## 3/9  .NET suite ##########" -ForegroundColor Magenta
Push-Location $repoRoot
dotnet test --nologo -v q
if ($LASTEXITCODE -ne 0) { $failed++ }
dotnet build src/Keel.Cli --nologo -v q
if ($LASTEXITCODE -ne 0) { $failed++ }
Pop-Location

Write-Host "`n########## 3b/9  Dart suite ##########" -ForegroundColor Magenta
# The Dart package runs the SAME conformance fixtures as the .NET and
# PostgreSQL suites. That is the point: one implementation passing proves
# nothing about a specification whose whole purpose is cross-implementation
# agreement.
$dartExe = 'D:\Downloads\flutter_windows_3.24.3-stable\flutter\bin\dart.bat'
if (Test-Path $dartExe) {
    Push-Location (Join-Path $repoRoot 'dart\keel_core')
    & $dartExe analyze
    if ($LASTEXITCODE -ne 0) { $failed++ }
    & $dartExe test
    if ($LASTEXITCODE -ne 0) { $failed++ }
    Pop-Location
} else {
    Write-Host "Dart SDK not found at $dartExe - SKIPPING." -ForegroundColor Yellow
    Write-Host 'The conformance fixtures are then single-implementation only.' -ForegroundColor Yellow
    $failed++
}

Write-Host "`n########## 3c/9  Flutter app widget suite ##########" -ForegroundColor Magenta
# The shell over keel_core. Widget tests run headless, so the screens are
# verified without a device -- what is checked is that the app tells the
# operator the truth, not that it renders.
$flutterExe = Join-Path (Split-Path (Split-Path $dartExe -Parent) -Parent) 'bin\flutter.bat'
if (Test-Path $flutterExe) {
    Push-Location (Join-Path $repoRoot 'dart\keel_app')
    & $flutterExe test
    if ($LASTEXITCODE -ne 0) { $failed++ }
    Pop-Location
} else {
    Write-Host "Flutter not found at $flutterExe - SKIPPING." -ForegroundColor Yellow
    $failed++
}

Write-Host "`n########## 4/9  audit CLI end-to-end ##########" -ForegroundColor Magenta
& (Join-Path $PSScriptRoot 'cli-e2e.ps1')
if ($LASTEXITCODE -ne 0) { $failed++ }

Write-Host "`n########## 5/9  config-as-code end-to-end ##########" -ForegroundColor Magenta
& (Join-Path $PSScriptRoot 'config-e2e.ps1')
if ($LASTEXITCODE -ne 0) { $failed++ }

Write-Host "`n########## 6/9  Inspection Export end-to-end ##########" -ForegroundColor Magenta
& (Join-Path $PSScriptRoot 'export-e2e.ps1')
if ($LASTEXITCODE -ne 0) { $failed++ }

Write-Host "`n########## 7/9  Limit Replay end-to-end ##########" -ForegroundColor Magenta
& (Join-Path $PSScriptRoot 'replay-e2e.ps1')
if ($LASTEXITCODE -ne 0) { $failed++ }

Write-Host "`n########## 8/9  sync API end-to-end ##########" -ForegroundColor Magenta
# The only suite that exercises the real wire format: a real Dart client over
# real HTTP against the real API against the real database. Everything else
# runs against a fake, correctly -- a fake can drop a connection at a moment a
# real network cannot -- but a fake cannot prove the protocol.
& (Join-Path $PSScriptRoot 'api-e2e.ps1')
if ($LASTEXITCODE -ne 0) { $failed++ }

Write-Host "`n########## 9/9  web console end-to-end ##########" -ForegroundColor Magenta
# The console a client is shown, driven the way a person drives it: real form
# posts with real antiforgery tokens, real cookies, real redirects. This suite
# exists because the first version of it passed while nothing was being signed
# at all -- the assertions were matching the page chrome. It now counts
# rendered signature blocks and audit rows, and refuses to report success
# unless every check actually ran.
& (Join-Path $PSScriptRoot 'console-e2e.ps1')
if ($LASTEXITCODE -ne 0) { $failed++ }

Write-Host ''
if ($failed -gt 0) {
    Write-Host "$failed suite(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host 'ALL SUITES PASSED' -ForegroundColor Green
