-- =====================================================================
-- Shift handover acceptance tests (build-order item 11 gate)
-- =====================================================================
-- THE GATE: a handover is a TWO-SIGNATURE EXCHANGE, and the incoming
-- operator cannot assume responsibility until every item has been
-- cross-checked individually. A single blanket signature is not a
-- cross-check (HSE OTO 96 003, element 3).
-- =====================================================================

\set ON_ERROR_STOP on
\set TENANT '''00000000-0000-7000-8000-00000000000a'''
\set ADMIN  '''00000000-0000-7000-8000-0000000000f1'''
\set OUT_OP '''00000000-0000-7000-8000-00000000a801'''
\set IN_OP  '''00000000-0000-7000-8000-00000000a802'''

do $$
begin
    if current_user <> 'keel_app' then
        raise exception 'Must run as keel_app, not %', current_user;
    end if;
end $$;

begin;
set local app.tenant_id = :TENANT;
set local app.actor_id  = :ADMIN;
set local app.actor_printed_name = 'Handover Test';

\echo ''
\echo '--- H0: a plant, two crews, two consecutive shifts ---'
insert into keel.asset (id, tenant_id, level_role, code, name, tz_id, created_by)
values ('00000000-0000-7000-8000-00000000f801', :TENANT, 'AREA', 'HO-AREA', 'Handover Area',
        'Asia/Kolkata', :ADMIN);

insert into keel.app_user (id, tenant_id, username, printed_name, created_by,
                           identity_verified_at, identity_verified_by,
                           esig_policy_version, esig_policy_accepted_at)
values (:OUT_OP, :TENANT, 'o.outgoing', 'Ravi Outgoing', :ADMIN, now(), :ADMIN, 'v1', now()),
       (:IN_OP,  :TENANT, 'i.incoming', 'Meera Incoming', :ADMIN, now(), :ADMIN, 'v1', now());

insert into keel.role (id, tenant_id, code, name)
values ('00000000-0000-7000-8000-00000000a811', :TENANT, 'SHIFT_CREW', 'Shift Crew');
insert into keel.role_permission (role_id, permission_code) values
    ('00000000-0000-7000-8000-00000000a811', 'handover.give'),
    ('00000000-0000-7000-8000-00000000a811', 'handover.accept');
insert into keel.user_role (tenant_id, user_id, role_id, granted_by) values
    (:TENANT, :OUT_OP, '00000000-0000-7000-8000-00000000a811', :ADMIN),
    (:TENANT, :IN_OP,  '00000000-0000-7000-8000-00000000a811', :ADMIN);

insert into keel.schedule_pattern (id, tenant_id, code, name, tz_id, created_by)
values ('00000000-0000-7000-8000-00000000a821', :TENANT, 'ho-3x8', 'Handover 3x8',
        'Asia/Kolkata', :ADMIN);
insert into keel.shift_definition (tenant_id, schedule_pattern_id, ordinal, code, start_local, duration)
values (:TENANT, '00000000-0000-7000-8000-00000000a821', 1, 'A', '06:00', interval '8 hours'),
       (:TENANT, '00000000-0000-7000-8000-00000000a821', 2, 'B', '14:00', interval '8 hours');

select keel.materialise_shifts('00000000-0000-7000-8000-00000000a821',
                               '00000000-0000-7000-8000-00000000f801',
                               '2026-07-01', '2026-07-01');

-- A published template and a reading that breaches, so auto-composition has
-- genuine facts to pull rather than an empty shift.
select keel.seed_default_uoms(:TENANT);
insert into keel.parameter_def (id, tenant_id, code, name, data_type, lsl, usl, alert_hi, created_by)
values ('00000000-0000-7000-8000-00000000b821', :TENANT, 'ho_pressure', 'Pressure', 'NUMERIC',
        0, 12, 9.5, :ADMIN);
insert into keel.template (id, tenant_id, code, name, created_by)
values ('00000000-0000-7000-8000-00000000c821', :TENANT, 'ho-round-tpl', 'Handover Round', :ADMIN);
insert into keel.template_version (id, tenant_id, template_id, version, created_by, source_hash)
values ('00000000-0000-7000-8000-00000000d821', :TENANT,
        '00000000-0000-7000-8000-00000000c821', 1, :ADMIN, sha256('ho'::bytea));
insert into keel.section (id, tenant_id, template_version_id, ordinal, code, title)
values ('00000000-0000-7000-8000-00000000e821', :TENANT,
        '00000000-0000-7000-8000-00000000d821', 1, 'main', 'Main');
insert into keel.template_parameter (id, tenant_id, section_id, parameter_def_id, ordinal)
values ('00000000-0000-7000-8000-00000000a831', :TENANT,
        '00000000-0000-7000-8000-00000000e821',
        '00000000-0000-7000-8000-00000000b821', 1);
update keel.template_version set status='IN_REVIEW' where id='00000000-0000-7000-8000-00000000d821';
update keel.template_version set status='APPROVED',
       approved_by='00000000-0000-7000-8000-0000000000f2', approved_at=now()
 where id='00000000-0000-7000-8000-00000000d821';
select keel.publish_template_version('00000000-0000-7000-8000-00000000d821',
                                     '00000000-0000-7000-8000-0000000000f2',
                                     '2026-01-01T00:00:00Z');

-- A reading taken during shift A that is over the alert limit.
select keel.ensure_value_partition('2026-07-01T07:00:00Z');
insert into keel.log_entry (id, tenant_id, template_version_id, asset_id,
                            observed_at_utc, observed_offset_min, observed_tz,
                            entered_by, entered_by_printed_name, status)
values ('01900000-0000-7000-8000-00000000e801', :TENANT,
        '00000000-0000-7000-8000-00000000d821', '00000000-0000-7000-8000-00000000f801',
        '2026-07-01T07:00:00Z', 330, 'Asia/Kolkata', :OUT_OP, 'Ravi Outgoing', 'SUBMITTED');
insert into keel.parameter_value (tenant_id, entry_id, template_parameter_id, num_value, observed_at_utc)
values (:TENANT, '01900000-0000-7000-8000-00000000e801',
        '00000000-0000-7000-8000-00000000a831', 10.4, '2026-07-01T07:00:00Z');

do $$ begin raise notice 'PASS H0: two shifts materialised, two crews, one breaching reading'; end $$;

\echo ''
\echo '--- H1: open a handover between the two shifts ---'
insert into keel.handover (id, tenant_id, from_shift_instance_id, to_shift_instance_id,
                           scope_asset_id, method, prepared_started_at)
select '00000000-0000-7000-8000-00000000b801', :TENANT,
       (select id from keel.shift_instance where shift_code='A' and local_date='2026-07-01'),
       (select id from keel.shift_instance where shift_code='B' and local_date='2026-07-01'),
       '00000000-0000-7000-8000-00000000f801', 'FACE_TO_FACE',
       now() - interval '40 minutes';
do $$ begin raise notice 'PASS H1: handover opened in DRAFT, preparation clock running'; end $$;

\echo ''
\echo '--- H2: auto-composition pulls structured facts in ---'
insert into keel.round_schedule (id, tenant_id, code, name, template_id, scope_asset_id,
                                 offsets_into_shift, created_by)
values ('00000000-0000-7000-8000-00000000b811', :TENANT, 'ho-round', 'Handover Round',
        '00000000-0000-7000-8000-00000000c821', '00000000-0000-7000-8000-00000000f801',
        array[interval '0', interval '4 hours'], :ADMIN);

select keel.materialise_rounds(
    (select id from keel.shift_instance where shift_code='A' and local_date='2026-07-01'));
select keel.flag_missed_rounds('2026-12-01T00:00:00Z');

do $$
declare n int;
begin
    n := keel.compose_handover('00000000-0000-7000-8000-00000000b801');
    if n < 2 then raise exception 'FAIL H2: composed only % item(s)', n; end if;
    raise notice 'PASS H2: % fact(s) composed automatically - the operator writes judgement, not inventory', n;
end $$;

\echo ''
\echo '--- H3: an AUTO item cannot be deleted, only marked N/A with a reason ---'
do $$
declare iid uuid;
begin
    select id into iid from keel.handover_item
     where handover_id = '00000000-0000-7000-8000-00000000b801' and source = 'AUTO' limit 1;
    begin
        delete from keel.handover_item where id = iid;
        raise exception 'FAIL H3: an AUTO item was deleted out of the log';
    exception when restrict_violation then
        raise notice 'PASS H3: AUTO items cannot leave the log silently';
    end;
end $$;

\echo ''
\echo '--- H4: cross-checking cannot begin before the outgoing signature ---'
do $$
declare iid uuid;
begin
    select id into iid from keel.handover_item
     where handover_id = '00000000-0000-7000-8000-00000000b801' limit 1;
    perform keel.acknowledge_handover_item(iid, '00000000-0000-7000-8000-00000000a802');
    raise exception 'FAIL H4: items were acknowledged before responsibility was transferred';
exception
    when check_violation then
        raise notice 'PASS H4: element 3 follows element 2, not the other way round';
end $$;

\echo ''
\echo '--- H5: a CRITICAL open item blocks the handover ---'
insert into keel.handover_item (tenant_id, handover_id, source, category, title, priority)
values (:TENANT, '00000000-0000-7000-8000-00000000b801', 'MANUAL', 'DEVIATION',
        'Relief valve lifting intermittently', 'CRITICAL');
do $$
declare r keel.sign_result;
begin
    r := keel.hand_over('00000000-0000-7000-8000-00000000b801',
                        '00000000-0000-7000-8000-00000000a801', 'PASSWORD',
                        array['userid','password']);
    if r.status <> 'DENIED' or r.deny_code <> 'BLOCKING_EXCEPTION' then
        raise exception 'FAIL H5: got % / %', r.status, r.deny_code;
    end if;
    raise notice 'PASS H5: blocked - %', r.deny_message;
end $$;

update keel.handover_item
   set closed_at = now(), closed_by = :OUT_OP, close_reason = 'Valve reseated, work order raised'
 where handover_id = '00000000-0000-7000-8000-00000000b801' and priority = 'CRITICAL';

\echo ''
\echo '--- H6: outgoing signs "Responsibility Transferred" ---'
do $$
declare r keel.sign_result; st text;
begin
    r := keel.hand_over('00000000-0000-7000-8000-00000000b801',
                        '00000000-0000-7000-8000-00000000a801', 'PASSWORD',
                        array['userid','password']);
    if r.status <> 'SIGNED' then raise exception 'FAIL H6: % / %', r.status, r.deny_message; end if;
    select status into st from keel.handover where id = '00000000-0000-7000-8000-00000000b801';
    if st <> 'HANDED_OVER' then raise exception 'FAIL H6: status %', st; end if;
    raise notice 'PASS H6: signed, handover now %', st;
end $$;

\echo ''
\echo '--- H7: THE GATE - incoming cannot accept with items uncross-checked ---'
do $$
declare r keel.sign_result;
begin
    r := keel.accept_handover('00000000-0000-7000-8000-00000000b801',
                              '00000000-0000-7000-8000-00000000a802', 'PASSWORD',
                              array['userid','password']);
    if r.status <> 'DENIED' or r.deny_code <> 'ITEMS_UNACKNOWLEDGED' then
        raise exception 'FAIL H7: a blanket signature was accepted (% / %)', r.status, r.deny_code;
    end if;
    raise notice 'PASS H7: refused - %', r.deny_message;
end $$;

\echo ''
\echo '--- H8: the same person cannot hand over to themselves ---'
do $$
declare r keel.sign_result; iid uuid;
begin
    for iid in select id from keel.handover_item
                where handover_id = '00000000-0000-7000-8000-00000000b801'
                  and requires_ack and acknowledged_at is null and na_reason is null loop
        perform keel.acknowledge_handover_item(iid, '00000000-0000-7000-8000-00000000a802',
                                               'checked on walkround');
    end loop;

    r := keel.accept_handover('00000000-0000-7000-8000-00000000b801',
                              '00000000-0000-7000-8000-00000000a801', 'PASSWORD',
                              array['userid','password']);
    if r.status <> 'DENIED' or r.deny_code <> 'SAME_PERSON' then
        raise exception 'FAIL H8: got % / %', r.status, r.deny_code;
    end if;
    raise notice 'PASS H8: a handover is an exchange between two people';
end $$;

\echo ''
\echo '--- H9: incoming accepts once every item has been cross-checked ---'
do $$
declare r keel.sign_result; st text;
begin
    r := keel.accept_handover('00000000-0000-7000-8000-00000000b801',
                              '00000000-0000-7000-8000-00000000a802', 'PASSWORD',
                              array['userid','password']);
    if r.status <> 'SIGNED' then raise exception 'FAIL H9: % / %', r.status, r.deny_message; end if;
    select status into st from keel.handover where id = '00000000-0000-7000-8000-00000000b801';
    if st <> 'ACCEPTED' then raise exception 'FAIL H9: status %', st; end if;
    raise notice 'PASS H9: responsibility assumed, handover %', st;
end $$;

\echo ''
\echo '--- H10: both signatures carry their meaning, per person ---'
do $$
declare g record; a record;
begin
    select * into g from keel.signature_manifestation
     where record_id = '00000000-0000-7000-8000-00000000b801' and meaning = 'Responsibility Transferred';
    select * into a from keel.signature_manifestation
     where record_id = '00000000-0000-7000-8000-00000000b801' and meaning = 'Responsibility Assumed';
    if g.signed_by is null or a.signed_by is null then
        raise exception 'FAIL H10: a side of the exchange is missing';
    end if;
    if g.signed_by = a.signed_by then raise exception 'FAIL H10: same signer both sides'; end if;
    raise notice 'PASS H10: "%" by %, "%" by %', g.meaning, g.signed_by, a.meaning, a.signed_by;
end $$;

\echo ''
\echo '--- H11: an unclosed item carries forward with its age incremented ---'
select keel.materialise_shifts('00000000-0000-7000-8000-00000000a821',
                               '00000000-0000-7000-8000-00000000f801',
                               '2026-07-02', '2026-07-02');
insert into keel.handover (id, tenant_id, from_shift_instance_id, to_shift_instance_id,
                           scope_asset_id, prepared_started_at)
select '00000000-0000-7000-8000-00000000b802', :TENANT,
       (select id from keel.shift_instance where shift_code='B' and local_date='2026-07-01'),
       (select id from keel.shift_instance where shift_code='A' and local_date='2026-07-02'),
       '00000000-0000-7000-8000-00000000f801', now() - interval '30 minutes';

do $$
declare carried int; maxage int;
begin
    perform keel.compose_handover('00000000-0000-7000-8000-00000000b802');
    select count(*), coalesce(max(age_shifts), 0) into carried, maxage
      from keel.handover_item
     where handover_id = '00000000-0000-7000-8000-00000000b802' and source = 'CARRIED';
    if carried < 1 then raise exception 'FAIL H11: nothing carried forward'; end if;
    if maxage < 1 then raise exception 'FAIL H11: age not incremented'; end if;
    raise notice 'PASS H11: % item(s) carried forward, oldest now % shift(s) old', carried, maxage;
end $$;

\echo ''
\echo '--- H12: Handover Health reports what a safety manager would ask for ---'
do $$
declare hh record;
begin
    select * into hh from keel.handover_health
     where handover_id = '00000000-0000-7000-8000-00000000b801';
    if not hh.dual_signed then raise exception 'FAIL H12: not reported as dual-signed'; end if;
    if hh.prep_minutes is null then raise exception 'FAIL H12: preparation time not measured'; end if;
    if hh.prep_too_short then raise exception 'FAIL H12: 40 minutes flagged as too short'; end if;
    raise notice 'PASS H12: dual-signed=%, prep=% min, items=% (% carried), oldest carry=% shifts',
        hh.dual_signed, hh.prep_minutes, hh.items, hh.items_carried, hh.oldest_carry_shifts;
end $$;

\echo ''
\echo '--- H13: a handover "prepared" in under five minutes is flagged ---'
do $$
declare flagged boolean;
begin
    update keel.handover
       set prepared_started_at = finalised_at - interval '90 seconds'
     where id = '00000000-0000-7000-8000-00000000b801';
    select prep_too_short into flagged from keel.handover_health
     where handover_id = '00000000-0000-7000-8000-00000000b801';
    if not flagged then raise exception 'FAIL H13: 90 seconds not flagged'; end if;
    raise notice 'PASS H13: 1.5 minutes flagged - a handover that fast was not prepared';
end $$;

rollback;

\echo ''
\echo '=== SHIFT HANDOVER TESTS PASSED ==='
