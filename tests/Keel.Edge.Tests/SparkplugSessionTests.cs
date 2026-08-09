using Keel.Edge;
using Xunit;

namespace Keel.EdgeTests;

public class SparkplugSessionTests
{
    private static readonly DateTimeOffset T0 =
        new(2026, 8, 9, 6, 0, 0, TimeSpan.Zero);

    private static SparkplugSession Alive(long bdSeq = 1)
    {
        var s = new SparkplugSession("KND", "EDGE-01", "BLR-01");
        s.Birth(bdSeq, T0);
        return s;
    }

    [Fact]
    public void BirthOpensASessionAndResetsTheCounter()
    {
        var s = new SparkplugSession("KND", "EDGE-01");
        var r = s.Birth(7, T0);

        Assert.Equal(SparkplugOutcome.SessionOpened, r.Outcome);
        Assert.True(s.IsAlive);
        Assert.Equal(7, s.LiveBdSeq);
        Assert.Equal(T0, s.BirthAt);
    }

    [Fact]
    public void ABirthWithANonZeroSequenceIsAProtocolViolation()
    {
        var s = new SparkplugSession("KND", "EDGE-01");
        Assert.Throws<ArgumentOutOfRangeException>(() => s.Birth(1, T0, seq: 3));
    }

    [Fact]
    public void ConsecutiveMessagesAreAccepted()
    {
        var s = Alive();
        for (byte i = 1; i <= 10; i++)
            Assert.Equal(SparkplugOutcome.Accepted, s.Data(i, T0).Outcome);
    }

    /// <summary>
    /// The case that decides whether gap detection is usable at all. seq is a
    /// single byte; treating it as an int makes every wrap look like a gap of
    /// -255, which is how a collector ends up crying wolf once every 256
    /// messages until somebody disables the check.
    /// </summary>
    [Fact]
    public void TheSequenceCounterWrapsFrom255To0WithoutReportingAGap()
    {
        var s = Alive();
        for (int i = 1; i <= 255; i++)
            s.Data((byte)i, T0);

        var r = s.Data(0, T0.AddSeconds(1));

        Assert.Equal(SparkplugOutcome.Accepted, r.Outcome);
        Assert.False(r.IsGap);
    }

    [Fact]
    public void AMissingMessageIsReportedWithItsCount()
    {
        var s = Alive();
        s.Data(1, T0);
        var r = s.Data(5, T0.AddSeconds(1));

        Assert.Equal(SparkplugOutcome.GapDetected, r.Outcome);
        Assert.Equal(3, r.MissingCount);      // 2, 3, 4
        Assert.Equal(2, r.ExpectedSeq);
        Assert.Equal(5, r.ReceivedSeq);
    }

    [Fact]
    public void AGapAcrossTheWrapCountsForwardsNotBackwards()
    {
        var s = Alive();
        s.Data(254, T0);
        var r = s.Data(2, T0.AddSeconds(1));

        Assert.Equal(SparkplugOutcome.GapDetected, r.Outcome);
        Assert.Equal(3, r.MissingCount);      // 255, 0, 1
    }

    [Fact]
    public void DeathClosesTheSession()
    {
        var s = Alive(bdSeq: 4);
        var r = s.Death(4, T0.AddMinutes(10));

        Assert.Equal(SparkplugOutcome.SessionClosed, r.Outcome);
        Assert.False(s.IsAlive);
        Assert.Equal(T0.AddMinutes(10), s.DeathAt);
    }

    [Fact]
    public void DataAfterADeathHasNoProvenance()
    {
        var s = Alive(bdSeq: 4);
        s.Death(4, T0.AddMinutes(10));

        var r = s.Data(9, T0.AddMinutes(11));

        Assert.Equal(SparkplugOutcome.NoSession, r.Outcome);
    }

    /// <summary>
    /// The rule a naive implementation gets wrong, and the one that costs
    /// most: an MQTT Will delivered after the node has already reconnected
    /// would kill the live session and mark good readings stale.
    /// </summary>
    [Fact]
    public void ADeathForASupersededSessionIsIgnored()
    {
        var s = new SparkplugSession("KND", "EDGE-01");
        s.Birth(1, T0);
        s.Death(1, T0.AddMinutes(5));
        s.Birth(2, T0.AddMinutes(6));          // reconnected

        var r = s.Death(1, T0.AddMinutes(7));  // the old Will, arriving late

        Assert.Equal(SparkplugOutcome.StaleDeathIgnored, r.Outcome);
        Assert.True(s.IsAlive);
        Assert.Equal(2, s.LiveBdSeq);
    }

    [Fact]
    public void ADeathForTheCurrentOrANewerSessionIsHonoured()
    {
        var s = Alive(bdSeq: 2);
        Assert.Equal(SparkplugOutcome.SessionClosed, s.Death(3, T0.AddMinutes(1)).Outcome);
        Assert.False(s.IsAlive);
    }

    [Fact]
    public void ARebirthResumesFromZero()
    {
        var s = Alive(bdSeq: 1);
        s.Data(1, T0);
        s.Data(2, T0);
        s.Death(1, T0.AddMinutes(1));
        s.Birth(2, T0.AddMinutes(2));

        // Not a gap: a birth resets the counter, it does not continue it.
        Assert.Equal(SparkplugOutcome.Accepted, s.Data(1, T0.AddMinutes(3)).Outcome);
    }

    [Fact]
    public void TheCollectorLosingItsOwnLinkClosesTheSessionToo()
    {
        var s = Alive();
        var r = s.CollectorStopped(T0.AddMinutes(30));

        Assert.Equal(SparkplugOutcome.SessionClosed, r.Outcome);
        Assert.False(s.IsAlive);
    }
}
