-- =====================================================================
-- Audit digest conformance  (spec/audit-digest.md)
-- =====================================================================
-- THE GATE: this implementation and Keel.Export.AuditDigest must produce
-- identical bytes for every case. The offline verifier in an Inspection
-- Export recomputes the entire audit chain with .NET; if the two disagree by
-- one byte, an inspector is told a clean audit trail has been tampered with.
--
-- The fixture is loaded by scripts/db-test.ps1 (\copy is a psql meta-command
-- and cannot take a :variable path).
-- =====================================================================

\set ON_ERROR_STOP on

do $$
begin
    if current_user <> 'keel_app' then
        raise exception 'Must run as keel_app, not %', current_user;
    end if;
end $$;

begin;
set local app.tenant_id = '00000000-0000-7000-8000-00000000000a';
set local app.actor_id  = '00000000-0000-7000-8000-0000000000f1';
set local app.actor_printed_name = 'Audit Digest Test';

-- ---------------------------------------------------------------------
\echo ''
\echo '--- D1: every conformance case matches the spec ---'
do $$
declare
    r record;
    n int := 0;
    total int;
begin
    select count(*) into total from keel.audit_digest_conformance;
    if total = 0 then
        raise exception 'FAIL D1: the fixture is empty - it was not loaded';
    end if;

    for r in select * from keel.audit_digest_check() loop
        raise warning 'case % : %', r.name, r.problem;
        raise warning '  expected: %', r.expected;
        raise warning '  actual  : %', r.actual;
        n := n + 1;
    end loop;

    if n > 0 then
        raise exception 'FAIL D1: % conformance failure(s) across % case(s)', n, total;
    end if;
    raise notice 'PASS D1: all % audit digest cases match the spec', total;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- D2: THE GATE - the v1 collision pair now produces different digests ---'
-- Under v1 these two events rendered to identical bytes: the separator
-- injected into actor_printed_name was compensated by the one injected into
-- actor_role, leaving field count and separator count unchanged. They differ
-- in WHO PERFORMED THE ACTION, so a collision meant attribution could be
-- rewritten without breaking the chain.
do $$
declare
    a keel.audit_event%rowtype;
    b keel.audit_event%rowtype;
    ha text;
    hb text;
begin
    -- (f(c)).* and not f(c): selecting a composite-returning function INTO a
    -- %rowtype variable assigns the whole composite to the FIRST field, which
    -- then fails as "invalid input syntax for type uuid". Expanding it first
    -- is what maps field to field.
    select (keel.audit_digest_case_event(c)).* into a
      from keel.audit_digest_conformance c where c.name = 'v1-collision-a';
    select (keel.audit_digest_case_event(c)).* into b
      from keel.audit_digest_conformance c where c.name = 'v1-collision-b';

    if a.id is null or b.id is null then
        raise exception 'FAIL D2: the collision cases are missing from the fixture';
    end if;

    -- Sanity: they really are different events, not the same row twice.
    if a.actor_printed_name = b.actor_printed_name
       and a.actor_username is not distinct from b.actor_username
       and a.actor_role is not distinct from b.actor_role then
        raise exception 'FAIL D2: the two cases are identical - the test proves nothing';
    end if;

    ha := encode(sha256(keel.audit_digest_input(a)), 'hex');
    hb := encode(sha256(keel.audit_digest_input(b)), 'hex');

    if ha = hb then
        raise exception
            'FAIL D2: COLLISION. Two audit events with different attribution '
            'produce the same hash (%). An alteration of who performed an '
            'audited action would be invisible to the chain.', ha;
    end if;

    raise notice 'PASS D2: distinct digests (% vs %)', left(ha, 16), left(hb, 16);
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- D3: injectivity holds for a separator anywhere in any text field ---'
-- Generalises D2. For each free-text field in turn, move one character across
-- the boundary into the neighbouring field. Every such pair must differ.
do $$
declare
    base keel.audit_event%rowtype;
    a    keel.audit_event%rowtype;
    b    keel.audit_event%rowtype;
    sep  text := chr(30);
    n    int := 0;
begin
    select (keel.audit_digest_case_event(c)).* into base
      from keel.audit_digest_conformance c where c.name ='fully-populated';

    -- reason_code / reason_text
    a := base; b := base;
    a.reason_code := 'X';           a.reason_text := 'Y';
    b.reason_code := 'X' || sep || 'Y'; b.reason_text := '';
    if keel.audit_digest_input(a) = keel.audit_digest_input(b) then
        raise exception 'FAIL D3: collision across reason_code/reason_text';
    end if;
    n := n + 1;

    -- actor_printed_name / actor_username
    a := base; b := base;
    a.actor_printed_name := 'X';    a.actor_username := 'Y';
    b.actor_printed_name := 'X' || sep || 'Y'; b.actor_username := '';
    if keel.audit_digest_input(a) = keel.audit_digest_input(b) then
        raise exception 'FAIL D3: collision across actor_printed_name/actor_username';
    end if;
    n := n + 1;

    -- The compensated form, over the four-field free-text run.
    a := base; b := base;
    a.actor_printed_name := 'P' || sep || 'Q';
    a.actor_username := 'R'; a.actor_role := 'S'; a.source := 'T';
    b.actor_printed_name := 'P';
    b.actor_username := 'Q'; b.actor_role := 'R' || sep || 'S'; b.source := 'T';
    if keel.audit_digest_input(a) = keel.audit_digest_input(b) then
        raise exception 'FAIL D3: compensated collision across the free-text run';
    end if;
    n := n + 1;

    -- A null and an empty string render identically BY DESIGN (no covered
    -- column distinguishes them), so this pair must NOT differ. Asserting it
    -- keeps a future "fix" from making the two divergent by accident.
    a := base; b := base;
    a.actor_role := null; b.actor_role := '';
    if keel.audit_digest_input(a) <> keel.audit_digest_input(b) then
        raise exception 'FAIL D3: null and empty string diverged - see spec section 4';
    end if;
    n := n + 1;

    raise notice 'PASS D3: % injectivity assertion(s) hold', n;
end $$;

-- ---------------------------------------------------------------------
\echo ''
\echo '--- D4: lengths are OCTETS, not characters ---'
-- length() counts characters and .NET String.Length counts UTF-16 code
-- units. For non-BMP text all three disagree, and only the byte count is
-- portable. This asserts the SQL side picked the right one.
do $$
declare
    e   keel.audit_event%rowtype;
    inp text;
begin
    select (keel.audit_digest_case_event(c)).* into e
      from keel.audit_digest_conformance c where c.name = 'non-bmp';

    inp := convert_from(keel.audit_digest_input(e), 'UTF8');

    -- U+1F525 is 4 UTF-8 bytes; 'post-mortem ' (12) + 4 + ' incident' (9) = 25.
    if position('25:post-mortem ' in inp) = 0 then
        raise exception
            'FAIL D4: the non-BMP field was not prefixed with its OCTET length. '
            'Digest input was: %', inp;
    end if;
    raise notice 'PASS D4: a 4-byte code point counted as 4, not 1 and not 2';
end $$;

rollback;

\echo ''
\echo '=== AUDIT DIGEST CONFORMANCE TESTS PASSED ==='
