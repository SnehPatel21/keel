-- =====================================================================
-- AI guardrail tests  (build-order item 15)
-- =====================================================================
-- Runs as the superuser because it has to CONNECT AS keel_ai_readonly to
-- prove anything. A test that asserts what the AI role can do, while running
-- as a different role, proves nothing at all -- so this one uses dblink-free
-- SET ROLE, which is enough: SET ROLE drops superuser and applies the target
-- role's privileges and RLS for the rest of the transaction.
--
-- What is being proven is refusal BY CONSTRUCTION. Not that the model is
-- instructed not to write, but that the connection it is given cannot.
-- =====================================================================

\set ON_ERROR_STOP on
\set TENANT_A '''00000000-0000-7000-8000-00000000000a'''
\set TENANT_B '''00000000-0000-7000-8000-00000000000b'''
\set ADMIN    '''00000000-0000-7000-8000-0000000000f1'''

-- ---------------------------------------------------------------------
\echo ''
\echo '--- I1: the role invariant holds ---'
do $$
declare r record; n int := 0;
begin
    for r in select * from keel.assert_ai_role_readonly() loop
        raise warning '%: %', r.problem, r.detail;
        n := n + 1;
    end loop;
    if n > 0 then
        raise exception 'FAIL I1: the AI role can do % thing(s) it must not', n;
    end if;
    raise notice 'PASS I1: read-only, NOBYPASSRLS, statement timeout set';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- I2: seed one asset in each tenant, as the application ---'
begin;
set local role keel_app;
set local app.tenant_id = :TENANT_A;
set local app.actor_id  = :ADMIN;
set local app.actor_printed_name = 'AI Guardrail Test';

insert into keel.asset (id, tenant_id, level_role, code, name, tz_id, created_by)
values ('00000000-0000-7000-8000-0000000a1a01', :TENANT_A, 'SITE',
        'AI-SITE-A', 'Tenant A Site', 'Asia/Kolkata', :ADMIN);

set local app.tenant_id = :TENANT_B;
insert into keel.asset (id, tenant_id, level_role, code, name, tz_id, created_by)
values ('00000000-0000-7000-8000-0000000a1b01', :TENANT_B, 'SITE',
        'AI-SITE-B', 'Tenant B Site', 'UTC', :ADMIN);

do $$ begin raise notice 'PASS I2: one asset per tenant'; end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- I3: THE GATE - the AI role cannot see another tenant ---'
set local role keel_ai_readonly;
set local app.tenant_id = :TENANT_A;

do $$
declare
    v_visible int;
    v_foreign int;
begin
    select count(*), count(*) filter (where tenant_id <> current_setting('app.tenant_id')::uuid)
      into v_visible, v_foreign
      from keel.asset;

    if v_foreign > 0 then
        raise exception
            'FAIL I3: the AI role saw % asset(s) from another tenant. Everything else '
            'in this layer is a second line of defence behind this one.', v_foreign;
    end if;
    if v_visible = 0 then
        raise exception 'FAIL I3: the AI role saw nothing at all, so this proves nothing';
    end if;
    raise notice 'PASS I3: % asset(s) visible, all this tenant''s', v_visible;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- I4: the AI role cannot write anything ---'
do $$
declare
    v_blocked int := 0;
    v_total   int := 0;
begin
    -- An ordinary record.
    v_total := v_total + 1;
    begin
        insert into keel.asset (tenant_id, level_role, code, name, created_by)
        values (current_setting('app.tenant_id')::uuid, 'SITE', 'AI-WROTE-THIS',
                'Should be impossible', '00000000-0000-7000-8000-0000000000f1');
        raise exception 'FAIL I4a: the AI role inserted an asset';
    exception when insufficient_privilege or read_only_sql_transaction then
        v_blocked := v_blocked + 1;
    end;

    -- Its own log. A compromised AI connection must not be able to forge or
    -- suppress the record of what it asked.
    v_total := v_total + 1;
    begin
        insert into keel.ai_tool_call
            (tenant_id, tool_name, arguments, query_hash, actor_id, actor_printed_name)
        values (current_setting('app.tenant_id')::uuid, 'forged', '{}'::jsonb,
                sha256('x'::bytea), '00000000-0000-7000-8000-0000000000f1', 'Nobody');
        raise exception 'FAIL I4b: the AI role wrote its own tool-call log';
    exception when insufficient_privilege or read_only_sql_transaction then
        v_blocked := v_blocked + 1;
    end;

    -- The audit trail.
    v_total := v_total + 1;
    begin
        insert into keel.audit_event
            (tenant_id, entity, entity_id, action, actor_id, actor_printed_name)
        values (current_setting('app.tenant_id')::uuid, 'asset',
                '00000000-0000-7000-8000-0000000a1a01', 'CREATE',
                '00000000-0000-7000-8000-0000000000f1', 'Nobody');
        raise exception 'FAIL I4c: the AI role wrote to the audit trail';
    exception when insufficient_privilege or read_only_sql_transaction then
        v_blocked := v_blocked + 1;
    end;

    -- An update, and a delete.
    v_total := v_total + 1;
    begin
        update keel.asset set name = 'renamed by the assistant'
         where code = 'AI-SITE-A';
        raise exception 'FAIL I4d: the AI role updated an asset';
    exception when insufficient_privilege or read_only_sql_transaction then
        v_blocked := v_blocked + 1;
    end;

    v_total := v_total + 1;
    begin
        delete from keel.parameter_def where code = 'nothing';
        raise exception 'FAIL I4e: the AI role issued a delete';
    exception when insufficient_privilege or read_only_sql_transaction then
        v_blocked := v_blocked + 1;
    end;

    raise notice 'PASS I4: % of % write attempts refused by the connection itself',
                 v_blocked, v_total;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- I5: the AI role cannot call the functions that change things ---'
do $$
declare v_blocked int := 0;
begin
    begin
        perform keel.chain_audit_events();
        raise exception 'FAIL I5a: the AI role ran the chainer';
    exception when insufficient_privilege or read_only_sql_transaction then
        v_blocked := v_blocked + 1;
    end;

    begin
        perform keel.record_ai_tool_call('forged', '{}'::jsonb, sha256('x'::bytea),
                                         '00000000-0000-7000-8000-0000000000f1');
        raise exception 'FAIL I5b: the AI role logged its own call';
    exception when insufficient_privilege or read_only_sql_transaction then
        v_blocked := v_blocked + 1;
    end;

    raise notice 'PASS I5: % privileged function call(s) refused', v_blocked;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- I6: the vocabulary the assistant searches is the live catalog ---'
-- Not a materialised copy. A parameter renamed this morning must be findable
-- by its new name this afternoon; a stale vocabulary is how an assistant
-- answers confidently about a tag that no longer exists.
set local role keel_app;
set local app.tenant_id = :TENANT_A;

insert into keel.parameter_def
    (id, tenant_id, code, name, data_type, synonyms, created_by)
values ('00000000-0000-7000-8000-0000000a1c01', :TENANT_A, 'ai_steam_pressure',
        'Main steam pressure', 'NUMERIC', array['MS pressure','header pressure'], :ADMIN);

set local role keel_ai_readonly;
set local app.tenant_id = :TENANT_A;

do $$
declare v record;
begin
    select * into v from keel.ai_parameter_vocabulary
     where code = 'ai_steam_pressure';
    if v.code is null then
        raise exception 'FAIL I6: a parameter created moments ago is not in the vocabulary';
    end if;
    if position('ms pressure' in v.search_text) = 0 then
        raise exception 'FAIL I6: synonyms are not searchable (search_text = %)', v.search_text;
    end if;
    raise notice 'PASS I6: found by code, name and synonym, with no rebuild';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- I7: every tool call lands in the audit trail ---'
set local role keel_app;
set local app.tenant_id = :TENANT_A;
set local app.actor_id  = :ADMIN;
set local app.actor_printed_name = 'AI Guardrail Test';

do $$
declare
    v_id uuid;
    n    int;
begin
    v_id := keel.record_ai_tool_call(
              'list_active_overrides',
              '{"asset_code":"AI-SITE-A"}'::jsonb,
              sha256('list_active_overrides'::bytea),
              '00000000-0000-7000-8000-0000000000f1',
              p_row_count => 3, p_truncated => false, p_duration_ms => 12,
              p_model_id => 'test-model');

    select count(*) into n from keel.audit_event
     where entity = 'ai_tool_call' and entity_id = v_id and action = 'AI_QUERY';
    if n <> 1 then
        raise exception 'FAIL I7: a tool call produced % audit event(s), expected 1', n;
    end if;
    raise notice 'PASS I7: the operational log and the regulatory record, or neither';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- I8: a REFUSED call is recorded too ---'
-- 11.300(d) wants attempted unauthorised use reported. An assistant that
-- tried something and was refused is exactly that, and dropping the record
-- would leave the attempt invisible.
do $$
declare
    v_id uuid;
    v    record;
begin
    v_id := keel.record_ai_tool_call(
              'list_entries', '{"tenant_id":"someone-else"}'::jsonb,
              sha256('denied'::bytea), '00000000-0000-7000-8000-0000000000f1',
              p_outcome => 'DENIED', p_deny_code => 'FORBIDDEN_ARGUMENT');

    select * into v from keel.ai_tool_call where id = v_id;
    if v.outcome <> 'DENIED' or v.deny_code is null then
        raise exception 'FAIL I8: the refusal was not recorded as one';
    end if;
    if not exists (select 1 from keel.audit_event
                    where entity_id = v_id and action = 'AI_QUERY') then
        raise exception 'FAIL I8: a refused call left no audit trail';
    end if;
    raise notice 'PASS I8: refused calls are recorded, not dropped';
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- I9: the daily budget counts down ---'
do $$
declare v_before int; v_after int;
begin
    v_before := keel.ai_budget_remaining(current_setting('app.tenant_id')::uuid);
    perform keel.record_ai_tool_call('get_latest_reading', '{}'::jsonb,
                                     sha256('x'::bytea),
                                     '00000000-0000-7000-8000-0000000000f1');
    v_after := keel.ai_budget_remaining(current_setting('app.tenant_id')::uuid);

    if v_after >= v_before then
        raise exception 'FAIL I9: the budget did not decrease (% -> %)', v_before, v_after;
    end if;
    raise notice 'PASS I9: % calls remaining today', v_after;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- I10: the tool queries themselves are tenant scoped ---'
-- db/tests/0017 proves every tool EXECUTES; this proves that when the AI
-- role runs one, row-level security is what bounds the answer. It lives here
-- rather than there because it needs SET ROLE, which keel_app cannot do --
-- and a test that asserts what the AI role can see, while running as a role
-- that is not it, proves nothing.
set local role keel_ai_readonly;
set local app.tenant_id = :TENANT_A;

-- Asserted against the two assets I2 created in this same transaction, one
-- per tenant. Deliberately not a row count over data some other test might
-- have left behind: this file must mean the same thing on a database that
-- was created a second ago.
do $$
declare
    r          jsonb;
    found_own  boolean;
    found_other boolean;
begin
    r := keel.ai_invoke('resolve_asset', jsonb_build_object('text', 'AI-SITE-A'), 20);
    found_own := exists (select 1 from jsonb_array_elements(r -> 'data') e
                          where e ->> 'code' = 'AI-SITE-A');
    if not found_own then
        raise exception 'FAIL I10: the AI role could not find its own tenant''s asset, '
                        'so this proves nothing';
    end if;

    -- Same query, other tenant. Tenant A's asset must be invisible.
    perform set_config('app.tenant_id', '00000000-0000-7000-8000-00000000000b', true);
    r := keel.ai_invoke('resolve_asset', jsonb_build_object('text', 'AI-SITE-A'), 20);
    found_other := exists (select 1 from jsonb_array_elements(r -> 'data') e
                            where e ->> 'code' = 'AI-SITE-A');

    if found_other then
        raise exception
            'FAIL I10: a tool run under tenant B returned tenant A''s asset. The query '
            'is not bounded by row-level security.';
    end if;

    raise notice 'PASS I10: the same tool call finds AI-SITE-A under its own tenant and '
                 'nothing under the other - bounded by RLS, not by an argument';
end $$;

rollback;

\echo ''
\echo '=== AI GUARDRAIL TESTS PASSED ==='
