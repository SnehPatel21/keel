-- =====================================================================
-- THE TAMPER GATE (build-order item 2 acceptance criterion)
-- =====================================================================
-- Runs as a SUPERUSER, deliberately. The application role cannot alter the
-- audit trail at all -- that is proven in 0002 test A4. The threat this
-- test models is the one that actually matters and that grants alone can
-- never stop: a privileged operator with direct database access who
-- disables the trigger, edits history, and puts everything back.
--
-- The claim being tested is NOT "the audit trail cannot be altered".
-- It is 21 CFR 11.10(a): "the ability to discern invalid or altered
-- records". Detection, not prevention.
-- =====================================================================

\set ON_ERROR_STOP on
\set TENANT '''00000000-0000-7000-8000-00000000000a'''

do $$
begin
    if not (select rolsuper from pg_roles where rolname = current_user) then
        raise exception 'This test must run as a superuser to simulate a hostile DBA';
    end if;
end $$;

\echo ''
\echo '--- baseline: chain currently verifies ---'
do $$
declare v record;
begin
    select * into v from keel.verify_audit_chain('00000000-0000-7000-8000-00000000000a');
    if not v.ok then
        raise exception 'Precondition failed: chain already invalid (%) at %', v.problem, v.at_ordinal;
    end if;
    -- Guard against a false pass: an empty chain trivially "verifies", and
    -- tampering with an ordinal that does not exist would look undetectable.
    if v.events_checked < 6 then
        raise exception
            'Precondition failed: only % chained events. This test tampers with '
            'ordinals 3, 4 and 5 and needs a populated chain to be meaningful.',
            v.events_checked;
    end if;
    raise notice 'baseline OK: % events verify', v.events_checked;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- X1: silently rewrite the CONTENT of a historical event ---'
begin;
alter table keel.audit_event disable trigger audit_event_immutable;

update keel.audit_event
   set actor_printed_name = 'Someone Else'
 where tenant_id = '00000000-0000-7000-8000-00000000000a'
   and chain_ordinal = 3;

alter table keel.audit_event enable trigger audit_event_immutable;

do $$
declare v record;
begin
    select * into v from keel.verify_audit_chain('00000000-0000-7000-8000-00000000000a');
    if v.ok then
        raise exception 'FAIL X1: tampering with ordinal 3 went UNDETECTED';
    end if;
    if v.at_ordinal <> 3 then
        raise exception 'FAIL X1: detected, but blamed ordinal % instead of 3', v.at_ordinal;
    end if;
    raise notice 'PASS X1: detected at ordinal % (event %) - %',
                 v.at_ordinal, v.at_event_id, v.problem;
end $$;
rollback;   -- undo the tampering

-- ---------------------------------------------------------------------
\echo ''
\echo '--- X2: delete a historical event to hide it ---'
begin;
alter table keel.audit_event disable trigger audit_event_immutable;

delete from keel.audit_event
 where tenant_id = '00000000-0000-7000-8000-00000000000a' and chain_ordinal = 5;

alter table keel.audit_event enable trigger audit_event_immutable;

do $$
declare v record;
begin
    select * into v from keel.verify_audit_chain('00000000-0000-7000-8000-00000000000a');
    if v.ok then
        raise exception 'FAIL X2: a deleted event went UNDETECTED';
    end if;
    if v.at_ordinal <> 5 then
        raise exception 'FAIL X2: detected, but blamed ordinal % instead of 5', v.at_ordinal;
    end if;
    raise notice 'PASS X2: detected at ordinal % - %', v.at_ordinal, v.problem;
end $$;
rollback;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- X3: rewrite the event AND recompute its own hash to match ---'
-- This is the sophisticated attempt: fix up the row so it is internally
-- consistent. It must still fail, because every LATER event commits to this
-- one through prev_hash.
begin;
alter table keel.audit_event disable trigger audit_event_immutable;

-- Step 1: rewrite history.
update keel.audit_event
   set reason_text = 'fabricated justification'
 where tenant_id = '00000000-0000-7000-8000-00000000000a'
   and chain_ordinal = 4;

-- Step 2: recompute this row's own hash so it is internally self-consistent.
-- src reads the already-fabricated row, because this is a separate statement.
update keel.audit_event e
   set hash = sha256(keel.audit_digest_input(src) || e.prev_hash)
  from keel.audit_event src
 where src.id = e.id
   and e.tenant_id = '00000000-0000-7000-8000-00000000000a'
   and e.chain_ordinal = 4;

alter table keel.audit_event enable trigger audit_event_immutable;

do $$
declare v record;
begin
    select * into v from keel.verify_audit_chain('00000000-0000-7000-8000-00000000000a');
    if v.ok then
        raise exception 'FAIL X3: self-consistent forgery went UNDETECTED';
    end if;
    -- Event 4 now hashes correctly, so the break surfaces at event 5, whose
    -- prev_hash still commits to the ORIGINAL event 4.
    if v.at_ordinal <> 5 then
        raise exception 'FAIL X3: expected the break to surface at ordinal 5, got %', v.at_ordinal;
    end if;
    raise notice 'PASS X3: forgery surfaced one link later, at ordinal % - %',
                 v.at_ordinal, v.problem;
end $$;
rollback;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- X4: after all rollbacks the chain is intact again ---'
do $$
declare v record;
begin
    select * into v from keel.verify_audit_chain('00000000-0000-7000-8000-00000000000a');
    if not v.ok then
        raise exception 'FAIL X4: chain left broken (% at %)', v.problem, v.at_ordinal;
    end if;
    raise notice 'PASS X4: % events verify clean', v.events_checked;
end $$;

\echo ''
\echo '=== TAMPER DETECTION TESTS PASSED ==='
