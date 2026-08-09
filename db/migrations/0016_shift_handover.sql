-- =====================================================================
-- 0016  Shift handover
-- =====================================================================
-- The category-defining feature, and the one with a hard regulatory hook:
-- 49 CFR 192.631(b) requires pipeline operators to establish "a method of
-- recording controller shift-changes and any hand-over of responsibility
-- between controllers", and (c) requires the operator to define the CONTENT
-- of information to be exchanged.
--
-- HSE's model (OTO 96 003, "Effective Shift Handover") has three elements,
-- and this schema implements them literally:
--   1. a period of PREPARATION by outgoing personnel
--   2. two-way COMMUNICATION, with both parties taking joint responsibility
--   3. CROSS-CHECKING by incoming personnel as they assume responsibility
--
-- A one-sided log entry is not a handover. Poor communication at shift
-- handover is cited by HSE as a contributor to Piper Alpha, Grangemouth,
-- Texas City and Buncefield.
-- =====================================================================

\set ON_ERROR_STOP on

create table keel.handover (
    id                    uuid        primary key default uuidv7(),
    tenant_id             uuid        not null references keel.tenant(id),
    from_shift_instance_id uuid       not null references keel.shift_instance(id),
    to_shift_instance_id   uuid       not null references keel.shift_instance(id),
    scope_asset_id        uuid        not null references keel.asset(id),

    -- HSE is explicit that the written log SUPPORTS the verbal briefing
    -- rather than replacing it, and remote handover is a known higher-risk
    -- category (HSE CRR 432/2002), so the method is recorded and reportable.
    method                text        not null default 'FACE_TO_FACE'
                          check (method in ('FACE_TO_FACE','TELEPHONE','REMOTE','WRITTEN_ONLY')),
    risk_level            text        not null default 'NORMAL'
                          check (risk_level in ('NORMAL','ELEVATED')),

    -- Element 1. Both timestamps are kept so preparation TIME is measurable:
    -- a handover finalised in under a few minutes was not prepared, and that
    -- is a quality signal no paper logbook can produce.
    prepared_started_at   timestamptz not null default now(),
    finalised_at          timestamptz,

    outgoing_signature_id uuid references keel.signature(id),
    incoming_signature_id uuid references keel.signature(id),
    supervisor_countersignature_id uuid references keel.signature(id),

    status                text        not null default 'DRAFT'
                          check (status in ('DRAFT','READY','HANDED_OVER','ACCEPTED','DISPUTED')),
    dispute_reason        text,
    narrative             text,

    constraint handover_shifts_differ check (from_shift_instance_id <> to_shift_instance_id),
    constraint handover_unique unique (from_shift_instance_id, to_shift_instance_id),
    constraint handover_dispute_needs_reason
        check ((status = 'DISPUTED') = (dispute_reason is not null))
);

select keel.apply_tenant_rls('handover');
select keel.attach_audit('handover');
create trigger handover_no_delete before delete on keel.handover
    for each row execute function keel.forbid_delete();
create index on keel.handover (tenant_id, scope_asset_id, prepared_started_at desc);

-- Real preparation time, in minutes.
create or replace function keel.handover_prep_minutes(h keel.handover)
returns numeric
language sql
immutable
as $$
    select case when h.finalised_at is null then null
           else round(extract(epoch from (h.finalised_at - h.prepared_started_at))::numeric / 60, 1)
           end
$$;

create or replace function keel.handover_min_prep_minutes()
returns numeric language sql immutable as $$ select 5::numeric $$;

-- ---------------------------------------------------------------------
create table keel.handover_item (
    id                uuid        primary key default uuidv7(),
    tenant_id         uuid        not null references keel.tenant(id),
    handover_id       uuid        not null references keel.handover(id),

    -- AUTO items are composed from structured data already in the system.
    -- An operator may annotate one or mark it not applicable WITH A REASON,
    -- but may never delete it: items silently dropping out of the log is the
    -- single most common handover failure in the literature.
    source            text        not null check (source in ('AUTO','MANUAL','CARRIED')),
    category          text        not null check (category in (
                        'PLANT_STATUS','DEVIATION','PERMIT','ISOLATION','OVERRIDE',
                        'ALARM','INCIDENT','OPEN_TASK','WORK_ORDER','PLANNED_ACTIVITY',
                        'STAFFING','ENVIRONMENTAL','INSTRUCTION','MATERIAL')),
    ref_type          text,
    ref_id            uuid,
    title             text        not null,
    detail            text,
    priority          text        not null default 'NORMAL'
                      check (priority in ('LOW','NORMAL','HIGH','CRITICAL')),

    -- Carry-forward chain. age_shifts is what makes a stale item visible.
    origin_handover_id uuid,
    age_shifts        integer     not null default 0,

    requires_ack      boolean     not null default true,
    acknowledged_by   uuid,
    acknowledged_at   timestamptz,
    ack_note          text,

    na_reason         text,
    closed_at         timestamptz,
    closed_by         uuid,
    close_reason      text,

    created_at        timestamptz not null default now(),

    constraint handover_item_ack_complete
        check ((acknowledged_at is null) = (acknowledged_by is null)),
    constraint handover_item_close_complete
        check ((closed_at is null) = (closed_by is null)),
    constraint handover_item_close_needs_reason
        check ((closed_at is null) or (close_reason is not null))
);

select keel.apply_tenant_rls('handover_item');
create index on keel.handover_item (handover_id, category);
create index on keel.handover_item (tenant_id, age_shifts desc) where closed_at is null;

-- AUTO items are never deleted; N/A with a reason is the only way out.
create or replace function keel.handover_item_guard()
returns trigger
language plpgsql
as $$
begin
    if tg_op = 'DELETE' then
        if old.source in ('AUTO','CARRIED') then
            raise exception
                'A % handover item cannot be deleted. Mark it not applicable with a '
                'reason instead - items silently leaving the log is the most common '
                'handover failure there is.', old.source
                using errcode = 'restrict_violation';
        end if;
        return old;
    end if;

    if new.na_reason is not null and old.na_reason is null then
        -- Marking N/A counts as dealing with it.
        new.acknowledged_at := coalesce(new.acknowledged_at, now());
        new.acknowledged_by := coalesce(new.acknowledged_by, keel.current_actor_id());
    end if;
    return new;
end
$$;

create trigger handover_item_guard
    before update or delete on keel.handover_item
    for each row execute function keel.handover_item_guard();

-- ---------------------------------------------------------------------
-- Auto-composition.
--
-- The operator's effort should go into judgement and exceptions, which is
-- where the HSE research says the value is; the system supplies the facts.
-- Sources implemented here are the ones whose data already exists. Permits,
-- isolations, overrides, alarms and incidents arrive with their own modules
-- (build-order item 13) and are listed in the category vocabulary above so
-- the shape does not change when they do.
-- ---------------------------------------------------------------------
create or replace function keel.compose_handover(p_handover_id uuid)
returns integer
language plpgsql
as $$
declare
    h   keel.handover%rowtype;
    s   keel.shift_instance%rowtype;
    n   integer := 0;
    prev integer := 0;
begin
    select * into h from keel.handover where id = p_handover_id;
    if h.id is null then raise exception 'Handover % not found', p_handover_id; end if;
    if h.status <> 'DRAFT' then
        raise exception 'Handover % is % and can no longer be composed', p_handover_id, h.status
            using errcode = 'check_violation';
    end if;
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
    get diagnostics prev = row_count;
    n := n + prev;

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
    get diagnostics prev = row_count;
    n := n + prev;

    -- Carry-forward: anything the previous handover left unclosed.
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
    get diagnostics prev = row_count;
    n := n + prev;

    return n;
end
$$;

-- ---------------------------------------------------------------------
-- Blocking exceptions. Configurable per pattern later; for now the rule is
-- that a CRITICAL open item cannot be handed over unacknowledged.
-- ---------------------------------------------------------------------
create or replace function keel.handover_blocking_exceptions(p_handover_id uuid)
returns table (item_id uuid, category text, title text, reason text)
language sql
stable
as $$
    select i.id, i.category, i.title,
           case when i.age_shifts >= 5
                then format('carried for %s shifts without being closed', i.age_shifts)
                else 'critical item still open' end
      from keel.handover_item i
     where i.handover_id = p_handover_id
       and i.closed_at is null
       and i.na_reason is null
       and (i.priority = 'CRITICAL' or i.age_shifts >= 5)
$$;

-- ---------------------------------------------------------------------
-- Element 2: the exchange. Outgoing signs "Responsibility Transferred".
-- ---------------------------------------------------------------------
create or replace function keel.hand_over(
    p_handover_id uuid, p_signer uuid, p_auth_method text, p_components text[]
) returns keel.sign_result
language plpgsql
as $$
declare
    h   keel.handover%rowtype;
    b   record;
    r   keel.sign_result;
    sid uuid;
begin
    select * into h from keel.handover where id = p_handover_id for update;
    if h.id is null then raise exception 'Handover % not found', p_handover_id; end if;
    if h.status not in ('DRAFT','READY') then
        return row(null::uuid, 'DENIED', 'WRONG_STATE',
                   format('Handover is %s', h.status))::keel.sign_result;
    end if;

    for b in select * from keel.handover_blocking_exceptions(p_handover_id) loop
        return row(null::uuid, 'DENIED', 'BLOCKING_EXCEPTION',
                   format('%s: %s (%s)', b.category, b.title, b.reason))::keel.sign_result;
    end loop;

    if not keel.user_has_permission(p_signer, 'handover.give') then
        return row(null::uuid, 'DENIED', 'NOT_AUTHORISED',
                   'Signer lacks handover.give')::keel.sign_result;
    end if;

    update keel.handover
       set finalised_at = coalesce(finalised_at, now()), status = 'READY'
     where id = p_handover_id;

    insert into keel.signature (
        tenant_id, record_type, record_id, content_hash,
        signer_user_id, signer_printed_name, signer_username,
        meaning_code, meaning_text, auth_method, components_presented)
    select h.tenant_id, 'handover', h.id,
           sha256(convert_to(keel.kcf(keel.handover_canonical(h.id)), 'UTF8')),
           u.id, u.printed_name, u.username,
           'HANDOVER_GIVE', 'Responsibility Transferred', p_auth_method, p_components
      from keel.app_user u where u.id = p_signer
    returning id into sid;

    update keel.handover
       set outgoing_signature_id = sid, status = 'HANDED_OVER'
     where id = p_handover_id;

    r := row(sid, 'SIGNED', null, null)::keel.sign_result;
    return r;
end
$$;

-- ---------------------------------------------------------------------
-- Element 3: cross-checking. The incoming operator works through items ONE
-- AT A TIME, and cannot assume responsibility until every item requiring
-- acknowledgement has been acknowledged individually. A single blanket
-- signature is not a cross-check.
-- ---------------------------------------------------------------------
create or replace function keel.acknowledge_handover_item(
    p_item_id uuid, p_user uuid, p_note text default null
) returns void
language plpgsql
as $$
declare h keel.handover%rowtype; i keel.handover_item%rowtype;
begin
    select * into i from keel.handover_item where id = p_item_id;
    if i.id is null then raise exception 'Handover item % not found', p_item_id; end if;
    select * into h from keel.handover where id = i.handover_id;
    if h.status <> 'HANDED_OVER' then
        raise exception
            'Items are cross-checked after the outgoing signature, not before (handover is %s).',
            h.status using errcode = 'check_violation';
    end if;

    update keel.handover_item
       set acknowledged_by = p_user, acknowledged_at = now(), ack_note = p_note
     where id = p_item_id;
end
$$;

create or replace function keel.accept_handover(
    p_handover_id uuid, p_signer uuid, p_auth_method text, p_components text[]
) returns keel.sign_result
language plpgsql
as $$
declare
    h        keel.handover%rowtype;
    outstanding integer;
    sid      uuid;
begin
    select * into h from keel.handover where id = p_handover_id for update;
    if h.id is null then raise exception 'Handover % not found', p_handover_id; end if;
    if h.status <> 'HANDED_OVER' then
        return row(null::uuid, 'DENIED', 'WRONG_STATE',
                   format('Handover is %s', h.status))::keel.sign_result;
    end if;

    if not keel.user_has_permission(p_signer, 'handover.accept') then
        return row(null::uuid, 'DENIED', 'NOT_AUTHORISED',
                   'Signer lacks handover.accept')::keel.sign_result;
    end if;

    -- The two-way principle: the same person cannot hand over to themselves.
    if exists (select 1 from keel.signature x
                where x.id = h.outgoing_signature_id and x.signer_user_id = p_signer) then
        return row(null::uuid, 'DENIED', 'SAME_PERSON',
                   'A handover is an exchange between two people (HSE: two-way, joint responsibility)')
               ::keel.sign_result;
    end if;

    select count(*) into outstanding
      from keel.handover_item i
     where i.handover_id = p_handover_id
       and i.requires_ack and i.acknowledged_at is null and i.na_reason is null;

    if outstanding > 0 then
        return row(null::uuid, 'DENIED', 'ITEMS_UNACKNOWLEDGED',
                   format('%s item(s) have not been cross-checked individually', outstanding))
               ::keel.sign_result;
    end if;

    insert into keel.signature (
        tenant_id, record_type, record_id, content_hash,
        signer_user_id, signer_printed_name, signer_username,
        meaning_code, meaning_text, auth_method, components_presented)
    select h.tenant_id, 'handover', h.id,
           sha256(convert_to(keel.kcf(keel.handover_canonical(h.id)), 'UTF8')),
           u.id, u.printed_name, u.username,
           'HANDOVER_ACCEPT', 'Responsibility Assumed', p_auth_method, p_components
      from keel.app_user u where u.id = p_signer
    returning id into sid;

    update keel.handover set incoming_signature_id = sid, status = 'ACCEPTED'
     where id = p_handover_id;

    return row(sid, 'SIGNED', null, null)::keel.sign_result;
end
$$;

create or replace function keel.handover_canonical(p_handover_id uuid)
returns jsonb
language sql
stable
as $$
    select jsonb_build_object(
        'canon', 'keel-handover-v1',
        'handoverId', h.id,
        'fromShift', h.from_shift_instance_id,
        'toShift', h.to_shift_instance_id,
        'method', h.method,
        'riskLevel', h.risk_level,
        'narrative', h.narrative,
        'items', coalesce((
            select jsonb_agg(jsonb_build_object(
                       'category', i.category, 'title', i.title, 'detail', i.detail,
                       'priority', i.priority, 'source', i.source, 'ageShifts', i.age_shifts)
                   order by i.category, i.title)
              from keel.handover_item i where i.handover_id = h.id), '[]'::jsonb))
    from keel.handover h where h.id = p_handover_id
$$;

-- ---------------------------------------------------------------------
-- Handover Health. These are auditable KPIs no paper logbook can produce,
-- and they are what a process-safety manager actually buys.
-- ---------------------------------------------------------------------
create or replace view keel.handover_health as
select h.tenant_id,
       h.scope_asset_id,
       h.id                                as handover_id,
       h.status,
       h.method,
       h.risk_level,
       keel.handover_prep_minutes(h)       as prep_minutes,
       -- A handover "prepared" in under five minutes was not prepared.
       (keel.handover_prep_minutes(h) is not null
        and keel.handover_prep_minutes(h) < keel.handover_min_prep_minutes())
                                           as prep_too_short,
       (h.outgoing_signature_id is not null
        and h.incoming_signature_id is not null) as dual_signed,
       (select count(*) from keel.handover_item i where i.handover_id = h.id) as items,
       (select count(*) from keel.handover_item i
         where i.handover_id = h.id and i.closed_at is null)                  as items_open,
       (select count(*) from keel.handover_item i
         where i.handover_id = h.id and i.source = 'CARRIED')                 as items_carried,
       (select coalesce(max(i.age_shifts), 0) from keel.handover_item i
         where i.handover_id = h.id and i.closed_at is null)                  as oldest_carry_shifts,
       (select count(*) from keel.handover_blocking_exceptions(h.id))         as blocking_exceptions,
       h.prepared_started_at,
       h.finalised_at
from keel.handover h;

grant select on keel.handover_health to keel_app, keel_ai_readonly;
