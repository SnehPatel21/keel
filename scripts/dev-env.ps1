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
function Test-KeelPostgres {
    param([int]$Attempts = 5, [int]$DelayMs = 400)
    # A single pg_isready is not evidence the server is down. It returns
    # non-zero for a server that is merely starting, briefly out of
    # connection slots, or mid-checkpoint -- and treating that as "down"
    # sends the caller into the start path below, which is far worse than
    # waiting two seconds. Retry before concluding anything.
    for ($i = 0; $i -lt $Attempts; $i++) {
        & "$PgBin\pg_isready.exe" -h localhost -p 5433 -q 2>$null
        if ($LASTEXITCODE -eq 0) { return $true }
        if ($i -lt $Attempts - 1) { Start-Sleep -Milliseconds $DelayMs }
    }
    return $false
}

if (Test-Path $PgBin) {
    if (-not (Test-KeelPostgres)) {
        # Never start a second postmaster over a live data directory. pg_ctl
        # will say "another server might be running; trying to start server
        # anyway" and then block until its timeout -- which is how a stale
        # readiness probe turns into a seven-minute stall, and how a genuinely
        # concurrent start could corrupt the cluster.
        & "$PgBin\pg_ctl.exe" -D $PgData status *> $null
        $alreadyRunning = ($LASTEXITCODE -eq 0)

        # Third opinion, and the only one that is not a proxy: open an actual
        # connection. Both checks above have now been seen to say "down" for a
        # server that was serving queries at that moment -- pg_isready under
        # load, and pg_ctl status for reasons that were never pinned down. A
        # connection either works or it does not, so when it works the answer
        # is settled regardless of what the other two claimed.
        if (-not $alreadyRunning) {
            $env:PGPASSWORD = 'postgres'
            & "$PgBin\psql.exe" -h localhost -p 5433 -U postgres -d postgres `
                                -X -q -t -A -c 'select 1' *> $null
            if ($LASTEXITCODE -eq 0) {
                Write-Host "PostgreSQL is up (the readiness probes disagreed; a connection settled it)." `
                           -ForegroundColor DarkGray
                $alreadyRunning = $true
                $script:PgConfirmedUp = $true
            }
        }

        if ($script:PgConfirmedUp) {
            # Nothing to do. Carry on.
        }
        elseif ($alreadyRunning) {
            throw ("A PostgreSQL server is running on $PgData but is not accepting " +
                   "connections on 5433. Do NOT start another. Check $PgData\server.log, " +
                   "then: & '$PgBin\pg_ctl.exe' -D '$PgData' restart")
        }
        else {
            Write-Host "PostgreSQL 18 is not running on 5433 - starting it..." -ForegroundColor Yellow
            & "$PgBin\pg_ctl.exe" -D $PgData -l (Join-Path $PgData 'server.log') `
                                  -w -t 30 start | Out-Null
            if (-not (Test-KeelPostgres -Attempts 10)) {
                throw "Could not start PostgreSQL 18. See $PgData\server.log"
            }
        }
    }
}

Write-Host "Keel dev environment ready" -ForegroundColor Green
Write-Host ("  dotnet   : " + (& dotnet --version)) -ForegroundColor DarkGray
Write-Host ("  postgres : " + ((& psql --version) -replace 'psql \(PostgreSQL\) ','')) -ForegroundColor DarkGray
Write-Host ("  database : {0}:{1}/{2}" -f $env:PGHOST, $env:PGPORT, $env:PGDATABASE) -ForegroundColor DarkGray
