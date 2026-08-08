using System.Text.RegularExpressions;
using Keel.Expr;

namespace Keel.Config;

public sealed record Diagnostic(string Severity, string ResourceRef, string Message, string? SourceFile)
{
    public override string ToString()
        => $"{Severity,-7} {ResourceRef,-40} {Message}" + (SourceFile is null ? "" : $"  ({SourceFile})");
}

/// <summary>
/// Validates a whole config set before anything touches the database.
///
/// Reports EVERY problem rather than stopping at the first: a plant engineer
/// editing a template wants the full list, not one error per round-trip.
/// </summary>
public static partial class ConfigValidator
{
    [GeneratedRegex(@"^[a-z][a-z0-9_]{0,62}$")] private static partial Regex ParameterCode();
    [GeneratedRegex(@"^[a-z][a-z0-9-]{0,62}$")] private static partial Regex TemplateCode();

    private static readonly HashSet<string> DataTypes = new(StringComparer.Ordinal)
    {
        "NUMERIC","TEXT","LONGTEXT","BOOLEAN","SINGLE_SELECT","MULTI_SELECT",
        "DATE","TIME","DATETIME","DURATION","SIGNATURE","ATTACHMENT","GPS","SCAN",
        "COMPUTED","TAG_LINKED","COUNTER","REFERENCE"
    };

    private static readonly HashSet<string> RepeatModes = new(StringComparer.Ordinal)
        { "NONE", "MATRIX", "PER_ASSET" };

    private static readonly HashSet<string> SignatureMeanings = new(StringComparer.Ordinal)
    {
        "Performed By","Verified By","Reviewed By","Approved By","Witnessed By",
        "Responsibility Transferred","Responsibility Assumed"
    };

    public static List<Diagnostic> Validate(ConfigSet set)
    {
        var d = new List<Diagnostic>();
        foreach (var p in set.Parameters)  ValidateParameter(p, set, d);
        foreach (var t in set.Templates)   ValidateTemplate(t, set, d);
        foreach (var x in set.Dictionaries) ValidateDictionary(x, d);
        return d;
    }

    private static void Err(List<Diagnostic> d, Resource r, string msg)
        => d.Add(new Diagnostic("ERROR", r.Ref, msg, r.SourceFile));

    private static void Warn(List<Diagnostic> d, Resource r, string msg)
        => d.Add(new Diagnostic("WARNING", r.Ref, msg, r.SourceFile));

    // ------------------------------------------------------------ Parameter

    private static void ValidateParameter(ParameterResource p, ConfigSet set, List<Diagnostic> d)
    {
        if (!ParameterCode().IsMatch(p.Metadata.Code))
            Err(d, p, $"Code '{p.Metadata.Code}' must match ^[a-z][a-z0-9_]{{0,62}}$. " +
                      "Codes are identifiers referenced by KeelExpr and config-as-code, not labels.");

        var s = p.Spec;
        if (!DataTypes.Contains(s.DataType))
            Err(d, p, $"Unknown dataType '{s.DataType}'.");

        var numeric = s.DataType is "NUMERIC" or "COUNTER" or "COMPUTED";
        var hasLimits = s.SpecLimits is not null || s.AlertLimits is not null || s.ActionLimits is not null;

        if (!numeric && hasLimits)
            Err(d, p, $"Limits are meaningless for dataType '{s.DataType}'.");
        if (!numeric && s.Uom is not null)
            Err(d, p, $"A unit is meaningless for dataType '{s.DataType}'.");

        if (s.Uom is not null && !set.ByRef.ContainsKey($"Uom/{s.Uom}"))
            Err(d, p, $"Unknown unit '{s.Uom}'.");

        var needsDict = s.DataType is "SINGLE_SELECT" or "MULTI_SELECT";
        if (needsDict && s.Dictionary is null)
            Err(d, p, $"dataType '{s.DataType}' requires a dictionary.");
        if (!needsDict && s.Dictionary is not null)
            Err(d, p, $"A dictionary is meaningless for dataType '{s.DataType}'.");
        if (s.Dictionary is not null && !set.ByRef.ContainsKey($"Dictionary/{s.Dictionary}"))
            Err(d, p, $"Unknown dictionary '{s.Dictionary}'.");

        ValidateLimitNesting(d, p, s.SpecLimits, s.ActionLimits, s.AlertLimits);

        if (s.Precision is < 0 or > 12)
            Err(d, p, $"precision {s.Precision} is out of range (0-12).");
        if (s.MultiplyingFactor == 0m)
            Err(d, p, "multiplyingFactor cannot be zero.");
    }

    /// <summary>
    /// Limits must nest: spec outside action outside alert. A configuration
    /// whose action limit sits outside its spec limit can never fire, and
    /// silently-dead rules are the failure mode this whole layer exists to
    /// prevent.
    /// </summary>
    private static void ValidateLimitNesting(
        List<Diagnostic> d, Resource r, LimitPair? spec, LimitPair? action, LimitPair? alert)
    {
        void Ordered(decimal? lo, decimal? hi, string which)
        {
            if (lo is not null && hi is not null && lo >= hi)
                Err(d, r, $"{which} limits inverted: lo {lo} >= hi {hi}.");
        }

        Ordered(spec?.Lo, spec?.Hi, "spec");
        Ordered(action?.Lo, action?.Hi, "action");
        Ordered(alert?.Lo, alert?.Hi, "alert");

        void Nested(decimal? outer, decimal? inner, bool lower, string o, string i)
        {
            if (outer is null || inner is null) return;
            var ok = lower ? outer <= inner : outer >= inner;
            if (!ok)
                Err(d, r, $"{i} limit {inner} lies outside the {o} limit {outer}; " +
                          "it could never be reached. Limits must nest: spec outside action outside alert.");
        }

        Nested(spec?.Lo, action?.Lo, true,  "spec",   "action");
        Nested(action?.Lo, alert?.Lo, true, "action", "alert");
        Nested(spec?.Hi, action?.Hi, false, "spec",   "action");
        Nested(action?.Hi, alert?.Hi, false, "action","alert");
    }

    // ------------------------------------------------------------- Template

    private static void ValidateTemplate(TemplateResource t, ConfigSet set, List<Diagnostic> d)
    {
        if (!TemplateCode().IsMatch(t.Metadata.Code))
            Err(d, t, $"Code '{t.Metadata.Code}' must match ^[a-z][a-z0-9-]{{0,62}}$.");

        if (t.Spec.Sections.Count == 0)
            Err(d, t, "A template must have at least one section.");

        foreach (var step in t.Spec.Signatures)
            if (!SignatureMeanings.Contains(step.Meaning))
                Err(d, t, $"Signature meaning '{step.Meaning}' is not one of: " +
                          $"{string.Join(", ", SignatureMeanings.Order())}. " +
                          "21 CFR 11.50(a)(3) requires the meaning to be explicit and controlled.");

        var seenSections = new HashSet<string>(StringComparer.Ordinal);

        // KeelExpr inside a template may reference any parameter in that
        // template, so the known-code set is template-wide.
        var codesInTemplate = t.Spec.Sections
            .SelectMany(s => s.Parameters)
            .Select(p => p.Ref)
            .ToHashSet(StringComparer.Ordinal);

        foreach (var s in t.Spec.Sections)
        {
            if (!seenSections.Add(s.Code))
                Err(d, t, $"Duplicate section code '{s.Code}'.");

            var mode = s.Repeat?.Mode ?? "NONE";
            if (!RepeatModes.Contains(mode))
                Err(d, t, $"Section '{s.Code}': unknown repeat mode '{mode}'.");
            if (mode == "PER_ASSET" && s.Repeat?.AssetFilter is null)
                Err(d, t, $"Section '{s.Code}': PER_ASSET requires an assetFilter.");
            if (mode != "PER_ASSET" && s.Repeat?.AssetFilter is not null)
                Err(d, t, $"Section '{s.Code}': assetFilter is only meaningful for PER_ASSET.");
            if (mode != "MATRIX" && (s.Repeat?.MinRows is not null || s.Repeat?.MaxRows is not null))
                Err(d, t, $"Section '{s.Code}': minRows/maxRows are only meaningful for MATRIX.");

            CheckExpr(d, t, codesInTemplate, s.VisibleWhen, $"section '{s.Code}' visibleWhen");

            if (s.Parameters.Count == 0)
                Warn(d, t, $"Section '{s.Code}' has no parameters.");

            var seenParams = new HashSet<string>(StringComparer.Ordinal);
            foreach (var tp in s.Parameters)
            {
                if (!seenParams.Add(tp.Ref))
                    Err(d, t, $"Section '{s.Code}': parameter '{tp.Ref}' appears twice.");

                if (!set.ByRef.TryGetValue($"Parameter/{tp.Ref}", out var res))
                {
                    Err(d, t, $"Section '{s.Code}': unknown parameter '{tp.Ref}'.");
                    continue;
                }

                var def = (ParameterResource)res;

                if (tp.Computed is not null && def.Spec.DataType != "COMPUTED")
                    Err(d, t, $"Section '{s.Code}': '{tp.Ref}' has a computed expression but its " +
                              $"dataType is {def.Spec.DataType}, not COMPUTED.");
                if (tp.Computed is null && def.Spec.DataType == "COMPUTED")
                    Err(d, t, $"Section '{s.Code}': '{tp.Ref}' is COMPUTED but has no expression.");

                if (tp.Overrides is not null && def.Spec.DataType is not ("NUMERIC" or "COUNTER" or "COMPUTED"))
                    Err(d, t, $"Section '{s.Code}': limit overrides are meaningless for " +
                              $"dataType {def.Spec.DataType}.");

                if (tp.Overrides is not null)
                    ValidateLimitNesting(d, t,
                        new LimitPair { Lo = tp.Overrides.SpecLo   ?? def.Spec.SpecLimits?.Lo,
                                        Hi = tp.Overrides.SpecHi   ?? def.Spec.SpecLimits?.Hi },
                        new LimitPair { Lo = tp.Overrides.ActionLo ?? def.Spec.ActionLimits?.Lo,
                                        Hi = tp.Overrides.ActionHi ?? def.Spec.ActionLimits?.Hi },
                        new LimitPair { Lo = tp.Overrides.AlertLo  ?? def.Spec.AlertLimits?.Lo,
                                        Hi = tp.Overrides.AlertHi  ?? def.Spec.AlertLimits?.Hi });

                CheckExpr(d, t, codesInTemplate, tp.VisibleWhen,  $"'{tp.Ref}' visibleWhen");
                CheckExpr(d, t, codesInTemplate, tp.RequiredWhen, $"'{tp.Ref}' requiredWhen");
                CheckExpr(d, t, codesInTemplate, tp.Computed,     $"'{tp.Ref}' computed");
            }
        }
    }

    /// <summary>
    /// Compiles a KeelExpr against the template's own parameter codes. This
    /// is the check that stops a template being published with a rule that
    /// can never fire -- a typo in a parameter code would otherwise sit in a
    /// plant for years looking like a working control.
    /// </summary>
    private static void CheckExpr(List<Diagnostic> d, Resource r,
                                  HashSet<string> knownCodes, string? expr, string where)
    {
        if (string.IsNullOrWhiteSpace(expr)) return;
        try
        {
            var compiled = KeelExpression.Compile(expr, knownCodes);
            if (compiled.RequiresServer)
                Warn(d, r, $"{where}: uses prior(), so it cannot be evaluated on a device. " +
                           "Entries will defer as PENDING_SERVER_VALIDATION.");
        }
        catch (ExprCompileException ex)
        {
            Err(d, r, $"{where}: {ex.Message}");
        }
    }

    // ----------------------------------------------------------- Dictionary

    private static void ValidateDictionary(DictionaryResource x, List<Diagnostic> d)
    {
        if (x.Spec.Options.Count == 0)
            Err(d, x, "A dictionary must have at least one option.");

        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var o in x.Spec.Options)
            if (!seen.Add(o.Key))
                Err(d, x, $"Duplicate option key '{o.Key}'.");
    }
}
