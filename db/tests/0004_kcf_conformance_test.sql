-- =====================================================================
-- Keel Canonical Form conformance (build-order item 3 gate)
-- =====================================================================
-- Runs spec/canon-conformance.json (via its CSV projection) against the
-- PostgreSQL implementation. The .NET implementation runs the same fixture
-- in its own test suite. Both must pass, or the offline verifier cannot
-- reproduce a hash the database computed.
--
-- keel.kcf_conformance is populated by scripts/db-test.ps1 before this runs.
-- The load cannot live here: \copy is a psql meta-command and does not
-- interpolate :'variables', so the fixture path cannot be passed in.
-- =====================================================================

\set ON_ERROR_STOP on

\echo ''
\echo '--- K1: every case produces the hand-derived canonical string and hash ---'
do $$
declare n int; f record; msg text := '';
begin
    select count(*) into n from keel.kcf_conformance;
    if n < 40 then
        raise exception 'FAIL K1: only % fixture cases loaded, expected 40+', n;
    end if;

    for f in select * from keel.kcf_check() loop
        msg := msg || format(E'\n  %s: %s\n    expected: %s\n    actual:   %s',
                             f.name, f.problem, f.expected, f.actual);
    end loop;

    if msg <> '' then
        raise exception 'FAIL K1: KCF conformance failures:%', msg;
    end if;
    raise notice 'PASS K1: all % KCF cases match the spec', n;
end $$;

\echo ''
\echo '--- K2: KCF differs from jsonb::text where the spec says it must ---'
-- If these ever coincide, the canonical form has silently become
-- PostgreSQL-specific and the offline verifier claim is void.
do $$
declare v jsonb := '{"b":1,"aa":2}'::jsonb;
begin
    if keel.kcf(v) <> '{"aa":2,"b":1}' then
        raise exception 'FAIL K2: key ordering wrong, got %', keel.kcf(v);
    end if;
    if keel.kcf(v) = v::text then
        raise exception 'FAIL K2: kcf() and jsonb::text agree - ordering rule not applied';
    end if;
    raise notice 'PASS K2: kcf=%  jsonb::text=%  (byte order vs length-first)',
                 keel.kcf(v), v::text;
end $$;

\echo ''
\echo '--- K3: high-precision numbers survive canonicalisation intact ---'
do $$
declare v jsonb := '{"x":0.1000000000000000055511151231257827}'::jsonb;
begin
    if keel.kcf(v) <> '{"x":0.1000000000000000055511151231257827}' then
        raise exception 'FAIL K3: precision lost, got %', keel.kcf(v);
    end if;
    raise notice 'PASS K3: 34 significant digits preserved (no float round-trip)';
end $$;

\echo ''
\echo '--- K4: the audit digest now uses KCF and the chain still verifies ---'
do $$
declare v record;
begin
    select * into v from keel.verify_audit_chain('00000000-0000-7000-8000-00000000000a');
    if not v.ok then
        raise exception 'FAIL K4: chain broken after KCF rebind: % at %', v.problem, v.at_ordinal;
    end if;
    raise notice 'PASS K4: % events verify under the KCF digest', v.events_checked;
end $$;

\echo ''
\echo '=== KCF CONFORMANCE TESTS PASSED ==='
