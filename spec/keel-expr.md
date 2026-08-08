# KeelExpr v1

**Status:** normative. Changes require a version bump, never an edit.

The expression language behind `visible_when`, `required_when`, `calc_expr`
and exception rules.

## Where it runs

Two implementations, and they must agree:

- **.NET**, server-side. 21 CFR 11.10(f) requires operational checks to enforce
  permitted sequencing; a rule enforced only in the UI is not enforced.
- **Dart**, on the device, so a form behaves correctly with no network.

PostgreSQL never evaluates KeelExpr. It stores the source text and the
compiled metadata; evaluation is an application concern. That is deliberate —
a third implementation would be a third thing to keep in agreement for no gain.

## Design constraints

**Total and terminating.** No loops, no recursion, no user-defined functions,
no I/O. Every expression either produces a value or fails to compile. An
operator filling in a round must never be able to hang the form.

**Deterministic across languages.** The same expression and context produce the
same value in .NET and Dart, byte for byte after rendering. This is what
`spec/expr-conformance.json` exists to prove.

**No binary floating point.** Same reasoning as
[canonicalisation](canonicalisation.md): process values originate in
PostgreSQL `numeric`. `0.1 + 0.2` must be `0.3`, not `0.30000000000000004`.
Implementations use an exact decimal type — `decimal` in .NET, the `decimal`
package in Dart, never `double`.

## Grammar

```
expr        := ternary
ternary     := or ( '?' expr ':' expr )?
or          := and ( 'or' and )*
and         := not ( 'and' not )*
not         := 'not' not | comparison
comparison  := additive ( ( '==' | '!=' | '<' | '<=' | '>' | '>=' ) additive )?
additive    := multiplicative ( ( '+' | '-' ) multiplicative )*
multiplicative := unary ( ( '*' | '/' | '%' ) unary )*
unary       := '-' unary | primary
primary     := NUMBER | STRING | 'true' | 'false' | 'null'
             | funcall | reference | '(' expr ')'
reference   := IDENT ( '.' IDENT )*
funcall     := IDENT '(' ( expr ( ',' expr )* )? ')'
```

Comparison is non-associative: `a < b < c` is a compile error, not a
silently-wrong nested comparison.

Strings are single- or double-quoted. `\\`, `\'`, `\"`, `\n`, `\t`, `\r` are
the only escapes. Comments are not supported.

## Values

Four types: **number** (exact decimal), **string**, **boolean**, **null**.

There is no date type. Timestamps are strings in RFC 3339 form, and
`daysBetween` / `hoursBetween` parse them.

## Null semantics

Three-valued logic, as in SQL, because in a data-capture domain "not yet
entered" is a real and common state that must not be confused with zero or
false.

- Arithmetic with null → null.
- Comparison with null → **null**, not false. `p.x > 5` is null when `x` is
  blank.
- `and`: `false and null` → false. `true and null` → null.
- `or`: `true or null` → true. `false or null` → null.
- `not null` → null.

**Boolean coercion.** Where a boolean is required — `visible_when`,
`required_when`, an exception rule — a null result coerces to **false**.

The consequence is deliberate and must be understood by template authors: a
field whose `visible_when` depends on a not-yet-entered parameter stays
**hidden** until the condition becomes determinable, and a field whose
`required_when` is undeterminable is **not required**. Failing open on
"required" is the safe direction; failing closed would block an operator from
submitting a round because of a rule that cannot yet be evaluated.

## Arithmetic

`+ - * %` are exact. `%` is the remainder with the sign of the dividend.

**Division** rounds the result to **15 decimal places, half away from zero**.
A fixed rule is specified because the two languages' native decimal division
differ at their precision limits, and "whatever the platform does" is not a
specification. Division by zero is an evaluation error, not null and not
infinity.

`+` concatenates when either operand is a string.

## References

| Reference | Type | Meaning |
|---|---|---|
| `p.<code>` | any | shorthand for `p.<code>.value` |
| `p.<code>.value` | any | the captured value, null if not recorded |
| `p.<code>.breach_level` | string | `NONE` / `ALERT` / `ACTION` / `SPEC` |
| `p.<code>.isBlank` | boolean | true when no value has been recorded |
| `asset.code`, `asset.type`, `asset.criticality` | string | |
| `shift.code` | string | |
| `entry.observed_at` | string | RFC 3339 |

An unknown parameter code is a **compile error**, not a null. Template
validation catches typos before a template is ever published, rather than
silently producing a rule that never fires.

## Functions

| Function | Notes |
|---|---|
| `abs(n)` `floor(n)` `ceil(n)` | |
| `round(n)` `round(n, places)` | half away from zero |
| `min(a, b, ...)` `max(a, b, ...)` | nulls ignored; all-null → null |
| `sum(a, ...)` `avg(a, ...)` `count(a, ...)` | nulls ignored; `count` counts non-null |
| `coalesce(a, ...)` | first non-null, else null |
| `isBlank(x)` | true for null and for the empty string |
| `contains(haystack, needle)` | case-sensitive substring |
| `matches(s, pattern)` | anchored; pattern restricted to the safe subset below |
| `daysBetween(a, b)` `hoursBetween(a, b)` | RFC 3339 strings, `b - a`, may be negative |
| `prior(p.<code>, n)` | **server-only** — see below |

## The `matches()` pattern subset

A pattern is **validated when the expression is compiled**, not when it runs,
and anything outside this grammar is a compile error:

```
pattern     := alternation
alternation := concat ( '|' concat )*
concat      := repeat*
repeat      := atom quantifier?
quantifier  := '*' | '+' | '?'
atom        := literal | '.' | '^' | '$' | class | '(' alternation ')'
class       := '[' '^'? classitem+ ']'
classitem   := classchar ( '-' classchar )?
escape      := '\' one of  . * + ? [ ] ( ) | \ ^ $ - d D w W s S
```

Not permitted: `{n,m}` repetition, lookahead and lookbehind, backreferences,
named or non-capturing group syntax, inline flags, unicode property classes.

**A quantifier may not be applied to a group that contains a quantifier or an
alternation.** So `(ab)+` is fine, `(a+)+` and `(a|aa)+` are not. This is the
rule that keeps matching linear: those two shapes are the classic sources of
exponential backtracking.

The restriction is deliberately conservative and mechanical rather than
clever. `(abc|def)+` is rejected even though it happens to be safe, because
deciding that in general requires prefix-overlap analysis, and a rule a
template author cannot predict is worse than one that is occasionally strict.
Rewrite it as `(abc)+|(def)+` or widen a character class.

### Why not simply time-limit the match

A timeout is not a specification. Two conforming implementations would produce
different answers for the same input depending on how fast the machine was,
which destroys exactly the determinism these specs exist to provide. .NET can
express a regex timeout and Dart cannot, so relying on one would also have
guaranteed the two implementations disagreed. Restricting the grammar makes
the behaviour identical and machine-independent, and moves the failure to
template approval where a human can act on it.

## `prior()` is server-only

`prior(p.x, 1)` is the previous recorded value of that parameter for the same
asset. It is needed for delta checks and counter rollover, and it requires a
database read.

Compilation therefore reports `RequiresServer`. A device **must not** silently
skip a rule it cannot evaluate: an entry whose validation includes a
server-only expression syncs as `PENDING_SERVER_VALIDATION` and is validated
on arrival.

Surfacing this is the whole point. A rule that quietly does not run offline is
worse than one that openly defers, because the operator believes they were
checked.

## Errors

Compile errors: syntax, unknown identifier, unknown function, wrong arity,
non-associative comparison chain, unknown parameter code.

Evaluation errors: division by zero, type mismatch (`"a" - 1`), malformed
timestamp. Evaluation errors do **not** produce null — null means "not
recorded", and conflating the two would hide genuine template bugs.

## Conformance

`spec/expr-conformance.json` is the authority. Each case gives an expression,
a context, and the expected result rendered with the KCF number rules. Adding
a case is a normal change; changing an existing expectation is a version bump.
