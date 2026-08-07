-- =====================================================================
-- 0005  Units of measure and dictionaries
-- =====================================================================
-- si_factor / si_offset turn a unit NAME into a unit you can compute with.
-- Payoff: bar<->psi and degC<->degF conversion for reporting, cross-site
-- comparison, and — most valuably — dimension-mismatch detection at
-- config-validation time, so `keel validate` can reject a template that
-- puts a pressure limit on a temperature parameter.
--
-- Dictionary options are NEVER deleted, only deactivated, and every
-- captured value denormalises label_at_capture. That gives correct
-- historical rendering without needing to version dictionaries.
-- =====================================================================

\set ON_ERROR_STOP on

create table keel.uom (
    id         uuid        primary key default uuidv7(),
    tenant_id  uuid        not null references keel.tenant(id),
    code       text        not null,
    name       text        not null,
    dimension  text        not null,   -- PRESSURE|TEMPERATURE|FLOW|LEVEL|MASS|VOLUME|
                                       -- TIME|SPEED|POWER|ENERGY|RATIO|COUNT|OTHER
    -- value_in_SI = value * si_factor + si_offset
    si_factor  numeric     not null default 1 check (si_factor <> 0),
    si_offset  numeric     not null default 0,
    status     text        not null default 'ACTIVE',
    created_at timestamptz not null default now(),
    constraint uom_code_per_tenant unique (tenant_id, code)
);

select keel.apply_tenant_rls('uom');
create index on keel.uom (tenant_id, dimension);

create or replace function keel.uom_convert(
    p_value numeric, p_from uuid, p_to uuid
) returns numeric
language plpgsql
stable
as $$
declare
    f_dim text; f_fac numeric; f_off numeric;
    t_dim text; t_fac numeric; t_off numeric;
begin
    if p_value is null then return null; end if;

    select dimension, si_factor, si_offset into f_dim, f_fac, f_off
      from keel.uom where id = p_from;
    select dimension, si_factor, si_offset into t_dim, t_fac, t_off
      from keel.uom where id = p_to;

    if f_dim is null or t_dim is null then
        raise exception 'Unknown unit in conversion (% -> %)', p_from, p_to;
    end if;
    if f_dim <> t_dim then
        raise exception 'Cannot convert between dimensions % and %', f_dim, t_dim
            using errcode = 'data_exception';
    end if;

    return ((p_value * f_fac + f_off) - t_off) / t_fac;
end
$$;

comment on function keel.uom_convert(numeric, uuid, uuid) is
  'Dimension-safe unit conversion. Raises on dimension mismatch rather than '
  'returning a plausible wrong number.';

-- ---------------------------------------------------------------------
-- Dictionaries (the old "dictionary / dropdown" master)
-- ---------------------------------------------------------------------
create table keel.dictionary (
    id         uuid        primary key default uuidv7(),
    tenant_id  uuid        not null references keel.tenant(id),
    code       text        not null,
    name       text        not null,
    created_at timestamptz not null default now(),
    created_by uuid        not null,
    constraint dictionary_code_per_tenant unique (tenant_id, code)
);
select keel.apply_tenant_rls('dictionary');

create table keel.dictionary_option (
    id             uuid        primary key default uuidv7(),
    tenant_id      uuid        not null references keel.tenant(id),
    dictionary_id  uuid        not null references keel.dictionary(id),
    ordinal        integer     not null,
    key            text        not null,
    label          text        not null,
    color          text,
    -- Selecting this option automatically raises a deviation, e.g. 'FAIL'.
    is_deviation   boolean     not null default false,
    active         boolean     not null default true,
    created_at     timestamptz not null default now(),
    deactivated_at timestamptz,
    deactivated_by uuid,
    constraint dictionary_option_key_unique unique (dictionary_id, key),
    constraint dictionary_option_active_agrees
        check (active = (deactivated_at is null))
);

select keel.apply_tenant_rls('dictionary_option');
create index on keel.dictionary_option (dictionary_id, ordinal) where active;

create trigger dictionary_option_no_delete before delete on keel.dictionary_option
    for each row execute function keel.forbid_delete();

comment on table keel.dictionary_option is
  'Never deleted, only deactivated. Captured values denormalise label_at_capture, '
  'so a 2027 record still renders its 2027 label after the option is retired.';

-- ---------------------------------------------------------------------
-- Seed a minimal, dimension-correct SI unit set per tenant.
-- Called by tenant provisioning; safe to re-run.
-- ---------------------------------------------------------------------
create or replace function keel.seed_default_uoms(p_tenant_id uuid)
returns integer
language sql
as $$
    insert into keel.uom (tenant_id, code, name, dimension, si_factor, si_offset)
    values
        (p_tenant_id, 'Pa',     'pascal',            'PRESSURE',    1,        0),
        (p_tenant_id, 'kPa',    'kilopascal',        'PRESSURE',    1000,     0),
        (p_tenant_id, 'bar',    'bar',               'PRESSURE',    100000,   0),
        (p_tenant_id, 'psi',    'pound per sq inch', 'PRESSURE',    6894.757, 0),
        (p_tenant_id, 'kg/cm2', 'kg per sq cm',      'PRESSURE',    98066.5,  0),
        (p_tenant_id, 'degC',   'degree Celsius',    'TEMPERATURE', 1,        273.15),
        (p_tenant_id, 'K',      'kelvin',            'TEMPERATURE', 1,        0),
        (p_tenant_id, 'degF',   'degree Fahrenheit', 'TEMPERATURE', 0.5555555555555556, 255.3722222222222),
        (p_tenant_id, 'm3/h',   'cubic metre/hour',  'FLOW',        1,        0),
        (p_tenant_id, 'L/min',  'litre per minute',  'FLOW',        0.06,     0),
        (p_tenant_id, 't/h',    'tonne per hour',    'FLOW',        1,        0),
        (p_tenant_id, 'm',      'metre',             'LEVEL',       1,        0),
        (p_tenant_id, 'mm',     'millimetre',        'LEVEL',       0.001,    0),
        (p_tenant_id, 'pct',    'percent',           'RATIO',       0.01,     0),
        (p_tenant_id, 'ppm',    'parts per million', 'RATIO',       0.000001, 0),
        (p_tenant_id, 'kg',     'kilogram',          'MASS',        1,        0),
        (p_tenant_id, 't',      'tonne',             'MASS',        1000,     0),
        (p_tenant_id, 'kW',     'kilowatt',          'POWER',       1000,     0),
        (p_tenant_id, 'h',      'hour',              'TIME',        3600,     0),
        (p_tenant_id, 'min',    'minute',            'TIME',        60,       0),
        (p_tenant_id, 'ea',     'each',              'COUNT',       1,        0)
    on conflict (tenant_id, code) do nothing
    returning 1;
$$;
