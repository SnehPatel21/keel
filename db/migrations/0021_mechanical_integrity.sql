-- =====================================================================
-- 0021  Mechanical integrity inspections and deficiencies (OSHA PSM)
-- =====================================================================
-- 29 CFR 1910.119(j)(4)(iv) is unusually specific for a regulation: it
-- states exactly what an inspection record must contain.
--
--   "The employer shall document each inspection and test that has been
--    performed on process equipment. The documentation shall identify the
--    date of the inspection or test, the name of the person who performed
--    the inspection or test, the serial number or other identifier of the
--    equipment on which the inspection or test was performed, a description
--    of the inspection or test performed, and the results of the inspection
--    or test."
--
-- Five fields. They are implemented verbatim and every one of them is NOT
-- NULL, because a record missing any of them is not the record the rule
-- asks for. https://www.osha.gov/laws-regs/regulations/standardnumber/1910/1910.119
--
-- 1910.119(j)(5) governs what happens when something is wrong:
--
--   "The employer shall correct deficiencies in equipment that are outside
--    acceptable limits ... before further use or in a safe and timely manner
--    when necessary means are taken to assure safe operation."
--
-- That is a genuine either/or, and the state machine implements it as one:
-- an open deficiency either blocks further use, or it is covered by a
-- documented temporary authorisation with compensating measures and an
-- expiry. There is no third state where equipment quietly keeps running
-- with an open deficiency and nobody has decided anything.
-- =====================================================================

\set ON_ERROR_STOP on

insert into keel.permission (code, category, description) values
    ('mi.inspect',        'Mechanical integrity', 'Record a mechanical integrity inspection or test'),
    ('mi.deficiency',     'Mechanical integrity', 'Raise and manage equipment deficiencies'),
    ('mi.authorise_temp', 'Mechanical integrity', 'Authorise continued operation with an open deficiency')
on conflict (code) do nothing;

insert into keel.signature_meaning (code, text, permission_code) values
    ('MI_INSPECT',        'Inspection Performed By',        'mi.inspect'),
    ('MI_TEMP_AUTHORISE', 'Continued Operation Authorised', 'mi.authorise_temp')
on conflict (code) do nothing;

-- ---------------------------------------------------------------------
create table keel.mi_inspection (
    id              uuid        primary key default uuidv7(),
    tenant_id       uuid        not null references keel.tenant(id),
    asset_id        uuid        not null references keel.asset(id),

    -- ---- 1910.119(j)(4)(iv), verbatim, all five ----------------------
    -- (a) the date of the inspection or test
    inspected_at    timestamptz not null,
    -- (b) the name of the person who performed it. Denormalised at write
    --     time: a record from 2027 must still print 2027's name.
    performed_by    uuid        not null,
    performed_by_printed_name text not null,
    -- (c) the serial number or other identifier of the equipment
    equipment_identifier text   not null,
    -- (d) a description of the inspection or test performed
    test_description text       not null,
    -- (e) the results of the inspection or test
    results         text        not null,
    -- ------------------------------------------------------------------

    -- Everything below is ours, not the regulation's.
    inspection_type text        not null check (inspection_type in (
                      'VISUAL','THICKNESS','NDT_UT','NDT_RT','NDT_MT','NDT_PT',
                      'PRESSURE_TEST','FUNCTIONAL','CALIBRATION','LUBRICATION',
                      'VIBRATION','THERMOGRAPHY','OTHER')),
    -- 1910.119(j)(4)(ii): inspections follow recognised and generally
    -- accepted good engineering practices.
    rages_ref       text,      -- e.g. API 510 / API 570 / API 653 / ASME
    procedure_ref   text,

    outcome         text        not null check (outcome in
                      ('SATISFACTORY','DEFICIENT','INCONCLUSIVE')),

    measured_value  numeric,
    measured_uom    text,
    acceptable_min  numeric,
    acceptable_max  numeric,

    next_due_at     timestamptz,
    signature_id    uuid references keel.signature(id),

    created_at      timestamptz not null default now(),

    constraint mi_inspection_identifier_not_blank
        check (length(btrim(equipment_identifier)) > 0),
    constraint mi_inspection_description_not_blank
        check (length(btrim(test_description)) > 0),
    constraint mi_inspection_results_not_blank
        check (length(btrim(results)) > 0),
    constraint mi_inspection_not_in_future
        check (inspected_at <= now() + interval '1 day')
);

select keel.apply_tenant_rls('mi_inspection');
create index on keel.mi_inspection (tenant_id, asset_id, inspected_at desc);
create index on keel.mi_inspection (tenant_id, next_due_at) where next_due_at is not null;

comment on table keel.mi_inspection is
  'OSHA PSM 1910.119(j)(4)(iv) inspection record. The five fields the rule '
  'enumerates are NOT NULL because a record missing any of them is not the '
  'record the rule asks for.';

create trigger mi_inspection_audit
    after insert or update on keel.mi_inspection
    for each row execute function keel.audit_capture();

-- ---------------------------------------------------------------------
-- Deficiencies. 1910.119(j)(5).
-- ---------------------------------------------------------------------
create table keel.mi_deficiency (
    id              uuid        primary key default uuidv7(),
    tenant_id       uuid        not null references keel.tenant(id),
    asset_id        uuid        not null references keel.asset(id),
    mi_inspection_id uuid       references keel.mi_inspection(id),

    equipment_identifier text   not null,
    description     text        not null,
    -- What acceptable limit was exceeded, and by how much. 1910.119(j)(5)
    -- defines "outside acceptable limits" by reference to the process safety
    -- information in (d), so the limit is recorded with the finding.
    acceptable_limit text,
    measured        text,

    severity        text        not null check (severity in ('LOW','MEDIUM','HIGH','CRITICAL')),

    -- The either/or from (j)(5), as a state machine.
    --   OPEN                 -> equipment must not be used
    --   TEMP_AUTHORISED      -> compensating measures documented, expiry set
    --   CORRECTED            -> fixed, pending verification
    --   CLOSED               -> fixed and independently verified
    status          text        not null default 'OPEN' check (status in (
                      'OPEN','TEMP_AUTHORISED','CORRECTED','CLOSED','VOID')),

    blocks_further_use boolean  not null default true,

    -- Temporary authorisation to keep operating.
    temp_authorised_by uuid,
    temp_authorised_at timestamptz,
    temp_authorisation_signature_id uuid references keel.signature(id),
    temp_compensating_measures text,
    temp_expires_at timestamptz,
    override_id     uuid references keel.override_register(id),

    corrected_at    timestamptz,
    corrected_by    uuid,
    correction_description text,
    correction_work_order  text,

    verified_by     uuid,
    verified_at     timestamptz,

    void_reason     text,

    raised_at       timestamptz not null default now(),
    raised_by       uuid        not null,

    -- A temporary authorisation is only a decision if it says what covers
    -- the risk and when it runs out. Both, or neither.
    constraint mi_deficiency_temp_complete check (
        status <> 'TEMP_AUTHORISED'
        or (temp_authorised_by is not null
            and temp_compensating_measures is not null
            and length(btrim(temp_compensating_measures)) > 0
            and temp_expires_at is not null)),
    constraint mi_deficiency_corrected_needs_description check (
        status not in ('CORRECTED','CLOSED')
        or (corrected_at is not null and correction_description is not null)),
    -- 1910.119(j)(5): closing means it was actually fixed AND somebody other
    -- than the fixer confirmed it.
    constraint mi_deficiency_closed_needs_verification check (
        status <> 'CLOSED' or (verified_by is not null and verified_at is not null)),
    constraint mi_deficiency_void_needs_reason check (
        status <> 'VOID' or void_reason is not null)
);

select keel.apply_tenant_rls('mi_deficiency');
create index on keel.mi_deficiency (tenant_id, status, severity);
create index on keel.mi_deficiency (tenant_id, asset_id) where status in ('OPEN','TEMP_AUTHORISED');

create trigger mi_deficiency_audit
    after insert or update on keel.mi_deficiency
    for each row execute function keel.audit_capture();

-- ---------------------------------------------------------------------
-- "before further use", enforced rather than described.
-- ---------------------------------------------------------------------
create or replace function keel.asset_use_blocked(p_asset_id uuid)
returns table (deficiency_id uuid, severity text, description text, reason text)
language sql
stable
as $$
    select d.id, d.severity, d.description,
           case
             when d.status = 'OPEN'
               then 'open deficiency: equipment must be corrected before further use '
                    '(29 CFR 1910.119(j)(5))'
             else format('temporary authorisation expired %s; the compensating measures '
                         'are no longer authorised', d.temp_expires_at)
           end
      from keel.mi_deficiency d
     where d.asset_id = p_asset_id
       and d.blocks_further_use
       and (d.status = 'OPEN'
            or (d.status = 'TEMP_AUTHORISED' and d.temp_expires_at < now()))
$$;

comment on function keel.asset_use_blocked(uuid) is
  'Deficiencies that bar this asset from further use under 1910.119(j)(5): '
  'either uncorrected, or running past an expired temporary authorisation.';

-- ---------------------------------------------------------------------
-- Authorise continued operation. This is the (j)(5) escape hatch, and it is
-- deliberately the most demanding call in the module.
-- ---------------------------------------------------------------------
create or replace function keel.authorise_continued_operation(
    p_deficiency_id uuid,
    p_signer        uuid,
    p_compensating_measures text,
    p_expires_at    timestamptz,
    p_auth_method   text,
    p_components    text[]
) returns keel.sign_result
language plpgsql
as $$
declare
    d keel.mi_deficiency%rowtype;
    r keel.sign_result;
begin
    select * into d from keel.mi_deficiency where id = p_deficiency_id for update;
    if d.id is null then raise exception 'Deficiency % not found', p_deficiency_id; end if;
    if d.status <> 'OPEN' then
        return row(null::uuid, 'DENIED', 'WRONG_STATE',
                   format('Deficiency is %s', d.status))::keel.sign_result;
    end if;
    if p_compensating_measures is null or length(btrim(p_compensating_measures)) = 0 then
        return row(null::uuid, 'DENIED', 'COMPENSATING_MEASURES_REQUIRED',
                   'Continued operation requires the necessary means taken to assure safe '
                   'operation to be documented (29 CFR 1910.119(j)(5))')::keel.sign_result;
    end if;
    if p_expires_at is null or p_expires_at <= now() then
        return row(null::uuid, 'DENIED', 'EXPIRY_REQUIRED',
                   'A temporary authorisation must have a future expiry; "safe and timely" '
                   'is not a state you can be in indefinitely')::keel.sign_result;
    end if;
    -- The person who found it is not the person who authorises operating
    -- around it.
    if d.raised_by = p_signer then
        return keel.deny_signature('mi_deficiency', p_deficiency_id, p_signer,
            'MI_TEMP_AUTHORISE', 'SELF_AUTHORISATION',
            'The person who raised a deficiency cannot authorise continued operation '
            'with it open');
    end if;

    update keel.mi_deficiency
       set temp_compensating_measures = p_compensating_measures,
           temp_expires_at = p_expires_at
     where id = p_deficiency_id;

    r := keel.sign_record('mi_deficiency', p_deficiency_id,
                          keel.mi_deficiency_content_hash(p_deficiency_id),
                          p_signer, 'MI_TEMP_AUTHORISE', p_auth_method, p_components);
    if r.status <> 'SIGNED' then
        update keel.mi_deficiency
           set temp_compensating_measures = d.temp_compensating_measures,
               temp_expires_at = d.temp_expires_at
         where id = p_deficiency_id;
        return r;
    end if;

    update keel.mi_deficiency
       set status = 'TEMP_AUTHORISED',
           temp_authorised_by = p_signer,
           temp_authorised_at = now(),
           temp_authorisation_signature_id = r.signature_id
     where id = p_deficiency_id;

    return r;
end
$$;

create or replace function keel.mi_deficiency_canonical(p_id uuid)
returns jsonb
language sql
stable
as $$
    select jsonb_build_object(
        'deficiencyId',        d.id,
        'assetId',             d.asset_id,
        'equipmentIdentifier', d.equipment_identifier,
        'description',         d.description,
        'acceptableLimit',     d.acceptable_limit,
        'measured',            d.measured,
        'severity',            d.severity,
        'compensatingMeasures', d.temp_compensating_measures,
        'expiresAt',           case when d.temp_expires_at is null then null
                                    else to_char(d.temp_expires_at at time zone 'UTC',
                                                 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') end)
      from keel.mi_deficiency d where d.id = p_id
$$;

create or replace function keel.mi_deficiency_content_hash(p_id uuid)
returns bytea
language sql
stable
as $$
    select sha256(convert_to(keel.kcf(keel.mi_deficiency_canonical(p_id)), 'UTF8'))
$$;

-- ---------------------------------------------------------------------
create or replace view keel.mi_open_deficiency as
select d.*,
       a.code as asset_code,
       a.name as asset_name,
       (d.status = 'TEMP_AUTHORISED' and d.temp_expires_at < now()) as authorisation_expired,
       (d.status = 'OPEN' and d.blocks_further_use)                 as blocks_use_now
  from keel.mi_deficiency d
  join keel.asset a on a.id = d.asset_id
 where d.status in ('OPEN','TEMP_AUTHORISED','CORRECTED');

alter view keel.mi_open_deficiency set (security_invoker = true);
grant select on keel.mi_open_deficiency to keel_app, keel_ai_readonly;

grant select, insert, update on keel.mi_inspection, keel.mi_deficiency to keel_app;
grant select on keel.mi_inspection, keel.mi_deficiency to keel_ai_readonly;
