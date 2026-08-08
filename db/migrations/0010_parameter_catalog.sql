-- =====================================================================
-- 0010  Parameter catalog
-- =====================================================================
-- The global catalog of what can be measured, independent of any template.
-- Keeping it separate from templates is what makes cross-template trending
-- possible: "show me steam pressure on BLR-01 for the last quarter" spans
-- every template that ever captured it, including superseded ones.
--
-- THREE LIMIT TIERS, not one range. Alert / action / spec have three
-- different consequences: trend it, document a response, raise a deviation
-- and block shift close. EU GMP Annex 1 requires alert and action limits as
-- distinct concepts, and a single min/max cannot express that.
-- =====================================================================

\set ON_ERROR_STOP on

create type keel.param_data_type as enum (
    'NUMERIC', 'TEXT', 'LONGTEXT', 'BOOLEAN',
    'SINGLE_SELECT', 'MULTI_SELECT',
    'DATE', 'TIME', 'DATETIME', 'DURATION',
    'SIGNATURE', 'ATTACHMENT', 'GPS', 'SCAN',
    'COMPUTED', 'TAG_LINKED', 'COUNTER', 'REFERENCE'
);

comment on type keel.param_data_type is
  'MATRIX/repeating groups are NOT a data type -- they are a section repeat '
  'mode (see 0011). A repeating group is a structural property of the form, '
  'not of a value.';

create table keel.parameter_def (
    id                 uuid        primary key default uuidv7(),
    tenant_id          uuid        not null references keel.tenant(id),
    code               text        not null,
    name               text        not null,
    data_type          keel.param_data_type not null,

    uom_id             uuid        references keel.uom(id),
    precision          smallint    check (precision between 0 and 12),
    multiplying_factor numeric     check (multiplying_factor <> 0),

    -- SPEC limits: out of these is out of specification.
    lsl                numeric,
    usl                numeric,
    -- ALERT limits: trend and watch.
    alert_lo           numeric,
    alert_hi           numeric,
    -- ACTION limits: a documented response is required.
    action_lo          numeric,
    action_hi          numeric,

    dictionary_id      uuid        references keel.dictionary(id),
    max_length         integer     check (max_length > 0),

    is_critical        boolean     not null default false,
    is_regulatory      boolean     not null default false,
    -- Feeds the AI vocabulary index: the hard problem is that the operator
    -- says "MS pressure" and the code is steam_pressure.
    synonyms           text[]      not null default '{}',

    status             text        not null default 'ACTIVE'
                       check (status in ('ACTIVE','DEPRECATED')),
    created_at         timestamptz not null default now(),
    created_by         uuid        not null,
    deprecated_at      timestamptz,
    deprecated_reason  text,

    constraint parameter_def_code_per_tenant unique (tenant_id, code),

    -- A code is an identifier, not prose: config-as-code and KeelExpr both
    -- reference it, so it must be stable and unambiguous.
    constraint parameter_def_code_shape
        check (code ~ '^[a-z][a-z0-9_]{0,62}$'),

    -- Limits only mean something for numbers.
    constraint parameter_def_limits_need_numeric check (
        data_type = 'NUMERIC' or
        (lsl is null and usl is null and alert_lo is null and alert_hi is null
         and action_lo is null and action_hi is null
         and uom_id is null and multiplying_factor is null)
    ),
    -- Limits must nest: spec outside action outside alert. A configuration
    -- where the action limit sits outside the spec limit is meaningless and
    -- would silently never fire.
    constraint parameter_def_limits_ordered check (
        (lsl is null or usl is null or lsl < usl) and
        (alert_lo is null or alert_hi is null or alert_lo < alert_hi) and
        (action_lo is null or action_hi is null or action_lo < action_hi) and
        (lsl is null or action_lo is null or lsl <= action_lo) and
        (action_lo is null or alert_lo is null or action_lo <= alert_lo) and
        (alert_hi is null or action_hi is null or alert_hi <= action_hi) and
        (action_hi is null or usl is null or action_hi <= usl)
    ),
    constraint parameter_def_select_needs_dictionary check (
        (data_type in ('SINGLE_SELECT','MULTI_SELECT')) = (dictionary_id is not null)
    ),
    constraint parameter_def_deprecation_needs_reason
        check ((deprecated_at is null) = (deprecated_reason is null))
);

select keel.apply_tenant_rls('parameter_def');
create index on keel.parameter_def (tenant_id, status);
create index on keel.parameter_def (tenant_id, data_type);
create index on keel.parameter_def using gin (name gin_trgm_ops);
create index on keel.parameter_def using gin (synonyms);

create trigger parameter_def_no_delete before delete on keel.parameter_def
    for each row execute function keel.forbid_delete();
select keel.attach_audit('parameter_def');

comment on table keel.parameter_def is
  'Never deleted, only deprecated: captured values reference it forever, and a '
  'record from 2027 must still render its parameter name in 2044.';

-- ---------------------------------------------------------------------
-- Breach classification. Evaluated at write time and stored on the value,
-- not computed at read time -- the limits in force when the reading was
-- taken are what matter, and they may since have changed.
-- ---------------------------------------------------------------------
create or replace function keel.classify_breach(
    p_value    numeric,
    p_lsl numeric, p_usl numeric,
    p_action_lo numeric, p_action_hi numeric,
    p_alert_lo  numeric, p_alert_hi  numeric
) returns text
language sql
immutable
as $$
    select case
        when p_value is null then 'NONE'
        when (p_lsl      is not null and p_value < p_lsl)
          or (p_usl      is not null and p_value > p_usl)      then 'SPEC'
        when (p_action_lo is not null and p_value < p_action_lo)
          or (p_action_hi is not null and p_value > p_action_hi) then 'ACTION'
        when (p_alert_lo  is not null and p_value < p_alert_lo)
          or (p_alert_hi  is not null and p_value > p_alert_hi)  then 'ALERT'
        else 'NONE'
    end
$$;

comment on function keel.classify_breach is
  'Most severe tier wins. Order matters: a value outside spec is reported as '
  'SPEC even though it is also outside the alert and action limits.';
