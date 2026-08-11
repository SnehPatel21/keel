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

## 2026-08-08 — Audit chain (build-order item 2)

| Decision | Public source |
|---|---|
| Append-only audit trail; app role holds INSERT + SELECT only; UPDATE restricted to write-once chain columns; DELETE impossible | 21 CFR 11.10(e): "Record changes shall not obscure previously recorded information." https://www.law.cornell.edu/cfr/text/21/11.10 |
| No configuration flag to disable auditing | 2025 draft revision of EU GMP Annex 11 reportedly states the audit trail cannot be deactivated, including by an administrator. Note: analysis is secondary (ECA Academy); the official draft PDF was not retrieved. https://www.gmp-compliance.org/gmp-news/annex-11-draft-first-analysis |
| Reason for change captured (`reason_code` + `reason_text`) | EU GMP Annex 11 cl.9: the reason for changing or deleting GMP-relevant data should be documented. https://health.ec.europa.eu/system/files/2016-11/annex11_01-2011_en_0.pdf |
| One audit event **per changed field**, carrying both old and new values | 21 CFR 11.10(e) requires changes not obscure prior information; regulators expect field-level granularity with old and new values. A single row-level blob satisfies the letter and fails the intent. |
| SHA-256 hash chain with per-tenant dense `chain_ordinal`, plus signed checkpoints to WORM storage | 21 CFR 11.10(a): validation must ensure "the ability to discern invalid or altered records". Hash chaining as the accepted tamper-evidence technique: https://intuitionlabs.ai/articles/audit-trails-21-cfr-part-11-annex-11-compliance · S3 Object Lock Compliance Mode for the WORM anchor (Ceph RGW / MinIO on-prem). |
| Hash computed asynchronously by a chainer job, not in the INSERT trigger | Engineering: inline chaining serialises all audit writes per tenant behind a read of the previous hash. Not compliance-derived. |
| Writes refused when `app.actor_id` is unset | ALCOA "Attributable" (MHRA GXP Data Integrity Guidance Rev 1, 2018; PIC/S PI 041-1). Attribution cannot be reconstructed after the fact. https://www.gov.uk/government/publications/guidance-on-gxp-data-integrity |
| `occurred_at_utc` defaults to `clock_timestamp()`, not `now()` | ALCOA "Consistent" — `now()` is the transaction start, so every event in a transaction would share a timestamp and intra-transaction ordering evidence would be lost. |
| Checkpoints signed outside the database with a key the database never holds | 21 CFR 11.30 (open systems) — digital signature standards to ensure record authenticity and integrity. Separation of duties: a DBA who can alter data still cannot forge a checkpoint. |

### Engineering notes (not compliance-derived)

| Note | Source |
|---|---|
| `AFTER UPDATE OF <col>` fires on columns named in the statement's SET list, not on values changed by a BEFORE trigger | PostgreSQL trigger semantics; discovered by test T5 in `db/tests/0001_foundation_test.sql`. |
| An AFTER row trigger's `WHEN` clause evaluates at `pg_trigger_depth() = 0` at top level, not 1 | PostgreSQL: the WHEN condition is evaluated just after the row operation, before the trigger function is entered. Discovered by test T5. |
| Windows PowerShell 5.1 wraps native-command stderr in `NativeCommandError` on any redirection | Documented 5.1 behaviour; affects `scripts/db-migrate.ps1`. |
| A plpgsql `record` loop variable cannot be passed to a function taking a composite table type; `%rowtype` is required | PostgreSQL plpgsql typing. Found by test A5. |
| `sha256(bytea)` is built into `pg_catalog` (PG11+); pgcrypto's `digest()` lives in `public` and is therefore invisible to a SECURITY DEFINER function with a pinned `search_path` | PostgreSQL cryptographic functions. Found when the chainer failed with "function digest(bytea, unknown) does not exist". |

## 2026-08-08 — Keel Canonical Form v1 (build-order item 3)

| Decision | Public source |
|---|---|
| A single specified canonical form for anything hashed or signed | 21 CFR 11.70 requires signatures be linked to records so they cannot be excised or transferred; that linkage is a hash over a defined byte sequence, which must be reproducible. https://www.law.cornell.edu/cfr/text/21/11.70 |
| **Rejected RFC 8785 (JCS)** because it serialises numbers as IEEE-754 double via ECMAScript `Number::toString` | RFC 8785 §3.2.2.3. https://datatracker.ietf.org/doc/html/rfc8785 — Keel values originate in PostgreSQL `numeric` (arbitrary precision), so a double round-trip is lossy. KCF keeps JCS's structure and substitutes exact decimal. |
| Object keys sorted by raw UTF-8 bytes, not UTF-16 code units | Engineering, with a compliance consequence: UTF-8 byte order is `memcmp` in every language and matches PostgreSQL `COLLATE "C"`. JCS's UTF-16 ordering requires surrogate-aware comparison and gives a *different* order for astral-plane keys — see the `KeyOrderIsByUtf8BytesNotUtf16CodeUnits` test. |
| `canon_version` recorded on every hashed/signed record; verification uses the version on the record | 21 CFR 11.10(c) requires accurate retrieval throughout the retention period; EU GMP Chapter 4 retention for batch records is ≥1 year past expiry or 5 years past certification. A canonical form must therefore stay supported for decades. |
| Two independent implementations (PostgreSQL + .NET) both run the same fixture | 21 CFR 11.10(b) requires accurate and complete copies in human-readable **and** electronic form suitable for agency inspection; the offline verifier cannot depend on the database that produced the records. |

## 2026-08-08 — Checkpoint signing and verification (build-order item 2b)

| Decision | Public source |
|---|---|
| **ECDSA P-256 / SHA-256 instead of the plan's Ed25519** | Deliberate deviation. (a) Native to .NET, so the air-gapped artifact carries no crypto dependency; (b) FIPS 186-4/186-5 approved with mature HSM/PKCS#11/Key Vault/KMS support, which regulated security reviews ask for and where EdDSA still lags; (c) decisive — report signing is committed to **PAdES B-T**, which requires X.509 and where real PDF validators support RSA/ECDSA. https://pdfa.org/datalogics-adds-support-for-pades-b-t-digital-signatures-to-adobe-pdf-library-sdk/ |
| `signature_alg` recorded per signature | Crypto agility over a retention period measured in decades. An algorithm sound in 2026 may be deprecated well before those records leave retention, and old signatures must stay verifiable. |
| `signed_statement` stored verbatim alongside the signature | 21 CFR 11.10(b) requires accurate and complete copies suitable for inspection. An offline verifier must check the signature against the exact bytes signed, not against a statement rebuilt from columns it has to trust. The agreement between the two is then a separate, explicit check. |
| Private key must live outside the database host | 21 CFR 11.10(a) — the ability to discern altered records. If the database can produce a checkpoint signature, a checkpoint proves nothing against an operator who controls the database. |
| Verification requires **three** checks: chain, signed head hash, signature | See engineering note below — the head-hash check closes a real hole. |

### Engineering notes (not compliance-derived)

| Note | Source |
|---|---|
| The hash chain alone does NOT catch an attacker who edits an event and recomputes every hash forward: the chain becomes internally consistent and `verify_audit_chain()` returns OK. Only comparing the actual chain head against the head the signature committed to detects it. | Found while running the CLI end-to-end in step 5 and reasoning about what a determined attacker would do next. Now covered by `scripts/cli-e2e.ps1` step 5b, which performs the attack. |
| `sum()` over `bigint` returns `numeric` in PostgreSQL, surfacing as `decimal` in Npgsql | Cast to `::bigint` in the query. |
| Committing an Npgsql transaction while a `DataReader` is still open throws "a command is already in progress" | Early returns must happen after the reader's scope closes. |
| .NET 10 has **no** standalone Ed25519; `Ed25519` appears in `System.Security.Cryptography` only inside post-quantum hybrid names such as `MLDsa44WithEd25519` | Probed the 10.0.10 reference assembly directly rather than assuming. |

## 2026-08-08 — KeelExpr v1 (build-order item 4)

| Decision | Public source |
|---|---|
| Expression rules evaluated server-side, not only in the UI | 21 CFR 11.10(f): operational system checks to enforce permitted sequencing of steps and events. A check enforced only client-side is not a control. https://www.law.cornell.edu/cfr/text/21/11.10 |
| Three-valued logic; null is distinct from zero and from false | ALCOA "Complete" and "Accurate" (MHRA GXP Data Integrity Guidance Rev 1, 2018; PIC/S PI 041-1). "Not recorded" is a distinct state from a recorded zero, and the plan's `not_recorded_reason_code` exists precisely because the two must never be conflated. |
| Null coerces to **false** in a boolean context | Design decision, stated so template authors can rely on it: a `required_when` that cannot yet be evaluated must not block an operator from submitting a round. Failing open on "required" is the safe direction. |
| No binary floating point; division rounds to a **specified** 15 dp half-away-from-zero | Same reasoning as KCF. .NET `decimal` and Dart's `decimal` package differ at their native precision limits, so the rounding rule must be in the spec rather than inherited from a runtime. |
| `prior()` marked `RequiresServer` at compile time; entries defer as `PENDING_SERVER_VALIDATION` | ALCOA "Complete" — a validation that silently does not run offline leaves the operator believing a check occurred. Deferring openly is auditable; skipping quietly is not. |
| Unknown parameter codes are a compile error, not null | 21 CFR 11.10(k) treats templates as controlled documents; publishing a template containing a rule that can never fire is a defect that must be caught at approval, not discovered years later. |
| Language is total: no loops, no recursion, no I/O, regex anchored with a time budget | Availability. An operator must never be able to hang a round on a catastrophically backtracking pattern in a template. |

## 2026-08-08 — Parameter catalog and template versioning (build-order item 5)

| Decision | Public source |
|---|---|
| Values bind to an immutable `template_version`, never to a mutable template | 21 CFR 11.10(c): protection of records to enable accurate and ready retrieval **throughout the retention period**. A record cannot be accurately retrieved if the template that gives it meaning has since changed. https://www.law.cornell.edu/cfr/text/21/11.10 |
| Template approval lifecycle with reviewer, approver, change reason and change reference | 21 CFR 11.10(k): revision and change control procedures maintaining an audit trail that documents time-sequenced development and modification of systems documentation. Templates are systems documentation. |
| A version cannot be approved by its own author | EU GMP Annex 11 cl.6 (independent second check for critical data) and the general segregation-of-duties expectation in the 2025 draft Annex 11 §11. |
| Exactly one version in force at any instant, with adjacent effective periods | ALCOA "Consistent". A gap would leave captured data with no governing version; an overlap would make the governing version ambiguous. |
| Breach level classified at write time and stored, never recomputed at read time | ALCOA "Original" and "Accurate": the limits in force when the reading was taken are what the reading means. Demonstrated by test V11 — 9.0 bar is NONE under v1 and ALERT under v2. |
| Three limit tiers (alert / action / spec) with an enforced nesting constraint | EU GMP Annex 1 (2022) requires alert and action limits as distinct concepts with distinct responses. https://health.ec.europa.eu/system/files/2022-08/20220825_gmp-an1_en_0.pdf |
| `parameter_def` is a catalog separate from templates | Enables cross-template trending over a parameter's whole history, including across superseded templates — the ALCOA++ "Traceable" lineage requirement. |
| Parameter definitions are deprecated, never deleted | Captured values reference them permanently; a 2027 record must still render its parameter name in 2044. |
| `PER_ASSET` repeat sections resolved at render time from an asset filter | Not compliance-derived. Adding a tank to the plant adds it to every relevant round with no template edit, which avoids a template change (and therefore an approval cycle) for a purely structural plant change. |

### Engineering notes (not compliance-derived)

| Note | Source |
|---|---|
| plpgsql compiles a `CASE` expression into a single SQL query and must resolve every record field it mentions, so referencing `new.section_id` in an untaken branch still fails with "record new has no field section_id". Use `IF`/`ELSE`. | Found by test 0005 failing on the shared `guard_frozen_version` trigger. |
| A plpgsql block with an `EXCEPTION` clause rolls back **every** statement it executed, not just the failing one | Found when a status transition issued before a deliberately-failing statement silently reverted. Relevant to any test that sets up state inside a `DO` block that also catches. |
| An exclusion constraint was chosen over PG18's temporal primary key for `template_version` | A composite temporal key `(template_id, effective_period WITHOUT OVERLAPS)` would push both columns into every foreign key referencing a version — sections, template parameters, and eventually every captured value. Identical guarantee, worse ergonomics. `asset_location` in 0004 uses the temporal PK, where it fits. |

## 2026-08-08 — Config-as-Code (build-order item 6, partial)

| Decision | Public source |
|---|---|
| Exactly one canonical representation, emitted identically by the designer and the CLI | Not compliance-derived, but load-bearing for 11.10(k): a change-control trail over configuration is only meaningful if two tools cannot disagree about what the configuration *is*. |
| Unknown YAML keys are an error rather than ignored | ALCOA "Accurate". A silently-ignored `percision:` produces a template that does not do what its author wrote and that no review would catch. |
| KeelExpr compiled at validation time against the template's own parameter codes | 21 CFR 11.10(f) operational checks. A rule that cannot fire is not a control, and a typo in a parameter code is indistinguishable from a working rule at runtime. |
| Diff is semantic: YAML formatting invisible, parameter order significant | Parameter order is the order an operator physically walks the round in, so it is process-relevant configuration; YAML indentation is not. |
| Signature meanings restricted to a controlled vocabulary | 21 CFR 11.50(a)(3): the signature manifestation must state the meaning (review, approval, responsibility, authorship) associated with the signature. Free text would not be controllable. |

### Engineering notes (not compliance-derived)

| Note | Source |
|---|---|
| A strict YamlDotNet deserialiser cannot also read a `kind` probe: every other key legitimately belongs to a type not yet selected. Two deserialisers are required — a lenient one for the probe, a strict one for the resource. | Found by the whole config suite failing on "Property 'metadata' not found on type KindProbe". |
| An abstract computed property gives the deserialiser nowhere to put the corresponding YAML key. `Kind` is now a settable bound property, with `ExpectedKind` as the type's own identity and a loader check that the two agree. | Found by "Property 'kind' not found on type ParameterResource". |

## 2026-08-08 — Entry and value capture (build-order item 7)

| Decision | Public source |
|---|---|
| Three timestamps: `observed_at`, `recorded_at` (server), `synced_at` | ALCOA "Contemporaneous" (MHRA GXP Data Integrity Rev 1, 2018; PIC/S PI 041-1) is precisely the gap between when a thing was true and when it was recorded. One timestamp cannot express it. |
| `late_entry_minutes` measured and flagged, never used to reject | Refusing a late entry destroys field data, which no regulation asks for and which guarantees operators route around the system. Flagging preserves both the data and the signal. |
| Corrections are new entries linked by `supersedes_id` with a mandatory reason; values are never updated or deleted | 21 CFR 11.10(e): record changes shall not obscure previously recorded information. EU GMP Annex 11 cl.9: the reason for change shall be documented. |
| Breach level classified at write time against the entry's own template version, then stored | ALCOA "Original"/"Accurate". Recomputing at read time would silently re-judge a historical reading against limits that have since changed — asserted by test E9. |
| `not_recorded_reason_code` required when a required parameter is blank | ALCOA "Complete": all data, including why something is absent. |
| `raw_value` kept alongside the converted `num_value` | ALCOA "Original" applies to the reading as taken. PIC/S PI 041-1: information originally captured in a dynamic state should remain available in that state. |
| Machine-source provenance columns (`quality_code`, `source_timestamp`, `source_node_id`, `source_seq`/`bd_seq`) | OPC UA `DataValue` carries StatusCode and SourceTimestamp; Sparkplug B carries seq/bdSeq. A bad-quality reading must never arrive looking good. https://reference.opcfoundation.org/specs/OPC-10000-1/full · https://sparkplug.eclipse.org/specification/ |
| `PER_ASSET` resolved against the live asset tree at render time | Adding a tank to the plant expands the round with no template edit, so a structural change needs no approval cycle. Asserted by test E8b. |
| Native monthly range partitioning instead of TimescaleDB | TimescaleDB has no Windows build, and it ships under the source-available TSL rather than an OSI licence — a problem for the air-gapped and government procurement this product targets. The schema stays pure PostgreSQL. |

### Engineering notes (not compliance-derived)

| Note | Source |
|---|---|
| PostgreSQL routes a row to its partition **before** firing the parent partitioned table's BEFORE ROW trigger, so a trigger cannot supply the partition key. `observed_at_utc` is therefore caller-supplied on `parameter_value`, and the trigger verifies it matches the entry instead of deriving it. | Found by test E1 failing with "no partition of relation parameter_value found for row … (observed_at_utc) = (null)". |
| A partitioned table cannot declare a single-column primary key at all — the inline `primary key` is rejected by `CREATE TABLE`, before any later `ALTER` could fix it. | Found applying 0012. |
| A foreign key to a partitioned table must reference its full key, so `supersedes_id`/`superseded_by_id` carry no FK; integrity is enforced by `keel.supersede_entry()`. | Consequence of the above. |
| Partitions inherit their parent's RLS policy, so `assert_rls_complete()` must exclude `relispartition` rows or every new partition reports a false breach. | Found when the RLS invariant failed after adding partitions. |

## 2026-08-08 — Shift and round scheduling (build-order item 8)

| Decision | Public source |
|---|---|
| Shifts defined in local wall clock + IANA zone, materialised to UTC instants; a fixed offset is rejected as a zone | RFC 3339 / ISO 8601: an offset describes one instant and carries no DST rules. https://datatracker.ietf.org/doc/html/rfc3339 |
| `PRESERVE_WALL_CLOCK` default: a 22:00–06:00 night is 9h on fall-back and 7h on spring-forward | ALCOA "Consistent" — chronological records with timestamps in the expected sequence. A fixed 8h assumption produces false missed-round reports twice a year. |
| `PRESERVE_DURATION` offered as an explicit alternative | Making the policy a documented configuration choice rather than an implicit behaviour is the difference between a decision and a bug. |
| Start/end UTC offsets stored per shift instance | On a transition night the offset differs between the two ends, and a printout must be able to say which applied. Draft Annex 11 §13 wants the time zone in a signature manifestation for the same reason. |
| A local start time inside the spring-forward gap is a configuration error | PostgreSQL silently maps a non-existent local time forward. Accepting it would move a shift boundary without anyone noticing. |
| Round steps due at real elapsed offsets from the shift start; a step past the shift end is skipped, not deferred | Scheduling a step into the following crew's watch would attribute it to the wrong shift and the wrong signatories. |
| `flag_missed_rounds()` is a swept function, not a trigger | "Missed" is a statement about the passage of time; nothing writes to the row at the instant it becomes true. |

### Engineering note

| Note | Source |
|---|---|
| The DST behaviour is entirely an ordering property: compute the local end by **naive** timestamp arithmetic, then convert to UTC. Converting first and adding the duration yields a fixed 8 hours and moves the local boundary instead. | Asserted directly by tests S2 and S3. |

## 2026-08-08 — Dart `keel_core` (build-order item 9a)

| Decision | Public source |
|---|---|
| Dart implementations of KCF and KeelExpr, running the **same** fixtures as .NET and PostgreSQL | 21 CFR 11.10(b) requires accurate and complete copies suitable for agency inspection. An offline verifier cannot depend on the database that produced the records, so agreement has to be demonstrated, not asserted. |
| Written from the specifications rather than translated from the C# | Two implementations derived from each other would prove nothing about the specification, which is the only thing an independent verifier can rely on. |
| Zero runtime dependencies | The package compiles into a mobile artifact for air-gapped plants; every dependency is an SBOM entry under the EU CRA and IEC 62443-4-1 SUM. |
| Own JSON reader preserving raw number text | Dart's `jsonDecode` parses numbers into `double`, which would silently destroy `0.1000000000000000055511151231257827` — the exact precision KCF exists to protect. |
| Hand-rolled `BigInt`-backed decimal instead of `package:decimal` | Consistent with the dependency-free rule. Because it is hand-rolled it carries a dedicated 18-test suite rather than relying on the shared fixtures to catch an arithmetic fault. |
| `Dec` raises `ArgumentError` (an `Error`) on a zero divisor, not an `Exception` | Dart separates programming faults from expected conditions. KeelExpr checks for a zero divisor first and raises `ExprEvaluationException`; reaching `Dec` with one means a caller skipped that check. |

### Engineering notes

| Note | Source |
|---|---|
| `BigInt.abs` is a **method** in Dart, not a getter. Calling it as a property silently yields a closure, which then stringifies into the output. | Found by the decimal suite failing with `Closure: () => _BigIntImpl`. |
| Do **not** edit source files with PowerShell `Get-Content -Raw` / `Set-Content`. On PS 5.1 this round-trip double-encoded UTF-8 (`15–17` became `15â€"17`) and added a BOM. Use the editor tooling, or `[IO.File]::WriteAllText` with `UTF8Encoding($false)`. | Corrupted two Dart files; caught by reading the result back rather than trusting the write. |

## 2026-08-08 — `matches()` pattern subset (closing the 9a divergence)

| Decision | Rationale |
|---|---|
| Replaced the regex evaluation timeout with a **compile-time grammar restriction** in both implementations | A timeout is not a specification. The same input would produce different answers on different hardware, destroying the determinism these specs exist to provide — and Dart's `RegExp` cannot express a timeout at all, so relying on one guaranteed the two implementations would disagree. |
| A quantifier may not be applied to a group containing a quantifier or an alternation | `(a+)+` and `(a\|aa)+` are the classic exponential-backtracking shapes. Excluding them keeps matching linear without needing to bound execution time. |
| The rule is deliberately conservative rather than clever | `(abc\|def)+` is rejected although it is in fact safe, because deciding that in general needs prefix-overlap analysis. A rule a template author cannot predict is worse than one that is occasionally strict; the rejection message names the rewrite. |
| Patterns validated when the expression is compiled, not when it runs | 21 CFR 11.10(k) makes templates controlled documents. An unsafe pattern is refused at authoring, so it can never reach a device and stall an operator mid-round. |
| `spec/tools/check_fixture_drift.py` compares fixtures **case by case** instead of `git diff` | The specs allow adding a case but not silently changing an expectation. A plain diff flags both identically, which trains people to ignore the guard. The checker now reports additions as fine, and fails only on a changed expectation or a removed case — a removed case being a contract an implementation is no longer held to. |

### Engineering note

| Note | Source |
|---|---|
| `\d` is not a valid **KeelExpr string escape**, so a pattern needing a backslash must be written `'BLR-\\d+'` in expression source. The lexer rejects `'BLR-\d+'` before the pattern guard ever sees it. | Found by the new fixture case failing in .NET — a genuine two-layer escaping subtlety now pinned by both a passing and a failing case. |

## 2026-08-08 — Offline sync protocol (build-order item 9b)

| Decision | Public source |
|---|---|
| Append-only outbox with client-generated UUIDv7 and `INSERT ... ON CONFLICT DO NOTHING` on the receipt | Exactly-once over an at-least-once transport. A retry returns the stored receipt rather than re-applying, which is what makes an offline device safe to retry indefinitely. |
| **No CRDTs and no last-write-wins.** Concurrent readings are two facts | 21 CFR 11.10(e): record changes shall not obscure previously recorded information. LWW would overwrite a supervisor's correction with a technician's reading when timestamps are close. Asserted by test Y3. |
| Typed receipts (`ACCEPTED` / `WAITING` / `REJECTED`) rather than a bare HTTP 200, immutable once terminal | The documented failure mode across incumbent products is silent loss — "sometimes the work being done by users doesn't save". A device must always be able to re-read what happened to an operation. |
| Clock skew flagged, never rejected; both device and server times retained | ALCOA "Contemporaneous" and "Original". Server time is authoritative; device time is metadata an auditor will ask about. Refusing a skewed write would lose field data. |
| A device counter that regresses quarantines the device | Indicates reinstall or tampered storage, after which the device's own ordering cannot be trusted. The monotonic counter, not the wall clock, is the authoritative device ordering. |
| Unregistered devices refused, and the attempt still recorded | 21 CFR 11.10(h) device checks to validate the source of data input; 11.300(d) requires attempted unauthorised use to be detected and reported. |
| `operation_receipt.device_id` has **no** foreign key to `device` | Deliberate. A referential constraint would make the ledger silent about the one class of event it most needs to show — an attempt from an unregistered device. |

### Engineering note

| Note | Source |
|---|---|
| The idempotency check must be the **first** thing `ingest_operation` does, before device validation or dependency resolution. Any earlier side effect would run twice on a retry. | Design consequence, pinned by test Y2. |

## 2026-08-08 — Electronic signatures (build-order item 10)

| Decision | Public source |
|---|---|
| A signature stores a hash over the canonical form of the record, computed via `keel.kcf()` | 21 CFR 11.70: signatures shall be linked to their records so they cannot be excised, copied or transferred to falsify a record by ordinary means. https://www.law.cornell.edu/cfr/text/21/11.70 |
| Manifestation carries printed name, time and **meaning**, plus username, role and IANA zone | 11.50(a): printed name, date and time, and the meaning associated with the signature, included in any human-readable form. The draft 2025 Annex 11 §13 additionally wants username, role and time zone. |
| Meaning is a controlled vocabulary tied to a permission, never implied by role | 11.50(a)(3) requires the meaning to be explicit; 11.10(g) requires authority checks, and signing authority is a distinct grant from write access. |
| Two identification components enforced by a `CHECK`, relaxed only inside a continuous session | 21 CFR 11.200(a)(1)(i)-(ii). |
| Identity verification and e-signature policy acceptance are preconditions | 11.100(b) identity verified before a signature is established; 11.10(j) individuals held accountable under their electronic signatures. |
| The performer of an entry cannot verify it | EU GMP Annex 11 cl.6: a second check by another operator for critical manually entered data. |
| An entry with attachments still uploading cannot be signed | Signing then would cover content the server does not hold, so the hash would not describe the record an inspector later retrieves. |
| Workflow status is driven by the signature rather than set independently | Status can never disagree with what was actually signed. |
| Signatures are append-only; only invalidation may be written afterwards | 11.70 plus 11.10(e). |

### Engineering note — the one that mattered

| Note | Source |
|---|---|
| **A refused signature must RETURN, not RAISE.** A plpgsql block with an `EXCEPTION` clause rolls back every statement it executed, so raising after writing the `SIGN_DENIED` audit row destroyed the record that 21 CFR 11.300(d) exists to require. `sign_entry` now returns a `keel.sign_result` and never raises for a business reason. | Found by test G2 asserting the denial was durable — it was not. The same plpgsql behaviour was already recorded from item 5, and it caused a genuine compliance defect here rather than merely a confusing test. |
| plpgsql has no nested function declarations, so the deny helper lives at top level; the forward reference from `sign_entry` is fine because bodies resolve at run time. | Found applying 0015. |
| psql does not interpolate `:variables` inside dollar-quoted blocks. | Found by test G3. |
| `ALTER TABLE ... DISABLE TRIGGER` requires table ownership, so a tamper simulation as `keel_app` is impossible. G8 was rewritten to change the covered content through a legitimate application operation instead, which is both runnable and a better test. | Found by test G8. |

## 2026-08-09 — Shift handover (build-order item 11)

| Decision | Public source |
|---|---|
| A handover is a two-signature exchange, not a log entry | 49 CFR 192.631(b): operators must establish a method of recording shift changes **and any hand-over of responsibility**. HSE OTO 96 003: handover is two-way, with both parties taking joint responsibility. https://www.ecfr.gov/current/title-49/subtitle-B/chapter-I/subchapter-D/part-192/subpart-L/section-192.631 |
| Three phases modelled literally: preparation, exchange, cross-check | HSE "Effective Shift Handover — A Literature Review" (OTO 96 003), the canonical UK regulator position. https://www.hse.gov.uk/humanfactors/topics/shift-handover.htm |
| Incoming must acknowledge each item individually before signing | HSE element 3 is cross-checking *by* the incoming personnel. A single blanket signature does not evidence that any item was actually read. |
| The same person cannot hand over to themselves | HSE's two-way / joint-responsibility principle. |
| Preparation time measured and a sub-five-minute handover flagged | Measurable only because both `prepared_started_at` and `finalised_at` are kept. HSE emphasises that handover must be adequately resourced and given sufficient time. |
| AUTO and CARRIED items cannot be deleted, only marked N/A with a reason | The most common handover failure in the literature is items silently dropping out of the log between shifts. |
| Carry-forward increments `age_shifts` and escalates priority at 2 and 5 shifts, becoming a blocking exception | Makes a stale item louder rather than letting it fade. |
| Handover content categories cover all fourteen HSE / API RP 1168 topics even where the source module does not exist yet | Fixing the vocabulary now means permits, isolations, overrides, alarms and incidents slot in without a schema change when item 13 lands. |
| `keel.handover_health` exposes dual-signed rate, prep time, carry age and blocking exceptions | These are auditable KPIs a paper logbook cannot produce, and per the market research they are what a process-safety manager actually buys. |

### Engineering note

| Note | Source |
|---|---|
| `GET DIAGNOSTICS x = ROW_COUNT` assigns an integer; declaring the target as `uuid` fails at run time with "invalid input syntax for type uuid". | Found by test H2. |

## 2026-08-09 — Inspection Export and the offline verifier (build-order item 12a)

| Decision | Public source |
|---|---|
| The bundle carries both a human-readable rendition and full-fidelity machine-readable data | 21 CFR 11.10(b): accurate and complete copies in **both** human readable and electronic form, suitable for inspection, review and copying by the agency. https://www.law.cornell.edu/cfr/text/21/11.10 |
| The complete audit trail is included in the export | 11.10(e): audit trail documentation shall be retained and be **available for agency review and copying**. An export without it is not a complete copy. |
| Signature manifestations appear on the HTML rendition | 11.50: the manifestation shall be included as part of any human readable form of the record. |
| The verifier **rebuilds** the canonical form from exported data rather than trusting one the database supplied | Independence. A verifier that checked the database's arithmetic against itself would prove nothing, and 11.10(b) exists so an agency can inspect a copy without the originating system. |
| The verifier opens no connection at all | Proven by `export-e2e.ps1` step 3, which points `PGHOST` at `no-such-host.invalid` before running it. |
| A file present in the bundle but absent from `checksums.sha256` is an error | It was added after the export was sealed, which is as serious as altering one. |

### Engineering note — the one that mattered

| Note | Source |
|---|---|
| **`SET LOCAL` has no effect outside a transaction.** The export ran without one, so `app.tenant_id` was never set, RLS matched nothing, and the command produced a silently EMPTY bundle **that still verified**. A silently incomplete Inspection Export is the worst failure this command can have. Fixed by wrapping the export in a transaction and then calling `keel.current_tenant_id()`, which raises when unset — converting a silent empty export into a loud failure. | Found by e2e step 2 reporting `entries: 0` while every other check passed. |
| `log_entry_observed_not_future` rejected a fixture dated in the future — the constraint working correctly, caught while writing the test. | e2e step 1. |

## 2026-08-10 — Device storage: a contract, and an honest gap

| Decision | Reason |
|---|---|
| **The store contract lives in `lib/`, not `test/`** | The store that ships is SQLCipher on a rugged Android device — it cannot be written in this repository or tested on this machine. What *can* be done is write down exactly what it has to do, in code, so the day it is written it is either provably correct or provably not. It is dependency free (no `package:test`) so any package can run it. |
| Three implementations, one definition of correct | In-memory, JSON Lines and SQLite all run the same eleven obligations. Without a shared contract the implementation used in tests and the one that ships to a plant get held to different standards, and the difference surfaces in the field. |
| `package:sqlite3` rather than Drift | The plan named Drift, and for a schema with relations it would be right. This is one append-mostly table read in its entirety at launch: an ORM and its code generator adds a build step, generated files and two SBOM entries to save about forty lines. Same library underneath, none of that. |
| `PRAGMA synchronous = FULL` | Durability over speed. An operator is not going to walk the round again because a write was still in the OS page cache when the battery died. |
| A settled operation is never deleted | The ledger has to show what happened to something, and "it is gone" is not an answer an operator can act on. |

### The encryption gap, and the check that keeps it from shipping silently

`PRAGMA key` is **silently accepted and ignored** by a plain SQLite build. A
device whose SQLCipher link failed therefore writes a plaintext database that
is indistinguishable from an encrypted one — until somebody pulls the device
apart.

`bootstrap()` reads the file header back: plain SQLite writes the ASCII
string `SQLite format 3`, SQLCipher encrypts from byte zero. A readable
header means the app **refuses to start**.

| | |
|---|---|
| **Proven here** | The storage behaviour — all eleven contract obligations against SQLite — and that the refusal fires. This machine has plain SQLite, which is exactly what a failed SQLCipher link looks like, so the refusal is exercised rather than merely written. |
| **Not proven here** | The encryption itself. There is no SQLCipher binary and no device to run one on. Saying "encrypted device storage: done" would be a claim with no test behind it. |

The check exists precisely because the gap is invisible: a build
misconfiguration produces an app that appears to work while writing regulated
process data to a device in the clear.

## 2026-08-10 — The queries behind the AI tools

The catalog declared 28 tools and had nothing to execute. This is what it
executes.

| Decision | Reason |
|---|---|
| **One dispatcher, not 28 functions** | The envelope — row cap, truncation flag, citations — must be identical for every tool. 28 copies is 28 chances for one to forget the cap or return rows with no source. One place to get wrong, one place to test. |
| Every result carries `sources` | The UI renders each number as a link to the records it came from. An answer with no way back to the record is what the Tulip reviewer meant by "not accurate, which is a red flag in a GXP regulated system". |
| Queries fetch `cap + 1` rows | So the envelope can SEE there was more and say so. Capping in SQL alone returns exactly the cap with `truncated: false` — an answer cut short claiming to be complete. Found by `db/tests/0017` Q4, which failed on the first implementation for exactly this reason. |
| No query takes a tenant argument | Every one relies on RLS and the session tenant. A query reading a tenant from the arguments would be one a model could point elsewhere. Asserted by a C# test that greps the migration. |
| An unknown tool **raises** rather than returning an empty envelope | Returning `[]` would make a typo look like "no results", which is the most misleading answer this system could give. |
| The catalog↔implementation drift is guarded from **both** sides | `db/tests/0017` asserts every name in `keel.ai_implemented_tools()` executes; `Keel.Ai.Tests` asserts that list and the catalog are the same set. Either alone lets one side grow. A tool a model can select and the server cannot run is worse than a missing tool: it fails at the last moment for no reason the operator can see. |
| Guarded actions return a preview and change nothing | There is no code path from any of them to a write, and Q5 asserts the record count is unchanged after one runs. |
| A round instance is joined to its asset through its **shift**, not a column | `round_instance` carries no asset: it belongs to a shift, and the shift carries the scope the round runs over. |

### And the mirror of an old trap

`0015` I10 and `0017` Q4 passed on a used database and failed on a fresh one:
both relied on rows other tests had created but never committed. The fix in
each case was to assert against data the test seeds itself — I10 against the
two assets it creates one per tenant, Q4 against four entries of its own.

This is the same failure as "only passes on a clean database", inverted, and
it is worth naming: **a test may depend on nothing but the schema and what it
puts there itself.**

### Two bugs in the tooling, again

| Bug | Consequence |
|---|---|
| `db-migrate.ps1`'s immutability error used `-f` on a concatenation without its own parentheses. **`-f` binds tighter than `+`**, so the format applied only to the final fragment — which has no placeholders. | The error said "Migration {0} has changed" without naming the migration, the applied checksum, or the current one. Every field it existed to report was missing. |
| The AI role check needed `SET ROLE`, which `keel_app` cannot do. | Moved into the superuser suite that already does it, rather than weakening the other checks by running the whole file as a superuser — a test that asserts what the AI role can see while running as a different role proves nothing. |

## 2026-08-10 — The sync API, and what only a real client could find

**The gate: a real Dart client, over real HTTP, against the real API, against
the real database — 120 operations captured offline, zero loss, zero
duplicates.**

### The defect it found, which is the whole argument for the suite existing

| Finding | Detail |
|---|---|
| `keel.operation_receipt.status` declares `ACCEPTED / DUPLICATE / WAITING / REJECTED`, and `keel.ingest_operation()` **never emitted DUPLICATE**. On a replay it returned the stored receipt verbatim, which says ACCEPTED. | Fixed in migration 0027. |
| Nothing was broken by it — de-duplication worked, and the server still held 120 receipts after 240 submissions. What was broken was the CONTRACT: the device's fake server modelled DUPLICATE because the protocol says so, and the real server did not. **The two disagreed, and only a run against the real thing could show it.** | That is what a fake hides, and it is the entire justification for `scripts/api-e2e.ps1` alongside the §C.8 matrix. |
| The stored row is deliberately unchanged: it says what happened to the **operation**, the response says what happened to this **submission**. Both true, different questions. It also leaves the dependency check — which looks for ACCEPTED in stored rows — untouched. | 0027, and `db/tests/0008` Y2 now asserts both halves. |

### Decisions

| Decision | Reason |
|---|---|
| Every API request runs inside a transaction, and the connection is not returned until `keel.current_tenant_id()` has answered | `SET LOCAL` has no effect outside a transaction. Without the assertion, `app.tenant_id` is silently unset, RLS matches nothing, and every request returns an empty result that looks like a correct answer. That bug already shipped an empty Inspection Export that passed its own signature check (2026-08-09); here it would happen on every call. |
| The tenant is derived from the device token, never supplied by the caller | A caller who could name their own tenant would be constrained only by RLS — a second line of defence that must never be the first. |
| The token is stored as SHA-256 and never in the clear; there is no way to show it again | A database dump must not hand over every device's credentials, and a system that can show you a token again is a system that stored it. |
| Bearer tokens are a second factor **behind** mutual TLS, not a substitute | The plan specifies mTLS with a pinned client certificate. That lives in the reverse proxy and the CA, not in this repo, and saying so is better than implying the bearer token is the whole story. |
| `authenticate_device()` is the only lookup that runs outside a tenant context | Authentication necessarily precedes knowing the tenant. It is SECURITY DEFINER with a pinned search_path and returns exactly the four fields needed to establish a context. |
| The audit trigger on `device_token` fires on issuance and revocation, **not** on a `last_used_at` touch | `keel.audit_capture()` refuses a write it cannot attribute — right everywhere else, and CIRCULAR here, because authentication runs before anyone knows who the actor is. The resolution is not to fabricate an actor: `last_used_at` is telemetry about a credential, not record content, and auditing it as a person's action would be a small lie told thousands of times a day. |
| A device may only speak for itself; an envelope naming a different device is refused per-operation, not for the batch | One bad envelope must not discard 119 good ones. |
| The API layer holds no protocol logic | Idempotency, device checks, clock skew and dependency parking all live in `keel.ingest_operation()` and are covered by the SQL suite. Logic duplicated in the API would be logic that could disagree with the database. |

### Two bugs in my own tooling, found the same way

| Bug | Consequence |
|---|---|
| **A Dart `main` returning an `int` does not set the process exit code.** The value is discarded and the process exits 0. | `api-e2e.ps1` read a refused sync as a success. Fixed by assigning `exitCode`. |
| **`dev-env.ps1` treated a single failed `pg_isready` as "the server is down"** and then ran `pg_ctl start` against a live data directory, which blocks until timeout. | A stale readiness probe became a seven-minute stall. Now it retries before concluding anything, and refuses to start a second postmaster over a running one — that path could corrupt the cluster, not merely waste time. |

### And a test that only passed on a clean database — the fourth time

`db/tests/0014` P3 asserted `count(*) where num_value = 9.20`. The moment
`api-e2e.ps1` began writing realistic readings into the same tenant, a second
9.20 appeared and the test failed. Scoped to its own `source_tag_source_id`.
Every other assertion in that file reads `machine_value_provenance`, which
filters to machine sources and was therefore immune; this one read
`parameter_value` directly. **A bare value is not a scope.**

## 2026-08-10 — Device outbox, sync engine and ledger (build-order item 9c)

**The gate: the full §C.8 test matrix.** The plan states that matrix *is* the
acceptance criteria for offline sync; all nine rows are green.

| Decision | Reason |
|---|---|
| The outbox and sync engine live in `keel_core` as pure Dart, with storage and transport as interfaces | What has to be right is the device's behaviour when the network misbehaves, and that is testable without a device, a network or a broker. Row 3 — a connection dropped *between* the server applying an operation and the device hearing about it — cannot be produced against a real network, and it is the row that decides whether the protocol is idempotent in practice or only on paper. |
| Device ordering is a persisted counter, never the wall clock | A tablet whose clock jumps back six hours would otherwise emit operations that appear to precede ones already sent. Written before the operation, so a crash can waste a number but never reuse one. |
| The counter is recovered from the operations if its own file is lost | A reinstall restored from backup would otherwise reuse sequence numbers, and the server treats a regression as tamper and quarantines the device (SQL test Y7). |
| Client-generated UUIDv7 is the idempotency key | The server's entire dedup is `on conflict (id) do nothing`: exactly-once semantics over an at-least-once transport in one statement. Time-ordered so an outbox sorted by id is in event order even after the clock has been corrected. |
| A batch that throws goes back to `pending` and **stops** | The link is down; hammering it helps nobody. Resending is safe because of the idempotency key, so nothing is lost by stopping. |
| An operation sent with no receipt returns to `pending` | The server may or may not have applied it. That ambiguity is exactly what the idempotency key exists to resolve, and resending settles it either way. |
| `REJECTED` is terminal and is not retried | Retrying forever would bury the one thing the operator needs to see. Silent drop is the failure behind "the work being done by users doesn't save" in the incumbent review corpus. |
| The file store is append-only JSON Lines, later records superseding earlier | A crash mid-write can lose the tail but cannot corrupt what came before; a truncated final line is discarded on load rather than taking the file with it. On a device this becomes SQLite under SQLCipher — same shape, same tests. |
| Dependencies are topologically ordered on the device | The server would park an out-of-order operation as `WAITING` and the device would have to come back. Ordering here turns a round trip into none. A cycle degrades to monotonic order rather than hanging. |
| Capture confirms **"Saved on this device"**, never "sent" | Those are different things, and a confirmation that says "sent" when the device has no connection is the lie that costs the operator's trust the first time they check. Asserted by a widget test. |
| The ledger is a top-level screen with the pending count on the tab | Every incumbent's version is absent or a spinner. An operator who can see eleven pending, oldest nine hours, one refused because a registration lapsed, will act. One who sees a spinner will not. |
| Every ledger state carries a reason in words and, where there is one, a remedy | A reject code on its own tells an operator nothing and a support engineer everything, which is backwards. |

### Not yet wired

| Item | Reason |
|---|---|
| The HTTP transport against `/sync/operations` | An implementation of `SyncTransport`, which the matrix already exercises through a fake that models the server's dedup exactly. |
| SQLCipher-backed storage | An implementation of `OutboxStore`. The JSON-Lines file has the same crash semantics and runs the same tests. |
| QR/NFC scan, geofence, DataWedge | Device integration, and the plan is explicit that this is a hardware decision to be made against the customer's actual rugged device rather than guessed at. |

## 2026-08-10 — Limit Replay (build-order item 16)

**The gate: the replay matches a hand-computed control period.**

| Decision | Reason |
|---|---|
| **Both sides are recomputed** — the baseline under today's limits, the proposal under the proposed ones | A captured value keeps its capture-time classification (0012, test E9), which is correct for the record and useless as a baseline here. Comparing stored `breach_level` against a freshly computed proposal folds every limit change since capture into the number and attributes it to the proposal. The engineer would be shown a number that is not the answer to the question they asked. `db/tests/0016` R2 moves a limit after capture and asserts the replay is unmoved. |
| Both sides go through `keel.classify_breach()`, the same function capture uses | A replay with its own classifier would be measuring something else. |
| Expectations in the test are worked out on paper and written into the file header | The gate is "matches a hand-computed period". Checking a replay against another query would only prove the two queries agree. |
| Superseded and voided entries are excluded | A correction is a new row and the original stays readable. Both describe the same observation, so counting both inflates the replay. R4. |
| The output breaks down by asset, shift and local hour | "47 more breaches" is not something a shift manager can act on; "31 of them on BLR-02 between 02:00 and 06:00" is. Local hour, not UTC, or the night shift appears in the wrong bucket. |
| The output reports consequences (deviation records, documented responses), not only counts | That is what the disagreement is actually about. A SPEC breach raises a deviation and may block shift close; an ACTION breach requires a documented response. |
| A `--set` with no value, or an unknown limit name, is refused | A replay with nothing proposed measures nothing, and reporting "no change" would look like a result. |
| A NULL proposed limit means "leave this tier alone", not "remove it" | An engineer proposing one threshold means the others stay. Making the common case remove limits would be dangerous. |
| The shift is resolved by covering the instant on the smallest asset scope, not from a column on the entry | `log_entry` carries no shift id, and that is right: an entry belongs to a *moment*, and which shift that moment fell in is a property of the schedule. Shifts are scoped to a site or area and readings to a unit beneath it, so the join is over the asset tree with the most specific scope winning. |

## 2026-08-10 — The web console (build-order item 17)

Scope changed on request: live plant data deferred, manual capture and
reporting brought forward, because a client is waiting for a demo.

| Decision | Public source / reason |
|---|---|
| Server-rendered Razor Pages inside the existing `Keel.Api`, not a separate SPA | One `dotnet run` produces the sync API and the console together, so on-premise ships one artifact instead of two and there is no npm toolchain in the customer's change-control process. The plan's Angular front end remains the right answer when a designer surface exists; it is not the right answer for the first demo. |
| Password hashing is PBKDF2-HMAC-SHA256, 600 000 iterations, 16-byte salt, 32-byte output | OWASP Password Storage Cheat Sheet gives 600 000 as the PBKDF2-SHA256 floor. https://cheatsheetseries.owasp.org/cheatsheets/Password_Storage_Cheat_Sheet.html — Argon2id would be preferable but has no in-box .NET implementation, and a hand-rolled or unvetted dependency in the credential path is the worse trade. The stored format carries its own iteration count, so raising the floor later rehashes on next sign-in rather than requiring a migration. |
| The same failure text for an unknown username, a wrong password and a locked account | Distinguishing them is a username oracle, and a plant's usernames are its staff list. The distinction is recorded in the audit trail, where it belongs, not returned to the browser. |
| Signing re-asks for the password by default | 21 CFR 11.200(a)(1) requires both identification components on a signature; single-component is permitted only for subsequent signings **during a single continuous period of controlled system access**. Defaulting to the exception would be the wrong way round. |
| A refused signature **commits** | The refusal writes a `SIGN_DENIED` audit row. Rolling back would destroy the record that somebody attempted an unauthorised signature, which is exactly what 11.300(d) requires be captured and reported. |
| `/config` is read-only | A `template_version` in force is never edited, and publishing requires a signature from someone other than the author — a database constraint, not a convention. Building that flow properly is more than a list screen, and a Save button that failed would be worse than no Save button. Changes go through `keel apply` / `keel promote`. |
| Reports stream CSV rather than buffering | A month of a busy plant is hundreds of thousands of rows; building that in memory to hand to a browser is how a report takes a server down. |
| CSV fields beginning `= + - @` are prefixed with an apostrophe | CSV formula injection: a parameter named `=cmd\|...` is remote code execution waiting for someone to click "enable content". https://owasp.org/www-community/attacks/CSV_Injection |
| The printable record is HTML and CSS, printed from the browser | The plan's Gotenberg track needs Docker, which is not available here. HTML satisfies 11.10(b)'s "human readable form", needs nothing installed to open, and — the actual differentiator — is a file the customer can edit, unlike an RDL. |

### Three defects the console end-to-end found, and one it did not

| Finding | Detail |
|---|---|
| **`VerifyPasswordAsync` refused every correct password.** It ran `select password_hash from keel.app_user where id = @id` on a pooled connection with no `app.tenant_id`, so row-level security returned no rows, the hash came back null, and every signature was refused. Sign-in worked because it goes through `keel.lookup_user_for_login`, which is `SECURITY DEFINER`. | The class comment already warned that two verification paths could drift. They had. Fixed by requiring the tenant and setting it `LOCAL` inside a transaction — which also makes verifying a user id from another tenant impossible rather than merely unlikely. |
| **Sign out returned 400 for every real user.** `<form method="post" action="/login?handler=SignOut">` — the ASP.NET form tag helper only writes the hidden antiforgery token when it is driving the form, and a bare `action=` attribute means it is not. | Fixed with `asp-page` / `asp-page-handler`. Found only because the harness posts forms the way a browser does, with tokens read from the rendered page rather than the check disabled. |
| **`open_session` and `close_session` wrote to an audited table with no actor.** Same circular dependency as `device_token` in 0026: `keel.audit_capture()` refuses a write it cannot attribute, and authentication necessarily runs before the actor is known. | Resolved by noticing where the actor *does* exist. By the time a session is opened the person is identified, so the context is set and the write is audited normally. The one place there genuinely is no actor — a failed login against a username that may not exist — is exempted in migration 0030, and only for the two rate-limiting columns, expressed as a whole-row comparison with those keys subtracted so a newly added column is audited by default. |
| **`LOGIN` was not an allowed audit action** while `LOGIN_FAILED` was. | Migration 0031. A trail of nothing but failures cannot answer "who was logged in when this happened", which 21 CFR 11.10(d) and Annex 11 cl.12 both need. The check constraint caught it at the point of writing, which is the argument for enumerating actions rather than accepting free text. |
| **The harness itself reported 21 passes while nothing was being signed.** Assertions searched the page for "Performed By" and the signer's name; the meaning dropdown lists every meaning on offer and the topbar prints the signed-in user's name on every page. The page chrome was satisfying them. | Now it counts rendered `<div class="sig">` blocks and audit table rows, runs under `$ErrorActionPreference = 'Stop'`, and refuses to report success unless all 21 checks executed. The lesson generalises: **an assertion the page chrome can satisfy is not an assertion**, and a harness that can pass by doing nothing is worse than no harness. |
| **`demo.ps1` had never worked.** `do \$\$ ... end \$\$;` inside a PowerShell double-quoted here-string: the backslash is not an escape character in PowerShell, so psql received `\$` and reported "invalid command". | Fixed with backtick escaping. It went unnoticed because the script's error path discarded psql's stderr and threw `seeding failed:` with nothing after the colon. Both are fixed; the second is why the first survived. |

## 2026-08-11 — The console redesign, and plant setup

Prompted by a blunt and accurate piece of feedback: 51 database tables, 11 web
pages, 2 mobile screens. A strong engine and almost no car. Recorded here
because the sequencing mistake is worth remembering — building bottom-up in the
plan's order meant items 1–16 were all infrastructure, and the console arrived
in one push at the end. For a product that has to be shown to somebody, that is
the wrong order to build in.

| Decision | Reason |
|---|---|
| **Light by default, and not by asking the operating system** | It followed `prefers-color-scheme`, so a plant whose IT standard image ships dark saw a dark logbook in a meeting with their quality manager. Dark is now an explicit choice stored on the root element; nothing else switches it. |
| Petrol teal as the accent, not the indigo-to-violet default | It is a marine and industrial colour, and it leaves the entire warm half of the spectrum free for severity — the one thing on screen that must never be confused with branding. |
| Sidebar grouped by **job**, not by table | Operations, Reports, Setup. An operator records, a supervisor checks and signs, an engineer configures. Three jobs, three groups. |
| *Capture → Record a reading; Review → Sign off; Configuration → Plant setup* | The old labels were the developer's vocabulary. "What would a client do with Capture" was a fair question with no good answer. |
| A demo template with **three sections, eleven parameters, five data types** | The single-numeric-field demo taught anyone who saw it that the product does one thing. The form renderer was fine; the data was threadbare, and only one of those is a defence. |
| Booleans and short pick lists render as side-by-side choices, not dropdowns | On a tablet in a gloved hand a menu is three interactions and a row of buttons is one; and pass/fail read together is clearer than pass/fail read one at a time. |
| The "I could not take this reading" box folds away | Eleven always-visible "why not" boxes make a form look like it expects to be failed. `<details>` keeps it one click away with no script, and opens itself when a reason already exists. |
| Capture and correction share **one** field loader and renderer (`TemplateForm`, `_Field.cshtml`) | They had separate implementations, and a parameter type that rendered on one and not the other was a bug waiting for a customer to find. |
| Equipment and parameters are **deactivated, never deleted** | Records point at them for as long as the records are kept, which for a regulated plant is decades. Deleting orphans the history; reusing the code afterwards silently reattributes somebody else's readings. |
| A parameter's **code** cannot be changed after creation | It is the identity that records, exports and the config repository refer to. A name changing is a rename; a code changing is a different thing wearing the same history. |
| The parameter editor refuses an alert limit outside its action limit | A value could then be past the action limit without ever having been an alert, and the three tiers stop meaning what the screen says they mean. |
| Editing a limit does **not** reclassify readings already taken | Each value carries the verdict it was given at the time, because a record has to say how it was judged then, not how it would be judged now. The screen says so, and points at `keel replay` for the other question. |
| Pick-list options carry `is_deviation` | An operator selecting "Fail" starts the deviation workflow without having to remember to. That is the difference between a process that works on a quiet Tuesday and one that works at 3am. |
| Units carry `si_factor` / `si_offset`, not just a name | It is what makes bar-to-psi reporting, cross-site comparison, and unit-mismatch detection at config time possible. Storing "bar" as a label makes all three impossible. |
| `/setup/templates` stays read-only | A version in force is immutable and publishing needs a second person's signature — both database constraints. A builder that respected all of it is real work; a Save button that could not publish would be worse than none. The screen says why rather than hiding it. |

### What the end-to-end found this time

`/setup/assets/new` returned 500 on every request: `@ex` appeared only inside
`is null` and an equality within a subquery, and Postgres could not infer its
type — "could not determine data type of parameter $1". The add-equipment
screen had never rendered. The suite caught it on the first run because the new
checks create an asset and a parameter *through the browser* rather than
asserting the list page draws. A CRUD screen that is only tested by reading is
not tested.

## 2026-08-10 — Corrections, permissions, and Excel export

| Decision | Public source / reason |
|---|---|
| Correcting a record from the console writes a **new entry** and supersedes the old one; there is no UPDATE | 21 CFR 11.10(e): record changes "shall not obscure previously recorded information". The old value must still *be* there, not merely be described in a log. It reuses `keel.supersede_entry`, the same operation the device performs offline as `ENTRY_CORRECT`, so two people correcting the same reading are two corrections rather than a merge conflict. |
| A correction requires **both** a reason code from a fixed list and free text | EU GMP Annex 11 cl.9 requires the reason for a change to be documented. A code can be counted — "how often are we correcting transcription errors on this round" is a question a plant should be able to answer — and free text explains. "Corrected" on its own is not a reason. |
| Every reading is rewritten to the correcting entry, not only the changed ones | A partial record would make "what does this round say now" a question you answer by merging two rows in your head. |
| Correcting an already-superseded record is refused | The chain would fork, and "what does this record say now" would stop having one answer. |
| Signatures stay on the original and are **not** carried forward | They attest to what that record said. The correction starts unsigned. |
| The correcting entry is re-classified by the database on the way in | Otherwise a correction is recorded but not evaluated. The e2e asserts 10.8 (ACTION) corrected to 10.2 comes back ALERT, and that the breach report drops the superseded row and carries the new one. |
| `entry.correct`, `entry.review`, `console.config`, `report.run` gate their pages; the nav hides what would refuse you | 21 CFR 11.10(d) limits system access to authorised individuals. The permission is declared on the page class, not checked inside each handler — a per-handler check fails open when somebody adds a handler and forgets, this one fails closed. The 403 **names** the missing permission, so the first conversation about it is the right one. |
| Permissions are resolved on **every request**, not stamped into the session | Revoking a role has to take effect now, not at the end of a twelve-hour shift. |
| A hand-written OOXML writer instead of ClosedXML or EPPlus | Both build the whole workbook in memory, which is the failure mode the plan already flagged for reports. EPPlus is commercial for this use. And every dependency in an on-premise product enters the customer's change control, SBOM and CVE scanning. An `.xlsx` is a zip of five XML parts. |
| Excel export alongside CSV | CSV loses the type: a plant in a comma-decimal locale opens one and 10,8 bar becomes one hundred and eight. A workbook removes the guess. Both come off the same rows as the page. |
| Spreadsheet cells beginning `= + - @` are prefixed with an apostrophe, in XLSX as well as CSV | "It is a workbook, not a CSV" is not a defence against somebody clicking enable content. https://owasp.org/www-community/attacks/CSV_Injection |
| The `.xlsx` response opts into synchronous IO explicitly | .NET's `ZipArchive` has no asynchronous write path at all — closing an entry writes its data descriptor through `Stream.Write`. Kestrel forbids sync IO by default and is right to, so the opt-in is per-response rather than the global switch that would silently cover every handler. Streaming still buys the memory bound; it does not buy asynchrony, and the comment says so. |
| **The demo now has its own tenant** | `demo.ps1` seeded `BLR-01`, `steam_pressure` and `boiler-hourly-round` into `FIXTURE_A` — the same tenant, and the same codes, that `db/tests/0001` and `0005` insert. Running the demo made two SQL suites fail on unique-constraint violations. The collision had been latent since the demo was written and only surfaced when the PowerShell escaping bug that stopped it running was fixed. A demo plant is a different plant; separating them also exercises multi-tenancy instead of pretending fixture data and demo data are one site. |

## 2026-08-09 — AI tool layer and eval harness (build-order item 15)

| Decision | Public source / reason |
|---|---|
| **The model never emits SQL.** It selects a tool and fills typed arguments. | Production text-to-SQL reaches 70–85% reliability only by exposing 5–10 curated views; semantic-layer approaches measure far higher. More to the point, there is no code path from model output to a query, so this is a property of the architecture rather than of the prompt. |
| No tool writes; the three guarded actions all end with a human | Refusal by construction. Keeping the model on the exploration side of the validation boundary means no one ever owes a CSA validation of a language model. FDA CSA final guidance, 24 Sep 2025. |
| `tenant_id` is not a tool argument | It is injected from the session. If a tool declared one, a model could name a tenant and the only thing between that and a cross-tenant read would be RLS — a second line of defence, not a first. |
| A forbidden or invented argument is **refused**, not dropped | Silently dropping it lets a model's misunderstanding produce a confident answer to a different question. |
| A timestamp without an offset is refused | Consistent with every other boundary in the system. A naive timestamp from a model is a guess about which timezone the plant is in. |
| A requested `limit` may lower the row cap and never raise it | The cap is the server's. `truncated` travels with the data, because a truncated answer claiming to be complete is worse than no answer. |
| Vocabulary retrieval is over the **parameter catalog**, not the DDL | In this domain the hard problem is that the operator says "MS pressure" and the tag is `steam_pressure` — a vocabulary problem, not a join problem. |
| The resolver is lexical and deterministic, not embedding-based | Three reasons in order: (1) it can be scored, so the number does not move when a model is swapped, which is the only way to attribute a change to the model; (2) it is the floor any embedding layer must beat before a vector store in every on-prem install is earned; (3) it runs air-gapped with no GPU. |
| The resolver returns ranked candidates, never one answer | Picking silently between "reactor pressure" and "steam pressure" reports the wrong vessel with complete confidence — worse than returning nothing, because nothing prompts a question and a wrong answer does not. |
| The vocabulary is a **view over live configuration**, not a materialised copy | A parameter renamed this morning must be findable by its new name this afternoon. A stale vocabulary is how an assistant answers confidently about a tag that no longer exists. Asserted by I6. |
| The AI role cannot write its own tool-call log | A compromised AI connection must not be able to forge or suppress the record of what it asked. The application writes it on the AI's behalf. Asserted by I4b and I5b. |
| Refused calls are recorded, not dropped | 11.300(d): attempted unauthorised use is to be reported. An assistant that tried something and was refused is exactly that. |
| The eval expectation for a bare `"press"` was **wrong and was changed** | It expected `steam_pressure`. The term genuinely matches several pressures, and forcing an answer is the failure the resolver exists to prevent. It is now an *ambiguity* case, scored separately: the correct behaviour is to offer candidates. Changing an expectation to match an implementation is normally a smell; here the implementation was right and the expectation encoded a behaviour the design rejects. |

### What is not proven here

| Item | Reason |
|---|---|
| The tool-selection score | Needs a model endpoint, and this repo does not reach out to one. What *is* asserted: every expected tool exists, every expected argument is declared by that tool, every enum value is allowed, all 28 tools have a case, and the suite is large enough that one failure cannot move the number by more than 2 points. An eval set that has rotted against the catalog reports a score about nothing. |
| The tools' query implementations | The catalog and its guardrails are the safety-bearing part and are complete. The parameterised queries behind each tool are not yet written; the tool layer as shipped validates and logs but has nothing to execute. |

## 2026-08-09 — Edge provenance (build-order item 14)

**The gate: a DDEATH covering a window marks the values in it stale.**

| Decision | Public source / reason |
|---|---|
| **Staleness is derived at read time, never stamped on the value** | Forced by `keel.parameter_value` being immutable (0012, tests E3a/E3b) — there is no row to flag. It turns out to be the better design anyway: a late death certificate covers its window retroactively with no backfill and no job that can forget to run. Asserted by `db/tests/0014` P4. |
| `AFTER_DEATH` and `NO_SESSION` are distinct verdicts | One means we know the publisher had gone; the other that we never knew it was there. Collapsing them would discard the stronger evidence. |
| A Sparkplug death carrying an older `bdSeq` than the live session is ignored | Sparkplug B uses `bdSeq` to identify the session precisely so a late-delivered MQTT Will cannot close a session that has already been reborn. Acting on it would kill a healthy session and mark good readings stale. |
| `seq` arithmetic is modular over one byte | Sparkplug B defines `seq` as 0–255 wrapping. Treating it as an int reports a gap of −255 on every wrap — the reason gap detection gets disabled in practice. |
| A sequence gap makes its window untrustworthy rather than merely noted | The claim being made to a regulator about a machine-recorded trend is continuity. Messages were lost, so that claim cannot be supported for that window. |
| OPC UA severity is read from bits 30–31, as unsigned | OPC UA Part 4. Every Bad code has the top bit set, so it is negative once stored in a signed 32-bit column — which both PostgreSQL `integer` and .NET `int` are. Comparing naively classifies every Bad status as Good: a dead transmitter becomes a plausible 0.0 bar reading. `db/tests/0014` P5 and `OpcUaStatusTests` both pin it. |
| `Uncertain` is stored and shown but not usable as a process value | The instrument is saying it does not stand behind the number. Recording it as a measurement launders a warning into evidence. |
| A missing StatusCode is `UNKNOWN`, not `GOOD` | A source that supplied no quality has told us nothing. Defaulting that to Good is how an unqualified number becomes a measurement. |
| The collector's Purdue level is a recorded field | A collector claiming L2 is a finding, not a configuration. It is the first thing a plant's security architecture review asks. |

### Deferred, and why

| Item | Reason |
|---|---|
| OPC UA and MQTT transport, PI connector, local buffer | They need a broker and an OPC UA server to test against. An untested transport claiming to preserve provenance would be worse than an absent one — the provenance model is the part that has to be right, and it is testable without either. |
| Signed collector configuration is modelled but not exercised | `edge_collector.config_hash` / `config_signature_id` exist so the collector can verify configuration before applying it; nothing publishes configuration yet. |

## 2026-08-09 — Beachhead modules (build-order item 13)

**The gate: an overdue proof test blocks shift handover.** That sentence is why
these four modules are one piece of work rather than four forms.

| Decision | Public source |
|---|---|
| Bypassing a safety function must be authorised, time-limited and covered by compensating measures — enforced by CHECK constraint | IEC 61511-1 cl.11.8.5 and cl.16.2 require procedural control of bypasses with compensating measures for the duration. OSHA PSM 1910.119(f)(4) requires safe work practices controlling such activities. |
| An override past its expiry stays ACTIVE and becomes OVERDUE rather than auto-closing | The protection really is still bypassed. Auto-closing would make the register assert something false, which is the failure it exists to prevent. "Temporary" bypasses that quietly became permanent recur throughout major-accident investigations. |
| Authorisation is a signature by someone other than the requester; extensions are bounded at two | One person may not both want a protection removed and permit it. Past the extension limit the correct answer is a fresh risk assessment, not another quiet extension. |
| **A failed proof test does not restart the interval** | IEC 61511-1 cl.16.3 ties the interval to the PFDavg calculation. A test that found the function broken is evidence it was *unavailable*, not evidence it was *checked*. This is the single most consequential rule in the module. |
| A failed test sets the function IMPAIRED, and an impaired function with no active override is escalated | The override register is where "the protection is gone, and here is what covers the risk" lives. Joining the two by foreign key rather than by procedure is the point of building them together. |
| As-found / as-left recorded per element, not per function | "The trip worked" is not a proof test result. Which element was drifting, and what it read *before* anyone adjusted it, is what feeds the next SIL review — and it is destroyed the moment somebody turns a screw. |
| Proof test coverage is recorded | A partial-stroke test is not a full test; recording 100% when it was 70% inflates the SIL claim by exactly the difference. |
| The five 1910.119(j)(4)(iv) fields are implemented verbatim and all NOT NULL | The rule enumerates them: date, name of the person, serial number or other identifier, description of the test, results. A record missing any is not the record the rule asks for. https://www.osha.gov/laws-regs/regulations/standardnumber/1910/1910.119 |
| Deficiency handling is a state machine with no "open and still running" state | 1910.119(j)(5) is a genuine either/or: correct before further use, *or* document the necessary means taken to assure safe operation. A temporary authorisation therefore requires compensating measures **and** an expiry, signed by someone other than whoever raised the deficiency. |
| Closing a deviation takes two people | EU GMP Annex 11 cl.6 second check. The investigator states the cause; someone else confirms the answer is adequate. |
| Blocking exceptions are configured per schedule pattern, defaulting to all of them | A plant that wants to hand over across an overdue proof test should have to say so explicitly, and have that choice recorded. Removing the blocking rule does not remove the item from the handover. |

### A defect found while extending the signature machinery

| Finding | Detail |
|---|---|
| **`keel.signature_state()` reported VALID for any signature whose record was not a log entry.** It compared `content_hash` against `keel.entry_content_hash(record_id)` unconditionally; for a handover signature that returns NULL, `content_hash <> NULL` is NULL, the WHEN is not true, and the CASE falls through to `ELSE 'VALID'`. So the two signatures carrying Responsibility Transferred and Responsibility Assumed had been reported as verified since 0016 while never being checked. | Fixed in 0019: `keel.record_content_hash()` dispatches on `record_type`, and an unknown type returns **UNVERIFIABLE**, never VALID. `db/tests/0013` B18 is the regression: it walks every non-entry signature and fails if any is unverifiable. |
| `keel.deny_signature()` filed every refused attempt against `entity = 'log_entry'`. A denied override authorisation would have landed in the audit trail pointing at a log entry that does not exist. 11.300(d) wants attempted unauthorised use reported; an alert naming the wrong record is not that. | Fixed by an entity-aware overload; the five-argument form still means `log_entry`, so 0015's call sites are untouched. |

**The general lesson:** a NULL comparison inside a boolean CASE silently takes
the ELSE branch. In verification code, where the ELSE branch means "fine",
that turns an unanswerable question into a reassuring answer.

## 2026-08-09 — Audit digest v2: the fixture found a collision

Written to close the "no conformance fixture" open item. It did not merely
document the digest; it broke it.

| Finding | Detail |
|---|---|
| **The v1 digest was not injective.** Two different audit events could produce identical digest inputs, identical hashes, and therefore an alteration the chain could not see. | Demonstrated against the live implementation before anything was changed. |
| **The mechanism.** v1 joined 24 fields with U+001E and justified it by claiming the separator could not occur inside a rendered value. PostgreSQL `text` may contain U+001E, and ten of the covered columns are free text. Injecting a separator into one field *adds* one to the concatenation and is caught — but a separator injected into one field can be **compensated** by one injected into another, leaving the field count and separator count unchanged. `actor_printed_name`, `actor_username`, `actor_role`, `source` are four adjacent free-text columns, which is all it takes. | A: `Nadia␞n.operator` / `OPERATOR` / `UI` / `API`. B: `Nadia` / `n.operator` / `OPERATOR␞UI` / `API`. Both render `Nadia␞n.operator␞OPERATOR␞UI␞API`. Same hash `94fcc018…`. |
| **The consequence.** The two events differ in *who performed the action*. Someone with `UPDATE` on `keel.audit_event` could rewrite the attribution of an audited action without breaking the chain or any checkpoint signature — defeating 21 CFR 11.10(a), "the ability to discern invalid or altered records". | https://www.law.cornell.edu/cfr/text/21/11.10 |
| **The fix: length-prefixing, not escaping.** Every field renders as `<octet-length>:<value>`. An escape table is a second specification two implementations must agree on character by character, and getting it subtly wrong is the classic way canonicalisation bugs survive review. A byte count has no edge cases. | Migration 0018, `spec/audit-digest.md`. |
| **Octets, not characters.** `length()` counts characters, .NET `String.Length` counts UTF-16 code units, and neither equals the byte count for non-BMP text. Only the byte count is portable — fixture case `non-bmp` pins it, asserted from both sides. | Spec §3. |
| **v1 is not kept.** Crypto-agility normally argues for keeping old versions verifiable, but a digest with a known collision must not stay reachable. Nothing was deployed, so this is a replacement rather than a v3-alongside-v2. The dev database is recreated; after first release it would not be. | Spec §7. |
| The fixture table tripped `assert_rls_complete()` because it had a `tenant_id` column. Renamed to `event_tenant_id` rather than exempting it — a carve-out is how that invariant would eventually die. | Migration 0018. |

**The general lesson, recorded because it will recur:** the delimiter argument
("this byte cannot appear in the data") is a claim about *inputs*, and a
canonicalisation must not depend on one. Length-prefixing depends on nothing.

## 2026-08-09 — Offline audit-chain verification, and a cross-tenant leak it exposed

### The leak

| Finding | Detail |
|---|---|
| **Every view in the `keel` schema returned every tenant's rows.** A PostgreSQL view executes with its OWNER's privileges unless created with `security_invoker = true`. These views are owned by the migration role, a superuser, and a superuser bypasses row-level security unconditionally — `FORCE ROW LEVEL SECURITY` constrains the *table owner*, not a superuser. Six views: `checkpoint_verification`, `entry_value_rendered`, `handover_health`, `signature_manifestation`, `sync_ledger`, `template_parameter_resolved`. | Fixed in migration 0017. https://www.postgresql.org/docs/18/sql-createview.html |
| **How it surfaced.** An Inspection Export for tenant A came out carrying tenant B's signed audit checkpoints — a regulator would have been handed another company's records inside a signed, verified, tamper-evident bundle. Nothing about the export query was wrong: it relied on RLS, and RLS was not there. | `export-e2e.ps1` step 3, reporting head-hash mismatches against checkpoints that turned out to belong to a different tenant. |
| **The fix is an assertion, not a patch.** `keel.assert_view_security()` fails the migration if any view lacks the flag, and reports materialized views unconditionally — a matview cannot enforce RLS at all, so one over a tenant-scoped table is a leak by construction. `db/tests/0011_view_tenancy_test.sql` additionally compares every view against its base table under each tenant. | A rule nobody can forget beats a rule everybody must remember. |

### Offline audit-chain verification

| Decision | Public source / reason |
|---|---|
| The verifier recomputes the audit hash chain rather than merely displaying it | 21 CFR 11.10(e) requires audit trail documentation to be **available for agency review and copying**. An audit trail nobody can check is a text file. https://www.law.cornell.edu/cfr/text/21/11.10 |
| `Keel.Export.AuditDigest` reimplements `keel.audit_digest_input()` independently | Same principle as KCF and `entry_canonical`: a verifier that checked the database's arithmetic against itself would prove nothing. Migration 0008 had already rebound the digest off `jsonb::text` to KCF precisely so this was possible; the stale note in 0006 saying otherwise is corrected in 0017. |
| Removal is detected as an **ordinal gap**, not by a count | `chain_ordinal` is dense by construction — the chainer assigns it walking `seq` order — so gaps in the underlying `bigserial` from rolled-back transactions never look like tampering, while a genuine removal always does. |
| The audit trail is exported by **ordinal range**, not by timestamp | `chain_ordinal` follows `seq`, which for concurrent writers is not exactly `occurred_at` order. Filtering by time can therefore skip an ordinal, and a skipped ordinal is precisely what the verifier reports as a missing event. The window is converted to the ordinal span it touches — denser than asked for, never sparser. |
| Export **refuses** rather than exporting unchained events | An unchained event carries no hash, so exporting one produces an audit trail the verifier must reject: an incomplete copy under 11.10(b). Export is strictly read-only (its transaction is rolled back), so it does not chain the tail itself — it names the command that does. |
| Signed checkpoints are exported alongside, and are the load-bearing check | Recomputation alone is insufficient: an attacker holding the database can edit an event and recompute every hash forward, leaving a chain that verifies perfectly against itself. A checkpoint is signed by a key the database never holds and commits to a head hash the attacker can neither reproduce nor re-sign. Same rationale already recorded for `keel.checkpoint_verification.actual_head_hash_hex`. |
| A checkpoint signed by an **unknown key** attests nothing — it is not reported as tampering | Records outlive keys; over a retention period measured in decades an archive legitimately holds checkpoints under several rotated keys. Trust is therefore established **before** the head-hash comparison. Comparing an unauthenticated statement against the chain would produce a false "the audit trail has been rewritten", which is the worst kind of false alarm because it teaches people to ignore the verifier. |
| The new tamper tests **reseal** the bundle | Steps 7 and 8 of `export-e2e.ps1` recompute `checksums.sha256` and delete `manifest.sig` after tampering, so the checksum and signature layers are satisfied and only the chain is left to catch them. A test that an outer layer can pass on the chain's behalf tests nothing. |

### Open items

| Item | Blocking what |
|---|---|
| PDF/A rendition | The plan specifies PDF/A-3 via a headless-Chromium service (Gotenberg). Docker is not available in this environment, so renditions are currently HTML — which satisfies 11.10(b)'s "human readable form" and needs no software to open, but is not the archival format the plan targets. |
| ~~The audit digest has no conformance fixture~~ | **Closed 2026-08-09.** `spec/audit-digest-conformance.json`, 20 cases, run by both implementations. Writing it found a collision — see below. |
| `verify/` directory is described in the bundle README but not yet populated with a self-contained verifier binary | Requires a single-file publish of the CLI. Until then the verifier is `keel verify-bundle` from an installed CLI, which weakens the "no software installed" claim. |
| Auto-composition covers 4 of the 14 handover categories | Permits, isolations, overrides, alarms, incidents, staffing, planned activities and materials need their source modules (build-order item 13) before they can be composed. The category vocabulary and the composer's shape already anticipate them. |
| Blocking exceptions are hardcoded (critical or ≥5 shifts old) | The plan calls for them to be configurable per shift pattern, with overdue proof tests and expired overrides included once those modules exist. |
| A resolved `WAITING` operation is flipped to `REJECTED / RESUBMIT_REQUIRED` rather than applied | The payload is not stored on the receipt, so the server cannot replay it once dependencies arrive. Honest but clumsy: the device must resubmit. Storing the payload would let it self-heal, at the cost of holding operation data twice. Decide before the Flutter client is written. |
| Attachment upload path | The plan requires an entry to be acceptable with attachments still uploading, but **not signable** until they are present. Not yet built. | **Closed 2026-08-08** by `PatternGuard`. The timeout was the wrong fix: a timeout is not a specification, because the result would depend on machine speed and Dart cannot express one at all. Both implementations now enforce a restricted pattern grammar at compile time, so matching is linear, deterministic and identical. |
| Shift materialisation has no scheduled job | Like partitions, instances are created on demand. A plant needs them materialised ahead of time so rounds exist before the shift starts. |
| Partition creation is on-demand via `keel.ensure_value_partition()` | Needs a scheduled job to pre-create partitions ahead of time; a write into an uncreated month currently fails rather than auto-creating. |
| Dart implementation of KCF **and KeelExpr** | Mobile offline capture and signing (build-order item 9). Both fixtures already exist; only the implementations are missing. Until Dart runs them, each fixture is a regression suite rather than an agreement proof. |
| ~~KeelExpr references validated at publish time~~ | **Closed 2026-08-08.** `ConfigValidator` compiles every `visibleWhen` / `requiredWhen` / `computed` against the template's own parameter codes, and `keel apply` refuses to write anything if validation reports errors. |
| ~~`keel apply` and `keel promote`~~ | **Closed 2026-08-08.** Asserted end to end in `scripts/config-e2e.ps1`. |
| A server-side API that creates templates without going through `keel apply` | Would need the same validation gate. Today the only write path is the CLI, so the gate holds; that stops being true the moment a web designer exists. |
| Multi-tenant checkpoint scheduling | `keel checkpoint` currently takes one `--tenant`. Enumerating tenants needs a role that can read across them; deferred until the background-job host exists. |
| HSM / key vault signing backend | `keygen` produces an exportable development key. Production signing must move behind PKCS#11 or a key vault before any customer data is signed. |
