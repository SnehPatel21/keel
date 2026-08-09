using System.Text.Json;
using Keel.Ai;
using Xunit;
using Xunit.Abstractions;

namespace Keel.AiTests;

/// <summary>
/// The eval harness.
///
/// Two suites measuring different things, and only one of them can be scored
/// without a model:
///
///   evals/vocabulary.json     scored HERE, against the deterministic
///                             resolver. A published number that does not
///                             move when a model is swapped.
///   evals/tool-selection.json needs a model endpoint. What is checked here
///                             is that the suite is INTERNALLY VALID -- every
///                             expected tool exists, every expected argument
///                             is one that tool declares, and every expected
///                             value passes the same validator a real call
///                             would. An eval set that has rotted against the
///                             catalog reports a score about nothing.
/// </summary>
public class EvalHarnessTests(ITestOutputHelper output)
{
    private static JsonDocument Load(string name)
    {
        var dir = AppContext.BaseDirectory;
        while (dir is not null && !File.Exists(Path.Combine(dir, "evals", name)))
            dir = Path.GetDirectoryName(dir);

        if (dir is null)
            throw new InvalidOperationException(
                $"Could not locate evals/{name}. Regenerate it with: " +
                "python evals/tools/gen_eval_sets.py");

        return JsonDocument.Parse(File.ReadAllText(Path.Combine(dir, "evals", name)));
    }

    // =================================================================
    // Vocabulary: the number that gets published.
    // =================================================================

    private static (VocabularyResolver Resolver, JsonDocument Doc) Vocabulary()
    {
        var doc = Load("vocabulary.json");
        var entries = doc.RootElement.GetProperty("catalog").EnumerateArray()
            .Select(e => new VocabularyEntry(
                e.GetProperty("code").GetString()!,
                e.GetProperty("name").GetString()!,
                e.GetProperty("synonyms").EnumerateArray()
                    .Select(s => s.GetString()!).ToList(),
                e.TryGetProperty("unit", out var u) && u.ValueKind == JsonValueKind.String
                    ? u.GetString() : null))
            .ToList();
        return (new VocabularyResolver(entries), doc);
    }

    [Fact]
    public void VocabularyResolutionMeetsThePublishedGate()
    {
        var (resolver, doc) = Vocabulary();
        var cases = doc.RootElement.GetProperty("cases").EnumerateArray().ToList();

        var top1 = 0;
        var top3 = 0;
        var scored = 0;
        var misses = new List<string>();

        foreach (var c in cases)
        {
            var text = c.GetProperty("text").GetString()!;
            var got = resolver.Resolve(text);

            // Cases marked ambiguous have no right answer by design and are
            // scored by AmbiguousTermsAreReportedAsAmbiguous instead. Counting
            // them here would reward whichever candidate happened to sort
            // first, which is the behaviour the resolver exists to avoid.
            if (c.TryGetProperty("ambiguous", out var amb) && amb.GetBoolean())
                continue;

            scored++;
            var expected = c.GetProperty("expected_code").GetString()!;

            if (got.Count > 0 && got[0].Code == expected) top1++;
            else misses.Add($"{text,-26} -> {(got.Count > 0 ? got[0].Code : "(nothing)")}" +
                            $" (wanted {expected})");

            if (got.Take(3).Any(g => g.Code == expected)) top3++;
        }

        var top1Pct = 100.0 * top1 / scored;
        var top3Pct = 100.0 * top3 / scored;

        output.WriteLine($"vocabulary: {scored} scored cases " +
                         $"({cases.Count - scored} ambiguous, scored separately), " +
                         $"top-1 {top1Pct:F1}%, top-3 {top3Pct:F1}%");
        foreach (var m in misses) output.WriteLine("  MISS  " + m);

        var gate = doc.RootElement.GetProperty("gate");
        var top1Gate = gate.GetProperty("top1_pct").GetDouble();
        var top3Gate = gate.GetProperty("top3_pct").GetDouble();

        Assert.True(top1Pct >= top1Gate,
            $"top-1 {top1Pct:F1}% is below the published gate of {top1Gate}%. " +
            "Either the resolver regressed or the gate needs to move — and moving " +
            "the gate is a decision, not a fix.\n" + string.Join("\n", misses));
        Assert.True(top3Pct >= top3Gate,
            $"top-3 {top3Pct:F1}% is below the published gate of {top3Gate}%.");
    }

    /// <summary>
    /// The other half of the vocabulary gate, and the more important half.
    ///
    /// A term that matches several parameters must come back as several
    /// candidates. Reporting the wrong vessel with complete confidence is the
    /// failure that makes an assistant unusable in a plant — worse than
    /// returning nothing, because nothing prompts a question and a wrong
    /// answer does not.
    /// </summary>
    [Fact]
    public void AmbiguousTermsAreReportedAsAmbiguous()
    {
        var (resolver, doc) = Vocabulary();
        var problems = new List<string>();
        var n = 0;

        foreach (var c in doc.RootElement.GetProperty("cases").EnumerateArray())
        {
            if (!c.TryGetProperty("ambiguous", out var amb) || !amb.GetBoolean()) continue;

            n++;
            var text = c.GetProperty("text").GetString()!;
            var got = resolver.Resolve(text);

            if (got.Count < 2)
                problems.Add($"'{text}' returned {got.Count} candidate(s); it matches several");
            else if (resolver.IsUnambiguous(got))
                problems.Add($"'{text}' was treated as unambiguous: " +
                             $"{got[0].Code} {got[0].Score:F3} vs {got[1].Code} {got[1].Score:F3}");
        }

        output.WriteLine($"ambiguity: {n} case(s), {n - problems.Count} correctly ambiguous");
        Assert.True(problems.Count == 0, string.Join("\n", problems));
    }

    [Fact]
    public void AnExactCodeIsUnambiguous()
    {
        var (resolver, _) = Vocabulary();
        var got = resolver.Resolve("steam_pressure");

        Assert.Equal("steam_pressure", got[0].Code);
        Assert.Equal(1.0, got[0].Score);
        Assert.True(resolver.IsUnambiguous(got));
    }

    [Fact]
    public void NonsenseResolvesToNothingRatherThanToTheNearestThing()
    {
        var (resolver, _) = Vocabulary();
        Assert.Empty(resolver.Resolve("zzzqqq"));
    }

    // =================================================================
    // Tool selection: the suite must be valid before its score means anything.
    // =================================================================

    [Fact]
    public void EveryExpectedToolExistsInTheCatalog()
    {
        var doc = Load("tool-selection.json");
        var unknown = new List<string>();

        foreach (var c in doc.RootElement.GetProperty("cases").EnumerateArray())
        {
            var name = c.GetProperty("expected_tool").GetString()!;
            if (ToolCatalog.Find(name) is null)
                unknown.Add($"{name} (case: {c.GetProperty("question").GetString()})");
        }

        Assert.True(unknown.Count == 0,
            "The eval set expects tools that no longer exist. A suite that has rotted " +
            "against the catalog reports a score about nothing:\n" +
            string.Join("\n", unknown));
    }

    [Fact]
    public void EveryExpectedArgumentWouldPassTheRealValidator()
    {
        var doc = Load("tool-selection.json");
        var problems = new List<string>();

        foreach (var c in doc.RootElement.GetProperty("cases").EnumerateArray())
        {
            var toolName = c.GetProperty("expected_tool").GetString()!;
            var tool = ToolCatalog.Find(toolName)!;
            var subset = c.GetProperty("expected_args_subset");

            foreach (var a in subset.EnumerateObject())
            {
                var declared = tool.Args.FirstOrDefault(x => x.Name == a.Name);
                if (declared is null)
                {
                    problems.Add($"{toolName} has no argument '{a.Name}'");
                    continue;
                }
                if (declared.AllowedValues is { Length: > 0 })
                {
                    var v = a.Value.GetString();
                    if (v is not null && !declared.AllowedValues.Contains(v, StringComparer.Ordinal))
                        problems.Add($"{toolName}.{a.Name} = '{v}' is not an allowed value");
                }
            }
        }

        Assert.True(problems.Count == 0, string.Join("\n", problems));
    }

    [Fact]
    public void TheSuiteCoversEveryToolInTheCatalog()
    {
        var doc = Load("tool-selection.json");
        var covered = doc.RootElement.GetProperty("cases").EnumerateArray()
            .Select(c => c.GetProperty("expected_tool").GetString()!)
            .ToHashSet(StringComparer.Ordinal);

        var uncovered = ToolCatalog.All
            .Where(t => !covered.Contains(t.Name))
            .Select(t => t.Name)
            .ToList();

        output.WriteLine($"tool coverage: {covered.Count}/{ToolCatalog.All.Count} tools " +
                         "have at least one case");

        Assert.True(uncovered.Count == 0,
            "These tools have no eval case, so nothing measures whether a model can " +
            "find them:\n  " + string.Join("\n  ", uncovered));
    }

    [Fact]
    public void TheSuiteIsLargeEnoughToMeanSomething()
    {
        var doc = Load("tool-selection.json");
        var n = doc.RootElement.GetProperty("cases").GetArrayLength();

        // At 95%, a suite of 20 cases cannot distinguish 95% from 100%: one
        // failure is 5 points. The plan calls for 150-200; this is the floor
        // below which the published number is not worth publishing.
        Assert.True(n >= 50,
            $"the tool-selection suite has {n} cases; below 50 the gate cannot " +
            "resolve the difference it claims to measure");
    }
}
