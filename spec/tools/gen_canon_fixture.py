# Generates spec/canon-conformance.json.
#
# The `expected` strings below are derived BY HAND from spec/canonicalisation.md.
# Only the SHA-256 is computed mechanically. If expected were generated from an
# implementation the fixture would prove nothing.
#
# `input` is inserted into the file VERBATIM as raw JSON text so that numeric
# precision survives (json.loads would route big decimals through a float).

import hashlib, json, io

# (name, raw JSON input text, expected canonical output string)
CASES = [
    # --- literals -----------------------------------------------------
    ("null",                 "null",   "null"),
    ("true",                 "true",   "true"),
    ("false",                "false",  "false"),
    ("empty-object",         "{}",     "{}"),
    ("empty-array",          "[]",     "[]"),

    # --- numbers ------------------------------------------------------
    ("num-zero",             "0",                    "0"),
    ("num-negative-zero",    "-0",                   "0"),
    ("num-int",              "42",                   "42"),
    ("num-negative",         "-42.50",               "-42.5"),
    ("num-trailing-zeros",   "1.2300",               "1.23"),
    ("num-all-zero-fraction","1.000",                "1"),
    ("num-exponent-pos",     "1e3",                  "1000"),
    ("num-exponent-neg",     "1.5E-2",               "0.015"),
    ("num-leading-zero-frac","0.5",                  "0.5"),
    ("num-big-integer",      "123456789012345678901234567890",
                             "123456789012345678901234567890"),
    ("num-high-precision",   "0.1000000000000000055511151231257827",
                             "0.1000000000000000055511151231257827"),
    ("num-tiny",             "1e-20",                "0.00000000000000000001"),

    # --- strings ------------------------------------------------------
    ("str-empty",            '""',            '""'),
    ("str-simple",           '"abc"',         '"abc"'),
    ("str-quote",            '"a\\"b"',       '"a\\"b"'),
    ("str-backslash",        '"a\\\\b"',      '"a\\\\b"'),
    ("str-named-escapes",    '"\\b\\t\\n\\f\\r"', '"\\b\\t\\n\\f\\r"'),
    ("str-control-01",       '"\\u0001"',     '"\\u0001"'),
    ("str-control-1f",       '"\\u001f"',     '"\\u001f"'),
    # Solidus is NOT escaped.
    ("str-solidus",          '"a/b"',         '"a/b"'),
    # DEL is NOT escaped -- it is emitted literally.
    ("str-del",              '"\\u007f"',     '"\u007f"'),
    # Non-ASCII is emitted as literal UTF-8, never as \\u.
    ("str-non-ascii",        '"h\\u00e9llo"', '"h\u00e9llo"'),
    ("str-cjk",              '"\\u6e29\\u5ea6"', '"\u6e29\u5ea6"'),
    # Astral plane: one character, emitted as 4 UTF-8 bytes, not surrogates.
    ("str-astral",           '"\\ud83d\\ude00"', '"\U0001F600"'),

    # --- object key ordering ------------------------------------------
    # THE decisive case. PostgreSQL jsonb orders keys by (length, bytes) and
    # would render {"b":1,"aa":2}. KCF orders by bytes only: "aa" < "b".
    ("obj-key-order-by-bytes-not-length",
                             '{"b":1,"aa":2}',       '{"aa":2,"b":1}'),
    ("obj-key-order-ascii",  '{"c":1,"a":2,"b":3}',  '{"a":2,"b":3,"c":1}'),
    # 'z' is 0x7A; 'e-acute' is 0xC3 0xA9. So "z" sorts before the non-ASCII key.
    ("obj-key-order-non-ascii",
                             '{"\\u00e9":2,"z":1}',  '{"z":1,"\u00e9":2}'),
    ("obj-key-uppercase-first",
                             '{"a":1,"A":2}',        '{"A":2,"a":1}'),
    ("obj-key-with-escape",  '{"a\\"b":1}',          '{"a\\"b":1}'),
    ("obj-key-empty",        '{"":1}',               '{"":1}'),

    # --- structure ----------------------------------------------------
    ("arr-order-preserved",  "[3,1,2]",              "[3,1,2]"),
    ("arr-mixed",            '[null,true,1.10,"x"]', '[null,true,1.1,"x"]'),
    ("nested",               '{"z":[3,1,2],"a":{"c":1,"b":2}}',
                             '{"a":{"b":2,"c":1},"z":[3,1,2]}'),
    ("nested-empties",       '{"a":[{},[]]}',        '{"a":[{},[]]}'),
    ("no-whitespace",        '{ "a" : [ 1 , 2 ] }',  '{"a":[1,2]}'),

    # --- a realistic audit payload ------------------------------------
    ("audit-payload",
     '{"name":"Boiler 1","criticality":"A","tz_id":null,"lsl":0.50,"usl":12.000}',
     '{"criticality":"A","lsl":0.5,"name":"Boiler 1","tz_id":null,"usl":12}'),
]

parts = []
for name, raw_input, expected in CASES:
    # Validate the raw input really is JSON (structure only; value unused).
    json.loads(raw_input)
    sha = hashlib.sha256(expected.encode("utf-8")).hexdigest()
    parts.append(
        '  {\n'
        '    "name": %s,\n'
        '    "input": %s,\n'
        '    "expected": %s,\n'
        '    "expected_sha256": "%s"\n'
        '  }' % (json.dumps(name), raw_input, json.dumps(expected), sha)
    )

doc = (
    '{\n'
    '  "kcfVersion": 1,\n'
    '  "spec": "spec/canonicalisation.md",\n'
    '  "note": "expected values are hand-derived from the spec; only expected_sha256 is computed",\n'
    '  "cases": [\n'
    + ",\n".join(parts) +
    '\n  ]\n'
    '}\n'
)

import csv, os

here = os.path.dirname(os.path.abspath(__file__))
spec_dir = os.path.dirname(here)

with io.open(os.path.join(spec_dir, "canon-conformance.json"), "w",
             encoding="utf-8", newline="\n") as f:
    f.write(doc)

# Derived artifact: the same fixture as CSV so psql can \copy it without a
# Python dependency in the test path. Committed alongside the JSON so the two
# can be diffed if they ever drift.
with io.open(os.path.join(spec_dir, "canon-conformance.csv"), "w",
             encoding="utf-8", newline="") as f:
    w = csv.writer(f, lineterminator="\n")
    for name, raw_input, expected in CASES:
        sha = hashlib.sha256(expected.encode("utf-8")).hexdigest()
        w.writerow([name, raw_input, expected, sha])

print("wrote %d cases (json + csv)" % len(CASES))
