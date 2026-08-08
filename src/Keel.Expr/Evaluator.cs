using System.Globalization;
using System.Text.RegularExpressions;

namespace Keel.Expr;

internal sealed class Evaluator(IExprContext ctx)
{
    /// <summary>Division scale. Fixed by the spec rather than left to the
    /// platform, because .NET decimal and Dart's decimal package differ at
    /// their native precision limits and "whatever the runtime does" is not a
    /// specification.</summary>
    private const int DivisionScale = 15;

    internal ExprValue Eval(Node n) => n switch
    {
        LiteralNode l  => l.Value,
        RefNode r      => EvalRef(r),
        UnaryNode u    => EvalUnary(u),
        BinaryNode b   => EvalBinary(b),
        TernaryNode t  => EvalTernary(t),
        CallNode c     => EvalCall(c),
        _ => throw new ExprEvaluationException($"Unhandled node {n.GetType().Name}.")
    };

    private ExprValue EvalRef(RefNode r) =>
        r.Root == "p" ? ctx.Parameter(r.Name!, r.Member) : ctx.Scalar(r.Root, r.Member);

    private ExprValue EvalTernary(TernaryNode t)
        => Eval(t.Cond).ToBooleanOrFalse() ? Eval(t.IfTrue) : Eval(t.IfFalse);

    private ExprValue EvalUnary(UnaryNode u)
    {
        var v = Eval(u.Operand);
        if (u.Op == "-")
            return v.IsNull ? ExprValue.Null : ExprValue.Number(-v.AsNumber);

        // not: three-valued. `not null` is null, not true.
        return v.IsNull ? ExprValue.Null : ExprValue.Boolean(!v.AsBoolean);
    }

    private ExprValue EvalBinary(BinaryNode b)
    {
        // and/or short-circuit, and must do so with SQL's three-valued rules:
        // `false and <anything>` is false even when the right side is null.
        if (b.Op is "and" or "or")
        {
            var l = Eval(b.Left);
            if (!l.IsNull)
            {
                var lb = l.AsBoolean;
                if (b.Op == "and" && !lb) return ExprValue.Boolean(false);
                if (b.Op == "or" && lb) return ExprValue.Boolean(true);
            }

            var r = Eval(b.Right);
            if (l.IsNull && r.IsNull) return ExprValue.Null;

            if (l.IsNull)
            {
                var rb = r.AsBoolean;
                if (b.Op == "and") return rb ? ExprValue.Null : ExprValue.Boolean(false);
                return rb ? ExprValue.Boolean(true) : ExprValue.Null;
            }
            return r.IsNull ? ExprValue.Null : ExprValue.Boolean(r.AsBoolean);
        }

        var a = Eval(b.Left);
        var c = Eval(b.Right);

        // Every other operator propagates null. Comparison with null yields
        // NULL, not false: "unknown" and "not equal" are different facts.
        if (a.IsNull || c.IsNull) return ExprValue.Null;

        switch (b.Op)
        {
            case "+":
                if (a.Kind == ExprKind.String || c.Kind == ExprKind.String)
                    return ExprValue.String(Concat(a) + Concat(c));
                return ExprValue.Number(a.AsNumber + c.AsNumber);

            case "-": return ExprValue.Number(a.AsNumber - c.AsNumber);
            case "*": return ExprValue.Number(a.AsNumber * c.AsNumber);

            case "/":
                if (c.AsNumber == 0m)
                    throw new ExprEvaluationException("Division by zero.");
                return ExprValue.Number(
                    Math.Round(a.AsNumber / c.AsNumber, DivisionScale, MidpointRounding.AwayFromZero));

            case "%":
                if (c.AsNumber == 0m)
                    throw new ExprEvaluationException("Division by zero.");
                return ExprValue.Number(a.AsNumber % c.AsNumber);

            case "==": return ExprValue.Boolean(a.Equals(c));
            case "!=": return ExprValue.Boolean(!a.Equals(c));

            case "<": case "<=": case ">": case ">=":
                var cmp = Compare(a, c);
                return ExprValue.Boolean(b.Op switch
                {
                    "<"  => cmp < 0,
                    "<=" => cmp <= 0,
                    ">"  => cmp > 0,
                    _    => cmp >= 0
                });
        }
        throw new ExprEvaluationException($"Unknown operator '{b.Op}'.");
    }

    private static string Concat(ExprValue v)
        => v.Kind == ExprKind.String ? v.AsString : v.Render();

    private static int Compare(ExprValue a, ExprValue b)
    {
        if (a.Kind != b.Kind)
            throw new ExprEvaluationException(
                $"Cannot compare {a.Kind.ToString().ToLowerInvariant()} with " +
                $"{b.Kind.ToString().ToLowerInvariant()}.");

        return a.Kind switch
        {
            ExprKind.Number => a.AsNumber.CompareTo(b.AsNumber),
            ExprKind.String => string.CompareOrdinal(a.AsString, b.AsString),
            _ => throw new ExprEvaluationException($"{a.Kind} values are not ordered.")
        };
    }

    // ------------------------------------------------------------ functions

    private ExprValue EvalCall(CallNode c)
    {
        var name = c.Name;

        // prior() takes a parameter reference, not a value, so its first
        // argument is not evaluated like the others.
        if (name == "prior")
        {
            if (c.Args.Count != 2)
                throw new ExprEvaluationException("prior(p.<code>, n) takes exactly 2 arguments.");
            if (c.Args[0] is not RefNode { Root: "p" } pr)
                throw new ExprEvaluationException("prior()'s first argument must be a parameter reference.");
            var back = Eval(c.Args[1]);
            if (back.IsNull) return ExprValue.Null;
            return ctx.Prior(pr.Name!, (int)back.AsNumber);
        }

        var a = c.Args.Select(Eval).ToArray();

        switch (name)
        {
            case "abs":   return Unary1(a, v => Math.Abs(v));
            case "floor": return Unary1(a, Math.Floor);
            case "ceil":  return Unary1(a, Math.Ceiling);

            case "round":
                if (a.Length is not (1 or 2))
                    throw new ExprEvaluationException("round(n) or round(n, places).");
                if (a[0].IsNull) return ExprValue.Null;
                var places = a.Length == 2 ? (a[1].IsNull ? 0 : (int)a[1].AsNumber) : 0;
                return ExprValue.Number(
                    Math.Round(a[0].AsNumber, places, MidpointRounding.AwayFromZero));

            case "min": return Aggregate(a, vals => vals.Min());
            case "max": return Aggregate(a, vals => vals.Max());
            case "sum": return Aggregate(a, vals => vals.Sum());
            case "avg": return Aggregate(a, vals => vals.Average());

            case "count":
                return ExprValue.Number(a.Count(v => !v.IsNull));

            case "coalesce":
                foreach (var v in a) if (!v.IsNull) return v;
                return ExprValue.Null;

            case "isBlank":
                Arity(a, 1, name);
                return ExprValue.Boolean(
                    a[0].IsNull || (a[0].Kind == ExprKind.String && a[0].AsString.Length == 0));

            case "contains":
                Arity(a, 2, name);
                if (a[0].IsNull || a[1].IsNull) return ExprValue.Null;
                return ExprValue.Boolean(a[0].AsString.Contains(a[1].AsString, StringComparison.Ordinal));

            case "matches":
                Arity(a, 2, name);
                if (a[0].IsNull || a[1].IsNull) return ExprValue.Null;
                return ExprValue.Boolean(MatchesAnchored(a[0].AsString, a[1].AsString));

            case "daysBetween":  return Between(a, name, span => span.TotalDays);
            case "hoursBetween": return Between(a, name, span => span.TotalHours);

            case "now":
                Arity(a, 0, name);
                return ExprValue.String(ctx.Now.ToUniversalTime()
                    .ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture));
        }

        throw new ExprEvaluationException($"Unknown function '{name}'.");
    }

    private static void Arity(ExprValue[] a, int n, string name)
    {
        if (a.Length != n)
            throw new ExprEvaluationException($"{name}() takes exactly {n} argument(s), got {a.Length}.");
    }

    private static ExprValue Unary1(ExprValue[] a, Func<decimal, decimal> f)
    {
        if (a.Length != 1) throw new ExprEvaluationException("Expected exactly 1 argument.");
        return a[0].IsNull ? ExprValue.Null : ExprValue.Number(f(a[0].AsNumber));
    }

    /// <summary>Nulls are skipped, not treated as zero. avg() of two readings
    /// where one was never taken is the one reading, not half of it.</summary>
    private static ExprValue Aggregate(ExprValue[] a, Func<List<decimal>, decimal> f)
    {
        var nums = a.Where(v => !v.IsNull).Select(v => v.AsNumber).ToList();
        return nums.Count == 0 ? ExprValue.Null : ExprValue.Number(f(nums));
    }

    private static ExprValue Between(ExprValue[] a, string name, Func<TimeSpan, double> pick)
    {
        Arity(a, 2, name);
        if (a[0].IsNull || a[1].IsNull) return ExprValue.Null;
        var from = ParseTimestamp(a[0].AsString, name);
        var to = ParseTimestamp(a[1].AsString, name);
        return ExprValue.Number(Math.Round((decimal)pick(to - from), DivisionScale,
                                           MidpointRounding.AwayFromZero));
    }

    private static DateTimeOffset ParseTimestamp(string s, string fn)
        => DateTimeOffset.TryParse(s, CultureInfo.InvariantCulture,
                                   DateTimeStyles.RoundtripKind, out var d)
            ? d
            : throw new ExprEvaluationException($"{fn}(): '{s}' is not an RFC 3339 timestamp.");

    private static bool MatchesAnchored(string input, string pattern)
    {
        // The pattern is restricted to a subset that cannot backtrack
        // exponentially (spec/keel-expr.md), validated here as well as at
        // compile time because a pattern can in principle be computed rather
        // than written as a literal.
        //
        // No timeout: a timeout is not a specification. It would make the
        // result depend on machine speed, and Dart's RegExp cannot express one
        // at all, so the two implementations would disagree by construction.
        PatternGuard.Validate(pattern);

        try
        {
            return Regex.IsMatch(input, "^(?:" + pattern + ")$", RegexOptions.CultureInvariant);
        }
        catch (ArgumentException ex)
        {
            throw new ExprEvaluationException($"matches(): invalid pattern '{pattern}': {ex.Message}");
        }
    }
}
