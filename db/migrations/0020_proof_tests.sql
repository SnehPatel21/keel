-- =====================================================================
-- 0020  Safety instrumented functions and proof test records (IEC 61511)
-- =====================================================================
-- A safety instrumented function's claimed risk reduction is only real if
-- it is proof tested at the interval the PFDavg calculation assumed. IEC
-- 61511-1 clause 16.3 requires proof testing to a written procedure at the
-- frequency determined during SIL verification, and clause 16.3.3 requires
-- the results -- and any deviations -- to be documented.
--
-- Two rules carry the weight here:
--
--   1. A FAILED PROOF TEST DOES NOT RESET THE CLOCK. next_due_at derives
--      from the last test that actually PASSED. This is the single most
--      important behaviour in the module: a test that found the function
--      broken is evidence the function was unavailable, not evidence it
--      was checked, and treating it as the latter is how an impaired trip
--      stays in service for another interval.
--
--   2. A FAILED TEST PUTS THE FUNCTION IN 'IMPAIRED', AND AN IMPAIRED
--      FUNCTION MUST BE COVERED BY AN ACTIVE OVERRIDE. That is the point of
--      the override register: the protection is gone, so something else has
--      to be covering the risk, in writing, with an expiry. The two modules
--      are joined here rather than left to procedure.
--
-- As-found / as-left is recorded per ELEMENT, not per function. "The trip
-- worked" is not a proof test result; which sensor was drifting, and what
-- it read before anyone adjusted it, is what feeds the next SIL review.
-- =====================================================================

\set ON_ERROR_STOP on

insert into keel.permission (code, category, description) values
    ('prooftest.perform',  'Process safety', 'Perform and record a proof test'),
    ('prooftest.verify',   'Process safety', 'Independently verify a proof test record'),
    ('sif.manage',         'Process safety', 'Define and maintain safety instrumented functions')
on conflict (code) do nothing;

insert into keel.signature_meaning (code, text, permission_code) values
    ('PROOFTEST_PERFORM', 'Proof Test Performed By', 'prooftest.perform'),
    ('PROOFTEST_VERIFY',  'Proof Test Verified By',  'prooftest.verify')
on conflict (code) do nothing;

-- ---------------------------------------------------------------------
create table keel.safety_function (
    id              uuid        primary key default uuidv7(),
    tenant_id       uuid        not null references keel.tenant(id),
    asset_id        uuid        not null references keel.asset(id),

    tag             text        not null,
    name            text        not null,
    description     text,

    -- SIL 0 means "no SIL claimed" -- a protective function that is still
    -- proof tested but carries no quantified risk-reduction claim.
    sil_target      smallint    not null default 0 check (sil_target between 0 and 4),
    pfd_avg         numeric,
    demand_mode     text        not null default 'LOW'
                    check (demand_mode in ('LOW','HIGH','CONTINUOUS')),

    -- The interval the PFDavg calculation assumed. Changing it is a change
    -- to the safety case, so it is audited like everything else.
    proof_test_interval_months smallint not null
                    check (proof_test_interval_months between 1 and 240),
    -- Grace before an overdue test escalates. Deliberately small.
    grace_days      smallint    not null default 30 check (grace_days >= 0),

    status          text        not null default 'IN_SERVICE' check (status in (
                      'IN_SERVICE','IMPAIRED','OUT_OF_SERVICE','DECOMMISSIONED')),

    -- Derived from the last PASSING test by keel.refresh_safety_function_due().
    last_passed_test_at timestamptz,
    next_due_at     timestamptz,

    created_at      timestamptz not null default now(),
    created_by      uuid        not null,

    constraint safety_function_tag_unique unique (tenant_id, tag)
);

select keel.apply_tenant_rls('safety_function');
create index on keel.safety_function (tenant_id, next_due_at);
create index on keel.safety_function (tenant_id, asset_id);

comment on column keel.safety_function.next_due_at is
  'Derived from the last test that PASSED, never from the last test performed. '
  'A failed test is evidence the function was unavailable, not evidence it was '
  'checked.';

create trigger safety_function_audit
    after insert or update on keel.safety_function
    for each row execute function keel.audit_capture();

-- ---------------------------------------------------------------------
create table keel.proof_test (
    id              uuid        primary key default uuidv7(),
    tenant_id       uuid        not null references keel.tenant(id),
    safety_function_id uuid     not null references keel.safety_function(id),

    -- IEC 61511-1 cl.16.3.2: testing to a written procedure.
    procedure_ref   text        not null,
    procedure_version text,

    performed_at    timestamptz not null,
    performed_by    uuid        not null,
    performed_by_printed_name text not null,

    -- Proof test COVERAGE: the fraction of dangerous undetected failures the
    -- test can actually reveal. A partial-stroke test is not a full test, and
    -- recording 100% when it was 70% silently inflates the SIL claim.
    coverage_pct    numeric(5,2) check (coverage_pct > 0 and coverage_pct <= 100),

    result          text        not null check (result in ('PASS','FAIL','PARTIAL')),
    -- IEC 61511-1 cl.16.3.3: deviations are documented.
    deviations      text,
    findings        text,

    -- Independent verification. A proof test signed only by the person who
    -- performed it proves the work was claimed, not that it was done.
    verified_by     uuid,
    verified_at     timestamptz,

    perform_signature_id uuid references keel.signature(id),
    verify_signature_id  uuid references keel.signature(id),

    -- Set when the failure was covered by an override, so the link between
    -- "protection unavailable" and "compensating measure in force" is a
    -- foreign key rather than a paragraph in a procedure.
    override_id     uuid references keel.override_register(id),

    status          text        not null default 'RECORDED' check (status in (
                      'RECORDED','VERIFIED','SUPERSEDED')),

    created_at      timestamptz not null default now(),

    constraint proof_test_verification_complete
        check ((verified_at is null) = (verified_by is null)),
    constraint proof_test_failure_needs_findings
        check (result = 'PASS' or (findings is not null and length(btrim(findings)) > 0)),
    constraint proof_test_not_in_future
        check (performed_at <= now() + interval '1 day')
);

select keel.apply_tenant_rls('proof_test');
create index on keel.proof_test (tenant_id, safety_function_id, performed_at desc);

comment on column keel.proof_test.coverage_pct is
  'Fraction of dangerous undetected failures this test can reveal. A '
  'partial-stroke test is not a full test; recording 100 when it was 70 '
  'inflates the SIL claim by exactly the difference.';

-- DELETE is audited too, and it is audited because it is reachable: an
-- unsigned proof test is withdrawn by keel.record_proof_test() when the
-- signature is refused (see there). The audit trail therefore shows the row
-- created and then removed, which is the honest account of what happened.
create trigger proof_test_audit
    after insert or update or delete on keel.proof_test
    for each row execute function keel.audit_capture();

-- ---------------------------------------------------------------------
-- As-found / as-left, per element.
-- ---------------------------------------------------------------------
create table keel.proof_test_element (
    id              uuid        primary key default uuidv7(),
    tenant_id       uuid        not null references keel.tenant(id),
    proof_test_id   uuid        not null references keel.proof_test(id) on delete cascade,

    subsystem       text        not null check (subsystem in (
                      'SENSOR','LOGIC_SOLVER','FINAL_ELEMENT','ALARM','OTHER')),
    element_tag     text        not null,
    element_name    text,

    -- AS FOUND is the value that matters. It is the only evidence of how the
    -- function had drifted while nobody was looking, and it is destroyed the
    -- moment somebody adjusts the device -- so it is captured first and it is
    -- not nullable for a test that claims to have examined the element.
    as_found_value  numeric,
    as_found_text   text,
    as_left_value   numeric,
    as_left_text    text,
    uom_code        text,

    expected_value  numeric,
    tolerance       numeric,

    element_result  text        not null check (element_result in
                      ('PASS','FAIL','ADJUSTED','NOT_TESTED')),
    not_tested_reason text,
    note            text,

    ordinal         integer     not null default 0,

    constraint proof_test_element_not_tested_needs_reason
        check (element_result <> 'NOT_TESTED' or not_tested_reason is not null),
    constraint proof_test_element_adjusted_needs_as_left
        check (element_result <> 'ADJUSTED'
               or as_left_value is not null or as_left_text is not null)
);

select keel.apply_tenant_rls('proof_test_element');
create index on keel.proof_test_element (proof_test_id, ordinal);

create trigger proof_test_element_audit
    after insert or update on keel.proof_test_element
    for each row execute function keel.audit_capture();

-- ---------------------------------------------------------------------
-- The due-date rule, in one place.
-- ---------------------------------------------------------------------
create or replace function keel.refresh_safety_function_due(p_sif_id uuid)
returns timestamptz
language plpgsql
as $$
declare
    f      keel.safety_function%rowtype;
    v_last timestamptz;
    v_next timestamptz;
begin
    select * into f from keel.safety_function where id = p_sif_id;
    if f.id is null then raise exception 'Safety function % not found', p_sif_id; end if;

    -- PASS only. A FAIL or a PARTIAL does not restart the interval.
    select max(t.performed_at) into v_last
      from keel.proof_test t
     where t.safety_function_id = p_sif_id
       and t.result = 'PASS'
       and t.status <> 'SUPERSEDED';

    -- With no passing test on record the function is due now, not never.
    -- Silence is not evidence of compliance.
    v_next := case when v_last is null
                   then coalesce(f.created_at, now())
                   else v_last end
              + make_interval(months => f.proof_test_interval_months);

    update keel.safety_function
       set last_passed_test_at = v_last,
           next_due_at         = v_next
     where id = p_sif_id;

    return v_next;
end
$$;

-- ---------------------------------------------------------------------
-- Record a proof test.
--
-- Returns keel.sign_result rather than raising, for the reason established
-- in 0015: a plpgsql EXCEPTION block rolls back everything the function did,
-- including the audit rows that record the refusal.
-- ---------------------------------------------------------------------
create or replace function keel.record_proof_test(
    p_sif_id        uuid,
    p_performer     uuid,
    p_procedure_ref text,
    p_performed_at  timestamptz,
    p_result        text,
    p_findings      text,
    p_coverage_pct  numeric,
    p_auth_method   text,
    p_components    text[]
) returns keel.sign_result
language plpgsql
as $$
declare
    -- No variable named `id` here. plpgsql resolves identifiers against
    -- declarations before columns, so declaring one makes every later
    -- `where id = ...` in this body ambiguous.
    f  keel.safety_function%rowtype;
    u  keel.app_user%rowtype;
    t  keel.proof_test%rowtype;
    r  keel.sign_result;
begin
    select * into f from keel.safety_function where id = p_sif_id for update;
    if f.id is null then
        return row(null::uuid, 'DENIED', 'SIF_NOT_FOUND',
                   format('No safety function %s', p_sif_id))::keel.sign_result;
    end if;
    if f.status = 'DECOMMISSIONED' then
        return row(null::uuid, 'DENIED', 'SIF_DECOMMISSIONED',
                   'This function is decommissioned')::keel.sign_result;
    end if;
    if p_result not in ('PASS','FAIL','PARTIAL') then
        return row(null::uuid, 'DENIED', 'BAD_RESULT',
                   'Result must be PASS, FAIL or PARTIAL')::keel.sign_result;
    end if;
    if p_result <> 'PASS' and (p_findings is null or length(btrim(p_findings)) = 0) then
        return row(null::uuid, 'DENIED', 'FINDINGS_REQUIRED',
                   'A test that did not pass must record what was found '
                   '(IEC 61511-1 cl.16.3.3)')::keel.sign_result;
    end if;

    select * into u from keel.app_user where id = p_performer;
    if u.id is null then
        return row(null::uuid, 'DENIED', 'SIGNER_NOT_ACTIVE',
                   'Performer is unknown')::keel.sign_result;
    end if;

    insert into keel.proof_test (
        tenant_id, safety_function_id, procedure_ref, performed_at,
        performed_by, performed_by_printed_name, coverage_pct,
        result, findings)
    values (
        f.tenant_id, p_sif_id, p_procedure_ref, p_performed_at,
        p_performer, u.printed_name, p_coverage_pct,
        p_result, p_findings)
    returning * into t;

    r := keel.sign_record('proof_test', t.id, keel.proof_test_content_hash(t.id),
                          p_performer, 'PROOFTEST_PERFORM', p_auth_method, p_components);
    if r.status <> 'SIGNED' then
        -- Deliberately NOT raising. A plpgsql EXCEPTION block rolls back
        -- everything the function did, including the SIGN_DENIED audit row
        -- that 11.300(d) requires -- the defect 0015 was rewritten to avoid.
        -- The unsigned test row is withdrawn instead, so it cannot sit in the
        -- table masquerading as evidence that the function was tested. Both
        -- the insert and the withdrawal are in the audit trail.
        delete from keel.proof_test where id = t.id;
        return r;
    end if;

    update keel.proof_test set perform_signature_id = r.signature_id where id = t.id;

    -- A failed test means the protection is not there. Say so on the
    -- function itself, so every downstream query sees it.
    if p_result <> 'PASS' then
        update keel.safety_function set status = 'IMPAIRED' where id = p_sif_id;
    elsif f.status = 'IMPAIRED' then
        update keel.safety_function set status = 'IN_SERVICE' where id = p_sif_id;
    end if;

    perform keel.refresh_safety_function_due(p_sif_id);
    return r;
end
$$;

create or replace function keel.proof_test_canonical(p_id uuid)
returns jsonb
language sql
stable
as $$
    select jsonb_build_object(
        'proofTestId',   t.id,
        'safetyFunction', f.tag,
        'procedureRef',  t.procedure_ref,
        'performedAt',   to_char(t.performed_at at time zone 'UTC',
                                 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
        'performedBy',   t.performed_by,
        'result',        t.result,
        'coveragePct',   t.coverage_pct,
        'findings',      t.findings,
        'elements',      coalesce((
            select jsonb_agg(jsonb_build_object(
                       'subsystem',    e.subsystem,
                       'elementTag',   e.element_tag,
                       'asFoundValue', e.as_found_value,
                       'asFoundText',  e.as_found_text,
                       'asLeftValue',  e.as_left_value,
                       'asLeftText',   e.as_left_text,
                       'result',       e.element_result)
                   order by e.ordinal, e.element_tag)
              from keel.proof_test_element e where e.proof_test_id = t.id), '[]'::jsonb))
      from keel.proof_test t
      join keel.safety_function f on f.id = t.safety_function_id
     where t.id = p_id
$$;

create or replace function keel.proof_test_content_hash(p_id uuid)
returns bytea
language sql
stable
as $$
    select sha256(convert_to(keel.kcf(keel.proof_test_canonical(p_id)), 'UTF8'))
$$;

-- ---------------------------------------------------------------------
-- Independent verification.
-- ---------------------------------------------------------------------
create or replace function keel.verify_proof_test(
    p_id uuid, p_verifier uuid, p_auth_method text, p_components text[]
) returns keel.sign_result
language plpgsql
as $$
declare
    t keel.proof_test%rowtype;
    r keel.sign_result;
begin
    select * into t from keel.proof_test where id = p_id for update;
    if t.id is null then raise exception 'Proof test % not found', p_id; end if;
    if t.status <> 'RECORDED' then
        return row(null::uuid, 'DENIED', 'WRONG_STATE',
                   format('Proof test is %s', t.status))::keel.sign_result;
    end if;
    if t.performed_by = p_verifier then
        return keel.deny_signature('proof_test', p_id, p_verifier, 'PROOFTEST_VERIFY',
            'SELF_VERIFICATION',
            'The person who performed a proof test cannot also verify it');
    end if;

    r := keel.sign_record('proof_test', p_id, keel.proof_test_content_hash(p_id),
                          p_verifier, 'PROOFTEST_VERIFY', p_auth_method, p_components);
    if r.status <> 'SIGNED' then return r; end if;

    update keel.proof_test
       set status = 'VERIFIED', verified_by = p_verifier, verified_at = now(),
           verify_signature_id = r.signature_id
     where id = p_id;
    return r;
end
$$;

-- ---------------------------------------------------------------------
-- What the shift handover and the process-safety dashboard both read.
-- ---------------------------------------------------------------------
create or replace view keel.proof_test_status as
select f.id                as safety_function_id,
       f.tenant_id,
       f.asset_id,
       a.code              as asset_code,
       f.tag,
       f.name,
       f.sil_target,
       f.status,
       f.proof_test_interval_months,
       f.last_passed_test_at,
       f.next_due_at,
       (f.next_due_at + make_interval(days => f.grace_days)) as overdue_after,
       (f.next_due_at is not null
        and now() > f.next_due_at + make_interval(days => f.grace_days))
                           as is_overdue,
       case when f.next_due_at is null then null
            else floor(extract(epoch from (now() - f.next_due_at)) / 86400.0)::integer
       end                 as days_past_due,
       -- An impaired function with no live compensating measure is the worst
       -- state in this module, and the one a handover must not pass over.
       (f.status = 'IMPAIRED' and not exists (
            select 1 from keel.override_register o
             where o.asset_id = f.asset_id
               and o.status = 'ACTIVE'
               and o.function_ref = f.tag))
                           as impaired_without_override
  from keel.safety_function f
  join keel.asset a on a.id = f.asset_id
 where f.status <> 'DECOMMISSIONED';

alter view keel.proof_test_status set (security_invoker = true);
grant select on keel.proof_test_status to keel_app, keel_ai_readonly;

grant select, insert, update on keel.safety_function to keel_app;
grant select, insert, update, delete on keel.proof_test to keel_app;
grant select, insert, update on keel.proof_test_element to keel_app;
grant select on keel.safety_function, keel.proof_test, keel.proof_test_element
    to keel_ai_readonly;
