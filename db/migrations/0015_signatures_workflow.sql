-- =====================================================================
-- 0015  Electronic signatures and the entry workflow state machine
-- =====================================================================
-- 21 CFR 11.50: a signed record must carry the printed name of the signer,
-- the date and time of signing, and THE MEANING associated with the
-- signature -- and all of it must appear in any human-readable rendering.
--
-- 11.70: signatures must be linked to their records so they cannot be
-- excised, copied or transferred to falsify a record by ordinary means. That
-- linkage is a hash over the canonical form of exactly what was signed.
--
-- 11.200(a)(1): a non-biometric signature uses at least two distinct
-- identification components. Only within a single continuous period of
-- controlled access may subsequent signings use one.
--
-- 11.10(g): authority checks. Signing is a SEPARATE grant from writing.
-- =====================================================================

\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------
-- Attachments, minimal: enough to make the signing precondition real.
-- An entry may be accepted while photos are still uploading, but it must
-- not be signable until they have arrived -- otherwise the signature would
-- cover content the server does not yet hold.
-- ---------------------------------------------------------------------
create table keel.attachment (
    id            uuid        primary key default uuidv7(),
    tenant_id     uuid        not null references keel.tenant(id),
    entry_id      uuid        not null,
    content_hash  bytea       not null,
    byte_size     bigint,
    mime_type     text,
    status        text        not null default 'PENDING'
                  check (status in ('PENDING','PRESENT','FAILED')),
    uploaded_at   timestamptz,
    created_at    timestamptz not null default now(),
    created_by    uuid        not null,
    constraint attachment_present_needs_upload
        check ((status = 'PRESENT') = (uploaded_at is not null))
);
select keel.apply_tenant_rls('attachment');
create index on keel.attachment (entry_id);

-- ---------------------------------------------------------------------
-- Signature meanings are a CONTROLLED VOCABULARY, not free text, and the
-- meaning is never implied by the signer's role. 11.50(a)(3).
-- ---------------------------------------------------------------------
create table keel.signature_meaning (
    code            text primary key,
    text            text not null,
    permission_code text not null references keel.permission(code)
);

insert into keel.signature_meaning (code, text, permission_code) values
    ('PERFORM',   'Performed By',               'signature.perform'),
    ('VERIFY',    'Verified By',                'signature.verify'),
    ('REVIEW',    'Reviewed By',                'signature.review'),
    ('APPROVE',   'Approved By',                'signature.approve'),
    ('WITNESS',   'Witnessed By',               'signature.witness'),
    ('HANDOVER_GIVE',   'Responsibility Transferred', 'handover.give'),
    ('HANDOVER_ACCEPT', 'Responsibility Assumed',     'handover.accept');

grant select on keel.signature_meaning to keel_app, keel_ai_readonly;

-- ---------------------------------------------------------------------
create table keel.signature (
    id                    uuid        primary key default uuidv7(),
    tenant_id             uuid        not null references keel.tenant(id),

    record_type           text        not null,
    record_id             uuid        not null,
    record_version        integer,

    -- 11.70: the cryptographic link between signature and record.
    content_hash          bytea       not null,
    canon_version         smallint    not null default 1,

    -- 11.50(a)(1) printed name; draft Annex 11 s13 additionally wants the
    -- username and the role, so all three are captured AT SIGNING TIME.
    signer_user_id        uuid        not null references keel.app_user(id),
    signer_printed_name   text        not null,
    signer_username       text,
    signer_role           text,

    meaning_code          text        not null references keel.signature_meaning(code),
    meaning_text          text        not null,

    -- 11.50(a)(2). Offset and IANA zone kept alongside the instant: draft
    -- Annex 11 s13 wants the time zone in the manifestation.
    executed_at_utc       timestamptz not null default clock_timestamp(),
    utc_offset_min        smallint    not null default 0,
    tz_id                 text        not null default 'UTC',

    -- 11.200(a)(1)
    auth_method           text        not null
                          check (auth_method in ('PASSWORD','MFA_TOTP','WEBAUTHN','PKI','BIOMETRIC')),
    components_presented  text[]      not null,
    continuous_session_id uuid,
    is_first_in_session   boolean     not null default true,

    device_id             uuid,
    ip                    inet,
    app_version           text,

    crypto_signature      bytea,
    signing_key_id        text,

    invalidated_at        timestamptz,
    invalidated_by        uuid,
    invalidated_reason    text,

    constraint signature_invalidation_needs_reason
        check ((invalidated_at is null) = (invalidated_reason is null)),

    -- Two distinct components, unless this is a later signing inside one
    -- continuous period of controlled system access.
    constraint signature_two_components check (
        array_length(components_presented, 1) >= 2
        or (continuous_session_id is not null and not is_first_in_session)
    )
);

select keel.apply_tenant_rls('signature');
create index on keel.signature (tenant_id, record_type, record_id);
create index on keel.signature (tenant_id, signer_user_id, executed_at_utc desc);

-- A signature is a record in its own right: append-only, never deleted.
-- Only the invalidation columns may ever be written after the fact.
create or replace function keel.signature_immutable()
returns trigger
language plpgsql
as $$
begin
    if tg_op = 'DELETE' then
        raise exception 'Signatures are never deleted (21 CFR 11.70).'
            using errcode = 'restrict_violation';
    end if;
    if old.invalidated_at is not null then
        raise exception 'Signature % is already invalidated.', old.id
            using errcode = 'restrict_violation';
    end if;
    if (to_jsonb(new) - 'invalidated_at' - 'invalidated_by' - 'invalidated_reason')
       is distinct from
       (to_jsonb(old) - 'invalidated_at' - 'invalidated_by' - 'invalidated_reason') then
        raise exception
            'A signature is immutable; only invalidation may be recorded (21 CFR 11.70).'
            using errcode = 'restrict_violation';
    end if;
    return new;
end
$$;

create trigger signature_immutable
    before update or delete on keel.signature
    for each row execute function keel.signature_immutable();

-- ---------------------------------------------------------------------
-- What a signature covers.
--
-- Canonicalised through keel.kcf() so the hash is reproducible by the .NET
-- and Dart implementations and by the standalone offline verifier. Operational
-- metadata (sync state, review flags) is deliberately excluded: it changes
-- without changing what the operator attested to.
-- ---------------------------------------------------------------------
create or replace function keel.entry_canonical(p_entry_id uuid)
returns jsonb
language sql
stable
as $$
    select jsonb_build_object(
        'canon', 'keel-entry-v1',
        'entryId', e.id,
        'templateVersionId', e.template_version_id,
        'templateSourceHash', encode(tv.source_hash, 'hex'),
        'assetId', e.asset_id,
        'observedAtUtc', to_char(e.observed_at_utc at time zone 'UTC',
                                 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
        'observedOffsetMin', e.observed_offset_min,
        'observedTz', e.observed_tz,
        'batchRef', e.batch_ref,
        'lotRef', e.lot_ref,
        'values', coalesce((
            select jsonb_agg(jsonb_build_object(
                       'templateParameterId', v.template_parameter_id,
                       'rowOrdinal', v.row_ordinal,
                       'num', v.num_value,
                       'txt', v.txt_value,
                       'bool', v.bool_value,
                       'ts', case when v.ts_value is null then null
                                  else to_char(v.ts_value at time zone 'UTC',
                                               'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') end,
                       'uom', v.uom_code,
                       'notRecorded', v.not_recorded_reason_code,
                       'breach', v.breach_level)
                   order by v.template_parameter_id, v.row_ordinal)
              from keel.parameter_value v
             where v.entry_id = e.id), '[]'::jsonb),
        'attachments', coalesce((
            select jsonb_agg(encode(a.content_hash, 'hex') order by encode(a.content_hash, 'hex'))
              from keel.attachment a
             where a.entry_id = e.id and a.status = 'PRESENT'), '[]'::jsonb)
    )
    from keel.log_entry e
    join keel.template_version tv on tv.id = e.template_version_id
    where e.id = p_entry_id
$$;

create or replace function keel.entry_content_hash(p_entry_id uuid)
returns bytea
language sql
stable
as $$
    select sha256(convert_to(keel.kcf(keel.entry_canonical(p_entry_id)), 'UTF8'))
$$;

-- ---------------------------------------------------------------------
-- Authority checks (11.10(g)). Signing authority is a separate grant from
-- write access, so "can enter data" never implies "can approve data".
-- ---------------------------------------------------------------------
create or replace function keel.user_has_permission(p_user uuid, p_permission text)
returns boolean
language sql
stable
as $$
    select exists (
        select 1
          from keel.user_role ur
          join keel.role_permission rp on rp.role_id = ur.role_id
         where ur.user_id = p_user
           and ur.revoked_at is null
           and rp.permission_code = p_permission
    )
$$;

-- ---------------------------------------------------------------------
-- Sign an entry.
--
-- A REFUSAL RETURNS, IT DOES NOT RAISE. This is not stylistic. 21 CFR
-- 11.300(d) requires attempted unauthorised use to be detected and reported,
-- and a plpgsql block with an EXCEPTION clause rolls back every statement it
-- executed -- so raising after writing the SIGN_DENIED audit row would
-- destroy the very record the regulation asks for. Returning a status keeps
-- the denial durable.
--
-- It also models the domain correctly: the wrong person attempting to sign is
-- an expected operational event, not an exceptional one.
-- ---------------------------------------------------------------------
create type keel.sign_result as (
    signature_id uuid,
    status       text,     -- SIGNED | DENIED
    deny_code    text,
    deny_message text
);

create or replace function keel.sign_entry(
    p_entry_id     uuid,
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
    e       keel.log_entry%rowtype;
    u       keel.app_user%rowtype;
    m       keel.signature_meaning%rowtype;
    s       keel.signature%rowtype;
    v_hash  bytea;
    v_tz    text;
    -- keel.deny_signature() records the attempt and returns the DENIED
    -- result. plpgsql has no nested functions, so it lives at top level;
    -- the forward reference is fine because bodies resolve at run time.
begin
    select * into e from keel.log_entry where id = p_entry_id;
    select * into u from keel.app_user   where id = p_signer;
    select * into m from keel.signature_meaning where code = p_meaning_code;

    if e.id is null then
        return keel.deny_signature(p_entry_id, p_signer, p_meaning_code, 'ENTRY_NOT_FOUND', format('No entry %s', p_entry_id));
    end if;
    if m.code is null then
        return keel.deny_signature(p_entry_id, p_signer, p_meaning_code, 'UNKNOWN_MEANING', format('No signature meaning %L', p_meaning_code));
    end if;
    if u.id is null or u.status <> 'ACTIVE' then
        return keel.deny_signature(p_entry_id, p_signer, p_meaning_code, 'SIGNER_NOT_ACTIVE', 'Signer is unknown or not active');
    end if;

    -- 11.100(b): identity must be verified before a signature is assigned.
    if u.identity_verified_at is null then
        return keel.deny_signature(p_entry_id, p_signer, p_meaning_code, 'IDENTITY_NOT_VERIFIED',
            'Signer identity has not been verified (21 CFR 11.100(b))');
    end if;

    -- 11.10(j): the signer must have accepted the e-signature policy.
    if u.esig_policy_accepted_at is null then
        return keel.deny_signature(p_entry_id, p_signer, p_meaning_code, 'POLICY_NOT_ACCEPTED',
            'Signer has not accepted the electronic signature policy (21 CFR 11.10(j))');
    end if;

    if not keel.user_has_permission(p_signer, m.permission_code) then
        return keel.deny_signature(p_entry_id, p_signer, p_meaning_code, 'NOT_AUTHORISED',
            format('Signer lacks %L (21 CFR 11.10(g))', m.permission_code));
    end if;

    if e.status in ('VOID','REJECTED') then
        return keel.deny_signature(p_entry_id, p_signer, p_meaning_code, 'ENTRY_NOT_SIGNABLE', format('Entry is %s', e.status));
    end if;

    -- An entry may be accepted with attachments still uploading, but signing
    -- it then would cover content the server does not hold.
    if exists (select 1 from keel.attachment a
                where a.entry_id = p_entry_id and a.status <> 'PRESENT') then
        return keel.deny_signature(p_entry_id, p_signer, p_meaning_code, 'ATTACHMENTS_PENDING',
            'One or more attachments have not arrived; the signature would not cover them');
    end if;

    -- The same meaning may not be signed twice...
    if exists (select 1 from keel.signature x
                where x.record_type = 'log_entry' and x.record_id = p_entry_id
                  and x.meaning_code = p_meaning_code and x.invalidated_at is null) then
        return keel.deny_signature(p_entry_id, p_signer, p_meaning_code, 'ALREADY_SIGNED', 'This record already carries that signature meaning');
    end if;

    -- ...and a verification must be a DIFFERENT person from the performer
    -- (EU GMP Annex 11 cl.6 second check).
    if p_meaning_code in ('VERIFY','REVIEW','APPROVE')
       and exists (select 1 from keel.signature x
                    where x.record_type = 'log_entry' and x.record_id = p_entry_id
                      and x.meaning_code = 'PERFORM' and x.signer_user_id = p_signer
                      and x.invalidated_at is null) then
        return keel.deny_signature(p_entry_id, p_signer, p_meaning_code, 'SELF_VERIFICATION',
            'The person who performed the work cannot also verify it (EU GMP Annex 11 cl.6)');
    end if;

    v_hash := keel.entry_content_hash(p_entry_id);
    v_tz   := coalesce(e.observed_tz, 'UTC');

    insert into keel.signature (
        tenant_id, record_type, record_id, content_hash,
        signer_user_id, signer_printed_name, signer_username, signer_role,
        meaning_code, meaning_text, utc_offset_min, tz_id,
        auth_method, components_presented, continuous_session_id, is_first_in_session,
        device_id)
    values (
        e.tenant_id, 'log_entry', p_entry_id, v_hash,
        u.id, u.printed_name, u.username,
        nullif(current_setting('app.actor_role', true), ''),
        m.code, m.text, e.observed_offset_min, v_tz,
        p_auth_method, p_components, p_session_id, p_first_in_session,
        p_device_id)
    returning * into s;

    -- Advance the workflow. Deliberately driven by the signature rather than
    -- set independently, so status can never disagree with what was signed.
    update keel.log_entry
       set status = case p_meaning_code
                        when 'PERFORM' then 'SUBMITTED'
                        when 'VERIFY'  then 'IN_REVIEW'
                        when 'REVIEW'  then 'IN_REVIEW'
                        when 'APPROVE' then 'APPROVED'
                        else status
                    end::keel.entry_status
     where id = p_entry_id;

    return row(s.id, 'SIGNED', null, null)::keel.sign_result;
end
$$;

-- ---------------------------------------------------------------------
-- Record a refused signature attempt.
-- ---------------------------------------------------------------------
create or replace function keel.deny_signature(
    p_entry_id uuid, p_signer uuid, p_meaning text,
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
        keel.current_tenant_id(), 'log_entry', p_entry_id, 'SIGN_DENIED',
        p_code, p_message,
        p_signer, coalesce(v_name, format('unknown user %s', p_signer)),
        nullif(current_setting('app.actor_role', true), ''),
        coalesce(nullif(current_setting('app.source', true), ''), 'UI'),
        jsonb_build_object('meaning', p_meaning, 'denyCode', p_code));

    return row(null::uuid, 'DENIED', p_code, p_message)::keel.sign_result;
end
$$;

-- ---------------------------------------------------------------------
-- Verification. A signature is STALE when the record it covers no longer
-- hashes to what was signed -- which, because values are immutable, can only
-- mean the record was altered outside the application.
-- ---------------------------------------------------------------------
create or replace function keel.signature_state(p_signature_id uuid)
returns text
language sql
stable
as $$
    select case
        when s.invalidated_at is not null then 'INVALIDATED'
        when s.content_hash <> keel.entry_content_hash(s.record_id) then 'STALE'
        else 'VALID'
    end
    from keel.signature s
    where s.id = p_signature_id
$$;

-- The human-readable manifestation required by 11.50: name, time, meaning,
-- and now also username, role and zone per the draft Annex 11 revision.
create or replace view keel.signature_manifestation as
select s.id                as signature_id,
       s.tenant_id,
       s.record_type,
       s.record_id,
       s.meaning_text      as meaning,
       s.signer_printed_name as signed_by,
       s.signer_username   as username,
       s.signer_role       as role,
       to_char(s.executed_at_utc at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') as executed_at_utc,
       s.utc_offset_min,
       s.tz_id,
       s.auth_method,
       array_length(s.components_presented, 1) as components,
       encode(s.content_hash, 'hex') as content_hash,
       keel.signature_state(s.id)    as state,
       s.invalidated_at,
       s.invalidated_reason
from keel.signature s;

grant select on keel.signature_manifestation to keel_app, keel_ai_readonly;
