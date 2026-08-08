using System.Globalization;
using System.Text.Json;
using Keel.Expr;
using Xunit;

namespace Keel.ExprTests;

/// <summary>
/// Runs spec/expr-conformance.json. The Dart implementation will run the same
/// fixture; until it does, KeelExpr has one implementation and the fixture is
/// a regression suite rather than an agreement proof.
/// </summary>
public class ConformanceTests
{
    private static readonly Lazy<JsonDocument> Fixture = new(Load);

    private static JsonDocument Load()
    {
        var dir = AppContext.BaseDirectory;
        while (dir is not null && !File.Exists(Path.Combine(dir, "spec", "expr-conformance.json")))
            dir = Path.GetDirectoryName(dir);
        if (dir is null)
            throw new InvalidOperationException(
                "Could not locate spec/expr-conformance.json. Regenerate with: " +
                "python spec/tools/gen_expr_fixture.py");
        return JsonDocument.Parse(File.ReadAllText(Path.Combine(dir, "spec", "expr-conformance.json")));
    }

    private static JsonElement Root => Fixture.Value.RootElement;

    public static TheoryData<string> CaseNames()
    {
        var d = new TheoryData<string>();
        foreach (var c in Root.GetProperty("cases").EnumerateArray())
            d.Add(c.GetProperty("name").GetString()!);
        return d;
    }

    private static JsonElement Case(string name)
    {
        foreach (var c in Root.GetProperty("cases").EnumerateArray())
            if (c.GetProperty("name").GetString() == name) return c;
        throw new InvalidOperationException($"No case '{name}'");
    }

    private static FixtureContext Context() => new(Root.GetProperty("context"));

    private static ISet<string> KnownCodes()
        => Root.GetProperty("context").GetProperty("p").EnumerateObject()
               .Select(p => p.Name).ToHashSet(StringComparer.Ordinal);

    [Theory]
    [MemberData(nameof(CaseNames))]
    public void MatchesTheSpec(string name)
    {
        var c = Case(name);
        var expr = c.GetProperty("expr").GetString()!;

        if (c.TryGetProperty("error", out var phase))
        {
            var wantCompileError = phase.GetString() == "compile";

            if (wantCompileError)
            {
                Assert.ThrowsAny<ExprCompileException>(() => KeelExpression.Compile(expr, KnownCodes()));
                return;
            }

            var compiled = KeelExpression.Compile(expr, KnownCodes());
            Assert.ThrowsAny<ExprEvaluationException>(() => compiled.Evaluate(Context()));
            return;
        }

        var e = KeelExpression.Compile(expr, KnownCodes());
        Assert.Equal(c.GetProperty("expect").GetString(), e.Evaluate(Context()).Render());
    }

    [Fact]
    public void FixtureIsNotTrivial()
    {
        var n = Root.GetProperty("cases").GetArrayLength();
        Assert.True(n >= 70, $"Only {n} cases loaded.");
        Assert.Equal(KeelExpression.Version, Root.GetProperty("exprVersion").GetInt32());
    }

    // ------------------------------------------------------------ metadata

    [Fact]
    public void PriorMarksTheExpressionServerOnly()
    {
        var e = KeelExpression.Compile("p.steam_pressure - prior(p.steam_pressure, 1)", KnownCodes());
        Assert.True(e.RequiresServer);

        var plain = KeelExpression.Compile("p.steam_pressure > 9", KnownCodes());
        Assert.False(plain.RequiresServer);
    }

    [Fact]
    public void ADeviceMustNotSilentlySkipAServerOnlyRule()
    {
        // The failure mode this guards against: a device quietly evaluating a
        // prior() rule as null/false, so the operator believes a check ran
        // when it did not.
        var e = KeelExpression.Compile("prior(p.steam_pressure, 1) > 9", KnownCodes());
        Assert.True(e.RequiresServer);

        var offline = new ServerOnlyUnavailable(Context());
        var ex = Assert.Throws<ExprEvaluationException>(() => e.Evaluate(offline));
        Assert.Contains("PENDING_SERVER_VALIDATION", ex.Message);
    }

    [Fact]
    public void ReportsReferencedParameters()
    {
        var e = KeelExpression.Compile("p.drum_level > 60 and p.steam_pressure < 10", KnownCodes());
        Assert.Equal(["drum_level", "steam_pressure"], e.ReferencedParameters.Order().ToArray());
    }

    [Fact]
    public void NullConditionCoercesToFalseNotAnException()
    {
        // required_when that cannot be evaluated must not block submission.
        var e = KeelExpression.Compile("p.remarks > 5", KnownCodes());
        Assert.True(e.Evaluate(Context()).IsNull);
        Assert.False(e.EvaluateCondition(Context()));
    }

    [Fact]
    public void UnknownParameterIsRejectedAtCompileTimeNotSilentlyNull()
    {
        var ex = Assert.Throws<ExprCompileException>(
            () => KeelExpression.Compile("p.typo_here > 1", KnownCodes()));
        Assert.Contains("typo_here", ex.Message);

        // Without a known-code set the check is skipped, which is why template
        // validation must always pass one.
        KeelExpression.Compile("p.typo_here > 1");
    }

    [Fact]
    public void PathologicalRegexIsRejectedAtCompileTimeNotTimedOut()
    {
        // The classic exponential-backtracking shape. It is refused when the
        // template is authored, so it can never reach a device — rather than
        // being time-limited at evaluation, which would make the result
        // depend on machine speed and could not be expressed in Dart at all.
        var ex = Assert.Throws<ExprCompileException>(
            () => KeelExpression.Compile("matches('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa!', '(a+)+b')"));
        Assert.Contains("quantifier", ex.Message);
    }

    [Theory]
    [InlineData("BLR-[0-9]+")]
    [InlineData("abc|def")]
    [InlineData("(ab)+")]
    [InlineData("(abc)+|(def)+")]
    [InlineData(@"BLR-\d+")]
    [InlineData("colou?r")]
    [InlineData("[^0-9]*")]
    [InlineData("^a.*z$")]
    public void SafePatternsAreAccepted(string pattern)
        => PatternGuard.Validate(pattern);

    [Theory]
    [InlineData("(a+)+")]        // nested quantifier
    [InlineData("(a|aa)+")]      // quantified alternation
    [InlineData("(a*)*")]
    [InlineData("a**")]          // stacked quantifier
    [InlineData("a{2,3}")]       // counted repetition
    [InlineData("(?=a)a")]       // lookahead
    [InlineData("(?:a)")]        // non-capturing group
    [InlineData("(a")]           // unterminated group
    [InlineData("[a")]           // unterminated class
    [InlineData("[]")]           // empty class
    [InlineData("+a")]           // nothing to repeat
    [InlineData(@"\p{L}")]       // unicode property
    [InlineData("a)")]           // unmatched close
    public void UnsafeOrUnsupportedPatternsAreRejected(string pattern)
        => Assert.Throws<ExprCompileException>(() => PatternGuard.Validate(pattern));
}

/// <summary>Reads the fixture's context block.</summary>
internal sealed class FixtureContext(JsonElement ctx) : IExprContext
{
    public DateTimeOffset Now => DateTimeOffset.Parse(
        ctx.GetProperty("now").GetString()!, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind);

    public ExprValue Parameter(string code, string member)
    {
        if (!ctx.GetProperty("p").TryGetProperty(code, out var p))
            throw new ExprEvaluationException($"No parameter '{code}' in the fixture context.");

        return member switch
        {
            "value"        => FromJson(p.GetProperty("value")),
            "breach_level" => ExprValue.String(p.GetProperty("breach_level").GetString()!),
            "isBlank"      => ExprValue.Boolean(IsBlank(p.GetProperty("value"))),
            _ => throw new ExprEvaluationException($"Unknown member '{member}'.")
        };
    }

    public ExprValue Scalar(string root, string member)
        => ExprValue.String(ctx.GetProperty(root).GetProperty(member).GetString()!);

    public ExprValue Prior(string code, int n)
    {
        if (!ctx.GetProperty("prior").TryGetProperty(code, out var arr)) return ExprValue.Null;
        if (n < 1 || n > arr.GetArrayLength()) return ExprValue.Null;
        return FromJson(arr[n - 1]);
    }

    private static bool IsBlank(JsonElement v)
        => v.ValueKind == JsonValueKind.Null ||
           (v.ValueKind == JsonValueKind.String && v.GetString()!.Length == 0);

    /// <summary>Numbers are carried as JSON strings in the fixture so their
    /// exact decimal form survives the file; parsing them as JSON numbers
    /// would route them through a double.</summary>
    private static ExprValue FromJson(JsonElement v) => v.ValueKind switch
    {
        JsonValueKind.Null   => ExprValue.Null,
        JsonValueKind.True   => ExprValue.Boolean(true),
        JsonValueKind.False  => ExprValue.Boolean(false),
        JsonValueKind.String => Classify(v.GetString()!),
        JsonValueKind.Number => ExprValue.Number(v.GetDecimal()),
        _ => throw new ExprEvaluationException($"Unsupported fixture value kind {v.ValueKind}.")
    };

    private static ExprValue Classify(string s)
        => decimal.TryParse(s, NumberStyles.Number, CultureInfo.InvariantCulture, out var d) &&
           s.Trim().Length > 0 && (char.IsAsciiDigit(s[0]) || s[0] is '-' or '.')
            ? ExprValue.Number(d)
            : ExprValue.String(s);
}
