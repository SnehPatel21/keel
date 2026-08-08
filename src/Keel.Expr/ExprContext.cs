namespace Keel.Expr;

/// <summary>
/// Everything an expression can read. Deliberately narrow: the language has no
/// I/O, so this interface is the complete boundary between an expression and
/// the outside world.
/// </summary>
public interface IExprContext
{
    /// <param name="member">value | breach_level | isBlank</param>
    ExprValue Parameter(string code, string member);

    /// <param name="root">asset | shift | entry</param>
    ExprValue Scalar(string root, string member);

    /// <summary>
    /// The n-th previous recorded value for this parameter and asset.
    /// Requires a database read, which is why any expression calling it is
    /// marked RequiresServer at compile time.
    /// </summary>
    ExprValue Prior(string code, int n);

    /// <summary>Server-supplied clock. Not DateTimeOffset.UtcNow: an
    /// expression must evaluate identically on the server and on a device
    /// whose clock has drifted.</summary>
    DateTimeOffset Now { get; }
}

/// <summary>
/// Context used on a device for an expression that turned out to need the
/// server. Reaching <see cref="Prior"/> here is a bug in the caller, not a
/// condition to be papered over with null.
/// </summary>
public sealed class ServerOnlyUnavailable(IExprContext inner) : IExprContext
{
    public ExprValue Parameter(string code, string member) => inner.Parameter(code, member);
    public ExprValue Scalar(string root, string member) => inner.Scalar(root, member);
    public DateTimeOffset Now => inner.Now;

    public ExprValue Prior(string code, int n) => throw new ExprEvaluationException(
        $"prior({code}, {n}) requires the server. This expression should have been " +
        "deferred as PENDING_SERVER_VALIDATION rather than evaluated here.");
}
