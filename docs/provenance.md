# Design Provenance

**Purpose.** Every non-obvious design decision in this codebase is recorded here
with the public source it came from. This file exists so that the origin of the
design is documentable from public standards, published research, and vendors'
own public documentation.

**Rule.** No source code, database schema, DDL, stored procedure, `.rdl` file,
`web.config`, screenshot, configuration export, or internal document from any
prior employer has been consulted, referenced, or reproduced in this project.
The template → section → parameter → value pattern is a generic form-builder
architecture used by many commercial products and is not proprietary to anyone.

Append to this file as you go. Ten minutes a week.

---

## Format

| Date | Decision | Public source |
|---|---|---|

---

## 2026-08-08 — Foundation (build-order item 1)

| Decision | Public source |
|---|---|
| Single self-referencing `asset` tree with an ISA-95 role label, levels skippable | ISA-95 / IEC 62264 equipment hierarchy: Enterprise → Site → Area → Work Center → Work Unit. ISA-88 states levels may be excluded except Unit. https://www.isa.org/standards-and-publications/isa-standards/isa-95-standard · https://en.wikipedia.org/wiki/ISA-88 |
| Location modelled as a **separate** tree, not a level in the asset hierarchy | ISA-95 defines no "building" or "zone" level. Forcing physical geography into the equipment hierarchy breaks ERP/MES mapping. Derived from the ISA-95 role-based equipment model. |
| `external_id` mapping table (SAP FLOC, Maximo, OPC UA NodeId, Sparkplug path, PI tag) | Integration requirements evidenced by vendor documentation: Honeywell Forge Inspection Rounds SAP asset-config import; Prometheus Group bidirectional SAP PM write-back; Sparkplug B topic namespace `spBv1.0/{group_id}/{message_type}/{edge_node_id}/{device_id}`. https://process.honeywell.com/us/en/solutions/honeywell-forge/honeywell-forge-inspection-rounds · https://sparkplug.eclipse.org/specification/ |
| Append-only audit trail; no UPDATE/DELETE grant to the application role | 21 CFR 11.10(e): "secure, computer-generated, time-stamped audit trails… Record changes shall not obscure previously recorded information." https://www.law.cornell.edu/cfr/text/21/11.10 |
| Usernames unique and never reused or reassigned; `username_reservation` is append-only | 21 CFR 11.100(a): "Each electronic signature shall be unique to one individual and shall not be reused by, or reassigned to, anyone else." https://www.law.cornell.edu/cfr/text/21/11.100 |
| Users deactivated, never deleted | 21 CFR 11.10(e) + 11.100(a) taken together. |
| `printed_name` denormalised onto records at write time | 21 CFR 11.50(a)(1) requires the **printed name of the signer** in the signature manifestation; names change over a record's retention life. https://www.law.cornell.edu/cfr/text/21/11.50 |
| Separate permissions for enter / review / approve / reopen / void; signature authority distinct from write access | 21 CFR 11.10(g) authority checks: only authorised individuals may "use the system, electronically sign a record… alter a record, or perform the operation at hand." |
| Timezone stored as an IANA zone id on the asset tree, resolved by inheritance; never a fixed UTC offset | RFC 3339 / ISO 8601: an offset is not a time zone. A shift pattern defined in local wall-clock must materialise against DST rules. https://datatracker.ietf.org/doc/html/rfc3339 |
| PostgreSQL RLS with `FORCE ROW LEVEL SECURITY` and `SET LOCAL app.tenant_id` inside the transaction | Documented multi-tenancy practice; session-level GUCs leak across pooled connections. https://oneuptime.com/blog/post/2026-01-25-row-level-security-postgresql/view |
| Temporal primary key (`WITHOUT OVERLAPS`) on `asset_location` | PostgreSQL 18 temporal PK/FK support. https://www.postgresql.org/docs/release/18.0/ |
| `uuidv7()` for identifiers | PostgreSQL 18 built-in; time-ordered, index-locality friendly, and safely generatable client-side on an offline device. https://www.postgresql.org/docs/release/18.0/ |
| `si_factor` / `si_offset` on units, with dimension-safe conversion | Not from a single source; motivated by ISO 55013 guidance on data quality requirements for asset data. https://www.assetdynamics.co.nz/news-articles/new-iso-55013-standard |
| SQL-first migrations rather than generated ORM migrations | GAMP 5 2nd Ed / FDA Computer Software Assurance final guidance (24 Sep 2025): the validation package must contain human-reviewable evidence of what the system is. https://www.fda.gov/regulatory-information/search-fda-guidance-documents/computer-software-assurance-production-and-quality-system-software |

### Engineering notes (not compliance-derived)

| Note | Source |
|---|---|
| `AFTER UPDATE OF <col>` fires on columns named in the statement's SET list, not on values changed by a BEFORE trigger | PostgreSQL trigger semantics; discovered by test T5 in `db/tests/0001_foundation_test.sql`. |
| An AFTER row trigger's `WHEN` clause evaluates at `pg_trigger_depth() = 0` at top level, not 1 | PostgreSQL: the WHEN condition is evaluated just after the row operation, before the trigger function is entered. Discovered by test T5. |
| Windows PowerShell 5.1 wraps native-command stderr in `NativeCommandError` on any redirection | Documented 5.1 behaviour; affects `scripts/db-migrate.ps1`. |
