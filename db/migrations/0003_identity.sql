-- =====================================================================
-- 0003  Identity, RBAC, and the never-recycle guarantee
-- =====================================================================
-- 21 CFR 11.100(a): each electronic signature shall be unique to one
-- individual and shall not be reused by, or reassigned to, anyone else.
--
-- That is a database constraint, not a policy document. Implemented as:
--   * app_user rows are never deleted (deactivate only)
--   * username_reservation retains every username ever issued, forever,
--     even if a future migration were careless enough to delete a user
--   * a BEFORE DELETE trigger on app_user raises
--
-- 11.10(g) authority checks: enter / review / approve / reopen / void are
-- SEPARATE permissions. Signature authority is not implied by write access.
-- =====================================================================

\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------
-- Users
-- ---------------------------------------------------------------------
create table keel.app_user (
    id                       uuid        primary key default uuidv7(),
    tenant_id                uuid        not null references keel.tenant(id),
    username                 text        not null,
    employee_id              text,
    email                    text,
    phone                    text,

    -- Rendered onto every record this user touches. Names change; a record
    -- from 2027 must still print the name that was current in 2027, so the
    -- value is denormalised at write time onto the record, not joined.
    printed_name             text        not null,

    -- Authentication. Local password is the fallback; SSO is the norm.
    password_hash            text,
    password_set_at          timestamptz,
    password_must_change     boolean     not null default false,
    failed_login_count       smallint    not null default 0,
    locked_until             timestamptz,
    mfa_enrolled             boolean     not null default false,
    external_subject         text,       -- OIDC/SAML subject when federated

    -- 11.100(b): identity verified before an e-signature is assigned.
    identity_verified_at     timestamptz,
    identity_verified_by     uuid,
    identity_evidence_ref    text,

    -- 11.10(j): the user has accepted the e-signature accountability policy.
    esig_policy_version      text,
    esig_policy_accepted_at  timestamptz,

    status                   text        not null default 'ACTIVE'
                             check (status in ('INVITED','ACTIVE','SUSPENDED','DEACTIVATED')),
    created_at               timestamptz not null default now(),
    created_by               uuid,
    deactivated_at           timestamptz,
    deactivated_by           uuid,
    deactivation_reason      text,

    constraint app_user_username_per_tenant unique (tenant_id, username),
    constraint app_user_deactivation_needs_reason
        check ((deactivated_at is null) = (deactivation_reason is null)),
    constraint app_user_deactivated_status_agrees
        check ((status = 'DEACTIVATED') = (deactivated_at is not null))
);

select keel.apply_tenant_rls('app_user');
create index on keel.app_user (tenant_id, status);
create index on keel.app_user (tenant_id, external_subject) where external_subject is not null;

comment on column keel.app_user.printed_name is
  '21 CFR 11.50(a)(1). Denormalised onto every record at write time so historical '
  'records render with the name that was current when the action was performed.';

-- ---------------------------------------------------------------------
-- Username reservation: append-only, survives everything.
-- ---------------------------------------------------------------------
create table keel.username_reservation (
    tenant_id    uuid        not null references keel.tenant(id),
    username     text        not null,
    first_issued timestamptz not null default now(),
    issued_to    uuid        not null,
    primary key (tenant_id, username)
);

select keel.apply_tenant_rls('username_reservation');

create or replace function keel.reserve_username()
returns trigger
language plpgsql
as $$
begin
    insert into keel.username_reservation (tenant_id, username, issued_to)
    values (new.tenant_id, new.username, new.id)
    on conflict (tenant_id, username) do nothing;

    -- If the reservation exists but belongs to somebody else, this username
    -- has been used before by a different human. Refuse. 11.100(a).
    if exists (
        select 1 from keel.username_reservation r
        where r.tenant_id = new.tenant_id
          and r.username  = new.username
          and r.issued_to <> new.id
    ) then
        raise exception
            'Username % has previously been issued to a different individual and '
            'cannot be reused or reassigned (21 CFR 11.100(a)).', new.username
            using errcode = 'unique_violation';
    end if;

    return new;
end
$$;

create trigger app_user_reserve_username
    before insert or update of username on keel.app_user
    for each row execute function keel.reserve_username();

-- ---------------------------------------------------------------------
-- Users are never deleted.
-- ---------------------------------------------------------------------
create or replace function keel.forbid_delete()
returns trigger
language plpgsql
as $$
begin
    raise exception
        'Rows in % are never deleted. Deactivate instead (21 CFR 11.10(e)).',
        tg_table_name
        using errcode = 'restrict_violation';
end
$$;

create trigger app_user_no_delete
    before delete on keel.app_user
    for each row execute function keel.forbid_delete();

create trigger username_reservation_no_delete
    before delete on keel.username_reservation
    for each row execute function keel.forbid_delete();

-- ---------------------------------------------------------------------
-- RBAC. Permissions are fine-grained specifically so that "can enter data"
-- and "can approve data" are never the same grant (11.10(g)).
-- ---------------------------------------------------------------------
create table keel.role (
    id           uuid        primary key default uuidv7(),
    tenant_id    uuid        not null references keel.tenant(id),
    code         text        not null,
    name         text        not null,
    description  text,
    is_system    boolean     not null default false,
    created_at   timestamptz not null default now(),
    constraint role_code_per_tenant unique (tenant_id, code)
);
select keel.apply_tenant_rls('role');

create table keel.permission (
    code        text primary key,
    category    text not null,
    description text not null
);

insert into keel.permission (code, category, description) values
    ('entry.create',        'Data capture', 'Create and save log entries'),
    ('entry.submit',        'Data capture', 'Submit an entry for review'),
    ('entry.correct',       'Data capture', 'Supersede a submitted entry with a correction'),
    ('entry.review',        'Review',       'Review a submitted entry'),
    ('entry.approve',       'Review',       'Approve a reviewed entry'),
    ('entry.reject',        'Review',       'Reject a submitted or reviewed entry'),
    ('entry.reopen',        'Review',       'Reopen an approved entry for amendment'),
    ('entry.void',          'Review',       'Void an entry'),
    ('signature.perform',   'Signature',    'Sign with meaning: Performed By'),
    ('signature.verify',    'Signature',    'Sign with meaning: Verified By'),
    ('signature.review',    'Signature',    'Sign with meaning: Reviewed By'),
    ('signature.approve',   'Signature',    'Sign with meaning: Approved By'),
    ('signature.witness',   'Signature',    'Sign with meaning: Witnessed By'),
    ('handover.give',       'Handover',     'Sign a handover as outgoing'),
    ('handover.accept',     'Handover',     'Sign a handover as incoming'),
    ('handover.countersign','Handover',     'Countersign an elevated-risk handover'),
    ('template.author',     'Configuration','Create and edit template drafts'),
    ('template.review',     'Configuration','Review a template version'),
    ('template.approve',    'Configuration','Approve a template version and make it effective'),
    ('config.promote',      'Configuration','Promote configuration between environments'),
    ('audit.read',          'Audit',        'Read the audit trail'),
    ('audit.review',        'Audit',        'Perform and sign an audit trail review'),
    ('export.inspection',   'Export',       'Generate a full Inspection Export bundle'),
    ('report.run',          'Report',       'Run reports'),
    ('ai.query',            'AI',           'Use the natural-language assistant'),
    ('admin.users',         'Admin',        'Manage users and role assignments'),
    ('admin.assets',        'Admin',        'Manage the asset and location hierarchy');

create table keel.role_permission (
    role_id         uuid not null references keel.role(id) on delete cascade,
    permission_code text not null references keel.permission(code),
    primary key (role_id, permission_code)
);

create table keel.user_role (
    tenant_id   uuid        not null references keel.tenant(id),
    user_id     uuid        not null references keel.app_user(id),
    role_id     uuid        not null references keel.role(id),
    -- Grants may be scoped to a subtree of the asset hierarchy.
    scope_path  ltree,
    granted_at  timestamptz not null default now(),
    granted_by  uuid        not null,
    revoked_at  timestamptz,
    revoked_by  uuid,
    revoke_reason text,
    primary key (tenant_id, user_id, role_id, granted_at)
);
select keel.apply_tenant_rls('user_role');
create index on keel.user_role (tenant_id, user_id) where revoked_at is null;

grant select on keel.permission to keel_app, keel_ai_readonly;
