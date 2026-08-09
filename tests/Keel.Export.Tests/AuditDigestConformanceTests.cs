using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Keel.Export;
using Xunit;

namespace Keel.ExportTests;

/// <summary>
/// Runs spec/audit-digest-conformance.json against the .NET implementation.
/// PostgreSQL runs the identical fixture in db/tests/0012_audit_digest_test.sql.
///
/// Both must pass. The offline verifier shipped inside an Inspection Export
/// recomputes the whole audit chain with this code; if it disagrees with the
/// database by one byte, an inspector holding a perfectly intact copy is told
/// the audit trail has been tampered with.
/// </summary>
public class AuditDigestConformanceTests
{
    private const string FixturePath = "spec/audit-digest-conformance.json";

    private static readonly Lazy<JsonDocument> Fixture = new(Load);

    private static JsonDocument Load()
    {
        // Walk up looking for the fixture itself rather than for a solution
        // file: .NET 10 emits Keel.slnx, older SDKs emit Keel.sln, and neither
        // is what this test actually depends on.
        var dir = AppContext.BaseDirectory;
        while (dir is not null &&
               !File.Exists(Path.Combine(dir, "spec", "audit-digest-conformance.json")))
        {
            dir = Path.GetDirectoryName(dir);
        }

        if (dir is null)
            throw new InvalidOperationException(
                $"Could not locate {FixturePath} by walking up from {AppContext.BaseDirectory}. " +
                "Regenerate it with: python spec/tools/gen_audit_digest_fixture.py");

        return JsonDocument.Parse(
            File.ReadAllText(Path.Combine(dir, "spec", "audit-digest-conformance.json")));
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
    public void ProducesTheDigestInputFromTheSpec(string name)
    {
        var c = Case(name);
        var actual = Encoding.UTF8.GetString(AuditDigest.Input(c.GetProperty("event")));
        Assert.Equal(c.GetProperty("expected").GetString(), actual);
    }

    [Theory]
    [MemberData(nameof(CaseNames))]
    public void ProducesTheExpectedSha256(string name)
    {
        var c = Case(name);
        var hex = Convert.ToHexString(
            SHA256.HashData(AuditDigest.Input(c.GetProperty("event")))).ToLowerInvariant();
        Assert.Equal(c.GetProperty("expected_sha256").GetString(), hex);
    }

    [Theory]
    [MemberData(nameof(CaseNames))]
    public void ProducesTheExpectedChainHash(string name)
    {
        var c = Case(name);
        var prev = Convert.FromHexString(c.GetProperty("prev_hash").GetString()!);
        var hex = Convert.ToHexString(
            AuditDigest.Hash(c.GetProperty("event"), prev)).ToLowerInvariant();
        Assert.Equal(c.GetProperty("expected_chain_hash").GetString(), hex);
    }

    /// <summary>
    /// THE GATE. Under v1 these two events produced identical bytes: a
    /// separator injected into actor_printed_name was compensated by one
    /// injected into actor_role, leaving the field count and separator count
    /// unchanged. They differ in who performed the action, so the collision
    /// meant attribution could be rewritten without breaking the chain.
    /// </summary>
    [Fact]
    public void TheV1CollisionPairNoLongerCollides()
    {
        var a = Case("v1-collision-a").GetProperty("event");
        var b = Case("v1-collision-b").GetProperty("event");

        // Guard against the test silently proving nothing if the fixture
        // ever ends up with two identical cases.
        Assert.NotEqual(a.GetProperty("actor_printed_name").GetString(),
                        b.GetProperty("actor_printed_name").GetString());

        Assert.NotEqual(
            Convert.ToHexString(SHA256.HashData(AuditDigest.Input(a))),
            Convert.ToHexString(SHA256.HashData(AuditDigest.Input(b))));
    }

    /// <summary>
    /// Lengths are UTF-8 octets. String.Length would say 2 for a non-BMP code
    /// point (UTF-16 surrogate pair) and PostgreSQL's length() would say 1.
    /// Only the byte count is portable, and disagreeing with the database here
    /// breaks every hash containing non-ASCII text.
    /// </summary>
    [Fact]
    public void LengthsAreOctetsNotCharactersOrCodeUnits()
    {
        var input = Encoding.UTF8.GetString(
            AuditDigest.Input(Case("non-bmp").GetProperty("event")));

        // "post-mortem " (12) + U+1F525 (4 bytes) + " incident" (9) = 25
        Assert.Contains("25:post-mortem ", input, StringComparison.Ordinal);
    }

    [Fact]
    public void AMissingRequiredFieldIsReportedAsSuchNotAsAHashMismatch()
    {
        using var doc = JsonDocument.Parse("""
            {"id":"019fe637-0000-7000-8000-000000000001",
             "tenant_id":"00000000-0000-7000-8000-00000000000a",
             "entity":"asset"}
            """);

        var ex = Assert.Throws<AuditDigestFieldMissingException>(
            () => AuditDigest.Input(doc.RootElement));
        Assert.Equal("entity_id", ex.Field);
    }

    [Fact]
    public void FixtureIsNotTrivial()
    {
        var root = Fixture.Value.RootElement;
        Assert.True(root.GetProperty("cases").GetArrayLength() >= 20,
            "The audit digest fixture has shrunk; a conformance case is a published contract.");
        Assert.Equal(AuditDigest.DigestVersion, root.GetProperty("digestVersion").GetString());
        Assert.Equal(AuditDigest.CanonVersion, "kcf" + root.GetProperty("kcfVersion").GetInt32());
    }
}
