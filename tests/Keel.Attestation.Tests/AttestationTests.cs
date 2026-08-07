using System.Security.Cryptography;
using Keel.Attestation;
using Xunit;

namespace Keel.AttestationTests;

public class CheckpointStatementTests
{
    private static CheckpointStatement Sample() => new(
        TenantId: Guid.Parse("00000000-0000-7000-8000-00000000000a"),
        FromOrdinal: 1,
        ToOrdinal: 12,
        EventCount: 12,
        HeadHashHex: new string('a', 64),
        CreatedAt: new DateTimeOffset(2026, 8, 8, 10, 30, 0, 123456 / 1000, TimeSpan.Zero));

    [Fact]
    public void StatementHasTheExpectedShape()
    {
        var s = Sample().Build();
        var fields = s.Split('');

        Assert.Equal(7, fields.Length);
        Assert.Equal("keel-checkpoint-v1", fields[0]);
        Assert.Equal("00000000-0000-7000-8000-00000000000a", fields[1]);
        Assert.Equal("1", fields[2]);
        Assert.Equal("12", fields[3]);
        Assert.Equal("12", fields[4]);
        Assert.Equal(new string('a', 64), fields[5]);
        Assert.EndsWith("Z", fields[6]);
    }

    [Fact]
    public void TimestampUsesMicrosecondsNotTicks()
    {
        // PostgreSQL timestamptz has microsecond resolution. .NET's "O" format
        // emits 7 fractional digits (100ns ticks), which PostgreSQL cannot
        // represent -- the two would disagree in the last digit and every
        // signature would fail to verify against a statement rebuilt in SQL.
        var ts = new DateTimeOffset(2026, 8, 8, 10, 30, 0, TimeSpan.Zero).AddTicks(1234567);
        var formatted = CheckpointStatement.FormatTimestamp(ts);

        var fraction = formatted.Split('.')[1].TrimEnd('Z');
        Assert.Equal(6, fraction.Length);
        Assert.DoesNotContain("+", formatted);
    }

    [Fact]
    public void RefusesToSignASelfContradictoryStatement()
    {
        var bad = Sample() with { EventCount = 99 };
        var ex = Assert.Throws<ArgumentException>(() => bad.Build());
        Assert.Contains("inconsistent", ex.Message);
    }

    [Fact]
    public void RefusesAMalformedHeadHash()
        => Assert.Throws<ArgumentException>(() => (Sample() with { HeadHashHex = "abc" }).Build());
}

public class SigningTests
{
    private static CheckpointStatement Sample() => new(
        Guid.Parse("00000000-0000-7000-8000-00000000000a"),
        1, 12, 12, new string('b', 64),
        new DateTimeOffset(2026, 8, 8, 10, 30, 0, TimeSpan.Zero));

    [Fact]
    public void RoundTripsThroughPem()
    {
        using var key = SigningKey.Create();
        var privPem = key.ExportPkcs8PrivateKeyPem();
        var pubPem = key.ExportSubjectPublicKeyInfoPem();

        var statement = Sample();
        var sig = SigningKey.Sign(key, statement);

        using var pub = SigningKey.ImportPublicKeyPem(pubPem);
        Assert.True(SigningKey.Verify(pub, statement, sig));

        using var priv = SigningKey.ImportPrivateKeyPem(privPem);
        Assert.Equal(SigningKey.KeyId(key), SigningKey.KeyId(priv));
        Assert.Equal(SigningKey.KeyId(key), SigningKey.KeyId(pub));
    }

    [Fact]
    public void KeyIdIsDerivableFromThePublicHalfAlone()
    {
        using var key = SigningKey.Create();
        using var pub = SigningKey.ImportPublicKeyPem(key.ExportSubjectPublicKeyInfoPem());

        // A verifier only ever holds the public key, so it must be able to
        // confirm which key signed a checkpoint without the private half.
        Assert.Equal(SigningKey.KeyId(key), SigningKey.KeyId(pub));
        Assert.Equal(16, SigningKey.KeyId(pub).Length);
    }

    [Fact]
    public void AnAlteredStatementFailsVerification()
    {
        using var key = SigningKey.Create();
        var sig = SigningKey.Sign(key, Sample());

        // Move the head hash: the classic forgery, claiming a different chain
        // head under a signature made for the real one.
        var tampered = Sample() with { HeadHashHex = new string('c', 64) };
        Assert.False(SigningKey.Verify(key, tampered, sig));

        // Extend the range to swallow later events.
        var extended = Sample() with { ToOrdinal = 20, EventCount = 20 };
        Assert.False(SigningKey.Verify(key, extended, sig));
    }

    [Fact]
    public void AnotherKeyCannotForgeASignature()
    {
        using var real = SigningKey.Create();
        using var attacker = SigningKey.Create();

        var statement = Sample();
        var forged = SigningKey.Sign(attacker, statement);

        Assert.False(SigningKey.Verify(real, statement, forged));
        Assert.True(SigningKey.Verify(attacker, statement, forged));
        Assert.NotEqual(SigningKey.KeyId(real), SigningKey.KeyId(attacker));
    }

    [Fact]
    public void VerifyingTheStoredStatementDoesNotRequireRebuildingIt()
    {
        using var key = SigningKey.Create();
        var statement = Sample();
        var raw = statement.Build();
        var sig = SigningKey.Sign(key, statement);

        Assert.True(SigningKey.VerifyRawStatement(key, raw, sig));
        Assert.False(SigningKey.VerifyRawStatement(key, raw + " ", sig));
    }
}
