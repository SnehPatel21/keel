# Keel

Industrial operations logbook: shift handover, operator rounds, and structured
data capture for continuous-process plants — with records an inspector accepts.

Beachhead vertical: chemical / oil & gas / refining.
Targets: multi-tenant cloud SaaS **and** single-VM on-premise, same codebase.

The full product and engineering plan lives outside this repo at
`~/.claude/plans/hey-i-want-build-atomic-dawn.md`.

---

## Status

| Build-order item | State |
|---|---|
| 1. Tenancy + RLS, asset/location trees, external_id, users, UoM | **done**, 12/12 acceptance tests passing |
| 2. Audit chain + chainer + checkpoints | **done** (SQL layer), 8 chain + 4 tamper tests passing |
| 2b. `keel verify` CLI + Ed25519 checkpoint signing | not started |
| 3. Canonicalisation + `canon-conformance.json` | not started |
| 4. KeelExpr + `expr-conformance.json` | not started |
| 5–16 | not started |

---

## Prerequisites

| Tool | Version | Notes |
|---|---|---|
| .NET SDK | 10.0.302 | Installed user-scope at `%LOCALAPPDATA%\Microsoft\dotnet`. See below. |
| PostgreSQL | 18.4 | Portable binaries at `D:\Tools\pgsql18`, cluster at `D:\Tools\pgdata18`, **port 5433**. |
| Node.js | 22.x | Frontend, later. |
| Flutter | 3.2x | Mobile, later. |

The machine also has a pre-existing PostgreSQL 17 on port 5432 and .NET 8 in
`C:\Program Files\dotnet`. Neither is touched by this project.

### About the user-scope .NET install

The .NET 10 SDK was installed with Microsoft's `dotnet-install` script because
the development shell is not elevated. Windows composes `PATH` as
`machine + user`, so the machine-wide .NET 8 host wins in a fresh terminal and
`global.json` would fail with "SDK not found".

`scripts/dev-env.ps1` prepends the correct SDK, so the repo is self-consistent
regardless. To fix it permanently, run **once** from an elevated terminal:

```powershell
winget install Microsoft.DotNet.SDK.10
```

---

## Getting started

```powershell
# Start the dev cluster (only needed after a reboot)
D:\Tools\pgsql18\bin\pg_ctl.exe -D D:\Tools\pgdata18 -l D:\Tools\pgdata18\server.log start

# Apply migrations (add -Recreate to rebuild from scratch)
.\scripts\db-migrate.ps1

# Run the SQL acceptance tests
.\scripts\db-test.ps1
```

To work interactively, dot-source the environment first:

```powershell
. .\scripts\dev-env.ps1
```

---

## Repository layout

```
db/migrations/     SQL-first, immutable, checksum-verified migrations
db/tests/          SQL acceptance tests, run as keel_app (never as a superuser)
spec/              Canonicalisation + KeelExpr specs and conformance fixtures
config/            Config-as-Code: templates, parameters, shifts, assets (YAML)
report/            Report templates (HTML/CSS + manifest), golden-file fixtures
src/               .NET solution
scripts/           Dev environment, migration runner, test runner
docs/provenance.md Design provenance — read this before contributing
```

---

## Two rules that are not negotiable

**1. Migrations are immutable once applied.** `db-migrate.ps1` records a SHA-256
of every applied file and refuses to run if an applied file has changed. Add a
new migration instead. (Pre-first-release, recreating the dev database is fine.)

**2. SQL tests run as `keel_app`, never as a superuser.** Superusers bypass row
level security entirely, so a tenant-isolation test that passes as `postgres`
proves nothing. `db-test.ps1` asserts its own identity before running anything.

The migration runner additionally fails the build if **any** table with a
`tenant_id` column lacks RLS enabled, FORCED, and a policy — see
`keel.assert_rls_complete()`. A gap there is a cross-tenant data breach, not a
warning.

Test files named `*_asroot.sql` are the one exception to rule 2: they run as a
superuser because they simulate a hostile privileged operator attacking the
audit trail directly. See `db/tests/0003_audit_tamper_asroot.sql`.

## The audit trail

`keel.audit_event` is append-only. The application role holds INSERT and SELECT
only; UPDATE is permitted solely to write the three chain columns exactly once,
and DELETE is impossible. There is deliberately **no configuration flag to
disable auditing** — the 2025 draft revision of EU GMP Annex 11 states the
audit trail cannot be disabled even by an administrator, so there is nothing
to turn off.

Hashes are not computed inline. Doing so would force every writer to read the
previous row's hash under a lock, serialising all audit writes per tenant.
Instead rows land unchained and `keel.chain_audit_events()` walks them in `seq`
order assigning a **dense** `chain_ordinal`. Density is by construction, so
gaps in the underlying identity column (from rolled-back transactions) never
resemble tampering.

The claim this design supports is 21 CFR 11.10(a) — "the ability to discern
invalid or altered records". **Detection, not prevention.** Grants stop the
application; only the chain catches someone with direct database access. The
tamper tests prove all three cases: content rewrite, deletion, and a forgery
that recomputes its own hash (which surfaces one link later, because every
later event commits to it through `prev_hash`).

Writes must be attributable. If `app.actor_id` is unset the write is refused
rather than recorded anonymously — ALCOA "Attributable" cannot be satisfied
retrospectively, so an unattributable change must not be allowed to exist.

---

## Development database credentials

The dev cluster listens on `localhost` only and uses the password
`keel_dev_only_pw` for `postgres`, `keel_app`, and `keel_ai_readonly`. This is
committed deliberately so the repo is runnable. It must never appear in a
deployed configuration; deployment credentials come from the environment.
