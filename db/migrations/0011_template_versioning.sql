-- =====================================================================
-- 0011  Template versioning
-- =====================================================================
-- A template version is an IMMUTABLE artifact. Captured values bind to a
-- version, never to a mutable template, because a record captured in March
-- must render with March's labels, units and limits forever -- 21 CFR
-- 11.10(c) (accurate retrieval throughout the retention period) and ALCOA
-- "Legible", which MHRA glosses as permanent and understandable.
--
-- Templates are also controlled documents in their own right: 11.10(k)
-- requires revision and change control with an audit trail documenting the
-- time-sequenced modification of systems documentation. Hence the approval
-- lifecycle below rather than a mutable row.
-- =====================================================================

\set ON_ERROR_STOP on

create type keel.template_status as enum
    ('DRAFT','IN_REVIEW','APPROVED','EFFECTIVE','SUPERSEDED','RETIRED');

create table keel.template (
    id         uuid        primary key default uuidv7(),
    tenant_id  uuid        not null references keel.tenant(id),
    code       text        not null,
    name       text        not null,
    category   text,
    created_at timestamptz not null default now(),
    created_by uuid        not null,
    constraint template_code_per_tenant unique (tenant_id, code),
    constraint template_code_shape check (code ~ '^[a-z][a-z0-9-]{0,62}$')
);
select keel.apply_tenant_rls('template');
select keel.attach_audit('template');
create trigger template_no_delete before delete on keel.template
    for each row execute function keel.forbid_delete();

create table keel.template_version (
    id                    uuid    primary key default uuidv7(),
    tenant_id             uuid    not null references keel.tenant(id),
    template_id           uuid    not null references keel.template(id),
    version               integer not null check (version > 0),
    status                keel.template_status not null default 'DRAFT',

    -- NULL while the version is a draft; set when it becomes effective.
    effective_period      tstzrange,

    schedule_pattern_code text,
    signature_steps       jsonb   not null default '[]'::jsonb,

    -- Canonical config-as-code form and its hash. The designer and the CLI
    -- both emit this; there is exactly one representation.
    source_yaml           text,
    source_hash           bytea,

    created_at            timestamptz not null default now(),
    created_by            uuid    not null,
    reviewed_at           timestamptz,
    reviewed_by           uuid,
    approved_at           timestamptz,
    approved_by           uuid,
    approval_signature_id uuid,
    superseded_at         timestamptz,
    superseded_by_version uuid    references keel.template_version(id),

    change_reason         text,
    change_ref            text,        -- MOC / change-request number

    constraint template_version_unique unique (tenant_id, template_id, version),

    -- Approval must be attributable and reasoned (11.10(k)).
    constraint template_version_approval_complete
        check ((approved_at is null) = (approved_by is null)),
    constraint template_version_effective_needs_approval
        check (status not in ('EFFECTIVE','SUPERSEDED')
               or (approved_at is not null and effective_period is not null)),
    constraint template_version_change_reason_required
        check (version = 1 or status = 'DRAFT' or change_reason is not null),

    -- Two people. A version approved by its own author is not a review.
    constraint template_version_approver_distinct
        check (approved_by is null or approved_by <> created_by)
);

-- Only ONE version of a template may be in force at any instant.
--
-- Deliberately an exclusion constraint rather than PG18's temporal primary
-- key `(template_id, effective_period WITHOUT OVERLAPS)`: sections, template
-- parameters and every captured value reference a version by a single stable
-- id, and a composite temporal key would push (template_id, period) into
-- every one of those foreign keys. The guarantee is identical; the ergonomics
-- are not. (asset_location in 0004 uses the temporal PK, where it fits.)
alter table keel.template_version
    add constraint template_version_one_in_force
    exclude using gist (
        template_id with =,
        effective_period with &&
    ) where (status in ('EFFECTIVE','SUPERSEDED'));

select keel.apply_tenant_rls('template_version');
create index on keel.template_version (tenant_id, template_id, version desc);
create index on keel.template_version (tenant_id, status);
select keel.attach_audit('template_version');
create trigger template_version_no_delete before delete on keel.template_version
    for each row execute function keel.forbid_delete();

-- ---------------------------------------------------------------------
-- Sections
-- ---------------------------------------------------------------------
create table keel.section (
    id                  uuid    primary key default uuidv7(),
    tenant_id           uuid    not null references keel.tenant(id),
    template_version_id uuid    not null references keel.template_version(id),
    parent_section_id   uuid    references keel.section(id),
    ordinal             integer not null,
    code                text    not null,
    title               text    not null,

    -- NONE      : one instance
    -- MATRIX    : operator-added rows, min_rows..max_rows
    -- PER_ASSET : one row per asset matching repeat_source, resolved at
    --             render time. Adding a tank to the plant adds it to every
    --             relevant round with no template edit.
    repeat_mode         text    not null default 'NONE'
                        check (repeat_mode in ('NONE','MATRIX','PER_ASSET')),
    repeat_source       jsonb,
    min_rows            integer check (min_rows >= 0),
    max_rows            integer check (max_rows > 0),

    visible_when        text,            -- KeelExpr

    constraint section_code_per_version unique (template_version_id, code),
    constraint section_code_shape check (code ~ '^[a-z][a-z0-9_]{0,62}$'),
    constraint section_not_own_parent check (parent_section_id is null or parent_section_id <> id),
    constraint section_per_asset_needs_source
        check ((repeat_mode = 'PER_ASSET') = (repeat_source is not null)),
    constraint section_rows_only_for_matrix
        check (repeat_mode = 'MATRIX' or (min_rows is null and max_rows is null)),
    constraint section_rows_ordered
        check (min_rows is null or max_rows is null or min_rows <= max_rows)
);
select keel.apply_tenant_rls('section');
create index on keel.section (template_version_id, ordinal);

-- ---------------------------------------------------------------------
-- Template parameters: a parameter_def placed into a section, with
-- per-template overrides. NULL override means "inherit from the catalog".
-- ---------------------------------------------------------------------
create table keel.template_parameter (
    id               uuid    primary key default uuidv7(),
    tenant_id        uuid    not null references keel.tenant(id),
    section_id       uuid    not null references keel.section(id),
    parameter_def_id uuid    not null references keel.parameter_def(id),
    ordinal          integer not null,
    required         boolean not null default true,

    lsl numeric, usl numeric,
    alert_lo numeric, alert_hi numeric,
    action_lo numeric, action_hi numeric,

    default_value    text,
    visible_when     text,               -- KeelExpr
    required_when    text,               -- KeelExpr
    calc_expr        text,               -- KeelExpr, for COMPUTED
    calc_version     integer,
    tag_binding      jsonb,              -- TAG_LINKED: NodeId, mode, max age
    photo_required   boolean not null default false,
    help_text        text,

    constraint template_parameter_position unique (section_id, ordinal),
    constraint template_parameter_once_per_section unique (section_id, parameter_def_id),
    constraint template_parameter_calc_versioned
        check ((calc_expr is null) = (calc_version is null))
);
select keel.apply_tenant_rls('template_parameter');
create index on keel.template_parameter (section_id, ordinal);
create index on keel.template_parameter (tenant_id, parameter_def_id);

-- ---------------------------------------------------------------------
-- Immutability of a published version.
--
-- Once a version leaves DRAFT/IN_REVIEW its content is frozen. Values bind
-- to it, so editing it in place would retroactively rewrite what a historical
-- record means -- which is precisely what 11.10(e) forbids.
-- ---------------------------------------------------------------------
create or replace function keel.template_version_frozen(p_version_id uuid)
returns boolean
language sql
stable
as $$
    select exists (
        select 1 from keel.template_version v
         where v.id = p_version_id
           and v.status in ('APPROVED','EFFECTIVE','SUPERSEDED','RETIRED')
    )
$$;

create or replace function keel.guard_frozen_version()
returns trigger
language plpgsql
as $$
declare
    v_id uuid;
    v_section_id uuid;
begin
    -- Explicit IF, not a CASE expression. plpgsql compiles a CASE into a
    -- single SQL query and must resolve every record field it mentions, so
    -- referencing new.section_id in an untaken branch still fails with
    -- "record new has no field section_id" when the trigger fires on section.
    if tg_table_name = 'section' then
        v_id := coalesce(new.template_version_id, old.template_version_id);
    else
        v_section_id := coalesce(new.section_id, old.section_id);
        select s.template_version_id into v_id
          from keel.section s where s.id = v_section_id;
    end if;

    if keel.template_version_frozen(v_id) then
        raise exception
            'Template version % is published and its content is immutable. '
            'Create a new version instead (21 CFR 11.10(e), 11.10(k)).', v_id
            using errcode = 'restrict_violation';
    end if;
    return coalesce(new, old);
end
$$;

create trigger section_frozen
    before insert or update or delete on keel.section
    for each row execute function keel.guard_frozen_version();

create trigger template_parameter_frozen
    before insert or update or delete on keel.template_parameter
    for each row execute function keel.guard_frozen_version();

-- The version row itself: only lifecycle columns may move once published.
create or replace function keel.template_version_lifecycle()
returns trigger
language plpgsql
as $$
begin
    if old.status in ('EFFECTIVE','SUPERSEDED','RETIRED') then
        if (to_jsonb(new) - 'status' - 'effective_period' - 'superseded_at'
                          - 'superseded_by_version')
           is distinct from
           (to_jsonb(old) - 'status' - 'effective_period' - 'superseded_at'
                          - 'superseded_by_version') then
            raise exception
                'Template version % is published; only its lifecycle may change.', old.id
                using errcode = 'restrict_violation';
        end if;
    end if;

    -- Legal transitions only. A version cannot go back to DRAFT once anyone
    -- has relied on it.
    if new.status is distinct from old.status then
        if not (
            (old.status = 'DRAFT'      and new.status in ('IN_REVIEW','RETIRED')) or
            (old.status = 'IN_REVIEW'  and new.status in ('DRAFT','APPROVED','RETIRED')) or
            (old.status = 'APPROVED'   and new.status in ('EFFECTIVE','RETIRED')) or
            (old.status = 'EFFECTIVE'  and new.status in ('SUPERSEDED','RETIRED')) or
            (old.status = 'SUPERSEDED' and new.status = 'RETIRED')
        ) then
            raise exception 'Illegal template version transition % -> %.',
                old.status, new.status using errcode = 'check_violation';
        end if;
    end if;

    return new;
end
$$;

create trigger template_version_lifecycle
    before update on keel.template_version
    for each row execute function keel.template_version_lifecycle();

-- ---------------------------------------------------------------------
-- As-of resolution. Which version was in force for this template at this
-- instant? This is what makes a historical record renderable exactly as it
-- appeared, years later, with the labels and limits of its own time.
-- ---------------------------------------------------------------------
create or replace function keel.template_version_as_of(
    p_template_id uuid, p_at timestamptz
) returns uuid
language sql
stable
as $$
    select v.id
      from keel.template_version v
     where v.template_id = p_template_id
       and v.status in ('EFFECTIVE','SUPERSEDED')
       and v.effective_period @> p_at
     limit 1
$$;

-- The rendering contract: label, unit and limits AS CAPTURED, resolved
-- through the version a value was bound to rather than through the catalog's
-- current state.
create or replace view keel.template_parameter_resolved as
select tp.id                        as template_parameter_id,
       tp.tenant_id,
       s.template_version_id,
       tv.template_id,
       tv.version                   as template_version_number,
       tv.status                    as template_version_status,
       tv.effective_period,
       s.id                         as section_id,
       s.code                       as section_code,
       s.title                      as section_title,
       s.ordinal                    as section_ordinal,
       s.repeat_mode,
       s.repeat_source,
       tp.ordinal                   as parameter_ordinal,
       pd.id                        as parameter_def_id,
       pd.code                      as parameter_code,
       pd.name                      as parameter_name,
       pd.data_type,
       u.code                       as uom_code,
       pd.precision,
       pd.multiplying_factor,
       coalesce(tp.lsl,       pd.lsl)       as lsl,
       coalesce(tp.usl,       pd.usl)       as usl,
       coalesce(tp.alert_lo,  pd.alert_lo)  as alert_lo,
       coalesce(tp.alert_hi,  pd.alert_hi)  as alert_hi,
       coalesce(tp.action_lo, pd.action_lo) as action_lo,
       coalesce(tp.action_hi, pd.action_hi) as action_hi,
       tp.required,
       tp.visible_when,
       tp.required_when,
       tp.calc_expr,
       tp.calc_version,
       tp.tag_binding,
       tp.photo_required,
       tp.help_text,
       pd.dictionary_id,
       pd.is_critical,
       pd.is_regulatory
from keel.template_parameter tp
join keel.section s          on s.id  = tp.section_id
join keel.template_version tv on tv.id = s.template_version_id
join keel.parameter_def pd   on pd.id = tp.parameter_def_id
left join keel.uom u         on u.id  = pd.uom_id;

grant select on keel.template_parameter_resolved to keel_app, keel_ai_readonly;

-- ---------------------------------------------------------------------
-- Publishing. Approval and activation in one auditable step, so a version
-- can never be effective without an approver and an effective-from instant.
-- ---------------------------------------------------------------------
create or replace function keel.publish_template_version(
    p_version_id uuid,
    p_approver   uuid,
    p_effective_from timestamptz default now()
) returns keel.template_version
language plpgsql
as $$
declare
    v keel.template_version;
    prior_id uuid;
begin
    select * into v from keel.template_version where id = p_version_id for update;
    if v is null then
        raise exception 'Template version % not found', p_version_id;
    end if;
    if v.status <> 'APPROVED' then
        raise exception 'Version % must be APPROVED before publishing (currently %).',
            p_version_id, v.status using errcode = 'check_violation';
    end if;

    -- Close the outgoing version at exactly the instant the new one opens:
    -- adjacent, never overlapping, never with a gap in which no version was
    -- in force.
    select id into prior_id from keel.template_version
     where template_id = v.template_id and status = 'EFFECTIVE'
     for update;

    if prior_id is not null then
        update keel.template_version
           set status = 'SUPERSEDED',
               effective_period = tstzrange(lower(effective_period), p_effective_from, '[)'),
               superseded_at = p_effective_from,
               superseded_by_version = p_version_id
         where id = prior_id;
    end if;

    update keel.template_version
       set status = 'EFFECTIVE',
           effective_period = tstzrange(p_effective_from, null, '[)')
     where id = p_version_id
    returning * into v;

    return v;
end
$$;
