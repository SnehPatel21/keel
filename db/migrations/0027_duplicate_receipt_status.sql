-- =====================================================================
-- 0027  A replayed operation reports DUPLICATE
-- =====================================================================
-- DEFECT THIS FIXES, and how it was found:
--
-- keel.operation_receipt.status declares four values -- ACCEPTED, DUPLICATE,
-- WAITING, REJECTED -- and keel.ingest_operation() never emitted DUPLICATE.
-- On a replay it returned the STORED receipt verbatim, which says ACCEPTED,
-- so a device could not tell "applied just now" from "already there".
--
-- Nothing was broken by it: de-duplication worked, and scripts/api-e2e.ps1
-- confirms the server still holds 120 receipts after 240 submissions. What
-- was broken was the CONTRACT. The device's fake server -- the one the §C.8
-- matrix runs against -- modelled DUPLICATE because the protocol says so,
-- and the real server did not. The two disagreed, and only a run against the
-- real thing could show it. That is what a fake hides, and it is why
-- scripts/api-e2e.ps1 exists at all.
--
-- A status declared in a check constraint and never emitted is a lie in the
-- schema, so the server is corrected rather than the fake.
--
-- THE STORED ROW IS NOT CHANGED. Its status stays ACCEPTED, because that is
-- what happened to the operation, and a settled receipt is immutable (0014).
-- Only the value RETURNED to this submission says DUPLICATE, because that is
-- what happened to this submission. The two answer different questions and
-- both are true. It also means the dependency check below -- which looks for
-- ACCEPTED in the stored rows -- is untouched by this change.
--
-- This is otherwise a VERBATIM copy of 0014's function. It is repeated in
-- full rather than patched because `create or replace` takes a whole body,
-- and the definitive text of a function should be the migration that last
-- defined it.
-- =====================================================================

\set ON_ERROR_STOP on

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
        -- THE ONLY CHANGE FROM 0014. Reported as DUPLICATE, stored as
        -- whatever actually happened: the device needs to know it sent this
        -- twice, and the record needs to keep saying what became of it.
        -- A refusal or a parked operation keeps its own status, because
        -- "you sent this again" is less useful there than the reason.
        if existing.status = 'ACCEPTED' then
            existing.status := 'DUPLICATE';
        end if;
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

comment on function keel.ingest_operation is
  'Idempotent by operation id. A replay returns the stored receipt with its '
  'status reported as DUPLICATE -- the stored row keeps saying what actually '
  'happened, and the response says what happened to this submission.';
