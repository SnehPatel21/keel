using Keel.Edge;
using Xunit;

namespace Keel.EdgeTests;

public class OpcUaStatusTests
{
    [Theory]
    [InlineData(OpcUaStatus.Good,                       OpcUaQuality.Good)]
    [InlineData(OpcUaStatus.GoodLocalOverride,          OpcUaQuality.Good)]
    [InlineData(OpcUaStatus.UncertainNoCommunication,   OpcUaQuality.Uncertain)]
    [InlineData(OpcUaStatus.UncertainLastUsableValue,   OpcUaQuality.Uncertain)]
    [InlineData(OpcUaStatus.UncertainSensorNotAccurate, OpcUaQuality.Uncertain)]
    [InlineData(OpcUaStatus.BadNotConnected,            OpcUaQuality.Bad)]
    [InlineData(OpcUaStatus.BadDeviceFailure,           OpcUaQuality.Bad)]
    [InlineData(OpcUaStatus.BadSensorFailure,           OpcUaQuality.Bad)]
    [InlineData(OpcUaStatus.BadOutOfService,            OpcUaQuality.Bad)]
    [InlineData(OpcUaStatus.BadNoCommunication,         OpcUaQuality.Bad)]
    public void SeverityComesFromBits30And31(uint code, OpcUaQuality expected)
        => Assert.Equal(expected, OpcUaStatus.Quality(code));

    /// <summary>
    /// Every Bad code has the top bit set, so it is negative once stored in a
    /// signed 32-bit column — which is what PostgreSQL integer and .NET int
    /// both are. Comparing the negative value against 0x80000000 is the
    /// standard way this goes wrong, and it classifies every Bad status as
    /// Good: a dead transmitter reported as a valid reading.
    /// </summary>
    [Fact]
    public void ABadCodeSurvivesTheRoundTripThroughASignedColumn()
    {
        var stored = OpcUaStatus.ToSigned(OpcUaStatus.BadDeviceFailure);
        Assert.True(stored < 0, "a Bad status code must be negative once stored signed");
        Assert.Equal(OpcUaQuality.Bad, OpcUaStatus.Quality(stored));
    }

    [Fact]
    public void EveryBadCodeIsNegativeAndEveryGoodCodeIsNot()
    {
        foreach (var code in new[] { OpcUaStatus.BadNotConnected, OpcUaStatus.BadSensorFailure,
                                     OpcUaStatus.BadOutOfService })
            Assert.Equal(OpcUaQuality.Bad, OpcUaStatus.Quality(OpcUaStatus.ToSigned(code)));

        foreach (var code in new[] { OpcUaStatus.Good, OpcUaStatus.GoodLocalOverride })
            Assert.Equal(OpcUaQuality.Good, OpcUaStatus.Quality(OpcUaStatus.ToSigned(code)));
    }

    /// <summary>
    /// An absent StatusCode is not a good one. A source that supplied no
    /// quality has told us nothing, and defaulting that to Good is how an
    /// unqualified number becomes a measurement.
    /// </summary>
    [Fact]
    public void AMissingStatusCodeIsUnknownAndNotGood()
    {
        Assert.Equal(OpcUaQuality.Unknown, OpcUaStatus.Quality((int?)null));
        Assert.False(OpcUaStatus.IsUsable(null));
    }

    /// <summary>
    /// Uncertain is the instrument saying it does not stand behind the
    /// number. Recording it as a process value launders a warning into
    /// evidence, so it is stored and shown but not usable.
    /// </summary>
    [Fact]
    public void UncertainIsNotUsableAsAProcessReading()
    {
        Assert.False(OpcUaStatus.IsUsable(OpcUaStatus.ToSigned(OpcUaStatus.UncertainLastUsableValue)));
        Assert.True(OpcUaStatus.IsUsable(OpcUaStatus.ToSigned(OpcUaStatus.Good)));
    }

    [Fact]
    public void EverySeverityBitPatternIsCovered()
    {
        // Two severity bits, four patterns, and 10/11 both mean Bad.
        Assert.Equal(OpcUaQuality.Good,      OpcUaStatus.Quality(0x0000_0000u));
        Assert.Equal(OpcUaQuality.Uncertain, OpcUaStatus.Quality(0x4000_0000u));
        Assert.Equal(OpcUaQuality.Bad,       OpcUaStatus.Quality(0x8000_0000u));
        Assert.Equal(OpcUaQuality.Bad,       OpcUaStatus.Quality(0xC000_0000u));
    }

    [Fact]
    public void DescribeNamesTheCodesAnOperatorWillSee()
    {
        Assert.Contains("sensor failure", OpcUaStatus.Describe(OpcUaStatus.BadSensorFailure),
                        StringComparison.OrdinalIgnoreCase);
        Assert.Contains("Bad", OpcUaStatus.Describe(0x8123_4567u), StringComparison.Ordinal);
    }
}
