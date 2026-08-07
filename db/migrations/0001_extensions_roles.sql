-- =====================================================================
-- 0001  Extensions, roles, schema, migration ledger
-- =====================================================================
-- Build-order item 1 (foundation).
--
-- Design notes that are load-bearing for compliance:
--   * keel_app is NOBYPASSRLS. Even a bug in application code cannot
--     read across tenants.
--   * keel_app gets INSERT + SELECT on keel.audit_event and nothing else.
--     UPDATE/DELETE are revoked at the grant level AND blocked by trigger
--     (0006). Two independent mechanisms, because 21 CFR 11.10(e) requires
--     that record changes cannot obscure previously recorded information.
--   * keel_ai_readonly exists from day one so the AI layer can never be
--     wired to a writable connection by accident (Part II §F.2).
-- =====================================================================

\set ON_ERROR_STOP on

create extension if not exists ltree;       -- asset / location materialised paths
create extension if not exists btree_gist;  -- required for temporal PK WITHOUT OVERLAPS
create extension if not exists pgcrypto;    -- digest() for the audit hash chain
create extension if not exists pg_trgm;     -- fuzzy asset/parameter name lookup

create schema if not exists keel;

-- ---------------------------------------------------------------------
-- Migration ledger. Applied migrations are never updated or deleted.
-- ---------------------------------------------------------------------
create table if not exists keel.schema_migration (
    filename      text        primary key,
    checksum      bytea       not null,
    applied_at    timestamptz not null default now(),
    applied_by    text        not null default current_user,
    duration_ms   integer
);

comment on table keel.schema_migration is
  'Append-only ledger of applied migrations. Part of the validation evidence package: '
  'proves which schema version produced any given record.';

-- ---------------------------------------------------------------------
-- Roles
-- ---------------------------------------------------------------------
do $$
begin
    if not exists (select 1 from pg_roles where rolname = 'keel_app') then
        create role keel_app login password 'keel_dev_only_pw' nobypassrls;
    else
        alter role keel_app nobypassrls;
    end if;

    if not exists (select 1 from pg_roles where rolname = 'keel_ai_readonly') then
        create role keel_ai_readonly login password 'keel_dev_only_pw' nobypassrls;
    else
        alter role keel_ai_readonly nobypassrls;
    end if;
end
$$;

-- The AI role can never hold a lock or run away with a query (Part II §F.2).
alter role keel_ai_readonly set statement_timeout = '10s';
alter role keel_ai_readonly set idle_in_transaction_session_timeout = '15s';
alter role keel_ai_readonly set default_transaction_read_only = on;

grant usage on schema keel to keel_app, keel_ai_readonly;

-- Default grants for objects created later by the migrator.
alter default privileges in schema keel
    grant select, insert, update, delete on tables to keel_app;
alter default privileges in schema keel
    grant select on tables to keel_ai_readonly;
alter default privileges in schema keel
    grant usage, select on sequences to keel_app;

-- ---------------------------------------------------------------------
-- Tenant context.
--
-- MUST be set with SET LOCAL inside a transaction. Using a session-level
-- GUC with a connection pool is the classic cross-tenant leak: the value
-- survives the connection being handed to another tenant's request.
-- current_tenant_id() therefore raises rather than returning NULL, so a
-- missing SET LOCAL fails loudly instead of silently returning no rows.
-- ---------------------------------------------------------------------
create or replace function keel.current_tenant_id()
returns uuid
language plpgsql
stable
as $$
declare
    v text;
begin
    v := current_setting('app.tenant_id', true);
    if v is null or v = '' then
        raise exception
            'app.tenant_id is not set. Every query must run inside a transaction '
            'that has executed: SET LOCAL app.tenant_id = ''<uuid>''.'
            using errcode = 'insufficient_privilege';
    end if;
    return v::uuid;
end
$$;

-- Same, but tolerant: used by RLS policies where a NULL must mean
-- "match nothing" rather than an exception (e.g. during migrations).
create or replace function keel.current_tenant_id_or_null()
returns uuid
language sql
stable
as $$
    select nullif(current_setting('app.tenant_id', true), '')::uuid
$$;

create or replace function keel.current_actor_id()
returns uuid
language sql
stable
as $$
    select nullif(current_setting('app.actor_id', true), '')::uuid
$$;

comment on function keel.current_tenant_id() is
  'Raises if app.tenant_id is unset. Fail loud, never fail silent.';
