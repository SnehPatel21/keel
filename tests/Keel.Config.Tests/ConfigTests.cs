using Keel.Config;
using Xunit;

namespace Keel.ConfigTests;

public class LoaderTests
{
    private static string RepoRoot()
    {
        var dir = AppContext.BaseDirectory;
        while (dir is not null && !Directory.Exists(Path.Combine(dir, "config")))
            dir = Path.GetDirectoryName(dir);
        return dir ?? throw new InvalidOperationException("Could not locate the repo root.");
    }

    [Fact]
    public void LoadsTheCommittedExampleConfigAndItValidates()
    {
        var set = ConfigLoader.LoadDirectory(Path.Combine(RepoRoot(), "config"));
        Assert.True(set.Count >= 4, $"Only {set.Count} resources loaded.");

        var errors = ConfigValidator.Validate(set).Where(d => d.Severity == "ERROR").ToList();
        Assert.True(errors.Count == 0,
            "The committed example config must validate:\n" + string.Join("\n", errors));
    }

    [Fact]
    public void MultiDocumentFilesLoadEveryDocument()
    {
        var set = ConfigLoader.LoadDirectory(Path.Combine(RepoRoot(), "config"));
        Assert.Contains("Parameter/steam_pressure", set.ByRef.Keys);
        Assert.Contains("Parameter/drum_level", set.ByRef.Keys);   // second doc in the same file
    }

    [Fact]
    public void UnknownKeysAreRejectedRatherThanIgnored()
    {
        // A typo in a key would otherwise produce a template that quietly does
        // not do what its author wrote.
        const string yaml = """
            apiVersion: keel/v1
            kind: Parameter
            metadata: { code: x, name: X }
            spec:
              dataType: NUMERIC
              percision: 2
            """;
        Assert.ThrowsAny<Exception>(() => ConfigLoader.Parse(yaml, "test.yaml"));
    }

    [Fact]
    public void UnknownApiVersionIsRejected()
    {
        const string yaml = """
            apiVersion: keel/v99
            kind: Parameter
            metadata: { code: x, name: X }
            spec: { dataType: TEXT }
            """;
        var ex = Assert.Throws<ConfigException>(() => ConfigLoader.Parse(yaml, "t.yaml"));
        Assert.Contains("apiVersion", ex.Message);
    }

    [Fact]
    public void CanonicalYamlRoundTripsStably()
    {
        var set = ConfigLoader.LoadDirectory(Path.Combine(RepoRoot(), "config"));
        foreach (var r in set.ByRef.Values)
        {
            var once = ConfigLoader.ToCanonicalYaml(r);
            var reparsed = ConfigLoader.Parse(once, r.SourceFile);
            var twice = ConfigLoader.ToCanonicalYaml(reparsed);
            Assert.Equal(once, twice);
        }
    }
}

public class ValidatorTests
{
    private static ConfigSet Set(params string[] docs)
    {
        var set = new ConfigSet();
        var m = typeof(ConfigSet).GetMethod("Add",
            System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)!;
        foreach (var d in docs) m.Invoke(set, [ConfigLoader.Parse(d, "inline.yaml")]);
        return set;
    }

    private const string Pressure = """
        apiVersion: keel/v1
        kind: Parameter
        metadata: { code: steam_pressure, name: Steam Pressure }
        spec:
          dataType: NUMERIC
          specLimits: { lo: 0, hi: 12 }
        """;

    private static List<Diagnostic> Errors(ConfigSet s)
        => ConfigValidator.Validate(s).Where(d => d.Severity == "ERROR").ToList();

    [Fact]
    public void RejectsALimitThatCouldNeverFire()
    {
        var errs = Errors(Set("""
            apiVersion: keel/v1
            kind: Parameter
            metadata: { code: p1, name: P }
            spec:
              dataType: NUMERIC
              specLimits:   { lo: 0,  hi: 10 }
              actionLimits: { hi: 20 }
            """));
        Assert.Contains(errs, e => e.Message.Contains("never be reached"));
    }

    [Fact]
    public void RejectsAnUnknownParameterReferenceInATemplate()
    {
        var errs = Errors(Set(Pressure, """
            apiVersion: keel/v1
            kind: Template
            metadata: { code: t1, name: T }
            spec:
              sections:
                - code: s1
                  title: S
                  parameters:
                    - ref: does_not_exist
            """));
        Assert.Contains(errs, e => e.Message.Contains("unknown parameter 'does_not_exist'"));
    }

    [Fact]
    public void CompilesKeelExprAndRejectsATypoedParameterCode()
    {
        // THE check that stops a template shipping with a rule that can never
        // fire. Without it, 'steam_pressur' would sit in a plant for years
        // looking like a working control.
        var errs = Errors(Set(Pressure, """
            apiVersion: keel/v1
            kind: Template
            metadata: { code: t1, name: T }
            spec:
              sections:
                - code: s1
                  title: S
                  parameters:
                    - ref: steam_pressure
                      requiredWhen: "p.steam_pressur > 5"
            """));
        Assert.Contains(errs, e => e.Message.Contains("steam_pressur"));
    }

    [Fact]
    public void RejectsMalformedKeelExprSyntax()
    {
        var errs = Errors(Set(Pressure, """
            apiVersion: keel/v1
            kind: Template
            metadata: { code: t1, name: T }
            spec:
              sections:
                - code: s1
                  title: S
                  parameters:
                    - ref: steam_pressure
                      visibleWhen: "p.steam_pressure = 5"
            """));
        Assert.Contains(errs, e => e.Message.Contains("'=='"));
    }

    [Fact]
    public void WarnsWhenARuleCannotBeEvaluatedOnADevice()
    {
        var diags = ConfigValidator.Validate(Set(Pressure, """
            apiVersion: keel/v1
            kind: Template
            metadata: { code: t1, name: T }
            spec:
              sections:
                - code: s1
                  title: S
                  parameters:
                    - ref: steam_pressure
                      requiredWhen: "p.steam_pressure - prior(p.steam_pressure, 1) > 1"
            """));
        Assert.Contains(diags, d => d.Severity == "WARNING" &&
                                    d.Message.Contains("PENDING_SERVER_VALIDATION"));
    }

    [Fact]
    public void RejectsPerAssetWithoutAnAssetFilter()
    {
        var errs = Errors(Set(Pressure, """
            apiVersion: keel/v1
            kind: Template
            metadata: { code: t1, name: T }
            spec:
              sections:
                - code: s1
                  title: S
                  repeat: { mode: PER_ASSET }
                  parameters:
                    - ref: steam_pressure
            """));
        Assert.Contains(errs, e => e.Message.Contains("PER_ASSET requires an assetFilter"));
    }

    [Fact]
    public void RejectsAnUncontrolledSignatureMeaning()
    {
        var errs = Errors(Set(Pressure, """
            apiVersion: keel/v1
            kind: Template
            metadata: { code: t1, name: T }
            spec:
              signatures:
                - step: PERFORM
                  meaning: Looked At It
              sections:
                - code: s1
                  title: S
                  parameters:
                    - ref: steam_pressure
            """));
        Assert.Contains(errs, e => e.Message.Contains("11.50(a)(3)"));
    }

    [Fact]
    public void ReportsEveryProblemNotJustTheFirst()
    {
        var errs = Errors(Set(Pressure, """
            apiVersion: keel/v1
            kind: Template
            metadata: { code: BadCode, name: T }
            spec:
              sections:
                - code: s1
                  title: S
                  parameters:
                    - ref: nope_one
                    - ref: nope_two
            """));
        Assert.True(errs.Count >= 3, $"Expected 3+ diagnostics, got {errs.Count}");
    }
}

public class DiffTests
{
    private static ConfigSet Set(params string[] docs)
    {
        var set = new ConfigSet();
        var m = typeof(ConfigSet).GetMethod("Add",
            System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)!;
        foreach (var d in docs) m.Invoke(set, [ConfigLoader.Parse(d, "inline.yaml")]);
        return set;
    }

    private static string Param(string alertHi) => $$"""
        apiVersion: keel/v1
        kind: Parameter
        metadata: { code: steam_pressure, name: Steam Pressure }
        spec:
          dataType: NUMERIC
          specLimits: { lo: 0, hi: 12 }
          alertLimits: { hi: {{alertHi}} }
        """;

    [Fact]
    public void ReformattingProducesNoDiff()
    {
        // The whole reason diff is semantic: reindenting or reordering keys in
        // YAML must be invisible, or nobody trusts the output.
        var a = Set(Param("9.5"));
        var b = Set("""
            kind: Parameter
            apiVersion: keel/v1
            spec:
              alertLimits:
                hi: 9.5
              specLimits:
                hi: 12
                lo: 0
              dataType: NUMERIC
            metadata:
              name: Steam Pressure
              code: steam_pressure
            """);
        Assert.All(ConfigDiff.Compare(a, b), c => Assert.Equal(ChangeKind.Unchanged, c.Kind));
    }

    [Fact]
    public void ReportsAChangedLimitWithBothValues()
    {
        var changes = ConfigDiff.Compare(Set(Param("9.5")), Set(Param("8.5")));
        var mod = Assert.Single(changes, c => c.Kind == ChangeKind.Modified);
        var f = Assert.Single(mod.Fields);
        Assert.Equal("alertLimits.hi", f.Path);
        Assert.Equal("9.5", f.From);
        Assert.Equal("8.5", f.To);
    }

    [Fact]
    public void ReportsAddedAndRemovedResources()
    {
        var changes = ConfigDiff.Compare(Set(Param("9.5")), Set());
        Assert.Equal(ChangeKind.Removed, Assert.Single(changes).Kind);

        changes = ConfigDiff.Compare(Set(), Set(Param("9.5")));
        Assert.Equal(ChangeKind.Added, Assert.Single(changes).Kind);
    }

    [Fact]
    public void ParameterReorderingWithinASectionIsAChange()
    {
        // Order is the order an operator walks the form in, so it is
        // meaningful -- unlike YAML key order.
        string T(string first, string second) => $$"""
            apiVersion: keel/v1
            kind: Template
            metadata: { code: t1, name: T }
            spec:
              sections:
                - code: s1
                  title: S
                  parameters:
                    - ref: {{first}}
                    - ref: {{second}}
            """;

        var changes = ConfigDiff.Compare(Set(T("a_one", "b_two")), Set(T("b_two", "a_one")));
        var mod = Assert.Single(changes, c => c.Kind == ChangeKind.Modified);
        Assert.Contains(mod.Fields, f => f.Path.EndsWith("parameterOrder"));
    }
}
