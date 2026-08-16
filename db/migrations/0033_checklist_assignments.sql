-- =====================================================================
-- 0033  Plain-language checklist scheduling and individual assignments
-- =====================================================================
\set ON_ERROR_STOP on

alter table keel.template
    add column frequency text not null default 'DAILY'
    check (frequency in ('HOURLY','DAILY','WEEKLY','MONTHLY'));

comment on column keel.template.frequency is
    'The normal working frequency shown to people. It is a planning label, not a schedule engine.';

create table keel.template_assignment (
    id          uuid        primary key default uuidv7(),
    tenant_id   uuid        not null references keel.tenant(id),
    template_id uuid        not null references keel.template(id),
    asset_id    uuid        not null references keel.asset(id),
    user_id     uuid        not null references keel.app_user(id),
    assigned_at timestamptz not null default now(),
    assigned_by uuid        not null references keel.app_user(id),
    revoked_at  timestamptz,
    revoked_by  uuid references keel.app_user(id),
    revoke_reason text,
    constraint template_assignment_revocation_complete
        check ((revoked_at is null) = (revoked_by is null))
);
select keel.apply_tenant_rls('template_assignment');
select keel.attach_audit('template_assignment');
create trigger template_assignment_no_delete before delete on keel.template_assignment
    for each row execute function keel.forbid_delete();
create unique index template_assignment_one_active
    on keel.template_assignment (tenant_id, template_id, asset_id, user_id)
    where revoked_at is null;
create index on keel.template_assignment (tenant_id, user_id)
    where revoked_at is null;

comment on table keel.template_assignment is
    'An explicit person, equipment and checklist assignment. Revocation preserves who was assigned when.';