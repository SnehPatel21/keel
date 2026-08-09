-- =====================================================================
-- Beachhead module tests  (build-order item 13 gate)
-- =====================================================================
-- THE GATE: an overdue proof test blocks shift handover.
--
-- That single sentence is why these four modules exist as one piece of
-- work. Any of them alone is a form; together they are the thing a
-- process-safety manager buys, because the plant cannot hand over across a
-- protection it has stopped proving works.
-- =====================================================================

\set ON_ERROR_STOP on
\set TENANT '''00000000-0000-7000-8000-00000000000a'''
\set ADMIN  '''00000000-0000-7000-8000-0000000000f1'''
\set ENG    '''00000000-0000-7000-8000-00000000b001'''
\set TECH   '''00000000-0000-7000-8000-00000000b002'''
\set SUPER  '''00000000-0000-7000-8000-00000000b003'''

do $$
begin
    if current_user <> 'keel_app' then
        raise exception 'Must run as keel_app, not %', current_user;
    end if;
end $$;

begin;
set local app.tenant_id = :TENANT;
set local app.actor_id  = :ADMIN;
set local app.actor_printed_name = 'Beachhead Test';

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B0: a plant, three people, one safety instrumented function ---'
insert into keel.asset (id, tenant_id, level_role, code, name, tz_id, created_by)
values ('00000000-0000-7000-8000-0000000b0a01', :TENANT, 'WORK_UNIT',
        'BH-REACTOR-1', 'Reactor 1', 'Asia/Kolkata', :ADMIN);

insert into keel.app_user (id, tenant_id, username, printed_name, created_by,
                           identity_verified_at, identity_verified_by,
                           esig_policy_version, esig_policy_accepted_at)
values (:ENG,   :TENANT, 'b.engineer',   'Priya Engineer',   :ADMIN, now(), :ADMIN, 'v1', now()),
       (:TECH,  :TENANT, 'b.technician', 'Arjun Technician', :ADMIN, now(), :ADMIN, 'v1', now()),
       (:SUPER, :TENANT, 'b.supervisor', 'Kavita Supervisor',:ADMIN, now(), :ADMIN, 'v1', now());

insert into keel.role (id, tenant_id, code, name)
values ('00000000-0000-7000-8000-0000000b0e01', :TENANT, 'BH-ALL', 'Beachhead All');
insert into keel.role_permission (role_id, permission_code)
select '00000000-0000-7000-8000-0000000b0e01', code
  from keel.permission
 where code in ('override.request','override.authorise','override.remove','override.extend',
                'prooftest.perform','prooftest.verify','sif.manage',
                'mi.inspect','mi.deficiency','mi.authorise_temp',
                'deviation.raise','deviation.investigate','deviation.close',
                'handover.give','handover.accept','signature.perform');
insert into keel.user_role (tenant_id, user_id, role_id, granted_by)
values (:TENANT, :ENG,   '00000000-0000-7000-8000-0000000b0e01', :ADMIN),
       (:TENANT, :TECH,  '00000000-0000-7000-8000-0000000b0e01', :ADMIN),
       (:TENANT, :SUPER, '00000000-0000-7000-8000-0000000b0e01', :ADMIN);

insert into keel.safety_function
    (id, tenant_id, asset_id, tag, name, sil_target,
     proof_test_interval_months, grace_days, created_by, created_at)
values ('00000000-0000-7000-8000-0000000b0501', :TENANT,
        '00000000-0000-7000-8000-0000000b0a01',
        'SIF-101', 'Reactor high-pressure trip', 2, 12, 30, :ADMIN,
        now() - interval '20 months');

do $$
declare v_next timestamptz;
begin
    v_next := keel.refresh_safety_function_due('00000000-0000-7000-8000-0000000b0501');
    -- Created 20 months ago, tested never, 12-month interval: due 8 months ago.
    if v_next > now() then
        raise exception 'FAIL B0: a function never proof tested came out as not due';
    end if;
    raise notice 'PASS B0: SIF-101 defined; never tested, so due % (silence is not compliance)',
                 v_next::date;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B1: an override cannot be authorised by the person who asked for it ---'
insert into keel.override_register
    (id, tenant_id, asset_id, function_ref, function_name, kind, reason,
     compensating_measures, requested_by, requested_by_printed_name, expires_at)
values ('00000000-0000-7000-8000-0000000b0601', :TENANT,
        '00000000-0000-7000-8000-0000000b0a01',
        'SIF-101', 'Reactor high-pressure trip', 'BYPASS',
        'Transmitter replacement during running plant',
        'Continuous manned watch on local gauge; agitator interlock retained; '
        'batch size reduced to 60%',
        :ENG, 'Priya Engineer', now() + interval '8 hours');

do $$
declare r keel.sign_result;
begin
    r := keel.authorise_override('00000000-0000-7000-8000-0000000b0601',
                                 '00000000-0000-7000-8000-00000000b001',
                                 'PASSWORD', array['userid','password']);
    if r.status <> 'DENIED' or r.deny_code <> 'SELF_AUTHORISATION' then
        raise exception 'FAIL B1: the requester authorised their own bypass (%)', r.status;
    end if;
    raise notice 'PASS B1: refused - %', r.deny_message;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B2: an override cannot be authorised with an expiry already past ---'
do $$
declare r keel.sign_result;
begin
    r := keel.authorise_override('00000000-0000-7000-8000-0000000b0601',
                                 '00000000-0000-7000-8000-00000000b003',
                                 'PASSWORD', array['userid','password'],
                                 now() - interval '1 hour');
    if r.status <> 'DENIED' or r.deny_code <> 'EXPIRY_IN_PAST' then
        raise exception 'FAIL B2: authorised an override that was already expired (%)', r.deny_code;
    end if;
    raise notice 'PASS B2: refused - %', r.deny_message;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B3: a second person authorises it, and the signature covers the '
\echo '        compensating measures ---'
do $$
declare
    r    keel.sign_result;
    o    keel.override_register%rowtype;
    st   text;
begin
    r := keel.authorise_override('00000000-0000-7000-8000-0000000b0601',
                                 '00000000-0000-7000-8000-00000000b003',
                                 'PASSWORD', array['userid','password']);
    if r.status <> 'SIGNED' then
        raise exception 'FAIL B3: authorisation refused - % %', r.deny_code, r.deny_message;
    end if;

    select * into o from keel.override_register
     where id = '00000000-0000-7000-8000-0000000b0601';
    if o.status <> 'ACTIVE' then
        raise exception 'FAIL B3: expected ACTIVE, got %', o.status;
    end if;

    st := keel.signature_state(r.signature_id);
    if st <> 'VALID' then
        raise exception 'FAIL B3: the authorisation signature reports % rather than VALID. '
                        'If it says UNVERIFIABLE, record_content_hash does not know this '
                        'record type.', st;
    end if;
    raise notice 'PASS B3: authorised by %, signature %', o.authorised_by_printed_name, st;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B4: the compensating measures are covered by that signature and '
\echo '        cannot be quietly edited ---'
do $$
begin
    begin
        update keel.override_register
           set compensating_measures = 'none required'
         where id = '00000000-0000-7000-8000-0000000b0601';
        raise exception 'FAIL B4: compensating measures were edited after authorisation';
    exception when sqlstate '23001' then
        raise notice 'PASS B4: refused - the signature covers them';
    end;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B5: a failed proof test does NOT restart the interval ---'
-- The single most important rule in the module. A test that found the
-- function broken is evidence it was unavailable, not evidence it was
-- checked.
do $$
declare
    r        keel.sign_result;
    v_before timestamptz;
    v_after  timestamptz;
    f        keel.safety_function%rowtype;
begin
    select next_due_at into v_before from keel.safety_function
     where id = '00000000-0000-7000-8000-0000000b0501';

    r := keel.record_proof_test('00000000-0000-7000-8000-0000000b0501',
                                '00000000-0000-7000-8000-00000000b002',
                                'PT-PROC-101', now() - interval '1 hour',
                                'FAIL',
                                'Transmitter PT-101 read 6.2 barg against a 6.9 barg '
                                'reference; trip did not initiate at setpoint.',
                                92.0, 'PASSWORD', array['userid','password']);
    if r.status <> 'SIGNED' then
        raise exception 'FAIL B5: recording the test was refused - % %', r.deny_code, r.deny_message;
    end if;

    select next_due_at into v_after from keel.safety_function
     where id = '00000000-0000-7000-8000-0000000b0501';
    select * into f from keel.safety_function where id = '00000000-0000-7000-8000-0000000b0501';

    if v_after > v_before then
        raise exception 'FAIL B5: a FAILED proof test pushed the due date from % to %. '
                        'The clock must only move on a PASS.', v_before, v_after;
    end if;
    if f.status <> 'IMPAIRED' then
        raise exception 'FAIL B5: a failed test left the function %, not IMPAIRED', f.status;
    end if;
    raise notice 'PASS B5: still due % and the function is IMPAIRED', v_after::date;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B6: a test that did not pass must say what was found ---'
do $$
declare r keel.sign_result;
begin
    r := keel.record_proof_test('00000000-0000-7000-8000-0000000b0501',
                                '00000000-0000-7000-8000-00000000b002',
                                'PT-PROC-101', now(), 'FAIL', null, 92.0,
                                'PASSWORD', array['userid','password']);
    if r.status <> 'DENIED' or r.deny_code <> 'FINDINGS_REQUIRED' then
        raise exception 'FAIL B6: accepted a failed test with no findings (%)', r.deny_code;
    end if;
    raise notice 'PASS B6: refused - %', r.deny_message;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B7: the performer cannot verify their own proof test ---'
do $$
declare
    r     keel.sign_result;
    v_id  uuid;
begin
    select id into v_id from keel.proof_test
     where safety_function_id = '00000000-0000-7000-8000-0000000b0501'
     order by performed_at desc limit 1;

    r := keel.verify_proof_test(v_id, '00000000-0000-7000-8000-00000000b002',
                                'PASSWORD', array['userid','password']);
    if r.status <> 'DENIED' or r.deny_code <> 'SELF_VERIFICATION' then
        raise exception 'FAIL B7: self-verification allowed (%)', r.deny_code;
    end if;

    r := keel.verify_proof_test(v_id, '00000000-0000-7000-8000-00000000b001',
                                'PASSWORD', array['userid','password']);
    if r.status <> 'SIGNED' then
        raise exception 'FAIL B7: independent verification refused - %', r.deny_message;
    end if;
    raise notice 'PASS B7: refused self-verification, accepted an independent one';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B8: PSM 1910.119(j)(4)(iv) - all five fields, or no record ---'
do $$
declare v_missing text := '';
begin
    -- The regulation enumerates exactly five. Each must be NOT NULL.
    select string_agg(c.column_name, ', ') into v_missing
      from information_schema.columns c
     where c.table_schema = 'keel' and c.table_name = 'mi_inspection'
       and c.column_name in ('inspected_at','performed_by_printed_name',
                             'equipment_identifier','test_description','results')
       and c.is_nullable = 'YES';

    if v_missing is not null then
        raise exception
            'FAIL B8: 1910.119(j)(4)(iv) fields are nullable: %. A record missing any '
            'of them is not the record the rule asks for.', v_missing;
    end if;
    raise notice 'PASS B8: date, person, equipment identifier, description and results '
                 'are all NOT NULL';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B9: an open deficiency bars the equipment from further use ---'
insert into keel.mi_inspection
    (id, tenant_id, asset_id, inspected_at, performed_by, performed_by_printed_name,
     equipment_identifier, test_description, results, inspection_type, rages_ref, outcome,
     measured_value, measured_uom, acceptable_min)
values ('00000000-0000-7000-8000-0000000b0701', :TENANT,
        '00000000-0000-7000-8000-0000000b0a01', now() - interval '2 days',
        :TECH, 'Arjun Technician',
        'V-101 SN 4471-88', 'Ultrasonic wall thickness survey, 12 CMLs, API 510',
        'Minimum reading 6.1 mm at CML-07 against a 7.4 mm t-min. Eleven other CMLs '
        'above t-min.',
        'NDT_UT', 'API 510', 'DEFICIENT', 6.1, 'mm', 7.4);

insert into keel.mi_deficiency
    (id, tenant_id, asset_id, mi_inspection_id, equipment_identifier, description,
     acceptable_limit, measured, severity, raised_by)
values ('00000000-0000-7000-8000-0000000b0801', :TENANT,
        '00000000-0000-7000-8000-0000000b0a01',
        '00000000-0000-7000-8000-0000000b0701',
        'V-101 SN 4471-88',
        'Wall thickness at CML-07 below t-min',
        '7.4 mm (t-min)', '6.1 mm', 'HIGH', :TECH);

do $$
declare v record;
begin
    select * into v from keel.asset_use_blocked('00000000-0000-7000-8000-0000000b0a01');
    if v.deficiency_id is null then
        raise exception 'FAIL B9: an open deficiency did not bar the equipment from use';
    end if;
    raise notice 'PASS B9: blocked - %', v.reason;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B10: continued operation needs compensating measures AND an expiry ---'
do $$
declare r keel.sign_result;
begin
    r := keel.authorise_continued_operation(
            '00000000-0000-7000-8000-0000000b0801',
            '00000000-0000-7000-8000-00000000b003',
            '   ', now() + interval '30 days', 'PASSWORD', array['userid','password']);
    if r.deny_code <> 'COMPENSATING_MEASURES_REQUIRED' then
        raise exception 'FAIL B10a: blank compensating measures accepted (%)', r.deny_code;
    end if;

    r := keel.authorise_continued_operation(
            '00000000-0000-7000-8000-0000000b0801',
            '00000000-0000-7000-8000-00000000b003',
            'Pressure reduced to 4 barg; CML-07 monitored weekly; replacement '
            'spool ordered', null, 'PASSWORD', array['userid','password']);
    if r.deny_code <> 'EXPIRY_REQUIRED' then
        raise exception 'FAIL B10b: open-ended authorisation accepted (%)', r.deny_code;
    end if;

    r := keel.authorise_continued_operation(
            '00000000-0000-7000-8000-0000000b0801',
            '00000000-0000-7000-8000-00000000b003',
            'Pressure reduced to 4 barg; CML-07 monitored weekly; replacement '
            'spool ordered', now() + interval '30 days',
            'PASSWORD', array['userid','password']);
    if r.status <> 'SIGNED' then
        raise exception 'FAIL B10c: a complete authorisation was refused - %', r.deny_message;
    end if;

    if exists (select 1 from keel.asset_use_blocked('00000000-0000-7000-8000-0000000b0a01')) then
        raise exception 'FAIL B10d: equipment still barred after a valid temporary '
                        'authorisation';
    end if;
    raise notice 'PASS B10: refused blank measures and an open-ended expiry; accepted '
                 'the documented one';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B11: THE GATE - an overdue proof test blocks shift handover ---'
insert into keel.schedule_pattern (id, tenant_id, code, name, tz_id, created_by)
values ('00000000-0000-7000-8000-0000000b0901', :TENANT, 'BH-3X8', 'Beachhead 3x8',
        'Asia/Kolkata', :ADMIN);
insert into keel.shift_definition
    (tenant_id, schedule_pattern_id, ordinal, code, start_local, duration)
values (:TENANT, '00000000-0000-7000-8000-0000000b0901', 1, 'A', '06:00', interval '8 hours'),
       (:TENANT, '00000000-0000-7000-8000-0000000b0901', 2, 'B', '14:00', interval '8 hours');

-- Materialised through the real engine rather than inserted by hand, so the
-- gate is proven against shifts of the kind the plant actually gets.
select keel.materialise_shifts('00000000-0000-7000-8000-0000000b0901',
                               '00000000-0000-7000-8000-0000000b0a01',
                               '2026-08-09', '2026-08-09');

insert into keel.handover
    (id, tenant_id, from_shift_instance_id, to_shift_instance_id, scope_asset_id,
     method, prepared_started_at)
select '00000000-0000-7000-8000-0000000b0c01', :TENANT,
       (select id from keel.shift_instance
         where shift_code = 'A' and local_date = '2026-08-09'),
       (select id from keel.shift_instance
         where shift_code = 'B' and local_date = '2026-08-09'),
       '00000000-0000-7000-8000-0000000b0a01', 'FACE_TO_FACE',
       now() - interval '40 minutes';

do $$
declare
    n int;
    v record;
    found_proof_test boolean := false;
    found_override   boolean := false;
    found_equipment  boolean := false;
begin
    n := keel.compose_handover('00000000-0000-7000-8000-0000000b0c01');
    raise notice '        composed % item(s) automatically', n;

    for v in select * from keel.handover_blocking_exceptions(
                              '00000000-0000-7000-8000-0000000b0c01') loop
        raise notice '        BLOCKS: % / % - %', v.category, v.title, v.reason;
        if v.category = 'PROOF_TEST' then found_proof_test := true; end if;
        if v.category = 'OVERRIDE'   then found_override   := true; end if;
        if v.category = 'EQUIPMENT'  then found_equipment  := true; end if;
    end loop;

    if not found_proof_test then
        raise exception
            'FAIL B11: an overdue proof test did NOT block the handover. This is the '
            'item 13 gate.';
    end if;
    raise notice 'PASS B11: the overdue proof test blocks the handover';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B12: and the outgoing operator actually cannot sign ---'
do $$
declare r keel.sign_result;
begin
    r := keel.hand_over('00000000-0000-7000-8000-0000000b0c01',
                        '00000000-0000-7000-8000-00000000b002',
                        'PASSWORD', array['userid','password']);
    if r.status <> 'DENIED' or r.deny_code <> 'BLOCKING_EXCEPTION' then
        raise exception 'FAIL B12: the handover was signed despite a blocking exception (%)',
                        r.status;
    end if;
    raise notice 'PASS B12: refused - %', r.deny_message;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B13: the plant can choose to hand over across it, and that choice '
\echo '         is recorded rather than assumed ---'
do $$
declare n int;
begin
    -- Remove OVERDUE_PROOF_TEST from this pattern's blocking rules. A plant
    -- that wants to do this should have to say so; the point of the test is
    -- that it is configuration, not a hardcoded assumption.
    update keel.schedule_pattern
       set blocking_exceptions = array_remove(blocking_exceptions, 'OVERDUE_PROOF_TEST')
     where id = '00000000-0000-7000-8000-0000000b0901';

    select count(*) into n
      from keel.handover_blocking_exceptions('00000000-0000-7000-8000-0000000b0c01')
     where category = 'PROOF_TEST';

    if n <> 0 then
        raise exception 'FAIL B13: the rule is not configurable - % proof test block(s) '
                        'remain after removing the rule', n;
    end if;
    raise notice 'PASS B13: configurable per schedule pattern, and the item is still '
                 'on the handover for the incoming crew to acknowledge';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B14: the overdue proof test is still an item, even when not blocking ---'
-- Removing a blocking rule must not remove the FACT from the handover. An
-- AUTO item cannot be deleted; that is the whole design.
do $$
declare n int;
begin
    select count(*) into n from keel.handover_item
     where handover_id = '00000000-0000-7000-8000-0000000b0c01'
       and ref_type = 'safety_function';
    if n = 0 then
        raise exception 'FAIL B14: the overdue proof test vanished from the handover '
                        'when it stopped blocking';
    end if;
    raise notice 'PASS B14: % safety-function item(s) still carried to the incoming crew', n;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B15: a deviation cannot be closed by its own investigator ---'
insert into keel.deviation
    (id, tenant_id, asset_id, shift_instance_id, occurred_from_utc, classification,
     category, title, description, immediate_action, raised_by, raised_by_printed_name,
     status, root_cause, investigated_by, investigated_at)
select '00000000-0000-7000-8000-0000000b0d01', :TENANT,
        '00000000-0000-7000-8000-0000000b0a01',
        (select id from keel.shift_instance
          where shift_code = 'A' and local_date = '2026-08-09'),
        now() - interval '4 hours', 'MAJOR', 'SAFETY_SYSTEM',
        'High-pressure trip failed proof test',
        'SIF-101 did not initiate at setpoint during scheduled proof testing.',
        'Plant held at reduced rate; continuous manned watch established on local '
        'gauge; bypass raised and authorised.',
        :TECH, 'Arjun Technician', 'INVESTIGATED',
        'Transmitter drift beyond calibration tolerance; last calibration 18 months '
        'ago against a 12-month schedule.',
        :ENG, now() - interval '1 hour';

do $$
declare r keel.sign_result;
begin
    r := keel.close_deviation('00000000-0000-7000-8000-0000000b0d01',
                              '00000000-0000-7000-8000-00000000b001',
                              'PASSWORD', array['userid','password']);
    if r.status <> 'DENIED' or r.deny_code <> 'SELF_VERIFICATION' then
        raise exception 'FAIL B15: the investigator closed their own deviation (%)', r.deny_code;
    end if;

    r := keel.close_deviation('00000000-0000-7000-8000-0000000b0d01',
                              '00000000-0000-7000-8000-00000000b003',
                              'PASSWORD', array['userid','password']);
    if r.status <> 'SIGNED' then
        raise exception 'FAIL B15: independent closure refused - %', r.deny_message;
    end if;
    raise notice 'PASS B15: refused self-closure, accepted an independent verification';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B16: an override extension is bounded ---'
do $$
declare v text;
begin
    v := keel.extend_override('00000000-0000-7000-8000-0000000b0601',
                              '00000000-0000-7000-8000-00000000b003',
                              now() + interval '16 hours', null);
    if v not like 'REASON_REQUIRED%' then
        raise exception 'FAIL B16a: extended with no reason (%)', v;
    end if;

    v := keel.extend_override('00000000-0000-7000-8000-0000000b0601',
                              '00000000-0000-7000-8000-00000000b003',
                              now() + interval '16 hours', 'Spare transmitter delayed');
    if v <> 'EXTENDED' then raise exception 'FAIL B16b: %', v; end if;

    v := keel.extend_override('00000000-0000-7000-8000-0000000b0601',
                              '00000000-0000-7000-8000-00000000b003',
                              now() + interval '24 hours', 'Still delayed');
    if v <> 'EXTENDED' then raise exception 'FAIL B16c: %', v; end if;

    -- Third extension: past the limit. The answer is a new risk assessment,
    -- not another quiet extension.
    v := keel.extend_override('00000000-0000-7000-8000-0000000b0601',
                              '00000000-0000-7000-8000-00000000b003',
                              now() + interval '48 hours', 'And still delayed');
    if v not like 'LIMIT_REACHED%' then
        raise exception 'FAIL B16d: extended past the limit (%)', v;
    end if;
    raise notice 'PASS B16: two extensions allowed, the third refused - %', v;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B17: overrides are never deleted ---'
do $$
begin
    begin
        delete from keel.override_register
         where id = '00000000-0000-7000-8000-0000000b0601';
        raise exception 'FAIL B17: an override was deleted';
    exception when sqlstate '23001' then
        raise notice 'PASS B17: refused - the record that a protection was once bypassed '
                     'is the point';
    end;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- B18: signature_state can verify every record type it signs ---'
-- The regression for the defect found in 0019: signature_state used to
-- report VALID for anything that was not a log entry, because comparing
-- against NULL fell through to the ELSE branch.
do $$
declare
    s        record;
    n        int := 0;
    bad      text := '';
begin
    for s in select id, record_type from keel.signature
              where record_type <> 'log_entry'
    loop
        if keel.signature_state(s.id) = 'UNVERIFIABLE' then
            bad := bad || s.record_type || ' ';
        end if;
        n := n + 1;
    end loop;

    if n = 0 then
        raise exception 'FAIL B18: no non-entry signatures exist, so this proves nothing';
    end if;
    if bad <> '' then
        raise exception 'FAIL B18: record_content_hash does not know how to verify: %', bad;
    end if;
    raise notice 'PASS B18: % non-entry signature(s), all genuinely verified', n;
end $$;

rollback;

\echo ''
\echo '=== BEACHHEAD MODULE TESTS PASSED ==='
