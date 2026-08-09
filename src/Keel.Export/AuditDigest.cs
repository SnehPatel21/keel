using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Keel.Canonical;

namespace Keel.Export;

/// <summary>
/// The exact bytes an audit event's hash commits to.
///
/// This is an independent reimplementation of <c>keel.audit_digest_input()</c>
/// (db/migrations/0008_canonical_form.sql). It exists so that the offline
/// verifier can recompute the audit hash chain from the exported data alone,
/// rather than asking the database that produced the export whether the
/// export is honest.
///
/// The two implementations must agree byte-for-byte. They are cross-checked
/// end-to-end by scripts/export-e2e.ps1, which exports a real chain and then
/// re-derives every hash here with no database reachable. If they ever
/// diverge, every event in the bundle fails at once — which is the correct
/// failure mode for a disagreement about what a signature means.
///
/// 0006 originally rendered old_val/new_val with jsonb::text, which is
/// deterministic inside PostgreSQL but is not reproducible anywhere else: it
/// emits a space after ':' and ',' and sorts object keys by (length, bytes).
/// 0008 rebound the digest to KCF precisely so this class could exist.
/// </summary>
public static class AuditDigest
{
    /// <summary>Record separator U+001E. It cannot occur unescaped in any
    /// rendered field, so the concatenation is unambiguous without lengths.</summary>
    private const char Rs = '';

    /// <summary>Canonicalisation version tag, carried INSIDE the digest so a
    /// future KCF v2 cannot be silently substituted for v1.</summary>
    public const string CanonVersion = "kcf1";

    /// <summary>The 32 zero bytes that precede the first event of a chain.</summary>
    public static readonly byte[] Genesis = new byte[32];

    /// <summary>
    /// Builds the digest input for one exported audit event.
    /// </summary>
    /// <exception cref="AuditDigestFieldMissingException">
    /// A field the digest requires is absent from the export. This is not a
    /// tampering finding — it means the bundle is incomplete, and saying so
    /// precisely is more useful than reporting every event as altered.
    /// </exception>
    public static byte[] Input(JsonElement e)
    {
        var sb = new StringBuilder();

        sb.Append(CanonVersion).Append(Rs);
        sb.Append(Required(e, "id")).Append(Rs);
        sb.Append(Required(e, "tenant_id")).Append(Rs);
        sb.Append(Required(e, "entity")).Append(Rs);
        sb.Append(Required(e, "entity_id")).Append(Rs);
        sb.Append(OptionalInt(e, "entity_version")).Append(Rs);
        sb.Append(Optional(e, "field")).Append(Rs);
        sb.Append(Required(e, "action")).Append(Rs);
        sb.Append(OptionalJson(e, "old_val")).Append(Rs);
        sb.Append(OptionalJson(e, "new_val")).Append(Rs);
        sb.Append(Optional(e, "reason_code")).Append(Rs);
        sb.Append(Optional(e, "reason_text")).Append(Rs);
        sb.Append(Required(e, "actor_id")).Append(Rs);
        sb.Append(Required(e, "actor_printed_name")).Append(Rs);
        sb.Append(Optional(e, "actor_username")).Append(Rs);
        sb.Append(Optional(e, "actor_role")).Append(Rs);
        sb.Append(Required(e, "source")).Append(Rs);
        sb.Append(Optional(e, "device_id")).Append(Rs);
        sb.Append(Optional(e, "ip")).Append(Rs);
        sb.Append(Optional(e, "app_version")).Append(Rs);
        sb.Append(Optional(e, "signature_ref")).Append(Rs);
        sb.Append(Required(e, "occurred_at_utc")).Append(Rs);
        sb.Append(RequiredInt(e, "utc_offset_min")).Append(Rs);
        sb.Append(Required(e, "tz_id"));

        return new UTF8Encoding(false, true).GetBytes(sb.ToString());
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

    // -- field rendering ---------------------------------------------------
    //
    // Mirrors the SQL exactly: NOT NULL columns are rendered directly, nullable
    // columns through coalesce(..., ''). A missing REQUIRED field is a defect
    // in the export, not a hash mismatch, so it is reported as its own thing.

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
