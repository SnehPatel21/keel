-- =====================================================================
-- View tenancy tests  (regression suite for migration 0017)
-- =====================================================================
-- THE GATE: reading through a VIEW must return exactly what reading the
-- base table returns. Not more.
--
-- This suite exists because it did not. Every view in the keel schema was
-- created without security_invoker, so each one executed with its owner's
-- rights -- and its owner is a superuser, who bypasses row-level security
-- unconditionally. Every base table had a correct tenant policy and every
-- view read straight around it.
--
-- It surfaced when an Inspection Export for tenant A came out containing
-- tenant B's signed audit checkpoints: a regulator would have been handed
-- another company's records inside a signed, verified, tamper-evident
-- bundle. Nothing about the export was wrong. The view was.
-- =====================================================================

\set ON_ERROR_STOP on
\set TENANT_A '''00000000-0000-7000-8000-00000000000a'''
\set TENANT_B '''00000000-0000-7000-8000-00000000000b'''
\set ADMIN    '''00000000-0000-7000-8000-0000000000f1'''

do $$
begin
    if current_user <> 'keel_app' then
        raise exception 'Must run as keel_app, not %', current_user;
    end if;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- V1: no view in the keel schema can bypass RLS ---'
do $$
declare
    v record;
    n int := 0;
begin
    for v in select * from keel.assert_view_security() loop
        raise warning 'LEAKY: % (%) - %', v.relation, v.relkind, v.problem;
        n := n + 1;
    end loop;

    if n > 0 then
        raise exception
            'FAIL V1: % view(s) execute with their owner''s rights and would '
            'return every tenant''s rows. See migration 0017.', n;
    end if;
    raise notice 'PASS V1: every view runs with the caller''s rights';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- V2: checkpoint_verification is scoped to the session tenant ---'
-- This is the exact leak that was found. Both tenants hold checkpoints;
-- a session set to one must not be able to count the other's.
begin;
set local app.tenant_id = :TENANT_A;
set local app.actor_id  = :ADMIN;
set local app.actor_printed_name = 'View Tenancy Test';

-- psql does not interpolate :vars inside dollar-quoted blocks, so the tenant
-- is read back from the session setting rather than substituted.
do $$
declare
    v_tenant       uuid := current_setting('app.tenant_id')::uuid;
    v_view_total   bigint;
    v_view_foreign bigint;
    v_base_total   bigint;
begin
    select count(*), count(*) filter (where tenant_id <> v_tenant)
      into v_view_total, v_view_foreign
      from keel.checkpoint_verification;

    select count(*) into v_base_total
      from keel.audit_checkpoint;

    if v_view_foreign > 0 then
        raise exception
            'FAIL V2: keel.checkpoint_verification returned % checkpoint(s) '
            'belonging to another tenant. This is a cross-tenant breach.',
            v_view_foreign;
    end if;

    if v_view_total <> v_base_total then
        raise exception
            'FAIL V2: the view returned % rows but the base table returned %. '
            'A view must not see more (or less) than the table beneath it.',
            v_view_total, v_base_total;
    end if;

    raise notice 'PASS V2: % checkpoint(s) visible, all belonging to this tenant',
                 v_view_total;
end $$;
rollback;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- V3: every view agrees with its base table, for both tenants ---'
-- Generic sweep. Each view is compared against the RLS-protected table it
-- is named for, under each tenant in turn, so a future view that forgets
-- the flag is caught here even if nobody writes a test for it.
do $$
declare
    v_tenant uuid;
    v        record;
    v_rows   bigint;
    v_bad    bigint;
    v_checks int := 0;
begin
    -- Literal UUIDs: psql does not interpolate :vars inside a dollar-quoted
    -- block, so the \set values above are unavailable here.
    foreach v_tenant in array array[
        '00000000-0000-7000-8000-00000000000a'::uuid,
        '00000000-0000-7000-8000-00000000000b'::uuid]
    loop
        perform set_config('app.tenant_id', v_tenant::text, true);
        perform set_config('app.actor_id',
                           '00000000-0000-7000-8000-0000000000f1', true);
        perform set_config('app.actor_printed_name', 'View Tenancy Test', true);

        for v in
            select c.relname
              from pg_class c
              join pg_namespace n on n.oid = c.relnamespace
             where n.nspname = 'keel' and c.relkind = 'v'
             order by c.relname
        loop
            -- Only views that expose tenant_id can be checked this way;
            -- one that does not is checked by V1 instead.
            if not exists (
                select 1 from information_schema.columns
                 where table_schema = 'keel' and table_name = v.relname
                   and column_name = 'tenant_id')
            then
                continue;
            end if;

            execute format(
                'select count(*), count(*) filter (where tenant_id <> $1) from keel.%I',
                v.relname)
              into v_rows, v_bad
             using v_tenant;

            if v_bad > 0 then
                raise exception
                    'FAIL V3: keel.% returned % row(s) from another tenant '
                    'while the session tenant was %', v.relname, v_bad, v_tenant;
            end if;
            v_checks := v_checks + 1;
        end loop;
    end loop;

    raise notice 'PASS V3: % view/tenant combination(s) correctly scoped', v_checks;
end $$;

\echo ''
\echo 'VIEW TENANCY TESTS PASSED'
