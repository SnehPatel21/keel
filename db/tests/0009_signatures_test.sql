-- =====================================================================
-- Signature acceptance tests (build-order item 10 gate)
-- =====================================================================
-- THE GATE: a signature is bound to the exact content that was signed, and
-- tampering with that content makes the signature STALE rather than leaving
-- it silently attached to something else.
-- =====================================================================

\set ON_ERROR_STOP on
\set TENANT '''00000000-0000-7000-8000-00000000000a'''
\set ADMIN  '''00000000-0000-7000-8000-0000000000f1'''
\set APPROVER '''00000000-0000-7000-8000-0000000000f2'''
\set OPER   '''00000000-0000-7000-8000-000000009101'''
\set SUPER  '''00000000-0000-7000-8000-000000009102'''
\set NOAUTH '''00000000-0000-7000-8000-000000009103'''

do $$
begin
    if current_user <> 'keel_app' then
        raise exception 'Must run as keel_app, not %', current_user;
    end if;
end $$;

begin;
set local app.tenant_id = :TENANT;
set local app.actor_id  = :ADMIN;
set local app.actor_printed_name = 'Signature Test';

\echo ''
\echo '--- G0: users, roles, template, entry ---'
select keel.seed_default_uoms(:TENANT);

insert into keel.app_user (id, tenant_id, username, printed_name, created_by,
                           identity_verified_at, identity_verified_by,
                           esig_policy_version, esig_policy_accepted_at)
values (:OPER,  :TENANT, 'a.operator',   'Anjali Operator',  :ADMIN,
        now(), :ADMIN, 'v1', now()),
       (:SUPER, :TENANT, 's.incharge',   'Sanjay Incharge',  :ADMIN,
        now(), :ADMIN, 'v1', now()),
       (:NOAUTH,:TENANT, 'n.newstarter', 'Neha Newstarter',  :ADMIN,
        now(), :ADMIN, 'v1', now());

insert into keel.role (id, tenant_id, code, name)
values ('00000000-0000-7000-8000-00000000a501', :TENANT, 'OPERATOR', 'Operator'),
       ('00000000-0000-7000-8000-00000000a502', :TENANT, 'INCHARGE', 'Shift In-charge');

insert into keel.role_permission (role_id, permission_code) values
    ('00000000-0000-7000-8000-00000000a501', 'signature.perform'),
    ('00000000-0000-7000-8000-00000000a502', 'signature.verify'),
    ('00000000-0000-7000-8000-00000000a502', 'signature.approve');

insert into keel.user_role (tenant_id, user_id, role_id, granted_by) values
    (:TENANT, :OPER,  '00000000-0000-7000-8000-00000000a501', :ADMIN),
    (:TENANT, :SUPER, '00000000-0000-7000-8000-00000000a502', :ADMIN);

insert into keel.asset (id, tenant_id, level_role, code, name, tz_id, created_by)
values ('00000000-0000-7000-8000-00000000f501', :TENANT, 'WORK_UNIT', 'SIG-BLR', 'Boiler',
        'Asia/Kolkata', :ADMIN);
insert into keel.parameter_def (id, tenant_id, code, name, data_type, created_by)
values ('00000000-0000-7000-8000-00000000b501', :TENANT, 'sig_pressure', 'Pressure', 'NUMERIC', :ADMIN);
insert into keel.template (id, tenant_id, code, name, created_by)
values ('00000000-0000-7000-8000-00000000c501', :TENANT, 'sig-round', 'Sig Round', :ADMIN);
insert into keel.template_version (id, tenant_id, template_id, version, created_by, source_hash)
values ('00000000-0000-7000-8000-00000000d501', :TENANT,
        '00000000-0000-7000-8000-00000000c501', 1, :ADMIN, sha256('x'::bytea));
insert into keel.section (id, tenant_id, template_version_id, ordinal, code, title)
values ('00000000-0000-7000-8000-00000000e501', :TENANT,
        '00000000-0000-7000-8000-00000000d501', 1, 'main', 'Main');
insert into keel.template_parameter (id, tenant_id, section_id, parameter_def_id, ordinal)
values ('00000000-0000-7000-8000-00000000a601', :TENANT,
        '00000000-0000-7000-8000-00000000e501',
        '00000000-0000-7000-8000-00000000b501', 1);
update keel.template_version set status='IN_REVIEW' where id='00000000-0000-7000-8000-00000000d501';
update keel.template_version set status='APPROVED', approved_by=:APPROVER, approved_at=now()
 where id='00000000-0000-7000-8000-00000000d501';
select keel.publish_template_version('00000000-0000-7000-8000-00000000d501', :APPROVER,
                                     '2026-01-01T00:00:00Z');

select keel.ensure_value_partition('2026-05-10T06:00:00Z');
insert into keel.log_entry (id, tenant_id, template_version_id, asset_id,
                            observed_at_utc, observed_offset_min, observed_tz,
                            entered_by, entered_by_printed_name)
values ('01900000-0000-7000-8000-00000000c501', :TENANT,
        '00000000-0000-7000-8000-00000000d501', '00000000-0000-7000-8000-00000000f501',
        '2026-05-10T06:00:00Z', 330, 'Asia/Kolkata', :OPER, 'Anjali Operator');
insert into keel.parameter_value (tenant_id, entry_id, template_parameter_id, num_value, observed_at_utc)
values (:TENANT, '01900000-0000-7000-8000-00000000c501',
        '00000000-0000-7000-8000-00000000a601', 7.2, '2026-05-10T06:00:00Z');

do $$ begin raise notice 'PASS G0: fixture built'; end $$;

\echo ''
\echo '--- G1: signing requires the SIGNATURE permission, not write access ---'
do $$
declare r keel.sign_result;
begin
    -- A refusal RETURNS rather than raising. If it raised, plpgsql would roll
    -- back the SIGN_DENIED audit row along with it - see G2, which is the
    -- test that found this.
    r := keel.sign_entry('01900000-0000-7000-8000-00000000c501',
        '00000000-0000-7000-8000-000000009103', 'PERFORM', 'PASSWORD',
        array['userid','password']);
    if r.status <> 'DENIED' or r.deny_code <> 'NOT_AUTHORISED' then
        raise exception 'FAIL G1: got % / %', r.status, r.deny_code;
    end if;
    if r.signature_id is not null then raise exception 'FAIL G1: a signature was created'; end if;
    raise notice 'PASS G1: refused as % - authority is a separate grant (11.10(g))', r.deny_code;
end $$;

\echo ''
\echo '--- G2: THE DENIAL SURVIVES - it is recorded, not silently dropped (11.300(d)) ---'
do $$
declare n int;
begin
    select count(*) into n from keel.audit_event
     where action = 'SIGN_DENIED' and entity_id = '01900000-0000-7000-8000-00000000c501';
    if n < 1 then raise exception 'FAIL G2: the denial left no trace'; end if;
    raise notice 'PASS G2: % denied attempt(s) durably in the audit trail', n;
end $$;

\echo ''
\echo '--- G3: two identification components are required (11.200(a)(1)) ---'
do $$
begin
    insert into keel.signature (tenant_id, record_type, record_id, content_hash,
        signer_user_id, signer_printed_name, meaning_code, meaning_text,
        auth_method, components_presented)
    -- Literal, not :TENANT: psql does not interpolate variables inside a
    -- dollar-quoted block.
    values ('00000000-0000-7000-8000-00000000000a', 'log_entry',
        '01900000-0000-7000-8000-00000000c501',
        sha256('x'::bytea), '00000000-0000-7000-8000-000000009101', 'Anjali Operator',
        'PERFORM', 'Performed By', 'PASSWORD', array['password']);
    raise exception 'FAIL G3: a single-component signature was accepted';
exception
    when check_violation then
        raise notice 'PASS G3: one component rejected outside a continuous session';
end $$;

\echo ''
\echo '--- G4: sign as Performed By ---'
do $$
declare r keel.sign_result; s keel.signature%rowtype; st text;
begin
    r := keel.sign_entry('01900000-0000-7000-8000-00000000c501',
        '00000000-0000-7000-8000-000000009101', 'PERFORM', 'PASSWORD',
        array['userid','password']);
    if r.status <> 'SIGNED' then raise exception 'FAIL G4: % / %', r.status, r.deny_message; end if;

    select * into s from keel.signature where id = r.signature_id;
    if s.meaning_text <> 'Performed By' then raise exception 'FAIL G4: meaning'; end if;
    if s.signer_printed_name <> 'Anjali Operator' then raise exception 'FAIL G4: printed name'; end if;
    if s.tz_id <> 'Asia/Kolkata' then raise exception 'FAIL G4: tz not captured'; end if;

    select status into st from keel.log_entry where id = '01900000-0000-7000-8000-00000000c501';
    if st <> 'SUBMITTED' then raise exception 'FAIL G4: workflow at % not SUBMITTED', st; end if;

    if keel.signature_state(s.id) <> 'VALID' then raise exception 'FAIL G4: not VALID'; end if;
    raise notice 'PASS G4: "%" by % at % (%), entry now %',
        s.meaning_text, s.signer_printed_name, s.executed_at_utc, s.tz_id, st;
end $$;

\echo ''
\echo '--- G5: the performer cannot also verify (Annex 11 cl.6) ---'
do $$
declare r keel.sign_result;
begin
    -- The operator holds signature.perform but not signature.verify, so
    -- authority is refused first. Both refusals are correct and both are
    -- recorded; assert on either.
    r := keel.sign_entry('01900000-0000-7000-8000-00000000c501',
        '00000000-0000-7000-8000-000000009101', 'VERIFY', 'PASSWORD',
        array['userid','password']);
    if r.status <> 'DENIED' then raise exception 'FAIL G5: self-verification allowed'; end if;
    if r.deny_code not in ('NOT_AUTHORISED','SELF_VERIFICATION') then
        raise exception 'FAIL G5: refused for the wrong reason: %', r.deny_code;
    end if;
    raise notice 'PASS G5: the performer cannot verify their own work (%)', r.deny_code;
end $$;

\echo ''
\echo '--- G6: a distinct person verifies, and the workflow advances ---'
do $$
declare r keel.sign_result; st text; who text;
begin
    r := keel.sign_entry('01900000-0000-7000-8000-00000000c501',
        '00000000-0000-7000-8000-000000009102', 'VERIFY', 'MFA_TOTP',
        array['userid','totp']);
    if r.status <> 'SIGNED' then raise exception 'FAIL G6: % / %', r.status, r.deny_message; end if;
    select signer_printed_name into who from keel.signature where id = r.signature_id;
    select status into st from keel.log_entry where id = '01900000-0000-7000-8000-00000000c501';
    if st <> 'IN_REVIEW' then raise exception 'FAIL G6: status %', st; end if;
    raise notice 'PASS G6: verified by %, entry now %', who, st;
end $$;

\echo ''
\echo '--- G7: the same meaning cannot be signed twice ---'
do $$
declare r keel.sign_result;
begin
    r := keel.sign_entry('01900000-0000-7000-8000-00000000c501',
        '00000000-0000-7000-8000-000000009102', 'VERIFY', 'PASSWORD',
        array['userid','password']);
    if r.status <> 'DENIED' or r.deny_code <> 'ALREADY_SIGNED' then
        raise exception 'FAIL G7: got % / %', r.status, r.deny_code;
    end if;
    raise notice 'PASS G7: duplicate signature meaning refused';
end $$;

\echo ''
\echo '--- G8: THE GATE - changing what the signature covers makes it STALE ---'
do $$
declare sid uuid; before text; after text;
begin
    select id into sid from keel.signature
     where record_id = '01900000-0000-7000-8000-00000000c501' and meaning_code = 'PERFORM';
    before := keel.signature_state(sid);
    if before <> 'VALID' then raise exception 'FAIL G8: precondition, state %', before; end if;

    -- Attaching a photo AFTER the signature changes what the record contains.
    -- The signer attested to a record without it, so the signature must no
    -- longer read as covering this one. 21 CFR 11.70: a signature must not be
    -- transferable to a different record by ordinary means, and quietly
    -- gaining content is exactly such a transfer.
    insert into keel.attachment (tenant_id, entry_id, content_hash, status,
                                 uploaded_at, created_by)
    values ('00000000-0000-7000-8000-00000000000a',
            '01900000-0000-7000-8000-00000000c501', sha256('late-photo'::bytea),
            'PRESENT', now(), '00000000-0000-7000-8000-000000009101');

    after := keel.signature_state(sid);
    if after <> 'STALE' then
        raise exception 'FAIL G8: the covered content changed and the signature still reads %', after;
    end if;
    raise notice 'PASS G8: signature went % -> % when content appeared beneath it', before, after;

    delete from keel.attachment
     where entry_id = '01900000-0000-7000-8000-00000000c501'
       and content_hash = sha256('late-photo'::bytea);
    if keel.signature_state(sid) <> 'VALID' then
        raise exception 'FAIL G8: did not return to VALID once the content was removed';
    end if;
    raise notice 'PASS G8b: and back to VALID - the hash tracks the content, not a flag';
end $$;

\echo ''
\echo '--- G9: signatures are immutable and never deleted ---'
do $$
declare sid uuid;
begin
    select id into sid from keel.signature
     where record_id = '01900000-0000-7000-8000-00000000c501' and meaning_code = 'PERFORM';
    begin
        update keel.signature set meaning_text = 'Glanced At' where id = sid;
        raise exception 'FAIL G9a: a signature was rewritten';
    exception when restrict_violation then
        raise notice 'PASS G9a: signature content is immutable';
    end;
    begin
        delete from keel.signature where id = sid;
        raise exception 'FAIL G9b: a signature was deleted';
    exception when restrict_violation then
        raise notice 'PASS G9b: signatures are never deleted';
    end;
end $$;

\echo ''
\echo '--- G10: pending attachments block signing ---'
insert into keel.log_entry (id, tenant_id, template_version_id, asset_id,
                            observed_at_utc, observed_offset_min, observed_tz,
                            entered_by, entered_by_printed_name)
values ('01900000-0000-7000-8000-00000000c502', :TENANT,
        '00000000-0000-7000-8000-00000000d501', '00000000-0000-7000-8000-00000000f501',
        '2026-05-10T07:00:00Z', 330, 'Asia/Kolkata', :OPER, 'Anjali Operator');
insert into keel.parameter_value (tenant_id, entry_id, template_parameter_id, num_value, observed_at_utc)
values (:TENANT, '01900000-0000-7000-8000-00000000c502',
        '00000000-0000-7000-8000-00000000a601', 5.5, '2026-05-10T07:00:00Z');
insert into keel.attachment (tenant_id, entry_id, content_hash, status, created_by)
values (:TENANT, '01900000-0000-7000-8000-00000000c502', sha256('photo'::bytea), 'PENDING', :OPER);

do $$
declare r keel.sign_result;
begin
    r := keel.sign_entry('01900000-0000-7000-8000-00000000c502',
        '00000000-0000-7000-8000-000000009101', 'PERFORM', 'PASSWORD',
        array['userid','password']);
    if r.status <> 'DENIED' or r.deny_code <> 'ATTACHMENTS_PENDING' then
        raise exception 'FAIL G10: got % / %', r.status, r.deny_code;
    end if;
    raise notice 'PASS G10: cannot sign for content the server does not yet hold';
end $$;

update keel.attachment set status = 'PRESENT', uploaded_at = now()
 where entry_id = '01900000-0000-7000-8000-00000000c502';
do $$
declare r keel.sign_result;
begin
    r := keel.sign_entry('01900000-0000-7000-8000-00000000c502',
        '00000000-0000-7000-8000-000000009101', 'PERFORM', 'PASSWORD',
        array['userid','password']);
    if r.status <> 'SIGNED' then raise exception 'FAIL G10b: % / %', r.status, r.deny_message; end if;
    raise notice 'PASS G10b: signable once the attachment arrived';
end $$;

\echo ''
\echo '--- G11: an unverified identity cannot sign (11.100(b)) ---'
insert into keel.app_user (id, tenant_id, username, printed_name, created_by,
                           esig_policy_version, esig_policy_accepted_at)
values ('00000000-0000-7000-8000-000000009104', :TENANT, 'u.unverified', 'Unverified User',
        :ADMIN, 'v1', now());
insert into keel.user_role (tenant_id, user_id, role_id, granted_by)
values (:TENANT, '00000000-0000-7000-8000-000000009104',
        '00000000-0000-7000-8000-00000000a501', :ADMIN);
do $$
declare r keel.sign_result;
begin
    r := keel.sign_entry('01900000-0000-7000-8000-00000000c501',
        '00000000-0000-7000-8000-000000009104', 'APPROVE', 'PASSWORD',
        array['userid','password']);
    if r.status <> 'DENIED' or r.deny_code <> 'IDENTITY_NOT_VERIFIED' then
        raise exception 'FAIL G11: got % / %', r.status, r.deny_code;
    end if;
    raise notice 'PASS G11: identity must be verified before a signature is assigned';
end $$;

\echo ''
\echo '--- G12: the manifestation carries everything 11.50 requires ---'
do $$
declare m record;
begin
    select * into m from keel.signature_manifestation
     where record_id = '01900000-0000-7000-8000-00000000c501' and meaning = 'Performed By';
    if m.signed_by is null or m.meaning is null or m.executed_at_utc is null then
        raise exception 'FAIL G12: name, meaning or time missing';
    end if;
    if m.username is null or m.tz_id is null then
        raise exception 'FAIL G12: username or time zone missing (draft Annex 11 s13)';
    end if;
    if m.state <> 'VALID' then raise exception 'FAIL G12: state %', m.state; end if;
    raise notice 'PASS G12: "%" by % (%) at % %, % components, state %',
        m.meaning, m.signed_by, m.username, m.executed_at_utc, m.tz_id, m.components, m.state;
end $$;

rollback;

\echo ''
\echo '=== SIGNATURE TESTS PASSED ==='
