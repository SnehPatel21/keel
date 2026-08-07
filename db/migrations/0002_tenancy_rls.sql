-- =====================================================================
-- 0002  Tenant table + the reusable RLS pattern
-- =====================================================================
-- Every tenant-scoped table gets RLS applied through keel.apply_tenant_rls().
-- Doing this by hand per table guarantees that one day someone forgets
-- FORCE ROW LEVEL SECURITY and opens a silent hole, so it is centralised.
--
-- On-prem installs are single-tenant: one database IS database-per-tenant.
-- The same code path runs; there is simply one row in keel.tenant. Cloud
-- and on-prem never diverge (Plan §5.7).
-- =====================================================================

\set ON_ERROR_STOP on

create table keel.tenant (
    id              uuid        primary key default uuidv7(),
    code            text        not null unique,
    name            text        not null,
    -- Default display timezone. Individual sites override via asset.tz_id.
    default_tz_id   text        not null default 'UTC',
    status          text        not null default 'ACTIVE'
                    check (status in ('ACTIVE','SUSPENDED','CLOSED')),
    -- Retention floor in years. The retention engine may extend but never
    -- shorten this (21 CFR 11.10(c), 211.180).
    retention_years smallint    not null default 7 check (retention_years >= 1),
    created_at      timestamptz not null default now(),
    created_by      uuid,
    -- Tenants are never deleted. Closing preserves the records.
    closed_at       timestamptz,
    closed_reason   text,
    constraint tenant_closed_needs_reason
        check ((closed_at is null) = (closed_reason is null))
);

comment on table keel.tenant is
  'One row per customer (cloud) or exactly one row (on-prem). Never deleted.';

-- keel.tenant itself is NOT tenant-scoped by RLS: a request must be able to
-- resolve its own tenant row. It is readable only, and only for the current
-- tenant, via an explicit policy.
alter table keel.tenant enable row level security;
alter table keel.tenant force row level security;

create policy tenant_self_read on keel.tenant
    for select
    using (id = keel.current_tenant_id_or_null());

grant select on keel.tenant to keel_app, keel_ai_readonly;

-- ---------------------------------------------------------------------
-- The reusable RLS applicator.
--
-- FORCE is the important half: without it, the table OWNER bypasses RLS,
-- which means anything running as the migrator (including a careless
-- maintenance script) silently sees every tenant.
-- ---------------------------------------------------------------------
create or replace function keel.apply_tenant_rls(p_table text)
returns void
language plpgsql
as $$
begin
    execute format('alter table keel.%I enable row level security', p_table);
    execute format('alter table keel.%I force  row level security', p_table);

    execute format($f$
        create policy %I on keel.%I
            using       (tenant_id = keel.current_tenant_id_or_null())
            with check  (tenant_id = keel.current_tenant_id_or_null())
    $f$, p_table || '_tenant_isolation', p_table);
end
$$;

comment on function keel.apply_tenant_rls(text) is
  'Enables AND forces RLS with the standard tenant_id policy. '
  'Use for every tenant-scoped table; never hand-roll the policy.';

-- ---------------------------------------------------------------------
-- Guard: fail the build if any tenant-scoped table is missing RLS.
-- Called by the migration runner after the final migration, and asserted
-- again in the test suite. A missing policy is a data breach, not a bug.
-- ---------------------------------------------------------------------
create or replace function keel.assert_rls_complete()
returns table (table_name text, problem text)
language sql
stable
as $$
    select c.relname::text,
           case
             when not c.relrowsecurity  then 'RLS not enabled'
             when not c.relforcerowsecurity then 'RLS not FORCED (owner bypasses)'
             else 'no policy defined'
           end
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    join pg_attribute a on a.attrelid = c.oid
                       and a.attname  = 'tenant_id'
                       and a.attnum   > 0
                       and not a.attisdropped
    where n.nspname = 'keel'
      and c.relkind in ('r','p')
      and ( not c.relrowsecurity
            or not c.relforcerowsecurity
            or not exists (select 1 from pg_policy p where p.polrelid = c.oid) );
$$;

comment on function keel.assert_rls_complete() is
  'Returns one row per tenant-scoped table that is not fully protected. '
  'Empty result = pass. Wired into the migration runner and the test suite.';
