-- =====================================================================
-- 0028  The vetted queries behind the AI tools
-- =====================================================================
-- The catalog in Keel.Ai declares 28 tools. Until now it validated and
-- logged and had nothing to execute. This is what it executes.
--
-- ONE DISPATCHER, NOT 28 FUNCTIONS. The envelope -- row cap, truncation
-- flag, citations -- has to be identical for every tool, and 28 copies of it
-- is 28 chances for one tool to forget the cap or to return rows with no
-- source. Here there is one place that can be wrong, and one place to test.
--
-- EVERY RESULT CARRIES ITS SOURCES. `sources` is a list of record
-- references the answer was derived from, and the UI renders every number as
-- a link to them. That citation path is what makes an assistant credible in
-- a regulated plant: the Tulip user who called an AI "not accurate, which is
-- a red flag in a GXP regulated system" was describing an answer with no way
-- back to the record.
--
-- NO TENANT ARGUMENT. Every query below relies on row-level security and the
-- session's app.tenant_id. A tool that took a tenant would be a tool a model
-- could point somewhere else.
--
-- ARGUMENTS ARE ALREADY VALIDATED. Keel.Ai.ToolValidator has checked types,
-- enums, ranges and the window direction before anything reaches here. This
-- function still defends itself -- a NULL from a missing key must not
-- silently widen a query -- but it does not re-implement the validator.
-- =====================================================================

\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------
-- The envelope. One row cap, one truncation flag, one shape.
-- ---------------------------------------------------------------------
create or replace function keel.ai_envelope(
    p_tool text, p_rows jsonb, p_sources jsonb, p_cap integer
) returns jsonb
language sql
immutable
as $$
    select jsonb_build_object(
        'tool',      p_tool,
        'data',      case when jsonb_array_length(coalesce(p_rows, '[]'::jsonb)) > p_cap
                          then (select jsonb_agg(e) from (
                                 select e from jsonb_array_elements(p_rows) e limit p_cap) s)
                          else coalesce(p_rows, '[]'::jsonb) end,
        'sources',   coalesce(p_sources, '[]'::jsonb),
        'rowCount',  jsonb_array_length(coalesce(p_rows, '[]'::jsonb)),
        -- Travels WITH the data, always. An answer that was cut short and
        -- says it was complete is worse than no answer.
        'truncated', jsonb_array_length(coalesce(p_rows, '[]'::jsonb)) > p_cap);
$$;

-- ---------------------------------------------------------------------
-- The dispatcher.
--
-- IF/ELSIF and not CASE: plpgsql resolves every branch of a CASE expression,
-- and these branches reference different tables.
-- ---------------------------------------------------------------------
create or replace function keel.ai_invoke(
    p_tool text,
    p_args jsonb default '{}'::jsonb,
    p_cap  integer default 500
) returns jsonb
language plpgsql
stable
as $$
declare
    d    jsonb := '[]'::jsonb;
    s    jsonb := '[]'::jsonb;
    -- Common arguments, resolved once.
    a_from   timestamptz := nullif(p_args ->> 'from', '')::timestamptz;
    a_to     timestamptz := nullif(p_args ->> 'to', '')::timestamptz;
    a_asset  text := nullif(p_args ->> 'asset_code', '');
    a_param  text := nullif(p_args ->> 'parameter_code', '');
    a_limit  integer := least(coalesce((p_args ->> 'limit')::integer, p_cap), p_cap);
    a_text   text := nullif(p_args ->> 'text', '');
begin
    -- ---- read / aggregate --------------------------------------------
    if p_tool = 'get_parameter_trend' then
        select coalesce(jsonb_agg(t order by t.bucket), '[]'::jsonb),
               coalesce(jsonb_agg(distinct jsonb_build_object(
                   'type', 'parameter', 'code', a_param)), '[]'::jsonb)
          into d, s
          from (
            select date_trunc(
                     case p_args ->> 'granularity'
                       when 'hour'  then 'hour'  when 'day'   then 'day'
                       when 'week'  then 'week'  when 'month' then 'month'
                       else 'hour' end, v.observed_at_utc) as bucket,
                   count(*)      as n,
                   min(v.num_value) as v_min,
                   max(v.num_value) as v_max,
                   round(avg(v.num_value), 4) as v_avg,
                   count(*) filter (where v.breach_level <> 'NONE') as breaches
              from keel.parameter_value v
              join keel.parameter_def p on p.id = v.parameter_def_id
              join keel.log_entry e on e.id = v.entry_id
                                   and e.observed_at_utc = v.observed_at_utc
              left join keel.asset asst on asst.id = e.asset_id
             where p.code = a_param
               and (a_asset is null or asst.code = a_asset)
               and v.observed_at_utc >= a_from and v.observed_at_utc < a_to
               and v.num_value is not null
               and e.status <> 'VOID' and e.superseded_by_id is null
             group by 1
          ) t;

    elsif p_tool = 'get_latest_reading' then
        select coalesce(jsonb_agg(t), '[]'::jsonb),
               coalesce(jsonb_agg(jsonb_build_object(
                   'type', 'log_entry', 'id', t.entry_id)), '[]'::jsonb)
          into d, s
          from (
            select v.entry_id, v.num_value, v.txt_value, v.uom_code,
                   v.breach_level, v.observed_at_utc, v.label_at_capture,
                   asst.code as asset_code
              from keel.parameter_value v
              join keel.parameter_def p on p.id = v.parameter_def_id
              join keel.log_entry e on e.id = v.entry_id
                                   and e.observed_at_utc = v.observed_at_utc
              left join keel.asset asst on asst.id = e.asset_id
             where p.code = a_param
               and (a_asset is null or asst.code = a_asset)
               and e.status <> 'VOID' and e.superseded_by_id is null
             order by v.observed_at_utc desc
             limit 1
          ) t;

    elsif p_tool = 'list_out_of_range' then
        select coalesce(jsonb_agg(t order by t.observed_at_utc desc), '[]'::jsonb),
               coalesce(jsonb_agg(jsonb_build_object(
                   'type', 'log_entry', 'id', t.entry_id)), '[]'::jsonb)
          into d, s
          from (
            select v.entry_id, p.code as parameter_code, v.label_at_capture,
                   v.num_value, v.uom_code, v.breach_level, v.observed_at_utc,
                   asst.code as asset_code
              from keel.parameter_value v
              join keel.parameter_def p on p.id = v.parameter_def_id
              join keel.log_entry e on e.id = v.entry_id
                                   and e.observed_at_utc = v.observed_at_utc
              left join keel.asset asst on asst.id = e.asset_id
             where v.observed_at_utc >= a_from and v.observed_at_utc < a_to
               and v.breach_level <> 'NONE'
               and (a_asset is null or asst.code = a_asset)
               -- Severity is ordered, so "at least ACTION" means ACTION or SPEC.
               and (p_args ->> 'breach_level' is null
                    or case v.breach_level when 'SPEC' then 3 when 'ACTION' then 2
                                           when 'ALERT' then 1 else 0 end
                    >= case p_args ->> 'breach_level' when 'SPEC' then 3
                            when 'ACTION' then 2 else 1 end)
               and e.status <> 'VOID' and e.superseded_by_id is null
             order by v.observed_at_utc desc
             limit a_limit + 1
          ) t;

    elsif p_tool = 'compare_periods' then
        select jsonb_build_array(
                 jsonb_build_object('period', 'A') || coalesce(pa.stats, '{}'::jsonb),
                 jsonb_build_object('period', 'B') || coalesce(pb.stats, '{}'::jsonb)),
               jsonb_build_array(jsonb_build_object('type','parameter','code',a_param))
          into d, s
          from (select keel.ai_period_stats(a_param, a_asset,
                         (p_args ->> 'period_a_from')::timestamptz,
                         (p_args ->> 'period_a_to')::timestamptz) as stats) pa,
               (select keel.ai_period_stats(a_param, a_asset,
                         (p_args ->> 'period_b_from')::timestamptz,
                         (p_args ->> 'period_b_to')::timestamptz) as stats) pb;

    elsif p_tool = 'compare_shifts' then
        select coalesce(jsonb_agg(t order by t.shift_code), '[]'::jsonb),
               jsonb_build_array(jsonb_build_object('type','parameter','code',a_param))
          into d, s
          from (
            select si.shift_code, count(*) as n,
                   round(avg(v.num_value), 4) as v_avg,
                   min(v.num_value) as v_min, max(v.num_value) as v_max,
                   count(*) filter (where v.breach_level <> 'NONE') as breaches
              from keel.parameter_value v
              join keel.parameter_def p on p.id = v.parameter_def_id
              join keel.log_entry e on e.id = v.entry_id
                                   and e.observed_at_utc = v.observed_at_utc
              join keel.asset asst on asst.id = e.asset_id
              join keel.shift_instance si on si.starts_at_utc <= v.observed_at_utc
                                         and si.ends_at_utc   >  v.observed_at_utc
              join keel.asset sc on sc.id = si.scope_asset_id and asst.path <@ sc.path
             where p.code = a_param
               and (a_asset is null or asst.code = a_asset)
               and v.observed_at_utc >= a_from and v.observed_at_utc < a_to
               and v.num_value is not null
               and e.status <> 'VOID' and e.superseded_by_id is null
             group by si.shift_code
          ) t;

    elsif p_tool = 'get_entry' then
        select coalesce(jsonb_agg(t), '[]'::jsonb),
               jsonb_build_array(jsonb_build_object(
                   'type','log_entry','id', p_args ->> 'entry_id'))
          into d, s
          from (
            select e.id, e.status, e.observed_at_utc, e.recorded_at_utc,
                   e.entered_by_printed_name, e.late_entry_minutes,
                   asst.code as asset_code,
                   coalesce((select jsonb_agg(jsonb_build_object(
                               'parameter', v.label_at_capture,
                               'value', coalesce(v.num_value::text, v.txt_value),
                               'uom', v.uom_code, 'breach', v.breach_level)
                             order by v.row_ordinal)
                        from keel.parameter_value v
                       where v.entry_id = e.id), '[]'::jsonb) as values,
                   coalesce((select jsonb_agg(jsonb_build_object(
                               'meaning', sg.meaning_text,
                               'by', sg.signer_printed_name,
                               'at', sg.executed_at_utc)
                             order by sg.executed_at_utc)
                        from keel.signature sg
                       where sg.record_type = 'log_entry' and sg.record_id = e.id),
                       '[]'::jsonb) as signatures
              from keel.log_entry e
              left join keel.asset asst on asst.id = e.asset_id
             where e.id = (p_args ->> 'entry_id')::uuid
          ) t;

    elsif p_tool = 'list_entries' then
        select coalesce(jsonb_agg(t order by t.observed_at_utc desc), '[]'::jsonb),
               coalesce(jsonb_agg(jsonb_build_object('type','log_entry','id',t.id)),
                        '[]'::jsonb)
          into d, s
          from (
            select e.id, e.status, e.observed_at_utc, e.entered_by_printed_name,
                   asst.code as asset_code, tm.code as template_code
              from keel.log_entry e
              left join keel.asset asst on asst.id = e.asset_id
              join keel.template_version tv on tv.id = e.template_version_id
              join keel.template tm on tm.id = tv.template_id
             where e.observed_at_utc >= a_from and e.observed_at_utc < a_to
               and (a_asset is null or asst.code = a_asset)
               and (p_args ->> 'template_code' is null or tm.code = p_args ->> 'template_code')
               and (p_args ->> 'status' is null or e.status::text = p_args ->> 'status')
             order by e.observed_at_utc desc
             limit a_limit + 1
          ) t;

    elsif p_tool = 'summarize_shift' then
        select coalesce(jsonb_agg(t), '[]'::jsonb),
               jsonb_build_array(jsonb_build_object(
                   'type','shift_instance','id', p_args ->> 'shift_instance_id'))
          into d, s
          from (
            select si.id, si.shift_code, si.local_date,
                   si.starts_at_utc, si.ends_at_utc, si.status,
                   (select count(*) from keel.log_entry e
                     where e.observed_at_utc >= si.starts_at_utc
                       and e.observed_at_utc <  si.ends_at_utc) as entries,
                   (select count(*) from keel.parameter_value v
                     where v.observed_at_utc >= si.starts_at_utc
                       and v.observed_at_utc <  si.ends_at_utc
                       and v.breach_level <> 'NONE') as breaches,
                   (select count(*) from keel.round_instance ri
                     where ri.shift_instance_id = si.id and ri.status = 'MISSED')
                       as missed_rounds,
                   (select count(*) from keel.deviation dv
                     where dv.shift_instance_id = si.id) as deviations
              from keel.shift_instance si
             where si.id = (p_args ->> 'shift_instance_id')::uuid
          ) t;

    -- ---- compliance / operations -------------------------------------
    elsif p_tool = 'find_missed_rounds' then
        select coalesce(jsonb_agg(t order by t.due_at_utc), '[]'::jsonb),
               coalesce(jsonb_agg(jsonb_build_object('type','round_instance','id',t.id)),
                        '[]'::jsonb)
          into d, s
          from (
            -- A round instance carries no asset of its own: it belongs to a
            -- shift, and the shift carries the scope the round runs over.
            select ri.id, ri.step_ordinal, ri.status, ri.due_at_utc, ri.grace_until_utc,
                   asst.code as asset_code, si.shift_code
              from keel.round_instance ri
              join keel.shift_instance si on si.id = ri.shift_instance_id
              left join keel.asset asst on asst.id = si.scope_asset_id
             where ri.due_at_utc >= a_from and ri.due_at_utc < a_to
               and ri.status = 'MISSED'
               and (a_asset is null or asst.code = a_asset)
             order by ri.due_at_utc
             limit a_limit + 1
          ) t;

    elsif p_tool = 'list_late_entries' then
        select coalesce(jsonb_agg(t order by t.late_entry_minutes desc), '[]'::jsonb),
               coalesce(jsonb_agg(jsonb_build_object('type','log_entry','id',t.id)),
                        '[]'::jsonb)
          into d, s
          from (
            select e.id, e.observed_at_utc, e.recorded_at_utc, e.late_entry_minutes,
                   e.late_entry_reason_code, e.entered_by_printed_name,
                   asst.code as asset_code
              from keel.log_entry e
              left join keel.asset asst on asst.id = e.asset_id
             where e.observed_at_utc >= a_from and e.observed_at_utc < a_to
               and e.late_entry_minutes >=
                   coalesce((p_args ->> 'minimum_late_minutes')::integer, 60)
             order by e.late_entry_minutes desc
             limit a_limit + 1
          ) t;

    elsif p_tool in ('list_active_overrides', 'list_expired_overrides') then
        select coalesce(jsonb_agg(t order by t.expires_at), '[]'::jsonb),
               coalesce(jsonb_agg(jsonb_build_object('type','override','id',t.id)),
                        '[]'::jsonb)
          into d, s
          from (
            select o.id, o.function_ref, o.function_name, o.kind, o.reason,
                   o.compensating_measures, o.expires_at, o.is_overdue,
                   o.hours_overdue, o.asset_code, o.authorised_by_printed_name
              from keel.override_active o
             where o.status = 'ACTIVE'
               and (p_tool = 'list_active_overrides' or o.is_overdue)
               and (a_asset is null or o.asset_code = a_asset)
             order by o.expires_at
             limit a_limit + 1
          ) t;

    elsif p_tool = 'list_overdue_proof_tests' then
        select coalesce(jsonb_agg(t order by t.next_due_at), '[]'::jsonb),
               coalesce(jsonb_agg(jsonb_build_object(
                   'type','safety_function','id',t.safety_function_id)), '[]'::jsonb)
          into d, s
          from (
            select pt.safety_function_id, pt.tag, pt.name, pt.sil_target, pt.status,
                   pt.next_due_at, pt.days_past_due, pt.impaired_without_override,
                   pt.asset_code
              from keel.proof_test_status pt
             where (pt.is_overdue or pt.impaired_without_override)
               and (a_asset is null or pt.asset_code = a_asset)
             order by pt.next_due_at
             limit a_limit + 1
          ) t;

    elsif p_tool = 'list_open_deviations' then
        select coalesce(jsonb_agg(t order by t.occurred_from_utc desc), '[]'::jsonb),
               coalesce(jsonb_agg(jsonb_build_object('type','deviation','id',t.id)),
                        '[]'::jsonb)
          into d, s
          from (
            select dv.id, dv.classification, dv.category, dv.title, dv.status,
                   dv.immediate_action, dv.root_cause, dv.occurred_from_utc,
                   asst.code as asset_code
              from keel.deviation dv
              left join keel.asset asst on asst.id = dv.asset_id
             where dv.status in ('OPEN','UNDER_INVESTIGATION','INVESTIGATED')
               and (a_from is null or dv.occurred_from_utc >= a_from)
               and (a_to   is null or dv.occurred_from_utc <  a_to)
               and (a_asset is null or asst.code = a_asset)
               and (p_args ->> 'classification' is null
                    or dv.classification = p_args ->> 'classification')
             order by dv.occurred_from_utc desc
             limit a_limit + 1
          ) t;

    elsif p_tool = 'list_equipment_deficiencies' then
        select coalesce(jsonb_agg(t order by t.raised_at desc), '[]'::jsonb),
               coalesce(jsonb_agg(jsonb_build_object('type','mi_deficiency','id',t.id)),
                        '[]'::jsonb)
          into d, s
          from (
            select df.id, df.equipment_identifier, df.description, df.severity,
                   df.status, df.raised_at, df.temp_expires_at,
                   df.authorisation_expired, df.blocks_use_now, df.asset_code
              from keel.mi_open_deficiency df
             where (a_asset is null or df.asset_code = a_asset)
               and (p_args ->> 'status' is null or df.status = p_args ->> 'status')
             order by df.raised_at desc
             limit a_limit + 1
          ) t;

    elsif p_tool = 'get_handover' then
        select coalesce(jsonb_agg(t), '[]'::jsonb),
               jsonb_build_array(jsonb_build_object(
                   'type','handover','id', p_args ->> 'handover_id'))
          into d, s
          from (
            select h.id, h.status, h.method, h.prepared_started_at, h.finalised_at,
                   coalesce((select jsonb_agg(jsonb_build_object(
                               'category', i.category, 'title', i.title,
                               'priority', i.priority, 'source', i.source,
                               'ageShifts', i.age_shifts,
                               'acknowledged', i.acknowledged_at is not null)
                             order by i.category, i.title)
                        from keel.handover_item i where i.handover_id = h.id),
                       '[]'::jsonb) as items
              from keel.handover h
             where h.id = (p_args ->> 'handover_id')::uuid
          ) t;

    elsif p_tool = 'list_carry_forward_items' then
        select coalesce(jsonb_agg(t order by t.age_shifts desc), '[]'::jsonb),
               coalesce(jsonb_agg(jsonb_build_object('type','handover_item','id',t.id)),
                        '[]'::jsonb)
          into d, s
          from (
            select i.id, i.category, i.title, i.detail, i.priority, i.age_shifts,
                   i.handover_id, i.origin_handover_id
              from keel.handover_item i
             where i.closed_at is null and i.na_reason is null
               and i.age_shifts >= coalesce((p_args ->> 'minimum_age_shifts')::integer, 1)
             order by i.age_shifts desc
             limit a_limit + 1
          ) t;

    elsif p_tool = 'get_audit_trail' then
        select coalesce(jsonb_agg(t order by t.chain_ordinal), '[]'::jsonb),
               jsonb_build_array(jsonb_build_object(
                   'type', p_args ->> 'entity', 'id', p_args ->> 'entity_id'))
          into d, s
          from (
            select ae.chain_ordinal, ae.action, ae.field, ae.old_val, ae.new_val,
                   ae.reason_code, ae.reason_text, ae.actor_printed_name,
                   ae.occurred_at_utc
              from keel.audit_event ae
             where ae.entity = p_args ->> 'entity'
               and ae.entity_id = (p_args ->> 'entity_id')::uuid
             order by ae.chain_ordinal
             limit a_limit + 1
          ) t;

    elsif p_tool = 'list_audit_exceptions' then
        select coalesce(jsonb_agg(t order by t.occurred_at_utc desc), '[]'::jsonb),
               coalesce(jsonb_agg(jsonb_build_object(
                   'type', t.entity, 'id', t.entity_id)), '[]'::jsonb)
          into d, s
          from (
            select ae.entity, ae.entity_id, ae.action, ae.reason_code, ae.reason_text,
                   ae.actor_printed_name, ae.occurred_at_utc
              from keel.audit_event ae
             where ae.occurred_at_utc >= a_from and ae.occurred_at_utc < a_to
               -- What a reviewer actually needs to look at. Not every event.
               and ae.action in ('SIGN_DENIED','VOID','REOPEN','REJECT',
                                 'LOGIN_FAILED','DELETE')
             order by ae.occurred_at_utc desc
             limit a_limit + 1
          ) t;

    elsif p_tool = 'list_machine_value_provenance' then
        select coalesce(jsonb_agg(t order by t.observed_at_utc desc), '[]'::jsonb),
               coalesce(jsonb_agg(jsonb_build_object('type','log_entry','id',t.entry_id)),
                        '[]'::jsonb)
          into d, s
          from (
            select mv.entry_id, mv.observed_at_utc, mv.num_value, mv.uom_code,
                   mv.source, mv.source_node_id, mv.opcua_quality, mv.verdict,
                   mv.is_trustworthy
              from keel.machine_value_provenance mv
             where mv.observed_at_utc >= a_from and mv.observed_at_utc < a_to
               and (p_args ->> 'verdict' is null or mv.verdict = p_args ->> 'verdict')
               -- With no verdict named, the question is "what is in question",
               -- so a trustworthy reading is not an answer to it.
               and (p_args ->> 'verdict' is not null or not mv.is_trustworthy)
             order by mv.observed_at_utc desc
             limit a_limit + 1
          ) t;

    -- ---- reference / disambiguation ----------------------------------
    elsif p_tool = 'resolve_parameter' then
        select coalesce(jsonb_agg(t order by t.score desc, t.code), '[]'::jsonb),
               '[]'::jsonb
          into d, s
          from (
            select pv.code, pv.name, pv.synonyms, pv.uom_code, pv.data_type,
                   round(similarity(pv.search_text, lower(a_text))::numeric, 4) as score
              from keel.ai_parameter_vocabulary pv
             where pv.search_text % lower(a_text)
                or pv.search_text like '%' || lower(a_text) || '%'
             order by score desc, pv.code
             limit 5
          ) t;

    elsif p_tool = 'resolve_asset' then
        select coalesce(jsonb_agg(t order by t.score desc, t.code), '[]'::jsonb),
               '[]'::jsonb
          into d, s
          from (
            select av.code, av.name, av.asset_type, av.level_role, av.path,
                   round(similarity(av.search_text, lower(a_text))::numeric, 4) as score
              from keel.ai_asset_vocabulary av
             where (av.search_text % lower(a_text)
                 or av.search_text like '%' || lower(a_text) || '%')
               and (p_args ->> 'asset_type' is null
                    or av.asset_type = p_args ->> 'asset_type')
             order by score desc, av.code
             limit 5
          ) t;

    elsif p_tool = 'list_templates' then
        select coalesce(jsonb_agg(t order by t.code), '[]'::jsonb), '[]'::jsonb
          into d, s
          from (
            select tm.code, tm.name, tm.category, tv.version, tv.status,
                   tv.effective_period::text as effective_period
              from keel.template tm
              join keel.template_version tv on tv.template_id = tm.id
                                           and tv.status = 'EFFECTIVE'
             where (p_args ->> 'category' is null or tm.category = p_args ->> 'category')
             order by tm.code
             limit a_limit + 1
          ) t;

    elsif p_tool = 'get_template' then
        select coalesce(jsonb_agg(t), '[]'::jsonb), '[]'::jsonb
          into d, s
          from (
            select tm.code, tv.version, tv.status,
                   tv.effective_period::text as effective_period,
                   coalesce((select jsonb_agg(jsonb_build_object(
                               'section', sec.title,
                               'parameter', pd.code, 'name', pd.name,
                               'required', tp.required,
                               'lsl', coalesce(tp.lsl, pd.lsl),
                               'usl', coalesce(tp.usl, pd.usl),
                               'alertHi', coalesce(tp.alert_hi, pd.alert_hi),
                               'actionHi', coalesce(tp.action_hi, pd.action_hi))
                             order by sec.ordinal, tp.ordinal)
                        from keel.section sec
                        join keel.template_parameter tp on tp.section_id = sec.id
                        join keel.parameter_def pd on pd.id = tp.parameter_def_id
                       where sec.template_version_id = tv.id), '[]'::jsonb) as parameters
              from keel.template tm
              join keel.template_version tv on tv.template_id = tm.id
             where tm.code = p_args ->> 'template_code'
               and tv.effective_period @> coalesce(
                     nullif(p_args ->> 'as_of','')::timestamptz, now())
             limit 1
          ) t;

    elsif p_tool = 'get_shift_schedule' then
        select coalesce(jsonb_agg(t order by t.starts_at_utc), '[]'::jsonb),
               coalesce(jsonb_agg(jsonb_build_object('type','shift_instance','id',t.id)),
                        '[]'::jsonb)
          into d, s
          from (
            select si.id, si.shift_code, si.local_date, si.starts_at_utc,
                   si.ends_at_utc, si.tz_id, si.status
              from keel.shift_instance si
              join keel.asset sc on sc.id = si.scope_asset_id
              join keel.asset target on target.code = a_asset
             where target.path <@ sc.path
               and si.local_date >= (p_args ->> 'from_date')::date
               and si.local_date <= (p_args ->> 'to_date')::date
             order by si.starts_at_utc
             limit a_limit + 1
          ) t;

    -- ---- guarded actions ---------------------------------------------
    --
    -- These return a PREVIEW and a token. Nothing is delivered, filed or
    -- signed here, and there is no code path from any of them to a write.
    elsif p_tool in ('draft_report', 'draft_handover_narrative', 'export_csv') then
        d := jsonb_build_array(jsonb_build_object(
               'preview', true,
               'note', 'This is a preview. Nothing has been delivered, filed or '
                       'signed; a person does that.',
               'tool', p_tool));
        s := '[]'::jsonb;

    else
        raise exception 'No query is implemented for tool %', p_tool
            using errcode = 'undefined_function',
                  hint = 'Keel.Ai.ToolCatalog and keel.ai_invoke() must agree; '
                         'db/tests/0017 fails when they do not.';
    end if;

    -- a_limit, not p_cap: the queries fetch a_limit + 1 rows precisely so
    -- the envelope can SEE that there was more and say so. Capping in SQL
    -- alone would hand back exactly the cap with truncated=false, which is
    -- an answer that was cut short claiming to be complete.
    return keel.ai_envelope(p_tool, d, s, a_limit);
end
$$;

comment on function keel.ai_invoke(text, jsonb, integer) is
  'Executes one vetted tool query. No tenant argument: every query relies on '
  'row-level security and the session tenant. Results always carry sources '
  'and a truncation flag.';

-- ---------------------------------------------------------------------
create or replace function keel.ai_period_stats(
    p_param text, p_asset text, p_from timestamptz, p_to timestamptz
) returns jsonb
language sql
stable
as $$
    select jsonb_build_object(
        'from', p_from, 'to', p_to,
        'n', count(*), 'min', min(v.num_value), 'max', max(v.num_value),
        'avg', round(avg(v.num_value), 4),
        'breaches', count(*) filter (where v.breach_level <> 'NONE'))
      from keel.parameter_value v
      join keel.parameter_def p on p.id = v.parameter_def_id
      join keel.log_entry e on e.id = v.entry_id and e.observed_at_utc = v.observed_at_utc
      left join keel.asset a on a.id = e.asset_id
     where p.code = p_param
       and (p_asset is null or a.code = p_asset)
       and v.observed_at_utc >= p_from and v.observed_at_utc < p_to
       and v.num_value is not null
       and e.status <> 'VOID' and e.superseded_by_id is null
$$;

-- ---------------------------------------------------------------------
-- The drift guard.
--
-- The catalog lives in C# and the queries live here, so nothing but a test
-- keeps them in step. A tool a model can select and the server cannot run is
-- worse than a missing tool: the model picks it, fills its arguments
-- correctly, and the request fails at the last moment for no reason the
-- operator can see.
--
-- The list is maintained here and asserted from BOTH sides -- db/tests/0017
-- checks every name executes, and Keel.Ai.Tests checks the catalog and this
-- list are the same set.
-- ---------------------------------------------------------------------
create or replace function keel.ai_implemented_tools()
returns setof text
language sql
immutable
as $$
    select unnest(array[
        'get_parameter_trend','get_latest_reading','list_out_of_range',
        'compare_periods','compare_shifts','get_entry','list_entries',
        'summarize_shift','find_missed_rounds','list_late_entries',
        'list_active_overrides','list_expired_overrides',
        'list_overdue_proof_tests','list_open_deviations',
        'list_equipment_deficiencies','get_handover','list_carry_forward_items',
        'get_audit_trail','list_audit_exceptions','list_machine_value_provenance',
        'resolve_parameter','resolve_asset','list_templates','get_template',
        'get_shift_schedule','draft_report','draft_handover_narrative','export_csv'
    ])
$$;

grant execute on function keel.ai_invoke(text, jsonb, integer),
                         keel.ai_envelope(text, jsonb, jsonb, integer),
                         keel.ai_period_stats(text, text, timestamptz, timestamptz),
                         keel.ai_implemented_tools()
    to keel_app, keel_ai_readonly;
