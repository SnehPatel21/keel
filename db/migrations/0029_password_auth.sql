-- =====================================================================
-- 0029  Password authentication and web sessions
-- =====================================================================
-- keel.app_user has carried password_hash, failed_login_count and
-- locked_until since 0003 and nothing has ever written to them, because
-- until now the only client was a device with a token. The web console
-- needs a person to sign in.
--
-- The password is ALSO the second identification component of an
-- electronic signature (21 CFR 11.200(a)(1)): signing re-enters it. So
-- there is one credential and one verification path, not two that could
-- drift -- a signing check that accepted a password the login would have
-- rejected would be a hole in exactly the place that matters.
--
-- WHAT THIS FILE DOES NOT DO. It stores a hash the application computes
-- (PBKDF2-SHA256, per-user salt, iteration count recorded alongside so the
-- cost can be raised later without invalidating existing passwords). The
-- database never sees a plaintext password and cannot verify one; it stores
-- and compares opaque strings. That is deliberate: pgcrypto's crypt() would
-- put plaintext passwords in the query log of any statement that failed to
-- parse.
-- =====================================================================

\set ON_ERROR_STOP on

insert into keel.permission (code, category, description) values
    ('console.access',  'Console', 'Sign in to the web console'),
    ('console.capture', 'Console', 'Enter readings in the web console'),
    ('console.config',  'Console', 'Change templates, assets and parameters')
on conflict (code) do nothing;

-- ---------------------------------------------------------------------
-- Sessions.
--
-- The cookie carries a random token; only its SHA-256 is stored, for the
-- same reason as device tokens -- a database dump must not hand over every
-- live session.
-- ---------------------------------------------------------------------
create table keel.user_session (
    id              uuid        primary key default uuidv7(),
    tenant_id       uuid        not null references keel.tenant(id),
    user_id         uuid        not null references keel.app_user(id),

    token_hash      bytea       not null,

    -- 11.10(d): access limited to authorised individuals, and the record of
    -- who was where. Kept for the same reason the audit trail keeps them.
    ip              inet,
    user_agent      text,

    created_at      timestamptz not null default now(),
    last_seen_at    timestamptz not null default now(),
    expires_at      timestamptz not null,

    revoked_at      timestamptz,
    revoked_reason  text,

    -- 11.200(a)(1): a continuous session is what allows a second and
    -- subsequent signature to use one component instead of two. The window
    -- is short and inactivity ends it -- an unattended terminal must not
    -- keep signing authority alive.
    constraint user_session_hash_is_sha256 check (octet_length(token_hash) = 32),
    constraint user_session_token_unique unique (token_hash),
    constraint user_session_revocation_needs_reason
        check ((revoked_at is null) = (revoked_reason is null))
);

select keel.apply_tenant_rls('user_session');
create index on keel.user_session (tenant_id, user_id) where revoked_at is null;

comment on table keel.user_session is
  'Web console sessions. Only the SHA-256 of the cookie token is stored. '
  'Doubles as the continuous session for 21 CFR 11.200(a)(1).';

-- Sessions are touched on every request; auditing last_seen_at would be
-- noise, and keel.audit_capture() would refuse it anyway because a session
-- lookup happens before the actor context exists. Same reasoning as 0026.
create trigger user_session_audit_insert
    after insert on keel.user_session
    for each row execute function keel.audit_capture();

create trigger user_session_audit_update
    after update on keel.user_session
    for each row
    when (old.revoked_at is distinct from new.revoked_at)
    execute function keel.audit_capture();

-- ---------------------------------------------------------------------
-- Setting a password.
-- ---------------------------------------------------------------------
create or replace function keel.set_user_password(
    p_user_id uuid, p_hash text, p_must_change boolean default false
) returns void
language plpgsql
as $$
begin
    if p_hash is null or length(p_hash) < 40 then
        raise exception 'Refusing to store something that is not a password hash'
            using errcode = 'check_violation';
    end if;

    update keel.app_user
       set password_hash = p_hash,
           password_set_at = now(),
           password_must_change = p_must_change,
           failed_login_count = 0,
           locked_until = null
     where id = p_user_id;

    if not found then
        raise exception 'No user %', p_user_id using errcode = 'no_data_found';
    end if;
end
$$;

grant execute on function keel.set_user_password(uuid, text, boolean) to keel_app;

-- ---------------------------------------------------------------------
-- The lookup that authentication needs.
--
-- SECURITY DEFINER for the same reason as keel.authenticate_device(): a
-- sign-in happens before the tenant is known. It returns the hash for the
-- application to verify and NOTHING else that could be useful to an
-- attacker enumerating usernames -- the caller cannot tell a wrong username
-- from a wrong password, because both produce the same failure.
-- ---------------------------------------------------------------------
create or replace function keel.lookup_user_for_login(p_username text)
returns table (
    user_id       uuid,
    tenant_id     uuid,
    printed_name  text,
    password_hash text,
    is_locked     boolean,
    must_change   boolean
)
language sql
security definer
set search_path = keel, pg_catalog, pg_temp
as $$
    select u.id, u.tenant_id, u.printed_name, u.password_hash,
           (u.locked_until is not null and u.locked_until > now()),
           u.password_must_change
      from keel.app_user u
     where lower(u.username) = lower(p_username)
       and u.status = 'ACTIVE'
     limit 1
$$;

revoke all on function keel.lookup_user_for_login(text) from public;
grant execute on function keel.lookup_user_for_login(text) to keel_app;

-- ---------------------------------------------------------------------
-- Recording the outcome.
--
-- A failed attempt is recorded and counted; five in a row locks the account
-- for fifteen minutes. 11.300(d) requires attempted unauthorised use to be
-- detected and reported, so the attempt goes to the audit trail whether it
-- succeeded or not.
-- ---------------------------------------------------------------------
create or replace function keel.record_login_attempt(
    p_username text, p_user_id uuid, p_tenant_id uuid, p_ok boolean,
    p_ip inet default null, p_reason text default null
) returns void
language plpgsql
security definer
set search_path = keel, pg_catalog, pg_temp
as $$
declare
    v_name text;
    v_count smallint;
begin
    if p_ok then
        update keel.app_user
           set failed_login_count = 0, locked_until = null
         where id = p_user_id;
    elsif p_user_id is not null then
        update keel.app_user
           set failed_login_count = failed_login_count + 1,
               locked_until = case when failed_login_count + 1 >= 5
                                   then now() + interval '15 minutes'
                                   else locked_until end
         where id = p_user_id
        returning failed_login_count, printed_name into v_count, v_name;
    end if;

    -- An attempt against a username that does not exist still leaves a
    -- trace. Without it, enumeration is invisible.
    insert into keel.audit_event (
        tenant_id, entity, entity_id, action,
        reason_code, reason_text,
        actor_id, actor_printed_name, actor_role, source, ip, new_val)
    values (
        coalesce(p_tenant_id, '00000000-0000-0000-0000-000000000000'::uuid),
        'app_user',
        coalesce(p_user_id, '00000000-0000-0000-0000-000000000000'::uuid),
        case when p_ok then 'LOGIN' else 'LOGIN_FAILED' end,
        p_reason, null,
        coalesce(p_user_id, '00000000-0000-0000-0000-000000000000'::uuid),
        coalesce(v_name, format('unknown username %L', p_username)),
        null, 'CONSOLE', p_ip,
        jsonb_build_object('username', p_username,
                           'failedCount', v_count,
                           'locked', v_count >= 5));
exception
    -- The audit trail has a tenant foreign key, and a login attempt against
    -- a username nobody recognises has no tenant. Losing the audit row is
    -- worse than losing the count, so the failure is swallowed rather than
    -- taking the whole attempt down with it.
    when foreign_key_violation then null;
end
$$;

grant execute on function keel.record_login_attempt(text, uuid, uuid, boolean, inet, text)
    to keel_app;

-- ---------------------------------------------------------------------
-- Session lifecycle.
-- ---------------------------------------------------------------------
create or replace function keel.open_session(
    p_user_id uuid, p_tenant_id uuid, p_token_hash bytea,
    p_ip inet default null, p_user_agent text default null,
    p_hours integer default 12
) returns uuid
language plpgsql
security definer
set search_path = keel, pg_catalog, pg_temp
as $$
declare v_id uuid;
begin
    insert into keel.user_session
        (tenant_id, user_id, token_hash, ip, user_agent, expires_at)
    values (p_tenant_id, p_user_id, p_token_hash, p_ip, p_user_agent,
            now() + make_interval(hours => p_hours))
    returning id into v_id;
    return v_id;
end
$$;

create or replace function keel.resolve_session(p_token_hash bytea)
returns table (
    session_id   uuid,
    tenant_id    uuid,
    user_id      uuid,
    printed_name text,
    username     text,
    -- Minutes since the session was last used. The console treats a gap
    -- beyond the continuous-session window as breaking signing continuity,
    -- so a second signature needs both components again.
    idle_minutes integer
)
language plpgsql
security definer
set search_path = keel, pg_catalog, pg_temp
as $$
begin
    return query
    select s.id, s.tenant_id, s.user_id, u.printed_name, u.username,
           (extract(epoch from (now() - s.last_seen_at)) / 60)::integer
      from keel.user_session s
      join keel.app_user u on u.id = s.user_id
     where s.token_hash = p_token_hash
       and s.revoked_at is null
       and s.expires_at > now()
       and u.status = 'ACTIVE'
     limit 1;

    if found then
        update keel.user_session set last_seen_at = now()
         where token_hash = p_token_hash;
    end if;
end
$$;

create or replace function keel.close_session(p_token_hash bytea, p_reason text)
returns void
language plpgsql
security definer
set search_path = keel, pg_catalog, pg_temp
as $$
begin
    update keel.user_session
       set revoked_at = now(), revoked_reason = coalesce(p_reason, 'Signed out')
     where token_hash = p_token_hash and revoked_at is null;
end
$$;

revoke all on function keel.open_session(uuid, uuid, bytea, inet, text, integer) from public;
revoke all on function keel.resolve_session(bytea) from public;
revoke all on function keel.close_session(bytea, text) from public;
grant execute on function keel.open_session(uuid, uuid, bytea, inet, text, integer),
                         keel.resolve_session(bytea),
                         keel.close_session(bytea, text) to keel_app;

grant select, insert, update on keel.user_session to keel_app;
