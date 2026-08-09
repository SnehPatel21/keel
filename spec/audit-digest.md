# Keel Audit Digest v2

Normative. Implementations: `keel.audit_digest_input()` (PostgreSQL,
`db/migrations/0018_audit_digest_v2.sql`) and `Keel.Export.AuditDigest` (.NET).
Conformance fixture: `spec/audit-digest-conformance.json`.

This defines the exact byte sequence that an audit event's hash commits to.
Every hash in `keel.audit_event`, and therefore every signed checkpoint, is
computed over it. Two implementations that disagree by one byte disagree about
whether an audit trail has been tampered with.

---

## 1. What the digest must guarantee

**Injectivity.** Two audit events that differ in any covered field must
produce different digest inputs. Nothing weaker is acceptable: the entire
purpose of the chain is that altering a record changes its hash, and a
collision is an alteration that does not.

## 2. Why v1 failed that, and how

v1 joined the fields with U+001E (RECORD SEPARATOR) and justified it with the
claim that the separator "cannot occur unescaped in any of the rendered
values". That is false. PostgreSQL `text` may contain U+001E, and several
covered columns are free text supplied by callers.

The failure is not the obvious one. Injecting a separator into a single field
*adds* a separator to the concatenation, so the strings differ. But a
separator injected into one field can be **compensated** by one injected into
another, leaving the field count and separator count unchanged:

| | `actor_printed_name` | `actor_username` | `actor_role` | `source` |
|---|---|---|---|---|
| A | `Nadia␞n.operator` | `OPERATOR` | `UI` | `API` |
| B | `Nadia` | `n.operator` | `OPERATOR␞UI` | `API` |

Both render as `Nadia␞n.operator␞OPERATOR␞UI␞API`. Identical digest,
identical hash, different events — differing in *who performed the action*.
Four adjacent free-text columns is all it takes, and the digest has exactly
that run.

An attacker with `UPDATE` on `keel.audit_event` could therefore rewrite the
attribution of an audited action without breaking the chain or any checkpoint.

## 3. v2: length-prefixed fields

Each field is rendered as its UTF-8 **octet** length, a colon, then the field:

```
<octet-length> ":" <field>
```

and the rendered fields are joined with U+001E. The separator is retained for
legibility when debugging; it is no longer load-bearing, because the lengths
alone make the encoding parseable and therefore injective.

Length-prefixing was chosen over escaping deliberately. An escape table is a
second specification that two implementations must agree on character by
character, and getting it subtly wrong is the classic way canonicalisation
bugs survive review. A byte count has no edge cases.

**Octets, not characters.** `length()` in PostgreSQL counts characters and
`String.Length` in .NET counts UTF-16 code units; the two disagree for
non-BMP text, and neither equals the byte count. Implementations MUST use
`octet_length()` and `Encoding.UTF8.GetByteCount()` respectively.

## 4. Fields, in order

The first two fields are version tags, carried *inside* the digest so a
future format or canonicalisation cannot be silently substituted.

| # | Field | Rendering |
|---|---|---|
| 1 | digest format | literal `keel-audit-digest-v2` |
| 2 | canonical form | literal `kcf1` |
| 3 | `id` | uuid, lowercase hyphenated |
| 4 | `tenant_id` | uuid |
| 5 | `entity` | text |
| 6 | `entity_id` | uuid |
| 7 | `entity_version` | decimal integer, or empty when null |
| 8 | `field` | text, or empty when null |
| 9 | `action` | text |
| 10 | `old_val` | KCF of the jsonb value, or empty when null |
| 11 | `new_val` | KCF of the jsonb value, or empty when null |
| 12 | `reason_code` | text, or empty when null |
| 13 | `reason_text` | text, or empty when null |
| 14 | `actor_id` | uuid |
| 15 | `actor_printed_name` | text |
| 16 | `actor_username` | text, or empty when null |
| 17 | `actor_role` | text, or empty when null |
| 18 | `source` | text |
| 19 | `device_id` | uuid, or empty when null |
| 20 | `ip` | address without prefix length (`host(inet)`), or empty when null |
| 21 | `app_version` | text, or empty when null |
| 22 | `signature_ref` | uuid, or empty when null |
| 23 | `occurred_at_utc` | `YYYY-MM-DDTHH:MM:SS.ssssssZ`, UTC, always 6 fractional digits |
| 24 | `utc_offset_min` | decimal integer |
| 25 | `tz_id` | IANA zone name |

Fields deliberately **excluded**: `seq` (may contain gaps from rolled-back
transactions), `chain_ordinal`, `prev_hash`, `hash` (the chain columns, which
are computed *from* this digest).

A NULL and an empty string render identically. That is safe because the
lengths make the field boundaries unambiguous regardless, and no covered
column distinguishes the two semantically.

## 5. The chain hash

```
hash(n) = SHA-256( digest_input(event n) ‖ hash(n-1) )
hash(0) = 32 zero bytes                                   -- genesis
```

Concatenation is of raw bytes, digest input first. The genesis value anchors
ordinal 1, so removing the head of a chain is detectable.

## 6. Conformance

`spec/audit-digest-conformance.json` holds, per case, the event fields, the
expected digest input, its SHA-256, a previous hash, and the expected chain
hash. Every implementation runs it. `expected` values are derived by hand from
this document; only the hashes are computed mechanically. A fixture generated
from an implementation would prove nothing.

The fixture includes the v1 collision pair above, asserting that the two
events now produce **different** digests.

## 7. Versioning

Changing any rendering in section 4 changes every hash ever computed, so it
requires a new version tag in field 1 and both versions kept available —
records chained under v2 must keep verifying after v3 exists.

v1 was replaced rather than kept because it was never deployed and because a
digest with a known collision must not remain reachable. There is no v1
implementation in the codebase.
