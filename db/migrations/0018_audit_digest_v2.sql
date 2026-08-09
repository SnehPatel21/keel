-- =====================================================================
-- 0018  Audit digest v2 -- length-prefixed fields
-- =====================================================================
-- Normative spec: spec/audit-digest.md
-- Conformance fixture: spec/audit-digest-conformance.json
--
-- DEFECT THIS FIXES: the v1 digest was NOT INJECTIVE. Two different audit
-- events could produce identical digest inputs, and therefore identical
-- hashes, and therefore an alteration the chain could not see.
--
-- v1 joined fields with U+001E and justified it by claiming the separator
-- "cannot occur unescaped in any of the rendered values". PostgreSQL text
-- can contain U+001E, and several covered columns are free text.
--
-- Injecting a separator into ONE field adds a separator and is detected. But
-- a separator injected into one field can be COMPENSATED by one injected
-- into another, leaving field count and separator count unchanged:
--
--   A: actor_printed_name = 'Nadia<RS>n.operator'
--      actor_username     = 'OPERATOR'
--      actor_role         = 'UI'
--      source             = 'API'
--
--   B: actor_printed_name = 'Nadia'
--      actor_username     = 'n.operator'
--      actor_role         = 'OPERATOR<RS>UI'
--      source             = 'API'
--
-- Both render as  Nadia<RS>n.operator<RS>OPERATOR<RS>UI<RS>API.
-- Same digest, same hash, different events -- differing in WHO PERFORMED THE
-- ACTION. Four adjacent free-text columns is all it takes, and the digest has
-- exactly that run. An operator with UPDATE on keel.audit_event could rewrite
-- the attribution of an audited action without breaking the chain or any
-- checkpoint signature.
--
-- FIX: every field is rendered as  <octet-length> ":" <field>  before being
-- joined. The lengths make the encoding parseable, hence injective, whatever
-- the fields contain. The separator is kept only so the input stays legible
-- when debugging; it is no longer load-bearing.
--
-- Length-prefixing was chosen over escaping deliberately. An escape table is
-- a second specification two implementations must agree on character by
-- character, and getting it subtly wrong is the classic way canonicalisation
-- bugs survive review. A byte count has no edge cases.
--
-- octet_length(), not length(): length() counts CHARACTERS, and .NET's
-- String.Length counts UTF-16 code units. The three disagree for non-BMP
-- text. Only the byte count is portable.
--
-- ---------------------------------------------------------------------
-- THIS CHANGES EVERY HASH. Chain columns are write-once, so previously
-- chained events cannot be re-chained and will no longer verify. Recreate
-- the database (`db-migrate.ps1 -Recreate`). That is acceptable only because
-- nothing is deployed; after first release this would be a v3 tag with both
-- versions kept verifiable. v1 is deliberately NOT kept: a digest with a
-- known collision must not remain reachable.
-- =====================================================================

\set ON_ERROR_STOP on

create or replace function keel.audit_digest_field(s text)
returns text
language sql
immutable
strict
as $$
    select octet_length(s)::text || ':' || s
$$;

comment on function keel.audit_digest_field(text) is
  'One field of the audit digest input: UTF-8 octet length, colon, value. '
  'The length is what makes the concatenation injective -- see '
  'spec/audit-digest.md section 2 for the collision this prevents.';

create or replace function keel.audit_digest_input(e keel.audit_event)
returns bytea
language sql
immutable
as $$
    select convert_to(
        concat_ws(chr(30),
            -- Both version tags live INSIDE the digest, so neither the digest
            -- format nor the canonical form can be silently substituted.
            keel.audit_digest_field('keel-audit-digest-v2'),
            keel.audit_digest_field('kcf1'),
            keel.audit_digest_field(e.id::text),
            keel.audit_digest_field(e.tenant_id::text),
            keel.audit_digest_field(e.entity),
            keel.audit_digest_field(e.entity_id::text),
            keel.audit_digest_field(coalesce(e.entity_version::text, '')),
            keel.audit_digest_field(coalesce(e.field, '')),
            keel.audit_digest_field(e.action),
            keel.audit_digest_field(coalesce(keel.kcf(e.old_val), '')),
            keel.audit_digest_field(coalesce(keel.kcf(e.new_val), '')),
            keel.audit_digest_field(coalesce(e.reason_code, '')),
            keel.audit_digest_field(coalesce(e.reason_text, '')),
            keel.audit_digest_field(e.actor_id::text),
            keel.audit_digest_field(e.actor_printed_name),
            keel.audit_digest_field(coalesce(e.actor_username, '')),
            keel.audit_digest_field(coalesce(e.actor_role, '')),
            keel.audit_digest_field(e.source),
            keel.audit_digest_field(coalesce(e.device_id::text, '')),
            keel.audit_digest_field(coalesce(host(e.ip), '')),
            keel.audit_digest_field(coalesce(e.app_version, '')),
            keel.audit_digest_field(coalesce(e.signature_ref::text, '')),
            keel.audit_digest_field(
                to_char(e.occurred_at_utc at time zone 'UTC',
                        'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')),
            keel.audit_digest_field(e.utc_offset_min::text),
            keel.audit_digest_field(e.tz_id)
        ), 'UTF8')
$$;

comment on function keel.audit_digest_input(keel.audit_event) is
  'The exact bytes an audit event hash commits to. Normative spec in '
  'spec/audit-digest.md; must agree byte-for-byte with Keel.Export.AuditDigest '
  'against spec/audit-digest-conformance.json, because the offline verifier in '
  'an Inspection Export recomputes the whole chain from it.';

-- ---------------------------------------------------------------------
-- Conformance runner. The fixture is loaded by scripts/db-test.ps1 into
-- keel.audit_digest_conformance; this asserts every case.
--
-- Cases are held as the individual field values rather than a composite, so
-- the table survives columns being added to keel.audit_event.
--
-- The tenant column is deliberately NOT called tenant_id. This table holds
-- literal values from a published specification, not any tenant's data, and
-- keel.assert_rls_complete() treats a tenant_id column as a promise that the
-- table is tenant-scoped. Rather than carve out an exemption -- which is how
-- that invariant would eventually die -- the column is named for what it
-- actually is: the value the event's tenant_id field renders from.
-- ---------------------------------------------------------------------
create table keel.audit_digest_conformance (
    name                text primary key,
    id                  uuid        not null,
    event_tenant_id     uuid        not null,
    entity              text        not null,
    entity_id           uuid        not null,
    entity_version      integer,
    field               text,
    action              text        not null,
    old_val             jsonb,
    new_val             jsonb,
    reason_code         text,
    reason_text         text,
    actor_id            uuid        not null,
    actor_printed_name  text        not null,
    actor_username      text,
    actor_role          text,
    source              text        not null,
    device_id           uuid,
    ip                  inet,
    app_version         text,
    signature_ref       uuid,
    occurred_at_utc     timestamptz not null,
    utc_offset_min      smallint    not null,
    tz_id               text        not null,
    expected            text        not null,
    expected_sha256     text        not null,
    prev_hash_hex       text        not null,
    expected_chain_hash text        not null
);
grant select, insert, delete on keel.audit_digest_conformance to keel_app;

-- Builds a keel.audit_event value from a conformance row.
--
-- The chain columns and seq are left null: the digest does not cover them,
-- and a case that could influence the digest through them would be a bug in
-- the digest, not in the fixture.
create or replace function keel.audit_digest_case_event(c keel.audit_digest_conformance)
returns keel.audit_event
language plpgsql
immutable
as $$
declare
    e keel.audit_event%rowtype;
begin
    e.id                 := c.id;
    e.tenant_id          := c.event_tenant_id;
    e.entity             := c.entity;
    e.entity_id          := c.entity_id;
    e.entity_version     := c.entity_version;
    e.field              := c.field;
    e.action             := c.action;
    e.old_val            := c.old_val;
    e.new_val            := c.new_val;
    e.reason_code        := c.reason_code;
    e.reason_text        := c.reason_text;
    e.actor_id           := c.actor_id;
    e.actor_printed_name := c.actor_printed_name;
    e.actor_username     := c.actor_username;
    e.actor_role         := c.actor_role;
    e.source             := c.source;
    e.device_id          := c.device_id;
    e.ip                 := c.ip;
    e.app_version        := c.app_version;
    e.signature_ref      := c.signature_ref;
    e.occurred_at_utc    := c.occurred_at_utc;
    e.utc_offset_min     := c.utc_offset_min;
    e.tz_id              := c.tz_id;
    return e;
end
$$;

create or replace function keel.audit_digest_check()
returns table (name text, problem text, expected text, actual text)
language sql
stable
as $$
    with computed as (
        select c.name,
               c.expected,
               c.expected_sha256,
               c.expected_chain_hash,
               convert_from(keel.audit_digest_input(keel.audit_digest_case_event(c)),
                            'UTF8') as actual_input,
               encode(sha256(keel.audit_digest_input(keel.audit_digest_case_event(c))),
                      'hex') as actual_sha256,
               encode(sha256(keel.audit_digest_input(keel.audit_digest_case_event(c))
                             || decode(c.prev_hash_hex, 'hex')),
                      'hex') as actual_chain_hash
          from keel.audit_digest_conformance c
    )
    select name, 'digest input mismatch', expected, actual_input
      from computed where actual_input is distinct from expected
    union all
    select name, 'sha256 mismatch', expected_sha256, actual_sha256
      from computed where actual_sha256 is distinct from expected_sha256
    union all
    select name, 'chain hash mismatch', expected_chain_hash, actual_chain_hash
      from computed where actual_chain_hash is distinct from expected_chain_hash;
$$;

comment on function keel.audit_digest_check() is
  'Returns a row per failing conformance case; empty means this implementation '
  'matches spec/audit-digest.md.';
