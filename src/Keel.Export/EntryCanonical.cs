using System.Globalization;
using System.Security.Cryptography;
using System.Text.Json;
using Keel.Canonical;

namespace Keel.Export;

/// <summary>
/// Reconstructs the <c>keel-entry-v1</c> canonical projection from raw exported
/// data, independently of the database.
///
/// This is the load-bearing part of the offline verifier. If it simply trusted
/// a canonical form the database had already computed, the verifier would be
/// checking the database's arithmetic against itself and would prove nothing.
/// It rebuilds the projection from `entries.jsonl` and `parameter_values.jsonl`,
/// canonicalises with <see cref="KeelCanonical"/>, hashes, and compares to what
/// the signature committed to.
///
/// It must therefore agree byte-for-byte with <c>keel.entry_canonical()</c> in
/// migration 0015. That agreement is proven end to end: a real signature, made
/// by the database, must verify here.
/// </summary>
public static class EntryCanonical
{
    public const string CanonTag = "keel-entry-v1";

    public sealed record ValueRow(
        string TemplateParameterId,
        int RowOrdinal,
        string? Num,
        string? Txt,
        bool? Bool,
        string? Ts,
        string? Uom,
        string? NotRecorded,
        string Breach);

    public sealed record EntryRow(
        string EntryId,
        string TemplateVersionId,
        string TemplateSourceHashHex,
        string? AssetId,
        string ObservedAtUtc,
        int ObservedOffsetMin,
        string ObservedTz,
        string? BatchRef,
        string? LotRef,
        IReadOnlyList<ValueRow> Values,
        IReadOnlyList<string> AttachmentHashesHex);

    /// <summary>Builds the canonical JSON text. Key order is irrelevant here —
    /// KCF sorts — but the SHAPE and the value formatting must match the SQL
    /// exactly.</summary>
    public static string BuildJson(EntryRow e)
    {
        var sb = new System.Text.StringBuilder();
        using var w = new Utf8JsonWriter(new MemoryStream()); // placeholder, unused

        // Written by hand rather than with a serializer so that nulls,
        // number formatting and ordering are all explicit and reviewable
        // against the SQL side by side.
        string J(string? s) => s is null ? "null" : JsonSerializer.Serialize(s);

        sb.Append('{');
        sb.Append("\"canon\":").Append(J(CanonTag)).Append(',');
        sb.Append("\"entryId\":").Append(J(e.EntryId)).Append(',');
        sb.Append("\"templateVersionId\":").Append(J(e.TemplateVersionId)).Append(',');
        sb.Append("\"templateSourceHash\":").Append(J(e.TemplateSourceHashHex)).Append(',');
        sb.Append("\"assetId\":").Append(J(e.AssetId)).Append(',');
        sb.Append("\"observedAtUtc\":").Append(J(e.ObservedAtUtc)).Append(',');
        sb.Append("\"observedOffsetMin\":")
          .Append(e.ObservedOffsetMin.ToString(CultureInfo.InvariantCulture)).Append(',');
        sb.Append("\"observedTz\":").Append(J(e.ObservedTz)).Append(',');
        sb.Append("\"batchRef\":").Append(J(e.BatchRef)).Append(',');
        sb.Append("\"lotRef\":").Append(J(e.LotRef)).Append(',');

        // Ordered by (template_parameter_id, row_ordinal), matching the SQL's
        // ORDER BY. jsonb_agg preserves that order and KCF preserves array
        // order, so this ordering is part of the contract.
        var ordered = e.Values
            .OrderBy(v => v.TemplateParameterId, StringComparer.Ordinal)
            .ThenBy(v => v.RowOrdinal)
            .ToList();

        sb.Append("\"values\":[");
        for (var i = 0; i < ordered.Count; i++)
        {
            var v = ordered[i];
            if (i > 0) sb.Append(',');
            sb.Append('{');
            sb.Append("\"templateParameterId\":").Append(J(v.TemplateParameterId)).Append(',');
            sb.Append("\"rowOrdinal\":").Append(v.RowOrdinal.ToString(CultureInfo.InvariantCulture)).Append(',');
            sb.Append("\"num\":").Append(v.Num ?? "null").Append(',');
            sb.Append("\"txt\":").Append(J(v.Txt)).Append(',');
            sb.Append("\"bool\":").Append(v.Bool is null ? "null" : (v.Bool.Value ? "true" : "false")).Append(',');
            sb.Append("\"ts\":").Append(J(v.Ts)).Append(',');
            sb.Append("\"uom\":").Append(J(v.Uom)).Append(',');
            sb.Append("\"notRecorded\":").Append(J(v.NotRecorded)).Append(',');
            sb.Append("\"breach\":").Append(J(v.Breach));
            sb.Append('}');
        }
        sb.Append("],");

        var atts = e.AttachmentHashesHex.OrderBy(h => h, StringComparer.Ordinal).ToList();
        sb.Append("\"attachments\":[");
        for (var i = 0; i < atts.Count; i++)
        {
            if (i > 0) sb.Append(',');
            sb.Append(J(atts[i]));
        }
        sb.Append(']');
        sb.Append('}');

        return sb.ToString();
    }

    /// <summary>Canonicalise and hash — the value a signature commits to.</summary>
    public static byte[] ContentHash(EntryRow e)
        => SHA256.HashData(KeelCanonical.SerializeToUtf8(BuildJson(e)));
}
