namespace Keel.Expr;

/// <summary>
/// A compiled KeelExpr. Compilation is where template authoring errors are
/// caught, so a template can be rejected at publish time rather than producing
/// a rule that silently never fires in a plant.
/// </summary>
public sealed class KeelExpression
{
    public const int Version = 1;

    private readonly Node _root;

    public string Source { get; }

    /// <summary>Parameter codes this expression reads. Used by template
    /// validation to prove every reference resolves, and by the form renderer
    /// to know what to re-evaluate when a value changes.</summary>
    public IReadOnlySet<string> ReferencedParameters { get; }

    /// <summary>
    /// True when the expression calls prior(), which needs a database read.
    /// A device must NOT quietly skip such a rule: the entry syncs as
    /// PENDING_SERVER_VALIDATION and is checked on arrival. A rule that
    /// silently does not run offline is worse than one that openly defers,
    /// because the operator believes they were checked.
    /// </summary>
    public bool RequiresServer { get; }

    private KeelExpression(string source, Node root, IReadOnlySet<string> refs, bool requiresServer)
        => (Source, _root, ReferencedParameters, RequiresServer) = (source, root, refs, requiresServer);

    /// <param name="knownParameterCodes">When supplied, an unknown parameter
    /// code is a compile error. Passing null skips that check, which is only
    /// appropriate for ad-hoc evaluation outside a template.</param>
    public static KeelExpression Compile(string source, ISet<string>? knownParameterCodes = null)
    {
        if (string.IsNullOrWhiteSpace(source))
            throw new ExprCompileException("Expression is empty.");

        var tokens = new Lexer(source).Tokenize();
        var root = new Parser(tokens).ParseAll();

        var refs = new HashSet<string>(StringComparer.Ordinal);
        var requiresServer = false;
        Walk(root, refs, ref requiresServer);

        if (knownParameterCodes is not null)
        {
            var unknown = refs.Where(r => !knownParameterCodes.Contains(r)).OrderBy(r => r).ToList();
            if (unknown.Count > 0)
                throw new ExprCompileException(
                    $"Unknown parameter code(s): {string.Join(", ", unknown)}. " +
                    "A typo here would produce a rule that never fires, so it is rejected at compile time.");
        }

        return new KeelExpression(source, root, refs, requiresServer);
    }

    private static void Walk(Node n, HashSet<string> refs, ref bool requiresServer)
    {
        switch (n)
        {
            case RefNode { Root: "p" } r:
                refs.Add(r.Name!);
                ValidateMember(r.Member);
                break;

            case RefNode r:
                ValidateScalar(r.Root, r.Member);
                break;

            case UnaryNode u:
                Walk(u.Operand, refs, ref requiresServer);
                break;

            case BinaryNode b:
                Walk(b.Left, refs, ref requiresServer);
                Walk(b.Right, refs, ref requiresServer);
                break;

            case TernaryNode t:
                Walk(t.Cond, refs, ref requiresServer);
                Walk(t.IfTrue, refs, ref requiresServer);
                Walk(t.IfFalse, refs, ref requiresServer);
                break;

            case CallNode c:
                if (!KnownFunctions.Contains(c.Name))
                    throw new ExprCompileException($"Unknown function '{c.Name}'.");
                if (c.Name == "prior") requiresServer = true;

                // Validate a literal matches() pattern now, so an unsafe
                // pattern is caught when the template is authored rather than
                // when an operator is halfway through a round.
                if (c.Name == "matches" && c.Args.Count == 2 &&
                    c.Args[1] is LiteralNode { Value.Kind: ExprKind.String } lit)
                {
                    PatternGuard.Validate(lit.Value.AsString);
                }

                foreach (var arg in c.Args) Walk(arg, refs, ref requiresServer);
                break;
        }
    }

    private static readonly HashSet<string> KnownFunctions = new(StringComparer.Ordinal)
    {
        "abs", "floor", "ceil", "round", "min", "max", "sum", "avg", "count",
        "coalesce", "isBlank", "contains", "matches", "daysBetween", "hoursBetween",
        "prior", "now"
    };

    private static readonly HashSet<string> ParameterMembers = new(StringComparer.Ordinal)
        { "value", "breach_level", "isBlank" };

    private static void ValidateMember(string m)
    {
        if (!ParameterMembers.Contains(m))
            throw new ExprCompileException(
                $"Unknown parameter member '{m}'. Valid members: {string.Join(", ", ParameterMembers.Order())}.");
    }

    private static void ValidateScalar(string root, string member)
    {
        var valid = root switch
        {
            "asset" => new[] { "code", "type", "criticality" },
            "shift" => ["code"],
            "entry" => ["observed_at"],
            _ => throw new ExprCompileException($"Unknown reference root '{root}'.")
        };
        if (!valid.Contains(member))
            throw new ExprCompileException(
                $"Unknown member '{root}.{member}'. Valid: {string.Join(", ", valid.Select(v => root + "." + v))}.");
    }

    public ExprValue Evaluate(IExprContext context) => new Evaluator(context).Eval(_root);

    /// <summary>Evaluates as a condition, coercing null to false. This is the
    /// entry point for visible_when, required_when and exception rules.</summary>
    public bool EvaluateCondition(IExprContext context) => Evaluate(context).ToBooleanOrFalse();

    public override string ToString() => Source;
}
