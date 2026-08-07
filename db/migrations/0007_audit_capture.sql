-- =====================================================================
-- 0007  Generic audit capture
-- =====================================================================
-- One reusable trigger function attached to every audited table.
--
-- UPDATE emits ONE EVENT PER CHANGED FIELD. 21 CFR 11.10(e) requires that
-- changes not obscure previously recorded information, and regulators expect
-- granularity down to the field with both the old and the new value. A
-- single row-level before/after blob technically satisfies the letter and
-- fails the intent -- it makes "what actually changed" a diffing exercise
-- for the reviewer.
--
-- Attribution is mandatory. If the actor cannot be established the write is
-- REFUSED rather than recorded as anonymous: ALCOA "Attributable" is not
-- satisfiable after the fact, so an unattributable change must not exist.
-- =====================================================================

\set ON_ERROR_STOP on

-- Columns that are never worth an audit event: derived, or pure noise.
create or replace function keel.audit_ignored_columns()
returns text[]
language sql
immutable
as $$ select array['created_at','path'] $$;

create or replace function keel.audit_actor()
returns record
language plpgsql
stable
as $$
declare
    r record;
    v_id    uuid;
    v_name  text;
    v_user  text;
    v_role  text;
begin
    v_id := nullif(current_setting('app.actor_id', true), '')::uuid;
    if v_id is null then
        raise exception
            'app.actor_id is not set. Every write must run inside a transaction that '
            'has executed SET LOCAL app.actor_id, so the change is attributable '
            '(ALCOA: Attributable; 21 CFR 11.10(e)).'
            using errcode = 'insufficient_privilege';
    end if;

    v_name := nullif(current_setting('app.actor_printed_name', true), '');
    v_user := nullif(current_setting('app.actor_username', true), '');
    v_role := nullif(current_setting('app.actor_role', true), '');

    if v_name is null then
        select u.printed_name, u.username
          into v_name, v_user
          from keel.app_user u
         where u.id = v_id;
    end if;

    if v_name is null then
        raise exception
            'Cannot resolve a printed name for actor %. Set app.actor_printed_name or '
            'ensure the actor exists in keel.app_user (21 CFR 11.50(a)(1)).', v_id
            using errcode = 'insufficient_privilege';
    end if;

    select v_id as id, v_name as printed_name, v_user as username, v_role as role into r;
    return r;
end
$$;

create or replace function keel.audit_capture()
returns trigger
language plpgsql
as $$
declare
    v_actor     record;
    v_tenant    uuid;
    v_entity_id uuid;
    v_old       jsonb;
    v_new       jsonb;
    v_ignored   text[] := keel.audit_ignored_columns();
    v_key       text;
    v_reason_c  text := nullif(current_setting('app.reason_code', true), '');
    v_reason_t  text := nullif(current_setting('app.reason_text', true), '');
    v_source    text := coalesce(nullif(current_setting('app.source', true), ''), 'UI');
    v_device    uuid := nullif(current_setting('app.device_id', true), '')::uuid;
    v_appver    text := nullif(current_setting('app.app_version', true), '');
    v_changed   int  := 0;
begin
    v_actor := keel.audit_actor();

    if tg_op = 'DELETE' then
        v_old := to_jsonb(old); v_tenant := (v_old->>'tenant_id')::uuid;
        v_entity_id := (v_old->>'id')::uuid;
    else
        v_new := to_jsonb(new); v_tenant := (v_new->>'tenant_id')::uuid;
        v_entity_id := (v_new->>'id')::uuid;
        if tg_op = 'UPDATE' then v_old := to_jsonb(old); end if;
    end if;

    if tg_op = 'INSERT' then
        insert into keel.audit_event (
            tenant_id, entity, entity_id, action, new_val,
            reason_code, reason_text,
            actor_id, actor_printed_name, actor_username, actor_role,
            source, device_id, app_version)
        values (
            v_tenant, tg_table_name, v_entity_id, 'CREATE',
            v_new - v_ignored, v_reason_c, v_reason_t,
            v_actor.id, v_actor.printed_name, v_actor.username, v_actor.role,
            v_source, v_device, v_appver);

    elsif tg_op = 'UPDATE' then
        for v_key in select jsonb_object_keys(v_new) loop
            continue when v_key = any(v_ignored);
            continue when (v_old -> v_key) is not distinct from (v_new -> v_key);

            insert into keel.audit_event (
                tenant_id, entity, entity_id, field, action, old_val, new_val,
                reason_code, reason_text,
                actor_id, actor_printed_name, actor_username, actor_role,
                source, device_id, app_version)
            values (
                v_tenant, tg_table_name, v_entity_id, v_key, 'MODIFY',
                jsonb_build_object(v_key, v_old -> v_key),
                jsonb_build_object(v_key, v_new -> v_key),
                v_reason_c, v_reason_t,
                v_actor.id, v_actor.printed_name, v_actor.username, v_actor.role,
                v_source, v_device, v_appver);
            v_changed := v_changed + 1;
        end loop;

    else  -- DELETE. Blocked on most tables, but audited wherever it is allowed.
        insert into keel.audit_event (
            tenant_id, entity, entity_id, action, old_val,
            reason_code, reason_text,
            actor_id, actor_printed_name, actor_username, actor_role,
            source, device_id, app_version)
        values (
            v_tenant, tg_table_name, v_entity_id, 'DELETE',
            v_old - v_ignored, v_reason_c, v_reason_t,
            v_actor.id, v_actor.printed_name, v_actor.username, v_actor.role,
            v_source, v_device, v_appver);
    end if;

    return null;   -- AFTER trigger
end
$$;

-- ---------------------------------------------------------------------
-- Attach. Centralised so adding an audited table is one line, and so the
-- set of audited tables is greppable in one place.
-- ---------------------------------------------------------------------
create or replace function keel.attach_audit(p_table text)
returns void
language plpgsql
as $$
begin
    execute format(
        'create trigger %I after insert or update or delete on keel.%I
             for each row execute function keel.audit_capture()',
        'audit_' || p_table, p_table);
end
$$;

select keel.attach_audit('asset');
select keel.attach_audit('location');
select keel.attach_audit('app_user');
select keel.attach_audit('dictionary');
select keel.attach_audit('dictionary_option');
select keel.attach_audit('uom');
select keel.attach_audit('role');
select keel.attach_audit('external_id');

-- ---------------------------------------------------------------------
-- Coverage guard. Any future tenant-scoped table that carries an 'id'
-- column and is not audited shows up here. Reported by the migration
-- runner as a warning rather than an error: some tables (join tables,
-- append-only ledgers that ARE the audit) legitimately need no trigger.
-- ---------------------------------------------------------------------
create or replace function keel.audit_coverage_gaps()
returns table (table_name text)
language sql
stable
as $$
    select c.relname::text
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'keel'
      and c.relkind = 'r'
      and exists (select 1 from pg_attribute a
                   where a.attrelid = c.oid and a.attname = 'tenant_id'
                     and a.attnum > 0 and not a.attisdropped)
      and exists (select 1 from pg_attribute a
                   where a.attrelid = c.oid and a.attname = 'id'
                     and a.attnum > 0 and not a.attisdropped)
      and c.relname not in ('audit_event','audit_checkpoint','username_reservation')
      and not exists (select 1 from pg_trigger t
                       where t.tgrelid = c.oid and not t.tgisinternal
                         and t.tgname = 'audit_' || c.relname)
    order by 1;
$$;
