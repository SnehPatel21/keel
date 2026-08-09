using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Keel.Canonical;

namespace Keel.Export;

/// <summary>
/// The exact bytes an audit event's hash commits to. Audit digest v2.
///
/// Normative specification: <c>spec/audit-digest.md</c>.
/// Conformance fixture: <c>spec/audit-digest-conformance.json</c>.
///
/// This is an independent reimplementation of <c>keel.audit_digest_input()</c>
/// (db/migrations/0018_audit_digest_v2.sql). It exists so that the offline
/// verifier can recompute the audit hash chain from the exported data alone,
/// rather than asking the database that produced an export whether the export
/// is honest. The two implementations must agree byte-for-byte, and both run
/// the same fixture.
///
/// WHY EVERY FIELD CARRIES ITS LENGTH. v1 joined the fields with U+001E and
/// argued the separator could not occur inside a value. It can - several
/// covered columns are free text. Injecting a separator into one field adds
/// one to the concatenation and is caught, but a separator injected into one
/// field can be COMPENSATED by one injected into another, leaving the field
/// count and the separator count unchanged and the bytes identical. Four
/// adjacent free-text columns is all it takes, and the digest has exactly
/// that run: actor_printed_name, actor_username, actor_role, source. The
/// consequence was that an audited action's attribution could be rewritten
/// without breaking the chain. See spec/audit-digest.md section 2.
///
/// Lengths were chosen over escaping deliberately: an escape table is a
/// second specification that two implementations must agree on character by
/// character, and a byte count has no edge cases.
/// </summary>
public static class AuditDigest
{
    /// <summary>Record separator U+001E. Retained so the digest input stays
    /// legible when debugging; the lengths, not this, are what make the
    /// encoding unambiguous.</summary>
    // Written as an escape, not a literal control character: a raw U+001E in
    // source survives poorly through editors, diffs and clipboards.
    private const char Rs = '';

    /// <summary>Digest format tag, carried INSIDE the digest.</summary>
    public const string DigestVersion = "keel-audit-digest-v2";

    /// <summary>Canonicalisation version tag, carried INSIDE the digest so a
    /// future KCF v2 cannot be silently substituted for v1.</summary>
    public const string CanonVersion = "kcf1";

    /// <summary>The 32 zero bytes that precede the first event of a chain.</summary>
    public static readonly byte[] Genesis = new byte[32];

    private static readonly UTF8Encoding Utf8Strict = new(false, true);

    /// <summary>
    /// Builds the digest input for one exported audit event.
    /// </summary>
    /// <exception cref="AuditDigestFieldMissingException">
    /// A field the digest requires is absent from the export. This is not a
    /// tampering finding - it means the bundle is incomplete, and saying so
    /// precisely is more useful than reporting every event as altered.
    /// </exception>
    public static byte[] Input(JsonElement e)
    {
        var sb = new StringBuilder();

        Field(sb, DigestVersion);
        Field(sb, CanonVersion);
        Field(sb, Required(e, "id"));
        Field(sb, Required(e, "tenant_id"));
        Field(sb, Required(e, "entity"));
        Field(sb, Required(e, "entity_id"));
        Field(sb, OptionalInt(e, "entity_version"));
        Field(sb, Optional(e, "field"));
        Field(sb, Required(e, "action"));
        Field(sb, OptionalJson(e, "old_val"));
        Field(sb, OptionalJson(e, "new_val"));
        Field(sb, Optional(e, "reason_code"));
        Field(sb, Optional(e, "reason_text"));
        Field(sb, Required(e, "actor_id"));
        Field(sb, Required(e, "actor_printed_name"));
        Field(sb, Optional(e, "actor_username"));
        Field(sb, Optional(e, "actor_role"));
        Field(sb, Required(e, "source"));
        Field(sb, Optional(e, "device_id"));
        Field(sb, Optional(e, "ip"));
        Field(sb, Optional(e, "app_version"));
        Field(sb, Optional(e, "signature_ref"));
        Field(sb, Required(e, "occurred_at_utc"));
        Field(sb, RequiredInt(e, "utc_offset_min"));
        Field(sb, Required(e, "tz_id"));

        return Utf8Strict.GetBytes(sb.ToString());
    }

    /// <summary>SHA-256 over the digest input concatenated with the previous
    /// event's hash. Matches <c>sha256(keel.audit_digest_input(e) || prev)</c>.</summary>
    public static byte[] Hash(JsonElement e, byte[] prevHash)
    {
        var input = Input(e);
        var buf = new byte[input.Length + prevHash.Length];
        input.CopyTo(buf, 0);
        prevHash.CopyTo(buf, input.Length);
        return SHA256.HashData(buf);
    }

    /// <summary>
    /// Appends one field as UTF-8 octet length, colon, value - separated from
    /// the previous field by U+001E.
    ///
    /// GetByteCount, not Length: String.Length counts UTF-16 code units and
    /// PostgreSQL's length() counts characters. Neither equals the byte count
    /// for non-BMP text, and only the byte count is portable.
    /// </summary>
    private static void Field(StringBuilder sb, string value)
    {
        if (sb.Length > 0) sb.Append(Rs);
        sb.Append(Utf8Strict.GetByteCount(value).ToString(CultureInfo.InvariantCulture))
          .Append(':')
          .Append(value);
    }

    // -- field rendering ---------------------------------------------------
    //
    // Mirrors the SQL exactly: NOT NULL columns are rendered directly,
    // nullable columns through coalesce(..., ''). A missing REQUIRED field is
    // a defect in the export, not a hash mismatch, so it is reported as its
    // own thing.

    private static string Required(JsonElement e, string name)
    {
        if (!e.TryGetProperty(name, out var v) || v.ValueKind == JsonValueKind.Null)
            throw new AuditDigestFieldMissingException(name);
        return v.ValueKind == JsonValueKind.String ? v.GetString()! : v.GetRawText();
    }

    private static string RequiredInt(JsonElement e, string name)
    {
        if (!e.TryGetProperty(name, out var v) || v.ValueKind == JsonValueKind.Null)
            throw new AuditDigestFieldMissingException(name);
        return v.GetInt64().ToString(CultureInfo.InvariantCulture);
    }

    private static string Optional(JsonElement e, string name)
        => e.TryGetProperty(name, out var v) && v.ValueKind != JsonValueKind.Null
            ? (v.ValueKind == JsonValueKind.String ? v.GetString()! : v.GetRawText())
            : "";

    private static string OptionalInt(JsonElement e, string name)
        => e.TryGetProperty(name, out var v) && v.ValueKind != JsonValueKind.Null
            ? v.GetInt64().ToString(CultureInfo.InvariantCulture)
            : "";

    /// <summary>
    /// A jsonb column, re-canonicalised here rather than taken as transported.
    ///
    /// The export carries old_val/new_val as ordinary nested JSON, which is
    /// PostgreSQL's own serialisation and NOT canonical. Running KCF over the
    /// reparsed value is what makes this independent: we are asserting that
    /// the same logical value canonicalises identically in both languages,
    /// which is exactly the claim spec/canon-conformance.json pins down.
    /// </summary>
    private static string OptionalJson(JsonElement e, string name)
        => e.TryGetProperty(name, out var v) && v.ValueKind != JsonValueKind.Null
            ? KeelCanonical.Serialize(v)
            : "";
}

public sealed class AuditDigestFieldMissingException(string field)
    : Exception($"The exported audit event is missing '{field}', which the digest covers. " +
                "The chain cannot be recomputed from an incomplete export.")
{
    public string Field { get; } = field;
}
