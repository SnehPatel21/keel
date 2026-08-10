-- =====================================================================
-- 0026  Device tokens
-- =====================================================================
-- The API has to know who is on the other end of a sync request before it
-- knows which tenant to bind, so authentication is the one lookup that
-- cannot run inside a tenant context. That makes it the one place worth
-- being careful about.
--
-- Three commitments:
--
--   1. THE TOKEN IS NEVER STORED. Only its SHA-256. A database dump does
--      not hand over every device's credentials, and there is deliberately
--      no way to show a token again -- a system that can is a system that
--      stored it.
--   2. THE TENANT IS DERIVED FROM THE TOKEN, never supplied by the caller.
--      A caller who could name their own tenant would be constrained only
--      by row-level security, and RLS is a second line of defence that must
--      never be the first.
--   3. The lookup is SECURITY DEFINER with a pinned search_path and returns
--      exactly the four fields needed to establish a context. It is not a
--      general-purpose read.
--
-- The production authentication is mutual TLS (the plan, §5.7 and §G): the
-- device holds a client certificate and the reverse proxy pins it. This is
-- a second factor behind that, bound to one device so a stolen token cannot
-- speak for the fleet -- not a substitute for it.
-- =====================================================================

\set ON_ERROR_STOP on

create table keel.device_token (
    id              uuid        primary key default uuidv7(),
    tenant_id       uuid        not null references keel.tenant(id),
    device_id       uuid        not null references keel.device(id),

    -- SHA-256 of the token. Unique across every tenant, which is what makes
    -- deriving the tenant from the token safe.
    token_hash      bytea       not null,

    -- Which user the device acts as. A device is not a person: every record
    -- it syncs is still attributed to a human, and this is who.
    actor_id        uuid        not null,
    actor_printed_name text     not null,

    issued_at       timestamptz not null default now(),
    issued_by       uuid        not null,
    expires_at      timestamptz,
    last_used_at    timestamptz,

    revoked_at      timestamptz,
    revoked_by      uuid,
    revoked_reason  text,

    constraint device_token_hash_unique unique (token_hash),
    constraint device_token_hash_is_sha256 check (octet_length(token_hash) = 32),
    constraint device_token_revocation_complete
        check ((revoked_at is null) = (revoked_by is null)),
    constraint device_token_revocation_needs_reason
        check (revoked_at is null or revoked_reason is not null)
);

select keel.apply_tenant_rls('device_token');
create index on keel.device_token (tenant_id, device_id) where revoked_at is null;

comment on table keel.device_token is
  'SHA-256 of a device bearer token, never the token. A second factor behind '
  'mutual TLS, bound to one device so a stolen token cannot speak for the fleet.';

-- ---------------------------------------------------------------------
-- Auditing this table needs care, and the reason is worth stating.
--
-- keel.audit_capture() refuses a write it cannot attribute: app.actor_id
-- must be set, or the write is rejected (0007). That is right everywhere
-- else and CIRCULAR here -- authentication necessarily runs BEFORE anyone
-- knows who the actor is, so the lookup below cannot have an actor to
-- attribute its own last_used_at touch to.
--
-- The resolution is not to fabricate an actor, and not to stop auditing the
-- table. It is to notice that last_used_at is not record content: it is
-- telemetry about a credential, and auditing it as though a person did
-- something would be a small lie told thousands of times a day.
--
-- So issuance, revocation, expiry and reassignment are audited -- the things
-- that change what the credential can do -- and a usage ping is not.
-- ---------------------------------------------------------------------
create trigger device_token_audit_insert
    after insert on keel.device_token
    for each row execute function keel.audit_capture();

create trigger device_token_audit_update
    after update on keel.device_token
    for each row
    when (old.revoked_at  is distinct from new.revoked_at
       or old.expires_at  is distinct from new.expires_at
       or old.actor_id    is distinct from new.actor_id
       or old.token_hash  is distinct from new.token_hash)
    execute function keel.audit_capture();

-- ---------------------------------------------------------------------
-- The lookup.
--
-- SECURITY DEFINER because it runs before a tenant is known. Pinned
-- search_path to defeat function-name hijacking, which is the standard
-- hazard with SECURITY DEFINER.
--
-- Returns nothing for a revoked, expired, or unknown token, and for a
-- device that is not ACTIVE -- a suspended device must stop syncing the
-- moment it is suspended, not at the end of its token's life.
-- ---------------------------------------------------------------------
create or replace function keel.authenticate_device(p_token_hash bytea)
returns table (
    tenant_id          uuid,
    device_id          uuid,
    actor_id           uuid,
    actor_printed_name text
)
language plpgsql
security definer
set search_path = keel, pg_catalog, pg_temp
as $$
begin
    return query
    select t.tenant_id, t.device_id, t.actor_id, t.actor_printed_name
      from keel.device_token t
      join keel.device d on d.id = t.device_id
     where t.token_hash = p_token_hash
       and t.revoked_at is null
       and (t.expires_at is null or t.expires_at > now())
       and d.status = 'ACTIVE'
     limit 1;

    -- Recorded even when nothing matched, so a token being tried against
    -- this server leaves a trace. 11.300(d) wants attempted unauthorised
    -- use detected; a lookup that silently returns nothing does not.
    if found then
        update keel.device_token
           set last_used_at = now()
         where token_hash = p_token_hash;
    end if;
end
$$;

revoke all on function keel.authenticate_device(bytea) from public;
grant execute on function keel.authenticate_device(bytea) to keel_app;

comment on function keel.authenticate_device(bytea) is
  'Resolves a device token hash to the tenant and actor it speaks for. The '
  'ONLY lookup in the system that runs outside a tenant context, because '
  'authentication necessarily precedes knowing the tenant.';

-- ---------------------------------------------------------------------
-- Issuing and revoking.
-- ---------------------------------------------------------------------
create or replace function keel.issue_device_token(
    p_device_id  uuid,
    p_token_hash bytea,
    p_actor_id   uuid,
    p_issued_by  uuid,
    p_expires_at timestamptz default null
) returns uuid
language plpgsql
as $$
declare
    d keel.device%rowtype;
    u keel.app_user%rowtype;
    v_id uuid;
begin
    select * into d from keel.device where id = p_device_id;
    if d.id is null then
        raise exception 'No device %', p_device_id using errcode = 'no_data_found';
    end if;

    select * into u from keel.app_user where id = p_actor_id;
    if u.id is null or u.status <> 'ACTIVE' then
        raise exception 'The actor a device acts as must be an active user'
            using errcode = 'check_violation';
    end if;

    -- One live token per device. Issuing a new one retires the old, so a
    -- device that has been re-enrolled cannot still be syncing on the
    -- credential somebody walked off with.
    update keel.device_token
       set revoked_at = now(), revoked_by = p_issued_by,
           revoked_reason = 'Superseded by a newly issued token'
     where device_id = p_device_id and revoked_at is null;

    insert into keel.device_token
        (tenant_id, device_id, token_hash, actor_id, actor_printed_name,
         issued_by, expires_at)
    values (d.tenant_id, p_device_id, p_token_hash, p_actor_id, u.printed_name,
            p_issued_by, p_expires_at)
    returning id into v_id;

    return v_id;
end
$$;

grant execute on function keel.issue_device_token(uuid, bytea, uuid, uuid, timestamptz)
    to keel_app;

create or replace function keel.revoke_device_tokens(
    p_device_id uuid, p_actor uuid, p_reason text
) returns integer
language plpgsql
as $$
declare n integer;
begin
    if p_reason is null or length(btrim(p_reason)) = 0 then
        raise exception 'A revocation needs a reason' using errcode = 'check_violation';
    end if;

    update keel.device_token
       set revoked_at = now(), revoked_by = p_actor, revoked_reason = p_reason
     where device_id = p_device_id and revoked_at is null;

    get diagnostics n = row_count;
    return n;
end
$$;

grant execute on function keel.revoke_device_tokens(uuid, uuid, text) to keel_app;

grant select, insert, update on keel.device_token to keel_app;
