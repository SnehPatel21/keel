-- =====================================================================
-- 0009  Checkpoint signature metadata
-- =====================================================================
-- A checkpoint is signed OUTSIDE the database by a key the database never
-- holds. That is what makes it meaningful: a privileged operator who can
-- alter audit rows still cannot produce a checkpoint that verifies.
--
-- Crypto agility is not optional here. GMP batch records can be retained
-- for decades, and an algorithm considered sound today may be deprecated
-- long before those records leave retention. Every signature therefore
-- records which algorithm produced it, so a verifier reading a 2026
-- checkpoint in 2044 knows how to check it.
-- =====================================================================

\set ON_ERROR_STOP on

alter table keel.audit_checkpoint
    add column signature_alg text,
    add column signed_statement text;

comment on column keel.audit_checkpoint.signature_alg is
  'Algorithm identifier, e.g. ECDSA-P256-SHA256. Recorded per signature so '
  'records signed under a retired algorithm remain verifiable.';

comment on column keel.audit_checkpoint.signed_statement is
  'The exact canonical statement that was signed, stored verbatim. An offline '
  'verifier must never have to reconstruct it from the other columns and hope '
  'it matches -- it verifies this bytes-for-bytes and separately checks that '
  'the statement agrees with the row.';

-- Signature completeness now includes the algorithm and the statement.
alter table keel.audit_checkpoint
    drop constraint audit_checkpoint_signature_complete;

alter table keel.audit_checkpoint
    add constraint audit_checkpoint_signature_complete check (
        (signature is null and signed_at is null
                           and signature_alg is null
                           and signing_key_id is null
                           and signed_statement is null)
     or (signature is not null and signed_at is not null
                               and signature_alg is not null
                               and signing_key_id is not null
                               and signed_statement is not null)
    );

-- The immutability trigger already treats the signature columns as the only
-- writable ones; extend that set to the two new columns.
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
    if (to_jsonb(new) - 'signature' - 'signing_key_id' - 'signed_at' - 'worm_uri'
                      - 'signature_alg' - 'signed_statement')
       is distinct from
       (to_jsonb(old) - 'signature' - 'signing_key_id' - 'signed_at' - 'worm_uri'
                      - 'signature_alg' - 'signed_statement') then
        raise exception 'Checkpoint content is immutable.'
            using errcode = 'restrict_violation';
    end if;
    return new;
end
$$;

-- ---------------------------------------------------------------------
-- The canonical statement, built in SQL so the database and the CLI can be
-- cross-checked against each other. Field separator is U+001E, matching
-- keel.audit_digest_input().
-- ---------------------------------------------------------------------
create or replace function keel.checkpoint_statement(c keel.audit_checkpoint)
returns text
language sql
immutable
as $$
    select concat_ws(chr(30),
        'keel-checkpoint-v1',
        c.tenant_id::text,
        c.from_ordinal::text,
        c.to_ordinal::text,
        c.event_count::text,
        encode(c.head_hash, 'hex'),
        to_char(c.created_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
    )
$$;

-- Convenience view for the verifier: everything it needs in one read.
--
-- actual_head_hash_hex is the load-bearing column. Without it there is a real
-- hole: an attacker who edits an event AND recomputes every hash from that
-- point forward leaves a chain that is internally consistent, while the old
-- signature still verifies its own unchanged statement. The only thing that
-- betrays them is that the chain now ends on a different head hash than the
-- one the signature committed to -- and they cannot re-sign without the
-- private key.
create or replace view keel.checkpoint_verification as
select c.id,
       c.tenant_id,
       c.from_ordinal,
       c.to_ordinal,
       c.event_count,
       encode(c.head_hash, 'hex')  as head_hash_hex,
       (select encode(a.hash, 'hex')
          from keel.audit_event a
         where a.tenant_id = c.tenant_id
           and a.chain_ordinal = c.to_ordinal) as actual_head_hash_hex,
       c.created_at,
       c.signature_alg,
       c.signing_key_id,
       c.signature,                              -- raw, for programmatic verification
       encode(c.signature, 'base64') as signature_b64,   -- for the offline bundle

       c.signed_statement,
       keel.checkpoint_statement(c)  as expected_statement,
       c.signed_at,
       c.worm_uri
from keel.audit_checkpoint c;

grant select on keel.checkpoint_verification to keel_app, keel_ai_readonly;
