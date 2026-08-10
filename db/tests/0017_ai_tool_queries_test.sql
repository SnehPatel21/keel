-- =====================================================================
-- AI tool query tests
-- =====================================================================
-- THE GATE: every tool the model can select actually executes.
--
-- A tool a model can pick and the server cannot run is worse than a missing
-- tool. The model picks it, fills its arguments correctly, and the request
-- dies at the last moment for no reason the operator can see. The catalog
-- lives in C# and the queries live in SQL, so only a test keeps them in step
-- -- this one from the SQL side, Keel.Ai.Tests from the other.
-- =====================================================================

\set ON_ERROR_STOP on
\set TENANT '''00000000-0000-7000-8000-00000000000a'''
\set OTHER  '''00000000-0000-7000-8000-00000000000b'''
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
set local app.actor_printed_name = 'AI Query Test';

-- ---------------------------------------------------------------------
\echo ''
\echo '--- Q0: a plant with something to ask about ---'
insert into keel.asset (id, tenant_id, level_role, asset_type, code, name, tz_id, created_by)
values ('00000000-0000-7000-8000-0000000a9001'::uuid, :TENANT, 'SITE', 'SITE',
        'AIQ-SITE', 'AI Query Site', 'Asia/Kolkata', :ADMIN);

do $$ begin raise notice 'PASS Q0: fixture ready'; end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- Q1: THE GATE - every implemented tool executes and returns an envelope ---'
do $$
declare
    t        text;
    r        jsonb;
    n        int := 0;
    broken   text := '';
    -- Arguments good enough for every tool to run. Types and enums have
    -- already been checked by the validator before anything gets here; what
    -- is being proven is that the QUERY works, not the validation.
    args     jsonb;
begin
    for t in select * from keel.ai_implemented_tools() loop
        args := jsonb_build_object(
            'from', '2026-01-01T00:00:00Z',
            'to',   '2027-01-01T00:00:00Z',
            'parameter_code', 'steam_pressure',
            'granularity', 'day',
            'text', 'pressure',
            'entry_id', '01900000-0000-7000-8000-000000000001',
            'shift_instance_id', '00000000-0000-7000-8000-000000000001',
            'handover_id', '00000000-0000-7000-8000-000000000001',
            'entity', 'log_entry',
            'entity_id', '01900000-0000-7000-8000-000000000001',
            'template_code', 'nonexistent',
            'asset_code', 'AIQ-SITE',
            'from_date', '2026-01-01',
            'to_date', '2026-12-31',
            'report_code', 'shift-summary',
            'result_token', 'tok',
            'period_a_from', '2026-01-01T00:00:00Z',
            'period_a_to',   '2026-06-01T00:00:00Z',
            'period_b_from', '2026-06-01T00:00:00Z',
            'period_b_to',   '2027-01-01T00:00:00Z');

        begin
            r := keel.ai_invoke(t, args, 50);
        exception when others then
            broken := broken || format('%s (%s); ', t, sqlerrm);
            continue;
        end;

        -- The envelope is not optional. A result with no truncation flag is
        -- a result that might be lying about being complete.
        if r -> 'data' is null or r -> 'sources' is null
           or r -> 'rowCount' is null or r -> 'truncated' is null then
            broken := broken || format('%s (incomplete envelope); ', t);
            continue;
        end if;
        if jsonb_typeof(r -> 'data') <> 'array'
           or jsonb_typeof(r -> 'sources') <> 'array' then
            broken := broken || format('%s (data/sources not arrays); ', t);
            continue;
        end if;

        n := n + 1;
    end loop;

    if broken <> '' then
        raise exception 'FAIL Q1: tools that did not execute cleanly: %', broken;
    end if;
    raise notice 'PASS Q1: all % tools execute and return a complete envelope', n;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- Q2: an unimplemented tool fails loudly, not silently ---'
do $$
declare r jsonb;
begin
    begin
        r := keel.ai_invoke('drop_everything', '{}'::jsonb, 10);
        raise exception 'FAIL Q2: an unknown tool returned a result';
    exception when undefined_function then
        raise notice 'PASS Q2: refused - the dispatcher names the tool it cannot run';
    end;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- Q3: results carry citations back to the records ---'
-- The whole reason an assistant is credible in a regulated plant. An answer
-- with no way back to the record is the thing the Tulip reviewer called
-- "a red flag in a GXP regulated system".
do $$
declare
    r     jsonb;
    v_tv  uuid := '00000000-0000-7000-8000-0000000a9002';
begin
    -- A published template and one breaching reading, so there is something
    -- to cite.
    insert into keel.parameter_def (id, tenant_id, code, name, data_type, alert_hi, created_by)
    values ('00000000-0000-7000-8000-0000000a9003'::uuid, current_setting('app.tenant_id')::uuid,
            'aiq_pressure', 'Pressure', 'NUMERIC', 9.0,
            '00000000-0000-7000-8000-0000000000f1');
    insert into keel.template (id, tenant_id, code, name, created_by)
    values ('00000000-0000-7000-8000-0000000a9004'::uuid, current_setting('app.tenant_id')::uuid,
            'aiq-tpl', 'AIQ', '00000000-0000-7000-8000-0000000000f1');
    insert into keel.template_version (id, tenant_id, template_id, version, created_by, source_hash)
    values (v_tv, current_setting('app.tenant_id')::uuid,
            '00000000-0000-7000-8000-0000000a9004'::uuid, 1,
            '00000000-0000-7000-8000-0000000000f1', sha256('aiq'::bytea));
    insert into keel.section (id, tenant_id, template_version_id, ordinal, code, title)
    values ('00000000-0000-7000-8000-0000000a9005'::uuid, current_setting('app.tenant_id')::uuid,
            v_tv, 1, 'main', 'Main');
    insert into keel.template_parameter (id, tenant_id, section_id, parameter_def_id, ordinal)
    values ('00000000-0000-7000-8000-0000000a9006'::uuid, current_setting('app.tenant_id')::uuid,
            '00000000-0000-7000-8000-0000000a9005'::uuid,
            '00000000-0000-7000-8000-0000000a9003'::uuid, 1);

    perform keel.ensure_value_partition('2026-06-15T06:00:00Z');
    insert into keel.log_entry (id, tenant_id, template_version_id, asset_id,
                                observed_at_utc, observed_offset_min, observed_tz,
                                entered_by, entered_by_printed_name, status)
    values ('01900000-0000-7000-8000-0000000a9007'::uuid,
            current_setting('app.tenant_id')::uuid, v_tv,
            '00000000-0000-7000-8000-0000000a9001'::uuid,
            '2026-06-15T06:00:00Z', 330, 'Asia/Kolkata',
            '00000000-0000-7000-8000-0000000000f1', 'AIQ Operator', 'SUBMITTED');
    insert into keel.parameter_value (tenant_id, entry_id, template_parameter_id,
                                      parameter_def_id, num_value, observed_at_utc)
    values (current_setting('app.tenant_id')::uuid,
            '01900000-0000-7000-8000-0000000a9007'::uuid,
            '00000000-0000-7000-8000-0000000a9006'::uuid,
            '00000000-0000-7000-8000-0000000a9003'::uuid, 9.9, '2026-06-15T06:00:00Z');

    r := keel.ai_invoke('list_out_of_range', jsonb_build_object(
             'from', '2026-06-01T00:00:00Z', 'to', '2026-07-01T00:00:00Z',
             'asset_code', 'AIQ-SITE'), 50);

    if (r ->> 'rowCount')::int < 1 then
        raise exception 'FAIL Q3: the breaching reading was not found';
    end if;
    if jsonb_array_length(r -> 'sources') < 1 then
        raise exception 'FAIL Q3: a result came back with no citation';
    end if;
    if (r -> 'sources' -> 0 ->> 'id') <> '01900000-0000-7000-8000-0000000a9007' then
        raise exception 'FAIL Q3: the citation does not point at the entry (%)',
                        r -> 'sources' -> 0;
    end if;
    raise notice 'PASS Q3: % row(s), each citable back to its entry',
                 r ->> 'rowCount';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- Q4: the row cap truncates AND says so ---'
-- Seeds its own rows. Q3 committed nothing and neither did any other test,
-- so relying on entries already being there is how a suite ends up passing
-- only on a database that has been used.
insert into keel.log_entry (id, tenant_id, template_version_id, asset_id,
                            observed_at_utc, observed_offset_min, observed_tz,
                            entered_by, entered_by_printed_name, status)
select ('01900000-0000-7000-8000-0000000a90' || lpad(n::text, 2, '0'))::uuid,
       :TENANT, '00000000-0000-7000-8000-0000000a9002'::uuid,
       '00000000-0000-7000-8000-0000000a9001'::uuid,
       timestamptz '2026-06-15T07:00:00Z' + make_interval(hours => n),
       330, 'Asia/Kolkata', :ADMIN, 'AIQ Operator', 'SUBMITTED'
  from generate_series(10, 13) n;

do $$
declare r jsonb;
begin
    r := keel.ai_invoke('list_entries', jsonb_build_object(
             'from', '2000-01-01T00:00:00Z', 'to', '2030-01-01T00:00:00Z'), 2);

    if (r ->> 'truncated')::boolean is not true then
        raise exception 'FAIL Q4: a capped result did not report truncated=true '
                        '(rowCount %)', r ->> 'rowCount';
    end if;
    if jsonb_array_length(r -> 'data') > 2 then
        raise exception 'FAIL Q4: the cap was not applied (% rows)',
                        jsonb_array_length(r -> 'data');
    end if;
    raise notice 'PASS Q4: capped to % row(s), truncated=true travels with the data',
                 jsonb_array_length(r -> 'data');
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- Q5: a guarded action returns a preview and changes nothing ---'
do $$
declare
    r        jsonb;
    n_before bigint;
    n_after  bigint;
begin
    select count(*) into n_before from keel.log_entry;
    r := keel.ai_invoke('draft_report', jsonb_build_object(
             'report_code', 'shift-summary',
             'from', '2026-01-01T00:00:00Z', 'to', '2027-01-01T00:00:00Z'), 10);
    select count(*) into n_after from keel.log_entry;

    if (r -> 'data' -> 0 ->> 'preview') <> 'true' then
        raise exception 'FAIL Q5: a guarded action did not identify itself as a preview';
    end if;
    if n_after <> n_before then
        raise exception 'FAIL Q5: a guarded action changed the record count';
    end if;
    raise notice 'PASS Q5: a preview, and nothing filed';
end $$;

rollback;

\echo ''
\echo '=== AI TOOL QUERY TESTS PASSED ==='
