# Generates spec/audit-digest-conformance.json and .csv
#
# The `expected` digest input for each case is built HERE from the rule in
# spec/audit-digest.md section 3 -- length, colon, value, joined by U+001E --
# and NOT read out of either implementation. Only the SHA-256 values are
# computed mechanically. A fixture generated from an implementation would
# prove that implementation agrees with itself.
#
# The KCF renderings of old_val/new_val are likewise written by hand from
# spec/canonicalisation.md; spec/canon-conformance.json is what holds KCF
# itself to account.

import hashlib, json, io, csv, os

RS = ""
DIGEST_VERSION = "keel-audit-digest-v2"
CANON_VERSION = "kcf1"

# Field order is section 4 of the spec. Fields 1 and 2 are the version tags.
FIELDS = [
    "id", "tenant_id", "entity", "entity_id", "entity_version", "field",
    "action", "old_val_kcf", "new_val_kcf", "reason_code", "reason_text",
    "actor_id", "actor_printed_name", "actor_username", "actor_role",
    "source", "device_id", "ip", "app_version", "signature_ref",
    "occurred_at_utc", "utc_offset_min", "tz_id",
]

# A plain, fully-populated event that the interesting cases vary from.
BASE = {
    "id":                 "019fe637-0000-7000-8000-000000000001",
    "tenant_id":          "00000000-0000-7000-8000-00000000000a",
    "entity":             "asset",
    "entity_id":          "019fe637-0000-7000-8000-0000000000aa",
    "entity_version":     "",
    "field":              "",
    "action":             "CREATE",
    "old_val":            None,          # raw JSON text, or None
    "old_val_kcf":        "",
    "new_val":            None,
    "new_val_kcf":        "",
    "reason_code":        "",
    "reason_text":        "",
    "actor_id":           "00000000-0000-7000-8000-0000000000f1",
    "actor_printed_name": "Nadia Rao",
    "actor_username":     "",
    "actor_role":         "",
    "source":             "UI",
    "device_id":          "",
    "ip":                 "",
    "app_version":        "",
    "signature_ref":      "",
    "occurred_at_utc":    "2026-08-09T00:00:00.000000Z",
    "utc_offset_min":     "0",
    "tz_id":              "UTC",
}


def case(name, **overrides):
    e = dict(BASE)
    e.update(overrides)
    return (name, e)


CASES = [
    # --- the shape of the thing ---------------------------------------
    case("minimal"),

    case("fully-populated",
         entity="log_entry",
         entity_version="7",
         field="status",
         action="MODIFY",
         old_val='{"status":"DRAFT"}',      old_val_kcf='{"status":"DRAFT"}',
         new_val='{"status":"SUBMITTED"}',  new_val_kcf='{"status":"SUBMITTED"}',
         reason_code="MOC",
         reason_text="CR-2214",
         actor_username="n.rao",
         actor_role="SHIFT_INCHARGE",
         source="API",
         device_id="019fe637-0000-7000-8000-0000000000d1",
         ip="10.4.2.17",
         app_version="1.4.2",
         signature_ref="019fe637-0000-7000-8000-0000000000f5",
         occurred_at_utc="2026-03-14T09:26:53.589793Z",
         utc_offset_min="330",
         tz_id="Asia/Kolkata"),

    # --- null and empty render identically; lengths keep it unambiguous
    case("empty-strings-not-null",
         field="", reason_code="", reason_text="",
         actor_username="", actor_role=""),

    case("negative-offset", utc_offset_min="-360", tz_id="America/Chicago"),
    case("entity-version-zero", entity_version="0"),

    # --- jsonb goes through KCF, not through PostgreSQL's jsonb::text --
    # Keys sort by UTF-8 bytes, so "aa" follows "b". jsonb::text would emit
    # {"b": 1, "aa": 2}: length-first, and a space after ':' and ','.
    case("kcf-key-order",
         action="MODIFY",
         new_val='{"b":1,"aa":2}', new_val_kcf='{"aa":2,"b":1}'),

    case("kcf-number-normalisation",
         action="MODIFY",
         new_val='{"v":1.2300}', new_val_kcf='{"v":1.23}'),

    case("kcf-high-precision",
         action="MODIFY",
         new_val='{"v":0.1000000000000000055511151231257827}',
         new_val_kcf='{"v":0.1000000000000000055511151231257827}'),

    case("kcf-nested-and-empty",
         action="MODIFY",
         old_val='{"a":{},"b":[]}',        old_val_kcf='{"a":{},"b":[]}',
         new_val='{"a":{"z":[1,2]},"b":[]}', new_val_kcf='{"a":{"z":[1,2]},"b":[]}'),

    case("kcf-only-old-val",
         action="DELETE",
         old_val='{"code":"BLR-01"}', old_val_kcf='{"code":"BLR-01"}'),

    # --- lengths are OCTETS, not characters or UTF-16 units -------------
    # 'é' is 2 bytes, 1 character. PostgreSQL length() would say 8 for
    # 'Renée D'... and .NET String.Length would agree with it, which is
    # exactly why neither may be used.
    case("multibyte-latin", actor_printed_name="Renée Dubois"),

    # Devanagari: 3 bytes per code point.
    case("multibyte-devanagari", actor_printed_name="स्नेह पटेल", tz_id="Asia/Kolkata"),

    # Non-BMP. One code point, 4 UTF-8 bytes, TWO UTF-16 code units -- the
    # case where String.Length and the byte count actually diverge.
    case("non-bmp", reason_text="post-mortem \U0001F525 incident"),

    # --- THE COLLISION THAT KILLED v1 ----------------------------------
    # These two events rendered to identical bytes under v1, because the
    # separator injected into actor_printed_name was compensated by the one
    # injected into actor_role. Under v2 the lengths differ, so the digests
    # differ. The fixture asserts that they do -- see the paired assertion
    # in the SQL and .NET conformance tests.
    case("v1-collision-a",
         actor_printed_name="Nadia" + RS + "n.operator",
         actor_username="OPERATOR",
         actor_role="UI",
         source="API"),

    case("v1-collision-b",
         actor_printed_name="Nadia",
         actor_username="n.operator",
         actor_role="OPERATOR" + RS + "UI",
         source="API"),

    # A separator on its own, with nothing compensating it.
    case("separator-in-reason-text", reason_text="before" + RS + "after"),

    # A field whose value looks like a length prefix. Nothing special
    # happens -- the real length is prepended regardless.
    case("value-looks-like-a-prefix", reason_code="7:abcdefg"),

    # --- awkward but legal text ----------------------------------------
    case("colon-heavy", reason_text="a:b:c::d"),
    case("newline-and-tab", reason_text="line one\nline two\tend"),
    case("quotes-and-backslash", reason_text='she said "no\\yes"'),
]


def digest_input(e):
    """Section 3: <octet-length> ':' <field>, joined by U+001E."""
    parts = [DIGEST_VERSION, CANON_VERSION] + [e[f] for f in FIELDS]
    return RS.join("%d:%s" % (len(p.encode("utf-8")), p) for p in parts)


# A fixed, arbitrary previous hash, so the chain-hash expectation exercises
# the concatenation rather than the genesis special case. One case uses
# genesis explicitly.
PREV = "1f" * 32
GENESIS = "00" * 32

here = os.path.dirname(os.path.abspath(__file__))
spec_dir = os.path.dirname(here)

records = []
for name, e in CASES:
    prev = GENESIS if name == "minimal" else PREV
    expected = digest_input(e)
    raw = expected.encode("utf-8")
    records.append({
        "name": name,
        "event": {
            "id": e["id"],
            "tenant_id": e["tenant_id"],
            "entity": e["entity"],
            "entity_id": e["entity_id"],
            "entity_version": int(e["entity_version"]) if e["entity_version"] != "" else None,
            "field": e["field"] or None,
            "action": e["action"],
            "old_val": e["old_val"],
            "new_val": e["new_val"],
            "reason_code": e["reason_code"] or None,
            "reason_text": e["reason_text"] or None,
            "actor_id": e["actor_id"],
            "actor_printed_name": e["actor_printed_name"],
            "actor_username": e["actor_username"] or None,
            "actor_role": e["actor_role"] or None,
            "source": e["source"],
            "device_id": e["device_id"] or None,
            "ip": e["ip"] or None,
            "app_version": e["app_version"] or None,
            "signature_ref": e["signature_ref"] or None,
            "occurred_at_utc": e["occurred_at_utc"],
            "utc_offset_min": int(e["utc_offset_min"]),
            "tz_id": e["tz_id"],
        },
        "expected": expected,
        "expected_sha256": hashlib.sha256(raw).hexdigest(),
        "prev_hash": prev,
        "expected_chain_hash": hashlib.sha256(raw + bytes.fromhex(prev)).hexdigest(),
    })

# `old_val` / `new_val` are emitted as RAW JSON TEXT, not parsed, so that
# numeric precision survives -- json.loads would route a 34-digit decimal
# through a float and silently destroy the case it exists to test.
lines = []
for r in records:
    ev = r["event"]
    body = []
    for k, v in ev.items():
        if k in ("old_val", "new_val"):
            body.append('        "%s": %s' % (k, v if v is not None else "null"))
        else:
            body.append('        "%s": %s' % (k, json.dumps(v, ensure_ascii=False)))
    lines.append(
        '    {\n'
        '      "name": %s,\n'
        '      "event": {\n%s\n      },\n'
        '      "expected": %s,\n'
        '      "expected_sha256": %s,\n'
        '      "prev_hash": %s,\n'
        '      "expected_chain_hash": %s\n'
        '    }' % (
            json.dumps(r["name"]),
            ",\n".join(body),
            json.dumps(r["expected"], ensure_ascii=False),
            json.dumps(r["expected_sha256"]),
            json.dumps(r["prev_hash"]),
            json.dumps(r["expected_chain_hash"]),
        ))

doc = (
    '{\n'
    '  "digestVersion": "keel-audit-digest-v2",\n'
    '  "kcfVersion": 1,\n'
    '  "spec": "spec/audit-digest.md",\n'
    '  "note": "expected values are hand-derived from the spec; only the hashes are computed",\n'
    '  "cases": [\n'
    + ",\n".join(lines) +
    '\n  ]\n'
    '}\n'
)

with io.open(os.path.join(spec_dir, "audit-digest-conformance.json"), "w",
             encoding="utf-8", newline="\n") as f:
    f.write(doc)

# Derived artifact: the same fixture as CSV so psql can \copy it without a
# Python dependency in the test path.
with io.open(os.path.join(spec_dir, "audit-digest-conformance.csv"), "w",
             encoding="utf-8", newline="") as f:
    w = csv.writer(f, lineterminator="\n")
    for r in records:
        ev = r["event"]
        w.writerow([
            r["name"], ev["id"], ev["tenant_id"], ev["entity"], ev["entity_id"],
            "" if ev["entity_version"] is None else ev["entity_version"],
            "" if ev["field"] is None else ev["field"],
            ev["action"],
            "" if ev["old_val"] is None else ev["old_val"],
            "" if ev["new_val"] is None else ev["new_val"],
            "" if ev["reason_code"] is None else ev["reason_code"],
            "" if ev["reason_text"] is None else ev["reason_text"],
            ev["actor_id"], ev["actor_printed_name"],
            "" if ev["actor_username"] is None else ev["actor_username"],
            "" if ev["actor_role"] is None else ev["actor_role"],
            ev["source"],
            "" if ev["device_id"] is None else ev["device_id"],
            "" if ev["ip"] is None else ev["ip"],
            "" if ev["app_version"] is None else ev["app_version"],
            "" if ev["signature_ref"] is None else ev["signature_ref"],
            ev["occurred_at_utc"], ev["utc_offset_min"], ev["tz_id"],
            r["expected"], r["expected_sha256"], r["prev_hash"],
            r["expected_chain_hash"],
        ])

print("wrote %d audit digest cases (json + csv)" % len(records))
