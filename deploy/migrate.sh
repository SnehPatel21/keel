#!/bin/sh
# Applies pending migrations, on Linux, with the same guarantees as
# scripts/db-migrate.ps1 on the development machine.
#
# Those guarantees are the point, so they are restated here rather than
# assumed:
#
#   1. Every applied file is recorded with the SHA-256 of its contents.
#   2. If an already-applied file has since changed, this REFUSES to run.
#      Applied migrations are immutable; a change is a new migration. Without
#      this, a production schema can silently diverge from what the repository
#      claims it is, and no amount of testing afterwards can detect it.
#   3. Each file runs inside one transaction. A migration either lands whole
#      or not at all.
#
# It is deliberately a plain shell script over psql. A migration runner that
# needs the application's runtime cannot fix a database the application will
# not start against.

set -eu

MIGRATIONS=/migrations

echo "Keel migrations -> ${PGDATABASE} on ${PGHOST}"

psql -v ON_ERROR_STOP=1 -q <<'SQL'
create schema if not exists keel;
create table if not exists keel.schema_migration (
    filename    text        primary key,
    checksum    text        not null,
    applied_at  timestamptz not null default now(),
    duration_ms integer
);
SQL

pending=0
for path in "$MIGRATIONS"/*.sql; do
    file=$(basename "$path")
    sum=$(sha256sum "$path" | cut -d' ' -f1)

    recorded=$(psql -tAq -c \
        "select checksum from keel.schema_migration where filename = '$file';")

    if [ -n "$recorded" ]; then
        if [ "$recorded" != "$sum" ]; then
            echo "REFUSING TO RUN." >&2
            echo "  $file has already been applied, but its contents have changed." >&2
            echo "  applied: $recorded" >&2
            echo "  current: $sum" >&2
            echo "  Applied migrations are immutable. Add a new migration instead." >&2
            exit 1
        fi
        continue
    fi

    printf 'applying %s ... ' "$file"
    start=$(date +%s%3N 2>/dev/null || echo 0)

    # ON_ERROR_STOP plus the surrounding transaction: a failure rolls the whole
    # file back and stops the run, rather than leaving half a migration behind
    # and carrying on into the next one.
    psql -v ON_ERROR_STOP=1 -q --single-transaction -f "$path"

    end=$(date +%s%3N 2>/dev/null || echo 0)
    ms=$((end - start))

    psql -v ON_ERROR_STOP=1 -q -c \
        "insert into keel.schema_migration (filename, checksum, duration_ms)
         values ('$file', '$sum', $ms);"

    echo "ok (${ms} ms)"
    pending=$((pending + 1))
done

if [ "$pending" -eq 0 ]; then
    echo "Database is up to date."
fi

# ---------------------------------------------------------------------------
# The application role's password.
#
# Migration 0001 creates keel_app with a development password, because a
# migration that is checked into a repository cannot contain a real one. This
# sets the deployed password from the environment, every time, so rotating it
# is a redeploy and not a manual step somebody forgets.
# ---------------------------------------------------------------------------
#
# :'pw' is psql's own interpolation, which emits a correctly quoted literal.
# Building the statement in the shell instead would put the password on a
# command line, where `ps` can read it.
psql -v ON_ERROR_STOP=1 -q -v pw="$KEEL_APP_PASSWORD" <<'SQL'
alter role keel_app         password :'pw';
alter role keel_ai_readonly password :'pw';
SQL

# ---------------------------------------------------------------------------
# The invariants. These are assertions, not reports: if one fails the deploy
# fails, because each of them has already been a real bug once.
# ---------------------------------------------------------------------------
echo "checking invariants..."
psql -v ON_ERROR_STOP=1 -q <<'SQL'
do $$
declare n integer;
begin
    -- Row-level security on every tenant-scoped table. A table that carries
    -- tenant_id and is not FORCEd is a cross-tenant leak waiting for its first
    -- query.
    select count(*) into n
      from information_schema.columns c
      join pg_class t on t.relname = c.table_name
      join pg_namespace ns on ns.oid = t.relnamespace and ns.nspname = 'keel'
     where c.table_schema = 'keel' and c.column_name = 'tenant_id'
       and t.relkind = 'r'
       and (not t.relrowsecurity or not t.relforcerowsecurity);
    if n > 0 then
        raise exception 'RLS invariant failed: % tenant-scoped table(s) are not forced', n;
    end if;

    -- Views run with the CALLER's rights. Without security_invoker a view
    -- executes as its owner, and its owner bypasses RLS. This exact defect
    -- once put one tenant's records inside another tenant's signed export.
    select count(*) into n
      from pg_class c join pg_namespace ns on ns.oid = c.relnamespace
     where ns.nspname = 'keel' and c.relkind = 'v'
       and coalesce((select option_value from pg_options_to_table(c.reloptions)
                      where option_name = 'security_invoker'), 'false') <> 'true';
    if n > 0 then
        raise exception 'View invariant failed: % view(s) run with owner rights', n;
    end if;
end $$;
SQL

echo "Migrations complete."
