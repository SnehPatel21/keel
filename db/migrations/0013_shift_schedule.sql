-- =====================================================================
-- 0013  Shift patterns, shift instances, round scheduling
-- =====================================================================
-- Shifts are defined in LOCAL WALL CLOCK plus an IANA zone, and materialised
-- into UTC instants. An offset is not a time zone: '+05:30' describes one
-- instant and says nothing about DST rules.
--
-- The consequence that matters, and that naive systems get wrong: with
-- PRESERVE_WALL_CLOCK a 22:00-06:00 night shift is NINE hours on the
-- fall-back night and SEVEN on spring-forward. A system that assumes eight
-- reports false missed rounds twice a year, in every plant, forever.
-- =====================================================================

\set ON_ERROR_STOP on

create table keel.schedule_pattern (
    id         uuid        primary key default uuidv7(),
    tenant_id  uuid        not null references keel.tenant(id),
    code       text        not null,
    name       text        not null,
    -- IANA zone name. NEVER a fixed offset.
    tz_id      text        not null,
    -- PRESERVE_WALL_CLOCK: boundaries stay at 22:00/06:00 local and the
    --   duration varies across a transition. What almost every plant wants,
    --   because the crew turns up at 22:00 by the clock on the wall.
    -- PRESERVE_DURATION: always exactly the stated length; the local
    --   boundary drifts. Used where a process step has a fixed real duration.
    dst_policy text        not null default 'PRESERVE_WALL_CLOCK'
               check (dst_policy in ('PRESERVE_WALL_CLOCK','PRESERVE_DURATION')),
    created_at timestamptz not null default now(),
    created_by uuid        not null,
    constraint schedule_pattern_code_per_tenant unique (tenant_id, code),
    -- Reject an offset masquerading as a zone at the point of entry.
    constraint schedule_pattern_tz_is_iana
        check (tz_id ~ '^[A-Za-z]+(/[A-Za-z0-9_+-]+)+$' or tz_id = 'UTC')
);
select keel.apply_tenant_rls('schedule_pattern');
select keel.attach_audit('schedule_pattern');

create table keel.shift_definition (
    id                  uuid     primary key default uuidv7(),
    tenant_id           uuid     not null references keel.tenant(id),
    schedule_pattern_id uuid     not null references keel.schedule_pattern(id),
    ordinal             integer  not null,
    code                text     not null,
    name                text,
    start_local         time     not null,
    duration            interval not null check (duration > interval '0'),
    -- Handover is a two-signature transaction; the overlap is the window in
    -- which both crews are present.
    handover_required   boolean  not null default true,
    handover_overlap    interval not null default interval '30 minutes',
    constraint shift_definition_code_per_pattern unique (schedule_pattern_id, code),
    constraint shift_definition_ordinal_per_pattern unique (schedule_pattern_id, ordinal),
    constraint shift_definition_duration_sane check (duration <= interval '24 hours')
);
select keel.apply_tenant_rls('shift_definition');

-- ---------------------------------------------------------------------
create table keel.shift_instance (
    id                  uuid        primary key default uuidv7(),
    tenant_id           uuid        not null references keel.tenant(id),
    schedule_pattern_id uuid        not null references keel.schedule_pattern(id),
    shift_definition_id uuid        not null references keel.shift_definition(id),
    scope_asset_id      uuid        not null references keel.asset(id),

    shift_code          text        not null,
    local_date          date        not null,
    starts_at_utc       timestamptz not null,
    ends_at_utc         timestamptz not null,
    tz_id               text        not null,
    -- The offset in force at the START of the shift. Kept because on a
    -- transition night the offset at the end differs, and a printout has to
    -- be able to say which was which.
    start_offset_min    smallint    not null,
    end_offset_min      smallint    not null,

    status              text        not null default 'PLANNED'
                        check (status in ('PLANNED','OPEN','CLOSED','ABANDONED')),

    constraint shift_instance_unique unique (shift_definition_id, scope_asset_id, local_date),
    constraint shift_instance_ordered check (ends_at_utc > starts_at_utc)
);
select keel.apply_tenant_rls('shift_instance');
create index on keel.shift_instance (tenant_id, scope_asset_id, starts_at_utc desc);
create index on keel.shift_instance (tenant_id, status) where status in ('PLANNED','OPEN');

-- Real elapsed hours, which is the whole point of materialising to UTC.
create or replace function keel.shift_hours(s keel.shift_instance)
returns numeric
language sql
immutable
as $$
    select round(extract(epoch from (s.ends_at_utc - s.starts_at_utc))::numeric / 3600, 4)
$$;

-- ---------------------------------------------------------------------
-- Materialisation.
--
-- The local wall-clock end is computed by NAIVE arithmetic first
-- (2026-10-31 22:00 + 8h = 2026-11-01 06:00), and only then converted to
-- UTC. That ordering is the entire DST behaviour: converting first and then
-- adding would produce a fixed 8 hours and silently move the local boundary.
-- ---------------------------------------------------------------------
create or replace function keel.materialise_shifts(
    p_pattern_id     uuid,
    p_scope_asset_id uuid,
    p_from_date      date,
    p_to_date        date
) returns integer
language plpgsql
as $$
declare
    pat     keel.schedule_pattern%rowtype;
    def     keel.shift_definition%rowtype;
    d       date;
    naive_start timestamp;
    naive_end   timestamp;
    s_utc   timestamptz;
    e_utc   timestamptz;
    n       integer := 0;
begin
    select * into pat from keel.schedule_pattern where id = p_pattern_id;
    if pat is null then raise exception 'Schedule pattern % not found', p_pattern_id; end if;

    for def in select * from keel.shift_definition
                where schedule_pattern_id = p_pattern_id order by ordinal
    loop
        d := p_from_date;
        while d <= p_to_date loop
            naive_start := d + def.start_local;
            s_utc := naive_start at time zone pat.tz_id;

            if pat.dst_policy = 'PRESERVE_WALL_CLOCK' then
                -- Wall-clock arithmetic, then convert. 22:00 + 8h is 06:00
                -- tomorrow *on the wall*, whatever the offset does in between.
                naive_end := naive_start + def.duration;
                e_utc := naive_end at time zone pat.tz_id;
            else
                e_utc := s_utc + def.duration;
            end if;

            -- A local start time that does not exist (the skipped hour on
            -- spring-forward) is a configuration error, not something to
            -- silently slide. PostgreSQL maps it forward; detect that the
            -- round-trip does not return what we asked for.
            if (s_utc at time zone pat.tz_id) <> naive_start then
                raise exception
                    'Shift % starts at %, which does not exist on % in %: that local time is '
                    'skipped by the daylight-saving transition.',
                    def.code, def.start_local, d, pat.tz_id
                    using errcode = 'check_violation';
            end if;

            insert into keel.shift_instance
                (tenant_id, schedule_pattern_id, shift_definition_id, scope_asset_id,
                 shift_code, local_date, starts_at_utc, ends_at_utc, tz_id,
                 start_offset_min, end_offset_min)
            values
                (pat.tenant_id, pat.id, def.id, p_scope_asset_id,
                 def.code, d, s_utc, e_utc, pat.tz_id,
                 (extract(epoch from (s_utc at time zone pat.tz_id) - s_utc) / 60)::smallint,
                 (extract(epoch from (e_utc at time zone pat.tz_id) - e_utc) / 60)::smallint)
            on conflict (shift_definition_id, scope_asset_id, local_date) do nothing;

            if found then n := n + 1; end if;
            d := d + 1;
        end loop;
    end loop;

    return n;
end
$$;

comment on function keel.materialise_shifts is
  'Idempotent: re-running over the same range inserts nothing. Shift instances '
  'are referenced by entries and handovers, so they must never be recreated.';

-- ---------------------------------------------------------------------
-- Round scheduling. Step-level, not just route-level: a round is a set of
-- template executions each with its own due window, so "which step was
-- missed" is answerable rather than only "the round was late".
-- ---------------------------------------------------------------------
create table keel.round_schedule (
    id                  uuid     primary key default uuidv7(),
    tenant_id           uuid     not null references keel.tenant(id),
    code                text     not null,
    name                text     not null,
    template_id         uuid     not null references keel.template(id),
    schedule_pattern_id uuid     references keel.schedule_pattern(id),
    scope_asset_id      uuid     not null references keel.asset(id),
    -- Times within the shift at which this round is due.
    offsets_into_shift  interval[] not null default array[interval '0'],
    -- How long after due before it counts as missed.
    grace               interval not null default interval '30 minutes',
    active              boolean  not null default true,
    created_at          timestamptz not null default now(),
    created_by          uuid     not null,
    constraint round_schedule_code_per_tenant unique (tenant_id, code)
);
select keel.apply_tenant_rls('round_schedule');
select keel.attach_audit('round_schedule');

create table keel.round_instance (
    id                uuid        primary key default uuidv7(),
    tenant_id         uuid        not null references keel.tenant(id),
    round_schedule_id uuid        not null references keel.round_schedule(id),
    shift_instance_id uuid        not null references keel.shift_instance(id),
    step_ordinal      integer     not null,
    due_at_utc        timestamptz not null,
    grace_until_utc   timestamptz not null,
    status            text        not null default 'PLANNED'
                      check (status in ('PLANNED','IN_PROGRESS','COMPLETE','MISSED','SUSPENDED')),
    started_at_utc    timestamptz,
    completed_at_utc  timestamptz,
    completed_by      uuid,
    entry_id          uuid,
    suspend_reason    text,
    constraint round_instance_unique unique (round_schedule_id, shift_instance_id, step_ordinal),
    constraint round_instance_grace_after_due check (grace_until_utc >= due_at_utc),
    constraint round_instance_suspend_needs_reason
        check ((status = 'SUSPENDED') = (suspend_reason is not null))
);
select keel.apply_tenant_rls('round_instance');
create index on keel.round_instance (tenant_id, status, due_at_utc);
create index on keel.round_instance (shift_instance_id);

create or replace function keel.materialise_rounds(p_shift_instance_id uuid)
returns integer
language plpgsql
as $$
declare
    si  keel.shift_instance%rowtype;
    sch keel.round_schedule%rowtype;
    off interval;
    i   integer;
    n   integer := 0;
begin
    select * into si from keel.shift_instance where id = p_shift_instance_id;
    if si is null then raise exception 'Shift instance % not found', p_shift_instance_id; end if;

    for sch in select * from keel.round_schedule
                where scope_asset_id = si.scope_asset_id and active
                  and (schedule_pattern_id is null or schedule_pattern_id = si.schedule_pattern_id)
    loop
        i := 0;
        foreach off in array sch.offsets_into_shift loop
            i := i + 1;
            -- Offsets are measured from the shift's UTC start, so a round due
            -- "4 hours in" stays 4 real hours in even on a transition night.
            -- Anything past the shift end is skipped rather than scheduled
            -- into the next crew's watch.
            if si.starts_at_utc + off < si.ends_at_utc then
                insert into keel.round_instance
                    (tenant_id, round_schedule_id, shift_instance_id, step_ordinal,
                     due_at_utc, grace_until_utc)
                values
                    (si.tenant_id, sch.id, si.id, i,
                     si.starts_at_utc + off, si.starts_at_utc + off + sch.grace)
                on conflict (round_schedule_id, shift_instance_id, step_ordinal) do nothing;
                if found then n := n + 1; end if;
            end if;
        end loop;
    end loop;

    return n;
end
$$;

-- Sweep overdue rounds. Deliberately a function, not a trigger: "missed" is
-- a statement about the passage of time, and nothing writes to the row at
-- the moment it becomes true.
create or replace function keel.flag_missed_rounds(p_now timestamptz default now())
returns integer
language plpgsql
as $$
declare n integer;
begin
    update keel.round_instance
       set status = 'MISSED'
     where status = 'PLANNED'
       and grace_until_utc < p_now;
    get diagnostics n = row_count;
    return n;
end
$$;
