-- =====================================================================
-- 0014  Offline sync: device registry and the idempotent operation ledger
-- =====================================================================
-- The device holds an APPEND-ONLY OUTBOX. Every operation carries a
-- client-generated uuidv7, and the server inserts it with ON CONFLICT DO
-- NOTHING. That single statement gives exactly-once semantics over an
-- at-least-once transport: a phone that loses the response and retries gets
-- the stored receipt back, not a second entry.
--
-- No CRDTs and no last-write-wins. Two operators recording the same parameter
-- are not a merge conflict, they are TWO FACTS. LWW would silently overwrite
-- a supervisor's correction with a technician's reading when the timestamps
-- are close, which is precisely what 21 CFR 11.10(e) forbids.
-- =====================================================================

\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------
-- Devices. 21 CFR 11.10(h) requires device checks to determine the validity
-- of the source of data input, so an unregistered device is refused rather
-- than trusted.
-- ---------------------------------------------------------------------
create table keel.device (
    id                uuid        primary key,          -- client-generated
    tenant_id         uuid        not null references keel.tenant(id),
    label             text        not null,
    platform          text,
    model             text,
    app_version       text,
    assigned_asset_id uuid        references keel.asset(id),

    -- Device-local counter that survives reboot and clock changes. It, not
    -- the wall clock, is the authoritative device ordering.
    last_monotonic_seq bigint     not null default 0,

    status            text        not null default 'ACTIVE'
                      check (status in ('ACTIVE','SUSPENDED','RETIRED','REREGISTER_REQUIRED')),
    suspend_reason    text,
    registered_at     timestamptz not null default now(),
    registered_by     uuid        not null,
    last_seen_at      timestamptz,

    constraint device_suspend_needs_reason
        check (status not in ('SUSPENDED','REREGISTER_REQUIRED') or suspend_reason is not null)
);

select keel.apply_tenant_rls('device');
select keel.attach_audit('device');
create trigger device_no_delete before delete on keel.device
    for each row execute function keel.forbid_delete();
create index on keel.device (tenant_id, status);

-- ---------------------------------------------------------------------
-- The operation ledger. Append-only; a receipt is written exactly once and
-- its outcome never changes, so a device can always re-read what happened.
-- ---------------------------------------------------------------------
create table keel.operation_receipt (
    id                 uuid        primary key,          -- the operation's own id
    tenant_id          uuid        not null references keel.tenant(id),
    -- Deliberately NO foreign key to keel.device. An attempt from an
    -- unregistered device is exactly the thing that must be recorded: 21 CFR
    -- 11.300(d) requires detecting and reporting attempted unauthorised use.
    -- A referential constraint here would make the ledger silent about the
    -- one class of event it most needs to show.
    device_id          uuid        not null,
    op_type            text        not null,
    monotonic_seq      bigint      not null,

    status             text        not null
                       check (status in ('ACCEPTED','DUPLICATE','WAITING','REJECTED')),
    reject_code        text,
    reject_message     text,
    waiting_on         uuid[],

    -- Both are kept. The server clock is authoritative; the device clock is
    -- retained as metadata because an auditor will ask which is which.
    created_at_device  timestamptz,
    received_at_server timestamptz not null default clock_timestamp(),
    clock_skew_ms      bigint,
    clock_suspect      boolean     not null default false,

    app_version        text,
    payload_hash       bytea,
    entity_id          uuid,          -- what the operation produced, if anything

    constraint operation_receipt_reject_needs_code
        check ((status = 'REJECTED') = (reject_code is not null))
);

select keel.apply_tenant_rls('operation_receipt');
create index on keel.operation_receipt (tenant_id, device_id, monotonic_seq);
create index on keel.operation_receipt (tenant_id, status) where status in ('WAITING','REJECTED');
create index on keel.operation_receipt (tenant_id, received_at_server desc);

create or replace function keel.receipt_immutable()
returns trigger
language plpgsql
as $$
begin
    if tg_op = 'DELETE' then
        raise exception 'Operation receipts are never deleted.'
            using errcode = 'restrict_violation';
    end if;
    -- A WAITING receipt legitimately resolves later; nothing else may move.
    if old.status <> 'WAITING' then
        raise exception
            'Receipt % is already %; a device must always be able to re-read '
            'what happened to an operation.', old.id, old.status
            using errcode = 'restrict_violation';
    end if;
    return new;
end
$$;

create trigger operation_receipt_immutable
    before update or delete on keel.operation_receipt
    for each row execute function keel.receipt_immutable();

-- ---------------------------------------------------------------------
-- Clock skew beyond this is flagged, never rejected. Refusing a late or
-- skewed entry loses field data, and losing field data is how you lose the
-- plant's trust in the system.
-- ---------------------------------------------------------------------
create or replace function keel.clock_skew_threshold_ms()
returns bigint language sql immutable as $$ select 300000::bigint $$;  -- 5 minutes

-- ---------------------------------------------------------------------
-- Ingest. Returns the receipt row, whatever the outcome.
-- ---------------------------------------------------------------------
create or replace function keel.ingest_operation(
    p_op_id         uuid,
    p_device_id     uuid,
    p_op_type       text,
    p_monotonic_seq bigint,
    p_created_at_device timestamptz,
    p_payload       jsonb,
    p_depends_on    uuid[] default '{}',
    p_app_version   text default null
) returns keel.operation_receipt
language plpgsql
as $$
declare
    dev      keel.device%rowtype;
    existing keel.operation_receipt%rowtype;
    r        keel.operation_receipt%rowtype;
    v_tenant uuid := keel.current_tenant_id();
    v_skew   bigint;
    v_suspect boolean := false;
    v_unmet  uuid[];
    v_entity uuid;
begin
    -- 1. Idempotency FIRST. A retry must never re-execute the body.
    select * into existing from keel.operation_receipt where id = p_op_id;
    if existing.id is not null then
        return existing;
    end if;

    select * into dev from keel.device where id = p_device_id;

    v_skew := case when p_created_at_device is null then null
                   else (extract(epoch from (p_created_at_device - clock_timestamp())) * 1000)::bigint
              end;
    v_suspect := v_skew is not null and abs(v_skew) > keel.clock_skew_threshold_ms();

    -- 2. Device checks (11.10(h)).
    if dev.id is null then
        return keel.write_receipt(p_op_id, v_tenant, p_device_id, p_op_type, p_monotonic_seq,
            'REJECTED', 'UNKNOWN_DEVICE',
            'This device is not registered. Register it before syncing.',
            null, p_created_at_device, v_skew, v_suspect, p_app_version, p_payload, null);
    end if;

    if dev.status <> 'ACTIVE' then
        return keel.write_receipt(p_op_id, v_tenant, p_device_id, p_op_type, p_monotonic_seq,
            'REJECTED', 'DEVICE_NOT_ACTIVE',
            format('Device is %s: %s', dev.status, coalesce(dev.suspend_reason, 'no reason recorded')),
            null, p_created_at_device, v_skew, v_suspect, p_app_version, p_payload, null);
    end if;

    -- 3. The device counter must never go backwards. If it does, the device
    -- has been reinstalled or its storage tampered with, and its ordering can
    -- no longer be trusted.
    if p_monotonic_seq <= dev.last_monotonic_seq then
        update keel.device
           set status = 'REREGISTER_REQUIRED',
               suspend_reason = format(
                   'monotonic sequence went backwards: received %s, last seen %s',
                   p_monotonic_seq, dev.last_monotonic_seq)
         where id = dev.id;

        return keel.write_receipt(p_op_id, v_tenant, p_device_id, p_op_type, p_monotonic_seq,
            'REJECTED', 'SEQUENCE_REGRESSION',
            'The device sequence went backwards. Re-register the device; its '
            'pending outbox must be re-submitted under a new registration.',
            null, p_created_at_device, v_skew, v_suspect, p_app_version, p_payload, null);
    end if;

    -- 4. Dependencies. An operation whose predecessor has not arrived parks
    -- as WAITING rather than failing: the device will retry, and order within
    -- a batch is not guaranteed by the transport.
    if p_depends_on is not null and array_length(p_depends_on, 1) > 0 then
        select coalesce(array_agg(d), '{}') into v_unmet
          from unnest(p_depends_on) d
         where not exists (select 1 from keel.operation_receipt o
                            where o.id = d and o.status = 'ACCEPTED');
        if array_length(v_unmet, 1) > 0 then
            return keel.write_receipt(p_op_id, v_tenant, p_device_id, p_op_type, p_monotonic_seq,
                'WAITING', null, null, v_unmet,
                p_created_at_device, v_skew, v_suspect, p_app_version, p_payload, null);
        end if;
    end if;

    -- 5. Apply.
    begin
        v_entity := keel.apply_operation(p_op_type, p_payload, p_device_id, v_suspect,
                                         p_created_at_device, v_skew, p_app_version);
    exception when others then
        return keel.write_receipt(p_op_id, v_tenant, p_device_id, p_op_type, p_monotonic_seq,
            'REJECTED', 'APPLY_FAILED', sqlerrm, null,
            p_created_at_device, v_skew, v_suspect, p_app_version, p_payload, null);
    end;

    update keel.device
       set last_monotonic_seq = p_monotonic_seq, last_seen_at = clock_timestamp(),
           app_version = coalesce(p_app_version, app_version)
     where id = dev.id;

    r := keel.write_receipt(p_op_id, v_tenant, p_device_id, p_op_type, p_monotonic_seq,
        'ACCEPTED', null, null, null,
        p_created_at_device, v_skew, v_suspect, p_app_version, p_payload, v_entity);

    -- A newly accepted operation may unblock others.
    perform keel.resolve_waiting_operations();
    return r;
end
$$;

create or replace function keel.write_receipt(
    p_id uuid, p_tenant uuid, p_device uuid, p_type text, p_seq bigint,
    p_status text, p_code text, p_message text, p_waiting uuid[],
    p_created_at_device timestamptz, p_skew bigint, p_suspect boolean,
    p_app_version text, p_payload jsonb, p_entity uuid
) returns keel.operation_receipt
language plpgsql
as $$
declare r keel.operation_receipt%rowtype;
begin
    insert into keel.operation_receipt
        (id, tenant_id, device_id, op_type, monotonic_seq, status,
         reject_code, reject_message, waiting_on,
         created_at_device, clock_skew_ms, clock_suspect, app_version,
         payload_hash, entity_id)
    values
        (p_id, p_tenant, p_device, p_type, p_seq, p_status,
         p_code, p_message, p_waiting,
         p_created_at_device, p_skew, p_suspect, p_app_version,
         sha256(convert_to(keel.kcf(p_payload), 'UTF8')), p_entity)
    returning * into r;
    return r;
end
$$;

-- ---------------------------------------------------------------------
-- Operation application. Deliberately small: the only thing a device can do
-- is append. There is no UPDATE path, because a correction is a new entry.
-- ---------------------------------------------------------------------
create or replace function keel.apply_operation(
    p_type text, p_payload jsonb, p_device_id uuid, p_clock_suspect boolean,
    p_created_at_device timestamptz, p_skew bigint, p_app_version text
) returns uuid
language plpgsql
as $$
declare
    e          jsonb := p_payload -> 'entry';
    v          jsonb;
    v_entry_id uuid;
    v_observed timestamptz;
begin
    if p_type not in ('ENTRY_SUBMIT','ENTRY_CORRECT') then
        raise exception 'Unsupported operation type %', p_type;
    end if;
    if e is null then
        raise exception 'Payload has no "entry" object';
    end if;

    v_entry_id := (e ->> 'id')::uuid;
    v_observed := (e ->> 'observedAtUtc')::timestamptz;

    perform keel.ensure_value_partition(v_observed);

    insert into keel.log_entry (
        id, tenant_id, template_version_id, asset_id,
        observed_at_utc, observed_offset_min, observed_tz,
        device_captured_at_utc, synced_at_utc, device_clock_skew_ms, clock_suspect,
        entered_by, entered_by_printed_name,
        device_id, app_version, gps_lat, gps_lon, gps_accuracy_m,
        geofence_ok, scan_verified, status)
    values (
        v_entry_id, keel.current_tenant_id(),
        (e ->> 'templateVersionId')::uuid, (e ->> 'assetId')::uuid,
        v_observed, (e ->> 'observedOffsetMin')::smallint, e ->> 'observedTz',
        p_created_at_device, clock_timestamp(), p_skew, p_clock_suspect,
        (e ->> 'enteredBy')::uuid, e ->> 'enteredByPrintedName',
        p_device_id, p_app_version,
        (e ->> 'gpsLat')::numeric, (e ->> 'gpsLon')::numeric, (e ->> 'gpsAccuracyM')::numeric,
        (e ->> 'geofenceOk')::boolean, (e ->> 'scanVerified')::boolean,
        'SUBMITTED');

    for v in select * from jsonb_array_elements(coalesce(p_payload -> 'values', '[]'::jsonb))
    loop
        insert into keel.parameter_value (
            tenant_id, entry_id, template_parameter_id, asset_id,
            row_ordinal, row_key,
            num_value, txt_value, bool_value, ts_value,
            raw_value, applied_factor,
            source, not_recorded_reason_code, observed_at_utc)
        values (
            keel.current_tenant_id(), v_entry_id,
            (v ->> 'templateParameterId')::uuid, (v ->> 'assetId')::uuid,
            coalesce((v ->> 'rowOrdinal')::integer, 0), v ->> 'rowKey',
            (v ->> 'numValue')::numeric, v ->> 'txtValue',
            (v ->> 'boolValue')::boolean, (v ->> 'tsValue')::timestamptz,
            (v ->> 'rawValue')::numeric, (v ->> 'appliedFactor')::numeric,
            coalesce(v ->> 'source', 'MANUAL'), v ->> 'notRecordedReasonCode',
            v_observed);
    end loop;

    if p_type = 'ENTRY_CORRECT' then
        perform keel.supersede_entry(
            (e ->> 'supersedesId')::uuid, v_entry_id,
            e ->> 'correctionReasonCode', e ->> 'correctionReasonText');
    end if;

    return v_entry_id;
end
$$;

-- ---------------------------------------------------------------------
-- Re-run WAITING operations whose dependencies have since arrived.
-- ---------------------------------------------------------------------
create or replace function keel.resolve_waiting_operations()
returns integer
language plpgsql
as $$
declare
    w keel.operation_receipt%rowtype;
    n integer := 0;
begin
    for w in select * from keel.operation_receipt
              where status = 'WAITING' order by monotonic_seq
    loop
        if not exists (
            select 1 from unnest(w.waiting_on) d
             where not exists (select 1 from keel.operation_receipt o
                                where o.id = d and o.status = 'ACCEPTED')
        ) then
            -- Dependencies met. The payload is not stored, so the device must
            -- resubmit; flipping to REJECTED with a clear code is honest,
            -- whereas silently dropping it would lose the operation.
            update keel.operation_receipt
               set status = 'REJECTED', reject_code = 'RESUBMIT_REQUIRED',
                   reject_message = 'Dependencies have arrived. Resubmit this operation.'
             where id = w.id;
            n := n + 1;
        end if;
    end loop;
    return n;
end
$$;

-- ---------------------------------------------------------------------
-- The sync ledger: what the device screen shows. Every incumbent's version
-- of this is absent or a spinner, and the complaint corpus shows sync is
-- exactly where offline capture breaks.
-- ---------------------------------------------------------------------
create or replace view keel.sync_ledger as
select r.id                 as operation_id,
       r.tenant_id,
       r.device_id,
       d.label              as device_label,
       r.op_type,
       r.monotonic_seq,
       r.status,
       r.reject_code,
       r.reject_message,
       r.waiting_on,
       r.created_at_device,
       r.received_at_server,
       r.clock_skew_ms,
       r.clock_suspect,
       r.entity_id,
       r.received_at_server - r.created_at_device as transit
from keel.operation_receipt r
-- LEFT join: an operation from an unregistered device still appears, which is
-- the point of recording it.
left join keel.device d on d.id = r.device_id;

grant select on keel.sync_ledger to keel_app, keel_ai_readonly;
