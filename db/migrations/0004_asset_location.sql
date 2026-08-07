-- =====================================================================
-- 0004  Asset tree, location tree, external identity mapping
-- =====================================================================
-- Replaces the seven flat master tables (zone/plant/building/location/
-- area/unit/machine) with ONE self-referencing hierarchy carrying an
-- ISA-95 role label, plus a SEPARATE location tree.
--
-- Why location is separate: assets move, buildings do not. Forcing
-- "building" into the ISA-95 equipment hierarchy breaks every mapping to
-- the customer's MES and ERP, permanently. ISA-95 levels are also
-- SKIPPABLE — ISA-88 explicitly permits excluding levels except Unit — so
-- level_role is a label, never a depth constraint.
-- =====================================================================

\set ON_ERROR_STOP on

create type keel.asset_level_role as enum (
    'ENTERPRISE','SITE','AREA','WORK_CENTER','WORK_UNIT',
    'EQUIPMENT_MODULE','CONTROL_MODULE'
);

create table keel.asset (
    id             uuid        primary key default uuidv7(),
    tenant_id      uuid        not null references keel.tenant(id),
    parent_id      uuid        references keel.asset(id),
    path           ltree       not null,
    level_role     keel.asset_level_role not null,
    asset_type     text,                       -- customer vocabulary: 'Reactor','Pump'
    code           text        not null,
    name           text        not null,
    -- IANA zone. Normally set at SITE and inherited; resolved via
    -- keel.asset_tz(). Never store a fixed UTC offset here.
    tz_id          text,
    criticality    text        check (criticality in ('A','B','C')),
    status         text        not null default 'ACTIVE'
                   check (status in ('ACTIVE','INACTIVE','DECOMMISSIONED')),
    attrs          jsonb       not null default '{}'::jsonb,
    created_at     timestamptz not null default now(),
    created_by     uuid        not null,
    deactivated_at timestamptz,
    deactivated_by uuid,
    deactivation_reason text,

    constraint asset_code_per_tenant unique (tenant_id, code),
    constraint asset_not_own_parent  check (parent_id is null or parent_id <> id),
    constraint asset_deactivation_needs_reason
        check ((deactivated_at is null) = (deactivation_reason is null))
);

select keel.apply_tenant_rls('asset');
create index on keel.asset using gist (path);
create index on keel.asset (tenant_id, parent_id);
create index on keel.asset (tenant_id, asset_type) where status = 'ACTIVE';
create index on keel.asset using gin (name gin_trgm_ops);

create trigger asset_no_delete before delete on keel.asset
    for each row execute function keel.forbid_delete();

comment on column keel.asset.level_role is
  'ISA-95 / IEC 62264 role label. Levels are SKIPPABLE: a site may attach a '
  'WORK_UNIT directly to an AREA. Never treat this as tree depth.';

-- ---------------------------------------------------------------------
-- Path maintenance. ltree labels allow [A-Za-z0-9_] only, so codes are
-- normalised into a label; the human-facing code column is untouched.
-- ---------------------------------------------------------------------
create or replace function keel.ltree_label(p_code text)
returns text
language sql
immutable
as $$
    select regexp_replace(lower(p_code), '[^a-z0-9_]', '_', 'g')
$$;

create or replace function keel.asset_sync_path()
returns trigger
language plpgsql
as $$
declare
    parent_path ltree;
begin
    if new.parent_id is null then
        new.path := keel.ltree_label(new.code)::ltree;
    else
        select a.path into parent_path
        from keel.asset a
        where a.id = new.parent_id;

        if parent_path is null then
            raise exception 'Parent asset % not found', new.parent_id;
        end if;

        -- Cycle guard: the proposed parent must not already sit inside this
        -- node's own subtree. Tested against the OLD path and the PARENT's
        -- path -- comparing new.path to old.path cannot work, because
        -- new.path is derived from the parent and is a descendant of it by
        -- construction. (Self-parenting is caught by asset_not_own_parent.)
        if tg_op = 'UPDATE' and parent_path <@ old.path then
            raise exception
                'Cannot move asset % beneath %: that is inside its own subtree',
                new.code, parent_path::text
                using errcode = 'check_violation';
        end if;

        new.path := parent_path || keel.ltree_label(new.code)::ltree;
    end if;

    return new;
end
$$;

create trigger asset_sync_path
    before insert or update of code, parent_id on keel.asset
    for each row execute function keel.asset_sync_path();

-- Re-path descendants when a node moves or is renamed.
--
-- Two subtleties, both of which bite:
--
-- 1. This trigger must NOT be declared "AFTER UPDATE OF path". Postgres
--    decides whether an "UPDATE OF <col>" trigger fires by looking at the
--    columns named in the statement's SET list, NOT at values a BEFORE
--    trigger subsequently changed. asset_sync_path() rewrites NEW.path
--    while the statement itself only ever sets parent_id or code, so an
--    "OF path" trigger would silently never fire and descendants would
--    keep stale paths forever.
--
-- 2. The recursion guard is pg_trigger_depth() = 0, NOT = 1. An AFTER row
--    trigger's WHEN clause is evaluated during the outer statement, before
--    the trigger function is entered, so at top level the depth is still 0.
--    Rows touched by this trigger's own UPDATE evaluate their WHEN clause
--    at depth 1 and are therefore skipped. The single UPDATE below already
--    re-paths the whole subtree via subpath(), so recursion would be both
--    redundant and quadratic.
create or replace function keel.asset_repath_descendants()
returns trigger
language plpgsql
as $$
begin
    update keel.asset
       set path = new.path || subpath(path, nlevel(old.path))
     where tenant_id = new.tenant_id
       and path <@ old.path
       and id <> new.id;
    return null;
end
$$;

create trigger asset_repath_descendants
    after update on keel.asset
    for each row
    when (new.path is distinct from old.path and pg_trigger_depth() = 0)
    execute function keel.asset_repath_descendants();

-- Timezone resolution: nearest ancestor (inclusive) that declares one,
-- falling back to the tenant default. Shift materialisation depends on
-- this being correct, and a wrong zone produces false missed-round reports
-- twice a year.
create or replace function keel.asset_tz(p_asset_id uuid)
returns text
language sql
stable
as $$
    select coalesce(
        (select a2.tz_id
           from keel.asset a1
           join keel.asset a2 on a1.path <@ a2.path
          where a1.id = p_asset_id
            and a2.tz_id is not null
          order by nlevel(a2.path) desc
          limit 1),
        (select t.default_tz_id from keel.tenant t where t.id = keel.current_tenant_id_or_null()),
        'UTC'
    )
$$;

-- ---------------------------------------------------------------------
-- Location: the parallel geographic dimension.
-- ---------------------------------------------------------------------
create table keel.location (
    id               uuid        primary key default uuidv7(),
    tenant_id        uuid        not null references keel.tenant(id),
    parent_id        uuid        references keel.location(id),
    path             ltree       not null,
    loc_type         text        not null
                     check (loc_type in ('SITE','BUILDING','FLOOR','ROOM','ZONE','OUTDOOR_AREA')),
    code             text        not null,
    name             text        not null,
    latitude         numeric(9,6) check (latitude  between -90  and 90),
    longitude        numeric(9,6) check (longitude between -180 and 180),
    geofence_radius_m integer     check (geofence_radius_m > 0),
    status           text        not null default 'ACTIVE',
    created_at       timestamptz not null default now(),
    created_by       uuid        not null,
    constraint location_code_per_tenant unique (tenant_id, code),
    constraint location_not_own_parent  check (parent_id is null or parent_id <> id),
    constraint location_geofence_needs_point
        check (geofence_radius_m is null or (latitude is not null and longitude is not null))
);

select keel.apply_tenant_rls('location');
create index on keel.location using gist (path);
create index on keel.location (tenant_id, parent_id);

create or replace function keel.location_sync_path()
returns trigger
language plpgsql
as $$
declare parent_path ltree;
begin
    if new.parent_id is null then
        new.path := keel.ltree_label(new.code)::ltree;
    else
        select l.path into parent_path from keel.location l where l.id = new.parent_id;
        if parent_path is null then
            raise exception 'Parent location % not found', new.parent_id;
        end if;
        new.path := parent_path || keel.ltree_label(new.code)::ltree;
    end if;
    return new;
end
$$;

create trigger location_sync_path
    before insert or update of code, parent_id on keel.location
    for each row execute function keel.location_sync_path();

-- Assets relocate. Temporal PK prevents two overlapping placements.
create table keel.asset_location (
    tenant_id    uuid       not null references keel.tenant(id),
    asset_id     uuid       not null references keel.asset(id),
    location_id  uuid       not null references keel.location(id),
    valid_period tstzrange  not null,
    recorded_by  uuid       not null,
    recorded_at  timestamptz not null default now(),
    primary key (asset_id, valid_period without overlaps)
);

select keel.apply_tenant_rls('asset_location');
create index on keel.asset_location (tenant_id, location_id);

comment on constraint asset_location_pkey on keel.asset_location is
  'PG18 temporal primary key. The database, not the application, guarantees '
  'an asset is never in two places at the same instant.';

-- ---------------------------------------------------------------------
-- External identity. Small, boring, and the single table that decides
-- whether this product is integrable. Built in week one deliberately.
-- ---------------------------------------------------------------------
create table keel.external_id (
    id           uuid        primary key default uuidv7(),
    tenant_id    uuid        not null references keel.tenant(id),
    entity_type  text        not null
                 check (entity_type in ('ASSET','LOCATION','USER','TEMPLATE','PARAMETER')),
    entity_id    uuid        not null,
    system       text        not null,   -- SAP_PM | MAXIMO | OPCUA | SPARKPLUG | PI | IP21 | ISA95 | CUSTOM
    external_key text        not null,
    attrs        jsonb       not null default '{}'::jsonb,
    created_at   timestamptz not null default now(),
    created_by   uuid        not null,
    constraint external_id_unique_per_system unique (tenant_id, system, external_key)
);

select keel.apply_tenant_rls('external_id');
create index on keel.external_id (tenant_id, entity_type, entity_id);

comment on table keel.external_id is
  'Maps Keel entities to SAP functional locations, Maximo IDs, OPC UA NodeIds, '
  'Sparkplug device paths, PI tags. Integration surface for the Edge Collector.';
