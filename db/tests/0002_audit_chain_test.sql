-- =====================================================================
-- Audit chain acceptance tests (build-order item 2 gate), as keel_app
-- =====================================================================
\set ON_ERROR_STOP on

\set TENANT '''00000000-0000-7000-8000-00000000000a'''
\set ACTOR  '''00000000-0000-7000-8000-0000000000ff'''

do $$
begin
    if current_user <> 'keel_app' then
        raise exception 'Must run as keel_app, not %', current_user;
    end if;
end $$;

-- Most blocks below roll back, but A5 and A8 must COMMIT so that the chainer
-- and the tamper suite have durable events to work on. Their asset codes are
-- therefore tagged per run, so the suite is re-runnable against an existing
-- database rather than only against a freshly recreated one.
select set_config('app.runtag', to_char(clock_timestamp(), 'YYYYMMDDHH24MISSUS'), false);

-- ---------------------------------------------------------------------
\echo ''
\echo '--- A1: an INSERT produces a CREATE audit event ---'
begin;
set local app.tenant_id = :TENANT;
set local app.actor_id  = :ACTOR;
set local app.actor_printed_name = 'Priya Nair';
set local app.actor_role         = 'SHIFT_INCHARGE';
set local app.source             = 'API';

insert into keel.asset (id, tenant_id, level_role, code, name, created_by)
values ('00000000-0000-7000-8000-0000000a0001', :TENANT, 'SITE', 'AUD-SITE', 'Audit Site', :ACTOR);

do $$
declare r record;
begin
    select * into r from keel.audit_event
     where entity = 'asset' and entity_id = '00000000-0000-7000-8000-0000000a0001'
       and action = 'CREATE';
    if r is null then raise exception 'FAIL A1: no CREATE event'; end if;
    if r.actor_printed_name <> 'Priya Nair' then
        raise exception 'FAIL A1: printed name not captured, got %', r.actor_printed_name;
    end if;
    if r.source <> 'API' then raise exception 'FAIL A1: source not captured'; end if;
    if r.new_val->>'code' <> 'AUD-SITE' then raise exception 'FAIL A1: payload missing'; end if;
    raise notice 'PASS A1: CREATE captured with attribution (% / %)', r.actor_printed_name, r.actor_role;
end $$;

\echo ''
\echo '--- A2: an UPDATE produces ONE EVENT PER CHANGED FIELD, with old and new ---'
set local app.reason_code = 'DATA_ENTRY_ERROR';
set local app.reason_text = 'Corrected site name and criticality';

update keel.asset
   set name = 'Audit Site (renamed)', criticality = 'B'
 where id = '00000000-0000-7000-8000-0000000a0001';

do $$
declare n int; rn record;
begin
    select count(*) into n from keel.audit_event
     where entity_id = '00000000-0000-7000-8000-0000000a0001' and action = 'MODIFY';
    if n <> 2 then raise exception 'FAIL A2: expected 2 field events, got %', n; end if;

    select * into rn from keel.audit_event
     where entity_id = '00000000-0000-7000-8000-0000000a0001'
       and action = 'MODIFY' and field = 'name';
    if rn.old_val->>'name' <> 'Audit Site' then
        raise exception 'FAIL A2: old value not preserved, got %', rn.old_val->>'name';
    end if;
    if rn.new_val->>'name' <> 'Audit Site (renamed)' then
        raise exception 'FAIL A2: new value wrong';
    end if;
    if rn.reason_code <> 'DATA_ENTRY_ERROR' then
        raise exception 'FAIL A2: reason for change not captured (Annex 11 cl.9)';
    end if;
    raise notice 'PASS A2: % field-level events, old+new+reason all captured', n;
end $$;

\echo ''
\echo '--- A3: an unattributable write is REFUSED ---'
reset app.actor_id;
do $$
begin
    insert into keel.asset (tenant_id, level_role, code, name, created_by)
    values ('00000000-0000-7000-8000-00000000000a','SITE','NO-ACTOR','No Actor',
            '00000000-0000-7000-8000-0000000000ff');
    raise exception 'FAIL A3: write without an actor was allowed';
exception
    when insufficient_privilege then
        raise notice 'PASS A3: unattributable write refused';
end $$;
rollback;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- A4: audit events cannot be updated or deleted by the application ---'
begin;
set local app.tenant_id = :TENANT;
set local app.actor_id  = :ACTOR;
set local app.actor_printed_name = 'Priya Nair';

insert into keel.asset (id, tenant_id, level_role, code, name, created_by)
values ('00000000-0000-7000-8000-0000000a0002', :TENANT, 'SITE', 'AUD-B', 'B', :ACTOR);

do $$
begin
    update keel.audit_event set reason_text = 'tampered'
     where entity_id = '00000000-0000-7000-8000-0000000a0002';
    raise exception 'FAIL A4a: UPDATE on audit_event was allowed';
exception
    when insufficient_privilege then raise notice 'PASS A4a: UPDATE denied by grant';
    when restrict_violation    then raise notice 'PASS A4a: UPDATE denied by trigger';
end $$;

do $$
begin
    delete from keel.audit_event where entity_id = '00000000-0000-7000-8000-0000000a0002';
    raise exception 'FAIL A4b: DELETE on audit_event was allowed';
exception
    when insufficient_privilege then raise notice 'PASS A4b: DELETE denied by grant';
    when restrict_violation    then raise notice 'PASS A4b: DELETE denied by trigger';
end $$;
rollback;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- A5: chaining assigns dense ordinals and verifies clean ---'
begin;
set local app.tenant_id = :TENANT;
set local app.actor_id  = :ACTOR;
set local app.actor_printed_name = 'Priya Nair';

insert into keel.asset (tenant_id, level_role, code, name, created_by)
select :TENANT, 'WORK_UNIT',
       'CHAIN-' || current_setting('app.runtag') || '-' || g, 'Chain ' || g, :ACTOR
from generate_series(1, 12) g;
commit;

select sum(chained) as events_chained from keel.chain_audit_events();

begin;
set local app.tenant_id = :TENANT;
do $$
declare v record; n bigint; gaps bigint;
begin
    select count(*) into n from keel.audit_event
     where tenant_id = '00000000-0000-7000-8000-00000000000a' and chain_ordinal is null;
    if n <> 0 then raise exception 'FAIL A5: % events left unchained', n; end if;

    -- density: max ordinal must equal the count
    select count(*), max(chain_ordinal) into n, gaps from keel.audit_event
     where tenant_id = '00000000-0000-7000-8000-00000000000a';
    if n <> gaps then
        raise exception 'FAIL A5: ordinals not dense - % events but head ordinal %', n, gaps;
    end if;

    select * into v from keel.verify_audit_chain('00000000-0000-7000-8000-00000000000a');
    if not v.ok then
        raise exception 'FAIL A5: chain invalid at ordinal %: %', v.at_ordinal, v.problem;
    end if;
    raise notice 'PASS A5: % events chained densely, chain verifies clean', v.events_checked;
end $$;
commit;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- A6: chain columns are write-once even for a permitted writer ---'
begin;
set local app.tenant_id = :TENANT;
do $$
declare n bigint;
begin
    -- Re-running the chainer must be a no-op, not a re-chain.
    select coalesce(sum(chained), 0) into n from keel.chain_audit_events();
    if n <> 0 then raise exception 'FAIL A6: chainer re-processed % already-chained events', n; end if;
    raise notice 'PASS A6: chainer is idempotent';
end $$;
commit;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- A7: a checkpoint covers the chained range and is immutable once signed ---'
begin;
set local app.tenant_id = :TENANT;
do $$
declare c keel.audit_checkpoint; head bigint;
begin
    c := keel.cut_audit_checkpoint('00000000-0000-7000-8000-00000000000a');
    if c is null then raise exception 'FAIL A7: no checkpoint produced'; end if;

    select max(chain_ordinal) into head from keel.audit_event
     where tenant_id = '00000000-0000-7000-8000-00000000000a';
    if c.to_ordinal <> head then
        raise exception 'FAIL A7: checkpoint head % <> chain head %', c.to_ordinal, head;
    end if;
    if c.event_count <> (c.to_ordinal - c.from_ordinal + 1) then
        raise exception 'FAIL A7: checkpoint count inconsistent';
    end if;
    raise notice 'PASS A7: checkpoint covers ordinals %-% (% events)',
                 c.from_ordinal, c.to_ordinal, c.event_count;

    -- Simulate the signing service, then prove the row becomes immutable.
    -- All five signature columns must be written together: 0009 makes them
    -- all-or-nothing, so a signature can never exist without the algorithm
    -- and the exact statement it covers.
    update keel.audit_checkpoint
       set signature        = '\xdeadbeef'::bytea,
           signature_alg    = 'ECDSA-P256-SHA256',
           signing_key_id   = 'fixture-not-a-real-key',
           signed_statement = keel.checkpoint_statement(keel.audit_checkpoint.*),
           signed_at        = now()
     where id = c.id;

    begin
        update keel.audit_checkpoint set head_hash = '\x00'::bytea where id = c.id;
        raise exception 'FAIL A7: signed checkpoint was modified';
    exception
        when restrict_violation then raise notice 'PASS A7: signed checkpoint is immutable';
    end;
end $$;
commit;

\echo ''
\echo '--- A8: a second checkpoint starts where the first ended ---'
begin;
set local app.tenant_id = :TENANT;
set local app.actor_id  = :ACTOR;
set local app.actor_printed_name = 'Priya Nair';
insert into keel.asset (tenant_id, level_role, code, name, created_by)
values (:TENANT, 'WORK_UNIT',
        'CHAIN-NEXT-' || current_setting('app.runtag'), 'Next', :ACTOR);
commit;

select sum(chained) as newly_chained from keel.chain_audit_events();

begin;
set local app.tenant_id = :TENANT;
do $$
declare c1 bigint; c2 keel.audit_checkpoint;
begin
    select max(to_ordinal) into c1 from keel.audit_checkpoint
     where tenant_id = '00000000-0000-7000-8000-00000000000a';
    c2 := keel.cut_audit_checkpoint('00000000-0000-7000-8000-00000000000a');
    if c2 is null then raise exception 'FAIL A8: no second checkpoint'; end if;
    if c2.from_ordinal <> c1 + 1 then
        raise exception 'FAIL A8: gap or overlap - previous ended %, next starts %',
                        c1, c2.from_ordinal;
    end if;
    raise notice 'PASS A8: contiguous checkpoints (%-%)', c2.from_ordinal, c2.to_ordinal;
end $$;
commit;

\echo ''
\echo '=== AUDIT CHAIN TESTS PASSED ==='
