#!/usr/bin/env bash
# Seed a disposable demonstration tenant. This is intentionally separate from
# deploy.sh: a real production deployment must never acquire public accounts
# or sample data simply because it starts.
set -eu

cd "$(dirname "$0")"

if [ "${CONFIRM_DEMO_SEED:-}" != "YES" ]; then
    echo "Refusing to add public demo accounts without explicit confirmation." >&2
    echo "For a temporary demo only, run: CONFIRM_DEMO_SEED=YES ./seed-demo.sh" >&2
    exit 2
fi

[ -f .env ] || { echo "Missing deploy/.env. Run deploy.sh setup first." >&2; exit 2; }

set -a
. ./.env
set +a

compose="docker compose -p keel"

# Do not pollute an installation that already contains a real tenant. A
# rerun against the same DEMO tenant is safe and restores the demo password.
tenant_count=$($compose exec -T db psql -U "$KEEL_DB_SUPERUSER" -d "$KEEL_DB_NAME" \
    -X -q -t -A -c "select count(*) from keel.tenant where code <> 'DEMO';")
if [ "$tenant_count" != "0" ]; then
    echo "Refusing: this database already contains a non-demo tenant." >&2
    echo "Do not add public demo accounts to a real production database." >&2
    exit 2
fi

$compose exec -T db psql -v ON_ERROR_STOP=1 -U "$KEEL_DB_SUPERUSER" -d "$KEEL_DB_NAME" <<'SQL'
begin;

-- Stable ids make this script safe to run again. The password hashes below
-- are for the intentionally public, temporary password keel-demo-2026.
select set_config('app.tenant_id', '00000000-0000-7000-8000-00000000000d', true);
select set_config('app.actor_id', '00000000-0000-7000-8000-0000000000f1', true);
select set_config('app.actor_printed_name', 'Demo Setup', true);

insert into keel.tenant (id, code, name, default_tz_id, created_by)
values ('00000000-0000-7000-8000-00000000000d', 'DEMO', 'Temporary Demo Plant', 'Asia/Kolkata',
        '00000000-0000-7000-8000-0000000000f1')
on conflict (id) do nothing;

insert into keel.app_user (id, tenant_id, username, printed_name, created_by,
                           identity_verified_at, identity_verified_by,
                           esig_policy_version, esig_policy_accepted_at)
values
 ('00000000-0000-7000-8000-de1200000002', '00000000-0000-7000-8000-00000000000d',
  'demo.operator', 'Nadia Operator', '00000000-0000-7000-8000-0000000000f1',
  now(), '00000000-0000-7000-8000-0000000000f1', 'v1', now()),
 ('00000000-0000-7000-8000-de1200000009', '00000000-0000-7000-8000-00000000000d',
  'demo.supervisor', 'Kavita Supervisor', '00000000-0000-7000-8000-0000000000f1',
  now(), '00000000-0000-7000-8000-0000000000f1', 'v1', now())
on conflict (id) do nothing;

select keel.set_user_password('00000000-0000-7000-8000-de1200000002'::uuid,
 'pbkdf2-sha256$600000$/yish90HPBVEjm7djbMyPg==$Z/7Jsl3HjDEk8bLLgeUbnzpijex2zgkZKth1+ybGhic=', false);
select keel.set_user_password('00000000-0000-7000-8000-de1200000009'::uuid,
 'pbkdf2-sha256$600000$DIBg8WBDAjWoHubDY68h8w==$BxG4bfizB07TYZX+wqmVL+MQq2L7jiraemGQqUb2oLU=', false);

insert into keel.role (id, tenant_id, code, name)
values
 ('00000000-0000-7000-8000-de120000000a', '00000000-0000-7000-8000-00000000000d', 'DEMO_OPERATOR', 'Demo operator'),
 ('00000000-0000-7000-8000-de120000000b', '00000000-0000-7000-8000-00000000000d', 'DEMO_SUPERVISOR', 'Demo supervisor')
on conflict (id) do nothing;

insert into keel.role_permission (role_id, permission_code)
select '00000000-0000-7000-8000-de120000000a', code from keel.permission
where code in ('console.access', 'console.capture', 'report.run', 'signature.perform',
               'signature.verify', 'template.author')
on conflict do nothing;

insert into keel.role_permission (role_id, permission_code)
select '00000000-0000-7000-8000-de120000000b', code from keel.permission
where code in ('console.access', 'console.capture', 'console.config', 'console.users',
               'console.roles', 'console.devices', 'report.run', 'entry.review',
               'entry.correct', 'entry.approve', 'signature.perform', 'signature.verify',
               'signature.review', 'signature.approve', 'export.inspection', 'audit.read',
               'template.author', 'template.review', 'template.approve', 'config.promote')
on conflict do nothing;

insert into keel.user_role (tenant_id, user_id, role_id, granted_by)
values
 ('00000000-0000-7000-8000-00000000000d', '00000000-0000-7000-8000-de1200000002', '00000000-0000-7000-8000-de120000000a', '00000000-0000-7000-8000-0000000000f1'),
 ('00000000-0000-7000-8000-00000000000d', '00000000-0000-7000-8000-de1200000009', '00000000-0000-7000-8000-de120000000b', '00000000-0000-7000-8000-0000000000f1')
on conflict do nothing;

insert into keel.asset (id, tenant_id, parent_id, level_role, asset_type, code, name, tz_id, criticality, created_by)
values
 ('00000000-0000-7000-8000-de1200000101', '00000000-0000-7000-8000-00000000000d', null, 'SITE', null, 'DEMO', 'Demo Works', 'Asia/Kolkata', null, '00000000-0000-7000-8000-0000000000f1'),
 ('00000000-0000-7000-8000-de1200000102', '00000000-0000-7000-8000-00000000000d', '00000000-0000-7000-8000-de1200000101', 'AREA', null, 'DEMO-OPS', 'Demo Operations', null, null, '00000000-0000-7000-8000-0000000000f1'),
 ('00000000-0000-7000-8000-de1200000003', '00000000-0000-7000-8000-00000000000d', '00000000-0000-7000-8000-de1200000102', 'WORK_UNIT', 'BOILER', 'DEMO-01', 'Demo Boiler 1', null, 'A', '00000000-0000-7000-8000-0000000000f1')
on conflict (id) do nothing;

insert into keel.uom (id, tenant_id, code, name, dimension, si_factor, si_offset)
values ('00000000-0000-7000-8000-de1200000201', '00000000-0000-7000-8000-00000000000d',
        'bar', 'bar', 'PRESSURE', 100000, 0)
on conflict (id) do nothing;

insert into keel.parameter_def (id, tenant_id, code, name, data_type, uom_id,
                                lsl, usl, alert_hi, action_hi, is_critical, created_by)
values ('00000000-0000-7000-8000-de1200000004', '00000000-0000-7000-8000-00000000000d',
        'steam_pressure', 'Main steam pressure', 'NUMERIC', '00000000-0000-7000-8000-de1200000201',
        0, 12, 9.5, 10.5, true, '00000000-0000-7000-8000-0000000000f1')
on conflict (id) do nothing;

insert into keel.template (id, tenant_id, code, name, category, frequency, created_by)
values ('00000000-0000-7000-8000-de1200000005', '00000000-0000-7000-8000-00000000000d',
        'demo-boiler-hourly', 'Demo Boiler Checklist', 'Operations', 'HOURLY', '00000000-0000-7000-8000-0000000000f1')
on conflict (id) do nothing;

insert into keel.template_version (id, tenant_id, template_id, version, created_by, source_hash)
values ('00000000-0000-7000-8000-de1200000006', '00000000-0000-7000-8000-00000000000d',
        '00000000-0000-7000-8000-de1200000005', 1, '00000000-0000-7000-8000-0000000000f1', sha256('temporary-demo'::bytea))
on conflict (id) do nothing;

do $$
begin
    if (select status from keel.template_version where id = '00000000-0000-7000-8000-de1200000006') = 'DRAFT' then
        insert into keel.section (id, tenant_id, template_version_id, ordinal, code, title)
        values ('00000000-0000-7000-8000-de1200000501', '00000000-0000-7000-8000-00000000000d',
                '00000000-0000-7000-8000-de1200000006', 1, 'readings', 'Readings');

        insert into keel.template_parameter (id, tenant_id, section_id, parameter_def_id, ordinal, required, help_text)
        values ('00000000-0000-7000-8000-de1200000008', '00000000-0000-7000-8000-00000000000d',
                '00000000-0000-7000-8000-de1200000501', '00000000-0000-7000-8000-de1200000004', 1, true,
                'Read the main boiler pressure gauge.');

        update keel.template_version set status = 'IN_REVIEW'
        where id = '00000000-0000-7000-8000-de1200000006';
        update keel.template_version set status = 'APPROVED', approved_by = '00000000-0000-7000-8000-de1200000009', approved_at = now()
        where id = '00000000-0000-7000-8000-de1200000006';
        perform keel.publish_template_version('00000000-0000-7000-8000-de1200000006'::uuid,
                                              '00000000-0000-7000-8000-de1200000009'::uuid,
                                              '2026-01-01T00:00:00Z');
    end if;
end $$;

insert into keel.template_assignment (tenant_id, template_id, asset_id, user_id, assigned_by)
values ('00000000-0000-7000-8000-00000000000d', '00000000-0000-7000-8000-de1200000005',
        '00000000-0000-7000-8000-de1200000003', '00000000-0000-7000-8000-de1200000002',
        '00000000-0000-7000-8000-de1200000002')
on conflict (tenant_id, template_id, asset_id, user_id) where revoked_at is null do nothing;

commit;
SQL

cat <<'EOF'

Temporary demo data is ready.
  demo.operator   / keel-demo-2026
  demo.supervisor / keel-demo-2026

This server is publicly accessible. Remove the demo database before real use.
EOF
