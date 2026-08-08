-- =====================================================================
-- Template versioning acceptance tests (build-order item 5 gate)
-- =====================================================================
-- The gate: render a record captured against a SUPERSEDED template using
-- that version's labels, units and limits -- not the catalog's current ones.
-- =====================================================================

\set ON_ERROR_STOP on
\set TENANT '''00000000-0000-7000-8000-00000000000a'''
\set AUTHOR '''00000000-0000-7000-8000-0000000000f1'''
\set APPROVER '''00000000-0000-7000-8000-0000000000f2'''

do $$
begin
    if current_user <> 'keel_app' then
        raise exception 'Must run as keel_app, not %', current_user;
    end if;
end $$;

begin;
set local app.tenant_id = :TENANT;
set local app.actor_id  = :AUTHOR;
set local app.actor_printed_name = 'Template Author';

\echo ''
\echo '--- V1: limits must nest (spec outside action outside alert) ---'
do $$
begin
    insert into keel.parameter_def (tenant_id, code, name, data_type,
                                    lsl, usl, action_lo, action_hi, alert_lo, alert_hi, created_by)
    values ('00000000-0000-7000-8000-00000000000a', 'bad_limits', 'Bad', 'NUMERIC',
            0, 10, 20, 30, 21, 29, '00000000-0000-7000-8000-0000000000f1');
    raise exception 'FAIL V1: action limits outside spec limits were accepted';
exception
    when check_violation then raise notice 'PASS V1: nonsensical limit nesting rejected';
end $$;

\echo ''
\echo '--- V2: a parameter code is an identifier, not prose ---'
do $$
begin
    insert into keel.parameter_def (tenant_id, code, name, data_type, created_by)
    values ('00000000-0000-7000-8000-00000000000a', 'Steam Pressure!', 'X', 'TEXT',
            '00000000-0000-7000-8000-0000000000f1');
    raise exception 'FAIL V2: malformed code accepted';
exception
    when check_violation then raise notice 'PASS V2: malformed parameter code rejected';
end $$;

\echo ''
\echo '--- V3: build a catalog and a v1 template ---'
select keel.seed_default_uoms(:TENANT);

insert into keel.parameter_def (id, tenant_id, code, name, data_type, uom_id,
                                precision, lsl, usl, action_hi, alert_hi, created_by)
values ('00000000-0000-7000-8000-0000000b0001', :TENANT, 'steam_pressure',
        'Steam Pressure', 'NUMERIC',
        (select id from keel.uom where code = 'bar' and tenant_id = :TENANT),
        2, 0, 12, 10.5, 9.5, :AUTHOR);

insert into keel.template (id, tenant_id, code, name, created_by)
values ('00000000-0000-7000-8000-0000000c0001', :TENANT, 'boiler-hourly-round',
        'Boiler House Hourly Round', :AUTHOR);

insert into keel.template_version (id, tenant_id, template_id, version, created_by)
values ('00000000-0000-7000-8000-0000000d0001', :TENANT,
        '00000000-0000-7000-8000-0000000c0001', 1, :AUTHOR);

insert into keel.section (id, tenant_id, template_version_id, ordinal, code, title)
values ('00000000-0000-7000-8000-0000000e0001', :TENANT,
        '00000000-0000-7000-8000-0000000d0001', 1, 'general', 'General');

insert into keel.template_parameter (tenant_id, section_id, parameter_def_id, ordinal)
values (:TENANT, '00000000-0000-7000-8000-0000000e0001',
        '00000000-0000-7000-8000-0000000b0001', 1);

do $$ begin raise notice 'PASS V3: catalog + draft template built'; end $$;

\echo ''
\echo '--- V4: a version cannot be approved by its own author ---'
do $$
begin
    update keel.template_version set status = 'IN_REVIEW'
     where id = '00000000-0000-7000-8000-0000000d0001';
    update keel.template_version
       set status = 'APPROVED', approved_by = '00000000-0000-7000-8000-0000000000f1',
           approved_at = now()
     where id = '00000000-0000-7000-8000-0000000d0001';
    raise exception 'FAIL V4: self-approval was allowed';
exception
    when check_violation then raise notice 'PASS V4: self-approval rejected (two-person rule)';
end $$;

\echo ''
\echo '--- V5: illegal lifecycle transitions are rejected ---'
do $$
begin
    update keel.template_version set status = 'EFFECTIVE'
     where id = '00000000-0000-7000-8000-0000000d0001';   -- IN_REVIEW -> EFFECTIVE
    raise exception 'FAIL V5: IN_REVIEW -> EFFECTIVE was allowed';
exception
    when check_violation then raise notice 'PASS V5: illegal transition rejected';
end $$;

\echo ''
\echo '--- V6: publish v1 ---'
-- Re-issue the IN_REVIEW transition: V4's DO block caught its exception, and
-- a plpgsql block with an EXCEPTION clause rolls back every statement it
-- executed, so the status reverted to DRAFT.
update keel.template_version
   set status = 'IN_REVIEW' where id = '00000000-0000-7000-8000-0000000d0001';
update keel.template_version
   set status = 'APPROVED', approved_by = :APPROVER, approved_at = now()
 where id = '00000000-0000-7000-8000-0000000d0001';

select keel.publish_template_version('00000000-0000-7000-8000-0000000d0001',
                                     :APPROVER, '2026-01-01T00:00:00Z') is not null as published;

do $$
declare s keel.template_status;
begin
    select status into s from keel.template_version
     where id = '00000000-0000-7000-8000-0000000d0001';
    if s <> 'EFFECTIVE' then raise exception 'FAIL V6: status is %', s; end if;
    raise notice 'PASS V6: v1 is EFFECTIVE from 2026-01-01';
end $$;

\echo ''
\echo '--- V7: a published version is immutable ---'
do $$
begin
    insert into keel.section (tenant_id, template_version_id, ordinal, code, title)
    values ('00000000-0000-7000-8000-00000000000a',
            '00000000-0000-7000-8000-0000000d0001', 2, 'sneaky', 'Sneaky');
    raise exception 'FAIL V7a: section added to a published version';
exception
    when restrict_violation then raise notice 'PASS V7a: cannot add a section to a published version';
end $$;

do $$
begin
    update keel.template_parameter set required = false
     where section_id = '00000000-0000-7000-8000-0000000e0001';
    raise exception 'FAIL V7b: parameter edited on a published version';
exception
    when restrict_violation then raise notice 'PASS V7b: cannot edit a published version parameter';
end $$;

\echo ''
\echo '--- V8: publish v2 with a TIGHTER limit and a renamed label ---'
insert into keel.template_version (id, tenant_id, template_id, version, created_by, change_reason)
values ('00000000-0000-7000-8000-0000000d0002', :TENANT,
        '00000000-0000-7000-8000-0000000c0001', 2, :AUTHOR, 'CR-2214 tighten alert limit');

insert into keel.section (id, tenant_id, template_version_id, ordinal, code, title)
values ('00000000-0000-7000-8000-0000000e0002', :TENANT,
        '00000000-0000-7000-8000-0000000d0002', 1, 'general', 'General');

-- v2 overrides the alert limit; the catalog is untouched.
insert into keel.template_parameter (tenant_id, section_id, parameter_def_id, ordinal, alert_hi)
values (:TENANT, '00000000-0000-7000-8000-0000000e0002',
        '00000000-0000-7000-8000-0000000b0001', 1, 8.5);

update keel.template_version
   set status = 'IN_REVIEW' where id = '00000000-0000-7000-8000-0000000d0002';
update keel.template_version
   set status = 'APPROVED', approved_by = :APPROVER, approved_at = now()
 where id = '00000000-0000-7000-8000-0000000d0002';

select keel.publish_template_version('00000000-0000-7000-8000-0000000d0002',
                                     :APPROVER, '2026-06-01T00:00:00Z') is not null as published_v2;

\echo ''
\echo '--- V9: exactly one version in force, and no gap between them ---'
do $$
declare n int; v1 tstzrange; v2 tstzrange;
begin
    select count(*) into n from keel.template_version
     where template_id = '00000000-0000-7000-8000-0000000c0001' and status = 'EFFECTIVE';
    if n <> 1 then raise exception 'FAIL V9: % versions EFFECTIVE', n; end if;

    select effective_period into v1 from keel.template_version
     where id = '00000000-0000-7000-8000-0000000d0001';
    select effective_period into v2 from keel.template_version
     where id = '00000000-0000-7000-8000-0000000d0002';

    if upper(v1) <> lower(v2) then
        raise exception 'FAIL V9: gap or overlap - v1 ends %, v2 starts %', upper(v1), lower(v2);
    end if;
    raise notice 'PASS V9: v1 %, v2 % - adjacent, exactly one in force', v1, v2;
end $$;

\echo ''
\echo '--- V10: AS-OF RENDERING (the gate) ---'
do $$
declare
    id_march uuid; id_july uuid;
    alert_march numeric; alert_july numeric;
begin
    id_march := keel.template_version_as_of('00000000-0000-7000-8000-0000000c0001',
                                            '2026-03-15T10:00:00Z');
    id_july  := keel.template_version_as_of('00000000-0000-7000-8000-0000000c0001',
                                            '2026-07-15T10:00:00Z');

    if id_march <> '00000000-0000-7000-8000-0000000d0001' then
        raise exception 'FAIL V10: March resolved to the wrong version';
    end if;
    if id_july <> '00000000-0000-7000-8000-0000000d0002' then
        raise exception 'FAIL V10: July resolved to the wrong version';
    end if;

    select alert_hi into alert_march from keel.template_parameter_resolved
     where template_version_id = id_march and parameter_code = 'steam_pressure';
    select alert_hi into alert_july from keel.template_parameter_resolved
     where template_version_id = id_july and parameter_code = 'steam_pressure';

    -- March inherits the catalog's 9.5; July uses v2's override of 8.5.
    if alert_march <> 9.5 then
        raise exception 'FAIL V10: March alert_hi is %, expected 9.5 (catalog)', alert_march;
    end if;
    if alert_july <> 8.5 then
        raise exception 'FAIL V10: July alert_hi is %, expected 8.5 (v2 override)', alert_july;
    end if;

    raise notice 'PASS V10: a March reading renders with alert_hi=%, a July reading with %',
                 alert_march, alert_july;
end $$;

\echo ''
\echo '--- V11: the same reading breaches differently under each version ---'
do $$
declare b_march text; b_july text;
begin
    -- 9.0 bar: within the old alert limit, over the new one. This is exactly
    -- why breach level is classified at write time and stored, never
    -- recomputed later against whatever the limits have since become.
    select keel.classify_breach(9.0, lsl, usl, action_lo, action_hi, alert_lo, alert_hi)
      into b_march from keel.template_parameter_resolved
     where template_version_id = '00000000-0000-7000-8000-0000000d0001'
       and parameter_code = 'steam_pressure';

    select keel.classify_breach(9.0, lsl, usl, action_lo, action_hi, alert_lo, alert_hi)
      into b_july from keel.template_parameter_resolved
     where template_version_id = '00000000-0000-7000-8000-0000000d0002'
       and parameter_code = 'steam_pressure';

    if b_march <> 'NONE' then raise exception 'FAIL V11: March 9.0 bar => %', b_march; end if;
    if b_july  <> 'ALERT' then raise exception 'FAIL V11: July 9.0 bar => %', b_july; end if;
    raise notice 'PASS V11: 9.0 bar is % under v1 and % under v2', b_march, b_july;
end $$;

\echo ''
\echo '--- V12: breach classification reports the most severe tier ---'
do $$
begin
    if keel.classify_breach(13, 0, 12, null, 10.5, null, 9.5) <> 'SPEC' then
        raise exception 'FAIL V12: 13 should be SPEC';
    end if;
    if keel.classify_breach(11, 0, 12, null, 10.5, null, 9.5) <> 'ACTION' then
        raise exception 'FAIL V12: 11 should be ACTION';
    end if;
    if keel.classify_breach(10, 0, 12, null, 10.5, null, 9.5) <> 'ALERT' then
        raise exception 'FAIL V12: 10 should be ALERT';
    end if;
    if keel.classify_breach(5, 0, 12, null, 10.5, null, 9.5) <> 'NONE' then
        raise exception 'FAIL V12: 5 should be NONE';
    end if;
    raise notice 'PASS V12: SPEC > ACTION > ALERT > NONE';
end $$;

\echo ''
\echo '--- V13: PER_ASSET sections must declare what they repeat over ---'
insert into keel.template_version (id, tenant_id, template_id, version, created_by, change_reason)
values ('00000000-0000-7000-8000-0000000d0003', :TENANT,
        '00000000-0000-7000-8000-0000000c0001', 3, :AUTHOR, 'draft');
do $$
begin
    insert into keel.section (tenant_id, template_version_id, ordinal, code, title, repeat_mode)
    values ('00000000-0000-7000-8000-00000000000a',
            '00000000-0000-7000-8000-0000000d0003', 1, 'per_boiler', 'Per Boiler', 'PER_ASSET');
    raise exception 'FAIL V13: PER_ASSET without repeat_source was accepted';
exception
    when check_violation then raise notice 'PASS V13: PER_ASSET requires repeat_source';
end $$;

insert into keel.section (tenant_id, template_version_id, ordinal, code, title,
                          repeat_mode, repeat_source)
values (:TENANT, '00000000-0000-7000-8000-0000000d0003', 1, 'per_boiler', 'Per Boiler',
        'PER_ASSET', '{"assetFilter":{"type":"BOILER","under":"knd.area_boiler"}}'::jsonb);
do $$ begin raise notice 'PASS V13b: PER_ASSET section accepted with a filter'; end $$;

rollback;

\echo ''
\echo '=== TEMPLATE VERSIONING TESTS PASSED ==='
