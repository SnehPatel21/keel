using System.Globalization;

namespace Keel.Config;

public enum ChangeKind { Added, Removed, Modified, Unchanged }

public sealed record FieldChange(string Path, string? From, string? To);

public sealed record ResourceChange(
    ChangeKind Kind,
    string ResourceRef,
    IReadOnlyList<FieldChange> Fields)
{
    public override string ToString() => Kind switch
    {
        ChangeKind.Added    => $"  + {ResourceRef}",
        ChangeKind.Removed  => $"  - {ResourceRef}",
        ChangeKind.Modified => $"  ~ {ResourceRef}\n" +
                               string.Join("\n", Fields.Select(f =>
                                   f.From is null ? $"      + {f.Path} = {f.To}"
                                 : f.To   is null ? $"      - {f.Path} (was {f.From})"
                                 : $"      ~ {f.Path}  {f.From} -> {f.To}")),
        _ => $"  = {ResourceRef}"
    };
}

/// <summary>
/// Semantic diff, not textual.
///
/// The distinction is the whole point: reformatting YAML, reordering keys, or
/// changing indentation must produce NO diff, while reordering parameters
/// within a section must produce one, because order is meaningful to the
/// operator filling in the round. A textual diff gets both of those backwards
/// and is therefore ignored, which is how config drift starts.
/// </summary>
public static class ConfigDiff
{
    public static List<ResourceChange> Compare(ConfigSet from, ConfigSet to)
    {
        var changes = new List<ResourceChange>();
        var allRefs = from.ByRef.Keys.Union(to.ByRef.Keys).OrderBy(r => r, StringComparer.Ordinal);

        foreach (var r in allRefs)
        {
            var a = from.ByRef.GetValueOrDefault(r);
            var b = to.ByRef.GetValueOrDefault(r);

            if (a is null) { changes.Add(new ResourceChange(ChangeKind.Added, r, [])); continue; }
            if (b is null) { changes.Add(new ResourceChange(ChangeKind.Removed, r, [])); continue; }

            var fields = DiffResource(a, b);
            changes.Add(new ResourceChange(
                fields.Count == 0 ? ChangeKind.Unchanged : ChangeKind.Modified, r, fields));
        }

        return changes;
    }

    private static List<FieldChange> DiffResource(Resource a, Resource b)
    {
        var f = new List<FieldChange>();
        Cmp(f, "name", a.Metadata.Name, b.Metadata.Name);
        Cmp(f, "category", a.Metadata.Category, b.Metadata.Category);

        switch (a, b)
        {
            case (ParameterResource pa, ParameterResource pb): DiffParameter(f, pa.Spec, pb.Spec); break;
            case (TemplateResource ta, TemplateResource tb):   DiffTemplate(f, ta.Spec, tb.Spec); break;
            case (DictionaryResource da, DictionaryResource db): DiffDictionary(f, da.Spec, db.Spec); break;
            case (UomResource ua, UomResource ub):
                Cmp(f, "dimension", ua.Spec.Dimension, ub.Spec.Dimension);
                Cmp(f, "siFactor", ua.Spec.SiFactor, ub.Spec.SiFactor);
                Cmp(f, "siOffset", ua.Spec.SiOffset, ub.Spec.SiOffset);
                break;
        }
        return f;
    }

    private static void DiffParameter(List<FieldChange> f, ParameterSpec a, ParameterSpec b)
    {
        Cmp(f, "dataType", a.DataType, b.DataType);
        Cmp(f, "uom", a.Uom, b.Uom);
        Cmp(f, "precision", a.Precision, b.Precision);
        Cmp(f, "multiplyingFactor", a.MultiplyingFactor, b.MultiplyingFactor);
        Cmp(f, "dictionary", a.Dictionary, b.Dictionary);
        Cmp(f, "maxLength", a.MaxLength, b.MaxLength);
        Cmp(f, "critical", a.Critical, b.Critical);
        Cmp(f, "regulatory", a.Regulatory, b.Regulatory);
        CmpLimits(f, "specLimits", a.SpecLimits, b.SpecLimits);
        CmpLimits(f, "alertLimits", a.AlertLimits, b.AlertLimits);
        CmpLimits(f, "actionLimits", a.ActionLimits, b.ActionLimits);

        // Synonyms are a set: reordering them changes nothing.
        var sa = string.Join(",", a.Synonyms.Order(StringComparer.Ordinal));
        var sb = string.Join(",", b.Synonyms.Order(StringComparer.Ordinal));
        Cmp(f, "synonyms", sa, sb);
    }

    private static void DiffTemplate(List<FieldChange> f, TemplateSpec a, TemplateSpec b)
    {
        Cmp(f, "schedule", a.Schedule, b.Schedule);
        Cmp(f, "signatures", DescribeSignatures(a), DescribeSignatures(b));

        var aSec = a.Sections.ToDictionary(s => s.Code, StringComparer.Ordinal);
        var bSec = b.Sections.ToDictionary(s => s.Code, StringComparer.Ordinal);

        foreach (var code in aSec.Keys.Union(bSec.Keys).OrderBy(c => c, StringComparer.Ordinal))
        {
            var x = aSec.GetValueOrDefault(code);
            var y = bSec.GetValueOrDefault(code);
            if (x is null) { f.Add(new FieldChange($"section {code}", null, "added")); continue; }
            if (y is null) { f.Add(new FieldChange($"section {code}", "present", null)); continue; }

            var p = $"section {code}";
            Cmp(f, $"{p}.title", x.Title, y.Title);
            Cmp(f, $"{p}.visibleWhen", x.VisibleWhen, y.VisibleWhen);
            Cmp(f, $"{p}.repeat", DescribeRepeat(x.Repeat), DescribeRepeat(y.Repeat));

            // Parameter ORDER is meaningful: it is the order an operator walks
            // the form in. Compare positions, not just membership.
            var xOrder = string.Join(",", x.Parameters.Select(q => q.Ref));
            var yOrder = string.Join(",", y.Parameters.Select(q => q.Ref));
            if (xOrder != yOrder) f.Add(new FieldChange($"{p}.parameterOrder", xOrder, yOrder));

            var xp = x.Parameters.ToDictionary(q => q.Ref, StringComparer.Ordinal);
            var yp = y.Parameters.ToDictionary(q => q.Ref, StringComparer.Ordinal);
            foreach (var pr in xp.Keys.Union(yp.Keys).OrderBy(c => c, StringComparer.Ordinal))
            {
                var u = xp.GetValueOrDefault(pr);
                var v = yp.GetValueOrDefault(pr);
                if (u is null) { f.Add(new FieldChange($"{p}.param {pr}", null, "added")); continue; }
                if (v is null) { f.Add(new FieldChange($"{p}.param {pr}", "present", null)); continue; }

                var q = $"{p}.param {pr}";
                Cmp(f, $"{q}.required", u.Required, v.Required);
                Cmp(f, $"{q}.visibleWhen", u.VisibleWhen, v.VisibleWhen);
                Cmp(f, $"{q}.requiredWhen", u.RequiredWhen, v.RequiredWhen);
                Cmp(f, $"{q}.computed", u.Computed, v.Computed);
                Cmp(f, $"{q}.defaultValue", u.DefaultValue, v.DefaultValue);
                Cmp(f, $"{q}.photoRequired", u.PhotoRequired, v.PhotoRequired);
                Cmp(f, $"{q}.specLo", u.Overrides?.SpecLo, v.Overrides?.SpecLo);
                Cmp(f, $"{q}.specHi", u.Overrides?.SpecHi, v.Overrides?.SpecHi);
                Cmp(f, $"{q}.alertLo", u.Overrides?.AlertLo, v.Overrides?.AlertLo);
                Cmp(f, $"{q}.alertHi", u.Overrides?.AlertHi, v.Overrides?.AlertHi);
                Cmp(f, $"{q}.actionLo", u.Overrides?.ActionLo, v.Overrides?.ActionLo);
                Cmp(f, $"{q}.actionHi", u.Overrides?.ActionHi, v.Overrides?.ActionHi);
            }
        }
    }

    private static void DiffDictionary(List<FieldChange> f, DictionarySpec a, DictionarySpec b)
    {
        var ao = string.Join(",", a.Options.Select(o => $"{o.Key}={o.Label}{(o.Deviation ? "!" : "")}"));
        var bo = string.Join(",", b.Options.Select(o => $"{o.Key}={o.Label}{(o.Deviation ? "!" : "")}"));
        Cmp(f, "options", ao, bo);
    }

    private static string DescribeSignatures(TemplateSpec s)
        => string.Join(" | ", s.Signatures.Select(x =>
               $"{x.Step}:{x.Meaning}:{string.Join("+", x.Roles)}{(x.DistinctFromPreviousSigner ? ":distinct" : "")}"));

    private static string? DescribeRepeat(RepeatSpec? r)
        => r is null ? null
         : $"{r.Mode}{(r.AssetFilter is null ? "" : $"[type={r.AssetFilter.Type},under={r.AssetFilter.Under}]")}" +
           $"{(r.MinRows is null && r.MaxRows is null ? "" : $"({r.MinRows}..{r.MaxRows})")}";

    private static void Cmp<T>(List<FieldChange> f, string path, T a, T b)
    {
        var sa = Fmt(a);
        var sb = Fmt(b);
        if (!string.Equals(sa, sb, StringComparison.Ordinal))
            f.Add(new FieldChange(path, sa, sb));
    }

    private static void CmpLimits(List<FieldChange> f, string path, LimitPair? a, LimitPair? b)
    {
        Cmp(f, $"{path}.lo", a?.Lo, b?.Lo);
        Cmp(f, $"{path}.hi", a?.Hi, b?.Hi);
    }

    private static string? Fmt<T>(T v) => v switch
    {
        null => null,
        decimal d => d.ToString(CultureInfo.InvariantCulture).TrimEnd('0').TrimEnd('.') is var s
                     && s.Length > 0 ? s : "0",
        bool b => b ? "true" : "false",
        _ => v.ToString()
    };
}
