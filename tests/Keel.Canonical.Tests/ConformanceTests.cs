using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Keel.Canonical;
using Xunit;

namespace Keel.CanonicalTests;

/// <summary>
/// Runs spec/canon-conformance.json against the .NET implementation. The
/// PostgreSQL implementation runs the identical fixture in
/// db/tests/0004_kcf_conformance_test.sql. Both must pass, or a hash computed
/// by the database cannot be reproduced by the offline verifier.
/// </summary>
public class ConformanceTests
{
    private static readonly Lazy<JsonDocument> Fixture = new(Load);

    private const string FixtureRelativePath = "spec/canon-conformance.json";

    private static JsonDocument Load()
    {
        // Walk up looking for the fixture itself rather than for a solution
        // file: .NET 10 emits Keel.slnx, older SDKs emit Keel.sln, and neither
        // is what this test actually depends on.
        var dir = AppContext.BaseDirectory;
        while (dir is not null &&
               !File.Exists(Path.Combine(dir, "spec", "canon-conformance.json")))
        {
            dir = Path.GetDirectoryName(dir);
        }

        if (dir is null)
            throw new InvalidOperationException(
                $"Could not locate {FixtureRelativePath} by walking up from {AppContext.BaseDirectory}. " +
                "Regenerate it with: python spec/tools/gen_canon_fixture.py");

        return JsonDocument.Parse(File.ReadAllText(Path.Combine(dir, "spec", "canon-conformance.json")));
    }

    public static TheoryData<string> CaseNames()
    {
        var data = new TheoryData<string>();
        foreach (var c in Fixture.Value.RootElement.GetProperty("cases").EnumerateArray())
            data.Add(c.GetProperty("name").GetString()!);
        return data;
    }

    private static JsonElement Case(string name)
    {
        foreach (var c in Fixture.Value.RootElement.GetProperty("cases").EnumerateArray())
            if (c.GetProperty("name").GetString() == name)
                return c;
        throw new InvalidOperationException($"No fixture case named '{name}'");
    }

    [Theory]
    [MemberData(nameof(CaseNames))]
    public void ProducesTheCanonicalStringFromTheSpec(string name)
    {
        var c = Case(name);
        var expected = c.GetProperty("expected").GetString()!;
        var actual = KeelCanonical.Serialize(c.GetProperty("input"));

        Assert.Equal(expected, actual);
    }

    [Theory]
    [MemberData(nameof(CaseNames))]
    public void ProducesTheExpectedSha256(string name)
    {
        var c = Case(name);
        var expected = c.GetProperty("expected_sha256").GetString()!;
        var bytes = KeelCanonical.SerializeToUtf8(c.GetProperty("input"));
        var actual = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();

        Assert.Equal(expected, actual);
    }

    [Fact]
    public void FixtureIsNotTrivial()
    {
        // Guards against a fixture that silently empties and turns the whole
        // suite green.
        var count = Fixture.Value.RootElement.GetProperty("cases").GetArrayLength();
        Assert.True(count >= 40, $"Only {count} conformance cases loaded.");
        Assert.Equal(KeelCanonical.Version, Fixture.Value.RootElement.GetProperty("kcfVersion").GetInt32());
    }

    [Fact]
    public void RejectsDuplicateKeysRatherThanChoosingAWinner()
    {
        var ex = Assert.Throws<InvalidOperationException>(
            () => KeelCanonical.Serialize("""{"a":1,"a":2}"""));
        Assert.Contains("duplicate", ex.Message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void NumbersNeverRoundTripThroughBinaryFloatingPoint()
    {
        // 0.1 + 0.2 as a double is 0.30000000000000004. If any implementation
        // parses through double, this value comes back altered.
        const string precise = "0.1000000000000000055511151231257827";
        Assert.Equal(precise, KeelCanonical.NormalizeNumber(precise));

        // 60 significant digits, well beyond decimal's 28-29, so this also
        // proves decimal is not used as an intermediate. Note the final digit
        // is deliberately not 0: a trailing fraction zero is insignificant and
        // the spec requires stripping it, which would make an identity
        // assertion fail for the right reason and obscure the wrong one.
        const string big = "123456789012345678901234567890.123456789012345678901234567891";
        Assert.Equal(big, KeelCanonical.NormalizeNumber(big));

        // ...and confirm the stripping rule really does apply at that scale.
        Assert.Equal("123456789012345678901234567890.12345678901234567890123456789",
                     KeelCanonical.NormalizeNumber("123456789012345678901234567890.123456789012345678901234567890"));
    }

    [Theory]
    [InlineData("-0", "0")]
    [InlineData("-0.000", "0")]
    [InlineData("0e100", "0")]
    [InlineData("+7", "7")]
    [InlineData("1E2", "100")]
    [InlineData("1.5e-3", "0.0015")]
    [InlineData("1000e-3", "1")]
    [InlineData("0.10", "0.1")]
    public void NumberNormalisationEdgeCases(string raw, string expected)
        => Assert.Equal(expected, KeelCanonical.NormalizeNumber(raw));

    [Fact]
    public void KeyOrderIsByUtf8BytesNotUtf16CodeUnits()
    {
        // U+FF3A FULLWIDTH LATIN CAPITAL Z (UTF-8 EF BC BA) vs U+1F600 (UTF-8
        // F0 9F 98 80). By UTF-8 bytes, EF < F0 so the fullwidth Z sorts first.
        // By UTF-16 code units the astral character starts with a surrogate
        // D83D, which is LESS than FF3A -- the opposite order. This case
        // distinguishes KCF from RFC 8785.
        var json = "{\"\U0001F600\":1,\"Ｚ\":2}";
        var actual = KeelCanonical.Serialize(json);
        Assert.Equal("{\"Ｚ\":2,\"\U0001F600\":1}", actual);
    }
}
