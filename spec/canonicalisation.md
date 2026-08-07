# Keel Canonical Form (KCF) v1

**Status:** normative. Changes require a version bump, never an edit.

## Why this exists

Signatures and the audit hash chain commit to a byte sequence. That byte
sequence must be reproducible by:

1. PostgreSQL (`keel.kcf()`), which computes the audit chain;
2. .NET (`Keel.Canonical`), which signs checkpoints and renders records;
3. Dart, on a mobile device with no network;
4. **A standalone verifier with no database and no Keel installation**, run by
   an inspector on an air-gapped laptop from a USB stick.

If those four disagree on a single byte, every signature and every chain link
downstream of the disagreement is unverifiable. This is the one specification
in the system that cannot be "fixed later" — records signed under a broken
canonicalisation stay broken for their entire retention period.

## Why not RFC 8785 (JCS)

JCS was the obvious candidate and was rejected on one specific point: it
defines number serialisation as ECMAScript `Number::toString`, i.e. IEEE-754
double formatting. Keel's numeric values originate in PostgreSQL `numeric`
columns — arbitrary precision — and a process value such as a totaliser
reading or a mass balance can exceed a double's 15–17 significant digits.
Routing those through a double is silent, irreversible data corruption inside
the very mechanism meant to prove data was not corrupted.

KCF keeps JCS's structure (sorted keys, no whitespace, minimal escapes) and
replaces its number rule with exact decimal.

The second, smaller reason: JCS sorts object keys by UTF-16 code unit, which
requires surrogate-pair-aware comparison. KCF sorts by UTF-8 bytes, which is
`memcmp` in every language and is what PostgreSQL's `C` collation already
does.

## Rules

Input is a JSON value. Output is a UTF-8 byte sequence.

### Structure
- No whitespace anywhere: no spaces after `:` or `,`, no newlines, no trailing
  newline.
- **Object**: `{` `key` `:` `value` (`,` `key` `:` `value`)* `}`
- **Array**: `[` `value` (`,` `value`)* `]` — element order is preserved.
- Empty object is `{}`. Empty array is `[]`.

### Object key ordering
Keys are sorted **ascending by their raw UTF-8 byte sequence**, compared as
unsigned bytes (`memcmp`). Not by length. Not by UTF-16 code unit. Not by any
locale collation.

Duplicate keys cannot occur: PostgreSQL `jsonb` discards them on ingest, and
KCF producers must reject input containing them rather than choose a winner.

### Literals
`null`, `true`, `false` — lowercase, unquoted.

### Strings
Wrapped in `"`. Exactly these escapes, and no others:

| Input | Output |
|---|---|
| `"` U+0022 | `\"` |
| `\` U+005C | `\\` |
| U+0008 | `\b` |
| U+0009 | `\t` |
| U+000A | `\n` |
| U+000C | `\f` |
| U+000D | `\r` |
| any other U+0000–U+001F | `\u00XX`, hex digits **lowercase** |

Everything else is emitted as literal UTF-8. In particular:
- `/` is **not** escaped.
- U+007F (DEL) is **not** escaped.
- Non-ASCII characters are **not** escaped — they are emitted as UTF-8 bytes.
- Lone surrogates are invalid input and must be rejected, not replaced.

### Numbers
Emitted as an exact decimal. No exponent, ever.

1. If the source has an exponent (`1e3`, `1.5E-2`), expand it to plain decimal.
2. Strip a leading `+`.
3. Strip leading zeros in the integer part, but keep one: `007` → `7`,
   `0.5` → `0.5`, `.5` → `0.5`.
4. Strip trailing zeros in the fraction: `1.2300` → `1.23`, `1.000` → `1`.
5. If no fraction digits remain, drop the decimal point: `1.` → `1`.
6. Negative zero normalises to `0`. There is exactly one representation of
   zero.
7. Precision is never reduced. `0.1000000000000000055511151231257827` is
   emitted in full.

Implementations **must not** parse numbers into a binary floating-point type
at any point. Normalise the decimal text directly, or use an arbitrary
precision decimal.

## Conformance

`spec/canon-conformance.json` is the authority. Every implementation runs it
in its own CI. Each case gives the input value, the expected canonical string,
and the expected SHA-256 of the canonical UTF-8 bytes (lowercase hex).

An implementation is conformant when all cases pass. Adding a case is a
normal change; changing an existing case's expectation is a KCF version bump.

## Versioning

Every hashed or signed record stores `canon_version`. Verification uses the
version recorded on the record, never the current one. When KCF v2 exists,
implementations keep v1 for as long as any v1 record is within retention —
which, for GMP batch records, can be decades.
