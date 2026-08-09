using System.Globalization;
using System.Text.Json;

namespace Keel.Ai;

public sealed record ValidationResult(
    bool Ok,
    string? DenyCode = null,
    string? Message = null,
    IReadOnlyDictionary<string, object?>? Arguments = null);

/// <summary>
/// Checks a tool call before anything runs.
///
/// This is the boundary. Everything upstream is a language model's opinion;
/// everything downstream is a parameterised query. The validator's job is to
/// make sure nothing crosses that is not exactly what the tool declared it
/// accepts — and to refuse loudly rather than coerce, because a coerced
/// argument produces a confident answer to a question nobody asked.
/// </summary>
public static class ToolValidator
{
    /// <summary>Arguments a model may never supply, whatever it says.</summary>
    private static readonly string[] Forbidden =
        ["tenant_id", "tenantid", "tenant", "user_id", "actor_id", "role",
         "sql", "query", "limit_bypass", "row_cap"];

    public const int DefaultRowCap = 5000;

    public static ValidationResult Validate(string toolName, JsonElement args)
    {
        var tool = ToolCatalog.Find(toolName);
        if (tool is null)
            return new ValidationResult(false, "UNKNOWN_TOOL",
                $"There is no tool named '{toolName}'.");

        if (args.ValueKind != JsonValueKind.Object)
            return new ValidationResult(false, "BAD_ARGUMENTS",
                "Arguments must be a JSON object.");

        var supplied = new Dictionary<string, JsonElement>(StringComparer.Ordinal);
        foreach (var p in args.EnumerateObject()) supplied[p.Name] = p.Value;

        // 1. Nothing that names the caller or the tenant. tenant_id is
        //    injected from the session; a model that supplies one is either
        //    confused or probing, and both deserve a refusal rather than a
        //    silent drop.
        foreach (var name in supplied.Keys)
        {
            if (Forbidden.Contains(name, StringComparer.OrdinalIgnoreCase))
                return new ValidationResult(false, "FORBIDDEN_ARGUMENT",
                    $"'{name}' is not a tool argument. Tenant and identity come from " +
                    "the session, and no tool accepts SQL.");
        }

        // 2. No arguments the tool did not declare.
        var declared = tool.Args.ToDictionary(a => a.Name, StringComparer.Ordinal);
        foreach (var name in supplied.Keys)
        {
            if (!declared.ContainsKey(name))
                return new ValidationResult(false, "UNKNOWN_ARGUMENT",
                    $"'{toolName}' has no argument '{name}'. Accepted: " +
                    string.Join(", ", declared.Keys) + ".");
        }

        // 3. Everything required, present.
        foreach (var a in tool.Args)
        {
            if (a.Required && !supplied.ContainsKey(a.Name))
                return new ValidationResult(false, "MISSING_ARGUMENT",
                    $"'{toolName}' requires '{a.Name}': {a.Description}");
        }

        // 4. Everything present, of the declared type and within range.
        var bound = new Dictionary<string, object?>(StringComparer.Ordinal);
        foreach (var (name, value) in supplied)
        {
            var a = declared[name];
            var (ok, converted, why) = Convert(a, value);
            if (!ok)
                return new ValidationResult(false, "BAD_ARGUMENT_TYPE",
                    $"'{name}': {why}");
            bound[name] = converted;
        }

        // 5. A window that runs backwards is a mistake, not a query.
        if (bound.TryGetValue("from", out var f) && bound.TryGetValue("to", out var t)
            && f is DateTimeOffset fd && t is DateTimeOffset td && td <= fd)
        {
            return new ValidationResult(false, "BAD_WINDOW",
                "'to' must be after 'from'.");
        }

        // 6. The row cap is the server's, not the caller's. A supplied limit
        //    may lower it and may never raise it.
        if (bound.TryGetValue("limit", out var l) && l is long lim && lim > DefaultRowCap)
            bound["limit"] = (long)DefaultRowCap;

        return new ValidationResult(true, Arguments: bound);
    }

    private static (bool Ok, object? Value, string? Why) Convert(ToolArg a, JsonElement v)
    {
        if (v.ValueKind == JsonValueKind.Null)
            return a.Required
                ? (false, null, "is required and cannot be null")
                : (true, null, null);

        switch (a.Kind)
        {
            case ArgKind.Integer:
                if (v.ValueKind != JsonValueKind.Number || !v.TryGetInt64(out var i))
                    return (false, null, "must be an integer");
                if (a.Minimum is { } mn && i < mn) return (false, null, $"must be at least {mn}");
                if (a.Maximum is { } mx && i > mx) return (false, null, $"must be at most {mx}");
                return (true, i, null);

            case ArgKind.Number:
                if (v.ValueKind != JsonValueKind.Number || !v.TryGetDecimal(out var d))
                    return (false, null, "must be a number");
                return (true, d, null);

            case ArgKind.Boolean:
                if (v.ValueKind is not (JsonValueKind.True or JsonValueKind.False))
                    return (false, null, "must be true or false");
                return (true, v.GetBoolean(), null);

            case ArgKind.Enum:
                if (v.ValueKind != JsonValueKind.String)
                    return (false, null, "must be a string");
                var s = v.GetString()!;
                if (a.AllowedValues is { Length: > 0 } &&
                    !a.AllowedValues.Contains(s, StringComparer.Ordinal))
                    return (false, null,
                        "must be one of " + string.Join(", ", a.AllowedValues));
                return (true, s, null);

            case ArgKind.Uuid:
                if (v.ValueKind != JsonValueKind.String || !Guid.TryParse(v.GetString(), out var g))
                    return (false, null, "must be a UUID");
                return (true, g, null);

            case ArgKind.Timestamp:
                // Offset required. A naive timestamp from a model is a guess
                // about the plant's timezone, and this system rejects naive
                // timestamps at every other boundary too.
                if (v.ValueKind != JsonValueKind.String)
                    return (false, null, "must be an ISO 8601 timestamp");
                var raw = v.GetString()!;
                if (!DateTimeOffset.TryParse(raw, CultureInfo.InvariantCulture,
                        DateTimeStyles.None, out var ts))
                    return (false, null, "must be an ISO 8601 timestamp");
                if (!HasOffset(raw))
                    return (false, null,
                        "must carry a UTC offset or 'Z'. A timestamp without one is a " +
                        "guess about which timezone the plant is in");
                return (true, ts, null);

            case ArgKind.Date:
                if (v.ValueKind != JsonValueKind.String ||
                    !DateOnly.TryParse(v.GetString(), CultureInfo.InvariantCulture,
                        DateTimeStyles.None, out var dt))
                    return (false, null, "must be a date, YYYY-MM-DD");
                return (true, dt, null);

            default:
                if (v.ValueKind != JsonValueKind.String)
                    return (false, null, "must be a string");
                var str = v.GetString()!;
                if (str.Length > 512)
                    return (false, null, "is longer than 512 characters");
                return (true, str, null);
        }
    }

    private static bool HasOffset(string s)
        => s.EndsWith('Z') || s.EndsWith('z')
           || (s.Length > 6 && (s[^6] == '+' || s[^6] == '-') && s[^3] == ':');
}
