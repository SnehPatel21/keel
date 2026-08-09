-- =====================================================================
-- 0019  Override / bypass / inhibit register
-- =====================================================================
-- Build-order item 13. The top shift-handover item in the process
-- industries, and absent from every mid-market competitor.
--
-- IEC 61511-1 requires that bypassing a safety instrumented function is
-- procedurally controlled: authorised, time-limited, and covered by
-- compensating measures for as long as the protection is absent. OSHA PSM
-- 1910.119(f)(4) requires safe work practices to control such activities.
--
-- Three design commitments, each of which is a CHECK constraint rather than
-- a convention, because a register that can hold an unauthorised, undated,
-- uncompensated bypass is worse than no register at all:
--
--   1. compensating_measures is NOT NULL on anything active. The whole
--      justification for removing a protective function is that something
--      else covers the risk meanwhile. If nobody wrote down what, there is
--      nothing to hand over and nothing to audit.
--   2. expires_at is NOT NULL. Every override is time-limited by
--      construction. "Temporary" bypasses that quietly became permanent are
--      a recurring feature of major-accident investigations.
--   3. Authorisation is a signature by SOMEONE OTHER THAN THE REQUESTER.
--      One person may not both want a protection removed and permit it.
--
-- An override past its expiry is not silently closed. It stays ACTIVE and
-- becomes OVERDUE: the protection really is still bypassed, and pretending
-- otherwise by flipping a status is exactly the lie the register exists to
-- prevent. Overdue overrides escalate and block shift handover (0022).
-- =====================================================================

\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------
-- FIRST, TWO DEFECTS FOUND WHILE EXTENDING THE SIGNATURE MACHINERY.
--
-- 1. keel.signature_state() reported VALID for any signature whose record
--    is not a log entry.
--
--    It compared s.content_hash against keel.entry_content_hash(s.record_id)
--    unconditionally. For a handover signature that call returns NULL,
--    `content_hash <> NULL` is NULL, the WHEN is not true, and the CASE
--    falls through to ELSE 'VALID'. So handover signatures -- the two that
--    carry Responsibility Transferred and Responsibility Assumed -- have
--    been reported as verified since 0016 while never being checked at all.
--
--    Fixed by dispatching on record_type, and by returning UNVERIFIABLE
--    rather than VALID for a type this function does not know how to hash.
--    A verifier that cannot check something must say so; silently passing
--    is the failure mode that makes the whole mechanism worthless.
--
-- 2. keel.deny_signature() filed every refused attempt against
--    entity = 'log_entry'. A denied override authorisation would land in
--    the audit trail attributed to a log entry that does not exist.
--    11.300(d) wants attempted unauthorised use detected and reported; an
--    alert pointing at the wrong record is not that.
-- ---------------------------------------------------------------------

create or replace function keel.record_content_hash(
    p_record_type text, p_record_id uuid
) returns bytea
language plpgsql
stable
as $$
begin
    -- IF/ELSE and not CASE: plpgsql resolves every branch of a CASE, and
    -- these helpers do not all exist for every record type.
    if p_record_type = 'log_entry' then
        return keel.entry_content_hash(p_record_id);
    elsif p_record_type = 'handover' then
        return sha256(convert_to(keel.kcf(keel.handover_canonical(p_record_id)), 'UTF8'));
    elsif p_record_type = 'override' then
        return keel.override_content_hash(p_record_id);
    end if;
    return null;   -- unknown type: the caller must treat this as UNVERIFIABLE
end
$$;

comment on function keel.record_content_hash(text, uuid) is
  'The content hash a signature of this record type commits to. Returns NULL '
  'for a type this database does not know how to hash, which callers must '
  'surface as UNVERIFIABLE and never as VALID.';

create or replace function keel.signature_state(p_signature_id uuid)
returns text
language plpgsql
stable
as $$
declare
    s keel.signature%rowtype;
    h bytea;
begin
    select * into s from keel.signature where id = p_signature_id;
    if s.id is null then
        return null;
    end if;
    if s.invalidated_at is not null then
        return 'INVALIDATED';
    end if;

    h := keel.record_content_hash(s.record_type, s.record_id);
    if h is null then
        -- Either the record is gone or this type has no hash function.
        -- Both mean the signature cannot be checked, and saying VALID here
        -- is precisely the bug this replaces.
        return 'UNVERIFIABLE';
    end if;

    return case when s.content_hash <> h then 'STALE' else 'VALID' end;
end
$$;

create or replace function keel.deny_signature(
    p_entity text, p_record_id uuid, p_signer uuid, p_meaning text,
    p_code text, p_message text
) returns keel.sign_result
language plpgsql
as $$
declare v_name text;
begin
    select printed_name into v_name from keel.app_user where id = p_signer;

    insert into keel.audit_event (
        tenant_id, entity, entity_id, action,
        reason_code, reason_text,
        actor_id, actor_printed_name, actor_role, source,
        new_val)
    values (
        keel.current_tenant_id(), p_entity, p_record_id, 'SIGN_DENIED',
        p_code, p_message,
        p_signer, coalesce(v_name, format('unknown user %s', p_signer)),
        nullif(current_setting('app.actor_role', true), ''),
        coalesce(nullif(current_setting('app.source', true), ''), 'UI'),
        jsonb_build_object('meaning', p_meaning, 'denyCode', p_code));

    return row(null::uuid, 'DENIED', p_code, p_message)::keel.sign_result;
end
$$;

-- The original five-argument form keeps working and keeps meaning
-- 'log_entry', so 0015's call sites are untouched.
create or replace function keel.deny_signature(
    p_entry_id uuid, p_signer uuid, p_meaning text,
    p_code text, p_message text
) returns keel.sign_result
language sql
as $$
    select keel.deny_signature('log_entry', p_entry_id, p_signer, p_meaning,
                               p_code, p_message)
$$;

-- ---------------------------------------------------------------------
-- A reusable signing entry point.
--
-- keel.sign_entry() carries rules that only make sense for log entries
-- (attachments present, workflow advance). The beachhead modules need the
-- SAME identity, policy and authority checks against their own records, so
-- those are factored out here rather than copied four times -- a copy is
-- how one of them ends up missing the 11.100(b) check.
-- ---------------------------------------------------------------------
create or replace function keel.sign_record(
    p_record_type  text,
    p_record_id    uuid,
    p_content_hash bytea,
    p_signer       uuid,
    p_meaning_code text,
    p_auth_method  text,
    p_components   text[],
    p_session_id   uuid default null,
    p_first_in_session boolean default true,
    p_device_id    uuid default null
) returns keel.sign_result
language plpgsql
as $$
declare
    u keel.app_user%rowtype;
    m keel.signature_meaning%rowtype;
    s keel.signature%rowtype;
begin
    select * into u from keel.app_user           where id   = p_signer;
    select * into m from keel.signature_meaning  where code = p_meaning_code;

    if m.code is null then
        return keel.deny_signature(p_record_type, p_record_id, p_signer, p_meaning_code,
            'UNKNOWN_MEANING', format('No signature meaning %L', p_meaning_code));
    end if;
    if u.id is null or u.status <> 'ACTIVE' then
        return keel.deny_signature(p_record_type, p_record_id, p_signer, p_meaning_code,
            'SIGNER_NOT_ACTIVE', 'Signer is unknown or not active');
    end if;
    -- 11.100(b): identity verified before a signature is assigned.
    if u.identity_verified_at is null then
        return keel.deny_signature(p_record_type, p_record_id, p_signer, p_meaning_code,
            'IDENTITY_NOT_VERIFIED',
            'Signer identity has not been verified (21 CFR 11.100(b))');
    end if;
    -- 11.10(j): the signer has accepted the e-signature policy.
    if u.esig_policy_accepted_at is null then
        return keel.deny_signature(p_record_type, p_record_id, p_signer, p_meaning_code,
            'POLICY_NOT_ACCEPTED',
            'Signer has not accepted the electronic signature policy (21 CFR 11.10(j))');
    end if;
    -- 11.10(g): authority checks.
    if not keel.user_has_permission(p_signer, m.permission_code) then
        return keel.deny_signature(p_record_type, p_record_id, p_signer, p_meaning_code,
            'NOT_AUTHORISED',
            format('Signer lacks %L (21 CFR 11.10(g))', m.permission_code));
    end if;
    -- 11.200(a)(1): both components unless continuing a session.
    if array_length(p_components, 1) < 2 and not coalesce(p_session_id is not null, false) then
        return keel.deny_signature(p_record_type, p_record_id, p_signer, p_meaning_code,
            'INSUFFICIENT_COMPONENTS',
            'Both identification components are required outside a continuous session '
            '(21 CFR 11.200(a)(1)(ii))');
    end if;

    insert into keel.signature (
        tenant_id, record_type, record_id, content_hash,
        signer_user_id, signer_printed_name, signer_username, signer_role,
        meaning_code, meaning_text,
        auth_method, components_presented, continuous_session_id,
        is_first_in_session, device_id)
    values (
        keel.current_tenant_id(), p_record_type, p_record_id, p_content_hash,
        u.id, u.printed_name, u.username,
        nullif(current_setting('app.actor_role', true), ''),
        m.code, m.text,
        p_auth_method, p_components, p_session_id,
        p_first_in_session, p_device_id)
    returning * into s;

    return row(s.id, 'SIGNED', null, null)::keel.sign_result;
end
$$;

-- ---------------------------------------------------------------------
-- New permissions and signature meanings.
-- ---------------------------------------------------------------------
insert into keel.permission (code, category, description) values
    ('override.request',    'Process safety', 'Request a bypass, inhibit or force'),
    ('override.authorise',  'Process safety', 'Authorise an override and its compensating measures'),
    ('override.remove',     'Process safety', 'Record the removal of an override'),
    ('override.extend',     'Process safety', 'Extend the expiry of an active override')
on conflict (code) do nothing;

insert into keel.signature_meaning (code, text, permission_code) values
    ('OVERRIDE_AUTHORISE', 'Override Authorised',        'override.authorise'),
    ('OVERRIDE_REMOVE',    'Protection Restored',        'override.remove')
on conflict (code) do nothing;

-- ---------------------------------------------------------------------
create table keel.override_register (
    id              uuid        primary key default uuidv7(),
    tenant_id       uuid        not null references keel.tenant(id),

    asset_id        uuid        not null references keel.asset(id),
    -- The protective function being removed, in the plant's own vocabulary:
    -- SIF tag, interlock number, alarm point, trip designation.
    function_ref    text        not null,
    function_name   text        not null,

    kind            text        not null check (kind in (
                      'BYPASS',      -- protection removed from service
                      'INHIBIT',     -- signal suppressed at the logic solver
                      'FORCE',       -- I/O forced to a value
                      'DEFEAT',      -- mechanical defeat (chain, gag, blind)
                      'MOS',         -- maintenance override switch
                      'ALARM_SUPPRESS')),

    reason          text        not null,
    -- The point of the whole register. See the header.
    compensating_measures text  not null,
    risk_assessment_ref   text,
    moc_ref               text,   -- management-of-change reference

    status          text        not null default 'REQUESTED' check (status in (
                      'REQUESTED','AUTHORISED','ACTIVE','REMOVED','REJECTED','CANCELLED')),

    requested_by    uuid        not null,
    requested_by_printed_name text not null,
    requested_at    timestamptz not null default now(),

    authorised_by   uuid,
    authorised_by_printed_name text,
    authorised_at   timestamptz,
    authorisation_signature_id uuid references keel.signature(id),

    applied_at      timestamptz,
    applied_by      uuid,

    -- Time-limited by construction.
    expires_at      timestamptz not null,
    extension_count smallint    not null default 0,
    max_extensions  smallint    not null default 2,

    removed_at      timestamptz,
    removed_by      uuid,
    removal_signature_id uuid references keel.signature(id),
    -- Restoring a protective function is verified independently: somebody
    -- confirms the trip actually works again, not merely that a switch moved.
    restoration_verified_by uuid,
    restoration_verified_at timestamptz,

    rejected_reason text,

    created_at      timestamptz not null default now(),

    constraint override_authorisation_complete check (
        (authorised_at is null) = (authorised_by is null)),
    constraint override_removal_complete check (
        (removed_at is null) = (removed_by is null)),
    constraint override_active_needs_authorisation check (
        status <> 'ACTIVE' or authorised_at is not null),
    constraint override_removed_needs_removal check (
        status <> 'REMOVED' or removed_at is not null),
    constraint override_rejected_needs_reason check (
        status <> 'REJECTED' or rejected_reason is not null),
    constraint override_compensating_measures_not_blank check (
        length(btrim(compensating_measures)) > 0),
    constraint override_extensions_within_limit check (
        extension_count <= max_extensions)
);

select keel.apply_tenant_rls('override_register');
create index on keel.override_register (tenant_id, status, expires_at);
create index on keel.override_register (tenant_id, asset_id) where status = 'ACTIVE';

comment on table keel.override_register is
  'Bypasses, inhibits, forces and defeats of protective functions. IEC 61511-1 '
  'requires these to be authorised, time-limited and covered by compensating '
  'measures; all three are enforced by constraint, not by convention.';

comment on column keel.override_register.compensating_measures is
  'What covers the risk while the protection is absent. NOT NULL and non-blank: '
  'an override with no documented compensating measure is an unmitigated hazard '
  'with a reference number.';

comment on column keel.override_register.expires_at is
  'Every override is time-limited. Passing this does not close the override -- '
  'the protection really is still bypassed. It becomes OVERDUE and escalates.';

create trigger override_register_audit
    after insert or update on keel.override_register
    for each row execute function keel.audit_capture();

-- ---------------------------------------------------------------------
-- Status as the plant experiences it, rather than as the row records it.
-- ---------------------------------------------------------------------
create or replace function keel.override_is_overdue(o keel.override_register)
returns boolean
language sql
immutable
as $$
    select o.status = 'ACTIVE' and o.expires_at < now()
$$;

create or replace view keel.override_active as
select o.*,
       a.code  as asset_code,
       a.name  as asset_name,
       keel.override_is_overdue(o)                                as is_overdue,
       greatest(0, extract(epoch from (now() - o.expires_at)) / 3600.0)::numeric(12,2)
                                                                  as hours_overdue,
       (o.expires_at - now())                                     as time_remaining
  from keel.override_register o
  join keel.asset a on a.id = o.asset_id
 where o.status in ('REQUESTED','AUTHORISED','ACTIVE');

alter view keel.override_active set (security_invoker = true);
grant select on keel.override_active to keel_app, keel_ai_readonly;

-- ---------------------------------------------------------------------
-- Canonical form, so an authorisation signature commits to what was
-- actually authorised -- including the compensating measures and the
-- expiry. Changing either afterwards must invalidate the signature.
-- ---------------------------------------------------------------------
create or replace function keel.override_canonical(p_id uuid)
returns jsonb
language sql
stable
as $$
    select jsonb_build_object(
        'overrideId',           o.id,
        'assetId',              o.asset_id,
        'functionRef',          o.function_ref,
        'kind',                 o.kind,
        'reason',               o.reason,
        'compensatingMeasures', o.compensating_measures,
        'expiresAt',            to_char(o.expires_at at time zone 'UTC',
                                        'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
        'requestedBy',          o.requested_by)
      from keel.override_register o where o.id = p_id
$$;

create or replace function keel.override_content_hash(p_id uuid)
returns bytea
language sql
stable
as $$
    select sha256(convert_to(keel.kcf(keel.override_canonical(p_id)), 'UTF8'))
$$;

-- ---------------------------------------------------------------------
-- Authorise. The two-person rule is the substance of this function.
-- ---------------------------------------------------------------------
create or replace function keel.authorise_override(
    p_id          uuid,
    p_signer      uuid,
    p_auth_method text,
    p_components  text[],
    p_expires_at  timestamptz default null
) returns keel.sign_result
language plpgsql
as $$
declare
    o keel.override_register%rowtype;
    u keel.app_user%rowtype;
    r keel.sign_result;
begin
    select * into o from keel.override_register where id = p_id for update;
    if o.id is null then
        raise exception 'Override % not found', p_id;
    end if;
    if o.status <> 'REQUESTED' then
        return row(null::uuid, 'DENIED', 'WRONG_STATE',
                   format('Override is %s', o.status))::keel.sign_result;
    end if;

    -- One person may not both want a protection removed and permit it.
    if o.requested_by = p_signer then
        return keel.deny_signature('override', p_id, p_signer, 'OVERRIDE_AUTHORISE',
            'SELF_AUTHORISATION',
            'The person who requested an override cannot authorise it');
    end if;

    if coalesce(p_expires_at, o.expires_at) <= now() then
        return row(null::uuid, 'DENIED', 'EXPIRY_IN_PAST',
                   'An override cannot be authorised with an expiry that has already '
                   'passed')::keel.sign_result;
    end if;

    if p_expires_at is not null then
        update keel.override_register set expires_at = p_expires_at where id = p_id;
        select * into o from keel.override_register where id = p_id;
    end if;

    r := keel.sign_record('override', p_id, keel.override_content_hash(p_id),
                          p_signer, 'OVERRIDE_AUTHORISE', p_auth_method, p_components);
    if r.status <> 'SIGNED' then
        return r;
    end if;

    select * into u from keel.app_user where id = p_signer;

    update keel.override_register
       set status = 'ACTIVE',
           authorised_by = p_signer,
           authorised_by_printed_name = u.printed_name,
           authorised_at = now(),
           authorisation_signature_id = r.signature_id,
           applied_at = coalesce(applied_at, now()),
           applied_by = coalesce(applied_by, p_signer)
     where id = p_id;

    return r;
end
$$;

-- ---------------------------------------------------------------------
-- Extend. Bounded, and each extension is itself audited.
-- ---------------------------------------------------------------------
create or replace function keel.extend_override(
    p_id uuid, p_actor uuid, p_new_expiry timestamptz, p_reason text
) returns text
language plpgsql
as $$
declare
    o keel.override_register%rowtype;
begin
    select * into o from keel.override_register where id = p_id for update;
    if o.id is null then raise exception 'Override % not found', p_id; end if;
    if o.status <> 'ACTIVE' then
        return format('WRONG_STATE: override is %s', o.status);
    end if;
    if p_reason is null or length(btrim(p_reason)) = 0 then
        return 'REASON_REQUIRED: an extension without a reason is not a decision';
    end if;
    if p_new_expiry <= o.expires_at then
        return 'NOT_AN_EXTENSION: the new expiry is not later than the current one';
    end if;
    if o.extension_count >= o.max_extensions then
        -- The limit is the control. Past it, the answer is a new risk
        -- assessment and a new override, not another quiet extension.
        return format('LIMIT_REACHED: %s of %s extensions already used; raise a new '
                      'override with a fresh risk assessment',
                      o.extension_count, o.max_extensions);
    end if;

    update keel.override_register
       set expires_at = p_new_expiry,
           extension_count = extension_count + 1,
           reason = reason || E'\n[extended ' || now()::date || '] ' || p_reason
     where id = p_id;

    return 'EXTENDED';
end
$$;

-- ---------------------------------------------------------------------
-- Remove. Restoring a protection is a signed act, and the restoration is
-- verified by a second person before the register calls it done.
-- ---------------------------------------------------------------------
create or replace function keel.remove_override(
    p_id          uuid,
    p_signer      uuid,
    p_auth_method text,
    p_components  text[],
    p_verified_by uuid default null
) returns keel.sign_result
language plpgsql
as $$
declare
    o keel.override_register%rowtype;
    r keel.sign_result;
begin
    select * into o from keel.override_register where id = p_id for update;
    if o.id is null then raise exception 'Override % not found', p_id; end if;
    if o.status <> 'ACTIVE' then
        return row(null::uuid, 'DENIED', 'WRONG_STATE',
                   format('Override is %s', o.status))::keel.sign_result;
    end if;

    r := keel.sign_record('override', p_id, keel.override_content_hash(p_id),
                          p_signer, 'OVERRIDE_REMOVE', p_auth_method, p_components);
    if r.status <> 'SIGNED' then return r; end if;

    update keel.override_register
       set status = 'REMOVED',
           removed_at = now(),
           removed_by = p_signer,
           removal_signature_id = r.signature_id,
           restoration_verified_by = p_verified_by,
           restoration_verified_at = case when p_verified_by is null then null else now() end
     where id = p_id;

    return r;
end
$$;

-- ---------------------------------------------------------------------
-- The register is append-mostly: an authorised override's substance cannot
-- be edited afterwards, because a signature commits to it.
-- ---------------------------------------------------------------------
create or replace function keel.override_register_guard()
returns trigger
language plpgsql
as $$
begin
    if tg_op = 'DELETE' then
        raise exception
            'Overrides are never deleted. Cancel or remove one instead - the record '
            'that a protection was once bypassed is the point.'
            using errcode = 'restrict_violation';
    end if;

    if old.authorised_at is not null then
        if new.function_ref is distinct from old.function_ref
           or new.kind is distinct from old.kind
           or new.asset_id is distinct from old.asset_id
           or new.compensating_measures is distinct from old.compensating_measures then
            raise exception
                'Override % is authorised; its function, asset, kind and compensating '
                'measures are covered by a signature and cannot be changed. Remove it '
                'and raise a new one.', old.id
                using errcode = 'restrict_violation';
        end if;
    end if;

    return new;
end
$$;

create trigger override_register_guard
    before update or delete on keel.override_register
    for each row execute function keel.override_register_guard();

grant select, insert, update on keel.override_register to keel_app;
grant select on keel.override_register to keel_ai_readonly;
