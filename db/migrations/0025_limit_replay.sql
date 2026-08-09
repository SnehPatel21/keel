-- =====================================================================
-- 0025  Limit Replay
-- =====================================================================
-- Build-order item 16. Replays a proposed limit change against real
-- captured data, so setting a limit stops being an argument between the
-- process engineer who wants it tighter and the shift manager who will
-- have to write the deviations, and becomes a measurement.
--
-- THE ONE THING THIS HAS TO GET RIGHT, and the reason the gate is
-- "matches a hand-computed control period":
--
--   BOTH SIDES ARE RECOMPUTED. Not "stored classification versus proposed
--   classification" -- BOTH.
--
-- A captured value keeps the classification it was given at capture, under
-- whatever limits were in force then (0012, asserted by test E9: a reading
-- classified ALERT stays ALERT after the catalog limit moves). That is
-- correct and non-negotiable for the record.
--
-- But it makes the stored breach_level useless as a baseline here. Comparing
-- it against a freshly computed proposed classification would fold TWO
-- changes into one number -- every limit change that has happened since
-- capture, plus the one being proposed -- and attribute the whole difference
-- to the proposal. The engineer would be shown a number that is not the
-- answer to the question they asked.
--
-- So the baseline is recomputed from the CURRENT limits, the proposal from
-- the PROPOSED limits, and the difference is attributable to the proposal
-- alone. keel.classify_breach() does both, because a replay that used a
-- different classifier from capture would be measuring something else again.
-- =====================================================================

\set ON_ERROR_STOP on

insert into keel.permission (code, category, description) values
    ('limit.replay', 'Configuration', 'Replay a proposed limit change against captured data')
on conflict (code) do nothing;

-- ---------------------------------------------------------------------
create type keel.replay_row as (
    scope_kind     text,     -- TOTAL | ASSET | SHIFT | HOUR_OF_DAY
    scope_key      text,
    scope_label    text,
    readings       bigint,
    current_none   bigint,
    current_alert  bigint,
    current_action bigint,
    current_spec   bigint,
    proposed_none  bigint,
    proposed_alert bigint,
    proposed_action bigint,
    proposed_spec  bigint,
    newly_breaching bigint,  -- was NONE under current, is not under proposed
    no_longer_breaching bigint
);

-- ---------------------------------------------------------------------
-- The replay.
--
-- NULL for a proposed limit means "leave this tier as it is", which is what
-- an engineer proposing a single threshold actually means. Passing NULL to
-- mean "remove the limit" would make the common case dangerous, so removal
-- is a separate explicit flag.
-- ---------------------------------------------------------------------
create or replace function keel.replay_limits(
    p_parameter_code text,
    p_from           timestamptz,
    p_to             timestamptz,
    p_lsl            numeric default null,
    p_usl            numeric default null,
    p_action_lo      numeric default null,
    p_action_hi      numeric default null,
    p_alert_lo       numeric default null,
    p_alert_hi       numeric default null,
    p_asset_code     text default null
) returns setof keel.replay_row
language plpgsql
stable
as $$
declare
    d keel.parameter_def%rowtype;
    -- Effective proposed limits: the proposal where given, today's where not.
    n_lsl numeric; n_usl numeric;
    n_alo numeric; n_ahi numeric;
    n_llo numeric; n_lhi numeric;
begin
    select * into d from keel.parameter_def where code = p_parameter_code;
    if d.id is null then
        raise exception 'No parameter %', p_parameter_code
            using errcode = 'no_data_found';
    end if;
    if p_to <= p_from then
        raise exception 'The window runs backwards: % to %', p_from, p_to
            using errcode = 'check_violation';
    end if;

    n_lsl := coalesce(p_lsl,       d.lsl);
    n_usl := coalesce(p_usl,       d.usl);
    n_alo := coalesce(p_action_lo, d.action_lo);
    n_ahi := coalesce(p_action_hi, d.action_hi);
    n_llo := coalesce(p_alert_lo,  d.alert_lo);
    n_lhi := coalesce(p_alert_hi,  d.alert_hi);

    return query
    with readings as (
        select v.num_value,
               e.asset_id,
               a.code as asset_code,
               a.name as asset_name,
               si.shift_code,
               v.observed_at_utc,
               -- Local hour, so "31 of them between 02:00 and 06:00" means
               -- the night shift and not an offset artefact.
               extract(hour from (v.observed_at_utc at time zone
                                  coalesce(a.tz_id, e.observed_tz, 'UTC')))::int as local_hour,
               -- BOTH sides recomputed. See the header.
               keel.classify_breach(v.num_value, d.lsl, d.usl,
                                    d.action_lo, d.action_hi,
                                    d.alert_lo, d.alert_hi) as cur,
               keel.classify_breach(v.num_value, n_lsl, n_usl,
                                    n_alo, n_ahi, n_llo, n_lhi) as prop
          from keel.parameter_value v
          join keel.log_entry e on e.id = v.entry_id
                               and e.observed_at_utc = v.observed_at_utc
          left join keel.asset a on a.id = e.asset_id
          -- A log entry does not carry a shift id: an entry belongs to a
          -- moment, and which shift that moment fell in is a property of the
          -- schedule, not of the entry. So the shift is resolved by covering
          -- the instant on the smallest scope that contains the asset --
          -- shifts are scoped to a site or area, readings to a unit beneath it.
          left join lateral (
              select s.shift_code
                from keel.shift_instance s
                join keel.asset sa on sa.id = s.scope_asset_id
               where a.path <@ sa.path
                 and s.starts_at_utc <= v.observed_at_utc
                 and s.ends_at_utc   >  v.observed_at_utc
               order by nlevel(sa.path) desc, s.starts_at_utc desc
               limit 1
          ) si on true
         where v.parameter_def_id = d.id
           and v.num_value is not null
           and v.observed_at_utc >= p_from
           and v.observed_at_utc <  p_to
           -- A superseded reading was corrected; counting it would double
           -- count the same observation under two values.
           and e.superseded_by_id is null
           and e.status <> 'VOID'
           and (p_asset_code is null or a.code = p_asset_code)
    ),
    tallied as (
        select scope_kind, scope_key, scope_label,
               count(*)                                          as readings,
               count(*) filter (where cur  = 'NONE')              as current_none,
               count(*) filter (where cur  = 'ALERT')             as current_alert,
               count(*) filter (where cur  = 'ACTION')            as current_action,
               count(*) filter (where cur  = 'SPEC')              as current_spec,
               count(*) filter (where prop = 'NONE')              as proposed_none,
               count(*) filter (where prop = 'ALERT')             as proposed_alert,
               count(*) filter (where prop = 'ACTION')            as proposed_action,
               count(*) filter (where prop = 'SPEC')              as proposed_spec,
               count(*) filter (where cur = 'NONE' and prop <> 'NONE') as newly_breaching,
               count(*) filter (where cur <> 'NONE' and prop = 'NONE') as no_longer_breaching
          from (
              select 'TOTAL' as scope_kind, '' as scope_key, 'All readings' as scope_label,
                     cur, prop from readings
              union all
              select 'ASSET', coalesce(asset_code, '(none)'),
                     coalesce(asset_name, '(no asset)'), cur, prop from readings
              union all
              select 'SHIFT', coalesce(shift_code, '(none)'),
                     coalesce('Shift ' || shift_code, '(no shift)'), cur, prop from readings
              union all
              select 'HOUR_OF_DAY', lpad(local_hour::text, 2, '0'),
                     lpad(local_hour::text, 2, '0') || ':00 local', cur, prop from readings
          ) s
         group by scope_kind, scope_key, scope_label
    )
    select t.scope_kind, t.scope_key, t.scope_label, t.readings,
           t.current_none, t.current_alert, t.current_action, t.current_spec,
           t.proposed_none, t.proposed_alert, t.proposed_action, t.proposed_spec,
           t.newly_breaching, t.no_longer_breaching
      from tallied t
     order by case t.scope_kind when 'TOTAL' then 0 when 'ASSET' then 1
                                when 'SHIFT' then 2 else 3 end,
              t.newly_breaching desc, t.scope_key;
end
$$;

comment on function keel.replay_limits is
  'Replays a proposed limit change against captured data. BOTH the baseline '
  'and the proposal are recomputed from num_value -- comparing against the '
  'stored breach_level would fold every limit change since capture into the '
  'number and blame it on the proposal.';

grant execute on function keel.replay_limits(
    text, timestamptz, timestamptz, numeric, numeric, numeric, numeric,
    numeric, numeric, text) to keel_app, keel_ai_readonly;

-- ---------------------------------------------------------------------
-- The consequences, which is what the argument is actually about.
--
-- An engineer proposing a tighter limit is not really asking "how many more
-- breaches"; they are asking "how much more work, and where". A SPEC breach
-- raises a deviation and can block a shift close; an ACTION breach requires
-- a documented response. Those are the numbers a shift manager will push
-- back with, so the replay produces them rather than leaving them to be
-- argued about.
-- ---------------------------------------------------------------------
create or replace function keel.replay_limit_impact(
    p_parameter_code text,
    p_from           timestamptz,
    p_to             timestamptz,
    p_lsl            numeric default null,
    p_usl            numeric default null,
    p_action_lo      numeric default null,
    p_action_hi      numeric default null,
    p_alert_lo       numeric default null,
    p_alert_hi       numeric default null
) returns table (
    metric text,
    current_count bigint,
    proposed_count bigint,
    delta bigint,
    note text
)
language sql
stable
as $$
    with t as (
        select * from keel.replay_limits(p_parameter_code, p_from, p_to,
                   p_lsl, p_usl, p_action_lo, p_action_hi, p_alert_lo, p_alert_hi)
         where scope_kind = 'TOTAL'
    )
    select 'Readings examined', t.readings, t.readings, 0::bigint,
           'excludes superseded and voided entries'
      from t
    union all
    select 'ALERT breaches', t.current_alert, t.proposed_alert,
           t.proposed_alert - t.current_alert,
           'trend and watch; no documented response required'
      from t
    union all
    select 'ACTION breaches', t.current_action, t.proposed_action,
           t.proposed_action - t.current_action,
           'each requires a documented response'
      from t
    union all
    select 'SPEC breaches', t.current_spec, t.proposed_spec,
           t.proposed_spec - t.current_spec,
           'each raises a deviation and may block shift close'
      from t
    union all
    select 'Deviation records', t.current_spec, t.proposed_spec,
           t.proposed_spec - t.current_spec,
           'one per SPEC breach'
      from t
    union all
    select 'Readings newly breaching', 0::bigint, t.newly_breaching, t.newly_breaching,
           'were within limits under the current configuration'
      from t
    union all
    select 'Readings no longer breaching', t.no_longer_breaching, 0::bigint,
           -t.no_longer_breaching,
           'a loosened limit stops flagging these'
      from t;
$$;

grant execute on function keel.replay_limit_impact(
    text, timestamptz, timestamptz, numeric, numeric, numeric, numeric,
    numeric, numeric) to keel_app, keel_ai_readonly;
