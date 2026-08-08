-- =====================================================================
-- Shift engine acceptance tests (build-order item 8 gate)
-- =====================================================================
-- THE GATE: with PRESERVE_WALL_CLOCK a 22:00-06:00 night shift is NINE
-- hours on the fall-back night and SEVEN on spring-forward. A system that
-- assumes eight reports false missed rounds twice a year, in every plant,
-- forever.
--
-- US 2026 transitions (America/Chicago):
--   spring forward  Sun 8 Mar 2026, 02:00 -> 03:00 local
--   fall back       Sun 1 Nov 2026, 02:00 -> 01:00 local
-- =====================================================================

\set ON_ERROR_STOP on
\set TENANT '''00000000-0000-7000-8000-00000000000a'''
\set ACTOR  '''00000000-0000-7000-8000-0000000000f1'''

do $$
begin
    if current_user <> 'keel_app' then
        raise exception 'Must run as keel_app, not %', current_user;
    end if;
end $$;

begin;
set local app.tenant_id = :TENANT;
set local app.actor_id  = :ACTOR;
set local app.actor_printed_name = 'Shift Test';

\echo ''
\echo '--- S0: a US plant on a 3x8 continental pattern ---'
insert into keel.asset (id, tenant_id, level_role, code, name, tz_id, created_by)
values ('00000000-0000-7000-8000-00000000a001', :TENANT, 'SITE', 'TXCITY', 'Texas Plant',
        'America/Chicago', :ACTOR);

insert into keel.schedule_pattern (id, tenant_id, code, name, tz_id, dst_policy, created_by)
values ('00000000-0000-7000-8000-00000000a101', :TENANT, '3x8-wall', '3x8 wall clock',
        'America/Chicago', 'PRESERVE_WALL_CLOCK', :ACTOR),
       ('00000000-0000-7000-8000-00000000a102', :TENANT, '3x8-fixed', '3x8 fixed duration',
        'America/Chicago', 'PRESERVE_DURATION', :ACTOR);

insert into keel.shift_definition (tenant_id, schedule_pattern_id, ordinal, code, start_local, duration)
values (:TENANT, '00000000-0000-7000-8000-00000000a101', 1, 'A', '06:00', interval '8 hours'),
       (:TENANT, '00000000-0000-7000-8000-00000000a101', 2, 'B', '14:00', interval '8 hours'),
       (:TENANT, '00000000-0000-7000-8000-00000000a101', 3, 'C', '22:00', interval '8 hours'),
       (:TENANT, '00000000-0000-7000-8000-00000000a102', 3, 'C', '22:00', interval '8 hours');

do $$ begin raise notice 'PASS S0: pattern defined in local wall clock + IANA zone'; end $$;

\echo ''
\echo '--- S1: a normal night is 8 hours ---'
select keel.materialise_shifts('00000000-0000-7000-8000-00000000a101',
                               '00000000-0000-7000-8000-00000000a001',
                               '2026-06-15', '2026-06-15');
do $$
declare h numeric;
begin
    select keel.shift_hours(s) into h from keel.shift_instance s
     where shift_code = 'C' and local_date = '2026-06-15';
    if h <> 8 then raise exception 'FAIL S1: expected 8h, got %', h; end if;
    raise notice 'PASS S1: ordinary night = % hours', h;
end $$;

\echo ''
\echo '--- S2: THE GATE - fall-back night is NINE hours ---'
select keel.materialise_shifts('00000000-0000-7000-8000-00000000a101',
                               '00000000-0000-7000-8000-00000000a001',
                               '2026-10-31', '2026-10-31');
do $$
declare s keel.shift_instance%rowtype; h numeric;
begin
    select * into s from keel.shift_instance
     where shift_code = 'C' and local_date = '2026-10-31';
    h := keel.shift_hours(s);
    if h <> 9 then
        raise exception 'FAIL S2: fall-back night should be 9h, got %h (% to %)',
            h, s.starts_at_utc, s.ends_at_utc;
    end if;
    if s.start_offset_min = s.end_offset_min then
        raise exception 'FAIL S2: offset did not change across the transition (% / %)',
            s.start_offset_min, s.end_offset_min;
    end if;
    raise notice 'PASS S2: 22:00-06:00 on the fall-back night = % hours (offset % -> %)',
                 h, s.start_offset_min, s.end_offset_min;
end $$;

\echo ''
\echo '--- S3: THE GATE - spring-forward night is SEVEN hours ---'
select keel.materialise_shifts('00000000-0000-7000-8000-00000000a101',
                               '00000000-0000-7000-8000-00000000a001',
                               '2026-03-07', '2026-03-07');
do $$
declare s keel.shift_instance%rowtype; h numeric;
begin
    select * into s from keel.shift_instance
     where shift_code = 'C' and local_date = '2026-03-07';
    h := keel.shift_hours(s);
    if h <> 7 then
        raise exception 'FAIL S3: spring-forward night should be 7h, got %h (% to %)',
            h, s.starts_at_utc, s.ends_at_utc;
    end if;
    raise notice 'PASS S3: 22:00-06:00 on the spring-forward night = % hours (offset % -> %)',
                 h, s.start_offset_min, s.end_offset_min;
end $$;

\echo ''
\echo '--- S4: PRESERVE_DURATION keeps 8 hours and moves the local boundary ---'
select keel.materialise_shifts('00000000-0000-7000-8000-00000000a102',
                               '00000000-0000-7000-8000-00000000a001',
                               '2026-10-31', '2026-10-31');
do $$
declare h numeric;
begin
    select keel.shift_hours(s) into h from keel.shift_instance s
     where s.schedule_pattern_id = '00000000-0000-7000-8000-00000000a102'
       and s.local_date = '2026-10-31';
    if h <> 8 then raise exception 'FAIL S4: expected 8h under PRESERVE_DURATION, got %', h; end if;
    raise notice 'PASS S4: PRESERVE_DURATION night = % hours (policy is a choice, not a bug)', h;
end $$;

\echo ''
\echo '--- S5: consecutive shifts abut exactly - no gap, no overlap ---'
select keel.materialise_shifts('00000000-0000-7000-8000-00000000a101',
                               '00000000-0000-7000-8000-00000000a001',
                               '2026-11-01', '2026-11-01');
do $$
declare gaps int;
begin
    select count(*) into gaps
      from (select s.starts_at_utc, s.ends_at_utc,
                   lead(s.starts_at_utc) over (order by s.starts_at_utc) as next_start
              from keel.shift_instance s
             where s.schedule_pattern_id = '00000000-0000-7000-8000-00000000a101'
               and s.local_date in ('2026-10-31','2026-11-01')) x
     where next_start is not null and next_start <> ends_at_utc;
    if gaps > 0 then raise exception 'FAIL S5: % boundary gap(s)/overlap(s)', gaps; end if;
    raise notice 'PASS S5: every shift boundary abuts exactly, including across the transition';
end $$;

\echo ''
\echo '--- S6: materialisation is idempotent ---'
do $$
declare n int;
begin
    n := keel.materialise_shifts('00000000-0000-7000-8000-00000000a101',
                                 '00000000-0000-7000-8000-00000000a001',
                                 '2026-06-15', '2026-06-15');
    if n <> 0 then raise exception 'FAIL S6: re-materialising created % instance(s)', n; end if;
    raise notice 'PASS S6: re-running created nothing';
end $$;

\echo ''
\echo '--- S7: a local start time that does not exist is a config error ---'
insert into keel.schedule_pattern (id, tenant_id, code, name, tz_id, created_by)
values ('00000000-0000-7000-8000-00000000a103', :TENANT, 'bad-start', 'Starts in the skipped hour',
        'America/Chicago', :ACTOR);
insert into keel.shift_definition (tenant_id, schedule_pattern_id, ordinal, code, start_local, duration)
values (:TENANT, '00000000-0000-7000-8000-00000000a103', 1, 'X', '02:30', interval '8 hours');
do $$
begin
    perform keel.materialise_shifts('00000000-0000-7000-8000-00000000a103',
                                    '00000000-0000-7000-8000-00000000a001',
                                    '2026-03-08', '2026-03-08');
    raise exception 'FAIL S7: a shift starting in the skipped hour was materialised';
exception
    when check_violation then
        raise notice 'PASS S7: 02:30 on spring-forward day rejected as non-existent';
end $$;

\echo ''
\echo '--- S8: an offset masquerading as a zone is rejected ---'
do $$
begin
    insert into keel.schedule_pattern (tenant_id, code, name, tz_id, created_by)
    values ('00000000-0000-7000-8000-00000000000a', 'bad-tz', 'Offset', '+05:30',
            '00000000-0000-7000-8000-0000000000f1');
    raise exception 'FAIL S8: a fixed offset was accepted as a time zone';
exception
    when check_violation then raise notice 'PASS S8: +05:30 rejected - an offset is not a zone';
end $$;

\echo ''
\echo '--- S9: rounds are due at real elapsed offsets, and missed is detected ---'
insert into keel.template (id, tenant_id, code, name, created_by)
values ('00000000-0000-7000-8000-00000000c201', :TENANT, 'night-round', 'Night Round', :ACTOR);
insert into keel.round_schedule (id, tenant_id, code, name, template_id, schedule_pattern_id,
                                 scope_asset_id, offsets_into_shift, grace, created_by)
values ('00000000-0000-7000-8000-00000000a201', :TENANT, 'night-hourly', 'Night hourly',
        '00000000-0000-7000-8000-00000000c201', '00000000-0000-7000-8000-00000000a101',
        '00000000-0000-7000-8000-00000000a001',
        array[interval '0', interval '4 hours', interval '8 hours 30 minutes'],
        interval '30 minutes', :ACTOR);

do $$
declare si uuid; n int; due_second timestamptz; starts timestamptz;
begin
    select id, starts_at_utc into si, starts from keel.shift_instance
     where shift_code = 'C' and local_date = '2026-10-31';

    n := keel.materialise_rounds(si);
    -- The 8h30m offset still falls inside the NINE hour fall-back night, so
    -- all three are scheduled. On an ordinary 8h night it would be skipped.
    if n <> 3 then raise exception 'FAIL S9: expected 3 round steps, got %', n; end if;

    select due_at_utc into due_second from keel.round_instance
     where shift_instance_id = si and step_ordinal = 2;
    if due_second <> starts + interval '4 hours' then
        raise exception 'FAIL S9: step 2 due at %, expected %', due_second, starts + interval '4 hours';
    end if;
    raise notice 'PASS S9: % steps scheduled; step 2 due exactly 4 real hours in', n;
end $$;

do $$
declare si uuid; n int;
begin
    select id into si from keel.shift_instance
     where shift_code = 'C' and local_date = '2026-06-15';
    perform keel.materialise_rounds(si);
    -- 8h30m lies beyond an ordinary 8h night and must NOT be scheduled into
    -- the next crew's watch.
    select count(*) into n from keel.round_instance where shift_instance_id = si;
    if n <> 2 then raise exception 'FAIL S9b: expected 2 steps on an 8h night, got %', n; end if;
    raise notice 'PASS S9b: the 8h30m step is skipped on an ordinary night, not pushed to the next shift';
end $$;

\echo ''
\echo '--- S10: overdue rounds are flagged as missed ---'
do $$
declare n int;
begin
    n := keel.flag_missed_rounds('2027-01-01T00:00:00Z');
    if n < 3 then raise exception 'FAIL S10: expected several missed, got %', n; end if;
    if exists (select 1 from keel.round_instance where status = 'PLANNED'
                and grace_until_utc < '2027-01-01T00:00:00Z') then
        raise exception 'FAIL S10: an overdue round is still PLANNED';
    end if;
    raise notice 'PASS S10: % overdue round step(s) flagged MISSED', n;
end $$;

rollback;

\echo ''
\echo '=== SHIFT / DST TESTS PASSED ==='
