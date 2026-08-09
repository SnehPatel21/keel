namespace Keel.Edge;

public enum OpcUaQuality { Good, Uncertain, Bad, Unknown }

/// <summary>
/// OPC UA StatusCode interpretation.
///
/// The severity lives in bits 30-31 of the 32-bit code: 00 Good, 01
/// Uncertain, 10 and 11 Bad. Everything below is sub-code detail that only
/// matters once severity is known.
///
/// This exists because the difference between "0.0 bar" and "the transmitter
/// is dead" is entirely in the StatusCode, and a system that drops it has
/// turned a failed instrument into a plausible reading. Persisting the whole
/// DataValue -- Value, StatusCode, SourceTimestamp, ServerTimestamp -- is the
/// rule; this class is what makes the StatusCode mean something afterwards.
///
/// Codes are handled as UNSIGNED. PostgreSQL integer and .NET int are both
/// signed, so any code with the top bit set (every Bad code) arrives
/// negative. Comparing a negative int against 0x80000000 is the standard way
/// this goes wrong, and it classifies every Bad status as Good.
/// </summary>
public static class OpcUaStatus
{
    // Well-known codes, from the OPC UA Part 4 status code table. Only the
    // ones a historian bridge actually sees are listed; the severity rule
    // covers everything else.
    public const uint Good                     = 0x00000000;
    public const uint GoodLocalOverride        = 0x00960000;
    public const uint UncertainNoCommunication = 0x408F0000;  // last usable value
    public const uint UncertainLastUsableValue = 0x40900000;
    public const uint UncertainSensorNotAccurate = 0x40920000;
    public const uint UncertainSubNormal       = 0x40940000;
    public const uint BadNotConnected          = 0x808A0000;
    public const uint BadDeviceFailure         = 0x808B0000;
    public const uint BadSensorFailure         = 0x808C0000;
    public const uint BadOutOfService          = 0x808D0000;
    public const uint BadNoCommunication       = 0x80310000;
    public const uint BadWaitingForInitialData = 0x80320000;

    /// <summary>Severity from bits 30-31.</summary>
    public static OpcUaQuality Quality(uint code)
        => (code >> 30) switch
        {
            0 => OpcUaQuality.Good,
            1 => OpcUaQuality.Uncertain,
            _ => OpcUaQuality.Bad,
        };

    /// <summary>
    /// Severity from a code that has been round-tripped through a signed
    /// 32-bit column, which is how it arrives from PostgreSQL.
    /// </summary>
    public static OpcUaQuality Quality(int signedCode) => Quality(unchecked((uint)signedCode));

    /// <summary>Null means the source did not supply one, which is not the
    /// same as Good and must never be treated as it.</summary>
    public static OpcUaQuality Quality(int? signedCode)
        => signedCode is null ? OpcUaQuality.Unknown : Quality(signedCode.Value);

    /// <summary>
    /// May this value be used as a process reading?
    ///
    /// Only Good. Uncertain is deliberately excluded: an uncertain value is
    /// the instrument telling you it does not stand behind the number, and a
    /// logbook that records it as a measurement has laundered a warning into
    /// evidence. It is still stored, still visible, and still flagged.
    /// </summary>
    public static bool IsUsable(int? signedCode) => Quality(signedCode) == OpcUaQuality.Good;

    /// <summary>The signed form to store in an integer column.</summary>
    public static int ToSigned(uint code) => unchecked((int)code);

    public static string Describe(uint code) => code switch
    {
        Good                     => "Good",
        GoodLocalOverride        => "Good — value is overridden locally",
        UncertainNoCommunication => "Uncertain — no communication, last usable value",
        UncertainLastUsableValue => "Uncertain — last usable value",
        UncertainSensorNotAccurate => "Uncertain — sensor not accurate",
        UncertainSubNormal       => "Uncertain — sub-normal",
        BadNotConnected          => "Bad — not connected",
        BadDeviceFailure         => "Bad — device failure",
        BadSensorFailure         => "Bad — sensor failure",
        BadOutOfService          => "Bad — out of service",
        BadNoCommunication       => "Bad — no communication",
        BadWaitingForInitialData => "Bad — waiting for initial data",
        _ => $"{Quality(code)} — 0x{code:X8}",
    };
}
