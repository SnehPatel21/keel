namespace Keel.Edge;

/// <summary>What a received Sparkplug message did to the session state.</summary>
public enum SparkplugOutcome
{
    /// <summary>In sequence. Nothing to report.</summary>
    Accepted,
    /// <summary>A birth certificate opened a session.</summary>
    SessionOpened,
    /// <summary>A death certificate closed the session.</summary>
    SessionClosed,
    /// <summary>Accepted, but messages were lost before it.</summary>
    GapDetected,
    /// <summary>Arrived with no live session. It has no provenance.</summary>
    NoSession,
    /// <summary>A death certificate for a session that has already been
    /// superseded. Ignored — see <see cref="SparkplugSession"/>.</summary>
    StaleDeathIgnored,
}

public readonly record struct SparkplugResult(
    SparkplugOutcome Outcome,
    int MissingCount = 0,
    byte ExpectedSeq = 0,
    byte ReceivedSeq = 0)
{
    public bool IsGap => Outcome == SparkplugOutcome.GapDetected;
}

/// <summary>
/// Sparkplug B session and sequence tracking for one edge node or device.
///
/// This is the collector's whole claim to trustworthiness, so it is written
/// as pure state with no I/O: it can be tested exhaustively without a broker,
/// which is the only way the wrap-around and stale-death cases ever get
/// covered.
///
/// THREE RULES FROM THE SPECIFICATION THAT ARE EASY TO GET WRONG:
///
/// 1. `seq` is a single byte that wraps 255 -> 0. Treating it as an int and
///    comparing with `&gt;` reports a gap of -255 on every wrap, which is how
///    a collector ends up either crying wolf hourly or suppressing gap
///    detection entirely.
///
/// 2. A birth certificate resets `seq` to 0. Anything else is a protocol
///    violation, not a gap.
///
/// 3. `bdSeq` identifies the SESSION. A death certificate carrying an older
///    bdSeq than the live session is a late delivery of an already-superseded
///    death — most often the broker replaying an MQTT Will after the node has
///    already reconnected. Acting on it would kill a healthy session and mark
///    perfectly good readings stale.
/// </summary>
public sealed class SparkplugSession
{
    private byte? _lastSeq;

    public string GroupId { get; }
    public string EdgeNodeId { get; }
    public string? DeviceRef { get; }

    /// <summary>bdSeq of the live session, or null when nothing is alive.</summary>
    public long? LiveBdSeq { get; private set; }

    public DateTimeOffset? BirthAt { get; private set; }
    public DateTimeOffset? DeathAt { get; private set; }
    public long MessageCount { get; private set; }

    /// <summary>Highest bdSeq ever seen, live or dead. A death for anything
    /// below this is stale.</summary>
    public long HighestBdSeq { get; private set; } = -1;

    public bool IsAlive => LiveBdSeq is not null;

    public SparkplugSession(string groupId, string edgeNodeId, string? deviceRef = null)
    {
        GroupId = groupId;
        EdgeNodeId = edgeNodeId;
        DeviceRef = deviceRef;
    }

    /// <summary>NBIRTH or DBIRTH. Opens a session and resets the counter.</summary>
    public SparkplugResult Birth(long bdSeq, DateTimeOffset at, byte seq = 0)
    {
        if (seq != 0)
            throw new ArgumentOutOfRangeException(nameof(seq),
                "A Sparkplug birth certificate must carry seq = 0. A birth with any " +
                "other sequence number means the payload was not what it claims to be.");

        LiveBdSeq = bdSeq;
        HighestBdSeq = Math.Max(HighestBdSeq, bdSeq);
        BirthAt = at;
        DeathAt = null;
        _lastSeq = 0;
        MessageCount = 1;
        return new SparkplugResult(SparkplugOutcome.SessionOpened);
    }

    /// <summary>
    /// NDEATH or DDEATH.
    ///
    /// A death for a bdSeq older than the live session is IGNORED. That is
    /// the case a naive implementation gets wrong, and getting it wrong marks
    /// live, good readings as stale.
    /// </summary>
    public SparkplugResult Death(long bdSeq, DateTimeOffset at, string kind = "NDEATH")
    {
        if (LiveBdSeq is null)
            return new SparkplugResult(SparkplugOutcome.StaleDeathIgnored);

        if (bdSeq < LiveBdSeq)
            return new SparkplugResult(SparkplugOutcome.StaleDeathIgnored);

        DeathAt = at;
        LiveBdSeq = null;
        _lastSeq = null;
        return new SparkplugResult(SparkplugOutcome.SessionClosed);
    }

    /// <summary>
    /// NDATA or DDATA. Returns whether messages were lost before this one.
    /// </summary>
    public SparkplugResult Data(byte seq, DateTimeOffset at)
    {
        if (LiveBdSeq is null)
            return new SparkplugResult(SparkplugOutcome.NoSession, ReceivedSeq: seq);

        MessageCount++;

        if (_lastSeq is null)
        {
            _lastSeq = seq;
            return new SparkplugResult(SparkplugOutcome.Accepted, ReceivedSeq: seq);
        }

        var expected = (byte)(_lastSeq.Value + 1);   // wraps 255 -> 0 by construction
        _lastSeq = seq;

        if (seq == expected)
            return new SparkplugResult(SparkplugOutcome.Accepted, ReceivedSeq: seq);

        // Modular distance, so a wrap is one step and not 255 of them.
        var missing = (seq - expected + 256) % 256;

        return new SparkplugResult(SparkplugOutcome.GapDetected,
            MissingCount: missing, ExpectedSeq: expected, ReceivedSeq: seq);
    }

    /// <summary>
    /// The collector losing its own link is a death too. The values that
    /// were buffered before it remain good; what is unknown is everything
    /// after, and saying so is the difference between store-and-forward and
    /// silently inventing continuity.
    /// </summary>
    public SparkplugResult CollectorStopped(DateTimeOffset at)
    {
        if (LiveBdSeq is null)
            return new SparkplugResult(SparkplugOutcome.StaleDeathIgnored);
        DeathAt = at;
        LiveBdSeq = null;
        _lastSeq = null;
        return new SparkplugResult(SparkplugOutcome.SessionClosed);
    }
}
