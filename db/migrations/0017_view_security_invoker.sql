-- =====================================================================
-- 0017  Views must not bypass row-level security
-- =====================================================================
-- DEFECT THIS FIXES, stated plainly: every view in the keel schema was
-- returning EVERY TENANT'S ROWS to any caller.
--
-- A PostgreSQL view executes with the privileges of its OWNER unless it is
-- created with security_invoker = true. These views are owned by the
-- migration role, which is a superuser, and a superuser bypasses row-level
-- security unconditionally -- FORCE ROW LEVEL SECURITY constrains the table
-- owner, but nothing constrains a superuser. So although every base table
-- carries a correct tenant policy, reading the same data through a view
-- silently ignored it.
--
-- Found by the Inspection Export end-to-end test, which exported one
-- tenant's bundle and got another tenant's signed audit checkpoints in it.
-- The export queries were correct; they relied on RLS, and RLS was not there.
--
-- This is the single most dangerous shape of bug in a multi-tenant regulated
-- system, so the fix is not just "set the flag on these six" -- it is an
-- assertion that fails the test suite the moment a seventh view is added
-- without it. A rule nobody can forget beats a rule everybody must remember.
-- =====================================================================

\set ON_ERROR_STOP on

do $$
declare
    v record;
begin
    for v in
        select c.relname
          from pg_class c
          join pg_namespace n on n.oid = c.relnamespace
         where n.nspname = 'keel' and c.relkind = 'v'
    loop
        execute format('alter view keel.%I set (security_invoker = true)', v.relname);
        raise notice 'security_invoker set on keel.%', v.relname;
    end loop;
end $$;

-- ---------------------------------------------------------------------
-- The guard. Returns one row per offending relation; empty means correct.
--
-- Materialized views are reported separately and always: they cannot take
-- security_invoker at all, they run as their owner, and their contents are
-- computed once for everybody. A materialized view over a tenant-scoped
-- table is therefore a cross-tenant leak by construction, and must be
-- partitioned by tenant or replaced with a plain view.
-- ---------------------------------------------------------------------
create or replace function keel.assert_view_security()
returns table (relation text, relkind text, problem text)
language sql
stable
as $$
    select 'keel.' || c.relname,
           'view',
           'view does not set security_invoker=true, so it runs with its '
           'owner''s rights and bypasses row-level security'
      from pg_class c
      join pg_namespace n on n.oid = c.relnamespace
     where n.nspname = 'keel'
       and c.relkind = 'v'
       and coalesce((select option_value
                       from pg_options_to_table(c.reloptions)
                      where option_name = 'security_invoker'), 'false') <> 'true'

    union all

    select 'keel.' || c.relname,
           'materialized view',
           'materialized views cannot enforce row-level security; this one '
           'must be scoped per tenant or converted to a plain view'
      from pg_class c
      join pg_namespace n on n.oid = c.relnamespace
     where n.nspname = 'keel'
       and c.relkind = 'm'

     order by 1;
$$;

comment on function keel.assert_view_security() is
  'Returns a row per view that would bypass row-level security. The database '
  'test suite fails if this returns anything. See migration 0017.';

grant execute on function keel.assert_view_security() to keel_app;

-- ---------------------------------------------------------------------
-- Correct a stale note left on the audit digest.
--
-- 0006 recorded that the digest could not yet be reproduced outside
-- PostgreSQL because old_val/new_val were rendered with jsonb::text. 0008
-- rebound it to KCF precisely to remove that obstacle, and the offline
-- verifier (Keel.Export.AuditDigest) now recomputes the whole chain from an
-- Inspection Export with no database. The comment outlived the limitation.
-- ---------------------------------------------------------------------
comment on function keel.audit_digest_input(keel.audit_event) is
  'The exact bytes an audit event hash commits to. Fields joined with U+001E, '
  'jsonb columns rendered through keel.kcf(). Reproduced independently by '
  'Keel.Export.AuditDigest so an Inspection Export can be verified offline; '
  'the two are cross-checked end to end by scripts/export-e2e.ps1.';
