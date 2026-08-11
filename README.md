# Keel

Industrial operations logbook: shift handover, operator rounds, and structured
data capture for continuous-process plants â€” with records an inspector accepts.

Beachhead vertical: chemical / oil & gas / refining.
Targets: multi-tenant cloud SaaS **and** single-VM on-premise, same codebase.

**One sentence:** somebody writes down what a piece of equipment was doing,
somebody else checks it and signs, and afterwards you can prove exactly what
was written, by whom and when — to a regulator's satisfaction.

Everything else exists to make those three things trustworthy. The rules live
in the database, not in the screens, so a hidden button and a hand-typed URL
fail identically:

* A correction writes a **new** record. The original is kept and marked
  `AMENDED`. There is no edit button anywhere that changes what a record said.
* Nobody verifies their own work, closes a deviation they investigated,
  verifies their own identity, or approves a template version they wrote.
* A username, once issued, is never reused. People, equipment and pick-list
  options are deactivated, never deleted.
* Only a **passed** proof test restarts its interval.
* A protection cannot be bypassed without a written compensating measure and
  an expiry.
* The audit trail cannot be switched off. There is no flag.

The full product and engineering plan lives outside this repo at
`~/.claude/plans/hey-i-want-build-atomic-dawn.md`.

---

## Status

| Build-order item | State |
|---|---|
| 1. Tenancy + RLS, asset/location trees, external_id, users, UoM | **done**, 12/12 acceptance tests passing |
| 2. Audit chain + chainer + checkpoints | **done** (SQL layer), 8 chain + 4 tamper tests passing |
| 2c. Audit digest v2 + `audit-digest-conformance.json` | **done**, 20 cases green in **both** PostgreSQL and .NET; fixes a v1 collision |
| 3. Canonicalisation (KCF v1) + `canon-conformance.json` | **done**, 41 cases green in **both** PostgreSQL and .NET |
| 2b. `keel verify` CLI + checkpoint signing | **done**, 6-step end-to-end incl. two forgery attacks |
| 4. KeelExpr + `expr-conformance.json` | **done** (.NET), 81-case fixture; Dart pending with item 9 |
| 5. Parameter catalog, dictionaries, template versioning | **done**, 14 tests incl. the as-of rendering gate |
| 6. Config-as-Code: validate, diff, apply, promote | **done**, 9-step end-to-end |
| 7. Entry + value capture, limits, PER_ASSET expansion | **done**, 13 tests |
| 8. DST-safe shift + round scheduling | **done**, 12 tests incl. the 9h/7h gate |
| 9a. Dart `keel_core`: KCF + KeelExpr on device | **done**, 193 tests; both fixtures now multi-implementation |
| 9b. Offline sync protocol + device registry + sync ledger | **done** (server side), 11 tests |
| 9c. Device outbox, sync engine, ledger + app shell | **done**, full Â§C.8 matrix green (16 Dart) + 9 widget tests |
| 9d. Sync API + HTTP transport | **done**, 8-step end-to-end: a real Dart client over real HTTP against the real database |
| 10. Signatures + workflow state machine | **done**, 14 tests |
| 11. Shift handover + Handover Health | **done**, 14 tests |
| 12a. Inspection Export + offline verifier | **done**, 8-step end-to-end incl. offline audit-chain recomputation |
| 12b. PDF/A rendering pipeline | not started (needs Gotenberg) |
| 13. Beachhead modules (overrides, proof tests, PSM records, deviations) | **done**, 19 tests incl. the blocking gate |
| 14. Edge provenance: sessions, gaps, StatusCode | **done** (server + logic), 10 SQL + 28 .NET tests; OPC UA / MQTT transport deferred |
| 15. AI tool layer + eval harness | **done** (catalog, guardrails, evals), 10 SQL + 24 .NET tests; needs a model endpoint to score tool selection |
| 15b. The queries behind the tools | **done**, all 28 execute with citations and a truncation flag; drift guarded from both sides |
| 16. Limit Replay | **done**, 8 SQL tests against a hand-computed period + 6-step end-to-end |
| 17. Web console: sign-in, capture, review, sign, correct, reports, config | **done**, 31-check end-to-end over real HTTP |
| 17b. Role-gated pages + Excel/CSV/PDF export | **done**, asserted both ways: the operator gets 403, the supervisor gets 200 |
| 17c. Console redesign: sidebar, light default, plain-English labels | **done** |
| 17d. Plant setup: equipment, parameters, units, pick lists with add/edit | **done**, 35-check end-to-end incl. creating both from the browser |
| 17e. People, roles and devices | **done** — usernames never reused, identity verified by somebody else, a device token shown once |
| 17f. Shift handover UI | **done** — auto-composed, two signatures, per-item cross-check, blocking exceptions |
| 17g. Process safety UI: overrides, proof tests, MI inspections, deviations | **done** — the registers the handover has always blocked on |
| 17h. Template builder: draft → review → publish | **done** — the author cannot approve their own version, and the database is what refuses |
| 17i. Scoped reports + an in-product guide | **done** — filters by equipment, round and severity; `/guide` explains the product per person |
| 18. Deployment | **done** — `deploy/` builds an isolated Docker stack with migrations, health-gated rollout and rollback |
| 19. Mobile app rebuild | not started — still a sync harness with one field and no sign-in |

Run everything with `.\scripts\test-all.ps1` (add `-Recreate` to rebuild the
database first). **Nine suites, 64 console checks.**

### What is deliberately not built

| | |
|---|---|
| **The mobile app** | It proves the offline sync protocol and nothing else: one field, no sign-in, no template-driven forms. Everything an operator would need on a device exists on the server; none of it is on the phone yet. |
| **Live plant data** | The Edge Collector's logic, provenance model and gap detection are built and tested. The OPC UA and MQTT transports are not. |
| **PDF/A rendering** | Reports print to PDF from the browser, which is honest and editable. The archival PDF/A pipeline needs Gotenberg. |
| **AI assistant** | The tool layer, guardrails and eval harness exist. Nothing is wired to a model endpoint. |

---

## Prerequisites

| Tool | Version | Notes |
|---|---|---|
| .NET SDK | 10.0.302 | Installed user-scope at `%LOCALAPPDATA%\Microsoft\dotnet`. See below. |
| PostgreSQL | 18.4 | Portable binaries at `D:\Tools\pgsql18`, cluster at `D:\Tools\pgdata18`, **port 5433**. |
| Node.js | 22.x | Frontend, later. |
| Flutter | 3.2x | Mobile, later. |

The machine also has a pre-existing PostgreSQL 17 on port 5432 and .NET 8 in
`C:\Program Files\dotnet`. Neither is touched by this project.

### About the user-scope .NET install

The .NET 10 SDK was installed with Microsoft's `dotnet-install` script because
the development shell is not elevated. Windows composes `PATH` as
`machine + user`, so the machine-wide .NET 8 host wins in a fresh terminal and
`global.json` would fail with "SDK not found".

`scripts/dev-env.ps1` prepends the correct SDK, so the repo is self-consistent
regardless. To fix it permanently, run **once** from an elevated terminal:

```powershell
winget install Microsoft.DotNet.SDK.10
```

---

## See it running in one command

```powershell
.\scripts\demo.ps1 -Target console
```

It migrates the database, seeds a small plant (one boiler, one parameter with
three limit tiers, one published template), creates two console accounts,
starts the server and opens a browser. The credentials are printed in the
terminal. Walk the flow it prints: capture a reading above the action limit,
sign it, fail to verify your own work, sign in as the supervisor, verify it,
print the record, download the breach CSV.

`-Target windows` (the default) launches the offline operator app instead, for
the sync and outbox story.

---

## Getting started

The dev cluster is started with `pg_ctl` rather than registered as a Windows
service, because registering one needs elevation. It therefore does not
survive a shell session ending â€” so `scripts/dev-env.ps1` checks and starts it
automatically, and every other script dot-sources that. You should not need to
start it by hand.

```powershell
# Apply migrations (add -Recreate to rebuild from scratch)
.\scripts\db-migrate.ps1

# Run the SQL acceptance tests
.\scripts\db-test.ps1
```

To work interactively, dot-source the environment first:

```powershell
. .\scripts\dev-env.ps1
```

---

## Repository layout

```
db/migrations/     SQL-first, immutable, checksum-verified migrations
db/tests/          SQL acceptance tests, run as keel_app (never as a superuser)
spec/              Canonicalisation + KeelExpr specs and conformance fixtures
config/            Config-as-Code: templates, parameters, shifts, assets (YAML)
report/            Report templates (HTML/CSS + manifest), golden-file fixtures
src/               .NET solution
src/Keel.Api/      Sync API + the server-rendered web console (Razor Pages)
scripts/           Dev environment, migration runner, test runner
docs/provenance.md Design provenance â€” read this before contributing
```

---

## The web console

`src/Keel.Api` is both the sync API the device talks to and the console a
person uses. Razor Pages, server-rendered, no npm and no build step â€” the same
`dotnet run` produces both, which is one artifact to ship on-premise instead of
two.

| Page | What it is |
|---|---|
| `/login` | Username and password. The same failure text for an unknown user, a wrong password and a locked account, because distinguishing them tells an attacker which usernames exist â€” and a plant's usernames are its staff list. |
| `/` | Dashboard: breaches in the last 24 h by tier, entries awaiting review, overdue proof tests, active overrides, and what would block a shift handover right now. |
| `/capture` | Pick an asset and a template; the form is drawn from the template version **in force**. It warns about limits as you type, but the classification on the record is the database's, not the browser's. |
| `/entry/{id}` | One record: readings with the limits captured beside them, signature manifestations, the audit trail, and the sign form. |
| `/review` | The pending queue, oldest first. |
| `/correct/{id}` | Correcting a record. There is no UPDATE: a new entry is written with the corrected readings, the original is kept and marked `AMENDED`, and the two link to each other. Both a reason code and a note are required. |
| `/reports/breaches`, `/reports/summary` | HTML, Excel and streaming CSV off one query, so the screen and the spreadsheet cannot disagree. PDF is the page, printed. |
| `/reports/entry/{id}` | The printable record â€” what an inspector is handed. Prints to PDF from the browser. |
| `/setup` | Plant setup: the equipment tree, the parameter catalogue with all three limit tiers, units with their SI conversion, and pick lists. Equipment and parameters can be created and edited here; both are deactivated rather than deleted, because records point at them for as long as the records are kept. |
| `/setup/templates` | Every version of every round, read-only on purpose: a version in force is immutable and publishing needs a signature from someone other than the author. That flow belongs to `keel apply` / `keel promote`, not to a Save button that would fail. |

### Who can do what

Every page declares the permission it needs, on the page class rather than
inside each handler â€” a per-handler check fails open the day somebody adds a
handler and forgets. The nav hides links that would refuse you, and the page
refuses the URL anyway; a 403 **names** the missing permission, so the first
conversation about it is the right one. Permissions are resolved on every
request, so revoking a role takes effect now and not at the end of a shift.

| Permission | Gates |
|---|---|
| `console.capture` | `/capture` |
| `entry.review` | `/review` |
| `entry.correct` | `/correct/{id}` â€” the supervisory act, held separately from recording |
| `console.config` | `/config` |
| `report.run` | all of `/reports`, including the printable record |

Underneath, `keel.user_has_permission` enforces the same rules in the
database, so a hidden button and a hand-typed URL fail identically.

Signing re-asks for the password: 21 CFR 11.200(a)(1) wants both
identification components on a signature, with the single-component
continuing-session case as the documented exception rather than the default.
A refused signature still commits â€” the `SIGN_DENIED` audit row is the record
that somebody tried, which is what 11.300(d) is about.

### What the console end-to-end taught

`scripts/console-e2e.ps1` drives the whole flow over real HTTP with real
cookies and real antiforgery tokens. Its first version reported 21 passes while
**nothing was being signed at all**: it asserted that "Performed By" and the
signer's name appeared somewhere on the page, and both do â€” the meaning
dropdown lists every meaning on offer, and the topbar prints the signed-in
user's name on every page. The assertions were being satisfied by the page
chrome.

Underneath it, three real defects: `VerifyPasswordAsync` read
`keel.app_user` without a tenant set, so row-level security returned no row, no
hash, and every correct password read as wrong; the sign-out form used a bare
`action=` attribute, so the tag helper never wrote an antiforgery token and a
real user clicking Sign out would have got a 400; and both `open_session` and
`close_session` wrote to an audited table with no actor set.

The suite now counts rendered signature blocks and audit rows rather than
searching for words, runs with `$ErrorActionPreference = 'Stop'`, and refuses
to report success unless all 21 checks actually executed. **A harness that can
pass by doing nothing is worse than no harness.**

---

## Two rules that are not negotiable

**1. Migrations are immutable once applied.** `db-migrate.ps1` records a SHA-256
of every applied file and refuses to run if an applied file has changed. Add a
new migration instead. (Pre-first-release, recreating the dev database is fine.)

**2. SQL tests run as `keel_app`, never as a superuser.** Superusers bypass row
level security entirely, so a tenant-isolation test that passes as `postgres`
proves nothing. `db-test.ps1` asserts its own identity before running anything.

The migration runner additionally fails the build if **any** table with a
`tenant_id` column lacks RLS enabled, FORCED, and a policy â€” see
`keel.assert_rls_complete()`. A gap there is a cross-tenant data breach, not a
warning.

**3. Every view sets `security_invoker = true`.** A PostgreSQL view executes
with its *owner's* privileges unless told otherwise, and the owner here is a
superuser â€” who bypasses RLS unconditionally. Correct policies on every base
table count for nothing if a view reads around them. All six views in the
schema did exactly that until migration 0017; it surfaced when an Inspection
Export for one tenant came out containing another tenant's signed audit
checkpoints. `keel.assert_view_security()` now fails the migration, and
`db/tests/0011_view_tenancy_test.sql` compares every view against its base
table under each tenant.

Test files named `*_asroot.sql` are the one exception to rule 2: they run as a
superuser because they simulate a hostile privileged operator attacking the
audit trail directly. See `db/tests/0003_audit_tamper_asroot.sql`.

## The audit trail

`keel.audit_event` is append-only. The application role holds INSERT and SELECT
only; UPDATE is permitted solely to write the three chain columns exactly once,
and DELETE is impossible. There is deliberately **no configuration flag to
disable auditing** â€” the 2025 draft revision of EU GMP Annex 11 states the
audit trail cannot be disabled even by an administrator, so there is nothing
to turn off.

Hashes are not computed inline. Doing so would force every writer to read the
previous row's hash under a lock, serialising all audit writes per tenant.
Instead rows land unchained and `keel.chain_audit_events()` walks them in `seq`
order assigning a **dense** `chain_ordinal`. Density is by construction, so
gaps in the underlying identity column (from rolled-back transactions) never
resemble tampering.

The claim this design supports is 21 CFR 11.10(a) â€” "the ability to discern
invalid or altered records". **Detection, not prevention.** Grants stop the
application; only the chain catches someone with direct database access. The
tamper tests prove all three cases: content rewrite, deletion, and a forgery
that recomputes its own hash (which surfaces one link later, because every
later event commits to it through `prev_hash`).

Writes must be attributable. If `app.actor_id` is unset the write is refused
rather than recorded anonymously â€” ALCOA "Attributable" cannot be satisfied
retrospectively, so an unattributable change must not be allowed to exist.

What the hash covers is pinned by [spec/audit-digest.md](spec/audit-digest.md).
Every field is rendered as its UTF-8 octet length, a colon, then the value.
The lengths are load-bearing: without them the encoding is not injective, and
a digest that is not injective is an alteration the chain cannot see. Â§2 of
that spec documents the collision this replaced.

## Inspection Export

```powershell
keel export        --tenant U --from ISO --to ISO --out bundle.zip [--key PRIVATE.pem]
keel verify-bundle --bundle bundle.zip [--pubkey PUBLIC.pem]     # 0 intact, 3 failed
```

21 CFR 11.10(b) requires accurate and complete copies **in both human readable
and electronic form**, suitable for inspection by the agency. The bundle
carries HTML renditions (with the 11.50 signature manifestations on them),
the same records as JSON Lines, the template versions in force, and â€” because
11.10(e) requires the audit trail to be available for agency review â€” the
complete audit trail. An export without it is not a complete copy.

**The verifier needs no database, no network, and no knowledge of the system
that produced the file.** It recomputes every file hash, checks the signature
over the hash list, and then does the thing that matters: it **independently
rebuilds the canonical form of each signed record** from `data/` in C# and
confirms the signature â€” made by PostgreSQL â€” still describes it.

That only works if `keel.entry_canonical()` and `EntryCanonical` agree
byte-for-byte through KCF. `scripts/export-e2e.ps1` step 3 runs the verifier
with `PGHOST` pointed at `no-such-host.invalid` to prove the independence is
real rather than incidental.

Tampering is caught twice over: the checksum fails, **and** the record
signature stops describing the data.

### The audit trail is verified too, not merely shipped

Including the audit trail satisfies 11.10(e). An audit trail nobody can check
is a text file, so the verifier recomputes the whole hash chain: it rebuilds
each event's digest input (`Keel.Export.AuditDigest`, an independent
reimplementation of `keel.audit_digest_input()`) and re-derives every hash.
Alteration, insertion and removal are all caught â€” removal as an ordinal gap,
because `chain_ordinal` is dense by construction.

Recomputation alone is not enough, and the verifier does not pretend it is: an
attacker holding the database can edit an event and recompute every hash
forward, leaving a chain that verifies perfectly against itself. The **signed
checkpoints**, exported alongside, are what close that. Each was signed by a
key the database never held and commits to a head hash, which the attacker
cannot reproduce and cannot re-sign. So the load-bearing line in the output is
this one:

```
OK  audit-chain        183 audit event(s) recomputed, ordinals 1â€“183 dense and unbroken.
OK  audit-checkpoint   2 signed checkpoint(s) anchor the recomputed chain.
```

A checkpoint signed by a key the verifier was not given is reported as
attesting nothing, **not** as tampering. Over a retention period measured in
decades keys rotate, and an archive will legitimately hold several; crying
tamper at the wrong one teaches people to ignore the verifier.

`export-e2e.ps1` steps 7 and 8 alter and then delete an audit event, and
**reseal** the bundle afterwards â€” recomputing `checksums.sha256` and dropping
`manifest.sig`, so the checksum and signature layers are satisfied. Only the
chain is left to catch them. It does.

## Shift handover

The category-defining feature, and the one with a hard regulatory hook:
**49 CFR 192.631(b)** requires operators to establish "a method of recording
controller shift-changes and any hand-over of responsibility", and **(c)**
requires them to define the *content* to be exchanged.

HSE's model (OTO 96 003) has three elements and the schema implements them
literally:

1. **Preparation** â€” the handover opens in `DRAFT` and accretes through the
   shift. Both timestamps are kept, so preparation *time* is measurable: a
   handover finalised in 90 seconds is flagged, because it was not prepared.
2. **Exchange** â€” outgoing signs *Responsibility Transferred*. A one-sided log
   entry is not a handover, and the same person cannot hand over to themselves.
3. **Cross-checking** â€” incoming acknowledges items **one at a time** and
   cannot sign *Responsibility Assumed* until every one has been. A single
   blanket signature is not a cross-check.

**Auto-composition** pulls the facts from structured data already in the
system â€” missed rounds, readings outside limits, entries awaiting review â€” so
the operator's effort goes into judgement and exceptions, which is where the
HSE research says the value is.

**AUTO and CARRIED items cannot be deleted.** They can be annotated or marked
not-applicable with a reason. Items silently leaving the log is the single
most common handover failure in the literature.

**Carry-forward gets louder, not quieter.** An unclosed item rolls into the
next handover with `age_shifts` incremented, and its priority escalates at 2
and 5 shifts until it becomes a blocking exception.

`keel.handover_health` reports dual-signed rate, preparation time, items
carried, oldest carry age and blocking exceptions â€” auditable KPIs no paper
logbook can produce.

## The device: outbox, sync engine, ledger

The plan states the Â§C.8 test matrix **is** the acceptance criteria for
offline sync, so that is what the gate is. All nine rows are green in
`dart/keel_core/test/sync_matrix_test.dart`:

| Row | Assertion |
|---|---|
| 1 | 200 entries captured in airplane mode survive a force-kill and sync with **zero loss** |
| 2 | replaying the same outbox twice produces **zero duplicates** |
| 3 | a connection dropped mid-batch resumes cleanly â€” resent, never applied twice |
| 4 | the clock jumps back six hours; ordering is unaffected, the entry is flagged not rejected |
| 5 | a template version effective mid-round does not change the round |
| 6 | an attachment refused three times leaves the entry accepted and the ledger explaining |
| 7 | a counter regression is detectable (the server quarantines the device) |
| 8 | 4,000 operations after 30 days offline sync in 16 batches with per-item progress |
| 9 | two devices, same asset, same parameter, same minute â€” **two facts, neither overwritten** |

Storage and transport are both interfaces, so all of this is testable without
a device, a network or a broker. Row 3 is the one that decides whether the
protocol is idempotent in practice or only on paper â€” a real network cannot be
made to drop a connection *between* the server applying an operation and the
device hearing about it, and the fake can.

Three things carry the design:

- **Device ordering is a counter, not a clock.** A tablet whose clock jumps
  back â€” an operator fixing a timezone, NTP resyncing after a week offline â€”
  would otherwise emit operations that appear to precede ones already sent.
  The counter is persisted *before* the operation, so a crash can waste a
  number but never reuse one, and it is recovered from the operations
  themselves if its own file is lost.
- **Client-generated UUIDv7 is the idempotency key.** The server's whole
  dedup is `on conflict (id) do nothing` â€” exactly-once semantics over an
  at-least-once transport, in one statement.
- **Nothing is ever mutated or deleted.** A correction is a new operation
  carrying `supersedesId`, which is why conflict resolution mostly ceases to
  exist.

The **sync ledger** is a top-level screen, not a settings sub-page, and the
pending count sits on the tab itself. The widget tests check that the app
tells the operator the truth rather than that it renders â€” including that
capture says **"Saved on this device"** and never "sent", because those are
different things and a system that blurs them is one an operator eventually
catches lying.

### And then against a real server

```
PASS: 120 accepted, 0 failed, 0 still pending â€” zero loss over the wire
PASS: 120 receipts, one per operation
PASS: all 120 came back DUPLICATE and the server still holds 120
```

`scripts/api-e2e.ps1` runs a real Dart client over real HTTP against
`Keel.Api` against the real database. It exists because **a fake cannot prove
a protocol** â€” and running it proved that in the most direct way possible.

`operation_receipt.status` declares four values, and the server never emitted
`DUPLICATE`: on a replay it returned the stored receipt, which says
`ACCEPTED`. The device's fake modelled the protocol correctly; the server did
not. Nothing was broken â€” de-duplication worked, and the server still held
120 receipts after 240 submissions â€” but the two disagreed about what the
protocol *says*, and a status declared in a check constraint and never
emitted is a lie in the schema. Migration 0027 corrects the server, and the
stored row is deliberately left alone: it says what happened to the
*operation*, while the response says what happened to this *submission*.

The API layer is deliberately thin. Every rule â€” idempotency, device checks,
clock skew, dependency parking â€” lives in `keel.ingest_operation()` and is
covered by the SQL suite. Logic duplicated in the API would be logic that
could disagree with the database.

Two things it does own:

- **Every request runs inside a transaction**, and the connection is not
  handed back until `keel.current_tenant_id()` has returned. `SET LOCAL` has
  no effect outside a transaction, and without that assertion RLS would match
  nothing and every request would return an empty result that looks like a
  correct answer. That exact bug shipped an empty Inspection Export that
  passed its own signature check; here it would happen on every call.
- **The tenant is derived from the device token, never supplied.** A caller
  who could name their own tenant would be constrained only by RLS, and RLS
  is a second line of defence that must never be the first.

### The store contract

There are three `OutboxStore` implementations â€” in-memory, JSON Lines, and
SQLite â€” and **one definition of what "behaves correctly" means**. It lives
in `keel_core/lib/src/outbox_store_contract.dart` as executable obligations,
not in a test directory, because the store that will actually ship is
SQLCipher on a rugged Android device: it cannot be written here, so what it
has to do is written down in code instead. All three run the same eleven
cases.

The obligations are the ones the offline story rests on: operations survive a
reopen, states and refusal messages survive with them, the payload
round-trips exactly (including nulls, decimals and non-ASCII), the counter
never goes backwards, a lost counter is recovered from the operations, and a
2,000-operation backlog reloads intact.

### Encryption: what is and is not proven

`PRAGMA key` is **silently accepted and ignored** by a plain SQLite build. A
device whose SQLCipher link failed therefore produces a plaintext database
indistinguishable from an encrypted one â€” until somebody pulls the device
apart.

So `bootstrap()` reads the file header back. Plain SQLite writes the ASCII
string `SQLite format 3`; SQLCipher encrypts from byte zero. If the header is
readable, the app **refuses to start**:

> The outbox database is NOT encrypted. PRAGMA key was accepted and ignored,
> which means this build is running plain SQLite rather than SQLCipher.
> Refusing to start: continuing would write regulated process data to the
> device in the clear.

This machine has plain SQLite, which is exactly what that failure looks like
â€” so the refusal is *exercised* by the test suite rather than merely written.
What is **not** proven here is the encryption itself: there is no SQLCipher
binary and no device to run one on. The storage behaviour is proven; the
cipher is not, and the check exists so that gap cannot ship silently.

**Still to wire:** mutual TLS in front of the bearer token â€” the plan's
production shape, which lives in the reverse proxy and the CA rather than in
this repo.

## Limit Replay

```powershell
keel replay --tenant U --param steam_pressure --set actionHi=10.2 \
            --over 2026-05-01..2026-07-31
```

Setting a limit is usually an argument between the process engineer who wants
it tighter and the shift manager who will have to write the deviations.
Replay makes it a measurement: what would this limit have cost, against what
actually happened?

```
                  current   proposed     delta
  ALERT                 5          3         -2
  ACTION                2          4         +2
  SPEC                  1          1          0

  Documented responses:   +2   (one per ACTION breach)

  By asset
    Replay Boiler A       6 readings   ACTION 1 -> 2
```

**The one thing this has to get right â€” and the reason the gate is "matches a
hand-computed control period" â€” is that BOTH sides are recomputed.**

A captured value keeps the classification it was given at capture, under
whatever limits were in force then. That is correct and non-negotiable for
the record. But it makes `breach_level` useless as a *baseline*: comparing it
against a freshly computed proposal would fold two changes into one number â€”
every limit change since capture, plus the one being proposed â€” and blame the
whole difference on the proposal. The engineer would be shown a number that
is not the answer to the question they asked.

So the baseline is recomputed under today's limits and the proposal under the
proposed ones, both through the same `keel.classify_breach()` that capture
uses. `db/tests/0016` R2 moves a limit *after* capture and asserts the replay
is unmoved by it.

The breakdown is by asset, shift and local hour because "47 more breaches" is
not something a shift manager can act on, and "31 of them on BLR-02 between
02:00 and 06:00" is.

## The AI layer: the model never emits SQL

It selects a tool by name and fills typed arguments. Each tool is a
parameterised query written and tested here. That is not a prompt instruction
the model might ignore â€” **there is no code path that turns model output into
a query**, so the capability does not exist to be misused.

Three properties, each enforced rather than requested, and each with a test
that would fail if it stopped being true:

- **No tool writes.** Not "the model is told not to" â€” the catalog contains
  no writing tool. The three guarded actions (`draft_report`,
  `draft_handover_narrative`, `export_csv`) all end with a human.
- **`tenant_id` is not a tool argument.** It comes from the session. A model
  that supplies one is *refused*, not silently corrected â€” and RLS underneath
  would refuse it anyway. `db/tests/0015` runs as `keel_ai_readonly` and
  proves the connection itself cannot write, cannot cross tenants, and cannot
  even log its own calls: a compromised AI connection must not be able to
  forge or suppress the record of what it asked.
- **An invented argument is refused, not dropped.** Dropping it lets a
  model's misunderstanding produce a confident answer to a different
  question. Naive timestamps are refused for the same reason they are
  everywhere else in this system: a timestamp with no offset is a guess about
  which timezone the plant is in.

### The published numbers

| Suite | Measures | Result |
|---|---|---|
| `evals/vocabulary.json` | does plant language reach the right code | **top-1 100%, top-3 100%** on 41 cases |
| ambiguity cases | are ambiguous terms *reported* as ambiguous | **3 of 3** |
| `evals/tool-selection.json` | which tool, which arguments | 51 cases, all 28 tools covered â€” **needs a model endpoint to score** |

Vocabulary resolution is deliberately **lexical and deterministic**: no
embeddings, no model, no network. It can be scored, so the number does not
move when a model is swapped â€” which is the only way to tell whether a model
change helped. It is also the floor any embedding layer has to beat before a
vector store in every on-prem install is earned.

The resolver returns **ranked candidates, never a single answer**. Picking
silently between "reactor pressure" and "steam pressure" is how an assistant
reports the wrong vessel with complete confidence â€” worse than returning
nothing, because nothing prompts a question and a wrong answer does not.

Tool selection cannot be scored here: it needs an endpoint, and this repo
does not reach out to one. What *is* checked is that the suite is internally
valid â€” every expected tool exists, every expected argument is one that tool
declares, every enum value is allowed, and every tool has at least one case.
An eval set that has rotted against the catalog reports a score about nothing.

### The queries behind the tools

All 28 execute, through **one dispatcher rather than 28 functions**: the
envelope â€” row cap, truncation flag, citations â€” has to be identical for
every tool, and 28 copies of it is 28 chances for one to forget the cap or
return rows with no source.

```
PASS Q1: all 28 tools execute and return a complete envelope
PASS Q3: 1 row(s), each citable back to its entry
PASS Q4: capped to 2 row(s), truncated=true travels with the data
```

**Every result carries its sources.** The UI renders each number as a link to
the records it came from â€” that citation path is what makes an assistant
credible in a regulated plant.

**Truncation travels with the data.** The queries fetch `cap + 1` rows
precisely so the envelope can *see* there was more. Capping in SQL alone
would hand back exactly the cap with `truncated: false` â€” an answer that was
cut short claiming to be complete.

**The catalog is in C# and the queries are in SQL, so a test keeps them in
step from both sides**: `db/tests/0017` asserts every declared tool executes,
and `Keel.Ai.Tests` asserts the declaration and the catalog are the same set.
A tool a model can select and the server cannot run is worse than a missing
tool â€” the model picks it, fills its arguments correctly, and the request
dies at the last moment for no reason the operator can see. An unknown tool
*raises*, because returning an empty envelope would make a typo look like
"no results", which is the most misleading answer this system could give.

## Machine-sourced values, and why staleness is derived

The Edge Collector sits at Purdue L3 or the industrial DMZ, opens **no
listening ports**, and initiates every connection outbound. This repo holds
the server's half: the registry it reports into and the provenance model that
decides whether a machine-sourced reading can be trusted.

**Staleness is derived, never stamped.** The obvious design is a `stale` flag
that a job sets when a death certificate arrives. It cannot be done here, and
finding that out is what makes the design right: `keel.parameter_value` is
immutable â€” values cannot be updated or deleted â€” precisely so a recorded
reading can never be quietly changed after the fact.

So the verdict is computed at read time, by joining a reading to the session
that was in force at its source timestamp. That is strictly better than a
flag: a death certificate arriving half an hour late covers the readings it
should, with no backfill and no job to forget to run. `db/tests/0014` P4
asserts exactly that â€” a value reported `TRUSTED` becomes `AFTER_DEATH` the
moment the late `NDEATH` lands, and nothing wrote to the value.

| Verdict | Meaning |
|---|---|
| `BAD_QUALITY` | the source said the value is meaningless |
| `AFTER_DEATH` | a death certificate covers this instant â€” **the item-14 gate** |
| `NO_SESSION` | published while nothing was alive to publish it |
| `SEQ_GAP` | messages were lost around it; continuity is unprovable |
| `UNCERTAIN` | the instrument does not stand behind the number |
| `TRUSTED` | live session, no gap, good status |

`AFTER_DEATH` and `NO_SESSION` are deliberately different: one means we know
the publisher had gone, the other that we never knew it was there.

`Keel.Edge` implements the two pieces of logic worth testing exhaustively,
as pure state with no I/O:

- **Sparkplug sequencing.** `seq` is a single byte that wraps 255 â†’ 0;
  treating it as an int reports a gap of âˆ’255 on every wrap, which is how a
  collector ends up crying wolf until someone disables the check. And a
  death certificate carrying an older `bdSeq` than the live session is
  **ignored** â€” an MQTT Will replayed after the node reconnected would
  otherwise kill a healthy session and mark good readings stale.
- **OPC UA StatusCode.** Severity is bits 30â€“31. Every Bad code has the top
  bit set, so it is *negative* once stored in a signed 32-bit column, which
  is what both PostgreSQL `integer` and .NET `int` are â€” comparing that
  naively classifies every Bad status as Good, turning a dead transmitter
  into a plausible 0.0 bar reading. Uncertain is stored and shown but is not
  usable as a process value: recording it as a measurement launders a
  warning into evidence.

**Deferred:** the actual OPC UA and MQTT transport, the PI connector, and the
local buffer. Those need a broker and a server to test against, and an
untested transport claiming to preserve provenance would be worse than an
absent one.

## Process safety: the beachhead modules

Four registers that a chemical site buys and a generic checklist tool cannot
supply. What joins them is the last line: **an overdue proof test blocks
shift handover.**

**Override / bypass / inhibit register.** IEC 61511-1 requires bypassing a
safety function to be authorised, time-limited and covered by compensating
measures. All three are CHECK constraints, not conventions â€” a register that
can hold an unauthorised, undated, uncompensated bypass is worse than no
register. Authorisation is a signature by *someone other than the requester*.
Extensions are bounded (two, then the answer is a new risk assessment).
Overrides are never deleted; the record that a protection was once bypassed
is the point.

An override past its expiry is **not silently closed**. It stays ACTIVE and
becomes OVERDUE, because the protection really is still bypassed and flipping
a status would be exactly the lie the register exists to prevent.

**Proof test records (IEC 61511).** One rule carries the module: **a failed
proof test does not restart the interval.** `next_due_at` derives from the
last test that *passed*. A test that found the function broken is evidence it
was unavailable, not evidence it was checked â€” and treating it as the latter
is how an impaired trip stays in service for another year. A failure puts the
function in `IMPAIRED`, and an impaired function with no active override is
the loudest thing on the handover. As-found / as-left is per *element*: "the
trip worked" is not a proof test result.

**Mechanical integrity (OSHA PSM).** 1910.119(j)(4)(iv) enumerates exactly
five fields, and all five are `NOT NULL` because a record missing any of them
is not the record the rule asks for. 1910.119(j)(5) is a genuine either/or â€”
correct the deficiency before further use, *or* document the means taken to
assure safe operation â€” so it is a state machine with no third state where
equipment quietly keeps running and nobody has decided anything. A temporary
authorisation needs compensating measures **and** an expiry, signed by
someone other than whoever raised the deficiency.

**Deviations.** Linked to asset, shift, time window and batch. Closing takes
two people: the investigator states the cause, someone else confirms the
answer is adequate. `immediate_action` is `NOT NULL` â€” it is the field an
inspector reads first and the one that is worthless if backfilled.

**The handover wiring.** Blocking exceptions were hardcoded to "a CRITICAL
item"; they are now sourced from these modules and configured per schedule
pattern (`OVERDUE_PROOF_TEST`, `EXPIRED_ACTIVE_OVERRIDE`,
`UNACKED_CRITICAL_DEVIATION`, `EQUIPMENT_USE_BLOCKED`, â€¦). A plant that wants
to hand over across an overdue proof test has to say so, and that choice is
recorded. Removing the *blocking* rule does not remove the *fact*: the item
stays on the handover for the incoming crew to acknowledge, because an AUTO
item can never be deleted.

## Signatures

A signature commits to a **hash over the canonical form of exactly what was
signed** (21 CFR 11.70), computed through `keel.kcf()` so the .NET, Dart and
offline verifiers all reach the same bytes. Change what the record contains
and the signature reads `STALE` â€” test G8 attaches a photo *after* signing and
watches the state flip, then removes it and watches it return. The hash tracks
content, not a flag.

The manifestation carries everything 11.50 requires â€” printed name, time,
**meaning** â€” plus the username, role and IANA zone the draft Annex 11
revision adds. Meaning is a controlled vocabulary and is never implied by the
signer's role.

**A refusal returns; it does not raise.** That is not stylistic. 11.300(d)
requires attempted unauthorised use to be detected and reported, and a plpgsql
block with an `EXCEPTION` clause rolls back everything it did â€” so raising
after writing the `SIGN_DENIED` audit row would destroy the very record the
regulation asks for. Test G2 exists precisely to catch that, and it did.

Refusals cover: missing signing authority (a separate grant from write access,
11.10(g)), unverified identity (11.100(b)), unaccepted e-signature policy
(11.10(j)), fewer than two identification components (11.200(a)(1)), a
duplicate meaning, self-verification (Annex 11 cl.6), and attachments that
have not yet arrived â€” because signing then would cover content the server
does not hold.

Workflow status is driven **by the signature**, never set independently, so
`SUBMITTED` / `IN_REVIEW` / `APPROVED` can never disagree with what was
actually signed.

## Offline sync

A device holds an **append-only outbox**. Every operation carries a
client-generated UUIDv7 and the server does `INSERT ... ON CONFLICT DO
NOTHING` on the receipt *before* doing anything else. That one statement gives
exactly-once semantics over an at-least-once transport: a phone that loses the
response and retries gets the stored receipt back, not a second entry.

**No CRDTs, no last-write-wins.** Two operators recording the same parameter
are not a merge conflict, they are **two facts**. LWW would silently overwrite
a supervisor's correction with a technician's reading when the timestamps are
close â€” exactly what 11.10(e) forbids. Test Y3 records 9.8 bar and 8.4 bar for
the same parameter at the same minute from two devices and asserts both stand.

Every operation gets a **typed receipt**, never a bare 200:

| Status | Meaning |
|---|---|
| `ACCEPTED` | applied |
| `WAITING` | a predecessor has not arrived; nothing applied, device retries |
| `REJECTED` | terminal, with a code and a message a technician can act on |

A receipt is immutable once it leaves `WAITING`, so a device can **always**
re-read what happened to an operation. Nothing is ever silently dropped â€”
which is the failure behind the "sometimes the work being done by users
doesn't save" complaints in the incumbent review corpus.

Other decisions worth stating:

- **Clock skew is flagged, never rejected.** A device four hours out still
  syncs; the entry carries `clock_suspect` and the measured skew. Refusing the
  write would lose field data, and losing field data is how you lose the
  plant's trust.
- **A device counter that goes backwards quarantines the device.** That means
  a reinstall or tampered storage, and its ordering can no longer be trusted.
- **An unregistered device is refused** (11.10(h) device checks) â€” and the
  attempt is still written to the ledger, because 11.300(d) wants attempted
  unauthorised use detected and reported. `operation_receipt` deliberately has
  no foreign key to `device` for exactly that reason.

## Three implementations, one specification

| Spec | PostgreSQL | .NET | Dart | Cases |
|---|---|---|---|---|
| [Keel Canonical Form](spec/canonicalisation.md) | `keel.kcf()` | `Keel.Canonical` | `keel_core` | 41 |
| [KeelExpr](spec/keel-expr.md) | â€” (never evaluates it) | `Keel.Expr` | `keel_core` | 99 |
| [Audit digest](spec/audit-digest.md) | `keel.audit_digest_input()` | `Keel.Export.AuditDigest` | â€” (devices never chain) | 20 |

All of them run the **same fixture files** in `spec/`. That is the entire
point: one implementation passing proves nothing about a specification whose
purpose is cross-implementation agreement, and the offline verifier an
inspector runs from a USB stick has to reach the same bytes as the database
that produced the record.

Expected values in every fixture are **derived by hand from the spec**; only
the hashes are computed. A fixture generated from an implementation would
prove that implementation agrees with itself.

Writing the audit digest fixture is what surfaced a collision in the digest:
`concat_ws` puts a separator *between* fields, so a separator injected into
one free-text column could be compensated by one injected into another,
leaving the field count, the separator count and the bytes unchanged. Two
audit events differing in **who performed the action** hashed identically.
Every field now carries its UTF-8 octet length â€” see
[spec/audit-digest.md](spec/audit-digest.md) Â§2, and `db/tests/0012` D2, which
asserts the collision pair stays apart.

`dart/keel_core` has **no runtime dependencies**. It compiles into a mobile
app that ships into air-gapped plants, and every dependency is an SBOM entry
someone has to justify. Two consequences:

- It contains its own JSON reader, because Dart's `jsonDecode` turns numbers
  into `double` and would destroy the precision KCF exists to protect.
- It contains a `BigInt`-backed decimal (`Dec`) rather than pulling in
  `package:decimal`. Hand-rolled arithmetic is exactly the kind of thing that
  fails quietly, so it carries its own dedicated 18-test suite on top of the
  shared fixtures.

## Shifts, and the twice-a-year bug

Shifts are defined in **local wall clock plus an IANA zone**, then
materialised into UTC instants. An offset is not a time zone â€” `+05:30`
describes one instant and says nothing about DST rules â€” and a `CHECK`
constraint rejects one being entered as a zone.

With `PRESERVE_WALL_CLOCK`, a 22:00â€“06:00 night shift is:

| Night | Real hours | Offset |
|---|---|---|
| ordinary | 8 | unchanged |
| fall-back (1 Nov 2026, America/Chicago) | **9** | âˆ’300 â†’ âˆ’360 |
| spring-forward (8 Mar 2026) | **7** | âˆ’360 â†’ âˆ’300 |

A system that assumes eight reports false missed rounds twice a year, in
every plant, forever. The mechanism is one line of ordering: the local
wall-clock end is computed by **naive arithmetic first**
(`2026-10-31 22:00 + 8h = 2026-11-01 06:00`) and converted to UTC only
afterwards. Converting first and then adding yields a fixed eight hours and
silently moves the local boundary.

`PRESERVE_DURATION` is offered as an explicit alternative for process steps
with a fixed real duration â€” a documented choice, not an accident.

A shift starting in the hour that spring-forward skips is rejected as a
configuration error rather than silently slid forward. Round steps are due at
real elapsed offsets from the shift start, and a step falling past the shift
end is skipped rather than pushed into the next crew's watch.

## Capturing data

**Three timestamps, not one.** `observed_at` (when it was true),
`recorded_at` (server-authoritative), `synced_at` (when it arrived from a
device). ALCOA "Contemporaneous" is about the gap between the first two; a
single timestamp cannot express it and back-dating becomes undetectable.
`late_entry_minutes` is a stored generated column â€” measured and flagged,
**never** used to reject a write, because refusing a late entry loses field
data.

**Corrections are new rows.** A captured value is never updated or deleted;
`keel.supersede_entry()` links a new entry to the old one with a mandatory
reason code, and the original stays readable â€” 11.10(e), "record changes
shall not obscure previously recorded information". This also removes almost
all offline sync conflict handling: two operators recording the same
parameter are not a merge conflict, they are two facts.

**Breach level is classified at write time** against the limits resolved
through the entry's own `template_version`, then stored. Test E9 tightens the
catalog limit afterwards and asserts the stored classification does *not*
move.

**A blank required field must say why** (`not_recorded_reason_code`) â€” ALCOA
"Complete". And `raw_value` is kept alongside `num_value`: "Original" applies
to the reading as taken, not only to the converted figure.

**`PER_ASSET` sections resolve against the live asset tree.** Test E8b adds a
third boiler and the round expands to include it with the template version
untouched â€” a structural plant change needs no approval cycle.

Both `log_entry` and `parameter_value` are monthly range-partitioned in plain
PostgreSQL. TimescaleDB would do this, but it has no Windows build and, more
importantly, depending on a source-available extension is a problem for the
air-gapped and government procurement this product targets.

## Config-as-Code

```powershell
keel validate [--config DIR]                       # 0 clean, 2 errors
keel diff --from DIR --to DIR                      # 0 identical, 1 differences
keel apply   --tenant U --actor U [--config DIR] [--reason TEXT]
keel promote --tenant U --actor U --approver U --template CODE
```

```
  ~ Parameter/steam_pressure
      ~ alertLimits.hi  9.8 -> 9.5
  ~ Template/boiler-hourly-round
      ~ section general.param steam_pressure.alertHi  9.4 -> 9.2
  = 2 resource(s) unchanged
```

**One representation.** The designer and the CLI emit the same YAML shapes
byte-identically. Two representations would make `diff` and `promote`
untrustworthy, and the whole approach is worthless the moment nobody trusts
the output.

**The diff is semantic, not textual.** Reindenting a file or reordering its
YAML keys produces *no* diff. Reordering parameters within a section *does*,
because that is the order an operator walks the form in. A textual diff gets
both backwards, which is how config drift starts.

**Unknown keys are an error, not ignored.** A typo like `percision:` would
otherwise silently produce a template that does not do what its author wrote.

**KeelExpr is compiled at validation time** against the template's own
parameter codes, so a rule referencing `p.steam_pressur` is rejected before
the template can be published. Without that check a typo sits in a plant for
years looking like a working control. Expressions using `prior()` produce a
warning that entries will defer as `PENDING_SERVER_VALIDATION`.

**`apply` never mutates a published version.** It creates a DRAFT. Publishing
is a separate act requiring an approver distinct from the author, and that
distinctness is a database `CHECK` constraint â€” so calling the API directly
instead of the CLI does not get around it. The claim you make to a QA auditor
is therefore a property of the code path, not a promise in a procedure.
`scripts/config-e2e.ps1` step 6 asserts the effective version's `source_hash`
is byte-identical before and after applying a change.

`apply` is idempotent: re-applying identical config produces no new draft, and
re-applying over an existing draft replaces its content rather than stacking
versions â€” a draft has not been relied on by anyone, a published version has.

## Templates are immutable versioned artifacts

A captured value binds to a **`template_version`**, never to a mutable
template. A reading taken in March must render with March's labels, units and
limits forever â€” 21 CFR 11.10(c) (accurate retrieval throughout the retention
period) and ALCOA "Legible", which MHRA glosses as *permanent and
understandable*. Templates are also controlled documents under 11.10(k), hence
an approval lifecycle rather than an editable row.

```
DRAFT -> IN_REVIEW -> APPROVED -> EFFECTIVE -> SUPERSEDED -> RETIRED
```

Enforced by the database, not by convention: a published version's sections
and parameters cannot be inserted, updated or deleted; illegal transitions are
rejected; a version cannot be approved by its own author; and an exclusion
constraint guarantees exactly one version is in force at any instant, with
`publish_template_version()` closing the outgoing version at precisely the
instant the new one opens â€” adjacent, never overlapping, never a gap.

The consequence that matters is in test V11: **9.0 bar is `NONE` under v1 and
`ALERT` under v2**. The same reading, classified differently, because each
binds to its own version's limits. That is also why breach level is computed
at write time and stored rather than recomputed at read time against whatever
the limits have since become.

Three limit tiers, not one range â€” alert, action and spec have three different
consequences (trend it, document a response, raise a deviation), and a
`CHECK` constraint enforces that they nest, so a configuration whose action
limit sits outside its spec limit is rejected instead of silently never firing.

## KeelExpr

The expression language behind `visible_when`, `required_when`, `calc_expr`
and exception rules. Spec in `spec/keel-expr.md`, contract in
`spec/expr-conformance.json`.

It runs in **two** places, not three: .NET server-side (11.10(f) â€” a rule
enforced only in the UI is not enforced) and Dart on-device (a form must
behave correctly with no network). PostgreSQL never evaluates it; a third
implementation would be a third thing to keep in agreement for no gain.

Three properties are load-bearing:

**Three-valued logic.** "Not yet entered" is a real and common state that must
not be confused with zero or false. `p.x > 5` is *null* when `x` is blank, not
false. Where a boolean is required, null coerces to **false** â€” so a
`required_when` that cannot be evaluated does not block an operator from
submitting a round.

**No binary floating point.** `0.1 + 0.2` is `0.3`. Division is specified to
round to 15 decimal places half-away-from-zero, because .NET `decimal` and
Dart's `decimal` package differ at their native precision limits and "whatever
the runtime does" is not a specification.

**`prior()` is server-only and says so.** It needs a database read, so
compilation reports `RequiresServer` and the entry syncs as
`PENDING_SERVER_VALIDATION`. A device must never quietly evaluate such a rule
as false â€” a rule that silently does not run offline is worse than one that
openly defers, because the operator believes they were checked.

Unknown parameter codes are a **compile error**, not a null. A typo would
otherwise produce a rule that never fires, in a plant, for years.

**`matches()` patterns are restricted, not time-limited.** A quantifier may
not be applied to a group containing a quantifier or an alternation, so
`(a+)+` and `(a|aa)+` â€” the classic exponential-backtracking shapes â€” are
rejected when the template is authored. A timeout was the first attempt and
was wrong: it would make the answer depend on machine speed, and Dart's
`RegExp` cannot express one at all, so the two implementations would have
disagreed by construction. Restricting the grammar makes matching linear,
deterministic and identical everywhere.

## Checkpoint signing and `keel verify`

```powershell
keel keygen     --out DIR
keel checkpoint --tenant UUID --key PRIVATE.pem
keel verify     --tenant UUID --pubkey PUBLIC.pem     # exit 0 intact, 3 tampered
```

Signing uses **ECDSA P-256 / SHA-256**, a deliberate deviation from the plan's
Ed25519. It is native to .NET (no crypto dependency in the air-gapped
artifact), FIPS 186-4/186-5 approved with mature HSM and key-vault support,
and â€” decisively â€” report signing is committed to PAdES B-T, which needs X.509
and where Ed25519 is poorly supported by real validators. One PKI story
instead of two. The algorithm is recorded on every signature, so migrating
later does not invalidate anything already signed.

Verification is three independent checks, and it takes all three:

1. **The hash chain** catches an edited event.
2. **The signed head hash** catches an attacker who edits an event *and
   recomputes every hash forward*. That chain is internally consistent again
   and `verify_audit_chain()` reports OK â€” the only thing that betrays it is
   that the chain now ends on a different head than the signature committed
   to. Step 5b of `scripts/cli-e2e.ps1` performs exactly this attack.
3. **The signature itself** catches a forged checkpoint, which is why the
   private key must live somewhere the database host cannot read.

## Keel Canonical Form

Signatures and the audit chain commit to a byte sequence, and four
implementations must agree on it: PostgreSQL, .NET, Dart, and a standalone
verifier an inspector runs from a USB stick on an air-gapped laptop. KCF is
specified in `spec/canonicalisation.md`; `spec/canon-conformance.json` is the
contract, executed by **both** the SQL suite and the .NET suite.

RFC 8785 (JCS) was evaluated and rejected on one point: it serialises numbers
via ECMAScript `Number::toString`, i.e. IEEE-754 double. Keel's values come
from PostgreSQL `numeric` columns, and a totaliser reading or mass balance can
exceed a double's 15â€“17 significant digits. Routing those through a double is
silent data corruption inside the mechanism meant to prove data was not
corrupted. KCF keeps JCS's structure and substitutes exact decimal.

Changing an existing expectation in the fixture is a **KCF version bump**,
never an edit â€” `test-all.ps1` fails the build if regeneration alters the
committed fixture. Records signed under a given `canon_version` must remain
verifiable under that version for their whole retention period, which for GMP
batch records can be decades.

---

## Development database credentials

The dev cluster listens on `localhost` only and uses the password
`keel_dev_only_pw` for `postgres`, `keel_app`, and `keel_ai_readonly`. This is
committed deliberately so the repo is runnable. It must never appear in a
deployed configuration; deployment credentials come from the environment.
