-- =====================================================================
-- Offline sync acceptance tests (build-order item 9b gate)
-- =====================================================================
-- THE GATE, and the whole philosophical difference from last-write-wins:
-- two devices recording the same parameter at the same minute produce TWO
-- FACTS, and neither overwrites the other.
-- =====================================================================

\set ON_ERROR_STOP on
\set TENANT '''00000000-0000-7000-8000-00000000000a'''
\set AUTHOR '''00000000-0000-7000-8000-0000000000f1'''
\set APPROVER '''00000000-0000-7000-8000-0000000000f2'''
\set OP1 '''00000000-0000-7000-8000-0000000000d1'''
\set OP2 '''00000000-0000-7000-8000-0000000000d2'''
\set DEV1 '''00000000-0000-7000-8000-00000000e001'''
\set DEV2 '''00000000-0000-7000-8000-00000000e002'''

do $$
begin
    if current_user <> 'keel_app' then
        raise exception 'Must run as keel_app, not %', current_user;
    end if;
end $$;

begin;
set local app.tenant_id = :TENANT;
set local app.actor_id  = :AUTHOR;
set local app.actor_printed_name = 'Sync Test';

\echo ''
\echo '--- Y0: publish a template and register two devices ---'
select keel.seed_default_uoms(:TENANT);

insert into keel.asset (id, tenant_id, level_role, asset_type, code, name, tz_id, created_by)
values ('00000000-0000-7000-8000-00000000f101', :TENANT, 'WORK_UNIT', 'BOILER',
        'SYNC-BLR', 'Sync Boiler', 'Asia/Kolkata', :AUTHOR);

insert into keel.parameter_def (id, tenant_id, code, name, data_type, uom_id,
                                lsl, usl, alert_hi, created_by)
values ('00000000-0000-7000-8000-00000000b301', :TENANT, 'sync_pressure', 'Pressure', 'NUMERIC',
        (select id from keel.uom where code='bar' and tenant_id=:TENANT), 0, 12, 9.5, :AUTHOR);

insert into keel.template (id, tenant_id, code, name, created_by)
values ('00000000-0000-7000-8000-00000000c301', :TENANT, 'sync-round', 'Sync Round', :AUTHOR);
insert into keel.template_version (id, tenant_id, template_id, version, created_by)
values ('00000000-0000-7000-8000-00000000d301', :TENANT,
        '00000000-0000-7000-8000-00000000c301', 1, :AUTHOR);
insert into keel.section (id, tenant_id, template_version_id, ordinal, code, title)
values ('00000000-0000-7000-8000-00000000e301', :TENANT,
        '00000000-0000-7000-8000-00000000d301', 1, 'main', 'Main');
insert into keel.template_parameter (id, tenant_id, section_id, parameter_def_id, ordinal)
values ('00000000-0000-7000-8000-00000000a301', :TENANT,
        '00000000-0000-7000-8000-00000000e301',
        '00000000-0000-7000-8000-00000000b301', 1);

update keel.template_version set status='IN_REVIEW' where id='00000000-0000-7000-8000-00000000d301';
update keel.template_version set status='APPROVED', approved_by=:APPROVER, approved_at=now()
 where id='00000000-0000-7000-8000-00000000d301';
select keel.publish_template_version('00000000-0000-7000-8000-00000000d301', :APPROVER,
                                     '2026-01-01T00:00:00Z');

insert into keel.device (id, tenant_id, label, platform, registered_by)
values (:DEV1, :TENANT, 'Zebra TC22 #1', 'android', :AUTHOR),
       (:DEV2, :TENANT, 'Zebra TC22 #2', 'android', :AUTHOR);

do $$ begin raise notice 'PASS Y0: template published, 2 devices registered'; end $$;

-- helper: build an ENTRY_SUBMIT payload
create or replace function pg_temp.mk_payload(p_entry_id uuid, p_value numeric, p_observed text)
returns jsonb language sql as $$
  select jsonb_build_object(
    'entry', jsonb_build_object(
        'id', p_entry_id,
        'templateVersionId', '00000000-0000-7000-8000-00000000d301',
        'assetId', '00000000-0000-7000-8000-00000000f101',
        'observedAtUtc', p_observed,
        'observedOffsetMin', 330,
        'observedTz', 'Asia/Kolkata',
        'enteredBy', '00000000-0000-7000-8000-0000000000f3',
        'enteredByPrintedName', 'Field Operator',
        'scanVerified', true),
    'values', jsonb_build_array(jsonb_build_object(
        'templateParameterId', '00000000-0000-7000-8000-00000000a301',
        'numValue', p_value)));
$$;

\echo ''
\echo '--- Y1: a submitted operation is ACCEPTED and creates the entry ---'
do $$
declare r keel.operation_receipt%rowtype;
begin
    r := keel.ingest_operation(
        '00000000-0000-7000-8000-000000009001',
        '00000000-0000-7000-8000-00000000e001', 'ENTRY_SUBMIT', 1, clock_timestamp(),
        pg_temp.mk_payload('01900000-0000-7000-8000-00000000a001', 9.8,
                           '2026-04-10T06:00:00Z'));
    if r.status <> 'ACCEPTED' then
        raise exception 'FAIL Y1: status % (%)', r.status, r.reject_message;
    end if;
    if (select count(*) from keel.log_entry
         where id = '01900000-0000-7000-8000-00000000a001') <> 1 then
        raise exception 'FAIL Y1: entry not created';
    end if;
    if (select breach_level from keel.parameter_value
         where entry_id = '01900000-0000-7000-8000-00000000a001') <> 'ALERT' then
        raise exception 'FAIL Y1: value not classified on ingest';
    end if;
    raise notice 'PASS Y1: ACCEPTED, entry created, 9.8 bar classified ALERT';
end $$;

\echo ''
\echo '--- Y2: THE IDEMPOTENCY GATE - resubmitting is a no-op ---'
do $$
declare r keel.operation_receipt%rowtype; n int;
begin
    -- Exactly what a phone does when it loses the response and retries.
    r := keel.ingest_operation(
        '00000000-0000-7000-8000-000000009001',
        '00000000-0000-7000-8000-00000000e001', 'ENTRY_SUBMIT', 1, clock_timestamp(),
        pg_temp.mk_payload('01900000-0000-7000-8000-00000000a001', 9.8,
                           '2026-04-10T06:00:00Z'));
    -- DUPLICATE, not ACCEPTED. The device needs to know it sent this twice.
    -- See migration 0027: the contract declared DUPLICATE and the server
    -- never emitted it, which only an end-to-end run against the real API
    -- could show, because the fake the §C.8 matrix runs against modelled the
    -- protocol correctly and the server did not.
    if r.status <> 'DUPLICATE' then
        raise exception 'FAIL Y2: replay returned % rather than DUPLICATE', r.status;
    end if;

    -- And the STORED receipt is untouched. It says what happened to the
    -- operation; the response says what happened to this submission. Two
    -- different questions, both answered truthfully.
    if (select status from keel.operation_receipt
         where id = '00000000-0000-7000-8000-000000009001') <> 'ACCEPTED' then
        raise exception 'FAIL Y2: the stored receipt was rewritten by a replay';
    end if;

    select count(*) into n from keel.log_entry
     where id = '01900000-0000-7000-8000-00000000a001';
    if n <> 1 then raise exception 'FAIL Y2: % entries after replay', n; end if;

    select count(*) into n from keel.parameter_value
     where entry_id = '01900000-0000-7000-8000-00000000a001';
    if n <> 1 then raise exception 'FAIL Y2: % values after replay', n; end if;

    raise notice 'PASS Y2: replay reported DUPLICATE, stored receipt unchanged, '
                 'still 1 entry and 1 value';
end $$;

\echo ''
\echo '--- Y3: THE GATE - two devices, same parameter, same minute = TWO FACTS ---'
do $$
declare r keel.operation_receipt%rowtype; n int;
begin
    r := keel.ingest_operation(
        '00000000-0000-7000-8000-000000009002',
        '00000000-0000-7000-8000-00000000e002', 'ENTRY_SUBMIT', 1, clock_timestamp(),
        pg_temp.mk_payload('01900000-0000-7000-8000-00000000a002', 8.4,
                           '2026-04-10T06:00:00Z'));
    if r.status <> 'ACCEPTED' then raise exception 'FAIL Y3: %', r.reject_message; end if;

    select count(*) into n from keel.parameter_value v
      join keel.log_entry e on e.id = v.entry_id
     where e.observed_at_utc = '2026-04-10T06:00:00Z'
       and v.parameter_def_id = '00000000-0000-7000-8000-00000000b301';

    if n <> 2 then
        raise exception 'FAIL Y3: expected 2 independent readings, found % - '
                        'something merged them', n;
    end if;
    -- Neither reading was altered.
    if not exists (select 1 from keel.parameter_value where num_value = 9.8)
       or not exists (select 1 from keel.parameter_value where num_value = 8.4) then
        raise exception 'FAIL Y3: one reading overwrote the other';
    end if;
    raise notice 'PASS Y3: 9.8 and 8.4 both stand - two facts, not a merge conflict';
end $$;

\echo ''
\echo '--- Y4: an unregistered device is REJECTED, not trusted (11.10(h)) ---'
do $$
declare r keel.operation_receipt%rowtype;
begin
    r := keel.ingest_operation(
        '00000000-0000-7000-8000-000000009003',
        '00000000-0000-7000-8000-0000000000ff', 'ENTRY_SUBMIT', 1, clock_timestamp(),
        pg_temp.mk_payload('01900000-0000-7000-8000-00000000a003', 5, '2026-04-10T07:00:00Z'));
    if r.status <> 'REJECTED' or r.reject_code <> 'UNKNOWN_DEVICE' then
        raise exception 'FAIL Y4: got % / %', r.status, r.reject_code;
    end if;
    raise notice 'PASS Y4: unknown device rejected with a reason a technician can act on';
end $$;

\echo ''
\echo '--- Y5: clock skew is flagged, never rejected ---'
do $$
declare r keel.operation_receipt%rowtype;
begin
    r := keel.ingest_operation(
        '00000000-0000-7000-8000-000000009004',
        '00000000-0000-7000-8000-00000000e001', 'ENTRY_SUBMIT', 2,
        clock_timestamp() + interval '4 hours',   -- badly drifted device clock
        pg_temp.mk_payload('01900000-0000-7000-8000-00000000a004', 7, '2026-04-10T08:00:00Z'));

    if r.status <> 'ACCEPTED' then
        raise exception 'FAIL Y5: a skewed clock lost the reading (%)', r.reject_message;
    end if;
    if not r.clock_suspect then raise exception 'FAIL Y5: skew not flagged'; end if;
    if not (select clock_suspect from keel.log_entry
             where id = '01900000-0000-7000-8000-00000000a004') then
        raise exception 'FAIL Y5: flag not carried onto the entry';
    end if;
    raise notice 'PASS Y5: accepted and flagged (skew % ms) - data kept, signal kept',
                 r.clock_skew_ms;
end $$;

\echo ''
\echo '--- Y6: an operation waiting on an absent predecessor parks as WAITING ---'
do $$
declare r keel.operation_receipt%rowtype;
begin
    r := keel.ingest_operation(
        '00000000-0000-7000-8000-000000009005',
        '00000000-0000-7000-8000-00000000e001', 'ENTRY_SUBMIT', 3, clock_timestamp(),
        pg_temp.mk_payload('01900000-0000-7000-8000-00000000a005', 6, '2026-04-10T09:00:00Z'),
        array['00000000-0000-7000-8000-00000000beef']::uuid[]);
    if r.status <> 'WAITING' then
        raise exception 'FAIL Y6: expected WAITING, got %', r.status;
    end if;
    if r.waiting_on[1] <> '00000000-0000-7000-8000-00000000beef' then
        raise exception 'FAIL Y6: the unmet dependency was not reported back';
    end if;
    if exists (select 1 from keel.log_entry where id = '01900000-0000-7000-8000-00000000a005') then
        raise exception 'FAIL Y6: a waiting operation was applied anyway';
    end if;
    raise notice 'PASS Y6: parked as WAITING on %, nothing applied', r.waiting_on;
end $$;

\echo ''
\echo '--- Y7: a device whose counter goes backwards must re-register ---'
do $$
declare r keel.operation_receipt%rowtype; st text;
begin
    -- seq 2 was already used by Y5; a reinstalled or tampered device replays it
    r := keel.ingest_operation(
        '00000000-0000-7000-8000-000000009006',
        '00000000-0000-7000-8000-00000000e001', 'ENTRY_SUBMIT', 2, clock_timestamp(),
        pg_temp.mk_payload('01900000-0000-7000-8000-00000000a006', 6, '2026-04-10T10:00:00Z'));
    if r.status <> 'REJECTED' or r.reject_code <> 'SEQUENCE_REGRESSION' then
        raise exception 'FAIL Y7: got % / %', r.status, r.reject_code;
    end if;
    select status into st from keel.device where id = '00000000-0000-7000-8000-00000000e001';
    if st <> 'REREGISTER_REQUIRED' then
        raise exception 'FAIL Y7: device left in status %', st;
    end if;
    raise notice 'PASS Y7: sequence regression rejected and the device quarantined';
end $$;

\echo ''
\echo '--- Y8: a suspended device cannot sync ---'
do $$
declare r keel.operation_receipt%rowtype;
begin
    r := keel.ingest_operation(
        '00000000-0000-7000-8000-000000009007',
        '00000000-0000-7000-8000-00000000e001', 'ENTRY_SUBMIT', 99, clock_timestamp(),
        pg_temp.mk_payload('01900000-0000-7000-8000-00000000a007', 6, '2026-04-10T11:00:00Z'));
    if r.status <> 'REJECTED' or r.reject_code <> 'DEVICE_NOT_ACTIVE' then
        raise exception 'FAIL Y8: got % / %', r.status, r.reject_code;
    end if;
    raise notice 'PASS Y8: quarantined device refused with its reason attached';
end $$;

\echo ''
\echo '--- Y9: a REJECTED receipt is terminal and stays readable ---'
do $$
begin
    update keel.operation_receipt set status = 'ACCEPTED'
     where id = '00000000-0000-7000-8000-000000009003';
    raise exception 'FAIL Y9: a rejection was rewritten';
exception
    when restrict_violation then
        raise notice 'PASS Y9: a device can always re-read what happened to an operation';
end $$;

\echo ''
\echo '--- Y10: the sync ledger shows every outcome, including the failures ---'
do $$
declare n int; rejected int; waiting int;
begin
    select count(*) into n from keel.sync_ledger;
    select count(*) into rejected from keel.sync_ledger where status = 'REJECTED';
    select count(*) into waiting from keel.sync_ledger where status = 'WAITING';
    if n < 7 then raise exception 'FAIL Y10: only % ledger rows', n; end if;
    if rejected < 3 then raise exception 'FAIL Y10: rejections missing from the ledger'; end if;
    if waiting < 1 then raise exception 'FAIL Y10: waiting operations missing'; end if;
    raise notice 'PASS Y10: % operations visible (% rejected, % waiting) - nothing silently dropped',
                 n, rejected, waiting;
end $$;

rollback;

\echo ''
\echo '=== OFFLINE SYNC TESTS PASSED ==='
