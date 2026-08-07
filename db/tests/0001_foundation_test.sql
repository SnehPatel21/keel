-- =====================================================================
-- Foundation acceptance tests (build-order item 1 gate)
-- =====================================================================
-- Run as keel_app, NOT as a superuser: superusers bypass RLS entirely, so
-- a test that passes as postgres proves nothing about tenant isolation.
--
-- Every assertion raises on failure. A clean run means every invariant the
-- compliance story depends on is enforced by the database, not by hope.
-- =====================================================================

\set ON_ERROR_STOP on

\echo '=== who am I? (must be keel_app) ==='
select current_user, (select rolbypassrls from pg_roles where rolname = current_user) as bypasses_rls;

do $$
begin
    if current_user <> 'keel_app' then
        raise exception 'These tests must run as keel_app, not %', current_user;
    end if;
    if (select rolbypassrls from pg_roles where rolname = current_user) then
        raise exception 'keel_app can bypass RLS - isolation is not enforceable';
    end if;
end $$;

-- ---------------------------------------------------------------------
begin;
\echo ''
\echo '--- T1: current_tenant_id() must RAISE when app.tenant_id is unset ---'
do $$
begin
    perform keel.current_tenant_id();
    raise exception 'FAIL T1: expected an exception when app.tenant_id was unset';
exception
    when insufficient_privilege then
        raise notice 'PASS T1: unset tenant context raised as designed';
end $$;
commit;

-- ---------------------------------------------------------------------
begin;
set local app.tenant_id = '00000000-0000-7000-8000-00000000000a';
set local app.actor_id  = '00000000-0000-7000-8000-0000000000ff';
-- Required from 0007 onward: audit capture refuses unattributable writes.
set local app.actor_printed_name = 'Test Harness';
set local app.actor_role         = 'TEST';

\echo ''
\echo '--- T2: tenant A sees exactly its own tenant row ---'
do $$
declare n int;
begin
    select count(*) into n from keel.tenant;
    if n <> 1 then raise exception 'FAIL T2: expected 1 visible tenant, saw %', n; end if;
    raise notice 'PASS T2: tenant row visibility scoped correctly';
end $$;

\echo ''
\echo '--- T3: asset ltree path is built from the parent chain ---'
insert into keel.asset (id, tenant_id, parent_id, level_role, code, name, tz_id, created_by)
values ('00000000-0000-7000-8000-000000000101','00000000-0000-7000-8000-00000000000a',
        null,'SITE','KND','Kandla Works','Asia/Kolkata','00000000-0000-7000-8000-0000000000ff');

insert into keel.asset (id, tenant_id, parent_id, level_role, code, name, created_by)
values ('00000000-0000-7000-8000-000000000102','00000000-0000-7000-8000-00000000000a',
        '00000000-0000-7000-8000-000000000101','AREA','AREA-BOILER','Boiler House',
        '00000000-0000-7000-8000-0000000000ff');

-- Deliberately skips WORK_CENTER: ISA-88 permits excluding levels.
insert into keel.asset (id, tenant_id, parent_id, level_role, asset_type, code, name, criticality, created_by)
values ('00000000-0000-7000-8000-000000000103','00000000-0000-7000-8000-00000000000a',
        '00000000-0000-7000-8000-000000000102','WORK_UNIT','BOILER','BLR-01','Boiler 1','A',
        '00000000-0000-7000-8000-0000000000ff');

do $$
declare p text;
begin
    select path::text into p from keel.asset where code = 'BLR-01';
    if p <> 'knd.area_boiler.blr_01' then
        raise exception 'FAIL T3: expected knd.area_boiler.blr_01, got %', p;
    end if;
    raise notice 'PASS T3: path = % (level skipping allowed)', p;
end $$;

\echo ''
\echo '--- T4: timezone resolves from the nearest ancestor that declares one ---'
do $$
declare tz text;
begin
    tz := keel.asset_tz('00000000-0000-7000-8000-000000000103');
    if tz <> 'Asia/Kolkata' then
        raise exception 'FAIL T4: expected Asia/Kolkata inherited from SITE, got %', tz;
    end if;
    raise notice 'PASS T4: BLR-01 inherits tz % from its SITE ancestor', tz;
end $$;

\echo ''
\echo '--- T5: moving a subtree re-paths every descendant ---'
insert into keel.asset (id, tenant_id, parent_id, level_role, code, name, created_by)
values ('00000000-0000-7000-8000-000000000104','00000000-0000-7000-8000-00000000000a',
        '00000000-0000-7000-8000-000000000101','AREA','AREA-UTIL','Utilities',
        '00000000-0000-7000-8000-0000000000ff');

update keel.asset
   set parent_id = '00000000-0000-7000-8000-000000000104'
 where id = '00000000-0000-7000-8000-000000000102';

do $$
declare p text;
begin
    select path::text into p from keel.asset where code = 'BLR-01';
    if p <> 'knd.area_util.area_boiler.blr_01' then
        raise exception 'FAIL T5: descendant not re-pathed, got %', p;
    end if;
    raise notice 'PASS T5: descendant re-pathed to %', p;
end $$;

\echo ''
\echo '--- T6: an asset cannot be placed beneath its own subtree ---'
do $$
begin
    update keel.asset
       set parent_id = '00000000-0000-7000-8000-000000000103'   -- BLR-01, a descendant
     where id = '00000000-0000-7000-8000-000000000102';         -- its own ancestor
    raise exception 'FAIL T6: cycle was allowed';
exception
    when others then
        if sqlerrm like 'FAIL T6%' then raise; end if;
        raise notice 'PASS T6: cycle rejected (%)', left(sqlerrm, 60);
end $$;

\echo ''
\echo '--- T7: assets are never deleted ---'
do $$
begin
    delete from keel.asset where code = 'BLR-01';
    raise exception 'FAIL T7: delete was allowed';
exception
    when restrict_violation then
        raise notice 'PASS T7: hard delete blocked';
end $$;

\echo ''
\echo '--- T8: usernames cannot be reassigned to a different person (11.100(a)) ---'
insert into keel.app_user (id, tenant_id, username, printed_name, created_by)
values ('00000000-0000-7000-8000-000000000201','00000000-0000-7000-8000-00000000000a',
        'r.mehta','Rohan Mehta','00000000-0000-7000-8000-0000000000ff');

do $$
begin
    insert into keel.app_user (id, tenant_id, username, printed_name, created_by)
    values ('00000000-0000-7000-8000-000000000202','00000000-0000-7000-8000-00000000000a',
            'r.mehta','Ravi Mehta','00000000-0000-7000-8000-0000000000ff');
    raise exception 'FAIL T8: username reuse was allowed';
exception
    when unique_violation then
        raise notice 'PASS T8: username reuse blocked';
end $$;

\echo ''
\echo '--- T9: asset_location temporal PK rejects overlapping placements ---'
insert into keel.location (id, tenant_id, loc_type, code, name, created_by)
values ('00000000-0000-7000-8000-000000000301','00000000-0000-7000-8000-00000000000a',
        'BUILDING','BLDG-A','Building A','00000000-0000-7000-8000-0000000000ff'),
       ('00000000-0000-7000-8000-000000000302','00000000-0000-7000-8000-00000000000a',
        'BUILDING','BLDG-B','Building B','00000000-0000-7000-8000-0000000000ff');

insert into keel.asset_location (tenant_id, asset_id, location_id, valid_period, recorded_by)
values ('00000000-0000-7000-8000-00000000000a','00000000-0000-7000-8000-000000000103',
        '00000000-0000-7000-8000-000000000301',
        tstzrange('2026-01-01','2026-06-01'),'00000000-0000-7000-8000-0000000000ff');

do $$
begin
    insert into keel.asset_location (tenant_id, asset_id, location_id, valid_period, recorded_by)
    values ('00000000-0000-7000-8000-00000000000a','00000000-0000-7000-8000-000000000103',
            '00000000-0000-7000-8000-000000000302',
            tstzrange('2026-03-01','2026-09-01'),'00000000-0000-7000-8000-0000000000ff');
    raise exception 'FAIL T9: overlapping placement was allowed';
exception
    when exclusion_violation then
        raise notice 'PASS T9: asset cannot be in two places at once';
end $$;

\echo ''
\echo '--- T10: unit conversion is dimension-safe ---'
select keel.seed_default_uoms('00000000-0000-7000-8000-00000000000a');

do $$
declare bar_id uuid; psi_id uuid; degc_id uuid; v numeric;
begin
    select id into bar_id  from keel.uom where code = 'bar';
    select id into psi_id  from keel.uom where code = 'psi';
    select id into degc_id from keel.uom where code = 'degC';

    v := round(keel.uom_convert(10, bar_id, psi_id), 2);
    if abs(v - 145.04) > 0.02 then
        raise exception 'FAIL T10a: 10 bar should be ~145.04 psi, got %', v;
    end if;
    raise notice 'PASS T10a: 10 bar = % psi', v;

    begin
        v := keel.uom_convert(10, bar_id, degc_id);
        raise exception 'FAIL T10b: pressure->temperature conversion was allowed';
    exception
        when data_exception then
            raise notice 'PASS T10b: dimension mismatch rejected';
    end;
end $$;

rollback;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- T11: CROSS-TENANT ISOLATION (the one that matters) ---'
-- Deliberately a single rolled-back transaction. SET LOCAL can be reissued
-- mid-transaction, and RLS is evaluated per statement from current_setting,
-- so switching tenant here is a faithful test -- and it leaves nothing
-- behind to clean up. (Cleanup by DELETE is impossible by design: see T7.)
begin;
set local app.tenant_id = '00000000-0000-7000-8000-00000000000a';
set local app.actor_id  = '00000000-0000-7000-8000-0000000000ff';
set local app.actor_printed_name = 'Test Harness';
insert into keel.asset (tenant_id, level_role, code, name, created_by)
values ('00000000-0000-7000-8000-00000000000a','SITE','SECRET-A','Tenant A Secret Site',
        '00000000-0000-7000-8000-0000000000ff');

set local app.tenant_id = '00000000-0000-7000-8000-00000000000b';
do $$
declare n int;
begin
    select count(*) into n from keel.asset where code = 'SECRET-A';
    if n <> 0 then
        raise exception 'FAIL T11: tenant B can see % of tenant A''s assets', n;
    end if;
    raise notice 'PASS T11: tenant B cannot see tenant A data';
end $$;

\echo ''
\echo '--- T12: tenant B cannot WRITE a row tagged with tenant A ---'
do $$
begin
    insert into keel.asset (tenant_id, level_role, code, name, created_by)
    values ('00000000-0000-7000-8000-00000000000a','SITE','INJECTED','Injected by B',
            '00000000-0000-7000-8000-0000000000ff');
    raise exception 'FAIL T12: cross-tenant write was allowed';
exception
    when insufficient_privilege then
        raise notice 'PASS T12: cross-tenant write blocked by WITH CHECK';
end $$;
rollback;

\echo ''
\echo '=== ALL FOUNDATION TESTS PASSED ==='
