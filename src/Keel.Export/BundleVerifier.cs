using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Keel.Attestation;

namespace Keel.Export;

public sealed record Finding(string Severity, string Check, string Message);

/// <summary>
/// Verifies an Inspection Export with no database and no network.
///
/// The point of the exercise is independence. This code never asks the system
/// that produced the bundle to confirm anything, and it never trusts a value
/// the bundle asserts about itself — it recomputes.
/// </summary>
public static class BundleVerifier
{
    public static List<Finding> Verify(string bundlePath, string? publicKeyPem)
    {
        var findings = new List<Finding>();
        using var zip = ZipFile.OpenRead(bundlePath);

        var files = zip.Entries.ToDictionary(e => e.FullName, StringComparer.Ordinal);

        byte[] Read(string name)
        {
            using var s = files[name].Open();
            using var ms = new MemoryStream();
            s.CopyTo(ms);
            return ms.ToArray();
        }

        // ---- 1. the checksum list ----------------------------------------
        if (!files.ContainsKey("checksums.sha256"))
        {
            findings.Add(new Finding("ERROR", "checksums", "checksums.sha256 is missing."));
            return findings;
        }

        var checksumBytes = Read("checksums.sha256");
        var expected = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var line in Encoding.UTF8.GetString(checksumBytes).Split('\n'))
        {
            if (line.Trim().Length == 0) continue;
            var parts = line.Split("  ", 2);
            if (parts.Length == 2) expected[parts[1]] = parts[0];
        }

        foreach (var (name, hex) in expected)
        {
            if (!files.ContainsKey(name))
            {
                findings.Add(new Finding("ERROR", "checksums", $"{name} is listed but missing."));
                continue;
            }
            var actual = Convert.ToHexString(SHA256.HashData(Read(name))).ToLowerInvariant();
            if (!string.Equals(actual, hex, StringComparison.OrdinalIgnoreCase))
                findings.Add(new Finding("ERROR", "checksums", $"{name} has been altered."));
        }

        // A file present but unlisted is just as serious: it was added after
        // the export was sealed.
        foreach (var name in files.Keys)
        {
            if (name is "checksums.sha256" or "manifest.sig") continue;
            if (name.EndsWith('/')) continue;
            if (!expected.ContainsKey(name))
                findings.Add(new Finding("ERROR", "checksums", $"{name} is present but not listed — added after sealing."));
        }

        // ---- 2. the signature over the list ------------------------------
        if (!files.ContainsKey("manifest.sig"))
        {
            findings.Add(new Finding("WARNING", "signature", "manifest.sig is absent; the bundle is unsigned."));
        }
        else if (publicKeyPem is null)
        {
            findings.Add(new Finding("WARNING", "signature", "No --pubkey supplied; signature not checked."));
        }
        else
        {
            var text = Encoding.UTF8.GetString(Read("manifest.sig"));
            var sigB64 = text.Split('\n')
                             .FirstOrDefault(l => l.StartsWith("signature:", StringComparison.Ordinal))
                             ?.Split(':', 2)[1].Trim();
            if (sigB64 is null)
            {
                findings.Add(new Finding("ERROR", "signature", "manifest.sig is malformed."));
            }
            else
            {
                using var pub = SigningKey.ImportPublicKeyPem(publicKeyPem);
                var ok = pub.VerifyData(checksumBytes, Convert.FromBase64String(sigB64),
                                        HashAlgorithmName.SHA256);
                findings.Add(ok
                    ? new Finding("OK", "signature", $"manifest.sig verifies (key {SigningKey.KeyId(pub)}).")
                    : new Finding("ERROR", "signature", "manifest.sig does NOT verify."));
            }
        }

        // ---- 3. record signatures, recomputed from the data --------------
        if (files.ContainsKey("data/entries.jsonl") &&
            files.ContainsKey("data/parameter_values.jsonl") &&
            files.ContainsKey("data/signatures.jsonl"))
        {
            findings.AddRange(VerifyRecordSignatures(
                Encoding.UTF8.GetString(Read("data/entries.jsonl")),
                Encoding.UTF8.GetString(Read("data/parameter_values.jsonl")),
                Encoding.UTF8.GetString(Read("data/signatures.jsonl"))));
        }
        else
        {
            findings.Add(new Finding("WARNING", "records", "Record data is incomplete; signatures not re-derived."));
        }

        // ---- 4. the audit chain, recomputed from the exported events -----
        //
        // 11.10(e) requires the audit trail to be available for agency review.
        // Shipping it is necessary but not sufficient: an audit trail nobody
        // can check is a text file. This walks it.
        if (files.ContainsKey("data/audit_events.jsonl"))
        {
            findings.AddRange(AuditChainVerifier.Verify(
                Encoding.UTF8.GetString(Read("data/audit_events.jsonl")),
                files.ContainsKey("data/audit_checkpoints.jsonl")
                    ? Encoding.UTF8.GetString(Read("data/audit_checkpoints.jsonl"))
                    : null,
                publicKeyPem));
        }
        else
        {
            findings.Add(new Finding("ERROR", "audit-chain",
                "data/audit_events.jsonl is absent. 21 CFR 11.10(e) requires the audit trail to " +
                "be available for agency review; without it this is not a complete copy."));
        }

        return findings;
    }

    private static IEnumerable<Finding> VerifyRecordSignatures(
        string entriesJsonl, string valuesJsonl, string signaturesJsonl)
    {
        var entries = ParseLines(entriesJsonl);
        var values = ParseLines(valuesJsonl);
        var signatures = ParseLines(signaturesJsonl);

        var valuesByEntry = values
            .GroupBy(v => v.GetProperty("entry_id").GetString()!)
            .ToDictionary(g => g.Key, g => g.ToList(), StringComparer.Ordinal);

        var checkedCount = 0;
        var findings = new List<Finding>();

        foreach (var e in entries)
        {
            var entryId = e.GetProperty("id").GetString()!;
            var rows = valuesByEntry.TryGetValue(entryId, out var vs) ? vs : [];

            var row = new EntryCanonical.EntryRow(
                EntryId: entryId,
                TemplateVersionId: e.GetProperty("template_version_id").GetString()!,
                TemplateSourceHashHex: Str(e, "template_source_hash") ?? "",
                AssetId: Str(e, "asset_id"),
                ObservedAtUtc: e.GetProperty("observed_at_utc").GetString()!,
                ObservedOffsetMin: e.GetProperty("observed_offset_min").GetInt32(),
                ObservedTz: e.GetProperty("observed_tz").GetString()!,
                BatchRef: Str(e, "batch_ref"),
                LotRef: Str(e, "lot_ref"),
                Values: rows.Select(v => new EntryCanonical.ValueRow(
                    v.GetProperty("template_parameter_id").GetString()!,
                    v.GetProperty("row_ordinal").GetInt32(),
                    Str(v, "num_value"),
                    Str(v, "txt_value"),
                    v.TryGetProperty("bool_value", out var b) && b.ValueKind != JsonValueKind.Null
                        ? b.GetBoolean() : null,
                    Str(v, "ts_value"),
                    Str(v, "uom_code"),
                    Str(v, "not_recorded_reason_code"),
                    v.GetProperty("breach_level").GetString()!)).ToList(),
                AttachmentHashesHex: e.TryGetProperty("attachment_hashes", out var ah) &&
                                     ah.ValueKind == JsonValueKind.Array
                    ? ah.EnumerateArray().Select(x => x.GetString()!).ToList()
                    : []);

            var recomputed = Convert.ToHexString(EntryCanonical.ContentHash(row)).ToLowerInvariant();

            foreach (var s in signatures.Where(s =>
                         s.GetProperty("record_id").GetString() == entryId))
            {
                checkedCount++;
                var committed = s.GetProperty("content_hash").GetString()!.ToLowerInvariant();
                var meaning = s.GetProperty("meaning_text").GetString();
                var signer = s.GetProperty("signer_printed_name").GetString();

                if (!string.Equals(recomputed, committed, StringComparison.Ordinal))
                {
                    findings.Add(new Finding("ERROR", "record-signature",
                        $"Entry {entryId}: the \"{meaning}\" signature by {signer} does not describe " +
                        "the data in this bundle. Either the data was altered or the export is incomplete."));
                }
            }
        }

        if (checkedCount > 0 && !findings.Any(f => f.Check == "record-signature"))
            findings.Add(new Finding("OK", "record-signature",
                $"{checkedCount} record signature(s) independently re-derived from the exported data."));
        else if (checkedCount == 0)
            findings.Add(new Finding("WARNING", "record-signature", "No record signatures present to check."));

        return findings;
    }

    private static string? Str(JsonElement e, string name)
        => e.TryGetProperty(name, out var v) && v.ValueKind != JsonValueKind.Null
            ? (v.ValueKind == JsonValueKind.String ? v.GetString() : v.GetRawText())
            : null;

    private static List<JsonElement> ParseLines(string jsonl)
    {
        var list = new List<JsonElement>();
        foreach (var line in jsonl.Split('\n'))
        {
            if (line.Trim().Length == 0) continue;
            list.Add(JsonDocument.Parse(line).RootElement.Clone());
        }
        return list;
    }
}
