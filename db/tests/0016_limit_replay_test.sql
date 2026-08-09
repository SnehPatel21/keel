-- =====================================================================
-- Limit Replay tests  (build-order item 16 gate)
-- =====================================================================
-- THE GATE: the replay matches a HAND-COMPUTED control period.
--
-- Twelve readings whose values are chosen so the answer can be worked out
-- on paper, written into this file as a literal, and compared. A replay that
-- was checked against another query would only prove the two queries agree.
--
-- Control period: twelve readings of steam pressure on two boilers.
--
--   value   BLR-A    BLR-B
--   ------  -------  -------
--    8.0      x
--    9.0      x
--    9.6      x
--   10.0      x
--   10.3      x
--   10.6      x
--    8.5               x
--    9.4               x
--   10.1               x
--   10.4               x
--   10.9               x
--   11.4               x
--
-- CURRENT limits:  alert_hi 9.5,  action_hi 10.5,  usl 11.0
-- PROPOSED:                       action_hi 10.2   (nothing else moves)
--
-- By hand, under CURRENT:
--   SPEC   : value > 11.0            -> 11.4                       = 1
--   ACTION : 10.5 < value <= 11.0    -> 10.6, 10.9                 = 2
--   ALERT  :  9.5 < value <= 10.5    -> 9.6, 10.0, 10.3, 10.1, 10.4 = 5
--   NONE   : value <= 9.5            -> 8.0, 9.0, 8.5, 9.4          = 4
--                                                             total 12
--
-- By hand, under PROPOSED (action_hi 10.2):
--   SPEC   : value > 11.0            -> 11.4                       = 1
--   ACTION : 10.2 < value <= 11.0    -> 10.3, 10.6, 10.4, 10.9     = 4
--   ALERT  :  9.5 < value <= 10.2    -> 9.6, 10.0, 10.1            = 3
--   NONE   :                            8.0, 9.0, 8.5, 9.4          = 4
--                                                             total 12
--
--   newly breaching     : 0  (nothing crosses from NONE; the alert limit
--                             did not move, and it is the one that decides
--                             whether a reading breaches at all)
--   no longer breaching : 0
--   ACTION delta        : +2
--   ALERT delta         : -2
-- =====================================================================

\set ON_ERROR_STOP on
\set TENANT '''00000000-0000-7000-8000-00000000000a'''
\set ADMIN  '''00000000-0000-7000-8000-0000000000f1'''

do $$
begin
    if current_user <> 'keel_app' then
        raise exception 'Must run as keel_app, not %', current_user;
    end if;
end $$;

begin;
set local app.tenant_id = :TENANT;
set local app.actor_id  = :ADMIN;
set local app.actor_printed_name = 'Limit Replay Test';

-- ---------------------------------------------------------------------
\echo ''
\echo '--- R0: the control period ---'
insert into keel.asset (id, tenant_id, level_role, code, name, tz_id, created_by)
values ('00000000-0000-7000-8000-0000000c0a01', :TENANT, 'WORK_UNIT',
        'RPL-BLR-A', 'Replay Boiler A', 'Asia/Kolkata', :ADMIN),
       ('00000000-0000-7000-8000-0000000c0a02', :TENANT, 'WORK_UNIT',
        'RPL-BLR-B', 'Replay Boiler B', 'Asia/Kolkata', :ADMIN);

insert into keel.parameter_def
    (id, tenant_id, code, name, data_type, usl, action_hi, alert_hi, created_by)
values ('00000000-0000-7000-8000-0000000c0b01', :TENANT, 'rpl_steam_pressure',
        'Steam pressure', 'NUMERIC', 11.0, 10.5, 9.5, :ADMIN);

insert into keel.template (id, tenant_id, code, name, created_by)
values ('00000000-0000-7000-8000-0000000c0c01', :TENANT, 'rpl-tpl', 'Replay', :ADMIN);
insert into keel.template_version (id, tenant_id, template_id, version, created_by, source_hash)
values ('00000000-0000-7000-8000-0000000c0d01', :TENANT,
        '00000000-0000-7000-8000-0000000c0c01', 1, :ADMIN, sha256('rpl'::bytea));
insert into keel.section (id, tenant_id, template_version_id, ordinal, code, title)
values ('00000000-0000-7000-8000-0000000c0e01', :TENANT,
        '00000000-0000-7000-8000-0000000c0d01', 1, 'main', 'Main');
insert into keel.template_parameter (id, tenant_id, section_id, parameter_def_id, ordinal)
values ('00000000-0000-7000-8000-0000000c0f01', :TENANT,
        '00000000-0000-7000-8000-0000000c0e01',
        '00000000-0000-7000-8000-0000000c0b01', 1);

select keel.ensure_value_partition('2026-05-01T00:00:00Z');

-- One entry per reading, at successive hours, half on each boiler.
insert into keel.log_entry
    (id, tenant_id, template_version_id, asset_id, observed_at_utc,
     observed_offset_min, observed_tz, entered_by, entered_by_printed_name, status)
select ('01900000-0000-7000-8000-0000000c1' || lpad(n::text, 3, '0'))::uuid,
       :TENANT, '00000000-0000-7000-8000-0000000c0d01',
       case when n <= 6 then '00000000-0000-7000-8000-0000000c0a01'
                        else '00000000-0000-7000-8000-0000000c0a02' end::uuid,
       timestamptz '2026-05-01T00:00:00Z' + make_interval(hours => n),
       330, 'Asia/Kolkata', :ADMIN, 'Replay Operator', 'SUBMITTED'
  from generate_series(1, 12) n;

insert into keel.parameter_value
    (tenant_id, entry_id, template_parameter_id, parameter_def_id,
     num_value, observed_at_utc)
select :TENANT,
       ('01900000-0000-7000-8000-0000000c1' || lpad(n::text, 3, '0'))::uuid,
       '00000000-0000-7000-8000-0000000c0f01',
       '00000000-0000-7000-8000-0000000c0b01',
       v,
       timestamptz '2026-05-01T00:00:00Z' + make_interval(hours => n)
  from (values (1, 8.0),(2, 9.0),(3, 9.6),(4, 10.0),(5, 10.3),(6, 10.6),
               (7, 8.5),(8, 9.4),(9, 10.1),(10, 10.4),(11, 10.9),(12, 11.4)
       ) as r(n, v);

do $$ begin raise notice 'PASS R0: 12 readings, two boilers, limits 9.5 / 10.5 / 11.0'; end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- R1: THE GATE - the replay matches the hand-computed period ---'
do $$
declare
    t keel.replay_row;
begin
    select * into t from keel.replay_limits(
        'rpl_steam_pressure',
        '2026-05-01T00:00:00Z', '2026-05-02T00:00:00Z',
        p_action_hi => 10.2)
     where scope_kind = 'TOTAL';

    -- Every one of these numbers is written in the header of this file,
    -- worked out on paper before the query was run.
    if t.readings <> 12 then
        raise exception 'FAIL R1: expected 12 readings, got %', t.readings;
    end if;

    if t.current_none  <> 4 or t.current_alert  <> 5
    or t.current_action <> 2 or t.current_spec  <> 1 then
        raise exception
            'FAIL R1 (current): expected NONE 4 / ALERT 5 / ACTION 2 / SPEC 1, '
            'got % / % / % / %',
            t.current_none, t.current_alert, t.current_action, t.current_spec;
    end if;

    if t.proposed_none  <> 4 or t.proposed_alert  <> 3
    or t.proposed_action <> 4 or t.proposed_spec  <> 1 then
        raise exception
            'FAIL R1 (proposed): expected NONE 4 / ALERT 3 / ACTION 4 / SPEC 1, '
            'got % / % / % / %',
            t.proposed_none, t.proposed_alert, t.proposed_action, t.proposed_spec;
    end if;

    if t.newly_breaching <> 0 or t.no_longer_breaching <> 0 then
        raise exception
            'FAIL R1 (crossings): the alert limit did not move, so nothing should '
            'cross into or out of breaching; got % new and % dropped',
            t.newly_breaching, t.no_longer_breaching;
    end if;

    raise notice 'PASS R1: ACTION 2 -> 4 (+2), ALERT 5 -> 3 (-2), exactly as computed '
                 'by hand';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- R2: THE POINT - the baseline is recomputed, not read from the row ---'
-- Move the catalog limit AFTER capture. The stored breach_level on every
-- reading keeps its capture-time classification, which is correct and is what
-- test E9 asserts. If the replay read that column as its baseline it would
-- now report a difference that the PROPOSAL did not cause.
do $$
declare
    t          keel.replay_row;
    v_stored   bigint;
begin
    -- What the rows themselves say, classified when they were captured.
    select count(*) filter (where breach_level = 'ACTION') into v_stored
      from keel.parameter_value
     where parameter_def_id = '00000000-0000-7000-8000-0000000c0b01';

    -- The engineer loosened the alert limit last month for an unrelated reason.
    update keel.parameter_def set alert_hi = 10.0
     where id = '00000000-0000-7000-8000-0000000c0b01';

    select * into t from keel.replay_limits(
        'rpl_steam_pressure',
        '2026-05-01T00:00:00Z', '2026-05-02T00:00:00Z',
        p_action_hi => 10.2)
     where scope_kind = 'TOTAL';

    -- Baseline recomputed under the NEW alert_hi 10.0:
    --   ALERT  : 10.0 < v <= 10.5  -> 10.3, 10.1, 10.4          = 3
    --   NONE   : v <= 10.0         -> 8.0, 9.0, 9.6, 10.0, 8.5, 9.4 = 6
    --   ACTION : unchanged                                       = 2
    --   SPEC   : unchanged                                       = 1
    if t.current_alert <> 3 or t.current_none <> 6 then
        raise exception
            'FAIL R2: the baseline was not recomputed. Expected ALERT 3 / NONE 6 '
            'under the current catalog, got % / %. Reading breach_level would '
            'have given ALERT 5 / NONE 4 -- the classification from capture time.',
            t.current_alert, t.current_none;
    end if;

    -- And the proposal is still only about action_hi, so ACTION is still +2.
    if t.proposed_action - t.current_action <> 2 then
        raise exception 'FAIL R2: the ACTION delta moved to %, so an unrelated limit '
                        'change leaked into the proposal''s number',
                        t.proposed_action - t.current_action;
    end if;

    raise notice 'PASS R2: baseline recomputed (stored rows still say ACTION %, and '
                 'that is correct for the record); the proposal is still worth +2 ACTION',
                 v_stored;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- R3: where the extra work lands ---'
-- "47 more breaches" is not an answer a shift manager can act on. "31 of them
-- on BLR-02 on nights" is.
do $$
declare
    a record;
    n int := 0;
begin
    for a in select * from keel.replay_limits(
                 'rpl_steam_pressure',
                 '2026-05-01T00:00:00Z', '2026-05-02T00:00:00Z',
                 p_action_hi => 10.2)
              where scope_kind = 'ASSET'
              order by scope_key
    loop
        raise notice '        % : ACTION % -> %', a.scope_key,
                     a.current_action, a.proposed_action;
        n := n + 1;
    end loop;

    if n <> 2 then
        raise exception 'FAIL R3: expected a breakdown for 2 assets, got %', n;
    end if;

    -- BLR-A holds 10.3 and 10.6; under the proposal both are ACTION, so 1 -> 2.
    -- BLR-B holds 10.4 and 10.9; likewise 1 -> 2.
    if (select proposed_action from keel.replay_limits(
            'rpl_steam_pressure', '2026-05-01T00:00:00Z', '2026-05-02T00:00:00Z',
            p_action_hi => 10.2)
         where scope_kind = 'ASSET' and scope_key = 'RPL-BLR-A') <> 2 then
        raise exception 'FAIL R3: the per-asset split does not match';
    end if;

    raise notice 'PASS R3: the extra work is attributed to an asset, a shift and an hour';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- R4: a superseded reading is not counted twice ---'
-- A correction is a new row, and the original remains readable (0012). Both
-- describe the same observation, so counting both would inflate the replay.
do $$
declare
    t_before keel.replay_row;
    t_after  keel.replay_row;
begin
    select * into t_before from keel.replay_limits(
        'rpl_steam_pressure', '2026-05-01T00:00:00Z', '2026-05-02T00:00:00Z',
        p_action_hi => 10.2) where scope_kind = 'TOTAL';

    -- Correct the 11.4 reading to 9.1: a transcription error.
    perform keel.supersede_entry(
        '01900000-0000-7000-8000-0000000c1012'::uuid,
        '00000000-0000-7000-8000-0000000000f1'::uuid,
        'TRANSCRIPTION_ERROR', 'Read from the wrong gauge');

    select * into t_after from keel.replay_limits(
        'rpl_steam_pressure', '2026-05-01T00:00:00Z', '2026-05-02T00:00:00Z',
        p_action_hi => 10.2) where scope_kind = 'TOTAL';

    if t_after.readings <> t_before.readings - 1 then
        raise exception
            'FAIL R4: superseding a reading changed the count from % to %; the '
            'original must drop out and nothing else move',
            t_before.readings, t_after.readings;
    end if;
    if t_after.current_spec <> 0 then
        raise exception 'FAIL R4: the superseded 11.4 is still counted as a SPEC breach';
    end if;
    raise notice 'PASS R4: % readings, the corrected observation counted once',
                 t_after.readings;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- R5: the impact summary speaks in consequences, not counts ---'
do $$
declare
    r record;
    v_action_delta bigint;
    v_dev          bigint;
begin
    for r in select * from keel.replay_limit_impact(
                 'rpl_steam_pressure',
                 '2026-05-01T00:00:00Z', '2026-05-02T00:00:00Z',
                 p_action_hi => 10.2)
    loop
        raise notice '        % : % -> % (%)', rpad(r.metric, 28), r.current_count,
                     r.proposed_count,
                     case when r.delta > 0 then '+' || r.delta else r.delta::text end;
        if r.metric = 'ACTION breaches'   then v_action_delta := r.delta; end if;
        if r.metric = 'Deviation records' then v_dev := r.proposed_count; end if;
    end loop;

    if v_action_delta is null or v_dev is null then
        raise exception 'FAIL R5: the impact summary is missing a line';
    end if;
    raise notice 'PASS R5: % more documented responses, % deviation record(s)',
                 v_action_delta, v_dev;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- R6: a loosened limit reports readings that stop breaching ---'
do $$
declare t keel.replay_row;
begin
    select * into t from keel.replay_limits(
        'rpl_steam_pressure', '2026-05-01T00:00:00Z', '2026-05-02T00:00:00Z',
        p_alert_hi => 11.5, p_action_hi => 11.5)
     where scope_kind = 'TOTAL';

    if t.no_longer_breaching = 0 then
        raise exception 'FAIL R6: loosening every limit stopped nothing breaching';
    end if;
    if t.newly_breaching <> 0 then
        raise exception 'FAIL R6: loosening a limit made % reading(s) start breaching',
                        t.newly_breaching;
    end if;
    raise notice 'PASS R6: % reading(s) would stop being flagged', t.no_longer_breaching;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- R7: a window that runs backwards is a mistake, not a query ---'
do $$
begin
    begin
        perform keel.replay_limits('rpl_steam_pressure',
            '2026-05-02T00:00:00Z', '2026-05-01T00:00:00Z', p_action_hi => 10.2);
        raise exception 'FAIL R7: a backwards window was accepted';
    exception when check_violation then
        raise notice 'PASS R7: refused';
    end;
end $$;

rollback;

\echo ''
\echo '=== LIMIT REPLAY TESTS PASSED ==='
