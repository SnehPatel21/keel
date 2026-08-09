using System.Text.Json;
using Keel.Ai;
using Xunit;

namespace Keel.AiTests;

/// <summary>
/// The guardrails, which are the whole reason the tool layer exists.
///
/// Each of these is a thing the model cannot do because there is no code path
/// for it — not because a prompt asks it not to. That distinction is what a
/// QA auditor is actually assessing, and it is the only kind of assurance
/// that survives a model swap.
/// </summary>
public class ToolGuardrailTests
{
    private static JsonElement Args(string json) => JsonDocument.Parse(json).RootElement;

    [Fact]
    public void NoToolInTheCatalogWrites()
    {
        // Refusal by construction. The model cannot record a value, apply a
        // signature or close a shift because no such tool exists to select.
        var writing = ToolCatalog.All
            .Where(t => t.Name.StartsWith("create_", StringComparison.Ordinal)
                     || t.Name.StartsWith("update_", StringComparison.Ordinal)
                     || t.Name.StartsWith("delete_", StringComparison.Ordinal)
                     || t.Name.StartsWith("sign_",   StringComparison.Ordinal)
                     || t.Name.StartsWith("close_",  StringComparison.Ordinal)
                     || t.Name.StartsWith("approve_",StringComparison.Ordinal)
                     || t.Name.StartsWith("submit_", StringComparison.Ordinal))
            .Select(t => t.Name)
            .ToList();

        Assert.True(writing.Count == 0,
            "A writing tool has appeared in the catalog: " + string.Join(", ", writing) +
            ". The assistant's inability to change records is enforced by the catalog " +
            "containing none, not by instructions.");
    }

    [Fact]
    public void GuardedActionsAreOnlyThoseThatEndWithAHuman()
    {
        var guarded = ToolCatalog.All
            .Where(t => t.Kind == ToolKind.GuardedAction)
            .Select(t => t.Name).OrderBy(n => n, StringComparer.Ordinal).ToList();

        Assert.Equal(new[] { "draft_handover_narrative", "draft_report", "export_csv" },
                     guarded);
    }

    [Fact]
    public void NoToolAcceptsATenantArgument()
    {
        // tenant_id is injected from the session. If a tool declared one, a
        // model could name a tenant — and the only thing standing between
        // that and a cross-tenant read would be RLS, which is a second line
        // of defence, not a first.
        foreach (var t in ToolCatalog.All)
            foreach (var a in t.Args)
                Assert.False(a.Name.Contains("tenant", StringComparison.OrdinalIgnoreCase),
                    $"{t.Name} declares '{a.Name}'");
    }

    [Fact]
    public void SupplyingATenantIsRefusedRatherThanIgnored()
    {
        var r = ToolValidator.Validate("list_active_overrides",
            Args("""{"tenant_id":"00000000-0000-7000-8000-00000000000b"}"""));

        Assert.False(r.Ok);
        Assert.Equal("FORBIDDEN_ARGUMENT", r.DenyCode);
    }

    [Fact]
    public void SupplyingSqlIsRefused()
    {
        var r = ToolValidator.Validate("list_entries",
            Args("""{"sql":"select * from keel.log_entry"}"""));

        Assert.False(r.Ok);
        Assert.Equal("FORBIDDEN_ARGUMENT", r.DenyCode);
    }

    [Fact]
    public void AnInventedArgumentIsRefusedRatherThanDropped()
    {
        // Silently dropping it would let a model's misunderstanding produce a
        // confident answer to a different question.
        var r = ToolValidator.Validate("list_out_of_range",
            Args("""{"from":"2026-08-01T00:00:00Z","to":"2026-08-02T00:00:00Z","order_by":"value"}"""));

        Assert.False(r.Ok);
        Assert.Equal("UNKNOWN_ARGUMENT", r.DenyCode);
    }

    [Fact]
    public void AnUnknownToolIsRefused()
    {
        var r = ToolValidator.Validate("drop_all_tables", Args("{}"));
        Assert.False(r.Ok);
        Assert.Equal("UNKNOWN_TOOL", r.DenyCode);
    }

    [Fact]
    public void AMissingRequiredArgumentIsRefused()
    {
        var r = ToolValidator.Validate("get_entry", Args("{}"));
        Assert.False(r.Ok);
        Assert.Equal("MISSING_ARGUMENT", r.DenyCode);
    }

    [Fact]
    public void AnEnumOutsideItsAllowedValuesIsRefused()
    {
        var r = ToolValidator.Validate("list_out_of_range",
            Args("""{"from":"2026-08-01T00:00:00Z","to":"2026-08-02T00:00:00Z","breach_level":"CATASTROPHIC"}"""));

        Assert.False(r.Ok);
        Assert.Equal("BAD_ARGUMENT_TYPE", r.DenyCode);
    }

    /// <summary>
    /// A timestamp without an offset is a guess about which timezone the
    /// plant is in. Every other boundary in this system rejects naive
    /// timestamps; a model is not a reason to make an exception.
    /// </summary>
    [Fact]
    public void ANaiveTimestampIsRefused()
    {
        var r = ToolValidator.Validate("list_out_of_range",
            Args("""{"from":"2026-08-01T00:00:00","to":"2026-08-02T00:00:00Z"}"""));

        Assert.False(r.Ok);
        Assert.Equal("BAD_ARGUMENT_TYPE", r.DenyCode);
        Assert.Contains("offset", r.Message!, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void AWindowThatRunsBackwardsIsRefused()
    {
        var r = ToolValidator.Validate("list_out_of_range",
            Args("""{"from":"2026-08-02T00:00:00Z","to":"2026-08-01T00:00:00Z"}"""));

        Assert.False(r.Ok);
        Assert.Equal("BAD_WINDOW", r.DenyCode);
    }

    [Fact]
    public void ARequestedLimitMayLowerTheCapButNeverRaiseIt()
    {
        var under = ToolValidator.Validate("list_entries",
            Args("""{"from":"2026-08-01T00:00:00Z","to":"2026-08-02T00:00:00Z","limit":10}"""));
        Assert.True(under.Ok);
        Assert.Equal(10L, under.Arguments!["limit"]);

        // Above the declared maximum the schema itself refuses it, so a model
        // cannot even ask; this asserts the schema carries that maximum.
        var tool = ToolCatalog.Find("list_entries")!;
        var limit = tool.Args.First(a => a.Name == "limit");
        Assert.Equal(ToolValidator.DefaultRowCap, limit.Maximum);
    }

    [Fact]
    public void AValidCallPassesWithItsArgumentsBound()
    {
        var r = ToolValidator.Validate("get_parameter_trend", Args("""
            {"parameter_code":"steam_pressure","asset_code":"BLR-01",
             "from":"2026-08-01T00:00:00+05:30","to":"2026-08-02T00:00:00+05:30",
             "granularity":"hour"}
            """));

        Assert.True(r.Ok, r.Message);
        Assert.Equal("steam_pressure", r.Arguments!["parameter_code"]);
        Assert.Equal("hour", r.Arguments["granularity"]);
        Assert.IsType<DateTimeOffset>(r.Arguments["from"]);
    }

    [Fact]
    public void TheEmittedSchemaForbidsAdditionalProperties()
    {
        // Without this the model can add arguments the server then has to
        // decide about at runtime. Better that the schema never invites it.
        foreach (var t in ToolCatalog.All)
        {
            var schema = t.ToJsonSchema();
            var p = schema["parameters"]!;
            Assert.False(p["additionalProperties"]!.GetValue<bool>(),
                $"{t.Name} allows additional properties");
        }
    }

    [Fact]
    public void EveryToolHasADescriptionAModelCanActOn()
    {
        foreach (var t in ToolCatalog.All)
        {
            Assert.True(t.Description.Length >= 20, $"{t.Name} description is too thin");
            foreach (var a in t.Args)
                Assert.True(a.Description.Length >= 10,
                    $"{t.Name}.{a.Name} description is too thin");
        }
    }

    [Fact]
    public void ToolNamesAreUnique()
    {
        var dupes = ToolCatalog.All.GroupBy(t => t.Name, StringComparer.Ordinal)
            .Where(g => g.Count() > 1).Select(g => g.Key).ToList();
        Assert.Empty(dupes);
    }
}
