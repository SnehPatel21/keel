# Applies db\migrations\*.sql in filename order, exactly once each.
#
# Deliberately SQL-first rather than EF Core migrations. A regulated
# customer's validation package must contain a human-reviewable statement of
# what the schema is; generated C# migration classes are not that. EF Core is
# used for querying only.
#
# Checksums are recorded so an already-applied file that later changes is a
# hard error, not a silent divergence.
#
# NOTE on Windows PowerShell 5.1: never use `2>&1` on a native exe here. 5.1
# wraps each stderr line in an ErrorRecord (NativeCommandError) and sets $?
# to $false even when the process exits 0. All psql calls therefore route
# stderr to a temp file and gate strictly on $LASTEXITCODE.

[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$Recreate   # drop and recreate keel_dev first (dev only)
)

. (Join-Path $PSScriptRoot 'dev-env.ps1')
# Set AFTER dot-sourcing: a dot-sourced script shares this scope and could
# otherwise overwrite the preference we rely on.
$ErrorActionPreference = 'Continue'

$repoRoot     = Split-Path $PSScriptRoot -Parent
$migrationDir = Join-Path $repoRoot 'db\migrations'
$psqlBase     = @('-h', $env:PGHOST, '-p', $env:PGPORT, '-U', $env:PGUSER,
                  '-v', 'ON_ERROR_STOP=1', '-X', '-q')

function Invoke-Psql {
    <#
      Runs psql and throws on non-zero exit.
      stderr is intentionally NOT redirected: in Windows PowerShell 5.1 any
      redirection of a native command's stderr raises NativeCommandError,
      which is indistinguishable from a real failure. Letting it flow to the
      console and gating on $LASTEXITCODE is the only reliable pattern here.
    #>
    param(
        [string]   $Database,
        [string[]] $ExtraArgs,
        [switch]   $AllowFailure
    )
    $out  = & psql @psqlBase -d $Database @ExtraArgs
    $code = $LASTEXITCODE
    if ($code -ne 0 -and -not $AllowFailure) {
        throw "psql failed (exit $code) - see error output above"
    }
    return [pscustomobject]@{ ExitCode = $code; Output = $out }
}

    if ($Recreate) {
        Write-Host "Recreating database $($env:PGDATABASE)..." -ForegroundColor Yellow
        Invoke-Psql -Database 'postgres' -ExtraArgs @(
            '-c', ("select pg_terminate_backend(pid) from pg_stat_activity " +
                   "where datname = '$($env:PGDATABASE)' and pid <> pg_backend_pid();")
            '-c', "drop database if exists $($env:PGDATABASE);"
            '-c', "create database $($env:PGDATABASE) encoding 'UTF8';"
        ) | Out-Null
    }

    # Which migrations are already applied? A missing ledger means a fresh
    # database, which is an expected state and must not look like an error --
    # hence to_regclass rather than querying the table and catching a failure.
    $applied = @{}
    $exists = (Invoke-Psql -Database $env:PGDATABASE -ExtraArgs @(
        '-t', '-A', '-c', "select to_regclass('keel.schema_migration') is not null"
    )).Output | Where-Object { "$_" -match '\S' } | Select-Object -First 1

    if ("$exists".Trim() -eq 't') {
        $probe = Invoke-Psql -Database $env:PGDATABASE -ExtraArgs @(
            '-t', '-A', '-F', '|',
            '-c', "select filename, encode(checksum,'hex') from keel.schema_migration"
        )
        foreach ($line in $probe.Output) {
            if ("$line" -match '\S') {
                $parts = "$line" -split '\|'
                $applied[$parts[0]] = $parts[1]
            }
        }
    }

    $files = Get-ChildItem $migrationDir -Filter '*.sql' | Sort-Object Name
    if (-not $files) { throw "No migrations found in $migrationDir" }

    $sha     = [System.Security.Cryptography.SHA256]::Create()
    $pending = @()

    foreach ($f in $files) {
        $bytes    = [IO.File]::ReadAllBytes($f.FullName)
        $checksum = ($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join ''

        if ($applied.ContainsKey($f.Name)) {
            if ($applied[$f.Name] -ne $checksum) {
                # The concatenation needs its OWN parentheses: -f binds tighter
                # than +, so without them the format applies only to the last
                # fragment -- which has no placeholders -- and the error comes
                # out saying "Migration {0} has changed" without naming it.
                throw (("Migration {0} has already been applied but its contents have changed.`n" +
                        "  applied checksum : {1}`n  current checksum : {2}`n" +
                        "Applied migrations are immutable. Add a new migration instead.") `
                       -f $f.Name, $applied[$f.Name], $checksum)
            }
            Write-Host ("  = {0}" -f $f.Name) -ForegroundColor DarkGray
        } else {
            $pending += [pscustomobject]@{ File = $f; Checksum = $checksum }
        }
    }

    if (-not $pending) {
        Write-Host "Database is up to date." -ForegroundColor Green
    } else {
        Write-Host ("{0} migration(s) pending:" -f $pending.Count) -ForegroundColor Cyan
        $pending | ForEach-Object { Write-Host ("  + {0}" -f $_.File.Name) -ForegroundColor Cyan }

        if ($DryRun) {
            Write-Host "Dry run - nothing applied." -ForegroundColor Yellow
            return
        }

        foreach ($p in $pending) {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            Write-Host ("Applying {0}..." -f $p.File.Name) -NoNewline
            # Single transaction: a migration either fully applies or leaves no trace.
            Invoke-Psql -Database $env:PGDATABASE `
                        -ExtraArgs @('--single-transaction', '-f', $p.File.FullName) | Out-Null
            $sw.Stop()

            Invoke-Psql -Database $env:PGDATABASE -ExtraArgs @(
                '-c', ("insert into keel.schema_migration (filename, checksum, duration_ms) " +
                       "values ('{0}', decode('{1}','hex'), {2});" `
                       -f $p.File.Name, $p.Checksum, [int]$sw.ElapsedMilliseconds)
            ) | Out-Null
            Write-Host (" ok ({0} ms)" -f [int]$sw.ElapsedMilliseconds) -ForegroundColor Green
        }
    }

    # -----------------------------------------------------------------
    # Post-migration invariant: every tenant-scoped table must have RLS
    # enabled, FORCED, and a policy. A gap is a cross-tenant data breach,
    # so it fails the migration rather than warning.
    # -----------------------------------------------------------------
    $rls  = Invoke-Psql -Database $env:PGDATABASE -ExtraArgs @(
        '-t', '-A', '-F', '|', '-c', 'select table_name, problem from keel.assert_rls_complete();'
    )
    $bad = @($rls.Output | Where-Object { "$_" -match '\S' })
    if ($bad.Count -gt 0) {
        Write-Host "`nRLS INVARIANT VIOLATED:" -ForegroundColor Red
        $bad | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
        throw "One or more tenant-scoped tables are not fully protected by RLS."
    }
    Write-Host "RLS invariant: all tenant-scoped tables enabled + forced + policied." -ForegroundColor Green

    # -----------------------------------------------------------------
    # The other half of the same invariant. A view executes as its OWNER
    # unless security_invoker is set, and the owner here is a superuser --
    # who bypasses RLS unconditionally. Correct policies on every base table
    # count for nothing if a view reads around them. See migration 0017.
    # -----------------------------------------------------------------
    $views = Invoke-Psql -Database $env:PGDATABASE -ExtraArgs @(
        '-t', '-A', '-F', '|', '-c', 'select relation, problem from keel.assert_view_security();'
    )
    $badViews = @($views.Output | Where-Object { "$_" -match '\S' })
    if ($badViews.Count -gt 0) {
        Write-Host "`nVIEW SECURITY INVARIANT VIOLATED:" -ForegroundColor Red
        $badViews | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
        throw "One or more views would bypass row-level security."
    }
    Write-Host "View invariant: every view runs with the caller's rights (security_invoker)." -ForegroundColor Green

    # -----------------------------------------------------------------
    # The AI role must be unable to write, unable to bypass RLS, and
    # unable to hold a connection open. A grant added carelessly to a new
    # table is how that stops being true, so it is checked every migration
    # rather than assumed from migration 0001. See 0024.
    # -----------------------------------------------------------------
    $ai = Invoke-Psql -Database $env:PGDATABASE -ExtraArgs @(
        '-t', '-A', '-F', '|', '-c', 'select problem, detail from keel.assert_ai_role_readonly();'
    )
    $badAi = @($ai.Output | Where-Object { "$_" -match '\S' })
    if ($badAi.Count -gt 0) {
        Write-Host "`nAI ROLE INVARIANT VIOLATED:" -ForegroundColor Red
        $badAi | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
        throw "The AI role can do something it must not."
    }
    Write-Host "AI role invariant: read-only, NOBYPASSRLS, timed out." -ForegroundColor Green

