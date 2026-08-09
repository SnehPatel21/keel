using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;
using Keel.Attestation;

namespace Keel.Export;

/// <summary>
/// Writes an Inspection Export.
///
/// 21 CFR 11.10(b) requires the ability to generate accurate and complete
/// copies of records in BOTH human readable and electronic form, suitable for
/// inspection, review and copying by the agency. So the bundle carries two
/// renditions of the same facts, plus the complete audit trail — 11.10(e)
/// requires audit trail documentation to be available for agency review, and
/// an export without it is not a complete copy.
///
/// Everything is hashed, and the hash list is signed by a key the database
/// never holds.
/// </summary>
public sealed class InspectionBundleWriter : IDisposable
{
    private readonly ZipArchive _zip;
    private readonly SortedDictionary<string, byte[]> _hashes = new(StringComparer.Ordinal);
    private readonly FileStream _file;

    public InspectionBundleWriter(string path)
    {
        _file = File.Create(path);
        _zip = new ZipArchive(_file, ZipArchiveMode.Create, leaveOpen: false);
    }

    public void AddText(string entryName, string content)
    {
        var bytes = new UTF8Encoding(false).GetBytes(content);
        var e = _zip.CreateEntry(entryName, CompressionLevel.Optimal);
        using (var s = e.Open()) s.Write(bytes);
        _hashes[entryName] = SHA256.HashData(bytes);
    }

    public void AddJsonl(string entryName, IEnumerable<string> jsonLines)
        => AddText(entryName, string.Join("\n", jsonLines) + "\n");

    /// <summary>
    /// Writes the checksum list and signs it. The signature covers the LIST,
    /// so altering any file in the bundle breaks verification without needing
    /// a separate signature per file.
    /// </summary>
    public void Finish(System.Security.Cryptography.ECDsa? signingKey, string? keyId)
    {
        var sb = new StringBuilder();
        foreach (var (name, hash) in _hashes)
            sb.Append(Convert.ToHexString(hash).ToLowerInvariant()).Append("  ").Append(name).Append('\n');
        var checksums = sb.ToString();

        var checksumBytes = new UTF8Encoding(false).GetBytes(checksums);
        var e = _zip.CreateEntry("checksums.sha256", CompressionLevel.Optimal);
        using (var s = e.Open()) s.Write(checksumBytes);

        if (signingKey is not null)
        {
            var sig = signingKey.SignData(checksumBytes, HashAlgorithmName.SHA256);
            var manifestSig =
                $"algorithm: {SigningKey.Algorithm}\n" +
                $"keyId: {keyId}\n" +
                $"signature: {Convert.ToBase64String(sig)}\n";
            var se = _zip.CreateEntry("manifest.sig", CompressionLevel.Optimal);
            using var ss = se.Open();
            ss.Write(new UTF8Encoding(false).GetBytes(manifestSig));
        }
    }

    public void Dispose()
    {
        _zip.Dispose();
        _file.Dispose();
    }

    public const string Readme = """
        KEEL INSPECTION EXPORT
        ======================

        This bundle is a complete copy of a defined set of records, in both
        human-readable and machine-readable form, together with the audit trail
        that describes them.

        WHAT IS IN HERE
          manifest.json               what was exported, by whom, and when
          renditions/                 one human-readable HTML file per record
          data/                       the same records, full fidelity, as JSON Lines
          data/audit_events.jsonl     the complete audit trail for these records
          data/audit_checkpoints.jsonl signed attestations of where that trail ended
          checksums.sha256            SHA-256 of every file above
          manifest.sig                a signature over checksums.sha256
          verify/                     a standalone verifier and its source

        HOW TO CHECK IT IS INTACT, WITH NO NETWORK AND NO SOFTWARE INSTALLED

          verify/keel-verify-bundle --bundle <this file> --pubkey <public key>

        It does not contact the system that produced the export, and it does
        not trust any value the export claims about itself. Four checks:

          1. Every file hash is recomputed against checksums.sha256. A file
             present but unlisted fails too — it was added after sealing.
          2. The signature over that hash list is verified.
          3. The canonical form of each signed record is rebuilt from data/
             and hashed, to confirm the record signatures still describe the
             data present in this bundle.
          4. The audit hash chain is recomputed event by event. This detects
             any alteration, removal or insertion within the exported segment.
             It is then anchored against the signed checkpoints, which were
             signed by a key the database never held — so a chain that was
             rewritten and re-hashed still fails, because its head no longer
             matches the head that was attested.

        Exit code 0 means intact. Anything else means do not rely on this copy.
        """;
}
