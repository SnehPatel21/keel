-- =====================================================================
-- Entry capture acceptance tests (build-order item 7 gate)
-- =====================================================================
-- The gate: a correction is a NEW entry, the original stays readable, and a
-- reading is classified against the limits of the template version it was
-- bound to -- not against whatever the limits have since become.
-- =====================================================================

\set ON_ERROR_STOP on
\set TENANT '''00000000-0000-7000-8000-00000000000a'''
\set AUTHOR '''00000000-0000-7000-8000-0000000000f1'''
\set APPROVER '''00000000-0000-7000-8000-0000000000f2'''
\set OPERATOR '''00000000-0000-7000-8000-0000000000f3'''

do $$
begin
    if current_user <> 'keel_app' then
        raise exception 'Must run as keel_app, not %', current_user;
    end if;
end $$;

begin;
set local app.tenant_id = :TENANT;
set local app.actor_id  = :AUTHOR;
set local app.actor_printed_name = 'Capture Test';

\echo ''
\echo '--- E0: build a catalog, a template, and publish two versions ---'
select keel.seed_default_uoms(:TENANT);

insert into keel.asset (id, tenant_id, level_role, asset_type, code, name, tz_id, created_by)
values ('00000000-0000-7000-8000-0000000f0001', :TENANT, 'SITE', null, 'ECAP', 'Capture Site',
        'Asia/Kolkata', :AUTHOR);
insert into keel.asset (id, tenant_id, parent_id, level_role, asset_type, code, name, created_by)
values ('00000000-0000-7000-8000-0000000f0002', :TENANT, '00000000-0000-7000-8000-0000000f0001',
        'WORK_UNIT', 'BOILER', 'ECAP-BLR-1', 'Boiler 1', :AUTHOR),
       ('00000000-0000-7000-8000-0000000f0003', :TENANT, '00000000-0000-7000-8000-0000000f0001',
        'WORK_UNIT', 'BOILER', 'ECAP-BLR-2', 'Boiler 2', :AUTHOR),
       ('00000000-0000-7000-8000-0000000f0004', :TENANT, '00000000-0000-7000-8000-0000000f0001',
        'WORK_UNIT', 'PUMP', 'ECAP-PMP-1', 'Pump 1', :AUTHOR);

insert into keel.parameter_def (id, tenant_id, code, name, data_type, uom_id, precision,
                                lsl, usl, action_hi, alert_hi, multiplying_factor, created_by)
values ('00000000-0000-7000-8000-0000000b0101', :TENANT, 'ecap_pressure', 'Pressure', 'NUMERIC',
        (select id from keel.uom where code='bar' and tenant_id=:TENANT), 2,
        0, 12, 10.5, 9.5, 1, :AUTHOR);
insert into keel.parameter_def (id, tenant_id, code, name, data_type, created_by)
values ('00000000-0000-7000-8000-0000000b0102', :TENANT, 'ecap_remarks', 'Remarks', 'TEXT', :AUTHOR);

insert into keel.template (id, tenant_id, code, name, created_by)
values ('00000000-0000-7000-8000-0000000c0101', :TENANT, 'ecap-round', 'Capture Round', :AUTHOR);

-- v1
insert into keel.template_version (id, tenant_id, template_id, version, created_by)
values ('00000000-0000-7000-8000-0000000d0101', :TENANT,
        '00000000-0000-7000-8000-0000000c0101', 1, :AUTHOR);
insert into keel.section (id, tenant_id, template_version_id, ordinal, code, title)
values ('00000000-0000-7000-8000-0000000e0101', :TENANT,
        '00000000-0000-7000-8000-0000000d0101', 1, 'main', 'Main');
insert into keel.template_parameter (id, tenant_id, section_id, parameter_def_id, ordinal, required)
values ('00000000-0000-7000-8000-0000000a0101', :TENANT, '00000000-0000-7000-8000-0000000e0101',
        '00000000-0000-7000-8000-0000000b0101', 1, true),
       ('00000000-0000-7000-8000-0000000a0102', :TENANT, '00000000-0000-7000-8000-0000000e0101',
        '00000000-0000-7000-8000-0000000b0102', 2, false);

update keel.template_version set status='IN_REVIEW' where id='00000000-0000-7000-8000-0000000d0101';
update keel.template_version set status='APPROVED', approved_by=:APPROVER, approved_at=now()
 where id='00000000-0000-7000-8000-0000000d0101';
select keel.publish_template_version('00000000-0000-7000-8000-0000000d0101', :APPROVER,
                                     '2026-01-01T00:00:00Z');

do $$ begin raise notice 'PASS E0: fixture built'; end $$;

\echo ''
\echo '--- E1: capture a reading; breach classified at WRITE time ---'
select keel.ensure_value_partition('2026-03-15T10:00:00Z');

insert into keel.log_entry (id, tenant_id, template_version_id, asset_id,
                            observed_at_utc, observed_offset_min, observed_tz,
                            entered_by, entered_by_printed_name, status)
values ('01900000-0000-7000-8000-000000000001', :TENANT,
        '00000000-0000-7000-8000-0000000d0101', '00000000-0000-7000-8000-0000000f0002',
        '2026-03-15T10:00:00Z', 330, 'Asia/Kolkata', :OPERATOR, 'R Mehta', 'SUBMITTED');

insert into keel.parameter_value (tenant_id, entry_id, template_parameter_id, num_value, observed_at_utc)
values (:TENANT, '01900000-0000-7000-8000-000000000001',
        '00000000-0000-7000-8000-0000000a0101', 9.8, '2026-03-15T10:00:00Z');

do $$
declare v record;
begin
    select * into v from keel.parameter_value
     where entry_id = '01900000-0000-7000-8000-000000000001';
    if v.breach_level <> 'ALERT' then
        raise exception 'FAIL E1: expected ALERT for 9.8 bar, got %', v.breach_level;
    end if;
    if v.uom_code <> 'bar' then raise exception 'FAIL E1: uom not captured'; end if;
    if v.label_at_capture <> 'Pressure' then raise exception 'FAIL E1: label not captured'; end if;
    if v.parameter_def_id is null then raise exception 'FAIL E1: parameter_def not resolved'; end if;
    raise notice 'PASS E1: 9.8 bar => %, rendered as "% %"',
                 v.breach_level, v.label_at_capture, v.uom_code;
end $$;

\echo ''
\echo '--- E2: a required parameter left blank must say why ---'
insert into keel.log_entry (id, tenant_id, template_version_id, asset_id,
                            observed_at_utc, observed_offset_min, observed_tz,
                            entered_by, entered_by_printed_name)
values ('01900000-0000-7000-8000-000000000002', :TENANT,
        '00000000-0000-7000-8000-0000000d0101', '00000000-0000-7000-8000-0000000f0002',
        '2026-03-15T11:00:00Z', 330, 'Asia/Kolkata', :OPERATOR, 'R Mehta');
do $$
begin
    insert into keel.parameter_value (tenant_id, entry_id, template_parameter_id, observed_at_utc)
    values ('00000000-0000-7000-8000-00000000000a', '01900000-0000-7000-8000-000000000002',
            '00000000-0000-7000-8000-0000000a0101', '2026-03-15T11:00:00Z');
    raise exception 'FAIL E2: blank required parameter accepted without a reason';
exception
    when check_violation then raise notice 'PASS E2: blank required value needs a reason code';
end $$;

insert into keel.parameter_value (tenant_id, entry_id, template_parameter_id, not_recorded_reason_code, observed_at_utc)
values (:TENANT, '01900000-0000-7000-8000-000000000002',
        '00000000-0000-7000-8000-0000000a0101', 'INSTRUMENT_FAULT', '2026-03-15T11:00:00Z');
do $$ begin raise notice 'PASS E2b: accepted with a reason code'; end $$;

\echo ''
\echo '--- E3: captured values are immutable ---'
do $$
begin
    update keel.parameter_value set num_value = 1
     where entry_id = '01900000-0000-7000-8000-000000000001';
    raise exception 'FAIL E3a: value was updated';
exception
    when restrict_violation then raise notice 'PASS E3a: values cannot be updated';
end $$;

do $$
begin
    delete from keel.parameter_value
     where entry_id = '01900000-0000-7000-8000-000000000001';
    raise exception 'FAIL E3b: value was deleted';
exception
    when restrict_violation then raise notice 'PASS E3b: values cannot be deleted';
end $$;

\echo ''
\echo '--- E4: THE GATE - a correction is a NEW entry, the original survives ---'
insert into keel.log_entry (id, tenant_id, template_version_id, asset_id,
                            observed_at_utc, observed_offset_min, observed_tz,
                            entered_by, entered_by_printed_name, status)
values ('01900000-0000-7000-8000-000000000003', :TENANT,
        '00000000-0000-7000-8000-0000000d0101', '00000000-0000-7000-8000-0000000f0002',
        '2026-03-15T10:00:00Z', 330, 'Asia/Kolkata', :OPERATOR, 'R Mehta', 'SUBMITTED');
insert into keel.parameter_value (tenant_id, entry_id, template_parameter_id, num_value, observed_at_utc)
values (:TENANT, '01900000-0000-7000-8000-000000000003',
        '00000000-0000-7000-8000-0000000a0101', 8.9, '2026-03-15T10:00:00Z');

select keel.supersede_entry('01900000-0000-7000-8000-000000000001',
                            '01900000-0000-7000-8000-000000000003',
                            'TRANSCRIPTION_ERROR', 'Misread the gauge');

do $$
declare orig record; corr record;
begin
    select * into orig from keel.log_entry where id='01900000-0000-7000-8000-000000000001';
    select * into corr from keel.log_entry where id='01900000-0000-7000-8000-000000000003';

    if orig.status <> 'AMENDED' then raise exception 'FAIL E4: original status %', orig.status; end if;
    if orig.superseded_by_id <> corr.id then raise exception 'FAIL E4: link missing'; end if;
    if corr.supersedes_id <> orig.id then raise exception 'FAIL E4: back-link missing'; end if;
    if corr.correction_reason_code is null then raise exception 'FAIL E4: no reason'; end if;

    -- The original reading is still readable, and still says 9.8.
    if (select num_value from keel.parameter_value
         where entry_id = orig.id and num_value is not null) <> 9.8 then
        raise exception 'FAIL E4: the original value was obscured';
    end if;
    raise notice 'PASS E4: original 9.8 (%) still readable; correction 8.9 links back with reason %',
                 orig.status, corr.correction_reason_code;
end $$;

\echo ''
\echo '--- E5: a correction requires a reason ---'
do $$
begin
    perform keel.supersede_entry('01900000-0000-7000-8000-000000000002',
                                 '01900000-0000-7000-8000-000000000003', null);
    raise exception 'FAIL E5: correction without a reason accepted';
exception
    when check_violation then raise notice 'PASS E5: correction requires a reason code';
end $$;

\echo ''
\echo '--- E6: late entry is measured, flagged, and never rejected ---'
do $$
declare m integer;
begin
    select late_entry_minutes into m from keel.log_entry
     where id = '01900000-0000-7000-8000-000000000001';
    if m is null then raise exception 'FAIL E6: late_entry_minutes not computed'; end if;
    if m <= 0 then raise exception 'FAIL E6: expected a positive lateness, got %', m; end if;
    raise notice 'PASS E6: recorded % minutes after it was observed', m;
end $$;

\echo ''
\echo '--- E7: the multiplying factor is applied, and the raw reading kept ---'
insert into keel.log_entry (id, tenant_id, template_version_id, asset_id,
                            observed_at_utc, observed_offset_min, observed_tz,
                            entered_by, entered_by_printed_name)
values ('01900000-0000-7000-8000-000000000004', :TENANT,
        '00000000-0000-7000-8000-0000000d0101', '00000000-0000-7000-8000-0000000f0002',
        '2026-03-15T12:00:00Z', 330, 'Asia/Kolkata', :OPERATOR, 'R Mehta');
insert into keel.parameter_value (tenant_id, entry_id, template_parameter_id, raw_value, applied_factor, observed_at_utc)
values (:TENANT, '01900000-0000-7000-8000-000000000004',
        '00000000-0000-7000-8000-0000000a0101', 4.9, 2, '2026-03-15T12:00:00Z');
do $$
declare v record;
begin
    select * into v from keel.parameter_value
     where entry_id = '01900000-0000-7000-8000-000000000004';
    if v.num_value <> 9.8 then raise exception 'FAIL E7: expected 9.8, got %', v.num_value; end if;
    if v.raw_value <> 4.9 then raise exception 'FAIL E7: raw reading lost'; end if;
    raise notice 'PASS E7: raw % x factor % = % (%)',
                 v.raw_value, v.applied_factor, v.num_value, v.breach_level;
end $$;

\echo ''
\echo '--- E8: PER_ASSET expansion resolves against the live asset tree ---'
insert into keel.template_version (id, tenant_id, template_id, version, created_by, change_reason)
values ('00000000-0000-7000-8000-0000000d0102', :TENANT,
        '00000000-0000-7000-8000-0000000c0101', 2, :AUTHOR, 'add per-boiler section');
insert into keel.section (id, tenant_id, template_version_id, ordinal, code, title,
                          repeat_mode, repeat_source)
values ('00000000-0000-7000-8000-0000000e0102', :TENANT,
        '00000000-0000-7000-8000-0000000d0102', 1, 'per_boiler', 'Per Boiler',
        'PER_ASSET', '{"assetFilter":{"type":"BOILER","under":"ecap"}}'::jsonb);

do $$
declare n int; codes text;
begin
    select count(*), string_agg(asset_code, ',' order by asset_code)
      into n, codes
      from keel.expand_per_asset('00000000-0000-7000-8000-0000000e0102');
    if n <> 2 then raise exception 'FAIL E8: expected 2 boilers, got % (%)', n, codes; end if;
    if codes <> 'ECAP-BLR-1,ECAP-BLR-2' then raise exception 'FAIL E8: got %', codes; end if;
    raise notice 'PASS E8: expands to % boilers (%), pump excluded', n, codes;
end $$;

\echo ''
\echo '--- E8b: adding a boiler expands the round with NO template change ---'
insert into keel.asset (tenant_id, parent_id, level_role, asset_type, code, name, created_by)
values (:TENANT, '00000000-0000-7000-8000-0000000f0001', 'WORK_UNIT', 'BOILER',
        'ECAP-BLR-3', 'Boiler 3', :AUTHOR);
do $$
declare n int;
begin
    select count(*) into n from keel.expand_per_asset('00000000-0000-7000-8000-0000000e0102');
    if n <> 3 then raise exception 'FAIL E8b: expected 3 boilers, got %', n; end if;
    raise notice 'PASS E8b: now % boilers, template version untouched', n;
end $$;

\echo ''
\echo '--- E9: values bind to the version in force, not the current catalog ---'
do $$
declare v record;
begin
    -- Tighten the CATALOG limit. The already-captured reading must not change
    -- its classification: it was judged against v1s limits and stays judged.
    update keel.parameter_def set alert_hi = 8.0
     where id = '00000000-0000-7000-8000-0000000b0101';

    select * into v from keel.parameter_value
     where entry_id = '01900000-0000-7000-8000-000000000001';
    if v.breach_level <> 'ALERT' then
        raise exception 'FAIL E9: stored breach changed to % when the catalog moved', v.breach_level;
    end if;
    raise notice 'PASS E9: stored classification stayed % after the catalog limit moved to 8.0',
                 v.breach_level;
end $$;

rollback;

\echo ''
\echo '=== ENTRY CAPTURE TESTS PASSED ==='
