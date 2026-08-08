# Generates spec/expr-conformance.json.
#
# Every `expect` below is derived BY HAND from spec/keel-expr.md. None of it is
# captured from an implementation -- a fixture generated from the code it tests
# proves only that the code is self-consistent.
#
# `expect` is the canonical rendering of the result: numbers use the KCF number
# rules (exact decimal, no exponent, no trailing zeros), booleans are
# true/false, null is null, strings are verbatim.

import io, json, os

CONTEXT = {
    "p": {
        "steam_pressure": {"value": "9.6",  "breach_level": "ALERT"},
        "steam_temp":     {"value": "540",  "breach_level": "NONE"},
        "drum_level":     {"value": "62.5", "breach_level": "NONE"},
        "fuel_flow":      {"value": "3",    "breach_level": "NONE"},
        "steam_flow":     {"value": "10",   "breach_level": "NONE"},
        "blowdown_done":  {"value": True,   "breach_level": "NONE"},
        "operator_note":  {"value": "",     "breach_level": "NONE"},
        "remarks":        {"value": None,   "breach_level": "NONE"},
    },
    "asset": {"code": "BLR-01", "type": "BOILER", "criticality": "A"},
    "shift": {"code": "C"},
    "entry": {"observed_at": "2026-08-08T02:00:00Z"},
    "prior": {"steam_pressure": ["9.4", "9.1"]},
    "now": "2026-08-08T02:30:00Z",
}

# (name, expression, expect) -- expect None means "see ERRORS"
OK = [
    # ---- arithmetic, exact decimal --------------------------------------
    ("add",                    "1 + 2",                     "3"),
    ("no-binary-float",        "0.1 + 0.2",                 "0.3"),
    ("subtract",               "9.6 - 9.4",                 "0.2"),
    ("multiply",               "1.1 * 3",                   "3.3"),
    ("divide-exact",           "10 / 4",                    "2.5"),
    ("divide-repeating",       "1 / 3",                     "0.333333333333333"),
    ("modulo",                 "10 % 3",                    "1"),
    ("modulo-sign-of-dividend","-7 % 3",                    "-1"),
    ("precedence-mul-first",   "2 + 3 * 4",                 "14"),
    ("precedence-parens",      "(2 + 3) * 4",               "20"),
    ("unary-minus",            "-5 + 3",                    "-2"),
    ("negative-zero-renders-0","0 - 0",                     "0"),

    # ---- rounding, half away from zero ----------------------------------
    ("abs",                    "abs(-4.5)",                 "4.5"),
    ("round-half-up",          "round(2.5)",                "3"),
    ("round-half-up-negative", "round(-2.5)",               "-3"),
    ("round-places",           "round(3.14159, 2)",         "3.14"),
    ("floor-negative",         "floor(-1.5)",               "-2"),
    ("ceil-negative",          "ceil(-1.5)",                "-1"),

    # ---- references ------------------------------------------------------
    ("ref-shorthand",          "p.steam_pressure",              "9.6"),
    ("ref-value",              "p.steam_pressure.value",        "9.6"),
    ("ref-breach",             "p.steam_pressure.breach_level", "ALERT"),
    ("ref-isblank-false",      "p.steam_pressure.isBlank",      "false"),
    ("ref-isblank-true",       "p.remarks.isBlank",             "true"),
    ("ref-asset",              "asset.criticality",             "A"),
    ("ref-shift",              "shift.code",                    "C"),
    ("ref-boolean-param",      "p.blowdown_done",               "true"),

    # ---- three-valued logic ---------------------------------------------
    ("null-value",             "p.remarks",                 "null"),
    ("null-arithmetic",        "p.remarks + 1",             "null"),
    ("null-comparison",        "p.remarks > 5",             "null"),
    ("null-equality-is-null",  "p.remarks == null",         "null"),
    ("false-and-null",         "false and p.remarks",       "false"),
    ("true-and-null",          "true and p.remarks",        "null"),
    ("true-or-null",           "true or p.remarks",         "true"),
    ("false-or-null",          "false or p.remarks",        "null"),
    ("not-null",               "not p.remarks",             "null"),
    ("null-and-null",          "p.remarks and p.remarks",   "null"),

    # ---- blank vs null vs zero ------------------------------------------
    ("isblank-null",           "isBlank(p.remarks)",        "true"),
    ("isblank-empty-string",   "isBlank(p.operator_note)",  "true"),
    ("isblank-number",         "isBlank(p.steam_pressure)", "false"),
    ("coalesce-picks-second",  "coalesce(p.remarks, 0)",    "0"),
    ("coalesce-all-null",      "coalesce(p.remarks, null)", "null"),

    # ---- aggregates skip nulls, they are not zero ------------------------
    ("avg-skips-null",         "avg(10, p.remarks, 20)",    "15"),
    ("sum-skips-null",         "sum(10, p.remarks, 20)",    "30"),
    ("count-counts-non-null",  "count(10, p.remarks, 20)",  "2"),
    ("min-skips-null",         "min(5, p.remarks, 3)",      "3"),
    ("max-skips-null",         "max(5, p.remarks, 3)",      "5"),
    ("avg-all-null",           "avg(p.remarks)",            "null"),

    # ---- strings ---------------------------------------------------------
    ("concat",                 "'a' + 'b'",                 "ab"),
    ("concat-number",          '"x" + 1',                   "x1"),
    ("contains-true",          "contains('boiler feed', 'feed')", "true"),
    ("contains-false",         "contains('boiler feed', 'Feed')", "false"),
    ("matches-anchored-true",  "matches('BLR-01', 'BLR-[0-9]+')", "true"),
    ("matches-anchored-false", "matches('BLR-01x', 'BLR-[0-9]+')", "false"),
    ("matches-alternation",    "matches('def', 'abc|def')",       "true"),
    ("matches-group-repeat",   "matches('ababab', '(ab)+')",      "true"),
    # The pattern needs a literal backslash, so the KeelExpr string escapes it.
    # '\d' on its own is not a valid KeelExpr string escape.
    ("matches-escape-class",   r"matches('BLR-01', 'BLR-\\d+')",  "true"),
    ("matches-dot",            "matches('ab', 'a.')",             "true"),
    ("matches-negated-class",  "matches('x', '[^0-9]')",          "true"),
    ("matches-optional",       "matches('color', 'colou?r')",     "true"),
    ("string-equality",        "asset.type == 'BOILER'",    "true"),
    ("string-ordering",        "asset.type < 'C'",          "true"),
    ("string-escape",          r"'a\'b'",                   "a'b"),

    # ---- conditions ------------------------------------------------------
    ("ternary",                "p.drum_level > 60 ? 'high' : 'ok'", "high"),
    ("ternary-null-cond-false","p.remarks > 60 ? 'high' : 'ok'",    "ok"),
    ("breach-check",           "p.steam_pressure.breach_level == 'ALERT'", "true"),
    ("compound",               "p.drum_level > 60 and p.steam_pressure < 10", "true"),

    # ---- time ------------------------------------------------------------
    ("hours-between",          "hoursBetween(entry.observed_at, now())", "0.5"),
    ("days-between",           "daysBetween('2026-08-01T00:00:00Z', '2026-08-08T00:00:00Z')", "7"),
    ("days-between-negative",  "daysBetween('2026-08-08T00:00:00Z', '2026-08-01T00:00:00Z')", "-7"),

    # ---- server-only -----------------------------------------------------
    ("prior",                  "prior(p.steam_pressure, 1)", "9.4"),
    ("prior-delta",            "p.steam_pressure - prior(p.steam_pressure, 1)", "0.2"),

    # ---- a real template expression --------------------------------------
    # (10 * 2.26) / (3 * 42.5) * 100 = 22.6 / 127.5 * 100
    # 22.6 / 127.5 = 0.177254901960784313..., to 15 dp = 0.177254901960784
    # x 100 = 17.7254901960784
    ("boiler-efficiency",
     "(p.steam_flow * 2.26) / (p.fuel_flow * 42.5) * 100",
     "17.7254901960784"),
]

# (name, expression, phase) where phase is 'compile' or 'eval'
ERRORS = [
    ("chained-comparison",     "1 < 2 < 3",                  "compile"),
    ("assignment-not-operator","1 = 2",                      "compile"),
    ("unknown-parameter",      "p.does_not_exist",           "compile"),
    ("unknown-function",       "frobnicate(1)",              "compile"),
    ("unknown-member",         "p.steam_pressure.bogus",     "compile"),
    ("unknown-asset-member",   "asset.bogus",                "compile"),
    ("unknown-root",           "widget.thing",               "compile"),
    ("incomplete-expression",  "1 +",                        "compile"),
    ("unterminated-string",    "'abc",                       "compile"),
    ("exponent-rejected",      "1e3",                        "compile"),
    ("empty",                  "   ",                        "compile"),
    # matches() patterns are restricted to a subset that cannot backtrack
    # exponentially, and the restriction is enforced when the expression is
    # COMPILED -- not when an operator is halfway through a round.
    # '\d' is not a valid KeelExpr STRING escape; a pattern needing a
    # backslash must write '\\d'. Caught by the lexer, before the pattern
    # guard ever sees it.
    ("matches-bad-string-escape",   r"matches('a', '\d')",          "compile"),
    ("matches-nested-quantifier",   "matches('a', '(a+)+')",        "compile"),
    ("matches-quantified-alt",      "matches('a', '(a|aa)+')",      "compile"),
    ("matches-stacked-quantifier",  "matches('a', 'a**')",          "compile"),
    ("matches-counted-repetition",  "matches('a', 'a{2,3}')",       "compile"),
    ("matches-lookahead",           "matches('a', '(?=a)a')",       "compile"),
    ("matches-noncapturing-group",  "matches('a', '(?:a)')",        "compile"),
    ("matches-bad-escape",          r"matches('a', '\p{L}')",       "compile"),
    ("matches-unterminated-group",  "matches('a', '(a')",           "compile"),
    ("matches-unterminated-class",  "matches('a', '[a')",           "compile"),
    ("matches-empty-class",         "matches('a', '[]')",           "compile"),
    ("matches-nothing-to-repeat",   "matches('a', '+a')",           "compile"),

    ("divide-by-zero",         "1 / 0",                      "eval"),
    ("type-mismatch",          "'a' - 1",                    "eval"),
    ("compare-across-types",   "1 < 'a'",                    "eval"),
    ("bad-timestamp",          "daysBetween('not-a-date', entry.observed_at)", "eval"),
]

cases = []
for name, expr, expect in OK:
    cases.append({"name": name, "expr": expr, "expect": expect})
for name, expr, phase in ERRORS:
    cases.append({"name": name, "expr": expr, "error": phase})

doc = {
    "exprVersion": 1,
    "spec": "spec/keel-expr.md",
    "note": "expect values are hand-derived from the spec, never captured from an implementation",
    "context": CONTEXT,
    "cases": cases,
}

here = os.path.dirname(os.path.abspath(__file__))
out = os.path.join(os.path.dirname(here), "expr-conformance.json")
with io.open(out, "w", encoding="utf-8", newline="\n") as f:
    json.dump(doc, f, indent=2, ensure_ascii=False)
    f.write("\n")

print("wrote %d cases (%d value, %d error)" % (len(cases), len(OK), len(ERRORS)))
