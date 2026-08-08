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

Write-Host "`n########## 1/5  regenerate conformance fixtures ##########" -ForegroundColor Magenta
python (Join-Path $repoRoot 'spec\tools\gen_canon_fixture.py')
if ($LASTEXITCODE -ne 0) { Write-Host 'canon fixture generation FAILED' -ForegroundColor Red; $failed++ }
python (Join-Path $repoRoot 'spec\tools\gen_expr_fixture.py')
if ($LASTEXITCODE -ne 0) { Write-Host 'expr fixture generation FAILED' -ForegroundColor Red; $failed++ }

# If regenerating changed a COMMITTED fixture, the working tree and the
# published contract have diverged and the run must not silently pass.
# `git diff` rather than `git status --porcelain`: the latter also reports
# untracked files, which would fail the very first run before the fixture has
# ever been committed.
Push-Location $repoRoot
git diff --quiet -- spec/canon-conformance.json spec/canon-conformance.csv spec/expr-conformance.json
$drifted = ($LASTEXITCODE -ne 0)
Pop-Location
if ($drifted) {
    Write-Host 'CONFORMANCE FIXTURE DRIFT: regenerating changed the committed fixture.' -ForegroundColor Red
    Write-Host 'Changing an existing expectation is a KCF version bump, not an edit.' -ForegroundColor Red
    $failed++
}

Write-Host "`n########## 2/5  database suite ##########" -ForegroundColor Magenta
if ($Recreate) {
    & (Join-Path $PSScriptRoot 'db-migrate.ps1') -Recreate
} else {
    & (Join-Path $PSScriptRoot 'db-migrate.ps1')
}
if ($LASTEXITCODE -ne 0) { $failed++ }

& (Join-Path $PSScriptRoot 'db-test.ps1')
if ($LASTEXITCODE -ne 0) { $failed++ }

Write-Host "`n########## 3/5  .NET suite ##########" -ForegroundColor Magenta
Push-Location $repoRoot
dotnet test --nologo -v q
if ($LASTEXITCODE -ne 0) { $failed++ }
dotnet build src/Keel.Cli --nologo -v q
if ($LASTEXITCODE -ne 0) { $failed++ }
Pop-Location

Write-Host "`n########## 3b/5  Dart suite ##########" -ForegroundColor Magenta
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

Write-Host "`n########## 4/5  audit CLI end-to-end ##########" -ForegroundColor Magenta
& (Join-Path $PSScriptRoot 'cli-e2e.ps1')
if ($LASTEXITCODE -ne 0) { $failed++ }

Write-Host "`n########## 5/5  config-as-code end-to-end ##########" -ForegroundColor Magenta
& (Join-Path $PSScriptRoot 'config-e2e.ps1')
if ($LASTEXITCODE -ne 0) { $failed++ }

Write-Host ''
if ($failed -gt 0) {
    Write-Host "$failed suite(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host 'ALL SUITES PASSED' -ForegroundColor Green
