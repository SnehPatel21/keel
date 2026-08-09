using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Keel.Attestation;

namespace Keel.Export;

/// <summary>
/// Recomputes an exported audit hash chain with no database and no network.
///
/// WHAT THIS PROVES, AND WHAT IT DOES NOT
///
/// Recomputing the chain proves the exported segment is internally consistent:
/// no event's content has been altered, none has been removed (the ordinals
/// are dense), and none has been inserted (an insert shifts every subsequent
/// hash). It does NOT by itself prove the segment is the one the system
/// actually produced — an attacker holding the database can alter an event and
/// recompute every hash from that point forward, leaving a chain that verifies
/// perfectly against itself.
///
/// The signed checkpoint is what closes that hole. It is signed by a key the
/// database never holds, and it commits to the head hash at a given ordinal.
/// An attacker who rewrites history cannot produce the head hash the
/// checkpoint already committed to, and cannot re-sign without the key. So the
/// load-bearing check in this file is not the chain walk — it is
/// <see cref="CheckCheckpoints"/> comparing a recomputed head against a
/// signature made outside the system under audit.
/// </summary>
public static class AuditChainVerifier
{
    public static IEnumerable<Finding> Verify(
        string auditJsonl, string? checkpointsJsonl, string? publicKeyPem)
    {
        var findings = new List<Finding>();

        var events = ParseLines(auditJsonl);
        if (events.Count == 0)
        {
            findings.Add(new Finding("WARNING", "audit-chain",
                "The audit trail in this bundle is empty; there is no chain to recompute."));
            return findings;
        }

        // The recomputed hash at each ordinal, so the checkpoint check can look
        // up its committed head without a second pass over the file.
        var recomputed = new Dictionary<long, string>();

        long? previousOrdinal = null;
        byte[]? previousHash = null;
        var walked = 0;

        foreach (var e in events)
        {
            long ordinal;
            try
            {
                ordinal = e.GetProperty("chain_ordinal").GetInt64();
            }
            catch (Exception)
            {
                findings.Add(new Finding("ERROR", "audit-chain",
                    "An exported audit event has no chain_ordinal. It was never chained, " +
                    "so its integrity cannot be established."));
                return findings;
            }

            var id = Str(e, "id") ?? "(unknown)";

            // -- density: a missing event shows up here, and nowhere else ----
            if (previousOrdinal is { } prev && ordinal != prev + 1)
            {
                findings.Add(new Finding("ERROR", "audit-chain",
                    $"Ordinal gap: {prev} is followed by {ordinal}. " +
                    $"{ordinal - prev - 1} audit event(s) are missing from this export."));
                return findings;
            }

            var claimedPrev = Hex(Str(e, "prev_hash"));
            var claimedHash = Hex(Str(e, "hash"));

            if (claimedHash is null)
            {
                findings.Add(new Finding("ERROR", "audit-chain",
                    $"Audit event {id} (ordinal {ordinal}) carries no hash."));
                return findings;
            }

            // -- anchoring the first event -----------------------------------
            if (previousHash is null)
            {
                if (ordinal == 1)
                {
                    if (claimedPrev is null || !claimedPrev.SequenceEqual(AuditDigest.Genesis))
                    {
                        findings.Add(new Finding("ERROR", "audit-chain",
                            "The first event of the chain (ordinal 1) does not start from the " +
                            "genesis value. Events before it have been removed."));
                        return findings;
                    }
                }
                else if (claimedPrev is null)
                {
                    findings.Add(new Finding("ERROR", "audit-chain",
                        $"The segment starts at ordinal {ordinal} with no prev_hash to anchor it."));
                    return findings;
                }

                previousHash = claimedPrev;
            }
            else if (claimedPrev is null || !claimedPrev.SequenceEqual(previousHash))
            {
                findings.Add(new Finding("ERROR", "audit-chain",
                    $"Audit event {id} (ordinal {ordinal}) does not link to its predecessor: " +
                    "prev_hash differs from the preceding event's hash."));
                return findings;
            }

            // -- the recomputation --------------------------------------------
            byte[] actual;
            try
            {
                actual = AuditDigest.Hash(e, previousHash);
            }
            catch (AuditDigestFieldMissingException ex)
            {
                findings.Add(new Finding("ERROR", "audit-chain",
                    $"Audit event {id} (ordinal {ordinal}): {ex.Message}"));
                return findings;
            }

            if (!actual.SequenceEqual(claimedHash))
            {
                findings.Add(new Finding("ERROR", "audit-chain",
                    $"Audit event {id} (ordinal {ordinal}) has been ALTERED: its content does " +
                    "not produce the hash recorded against it. " +
                    $"entity={Str(e, "entity")} field={Str(e, "field")} action={Str(e, "action")}"));
                return findings;
            }

            recomputed[ordinal] = Convert.ToHexString(actual).ToLowerInvariant();
            previousHash = actual;
            previousOrdinal = ordinal;
            walked++;
        }

        var first = events[0].GetProperty("chain_ordinal").GetInt64();
        findings.Add(new Finding("OK", "audit-chain",
            $"{walked} audit event(s) recomputed, ordinals {first}–{previousOrdinal} dense and unbroken."));

        findings.AddRange(CheckCheckpoints(checkpointsJsonl, publicKeyPem, recomputed, first,
                                           previousOrdinal!.Value));
        return findings;
    }

    /// <summary>
    /// The check that makes the chain walk mean something: a head hash the
    /// verifier recomputed, against a statement signed outside the database.
    /// </summary>
    private static IEnumerable<Finding> CheckCheckpoints(
        string? checkpointsJsonl, string? publicKeyPem,
        Dictionary<long, string> recomputed, long segmentFrom, long segmentTo)
    {
        var findings = new List<Finding>();

        if (string.IsNullOrWhiteSpace(checkpointsJsonl))
        {
            findings.Add(new Finding("WARNING", "audit-checkpoint",
                "No signed checkpoints were exported. The chain is internally consistent, but " +
                "nothing outside the database attests to where it ended — a privileged operator " +
                "who rewrote history and recomputed the hashes would not be detected."));
            return findings;
        }

        var checkpoints = ParseLines(checkpointsJsonl);
        if (checkpoints.Count == 0)
        {
            findings.Add(new Finding("WARNING", "audit-checkpoint",
                "The checkpoint file is empty; the chain head is unattested."));
            return findings;
        }

        var anchored = 0;

        foreach (var c in checkpoints)
        {
            var fromOrdinal = c.GetProperty("from_ordinal").GetInt64();
            var toOrdinal = c.GetProperty("to_ordinal").GetInt64();
            var label = $"checkpoint {fromOrdinal}–{toOrdinal}";

            var statement = Str(c, "signed_statement");
            var sigB64 = Str(c, "signature_b64");
            var headHex = (Str(c, "head_hash_hex") ?? "").ToLowerInvariant();
            var alg = Str(c, "signature_alg");

            if (statement is null || sigB64 is null)
            {
                findings.Add(new Finding("WARNING", "audit-checkpoint",
                    $"{label} is unsigned; it attests to nothing."));
                continue;
            }

            // 1. The statement must agree with the row it was exported beside.
            //    Verifying a signature over a statement, and then reading the
            //    numbers from somewhere else, would verify nothing at all.
            var expected = new CheckpointStatement(
                TenantId: Guid.Parse(c.GetProperty("tenant_id").GetString()!),
                FromOrdinal: fromOrdinal,
                ToOrdinal: toOrdinal,
                EventCount: c.GetProperty("event_count").GetInt64(),
                HeadHashHex: headHex,
                CreatedAt: DateTimeOffset.Parse(c.GetProperty("created_at").GetString()!,
                                                CultureInfo.InvariantCulture,
                                                DateTimeStyles.AdjustToUniversal |
                                                DateTimeStyles.AssumeUniversal)).Build();

            if (!string.Equals(expected, statement, StringComparison.Ordinal))
            {
                findings.Add(new Finding("ERROR", "audit-checkpoint",
                    $"{label}: the signed statement does not describe the checkpoint it is " +
                    "attached to. The signature is genuine but it is attesting to different facts."));
                continue;
            }

            // 2. The signature over that statement.
            //
            // Trust is established BEFORE the head comparison in step 3, never
            // after. A checkpoint this verifier cannot authenticate is not
            // evidence of anything, and comparing its head against the chain
            // would let an unrelated statement produce a "the audit trail has
            // been rewritten" accusation. That is the worst kind of false
            // alarm: it teaches people to ignore the verifier.
            if (publicKeyPem is null)
            {
                findings.Add(new Finding("WARNING", "audit-checkpoint",
                    $"{label}: no public key supplied, so this attestation could not be " +
                    "authenticated and is treated as proving nothing."));
                continue;
            }

            if (!string.Equals(alg, SigningKey.Algorithm, StringComparison.Ordinal))
            {
                findings.Add(new Finding("WARNING", "audit-checkpoint",
                    $"{label} was signed with {alg}, which this verifier cannot check " +
                    $"(it implements {SigningKey.Algorithm}). Records outlive algorithms; " +
                    "obtain a verifier that supports it before relying on this range."));
                continue;
            }

            using (var pub = SigningKey.ImportPublicKeyPem(publicKeyPem))
            {
                var suppliedKeyId = SigningKey.KeyId(pub);
                var signedByKeyId = Str(c, "signing_key_id");

                // A different key is not evidence of tampering. Over a
                // retention period measured in decades keys rotate, and an
                // archive will legitimately hold checkpoints under several.
                // What it means is that this verifier has no basis to trust
                // this one — so it counts for nothing, and says so.
                if (!string.Equals(signedByKeyId, suppliedKeyId, StringComparison.Ordinal))
                {
                    findings.Add(new Finding("WARNING", "audit-checkpoint",
                        $"{label} was signed by key {signedByKeyId}, but the public key " +
                        $"supplied is {suppliedKeyId}. Not counted as an attestation — " +
                        "supply the matching key to make this range verifiable."));
                    continue;
                }

                var ok = pub.VerifyData(new UTF8Encoding(false, true).GetBytes(statement),
                                        Convert.FromBase64String(sigB64),
                                        HashAlgorithmName.SHA256);
                if (!ok)
                {
                    findings.Add(new Finding("ERROR", "audit-checkpoint",
                        $"{label}: the signature does NOT verify against key {suppliedKeyId}, " +
                        "which it claims to have been made by."));
                    continue;
                }
            }

            // 3. THE ANCHOR. The head the checkpoint committed to, against the
            //    head this verifier recomputed from the exported events.
            if (!recomputed.TryGetValue(toOrdinal, out var actualHead))
            {
                findings.Add(new Finding("INFO", "audit-checkpoint",
                    $"{label} falls outside the exported segment ({segmentFrom}–{segmentTo}); " +
                    "its head could not be re-derived here."));
                continue;
            }

            if (!string.Equals(actualHead, headHex, StringComparison.Ordinal))
            {
                findings.Add(new Finding("ERROR", "audit-checkpoint",
                    $"{label}: the signed head hash is {headHex} but the chain in this bundle " +
                    $"ends that range on {actualHead}. The audit trail has been rewritten since " +
                    "it was attested."));
                continue;
            }

            anchored++;
        }

        if (anchored > 0)
            findings.Add(new Finding("OK", "audit-checkpoint",
                $"{anchored} signed checkpoint(s) anchor the recomputed chain. The head hash " +
                "matches a statement signed outside the database."));
        else if (!findings.Any(f => f.Severity == "ERROR"))
            findings.Add(new Finding("WARNING", "audit-checkpoint",
                "No exported checkpoint anchors the recomputed segment."));

        return findings;
    }

    private static byte[]? Hex(string? s)
        => string.IsNullOrEmpty(s) ? null : Convert.FromHexString(s);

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
