-- =====================================================================
-- 0024  AI tool layer: the vetted query surface
-- =====================================================================
-- Build-order item 15. The rule the whole design rests on:
--
--   THE MODEL NEVER EMITS SQL.
--
-- It selects a tool by name and fills typed arguments. Each tool is a
-- parameterised query written and tested here. That is not a prompt
-- instruction the model might ignore -- there is no code path that turns
-- model output into a query, so the capability does not exist to be misused.
--
-- Three consequences worth stating, because they are what a QA auditor will
-- ask about:
--
--   1. tenant_id is injected from the session, never from the model. It is
--      not a tool argument, so a model cannot supply one, and RLS underneath
--      would refuse it anyway.
--   2. No tool writes. Not "the model is told not to" -- there is no write
--      tool. Refusal by construction.
--   3. Every result is capped and says so. A truncated answer that claims
--      to be complete is worse than no answer, so row_count and `truncated`
--      travel with the data.
--
-- Retrieval is over the PARAMETER VOCABULARY, not the schema. In this domain
-- the hard problem is that the operator says "MS pressure" and the tag is
-- steam_pressure -- a vocabulary problem, not a join problem.
-- =====================================================================

\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------
-- The vocabulary index. Codes, names, synonyms, units and the asset types
-- a parameter is actually used on.
--
-- Deliberately a view over live configuration rather than a materialised
-- copy: a parameter renamed this morning must be findable by its new name
-- this afternoon, and a stale vocabulary is how an assistant confidently
-- answers about a tag that no longer exists.
-- ---------------------------------------------------------------------
create or replace view keel.ai_parameter_vocabulary as
select p.id            as parameter_def_id,
       p.tenant_id,
       p.code,
       p.name,
       p.synonyms,
       p.data_type,
       u.code          as uom_code,
       u.dimension,
       p.is_critical,
       p.is_regulatory,
       p.status,
       -- Everything a lexical or vector match should see, in one column.
       lower(concat_ws(' ', p.code, p.name,
                       array_to_string(coalesce(p.synonyms, array[]::text[]), ' '),
                       u.code, u.dimension))            as search_text,
       coalesce((select array_agg(distinct a.asset_type)
                   from keel.template_parameter tp
                   join keel.section s   on s.id = tp.section_id
                   join keel.template_version tv on tv.id = s.template_version_id
                   join keel.log_entry e on e.template_version_id = tv.id
                   join keel.asset a     on a.id = e.asset_id
                  where tp.parameter_def_id = p.id
                    and a.asset_type is not null), array[]::text[]) as seen_on_asset_types
  from keel.parameter_def p
  left join keel.uom u on u.id = p.uom_id
 where p.status = 'ACTIVE';

alter view keel.ai_parameter_vocabulary set (security_invoker = true);
grant select on keel.ai_parameter_vocabulary to keel_app, keel_ai_readonly;

create or replace view keel.ai_asset_vocabulary as
select a.id as asset_id,
       a.tenant_id,
       a.code,
       a.name,
       a.asset_type,
       a.level_role,
       a.path::text as path,
       a.criticality,
       lower(concat_ws(' ', a.code, a.name, a.asset_type,
                       replace(a.path::text, '.', ' '))) as search_text
  from keel.asset a
 where a.status = 'ACTIVE';

alter view keel.ai_asset_vocabulary set (security_invoker = true);
grant select on keel.ai_asset_vocabulary to keel_app, keel_ai_readonly;

-- ---------------------------------------------------------------------
-- The tool call log.
--
-- Separate from audit_event and ALSO written to it. audit_event is the
-- regulatory record ('AI_QUERY' is already in its action vocabulary); this
-- table is the operational one -- latency, row counts, truncation, cost --
-- that a tenant administrator reads to see what the assistant has been
-- doing and what it cost.
-- ---------------------------------------------------------------------
create table keel.ai_tool_call (
    id              uuid        primary key default uuidv7(),
    tenant_id       uuid        not null references keel.tenant(id),

    conversation_id uuid,
    turn_ordinal    integer,

    tool_name       text        not null,
    -- Arguments AFTER validation, so the log shows what actually ran rather
    -- than what was asked for.
    arguments       jsonb       not null,
    -- Identifies the parameterised query, so an answer can be traced to the
    -- exact query text that produced it without storing the SQL per call.
    query_hash      bytea       not null,

    actor_id        uuid        not null,
    actor_printed_name text     not null,
    model_id        text,

    row_count       integer,
    truncated       boolean     not null default false,
    duration_ms     integer,

    outcome         text        not null default 'OK' check (outcome in
                      ('OK','DENIED','ERROR','TIMEOUT','RATE_LIMITED')),
    deny_code       text,
    error_text      text,

    called_at       timestamptz not null default now(),

    constraint ai_tool_call_denied_needs_code
        check (outcome <> 'DENIED' or deny_code is not null)
);

select keel.apply_tenant_rls('ai_tool_call');
create index on keel.ai_tool_call (tenant_id, called_at desc);
create index on keel.ai_tool_call (tenant_id, conversation_id);

comment on table keel.ai_tool_call is
  'Every tool invocation, including the refused ones. The regulatory copy '
  'goes to audit_event with action = AI_QUERY; this is the operational view.';

-- The AI role reads data. It does not write its own log -- the application
-- does that on its behalf, so a compromised AI connection cannot forge or
-- suppress the record of what it asked.
grant select, insert on keel.ai_tool_call to keel_app;
grant select on keel.ai_tool_call to keel_ai_readonly;

-- ---------------------------------------------------------------------
-- Recording a call. Writes both copies, or neither.
-- ---------------------------------------------------------------------
create or replace function keel.record_ai_tool_call(
    p_tool_name    text,
    p_arguments    jsonb,
    p_query_hash   bytea,
    p_actor_id     uuid,
    p_row_count    integer default null,
    p_truncated    boolean default false,
    p_duration_ms  integer default null,
    p_outcome      text default 'OK',
    p_deny_code    text default null,
    p_model_id     text default null,
    p_conversation_id uuid default null
) returns uuid
language plpgsql
as $$
declare
    v_id   uuid;
    v_name text;
begin
    select printed_name into v_name from keel.app_user where id = p_actor_id;

    insert into keel.ai_tool_call (
        tenant_id, conversation_id, tool_name, arguments, query_hash,
        actor_id, actor_printed_name, model_id,
        row_count, truncated, duration_ms, outcome, deny_code)
    values (
        keel.current_tenant_id(), p_conversation_id, p_tool_name, p_arguments,
        p_query_hash, p_actor_id,
        coalesce(v_name, format('unknown user %s', p_actor_id)), p_model_id,
        p_row_count, p_truncated, p_duration_ms, p_outcome, p_deny_code)
    returning id into v_id;

    -- 11.10(e): the regulatory copy. An assistant that read restricted
    -- records leaves the same trail as a person who did.
    insert into keel.audit_event (
        tenant_id, entity, entity_id, action,
        reason_code, reason_text,
        actor_id, actor_printed_name, actor_role, source, new_val)
    values (
        keel.current_tenant_id(), 'ai_tool_call', v_id, 'AI_QUERY',
        p_outcome, p_deny_code,
        p_actor_id, coalesce(v_name, format('unknown user %s', p_actor_id)),
        nullif(current_setting('app.actor_role', true), ''),
        'AI',
        jsonb_build_object('tool', p_tool_name, 'arguments', p_arguments,
                           'queryHash', encode(p_query_hash, 'hex'),
                           'rowCount', p_row_count, 'truncated', p_truncated,
                           'model', p_model_id));

    return v_id;
end
$$;

grant execute on function keel.record_ai_tool_call(
    text, jsonb, bytea, uuid, integer, boolean, integer, text, text, text, uuid)
    to keel_app;

-- ---------------------------------------------------------------------
-- Rate and cost caps, per tenant per day.
-- ---------------------------------------------------------------------
create table keel.ai_budget (
    tenant_id       uuid        primary key references keel.tenant(id),
    daily_call_cap  integer     not null default 2000 check (daily_call_cap > 0),
    row_cap         integer     not null default 50000 check (row_cap > 0),
    enabled         boolean     not null default true
);

select keel.apply_tenant_rls('ai_budget');
grant select, insert, update on keel.ai_budget to keel_app;

create or replace function keel.ai_budget_remaining(p_tenant_id uuid)
returns integer
language sql
stable
as $$
    select greatest(0,
             coalesce((select b.daily_call_cap from keel.ai_budget b
                        where b.tenant_id = p_tenant_id), 2000)
           - (select count(*)::integer from keel.ai_tool_call c
               where c.tenant_id = p_tenant_id
                 and c.called_at >= date_trunc('day', now())
                 and c.outcome <> 'RATE_LIMITED'))
$$;

-- ---------------------------------------------------------------------
-- What the assistant is permitted to see is what the CALLER is permitted to
-- see. The AI role is NOBYPASSRLS and read-only, and every tool runs with
-- app.tenant_id set from the session -- so this function is a statement of
-- the invariant, and db/tests/0015 is what proves it.
-- ---------------------------------------------------------------------
create or replace function keel.assert_ai_role_readonly()
returns table (problem text, detail text)
language sql
stable
as $$
    -- Any table the AI role can write is a hole.
    select 'AI role holds a write privilege',
           format('%s on keel.%s', p.privilege_type, t.table_name)
      from information_schema.table_privileges p
      join information_schema.tables t
        on t.table_schema = p.table_schema and t.table_name = p.table_name
     where p.grantee = 'keel_ai_readonly'
       and p.table_schema = 'keel'
       and p.privilege_type in ('INSERT','UPDATE','DELETE','TRUNCATE')

    union all

    select 'AI role can bypass row-level security', r.rolname
      from pg_roles r
     where r.rolname = 'keel_ai_readonly' and (r.rolbypassrls or r.rolsuper)

    union all

    select 'AI role has no statement timeout',
           coalesce(array_to_string(r.rolconfig, ' '), '(none)')
      from pg_roles r
     where r.rolname = 'keel_ai_readonly'
       and not coalesce(array_to_string(r.rolconfig, ' ') like '%statement_timeout%', false)

    union all

    select 'AI role is not read-only by default',
           coalesce(array_to_string(r.rolconfig, ' '), '(none)')
      from pg_roles r
     where r.rolname = 'keel_ai_readonly'
       and not coalesce(array_to_string(r.rolconfig, ' ')
                        like '%default_transaction_read_only=on%', false)
$$;

comment on function keel.assert_ai_role_readonly() is
  'Returns a row per way the AI role could do something it must not. The '
  'migration runner fails if this returns anything.';
