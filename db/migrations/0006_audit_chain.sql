-- =====================================================================
-- 0006  Append-only audit trail with a tamper-evident hash chain
-- =====================================================================
-- 21 CFR 11.10(e): secure, computer-generated, time-stamped audit trails
-- recording operator entries and actions that create, modify or delete
-- electronic records; record changes shall not obscure previously recorded
-- information. EU GMP Annex 11 cl.9 adds the reason for change. The 2025
-- draft Annex 11 revision states the audit trail cannot be disabled, not
-- even by an administrator -- so there is deliberately no configuration
-- flag to disable it. There is nothing to turn off.
--
-- ARCHITECTURE NOTE -- why the hash is not computed in the INSERT trigger.
-- Computing prev_hash inline would force every writer to read the previous
-- row's hash under a lock, serialising all audit writes per tenant. Instead
-- rows land unchained, and keel.chain_audit_events() walks them in seq order
-- assigning a DENSE chain_ordinal. Density is by construction, so gaps in
-- the bigserial (from rolled-back transactions) never look like tampering.
-- =====================================================================

\set ON_ERROR_STOP on

create table keel.audit_event (
    id                 uuid        primary key default uuidv7(),
    tenant_id          uuid        not null references keel.tenant(id),

    -- Assigned at insert. May contain gaps (rollbacks). Ordering only.
    seq                bigint      not null generated always as identity,
    -- Assigned by the chainer. Dense per tenant, no gaps, ever.
    chain_ordinal      bigint,

    -- What was touched
    entity             text        not null,
    entity_id          uuid        not null,
    entity_version     integer,
    field              text,
    action             text        not null check (action in (
                         'CREATE','MODIFY','DELETE','VOID','REOPEN',
                         'SIGN','UNSIGN','APPROVE','REJECT',
                         'EXPORT','PRINT','VIEW_RESTRICTED',
                         'AI_QUERY','CONFIG_CHANGE','LOGIN_FAILED','SIGN_DENIED')),
    old_val            jsonb,
    new_val            jsonb,

    -- Annex 11 cl.9: the reason for change shall be documented.
    reason_code        text,
    reason_text        text,

    -- Who. printed_name and role are denormalised so a 2027 record still
    -- renders 2027's name and role (11.50(a)(1); draft Annex 11 s13 also
    -- wants username and role in the manifestation).
    actor_id           uuid        not null,
    actor_printed_name text        not null,
    actor_username     text,
    actor_role         text,

    -- 11.10(h) device checks
    source             text        not null default 'UI',
    device_id          uuid,
    ip                 inet,
    app_version        text,
    signature_ref      uuid,

    -- Server-generated. clock_timestamp(), not now(): now() is the
    -- transaction start, which would make every event in a transaction
    -- share a timestamp and destroy intra-transaction ordering evidence.
    occurred_at_utc    timestamptz not null default clock_timestamp(),
    utc_offset_min     smallint    not null default 0,
    tz_id              text        not null default 'UTC',

    prev_hash          bytea,
    hash               bytea
);

select keel.apply_tenant_rls('audit_event');

create index on keel.audit_event (tenant_id, seq);
create unique index audit_event_chain_ordinal_uq
    on keel.audit_event (tenant_id, chain_ordinal) where chain_ordinal is not null;
create index on keel.audit_event (tenant_id, entity, entity_id, occurred_at_utc desc);
create index on keel.audit_event (tenant_id, actor_id, occurred_at_utc desc);
create index on keel.audit_event (tenant_id, occurred_at_utc desc);
-- Partial index for the chainer: only ever scans the unchained tail.
create index audit_event_unchained on keel.audit_event (tenant_id, seq)
    where chain_ordinal is null;

comment on table keel.audit_event is
  'Append-only. The application role holds INSERT and SELECT only; UPDATE is '
  'permitted solely to write the three chain columns exactly once, and DELETE '
  'is impossible. Retention must be >= the retention of the records it describes.';

-- ---------------------------------------------------------------------
-- Immutability. Two independent mechanisms, because one is a grant (which
-- an administrator could alter) and the other is a trigger (which would
-- itself be an audited schema change).
--
-- Content is compared via to_jsonb minus the chain columns, so the rule
-- survives future column additions without anyone remembering to update it.
-- ---------------------------------------------------------------------
create or replace function keel.audit_event_immutable()
returns trigger
language plpgsql
as $$
begin
    if tg_op = 'DELETE' then
        raise exception
            'Audit events are never deleted (21 CFR 11.10(e)).'
            using errcode = 'restrict_violation';
    end if;

    -- The chain columns are write-once: NULL -> value, never value -> value.
    if old.chain_ordinal is not null or old.hash is not null or old.prev_hash is not null then
        raise exception
            'Audit chain columns are write-once and have already been set for event %.',
            old.id
            using errcode = 'restrict_violation';
    end if;

    if (to_jsonb(new) - 'chain_ordinal' - 'prev_hash' - 'hash')
       is distinct from
       (to_jsonb(old) - 'chain_ordinal' - 'prev_hash' - 'hash') then
        raise exception
            'Audit event content is immutable; only the chain columns may be written (21 CFR 11.10(e)).'
            using errcode = 'restrict_violation';
    end if;

    return new;
end
$$;

create trigger audit_event_immutable
    before update or delete on keel.audit_event
    for each row execute function keel.audit_event_immutable();

-- The application may only append and read.
revoke update, delete on keel.audit_event from keel_app;
grant  select, insert on keel.audit_event to keel_app;
grant  select on keel.audit_event to keel_ai_readonly;

-- ---------------------------------------------------------------------
-- Digest input.
--
-- Explicit, field-by-field, with a record separator (U+001E) that cannot
-- occur unescaped in any of the rendered values. Deliberately NOT
-- "to_jsonb(row)::text": this rendering has to be reproducible byte-for-byte
-- by the standalone offline verifier that ships in the Inspection Export.
--
-- OPEN ITEM (build-order 3): old_val/new_val are rendered with jsonb::text,
-- which is deterministic within PostgreSQL but must be matched exactly by
-- the RFC 8785 (JCS) implementation in .NET/Dart. A conformance fixture
-- pinning this pairing is required before the external verifier can claim
-- independence. Until then, verification runs in-database.
-- ---------------------------------------------------------------------
create or replace function keel.audit_digest_input(e keel.audit_event)
returns bytea
language sql
immutable
as $$
    select convert_to(
        concat_ws(chr(30),
            e.id::text,
            e.tenant_id::text,
            e.entity,
            e.entity_id::text,
            coalesce(e.entity_version::text, ''),
            coalesce(e.field, ''),
            e.action,
            coalesce(e.old_val::text, ''),
            coalesce(e.new_val::text, ''),
            coalesce(e.reason_code, ''),
            coalesce(e.reason_text, ''),
            e.actor_id::text,
            e.actor_printed_name,
            coalesce(e.actor_username, ''),
            coalesce(e.actor_role, ''),
            e.source,
            coalesce(e.device_id::text, ''),
            coalesce(host(e.ip), ''),
            coalesce(e.app_version, ''),
            coalesce(e.signature_ref::text, ''),
            to_char(e.occurred_at_utc at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
            e.utc_offset_min::text,
            e.tz_id
        ), 'UTF8')
$$;

-- ---------------------------------------------------------------------
-- The chainer.
--
-- SECURITY DEFINER and owned by the migrator (a superuser), because it must
-- span every tenant to run as a single background job, and keel_app is
-- deliberately NOBYPASSRLS. It can only ever write the three chain columns:
-- the immutability trigger above still applies to it.
--
-- search_path is pinned to defeat function-name hijacking, which is the
-- standard hazard with SECURITY DEFINER.
-- ---------------------------------------------------------------------
create or replace function keel.chain_audit_events(p_batch_size integer default 5000)
returns table (tenant_id uuid, chained bigint, head_ordinal bigint)
language plpgsql
security definer
set search_path = keel, pg_catalog, pg_temp
as $$
declare
    t            record;
    -- %rowtype, not record: audit_digest_input() takes the composite type
    -- keel.audit_event, and a bare `record` cannot be cast to it.
    e            keel.audit_event%rowtype;
    v_prev_hash  bytea;
    v_ordinal    bigint;
    v_count      bigint;
begin
    for t in
        select distinct a.tenant_id as tid
        from keel.audit_event a
        where a.chain_ordinal is null
    loop
        -- Serialise chaining per tenant. Concurrent chainers are safe:
        -- the second one blocks here rather than interleaving ordinals.
        perform pg_advisory_xact_lock(
            hashtext('keel.audit_chain'), hashtext(t.tid::text));

        select a.chain_ordinal, a.hash
          into v_ordinal, v_prev_hash
          from keel.audit_event a
         where a.tenant_id = t.tid and a.chain_ordinal is not null
         order by a.chain_ordinal desc
         limit 1;

        v_ordinal   := coalesce(v_ordinal, 0);
        v_prev_hash := coalesce(v_prev_hash, '\x0000000000000000000000000000000000000000000000000000000000000000'::bytea);
        v_count     := 0;

        for e in
            select * from keel.audit_event a
             where a.tenant_id = t.tid and a.chain_ordinal is null
             order by a.seq
             limit p_batch_size
        loop
            v_ordinal := v_ordinal + 1;

            update keel.audit_event
               set chain_ordinal = v_ordinal,
                   prev_hash     = v_prev_hash,
                   -- sha256() is built into pg_catalog (PG11+). Deliberately
                   -- NOT pgcrypto's digest(): that lives in public, which the
                   -- pinned SECURITY DEFINER search_path excludes on purpose.
                   hash          = sha256(keel.audit_digest_input(e) || v_prev_hash)
             where id = e.id;

            select a.hash into v_prev_hash from keel.audit_event a where a.id = e.id;
            v_count := v_count + 1;
        end loop;

        if v_count > 0 then
            tenant_id    := t.tid;
            chained      := v_count;
            head_ordinal := v_ordinal;
            return next;
        end if;
    end loop;
end
$$;

revoke all on function keel.chain_audit_events(integer) from public;
grant execute on function keel.chain_audit_events(integer) to keel_app;

-- ---------------------------------------------------------------------
-- Verification. Recomputes the whole chain and reports the FIRST divergence.
-- Also detects ordinal gaps, which is how a deletion would show up.
-- ---------------------------------------------------------------------
create or replace function keel.verify_audit_chain(
    p_tenant_id uuid,
    p_from_ordinal bigint default 1,
    p_to_ordinal   bigint default null
)
returns table (
    ok             boolean,
    problem        text,
    at_ordinal     bigint,
    at_event_id    uuid,
    events_checked bigint
)
language plpgsql
security definer
set search_path = keel, pg_catalog, pg_temp
as $$
declare
    e           keel.audit_event%rowtype;
    v_prev      bytea := '\x0000000000000000000000000000000000000000000000000000000000000000'::bytea;
    v_expected  bigint := p_from_ordinal;
    v_checked   bigint := 0;
    v_computed  bytea;
begin
    -- Anchor to the real predecessor when starting mid-chain.
    if p_from_ordinal > 1 then
        select a.hash into v_prev
          from keel.audit_event a
         where a.tenant_id = p_tenant_id and a.chain_ordinal = p_from_ordinal - 1;
        if v_prev is null then
            ok := false; problem := 'predecessor of start ordinal is missing or unchained';
            at_ordinal := p_from_ordinal - 1; at_event_id := null; events_checked := 0;
            return next; return;
        end if;
    end if;

    for e in
        select * from keel.audit_event a
         where a.tenant_id = p_tenant_id
           and a.chain_ordinal is not null
           and a.chain_ordinal >= p_from_ordinal
           and (p_to_ordinal is null or a.chain_ordinal <= p_to_ordinal)
         order by a.chain_ordinal
    loop
        if e.chain_ordinal <> v_expected then
            ok := false;
            problem := format('ordinal gap: expected %s, found %s (an event is missing)',
                              v_expected, e.chain_ordinal);
            at_ordinal := v_expected; at_event_id := e.id; events_checked := v_checked;
            return next; return;
        end if;

        if e.prev_hash is distinct from v_prev then
            ok := false; problem := 'prev_hash does not match the preceding event';
            at_ordinal := e.chain_ordinal; at_event_id := e.id; events_checked := v_checked;
            return next; return;
        end if;

        v_computed := sha256(keel.audit_digest_input(e) || v_prev);
        if e.hash is distinct from v_computed then
            ok := false; problem := 'content hash mismatch: this event has been altered';
            at_ordinal := e.chain_ordinal; at_event_id := e.id; events_checked := v_checked;
            return next; return;
        end if;

        v_prev     := e.hash;
        v_expected := v_expected + 1;
        v_checked  := v_checked + 1;
    end loop;

    ok := true; problem := null; at_ordinal := null; at_event_id := null;
    events_checked := v_checked;
    return next;
end
$$;

revoke all on function keel.verify_audit_chain(uuid, bigint, bigint) from public;
grant execute on function keel.verify_audit_chain(uuid, bigint, bigint) to keel_app;

-- ---------------------------------------------------------------------
-- Checkpoints. Signed OUTSIDE the database (Ed25519, key in an HSM or key
-- vault) and written to WORM storage. A checkpoint is what lets an auditor
-- verify a quarter's records without trusting the database at all: the
-- signature was made by a key the database never held.
-- ---------------------------------------------------------------------
create table keel.audit_checkpoint (
    id            uuid        primary key default uuidv7(),
    tenant_id     uuid        not null references keel.tenant(id),
    from_ordinal  bigint      not null,
    to_ordinal    bigint      not null,
    event_count   bigint      not null,
    head_hash     bytea       not null,
    created_at    timestamptz not null default now(),
    -- Populated by the signing service; the DB never holds the private key.
    signature     bytea,
    signing_key_id text,
    signed_at     timestamptz,
    worm_uri      text,
    constraint audit_checkpoint_range_sane check (to_ordinal >= from_ordinal),
    constraint audit_checkpoint_signature_complete
        check ((signature is null) = (signed_at is null))
);

select keel.apply_tenant_rls('audit_checkpoint');
create index on keel.audit_checkpoint (tenant_id, to_ordinal desc);

create or replace function keel.audit_checkpoint_immutable()
returns trigger
language plpgsql
as $$
begin
    if tg_op = 'DELETE' then
        raise exception 'Audit checkpoints are never deleted.'
            using errcode = 'restrict_violation';
    end if;
    if old.signature is not null then
        raise exception 'Checkpoint % is already signed and cannot be modified.', old.id
            using errcode = 'restrict_violation';
    end if;
    if (to_jsonb(new) - 'signature' - 'signing_key_id' - 'signed_at' - 'worm_uri')
       is distinct from
       (to_jsonb(old) - 'signature' - 'signing_key_id' - 'signed_at' - 'worm_uri') then
        raise exception 'Checkpoint content is immutable.'
            using errcode = 'restrict_violation';
    end if;
    return new;
end
$$;

create trigger audit_checkpoint_immutable
    before update or delete on keel.audit_checkpoint
    for each row execute function keel.audit_checkpoint_immutable();

revoke delete on keel.audit_checkpoint from keel_app;

-- Cuts a checkpoint over everything chained since the last one.
create or replace function keel.cut_audit_checkpoint(p_tenant_id uuid)
returns keel.audit_checkpoint
language plpgsql
security definer
set search_path = keel, pg_catalog, pg_temp
as $$
declare
    v_from bigint;
    v_head record;
    v_row  keel.audit_checkpoint;
begin
    select coalesce(max(c.to_ordinal), 0) + 1 into v_from
      from keel.audit_checkpoint c where c.tenant_id = p_tenant_id;

    select a.chain_ordinal, a.hash into v_head
      from keel.audit_event a
     where a.tenant_id = p_tenant_id and a.chain_ordinal is not null
     order by a.chain_ordinal desc limit 1;

    if v_head is null or v_head.chain_ordinal < v_from then
        return null;   -- nothing new to checkpoint
    end if;

    insert into keel.audit_checkpoint
        (tenant_id, from_ordinal, to_ordinal, event_count, head_hash)
    values
        (p_tenant_id, v_from, v_head.chain_ordinal,
         v_head.chain_ordinal - v_from + 1, v_head.hash)
    returning * into v_row;

    return v_row;
end
$$;

revoke all on function keel.cut_audit_checkpoint(uuid) from public;
grant execute on function keel.cut_audit_checkpoint(uuid) to keel_app;
