-- =====================================================================
-- 0023  Edge Collector registry and machine-value provenance
-- =====================================================================
-- Build-order item 14. The architecture decision that decides whether a
-- plant's security review passes: the collector sits at Purdue L3 or L3.5,
-- opens NO listening ports, and initiates every connection outbound. This
-- migration is the server's half of that -- the registry it reports into and
-- the provenance model that decides whether a machine-sourced value can be
-- trusted.
--
-- THE CENTRAL DESIGN POINT: STALENESS IS DERIVED, NEVER STAMPED.
--
-- The obvious implementation is a `stale` flag that a job sets when a death
-- certificate arrives. It cannot be done here, and finding that out is what
-- makes the design right: keel.parameter_value is immutable -- values cannot
-- be updated or deleted (0012, asserted by tests E3a/E3b) -- precisely so a
-- recorded reading can never be quietly changed after the fact.
--
-- So staleness is computed at READ time by joining a value to the session
-- that was in force at its source timestamp. A value published while no
-- session was alive has no provenance and is reported STALE; the reading
-- itself is never touched. This is strictly better than a flag: the same
-- rule applies retroactively when a late death certificate arrives, and no
-- job can forget to run.
--
-- Sparkplug B references: NBIRTH/NDEATH and DBIRTH/DDEATH bracket a session;
-- `seq` is a 0-255 wrapping counter on every message in it, and `bdSeq`
-- identifies the session so a stale death certificate cannot kill a newer
-- one. OPC UA: the StatusCode's top two bits carry severity, and a Bad
-- status means the value is meaningless -- the difference between "0.0 bar"
-- and "the transmitter is dead".
-- =====================================================================

\set ON_ERROR_STOP on

insert into keel.permission (code, category, description) values
    ('edge.register',  'Edge', 'Register an edge collector and its data sources'),
    ('edge.ingest',    'Edge', 'Submit machine-sourced values from a collector'),
    ('edge.configure', 'Edge', 'Publish signed configuration to a collector')
on conflict (code) do nothing;

-- ---------------------------------------------------------------------
create table keel.edge_collector (
    id              uuid        primary key default uuidv7(),
    tenant_id       uuid        not null references keel.tenant(id),
    site_asset_id   uuid        not null references keel.asset(id),

    code            text        not null,
    name            text        not null,

    -- Where it sits. Recorded because a security reviewer will ask, and
    -- because a collector that claims L2 is a finding, not a configuration.
    purdue_level    text        not null default 'L3'
                    check (purdue_level in ('L3','L3.5')),

    -- mTLS identity. The collector proves who it is; the server never dials
    -- back, so this is the only identity there is.
    client_cert_thumbprint text not null,

    app_version     text,
    status          text        not null default 'REGISTERED' check (status in (
                      'REGISTERED','ACTIVE','QUARANTINED','RETIRED')),
    quarantine_reason text,

    -- Store-and-forward health. buffer_high_water is what tells an operator
    -- the link has been down long enough to start losing history.
    last_seen_at    timestamptz,
    buffer_depth    bigint      not null default 0,
    buffer_high_water bigint    not null default 0,
    buffer_retention_hours integer not null default 168,   -- 7 days

    -- The collector pulls its configuration and verifies the signature
    -- before applying it, so a compromised link cannot repoint it.
    config_hash     bytea,
    config_signature_id uuid references keel.signature(id),
    config_published_at timestamptz,

    registered_at   timestamptz not null default now(),
    registered_by   uuid        not null,

    constraint edge_collector_code_per_tenant unique (tenant_id, code),
    constraint edge_collector_quarantine_needs_reason
        check (status <> 'QUARANTINED' or quarantine_reason is not null)
);

select keel.apply_tenant_rls('edge_collector');
create index on keel.edge_collector (tenant_id, status);

comment on table keel.edge_collector is
  'A store-and-forward collector at Purdue L3 or the industrial DMZ. It opens '
  'no listening ports and initiates every connection; this table is the '
  'registry it reports into, not a control channel.';

create trigger edge_collector_audit
    after insert or update on keel.edge_collector
    for each row execute function keel.audit_capture();

-- ---------------------------------------------------------------------
create table keel.tag_source (
    id              uuid        primary key default uuidv7(),
    tenant_id       uuid        not null references keel.tenant(id),
    collector_id    uuid        not null references keel.edge_collector(id),

    code            text        not null,
    kind            text        not null check (kind in
                      ('OPCUA','SPARKPLUG','PI','IP21','MODBUS','OTHER')),

    endpoint        text        not null,
    -- OPC UA: the server certificate the collector pinned. A value whose
    -- provenance chain does not reach a pinned certificate is not evidence.
    server_cert_thumbprint text,
    security_policy text,

    -- Sparkplug topic namespace: spBv1.0/<group_id>/<message_type>/<edge_node_id>
    group_id        text,
    edge_node_id    text,

    status          text        not null default 'ACTIVE'
                    check (status in ('ACTIVE','SUSPENDED','RETIRED')),

    created_at      timestamptz not null default now(),
    created_by      uuid        not null,

    constraint tag_source_code_per_tenant unique (tenant_id, code),
    -- A Sparkplug source without its topic parts cannot be matched to a
    -- birth or death certificate, which makes its sessions unresolvable.
    constraint tag_source_sparkplug_needs_topic
        check (kind <> 'SPARKPLUG' or (group_id is not null and edge_node_id is not null))
);

select keel.apply_tenant_rls('tag_source');
create index on keel.tag_source (tenant_id, collector_id);

create trigger tag_source_audit
    after insert or update on keel.tag_source
    for each row execute function keel.audit_capture();

-- ---------------------------------------------------------------------
-- Sessions. A birth opens one, a death closes it, and everything published
-- outside one has no provenance.
-- ---------------------------------------------------------------------
create table keel.source_session (
    id              uuid        primary key default uuidv7(),
    tenant_id       uuid        not null references keel.tenant(id),
    tag_source_id   uuid        not null references keel.tag_source(id),

    -- Null device_ref = the edge node itself (NBIRTH/NDEATH). A device-level
    -- session (DBIRTH/DDEATH) names the device.
    device_ref      text,

    -- Sparkplug bdSeq. Identifies the session, so a death certificate
    -- delivered late cannot close a session that has already been reborn.
    bd_seq          bigint      not null,

    birth_at_utc    timestamptz not null,
    death_at_utc    timestamptz,
    death_kind      text        check (death_kind in
                      ('NDEATH','DDEATH','TIMEOUT','REBIRTH','COLLECTOR_STOP')),

    -- Highest seq observed, for gap arithmetic on the wrapping counter.
    last_seq        smallint    check (last_seq between 0 and 255),
    message_count   bigint      not null default 0,

    created_at      timestamptz not null default now(),

    constraint source_session_death_complete
        check ((death_at_utc is null) = (death_kind is null)),
    constraint source_session_ordered
        check (death_at_utc is null or death_at_utc >= birth_at_utc)
);

select keel.apply_tenant_rls('source_session');
create index on keel.source_session (tenant_id, tag_source_id, birth_at_utc desc);
-- One live session per source+device at a time.
create unique index source_session_one_live
    on keel.source_session (tag_source_id, coalesce(device_ref, ''))
 where death_at_utc is null;

comment on column keel.source_session.bd_seq is
  'Sparkplug bdSeq. Identifies the session so a death certificate delivered '
  'late cannot close a session that has already been reborn.';

create trigger source_session_audit
    after insert or update on keel.source_session
    for each row execute function keel.audit_capture();

-- ---------------------------------------------------------------------
-- Sequence gaps. A gap means messages were lost, so the window it covers
-- cannot be claimed as continuous -- which is exactly the claim a regulator
-- is being asked to accept about a machine-recorded trend.
-- ---------------------------------------------------------------------
create table keel.source_seq_gap (
    id              uuid        primary key default uuidv7(),
    tenant_id       uuid        not null references keel.tenant(id),
    session_id      uuid        not null references keel.source_session(id),

    expected_seq    smallint    not null check (expected_seq between 0 and 255),
    received_seq    smallint    not null check (received_seq between 0 and 255),
    missing_count   integer     not null check (missing_count > 0),

    from_utc        timestamptz not null,
    to_utc          timestamptz not null,

    detected_at     timestamptz not null default now(),
    constraint source_seq_gap_ordered check (to_utc >= from_utc)
);

select keel.apply_tenant_rls('source_seq_gap');
create index on keel.source_seq_gap (tenant_id, session_id, from_utc);

create trigger source_seq_gap_audit
    after insert on keel.source_seq_gap
    for each row execute function keel.audit_capture();

-- ---------------------------------------------------------------------
-- OPC UA StatusCode severity.
--
-- Bits 30-31 of the 32-bit code: 00 Good, 01 Uncertain, 10 and 11 Bad.
-- Stored signed in quality_code because PostgreSQL integer is signed and the
-- codes routinely exceed 2^31, so the top bit arrives negative.
-- ---------------------------------------------------------------------
create or replace function keel.opcua_quality(p_code integer)
returns text
language sql
immutable
as $$
    select case
        when p_code is null then 'UNKNOWN'
        -- Reinterpret as unsigned, then take the severity bits.
        when ((p_code::bigint & 4294967295) >> 30) = 0 then 'GOOD'
        when ((p_code::bigint & 4294967295) >> 30) = 1 then 'UNCERTAIN'
        else 'BAD'
    end
$$;

comment on function keel.opcua_quality(integer) is
  'OPC UA StatusCode severity from bits 30-31. The difference between '
  '"0.0 bar" and "the transmitter is dead".';

-- ---------------------------------------------------------------------
-- THE PROVENANCE VIEW.
--
-- Every machine-sourced value, with a trust verdict derived from the session
-- that was in force at its source timestamp. Nothing here writes to
-- parameter_value, because parameter_value cannot be written to.
--
-- Verdicts, worst first:
--   BAD_QUALITY      the source itself said the value is meaningless
--   NO_SESSION       published while nothing was alive to publish it
--   AFTER_DEATH      inside a window a death certificate covers
--   SEQ_GAP          messages were lost around it; continuity is unprovable
--   UNCERTAIN        the source flagged it as uncertain
--   TRUSTED          a live session, no gap, good status
-- ---------------------------------------------------------------------
-- Machine-sourced values carry the source and device they came from, so a
-- death certificate can be matched to the readings it covers. Added to
-- parameter_value rather than looked up through the node id, because a node
-- id is a string a device chooses and two sources may legitimately use the
-- same one.
alter table keel.parameter_value
    add column source_tag_source_id uuid,
    add column source_device_ref    text;

comment on column keel.parameter_value.source_tag_source_id is
  'Which tag_source produced this value. Needed to resolve the session in '
  'force at its source timestamp -- see keel.machine_value_provenance.';

create or replace view keel.machine_value_provenance as
select v.entry_id,
       v.template_parameter_id,
       v.row_ordinal,
       v.observed_at_utc,
       v.num_value,
       v.uom_code,
       v.source,
       v.source_tag_source_id,
       v.source_device_ref,
       v.source_node_id,
       v.source_timestamp,
       v.server_timestamp,
       v.quality_code,
       keel.opcua_quality(v.quality_code)     as opcua_quality,
       v.source_seq,
       v.source_bd_seq,
       live.id                                as session_id,
       live.bd_seq                            as session_bd_seq,
       live.birth_at_utc,
       dead.death_at_utc,
       dead.death_kind,
       g.id                                   as seq_gap_id,
       case
         when keel.opcua_quality(v.quality_code) = 'BAD'      then 'BAD_QUALITY'
         -- A death certificate covering this instant is the item-14 gate.
         when live.id is null and dead.id is not null         then 'AFTER_DEATH'
         when live.id is null                                 then 'NO_SESSION'
         when g.id is not null                                then 'SEQ_GAP'
         when keel.opcua_quality(v.quality_code) = 'UNCERTAIN' then 'UNCERTAIN'
         else 'TRUSTED'
       end                                    as verdict,
       (keel.opcua_quality(v.quality_code) not in ('BAD','UNCERTAIN')
        and live.id is not null
        and g.id is null)                     as is_trustworthy
  from keel.parameter_value v

  -- The session that was ALIVE at this value's source timestamp.
  left join lateral (
      select s.* from keel.source_session s
       where s.tag_source_id = v.source_tag_source_id
         and coalesce(s.device_ref, '') = coalesce(v.source_device_ref, '')
         and s.birth_at_utc <= coalesce(v.source_timestamp, v.observed_at_utc)
         and (s.death_at_utc is null
              or s.death_at_utc > coalesce(v.source_timestamp, v.observed_at_utc))
       order by s.birth_at_utc desc
       limit 1
  ) live on true

  -- The most recent session that had already DIED by then. Distinguishing
  -- this from "no session at all" matters: AFTER_DEATH means we know the
  -- publisher was gone, NO_SESSION means we never knew it was there.
  left join lateral (
      select s.* from keel.source_session s
       where s.tag_source_id = v.source_tag_source_id
         and coalesce(s.device_ref, '') = coalesce(v.source_device_ref, '')
         and s.death_at_utc is not null
         and s.death_at_utc <= coalesce(v.source_timestamp, v.observed_at_utc)
       order by s.death_at_utc desc
       limit 1
  ) dead on true

  left join keel.source_seq_gap g
         on g.session_id = live.id
        and coalesce(v.source_timestamp, v.observed_at_utc) between g.from_utc and g.to_utc

 where v.source in ('OPCUA','SPARKPLUG','PI','IP21');

alter view keel.machine_value_provenance set (security_invoker = true);
grant select on keel.machine_value_provenance to keel_app, keel_ai_readonly;

grant select, insert, update on
    keel.edge_collector, keel.tag_source, keel.source_session to keel_app;
grant select, insert on keel.source_seq_gap to keel_app;
grant select on keel.edge_collector, keel.tag_source, keel.source_session,
                keel.source_seq_gap to keel_ai_readonly;
