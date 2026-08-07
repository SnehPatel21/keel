using System.Globalization;
using System.Text;

namespace Keel.Attestation;

/// <summary>
/// The exact bytes that a checkpoint signature commits to.
///
/// Built independently here and in SQL (<c>keel.checkpoint_statement()</c>).
/// The two are cross-checked in the test suite: if the CLI signed a statement
/// the database could not reproduce, an inspector verifying from the database
/// alone would see every signature fail.
/// </summary>
public sealed record CheckpointStatement(
    Guid TenantId,
    long FromOrdinal,
    long ToOrdinal,
    long EventCount,
    string HeadHashHex,
    DateTimeOffset CreatedAt)
{
    public const string Prefix = "keel-checkpoint-v1";

    /// <summary>Field separator U+001E, matching keel.audit_digest_input().
    /// It cannot occur unescaped in any field, so the encoding is unambiguous
    /// without needing lengths or quoting.</summary>
    private const char Rs = '';

    public string Build()
    {
        if (FromOrdinal < 1) throw new ArgumentOutOfRangeException(nameof(FromOrdinal));
        if (ToOrdinal < FromOrdinal) throw new ArgumentOutOfRangeException(nameof(ToOrdinal));
        if (EventCount != ToOrdinal - FromOrdinal + 1)
            throw new ArgumentException(
                $"EventCount {EventCount} is inconsistent with the ordinal range " +
                $"{FromOrdinal}-{ToOrdinal}. Refusing to sign a self-contradictory statement.");
        if (string.IsNullOrWhiteSpace(HeadHashHex) || HeadHashHex.Length != 64)
            throw new ArgumentException("HeadHashHex must be a 64-character SHA-256 hex digest.");

        var sb = new StringBuilder();
        sb.Append(Prefix).Append(Rs);
        sb.Append(TenantId.ToString("D")).Append(Rs);
        sb.Append(FromOrdinal.ToString(CultureInfo.InvariantCulture)).Append(Rs);
        sb.Append(ToOrdinal.ToString(CultureInfo.InvariantCulture)).Append(Rs);
        sb.Append(EventCount.ToString(CultureInfo.InvariantCulture)).Append(Rs);
        sb.Append(HeadHashHex.ToLowerInvariant()).Append(Rs);
        sb.Append(FormatTimestamp(CreatedAt));
        return sb.ToString();
    }

    public byte[] BuildUtf8() => new UTF8Encoding(false, true).GetBytes(Build());

    /// <summary>
    /// Microsecond precision UTC, matching PostgreSQL's
    /// to_char(..., 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'). Not round-trip ("O")
    /// format: that emits 100-nanosecond ticks, which PostgreSQL timestamptz
    /// cannot represent, so the two would disagree in the last digit.
    /// </summary>
    internal static string FormatTimestamp(DateTimeOffset ts)
        => ts.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.ffffff'Z'", CultureInfo.InvariantCulture);
}
