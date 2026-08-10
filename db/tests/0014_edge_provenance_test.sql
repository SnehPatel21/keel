-- =====================================================================
-- Edge provenance tests  (build-order item 14 gate)
-- =====================================================================
-- THE GATE: a DDEATH covering a window marks the values in it stale.
--
-- And the design point underneath it: staleness is DERIVED, never stamped.
-- keel.parameter_value is immutable, so no job can go round marking rows.
-- The verdict comes from joining a reading to the session that was in force
-- at its source timestamp -- which means a death certificate that arrives
-- late still covers the readings it should, with no backfill and no job to
-- forget to run.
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
set local app.actor_printed_name = 'Edge Provenance Test';

-- ---------------------------------------------------------------------
\echo ''
\echo '--- P0: a collector, a Sparkplug source, and a template to land values in ---'
insert into keel.asset (id, tenant_id, level_role, code, name, tz_id, created_by)
values ('00000000-0000-7000-8000-0000000e0a01', :TENANT, 'SITE',
        'EDGE-SITE', 'Edge Site', 'Asia/Kolkata', :ADMIN);

insert into keel.edge_collector
    (id, tenant_id, site_asset_id, code, name, purdue_level,
     client_cert_thumbprint, status, registered_by)
values ('00000000-0000-7000-8000-0000000e0b01', :TENANT,
        '00000000-0000-7000-8000-0000000e0a01', 'EC-01', 'Edge Collector 1',
        'L3.5', 'AA:BB:CC:DD:EE:FF', 'ACTIVE', :ADMIN);

insert into keel.tag_source
    (id, tenant_id, collector_id, code, kind, endpoint, group_id, edge_node_id, created_by)
values ('00000000-0000-7000-8000-0000000e0c01', :TENANT,
        '00000000-0000-7000-8000-0000000e0b01', 'SP-KND', 'SPARKPLUG',
        'tcp://broker.plant.local:8883', 'KND', 'EDGE-01', :ADMIN);

insert into keel.parameter_def
    (id, tenant_id, code, name, data_type, lsl, usl, created_by)
values ('00000000-0000-7000-8000-0000000e0d01', :TENANT, 'edge_pressure',
        'Header Pressure', 'NUMERIC', 0, 20, :ADMIN);
insert into keel.template (id, tenant_id, code, name, created_by)
values ('00000000-0000-7000-8000-0000000e0e01', :TENANT, 'edge-tpl', 'Edge Template', :ADMIN);
insert into keel.template_version (id, tenant_id, template_id, version, created_by, source_hash)
values ('00000000-0000-7000-8000-0000000e0f01', :TENANT,
        '00000000-0000-7000-8000-0000000e0e01', 1, :ADMIN, sha256('edge'::bytea));
insert into keel.section (id, tenant_id, template_version_id, ordinal, code, title)
values ('00000000-0000-7000-8000-0000000e1001', :TENANT,
        '00000000-0000-7000-8000-0000000e0f01', 1, 'main', 'Main');
insert into keel.template_parameter (id, tenant_id, section_id, parameter_def_id, ordinal)
values ('00000000-0000-7000-8000-0000000e1101', :TENANT,
        '00000000-0000-7000-8000-0000000e1001',
        '00000000-0000-7000-8000-0000000e0d01', 1);

select keel.ensure_value_partition('2026-08-09T00:00:00Z');

-- One entry per instant. A value's observed_at_utc must equal its entry's
-- (0012), which is right -- an entry is a single observation moment -- so a
-- test that spans a shift needs an entry per moment.
insert into keel.log_entry
    (id, tenant_id, template_version_id, asset_id, observed_at_utc,
     observed_offset_min, observed_tz, entered_by, entered_by_printed_name, status)
select id, :TENANT, '00000000-0000-7000-8000-0000000e0f01',
       '00000000-0000-7000-8000-0000000e0a01', ts, 330, 'Asia/Kolkata',
       :ADMIN, 'Edge Collector', 'SUBMITTED'
  from (values
        ('01900000-0000-7000-8000-0000000e1201'::uuid, '2026-08-09T05:00:00Z'::timestamptz),
        ('01900000-0000-7000-8000-0000000e1202',       '2026-08-09T06:10:00Z'),
        ('01900000-0000-7000-8000-0000000e1203',       '2026-08-09T06:20:00Z'),
        ('01900000-0000-7000-8000-0000000e1204',       '2026-08-09T06:30:00Z'),
        ('01900000-0000-7000-8000-0000000e1205',       '2026-08-09T06:40:00Z'),
        ('01900000-0000-7000-8000-0000000e1206',       '2026-08-09T07:15:00Z'),
        ('01900000-0000-7000-8000-0000000e1207',       '2026-08-09T07:45:00Z'),
        ('01900000-0000-7000-8000-0000000e1208',       '2026-08-09T08:00:00Z')
       ) as e(id, ts);

do $$ begin raise notice 'PASS P0: collector at L3.5, Sparkplug source KND/EDGE-01'; end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- P1: a device is born, publishes, and dies ---'
-- DBIRTH 06:00, DDEATH 07:00. Everything from 07:00 is unattributable.
insert into keel.source_session
    (id, tenant_id, tag_source_id, device_ref, bd_seq, birth_at_utc,
     death_at_utc, death_kind, last_seq)
values ('00000000-0000-7000-8000-0000000e1301', :TENANT,
        '00000000-0000-7000-8000-0000000e0c01', 'BLR-01', 1,
        '2026-08-09T06:00:00Z', '2026-08-09T07:00:00Z', 'DDEATH', 42);

-- Three readings: one inside the session, two after the death.
insert into keel.parameter_value
    (tenant_id, entry_id, template_parameter_id, num_value, observed_at_utc,
     source, source_tag_source_id, source_device_ref, source_node_id,
     source_timestamp, quality_code, source_seq, source_bd_seq)
values
 (:TENANT, '01900000-0000-7000-8000-0000000e1204',
  '00000000-0000-7000-8000-0000000e1101', 9.10, '2026-08-09T06:30:00Z',
  'SPARKPLUG', '00000000-0000-7000-8000-0000000e0c01', 'BLR-01', 'BLR-01/Pressure',
  '2026-08-09T06:30:00Z', 0, 12, 1),
 (:TENANT, '01900000-0000-7000-8000-0000000e1206',
  '00000000-0000-7000-8000-0000000e1101', 9.20, '2026-08-09T07:15:00Z',
  'SPARKPLUG', '00000000-0000-7000-8000-0000000e0c01', 'BLR-01', 'BLR-01/Pressure',
  '2026-08-09T07:15:00Z', 0, 43, 1),
 (:TENANT, '01900000-0000-7000-8000-0000000e1207',
  '00000000-0000-7000-8000-0000000e1101', 9.30, '2026-08-09T07:45:00Z',
  'SPARKPLUG', '00000000-0000-7000-8000-0000000e0c01', 'BLR-01', 'BLR-01/Pressure',
  '2026-08-09T07:45:00Z', 0, 44, 1);

do $$ begin raise notice 'PASS P1: one session 06:00-07:00, three readings across it'; end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- P2: THE GATE - the DDEATH marks the values inside it stale ---'
do $$
declare
    v_in_session  text;
    v_after_1     text;
    v_after_2     text;
    v_trusted     int;
begin
    select verdict into v_in_session from keel.machine_value_provenance
     where num_value = 9.10;
    select verdict into v_after_1 from keel.machine_value_provenance
     where num_value = 9.20;
    select verdict into v_after_2 from keel.machine_value_provenance
     where num_value = 9.30;

    if v_in_session <> 'TRUSTED' then
        raise exception 'FAIL P2: a reading inside a live session reported % rather than '
                        'TRUSTED', v_in_session;
    end if;
    if v_after_1 <> 'AFTER_DEATH' or v_after_2 <> 'AFTER_DEATH' then
        raise exception
            'FAIL P2: readings published after a DDEATH reported % and %. A device that '
            'has sent its death certificate is not producing measurements.',
            v_after_1, v_after_2;
    end if;

    select count(*) into v_trusted from keel.machine_value_provenance
     where is_trustworthy;
    if v_trusted <> 1 then
        raise exception 'FAIL P2: expected exactly 1 trustworthy value, got %', v_trusted;
    end if;

    raise notice 'PASS P2: 06:30 TRUSTED, 07:15 and 07:45 AFTER_DEATH';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- P3: and the readings themselves were never touched ---'
-- The whole reason staleness is derived: parameter_value is immutable, so
-- there is no flag to set and nothing to backfill.
do $$
declare n int;
begin
    -- Scoped to this test's own source, not to a bare value. Every other
    -- assertion here reads machine_value_provenance, which filters to
    -- machine sources; this one reads parameter_value directly, so a value
    -- of 9.20 written by ANY other fixture would count. That is how this
    -- test started failing the moment scripts/api-e2e.ps1 began writing
    -- realistic readings into the same tenant.
    begin
        update keel.parameter_value set num_value = 0
         where num_value = 9.20
           and source_tag_source_id = '00000000-0000-7000-8000-0000000e0c01';
        raise exception 'FAIL P3: a machine value was updated';
    exception when sqlstate '23001' or sqlstate '42501' then
        null;
    end;

    select count(*) into n from keel.parameter_value
     where num_value = 9.20
       and source_tag_source_id = '00000000-0000-7000-8000-0000000e0c01';
    if n <> 1 then
        raise exception 'FAIL P3: expected exactly 1 stale reading from this source, '
                        'found %; it must remain readable and unchanged', n;
    end if;
    raise notice 'PASS P3: the value is still there, unchanged, and reported AFTER_DEATH '
                 'by derivation';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- P4: a late death certificate covers its window retroactively ---'
-- No job runs. The verdict simply changes, because it was never stored.
insert into keel.source_session
    (id, tenant_id, tag_source_id, device_ref, bd_seq, birth_at_utc, last_seq)
values ('00000000-0000-7000-8000-0000000e1401', :TENANT,
        '00000000-0000-7000-8000-0000000e0c01', 'BLR-02', 5,
        '2026-08-09T06:00:00Z', 3);

insert into keel.parameter_value
    (tenant_id, entry_id, template_parameter_id, num_value, observed_at_utc,
     source, source_tag_source_id, source_device_ref, source_timestamp,
     quality_code, source_seq, source_bd_seq)
values (:TENANT, '01900000-0000-7000-8000-0000000e1208',
        '00000000-0000-7000-8000-0000000e1101', 5.55, '2026-08-09T08:00:00Z',
        'SPARKPLUG', '00000000-0000-7000-8000-0000000e0c01', 'BLR-02',
        '2026-08-09T08:00:00Z', 0, 4, 5);

do $$
declare v text;
begin
    select verdict into v from keel.machine_value_provenance where num_value = 5.55;
    if v <> 'TRUSTED' then
        raise exception 'FAIL P4a: expected TRUSTED before the death arrives, got %', v;
    end if;

    -- The NDEATH turns up half an hour late, as they do.
    update keel.source_session
       set death_at_utc = '2026-08-09T07:30:00Z', death_kind = 'NDEATH'
     where id = '00000000-0000-7000-8000-0000000e1401';

    select verdict into v from keel.machine_value_provenance where num_value = 5.55;
    if v <> 'AFTER_DEATH' then
        raise exception 'FAIL P4b: a late death certificate did not cover its window '
                        'retroactively (got %)', v;
    end if;
    raise notice 'PASS P4: TRUSTED became AFTER_DEATH with no job and no backfill';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- P5: a bad StatusCode never masquerades as a reading ---'
-- 0x808B0000 BadDeviceFailure. Stored signed, so it arrives negative -- the
-- case that classifies every Bad status as Good if compared naively.
insert into keel.source_session
    (id, tenant_id, tag_source_id, device_ref, bd_seq, birth_at_utc, last_seq)
values ('00000000-0000-7000-8000-0000000e1501', :TENANT,
        '00000000-0000-7000-8000-0000000e0c01', 'BLR-03', 9,
        '2026-08-09T06:00:00Z', 1);

insert into keel.parameter_value
    (tenant_id, entry_id, template_parameter_id, num_value, observed_at_utc,
     source, source_tag_source_id, source_device_ref, source_timestamp,
     quality_code, source_seq, source_bd_seq)
values
 (:TENANT, '01900000-0000-7000-8000-0000000e1202',
  '00000000-0000-7000-8000-0000000e1101', 0.00, '2026-08-09T06:10:00Z',
  'SPARKPLUG', '00000000-0000-7000-8000-0000000e0c01', 'BLR-03',
  '2026-08-09T06:10:00Z', (x'808B0000'::bigint - 4294967296)::integer, 2, 9),
 (:TENANT, '01900000-0000-7000-8000-0000000e1203',
  '00000000-0000-7000-8000-0000000e1101', 7.77, '2026-08-09T06:20:00Z',
  'SPARKPLUG', '00000000-0000-7000-8000-0000000e0c01', 'BLR-03',
  '2026-08-09T06:20:00Z', (x'40900000'::bigint)::integer, 3, 9);

do $$
declare
    v_bad  text;
    v_unc  text;
    q_bad  text;
begin
    select verdict, opcua_quality into v_bad, q_bad
      from keel.machine_value_provenance where num_value = 0.00;
    select verdict into v_unc
      from keel.machine_value_provenance where num_value = 7.77;

    if q_bad <> 'BAD' then
        raise exception
            'FAIL P5: StatusCode 0x808B0000 classified as %. Stored signed it is '
            'negative, and comparing that naively is how a dead transmitter becomes '
            'a valid 0.0 bar reading.', q_bad;
    end if;
    if v_bad <> 'BAD_QUALITY' then
        raise exception 'FAIL P5: a Bad-quality 0.0 reported % rather than BAD_QUALITY', v_bad;
    end if;
    if v_unc <> 'UNCERTAIN' then
        raise exception 'FAIL P5: an Uncertain reading reported %', v_unc;
    end if;
    raise notice 'PASS P5: 0.0 with BadDeviceFailure is BAD_QUALITY, not a measurement';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- P6: a sequence gap makes the window it covers unprovable ---'
insert into keel.source_seq_gap
    (tenant_id, session_id, expected_seq, received_seq, missing_count, from_utc, to_utc)
values (:TENANT, '00000000-0000-7000-8000-0000000e1501', 4, 9, 5,
        '2026-08-09T06:25:00Z', '2026-08-09T06:35:00Z');

-- row_ordinal 1: the same entry already carries BLR-01's reading at this
-- instant, and (entry, parameter, row_ordinal) is unique.
insert into keel.parameter_value
    (tenant_id, entry_id, template_parameter_id, row_ordinal, num_value, observed_at_utc,
     source, source_tag_source_id, source_device_ref, source_timestamp,
     quality_code, source_seq, source_bd_seq)
values (:TENANT, '01900000-0000-7000-8000-0000000e1204',
        '00000000-0000-7000-8000-0000000e1101', 1, 6.66, '2026-08-09T06:30:00Z',
        'SPARKPLUG', '00000000-0000-7000-8000-0000000e0c01', 'BLR-03',
        '2026-08-09T06:30:00Z', 0, 9, 9);

do $$
declare v text; t boolean;
begin
    select verdict, is_trustworthy into v, t
      from keel.machine_value_provenance where num_value = 6.66;
    if v <> 'SEQ_GAP' then
        raise exception 'FAIL P6: a reading inside a sequence gap reported %', v;
    end if;
    if t then
        raise exception 'FAIL P6: a reading inside a gap was marked trustworthy. Messages '
                        'were lost, so continuity across that window cannot be claimed.';
    end if;
    raise notice 'PASS P6: SEQ_GAP - 5 messages lost, so the window is not continuous';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- P7: a reading with no session at all is not the same as one after a death ---'
insert into keel.parameter_value
    (tenant_id, entry_id, template_parameter_id, num_value, observed_at_utc,
     source, source_tag_source_id, source_device_ref, source_timestamp, quality_code)
values (:TENANT, '01900000-0000-7000-8000-0000000e1201',
        '00000000-0000-7000-8000-0000000e1101', 3.33, '2026-08-09T05:00:00Z',
        'SPARKPLUG', '00000000-0000-7000-8000-0000000e0c01', 'BLR-99',
        '2026-08-09T05:00:00Z', 0);

do $$
declare v text;
begin
    select verdict into v from keel.machine_value_provenance where num_value = 3.33;
    if v <> 'NO_SESSION' then
        raise exception 'FAIL P7: a reading from a device that never announced itself '
                        'reported %', v;
    end if;
    raise notice 'PASS P7: NO_SESSION - we never knew the publisher was there, which is '
                 'weaker evidence than knowing it had gone';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- P8: only one session can be live per source and device ---'
do $$
begin
    begin
        insert into keel.source_session
            (tenant_id, tag_source_id, device_ref, bd_seq, birth_at_utc)
        values (current_setting('app.tenant_id')::uuid,
                '00000000-0000-7000-8000-0000000e0c01', 'BLR-03', 10,
                '2026-08-09T09:00:00Z');
        raise exception 'FAIL P8: two live sessions for the same device were allowed';
    exception when unique_violation then
        raise notice 'PASS P8: refused - a device cannot be alive twice at once';
    end;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- P9: manual entries are untouched by any of this ---'
insert into keel.parameter_value
    (tenant_id, entry_id, template_parameter_id, num_value, observed_at_utc, source)
values (:TENANT, '01900000-0000-7000-8000-0000000e1205',
        '00000000-0000-7000-8000-0000000e1101', 4.44, '2026-08-09T06:40:00Z', 'MANUAL');

do $$
declare n int;
begin
    select count(*) into n from keel.machine_value_provenance where num_value = 4.44;
    if n <> 0 then
        raise exception 'FAIL P9: a MANUAL reading appeared in the machine provenance view';
    end if;
    raise notice 'PASS P9: an operator reading has a person behind it, not a session';
end $$;

rollback;

\echo ''
\echo '=== EDGE PROVENANCE TESTS PASSED ==='
