# Dot-source this to work on Keel:   . .\scripts\dev-env.ps1
#
# Why this exists: the .NET 10 SDK is installed user-scope at
# %LOCALAPPDATA%\Microsoft\dotnet because this machine's shell is not
# elevated. Windows composes PATH as (machine + user), so the machine-wide
# .NET 8 host in C:\Program Files\dotnet would otherwise win and global.json
# would fail with "SDK not found". Prepending here makes the repo
# self-consistent regardless of machine state.
#
# To make it permanent instead, run ONCE from an elevated terminal:
#     winget install Microsoft.DotNet.SDK.10
# ...then this script becomes a no-op.

# Deliberately does NOT set $ErrorActionPreference. This script is dot-sourced,
# so any preference it sets would leak into and override the caller's scope.

$DotnetRoot = Join-Path $env:LOCALAPPDATA 'Microsoft\dotnet'
$PgBin      = 'D:\Tools\pgsql18\bin'
$PgData     = 'D:\Tools\pgdata18'

if (Test-Path $DotnetRoot) {
    $env:PATH        = "$DotnetRoot;$env:PATH"
    $env:DOTNET_ROOT = $DotnetRoot
}
if (Test-Path $PgBin) {
    $env:PATH = "$PgBin;$env:PATH"
}

$env:DOTNET_CLI_TELEMETRY_OPTOUT       = '1'
$env:DOTNET_NOLOGO                     = '1'
$env:DOTNET_SKIP_FIRST_TIME_EXPERIENCE = '1'

# Dev database. Port 5433 so the pre-existing PostgreSQL 17 on 5432 is
# untouched. These credentials are local-only and the cluster listens on
# localhost exclusively; they are not secrets and must never appear in a
# deployed configuration.
$env:PGHOST     = 'localhost'
$env:PGPORT     = '5433'
$env:PGUSER     = 'postgres'
$env:PGPASSWORD = 'keel_dev_only_pw'
$env:PGDATABASE = 'keel_dev'
$env:KEEL_PGDATA = $PgData

# The dev cluster is started with pg_ctl, not registered as a Windows service
# (that needs elevation), so it does not survive a shell session ending. Rather
# than have every script fail with a confusing "connection refused", check and
# start it here. pg_isready is a few milliseconds.
if (Test-Path $PgBin) {
    & "$PgBin\pg_isready.exe" -h localhost -p 5433 -q 2>$null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "PostgreSQL 18 is not running on 5433 - starting it..." -ForegroundColor Yellow
        & "$PgBin\pg_ctl.exe" -D $PgData -l (Join-Path $PgData 'server.log') -w start | Out-Null
        & "$PgBin\pg_isready.exe" -h localhost -p 5433 -q 2>$null
        if ($LASTEXITCODE -ne 0) {
            throw "Could not start PostgreSQL 18. See $PgData\server.log"
        }
    }
}

Write-Host "Keel dev environment ready" -ForegroundColor Green
Write-Host ("  dotnet   : " + (& dotnet --version)) -ForegroundColor DarkGray
Write-Host ("  postgres : " + ((& psql --version) -replace 'psql \(PostgreSQL\) ','')) -ForegroundColor DarkGray
Write-Host ("  database : {0}:{1}/{2}" -f $env:PGHOST, $env:PGPORT, $env:PGDATABASE) -ForegroundColor DarkGray
