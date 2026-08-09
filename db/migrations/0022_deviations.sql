-- =====================================================================
-- 0022  Deviation / excursion records, and the handover wiring
-- =====================================================================
-- A deviation is the record that something left its acceptable range and
-- what was done about it. EU GMP Annex 1 and every process-safety
-- management system want the same shape: what happened, when, on what, what
-- was done immediately, what the root cause was, what will stop it
-- recurring, and an independent confirmation that the answer is adequate.
--
-- The second half of this migration finally connects the shift handover to
-- real source modules. Until now its blocking exceptions were hardcoded to
-- "a CRITICAL item" and its auto-composition covered four of the fourteen
-- categories. Both were placeholders waiting for build-order item 13.
--
-- THE GATE for item 13: an overdue proof test blocks shift handover.
-- =====================================================================

\set ON_ERROR_STOP on

insert into keel.permission (code, category, description) values
    ('deviation.raise',     'Quality', 'Raise a deviation or excursion record'),
    ('deviation.investigate','Quality', 'Record an investigation and root cause'),
    ('deviation.close',     'Quality', 'Independently verify and close a deviation')
on conflict (code) do nothing;

insert into keel.signature_meaning (code, text, permission_code) values
    ('DEVIATION_INVESTIGATE', 'Investigated By',        'deviation.investigate'),
    ('DEVIATION_CLOSE',       'Closure Verified By',    'deviation.close')
on conflict (code) do nothing;

-- ---------------------------------------------------------------------
create table keel.deviation (
    id              uuid        primary key default uuidv7(),
    tenant_id       uuid        not null references keel.tenant(id),

    asset_id        uuid        references keel.asset(id),
    shift_instance_id uuid      references keel.shift_instance(id),

    -- What it came from. Any of these may be null -- a deviation can be
    -- raised by a human who noticed something -- but when it came from a
    -- reading, the link is kept so the record and the evidence stay joined.
    -- No foreign keys to log_entry or parameter_value: both are range
    -- partitioned, so their primary key must include the partition column,
    -- and a referencing table would have to carry observed_at_utc as part of
    -- the key. 0012 made the same call for the same reason. The columns are
    -- resolved through (id, observed_at_utc) at read time.
    parameter_value_id uuid,
    log_entry_id    uuid,
    log_entry_observed_at_utc timestamptz,
    safety_function_id uuid     references keel.safety_function(id),
    mi_deficiency_id uuid       references keel.mi_deficiency(id),

    -- 21 CFR 211.182 batch traceability.
    batch_ref       text,
    lot_ref         text,
    product_ref     text,

    occurred_from_utc timestamptz not null,
    occurred_to_utc timestamptz,

    classification  text        not null check (classification in
                      ('MINOR','MAJOR','CRITICAL')),
    category        text        not null check (category in (
                      'PROCESS','EQUIPMENT','PROCEDURE','MATERIAL','ENVIRONMENTAL',
                      'DOCUMENTATION','SAFETY_SYSTEM','OTHER')),

    title           text        not null,
    description     text        not null,
    -- What was done at the time, before anyone had time to investigate. This
    -- is the field an inspector reads first and the one operators forget.
    immediate_action text       not null,

    root_cause      text,
    root_cause_method text,     -- 5-WHY, FISHBONE, FTA, ...
    corrective_action text,
    preventive_action text,
    capa_ref        text,

    status          text        not null default 'OPEN' check (status in (
                      'OPEN','UNDER_INVESTIGATION','INVESTIGATED','CLOSED','VOID')),

    raised_at       timestamptz not null default now(),
    raised_by       uuid        not null,
    raised_by_printed_name text not null,

    investigated_by uuid,
    investigated_at timestamptz,
    investigate_signature_id uuid references keel.signature(id),

    closed_by       uuid,
    closed_at       timestamptz,
    close_signature_id uuid references keel.signature(id),

    void_reason     text,

    constraint deviation_period_sane
        check (occurred_to_utc is null or occurred_to_utc >= occurred_from_utc),
    constraint deviation_immediate_action_not_blank
        check (length(btrim(immediate_action)) > 0),
    -- An investigation with no root cause is not an investigation.
    constraint deviation_investigated_needs_root_cause check (
        status not in ('INVESTIGATED','CLOSED')
        or (root_cause is not null and length(btrim(root_cause)) > 0)),
    constraint deviation_closed_needs_signature check (
        status <> 'CLOSED' or (closed_by is not null and closed_at is not null)),
    constraint deviation_void_needs_reason check (
        status <> 'VOID' or void_reason is not null)
);

select keel.apply_tenant_rls('deviation');
create index on keel.deviation (tenant_id, status, classification);
create index on keel.deviation (tenant_id, shift_instance_id);
create index on keel.deviation (tenant_id, asset_id, occurred_from_utc desc);
create index on keel.deviation (tenant_id, batch_ref) where batch_ref is not null;

comment on column keel.deviation.immediate_action is
  'What was done at the time, before anyone had time to investigate. The '
  'field an inspector reads first, and the one that is worthless if backfilled.';

create trigger deviation_audit
    after insert or update on keel.deviation
    for each row execute function keel.audit_capture();

create or replace function keel.deviation_canonical(p_id uuid)
returns jsonb
language sql
stable
as $$
    select jsonb_build_object(
        'deviationId',     d.id,
        'assetId',         d.asset_id,
        'classification',  d.classification,
        'category',        d.category,
        'title',           d.title,
        'description',     d.description,
        'immediateAction', d.immediate_action,
        'rootCause',       d.root_cause,
        'correctiveAction', d.corrective_action,
        'preventiveAction', d.preventive_action,
        'occurredFrom',    to_char(d.occurred_from_utc at time zone 'UTC',
                                   'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
        'batchRef',        d.batch_ref)
      from keel.deviation d where d.id = p_id
$$;

create or replace function keel.deviation_content_hash(p_id uuid)
returns bytea
language sql
stable
as $$
    select sha256(convert_to(keel.kcf(keel.deviation_canonical(p_id)), 'UTF8'))
$$;

-- ---------------------------------------------------------------------
-- Closing a deviation takes two people. The investigator states the cause;
-- somebody else confirms the answer is adequate.
-- ---------------------------------------------------------------------
create or replace function keel.close_deviation(
    p_id uuid, p_signer uuid, p_auth_method text, p_components text[]
) returns keel.sign_result
language plpgsql
as $$
declare
    d keel.deviation%rowtype;
    r keel.sign_result;
begin
    select * into d from keel.deviation where id = p_id for update;
    if d.id is null then raise exception 'Deviation % not found', p_id; end if;
    if d.status <> 'INVESTIGATED' then
        return row(null::uuid, 'DENIED', 'WRONG_STATE',
                   format('Deviation is %s; it must be investigated before it can be '
                          'closed', d.status))::keel.sign_result;
    end if;
    if d.investigated_by = p_signer then
        return keel.deny_signature('deviation', p_id, p_signer, 'DEVIATION_CLOSE',
            'SELF_VERIFICATION',
            'The investigator cannot also verify the closure (EU GMP Annex 11 cl.6)');
    end if;

    r := keel.sign_record('deviation', p_id, keel.deviation_content_hash(p_id),
                          p_signer, 'DEVIATION_CLOSE', p_auth_method, p_components);
    if r.status <> 'SIGNED' then return r; end if;

    update keel.deviation
       set status = 'CLOSED', closed_by = p_signer, closed_at = now(),
           close_signature_id = r.signature_id
     where id = p_id;
    return r;
end
$$;

-- Extend the record-hash dispatcher for the three new signed record types.
create or replace function keel.record_content_hash(
    p_record_type text, p_record_id uuid
) returns bytea
language plpgsql
stable
as $$
begin
    if p_record_type = 'log_entry' then
        return keel.entry_content_hash(p_record_id);
    elsif p_record_type = 'handover' then
        return sha256(convert_to(keel.kcf(keel.handover_canonical(p_record_id)), 'UTF8'));
    elsif p_record_type = 'override' then
        return keel.override_content_hash(p_record_id);
    elsif p_record_type = 'proof_test' then
        return keel.proof_test_content_hash(p_record_id);
    elsif p_record_type = 'mi_deficiency' then
        return keel.mi_deficiency_content_hash(p_record_id);
    elsif p_record_type = 'deviation' then
        return keel.deviation_content_hash(p_record_id);
    end if;
    return null;   -- unknown type: callers must surface this as UNVERIFIABLE
end
$$;

-- =====================================================================
-- HANDOVER WIRING
-- =====================================================================

-- ---------------------------------------------------------------------
-- Blocking exceptions become configurable per shift pattern, as the plan
-- always specified. The vocabulary is closed, because a blocking rule
-- nobody implemented is worse than one nobody configured.
-- ---------------------------------------------------------------------
alter table keel.schedule_pattern
    add column blocking_exceptions text[] not null default array[
        'OVERDUE_PROOF_TEST',
        'EXPIRED_ACTIVE_OVERRIDE',
        'UNACKED_CRITICAL_DEVIATION',
        'EQUIPMENT_USE_BLOCKED',
        'CRITICAL_ITEM_OPEN',
        'CARRIED_TOO_LONG'
    ];

comment on column keel.schedule_pattern.blocking_exceptions is
  'Which exception classes prevent the outgoing signature. Defaults to all of '
  'them: a plant that wants to hand over across an overdue proof test should '
  'have to say so explicitly and have that choice recorded.';

-- ---------------------------------------------------------------------
-- Auto-composition, extended.
--
-- Categories now covered: OPEN_TASK, DEVIATION, OVERRIDE, WORK_ORDER
-- (proof tests), PLANT_STATUS (equipment barred from use). Permits,
-- isolations, alarms, incidents, staffing, planned activities, materials
-- and instructions still need their own modules, and remain in the
-- category vocabulary so the shape does not change when they arrive.
-- ---------------------------------------------------------------------
create or replace function keel.compose_handover_beachhead(p_handover_id uuid)
returns integer
language plpgsql
as $$
declare
    h    keel.handover%rowtype;
    n    integer := 0;
    prev integer := 0;
begin
    select * into h from keel.handover where id = p_handover_id;
    if h.id is null then raise exception 'Handover % not found', p_handover_id; end if;

    -- Active overrides. An expired one is CRITICAL: the protection is still
    -- gone and the authorisation that covered it has run out.
    insert into keel.handover_item
        (tenant_id, handover_id, source, category, ref_type, ref_id, title, detail, priority)
    select h.tenant_id, h.id, 'AUTO', 'OVERRIDE', 'override_register', o.id,
           format('%s active on %s (%s)', o.kind, o.function_ref, o.asset_code),
           format('%s. Compensating measures: %s. %s',
                  o.reason, o.compensating_measures,
                  case when o.is_overdue
                       then format('EXPIRED %s hours ago', o.hours_overdue)
                       else format('expires %s', o.expires_at) end),
           case when o.is_overdue then 'CRITICAL' else 'HIGH' end
      from keel.override_active o
     where o.status = 'ACTIVE'
       and not exists (select 1 from keel.handover_item x
                        where x.handover_id = h.id and x.ref_id = o.id);
    get diagnostics n = row_count;

    -- Overdue proof tests, and impaired functions with nothing covering them.
    insert into keel.handover_item
        (tenant_id, handover_id, source, category, ref_type, ref_id, title, detail, priority)
    select h.tenant_id, h.id, 'AUTO', 'WORK_ORDER', 'safety_function', p.safety_function_id,
           case when p.impaired_without_override
                then format('SIF %s IMPAIRED with no compensating measure', p.tag)
                else format('Proof test overdue: %s (SIL %s)', p.tag, p.sil_target) end,
           format('%s on %s. Due %s, %s days past due.',
                  p.name, p.asset_code, p.next_due_at, coalesce(p.days_past_due, 0)),
           'CRITICAL'
      from keel.proof_test_status p
     where (p.is_overdue or p.impaired_without_override)
       and not exists (select 1 from keel.handover_item x
                        where x.handover_id = h.id and x.ref_id = p.safety_function_id);
    get diagnostics prev = row_count;  n := n + prev;

    -- Equipment barred from further use under 1910.119(j)(5).
    insert into keel.handover_item
        (tenant_id, handover_id, source, category, ref_type, ref_id, title, detail, priority)
    select h.tenant_id, h.id, 'AUTO', 'PLANT_STATUS', 'mi_deficiency', d.id,
           format('%s: %s', d.asset_code, d.description),
           case when d.authorisation_expired
                then format('Temporary authorisation expired %s', d.temp_expires_at)
                else 'Open deficiency - equipment must be corrected before further use '
                     '(29 CFR 1910.119(j)(5))' end,
           case when d.severity = 'CRITICAL' or d.blocks_use_now or d.authorisation_expired
                then 'CRITICAL' else 'HIGH' end
      from keel.mi_open_deficiency d
     where (d.blocks_use_now or d.authorisation_expired)
       and not exists (select 1 from keel.handover_item x
                        where x.handover_id = h.id and x.ref_id = d.id);
    get diagnostics prev = row_count;  n := n + prev;

    -- Open deviations touching this shift.
    insert into keel.handover_item
        (tenant_id, handover_id, source, category, ref_type, ref_id, title, detail, priority)
    select h.tenant_id, h.id, 'AUTO', 'DEVIATION', 'deviation', d.id,
           format('%s deviation: %s', d.classification, d.title),
           format('Immediate action taken: %s', d.immediate_action),
           case d.classification when 'CRITICAL' then 'CRITICAL'
                                 when 'MAJOR'    then 'HIGH'
                                 else 'NORMAL' end
      from keel.deviation d
     where d.status in ('OPEN','UNDER_INVESTIGATION','INVESTIGATED')
       and (d.shift_instance_id = h.from_shift_instance_id
            or d.classification = 'CRITICAL')
       and not exists (select 1 from keel.handover_item x
                        where x.handover_id = h.id and x.ref_id = d.id);
    get diagnostics prev = row_count;  n := n + prev;

    return n;
end
$$;

-- ---------------------------------------------------------------------
-- Blocking exceptions, now sourced from the modules rather than inferred
-- from item priority.
--
-- THE ITEM 13 GATE lives in the first branch: an overdue proof test stops
-- the outgoing signature.
-- ---------------------------------------------------------------------
create or replace function keel.handover_blocking_exceptions(p_handover_id uuid)
returns table (item_id uuid, category text, title text, reason text)
language sql
stable
as $$
    with cfg as (
        select coalesce(sp.blocking_exceptions, array[]::text[]) as rules,
               h.id as handover_id, h.from_shift_instance_id
          from keel.handover h
          join keel.shift_instance si on si.id = h.from_shift_instance_id
          left join keel.schedule_pattern sp on sp.id = si.schedule_pattern_id
         where h.id = p_handover_id
    )
    -- An overdue proof test. The gate.
    select null::uuid, 'PROOF_TEST', p.tag,
           case when p.impaired_without_override
                then 'safety function is impaired and no compensating measure is in force'
                else format('proof test %s days past due (SIL %s)',
                            coalesce(p.days_past_due, 0), p.sil_target) end
      from keel.proof_test_status p, cfg
     where 'OVERDUE_PROOF_TEST' = any (cfg.rules)
       and (p.is_overdue or p.impaired_without_override)

    union all
    -- An override that outlived its authorisation.
    select null::uuid, 'OVERRIDE', o.function_ref,
           format('override expired %s hours ago and the protection is still bypassed',
                  o.hours_overdue)
      from keel.override_active o, cfg
     where 'EXPIRED_ACTIVE_OVERRIDE' = any (cfg.rules)
       and o.is_overdue

    union all
    -- Equipment that may not be used at all.
    select null::uuid, 'EQUIPMENT', d.equipment_identifier,
           'equipment is barred from further use under 29 CFR 1910.119(j)(5)'
      from keel.mi_open_deficiency d, cfg
     where 'EQUIPMENT_USE_BLOCKED' = any (cfg.rules)
       and (d.blocks_use_now or d.authorisation_expired)

    union all
    -- A critical deviation nobody has picked up.
    select null::uuid, 'DEVIATION', d.title,
           'critical deviation is still open'
      from keel.deviation d, cfg
     where 'UNACKED_CRITICAL_DEVIATION' = any (cfg.rules)
       and d.classification = 'CRITICAL'
       and d.status in ('OPEN','UNDER_INVESTIGATION')

    union all
    -- The original two rules, now named and configurable.
    select i.id, i.category, i.title,
           case when i.age_shifts >= 5
                then format('carried for %s shifts without being closed', i.age_shifts)
                else 'critical item still open' end
      from keel.handover_item i, cfg
     where i.handover_id = p_handover_id
       and i.closed_at is null
       and i.na_reason is null
       and ((i.priority = 'CRITICAL' and 'CRITICAL_ITEM_OPEN' = any (cfg.rules))
         or (i.age_shifts >= 5    and 'CARRIED_TOO_LONG'   = any (cfg.rules)))
$$;

comment on function keel.handover_blocking_exceptions(uuid) is
  'What prevents the outgoing signature, sourced from the process-safety '
  'modules rather than inferred from item priority. Which classes apply is '
  'configured per schedule_pattern.';

-- ---------------------------------------------------------------------
-- Composition is split into three named passes and one orchestrator.
--
-- 0016 had all of it in a single function, which was fine while there were
-- three sources. There are now seven, the carry-forward pass has to run
-- after every AUTO pass (it de-duplicates against items already composed),
-- and a 200-line function whose ordering matters is how that constraint
-- eventually gets broken by someone adding a source in the middle.
-- ---------------------------------------------------------------------
create or replace function keel.compose_handover_shift_data(p_handover_id uuid)
returns integer
language plpgsql
as $$
declare
    h    keel.handover%rowtype;
    s    keel.shift_instance%rowtype;
    n    integer := 0;
    prev integer := 0;
begin
    select * into h from keel.handover where id = p_handover_id;
    select * into s from keel.shift_instance where id = h.from_shift_instance_id;

    -- Rounds that were missed or never completed.
    insert into keel.handover_item
        (tenant_id, handover_id, source, category, ref_type, ref_id, title, detail, priority)
    select h.tenant_id, h.id, 'AUTO', 'OPEN_TASK', 'round_instance', ri.id,
           format('Round step %s not completed (%s)', ri.step_ordinal, ri.status),
           format('Due %s, grace until %s', ri.due_at_utc, ri.grace_until_utc),
           case when ri.status = 'MISSED' then 'HIGH' else 'NORMAL' end
      from keel.round_instance ri
     where ri.shift_instance_id = h.from_shift_instance_id
       and ri.status in ('MISSED','PLANNED','IN_PROGRESS')
       and not exists (select 1 from keel.handover_item x
                        where x.handover_id = h.id and x.ref_id = ri.id);
    get diagnostics n = row_count;

    -- Readings outside limits during the shift.
    insert into keel.handover_item
        (tenant_id, handover_id, source, category, ref_type, ref_id, title, detail, priority)
    select h.tenant_id, h.id, 'AUTO', 'DEVIATION', 'parameter_value', v.id,
           format('%s out of limits: %s %s (%s)',
                  v.label_at_capture, v.num_value, coalesce(v.uom_code, ''), v.breach_level),
           format('Recorded %s on %s', v.observed_at_utc, a.code),
           case v.breach_level when 'SPEC' then 'CRITICAL'
                               when 'ACTION' then 'HIGH' else 'NORMAL' end
      from keel.parameter_value v
      join keel.log_entry e on e.id = v.entry_id
      left join keel.asset a on a.id = e.asset_id
     where v.breach_level <> 'NONE'
       and v.observed_at_utc >= s.starts_at_utc
       and v.observed_at_utc <  s.ends_at_utc
       and not exists (select 1 from keel.handover_item x
                        where x.handover_id = h.id and x.ref_id = v.id);
    get diagnostics prev = row_count;  n := n + prev;

    -- Entries captured but not yet through review.
    insert into keel.handover_item
        (tenant_id, handover_id, source, category, ref_type, ref_id, title, detail, priority)
    select h.tenant_id, h.id, 'AUTO', 'OPEN_TASK', 'log_entry', e.id,
           format('Entry awaiting review (%s)', e.status),
           format('Observed %s by %s', e.observed_at_utc, e.entered_by_printed_name),
           'NORMAL'
      from keel.log_entry e
     where e.observed_at_utc >= s.starts_at_utc
       and e.observed_at_utc <  s.ends_at_utc
       and e.status in ('DRAFT','SUBMITTED','IN_REVIEW')
       and not exists (select 1 from keel.handover_item x
                        where x.handover_id = h.id and x.ref_id = e.id);
    get diagnostics prev = row_count;  n := n + prev;

    return n;
end
$$;

create or replace function keel.compose_handover_carry_forward(p_handover_id uuid)
returns integer
language plpgsql
as $$
declare
    h keel.handover%rowtype;
    n integer := 0;
begin
    select * into h from keel.handover where id = p_handover_id;

    insert into keel.handover_item
        (tenant_id, handover_id, source, category, ref_type, ref_id, title, detail,
         priority, origin_handover_id, age_shifts)
    select h.tenant_id, h.id, 'CARRIED', i.category, i.ref_type, i.ref_id, i.title, i.detail,
           -- An item that keeps rolling gets louder rather than fading away.
           case when i.age_shifts >= 5 then 'CRITICAL'
                when i.age_shifts >= 2 then 'HIGH'
                else i.priority end,
           coalesce(i.origin_handover_id, i.handover_id),
           i.age_shifts + 1
      from keel.handover_item i
      join keel.handover ph on ph.id = i.handover_id
     where ph.to_shift_instance_id = h.from_shift_instance_id
       and i.closed_at is null
       and i.na_reason is null
       and not exists (select 1 from keel.handover_item x
                        where x.handover_id = h.id
                          and x.title = i.title and x.category = i.category);
    get diagnostics n = row_count;
    return n;
end
$$;

create or replace function keel.compose_handover(p_handover_id uuid)
returns integer
language plpgsql
as $$
declare
    h keel.handover%rowtype;
    n integer := 0;
begin
    select * into h from keel.handover where id = p_handover_id;
    if h.id is null then raise exception 'Handover % not found', p_handover_id; end if;
    if h.status <> 'DRAFT' then
        raise exception 'Handover % is % and can no longer be composed', p_handover_id, h.status
            using errcode = 'check_violation';
    end if;

    n := keel.compose_handover_shift_data(p_handover_id);
    n := n + keel.compose_handover_beachhead(p_handover_id);
    -- Carry-forward LAST: it de-duplicates against items already composed,
    -- so an item that a source module raised again this shift is not also
    -- carried forward as a second copy of itself.
    n := n + keel.compose_handover_carry_forward(p_handover_id);

    return n;
end
$$;

grant select, insert, update on keel.deviation to keel_app;
grant select on keel.deviation to keel_ai_readonly;
grant execute on function keel.compose_handover_beachhead(uuid),
                         keel.compose_handover_shift_data(uuid),
                         keel.compose_handover_carry_forward(uuid) to keel_app;
