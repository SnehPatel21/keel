-- =====================================================================
-- 0012  Entry and value capture
-- =====================================================================
-- THREE TIMESTAMPS, not one:
--   observed_at  when the thing was true          (operator-asserted)
--   recorded_at  when the server wrote it         (server-authoritative)
--   synced_at    when it arrived from a device
-- ALCOA "Contemporaneous" is about the gap between the first two. A single
-- timestamp cannot express it, and back-dating becomes undetectable.
--
-- CORRECTIONS ARE NEW ROWS. A captured value is never updated. 21 CFR
-- 11.10(e): record changes shall not obscure previously recorded
-- information. This also removes almost all offline sync conflict handling
-- as a side effect -- two operators recording the same parameter are not a
-- merge conflict, they are two facts.
-- =====================================================================

\set ON_ERROR_STOP on

create type keel.entry_status as enum
    ('DRAFT','SUBMITTED','IN_REVIEW','APPROVED','REJECTED','AMENDED','VOID');

create table keel.log_entry (
    -- Client-generated uuidv7: a device offline for a week must be able to
    -- mint ids that stay unique and time-ordered without asking the server.
    id                    uuid        not null,
    tenant_id             uuid        not null references keel.tenant(id),
    template_version_id   uuid        not null references keel.template_version(id),
    asset_id              uuid        references keel.asset(id),

    batch_ref             text,
    lot_ref               text,
    product_ref           text,

    status                keel.entry_status not null default 'DRAFT',

    observed_at_utc       timestamptz not null,
    observed_offset_min   smallint    not null,
    observed_tz           text        not null,
    recorded_at_utc       timestamptz not null default clock_timestamp(),
    device_captured_at_utc timestamptz,
    synced_at_utc         timestamptz,
    device_clock_skew_ms  bigint,
    clock_suspect         boolean     not null default false,

    -- Positive = recorded after it was observed. Flagged, never rejected:
    -- refusing a late entry loses field data, and losing field data is how
    -- you lose the plant's trust.
    late_entry_minutes    integer generated always as
        (floor(extract(epoch from (recorded_at_utc - observed_at_utc)) / 60)::integer) stored,
    late_entry_reason_code text,

    entered_by            uuid        not null,
    entered_by_printed_name text      not null,
    on_behalf_of          uuid,

    device_id             uuid,
    app_version           text,
    ip                    inet,
    gps_lat               numeric(9,6), gps_lon numeric(9,6), gps_accuracy_m numeric,
    geofence_ok           boolean,
    scan_verified         boolean,

    -- No foreign key: a partitioned table's primary key must include the
    -- partition column, so referencing it needs (id, observed_at_utc), and a
    -- correction legitimately carries a different observed_at from the entry
    -- it supersedes. Integrity is enforced by keel.supersede_entry(), which is
    -- the only supported way to create the link.
    supersedes_id         uuid,
    superseded_by_id      uuid,
    correction_reason_code text,
    correction_reason_text text,

    snapshot              jsonb,
    content_hash          bytea,
    canon_version         smallint    not null default 1,

    constraint log_entry_observed_not_future
        check (observed_at_utc <= now() + interval '1 hour'),
    constraint log_entry_correction_needs_reason
        check ((supersedes_id is null) = (correction_reason_code is null)),
    constraint log_entry_not_own_predecessor
        check (supersedes_id is null or supersedes_id <> id),

    -- The partition key must appear in every unique index, so the key is
    -- (id, observed_at_utc) rather than id alone.
    primary key (id, observed_at_utc)
) partition by range (observed_at_utc);

select keel.apply_tenant_rls('log_entry');
create index on keel.log_entry (tenant_id, template_version_id, observed_at_utc desc);
create index on keel.log_entry (tenant_id, asset_id, observed_at_utc desc);
create index on keel.log_entry (tenant_id, entered_by, observed_at_utc desc);
create index on keel.log_entry (tenant_id, status) where status <> 'APPROVED';

-- ---------------------------------------------------------------------
create table keel.parameter_value (
    id                    uuid        not null default uuidv7(),
    tenant_id             uuid        not null,
    entry_id              uuid        not null,
    template_parameter_id uuid        not null references keel.template_parameter(id),
    parameter_def_id      uuid        not null references keel.parameter_def(id),
    -- Denormalised so a PER_ASSET row knows which asset it describes without
    -- re-resolving the filter, which may since have matched a different set.
    asset_id              uuid        references keel.asset(id),
    row_ordinal           integer     not null default 0,
    row_key               text,

    num_value             numeric,
    txt_value             text,
    bool_value            boolean,
    ts_value              timestamptz,
    interval_value        interval,
    json_value            jsonb,

    -- AS CAPTURED. A record from 2027 renders with 2027's unit and label even
    -- after the catalog has moved on.
    uom_code              text,
    label_at_capture      text,
    raw_value             numeric,
    raw_uom_code          text,
    applied_factor        numeric,

    source                text        not null default 'MANUAL'
                          check (source in ('MANUAL','OPCUA','SPARKPLUG','PI','CALC','IMPORT','API')),
    quality_code          integer,
    source_timestamp      timestamptz,
    server_timestamp      timestamptz,
    source_node_id        text,
    source_cert_thumbprint text,
    source_seq            bigint,
    source_bd_seq         bigint,

    calc_expr_version     integer,
    calc_input_value_ids  uuid[],

    breach_level          text        not null default 'NONE'
                          check (breach_level in ('NONE','ALERT','ACTION','SPEC')),
    -- ALCOA "Complete": a blank required field must say WHY it is blank.
    not_recorded_reason_code text,

    observed_at_utc       timestamptz not null,
    recorded_at_utc       timestamptz not null default clock_timestamp(),

    primary key (id, observed_at_utc),
    constraint parameter_value_one_row_per_slot
        unique (entry_id, template_parameter_id, row_ordinal, observed_at_utc)
) partition by range (observed_at_utc);

select keel.apply_tenant_rls('parameter_value');
create index on keel.parameter_value (tenant_id, parameter_def_id, observed_at_utc desc)
    include (num_value, breach_level);
create index on keel.parameter_value (entry_id);
create index on keel.parameter_value (tenant_id, asset_id, parameter_def_id, observed_at_utc desc);
create index on keel.parameter_value (tenant_id, observed_at_utc desc)
    where breach_level <> 'NONE';

-- ---------------------------------------------------------------------
-- Partitions. Monthly, created on demand. TimescaleDB would do this, but it
-- has no Windows build and -- more importantly -- depending on it would tie
-- the schema to a source-available extension that some air-gapped and
-- government procurement forbids. Native partitioning keeps the on-prem
-- artifact pure PostgreSQL.
-- ---------------------------------------------------------------------
create or replace function keel.ensure_value_partition(p_ts timestamptz)
returns void
language plpgsql
security definer
set search_path = keel, pg_catalog, pg_temp
as $$
declare
    from_ts date := date_trunc('month', p_ts at time zone 'UTC')::date;
    to_ts   date := (date_trunc('month', p_ts at time zone 'UTC') + interval '1 month')::date;
    suffix  text := to_char(from_ts, 'YYYYMM');
    t       text;
begin
    foreach t in array array['log_entry','parameter_value'] loop
        if to_regclass(format('keel.%I', t || '_p' || suffix)) is null then
            execute format(
                'create table keel.%I partition of keel.%I for values from (%L) to (%L)',
                t || '_p' || suffix, t, from_ts, to_ts);
        end if;
    end loop;
end
$$;

revoke all on function keel.ensure_value_partition(timestamptz) from public;
grant execute on function keel.ensure_value_partition(timestamptz) to keel_app;

-- A partition inherits its parent's RLS policy, so the coverage check must
-- not demand a policy of its own on each partition.
create or replace function keel.assert_rls_complete()
returns table (table_name text, problem text)
language sql
stable
as $$
    select c.relname::text,
           case
             when not c.relrowsecurity  then 'RLS not enabled'
             when not c.relforcerowsecurity then 'RLS not FORCED (owner bypasses)'
             else 'no policy defined'
           end
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    join pg_attribute a on a.attrelid = c.oid
                       and a.attname  = 'tenant_id'
                       and a.attnum   > 0
                       and not a.attisdropped
    where n.nspname = 'keel'
      and c.relkind in ('r','p')
      and not c.relispartition          -- governed by the parent's policy
      and ( not c.relrowsecurity
            or not c.relforcerowsecurity
            or not exists (select 1 from pg_policy p where p.polrelid = c.oid) );
$$;

-- ---------------------------------------------------------------------
-- Values are immutable. A correction is a NEW ENTRY that supersedes the old
-- one, not an edit.
-- ---------------------------------------------------------------------
create or replace function keel.value_immutable()
returns trigger
language plpgsql
as $$
begin
    raise exception
        'Captured values are immutable. Record a correction as a new entry with '
        'supersedes_id and a reason (21 CFR 11.10(e)).'
        using errcode = 'restrict_violation';
end
$$;

create trigger parameter_value_immutable
    before update or delete on keel.parameter_value
    for each row execute function keel.value_immutable();

create trigger log_entry_no_delete before delete on keel.log_entry
    for each row execute function keel.forbid_delete();

-- ---------------------------------------------------------------------
-- Write-time enrichment: resolve the limits that were IN FORCE for this
-- entry's template version, apply the multiplying factor, and classify the
-- breach. Doing this at read time instead would silently re-interpret a
-- historical reading against limits that have since changed.
-- ---------------------------------------------------------------------
create or replace function keel.value_enrich()
returns trigger
language plpgsql
as $$
declare
    r record;
    v_observed timestamptz;
begin
    -- observed_at_utc must be supplied by the caller, not derived here.
    -- PostgreSQL routes a row to its partition BEFORE firing the parent's
    -- BEFORE ROW trigger, so a trigger physically cannot fill in the
    -- partition key. The trigger's job is to VERIFY it, which is the more
    -- useful check anyway: a value whose observed_at disagrees with its
    -- entry's would silently land in the wrong partition and break every
    -- as-of query over it.
    if new.observed_at_utc is null then
        raise exception
            'parameter_value.observed_at_utc must be supplied: it is the partition key, '
            'and partition routing happens before this trigger runs. Copy it from the entry.'
            using errcode = 'not_null_violation';
    end if;

    select e.observed_at_utc into v_observed
      from keel.log_entry e where e.id = new.entry_id limit 1;
    if v_observed is null then
        raise exception 'Entry % not found', new.entry_id;
    end if;
    if new.observed_at_utc <> v_observed then
        raise exception
            'parameter_value.observed_at_utc (%) does not match its entry (%).',
            new.observed_at_utc, v_observed
            using errcode = 'check_violation';
    end if;

    select * into r from keel.template_parameter_resolved
     where template_parameter_id = new.template_parameter_id;
    if r is null then
        raise exception 'Template parameter % not found', new.template_parameter_id;
    end if;

    new.parameter_def_id := r.parameter_def_id;
    new.label_at_capture := coalesce(new.label_at_capture, r.parameter_name);
    new.uom_code         := coalesce(new.uom_code, r.uom_code);

    -- raw_value is what the operator or instrument reported; num_value is
    -- what it means. Both are kept: ALCOA "Original" applies to the reading
    -- as taken, not only to the converted figure.
    if new.num_value is null and new.raw_value is not null then
        new.applied_factor := coalesce(new.applied_factor, r.multiplying_factor, 1);
        new.num_value := new.raw_value * new.applied_factor;
    end if;

    new.breach_level := keel.classify_breach(
        new.num_value, r.lsl, r.usl, r.action_lo, r.action_hi, r.alert_lo, r.alert_hi);

    -- A required parameter left blank must say why.
    if r.required
       and new.num_value is null and new.txt_value is null and new.bool_value is null
       and new.ts_value is null and new.interval_value is null and new.json_value is null
       and new.not_recorded_reason_code is null then
        raise exception
            'Parameter % is required and was left blank without a reason code '
            '(ALCOA: Complete).', r.parameter_code
            using errcode = 'check_violation';
    end if;

    return new;
end
$$;

create trigger parameter_value_enrich
    before insert on keel.parameter_value
    for each row execute function keel.value_enrich();

-- ---------------------------------------------------------------------
-- Supersede: the only way to change what was recorded.
-- ---------------------------------------------------------------------
create or replace function keel.supersede_entry(
    p_old_id uuid, p_new_id uuid, p_reason_code text, p_reason_text text default null
) returns void
language plpgsql
as $$
declare old_status keel.entry_status;
begin
    if p_reason_code is null then
        raise exception 'A correction requires a reason code (EU GMP Annex 11 cl.9).'
            using errcode = 'check_violation';
    end if;

    select status into old_status from keel.log_entry where id = p_old_id;
    if old_status is null then raise exception 'Entry % not found', p_old_id; end if;
    if old_status = 'VOID' then
        raise exception 'Entry % is void and cannot be superseded', p_old_id;
    end if;

    update keel.log_entry set superseded_by_id = p_new_id, status = 'AMENDED'
     where id = p_old_id;

    update keel.log_entry
       set supersedes_id = p_old_id,
           correction_reason_code = p_reason_code,
           correction_reason_text = p_reason_text
     where id = p_new_id;
end
$$;

-- ---------------------------------------------------------------------
-- PER_ASSET expansion: resolve a section's asset filter against the tree AS
-- IT IS NOW. Adding a tank to the plant adds it to the round without editing
-- (and re-approving) the template.
-- ---------------------------------------------------------------------
create or replace function keel.expand_per_asset(p_section_id uuid)
returns table (asset_id uuid, asset_code text, asset_name text)
language plpgsql
stable
as $$
declare
    src        jsonb;
    want_type  text;
    under_path text;
begin
    select s.repeat_source into src from keel.section s
     where s.id = p_section_id and s.repeat_mode = 'PER_ASSET';
    if src is null then return; end if;

    want_type  := src #>> '{assetFilter,type}';
    under_path := src #>> '{assetFilter,under}';

    return query
        select a.id, a.code, a.name
          from keel.asset a
         where a.status = 'ACTIVE'
           and (want_type  is null or a.asset_type = want_type)
           and (under_path is null or a.path <@ under_path::ltree)
         order by a.path;
end
$$;

-- Current values, with everything needed to render them as captured.
create or replace view keel.entry_value_rendered as
select e.id                as entry_id,
       e.tenant_id,
       e.status,
       e.observed_at_utc,
       e.observed_tz,
       e.recorded_at_utc,
       e.late_entry_minutes,
       e.entered_by_printed_name,
       e.supersedes_id,
       e.superseded_by_id,
       tv.version          as template_version,
       t.code              as template_code,
       v.template_parameter_id,
       v.row_ordinal,
       v.row_key,
       v.asset_id,
       v.label_at_capture,
       v.uom_code,
       v.num_value, v.txt_value, v.bool_value, v.ts_value,
       v.raw_value, v.applied_factor,
       v.breach_level,
       v.not_recorded_reason_code,
       v.source, v.quality_code, v.source_timestamp
from keel.log_entry e
join keel.template_version tv on tv.id = e.template_version_id
join keel.template t          on t.id  = tv.template_id
left join keel.parameter_value v on v.entry_id = e.id
                                and v.observed_at_utc = e.observed_at_utc;

grant select on keel.entry_value_rendered to keel_app, keel_ai_readonly;
