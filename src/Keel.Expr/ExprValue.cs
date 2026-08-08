using System.Globalization;

namespace Keel.Expr;

public enum ExprKind { Null, Number, String, Boolean }

/// <summary>
/// A KeelExpr value. Numbers are <see cref="decimal"/> — base-10 and exact.
/// Never <c>double</c>: process values come from PostgreSQL <c>numeric</c>, and
/// 0.1 + 0.2 must be 0.3.
/// </summary>
public readonly struct ExprValue : IEquatable<ExprValue>
{
    public ExprKind Kind { get; }
    private readonly decimal _num;
    private readonly string? _str;
    private readonly bool _bool;

    private ExprValue(ExprKind kind, decimal num, string? str, bool b)
        => (Kind, _num, _str, _bool) = (kind, num, str, b);

    public static readonly ExprValue Null = new(ExprKind.Null, 0, null, false);
    public static ExprValue Number(decimal d) => new(ExprKind.Number, d, null, false);
    public static ExprValue String(string s)  => new(ExprKind.String, 0, s, false);
    public static ExprValue Boolean(bool b)   => new(ExprKind.Boolean, 0, null, b);

    public bool IsNull => Kind == ExprKind.Null;

    public decimal AsNumber => Kind == ExprKind.Number
        ? _num : throw new ExprEvaluationException($"Expected a number, got {Kind.ToString().ToLowerInvariant()}.");

    public string AsString => Kind == ExprKind.String
        ? _str! : throw new ExprEvaluationException($"Expected a string, got {Kind.ToString().ToLowerInvariant()}.");

    public bool AsBoolean => Kind == ExprKind.Boolean
        ? _bool : throw new ExprEvaluationException($"Expected a boolean, got {Kind.ToString().ToLowerInvariant()}.");

    /// <summary>
    /// Coercion to boolean where one is required (visible_when, required_when,
    /// exception rules). Null becomes FALSE — see spec/keel-expr.md: a rule
    /// that cannot yet be evaluated must not block an operator from submitting.
    /// </summary>
    public bool ToBooleanOrFalse() => Kind switch
    {
        ExprKind.Boolean => _bool,
        ExprKind.Null    => false,
        _ => throw new ExprEvaluationException(
                 $"Expected a boolean condition, got {Kind.ToString().ToLowerInvariant()}.")
    };

    /// <summary>
    /// Canonical rendering, used by the conformance fixture. Numbers follow the
    /// KCF rules (exact decimal, no exponent, no trailing zeros) so that a
    /// result is comparable across implementations as a plain string.
    /// </summary>
    public string Render() => Kind switch
    {
        ExprKind.Null    => "null",
        ExprKind.Boolean => _bool ? "true" : "false",
        ExprKind.String  => _str!,
        ExprKind.Number  => RenderNumber(_num),
        _ => throw new InvalidOperationException()
    };

    internal static string RenderNumber(decimal d)
    {
        var s = d.ToString(CultureInfo.InvariantCulture);
        if (s.Contains('.'))
        {
            s = s.TrimEnd('0');
            if (s.EndsWith('.')) s = s[..^1];
        }
        if (s is "-0") s = "0";
        return s.Length == 0 ? "0" : s;
    }

    public bool Equals(ExprValue other) => Kind == other.Kind && Kind switch
    {
        ExprKind.Null    => true,
        ExprKind.Number  => _num == other._num,
        ExprKind.String  => _str == other._str,
        ExprKind.Boolean => _bool == other._bool,
        _ => false
    };

    public override bool Equals(object? o) => o is ExprValue v && Equals(v);
    public override int GetHashCode() => HashCode.Combine(Kind, _num, _str, _bool);
    public override string ToString() => $"{Kind}:{Render()}";
}

public class ExprCompileException(string message) : Exception(message);
public class ExprEvaluationException(string message) : Exception(message);
