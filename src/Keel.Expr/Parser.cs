namespace Keel.Expr;

// ----------------------------------------------------------------- AST

internal abstract record Node;
internal sealed record LiteralNode(ExprValue Value) : Node;
internal sealed record RefNode(string Root, string? Name, string Member) : Node;
internal sealed record UnaryNode(string Op, Node Operand) : Node;
internal sealed record BinaryNode(string Op, Node Left, Node Right) : Node;
internal sealed record TernaryNode(Node Cond, Node IfTrue, Node IfFalse) : Node;
internal sealed record CallNode(string Name, IReadOnlyList<Node> Args) : Node;

// -------------------------------------------------------------- Parser

internal sealed class Parser
{
    private readonly List<Token> _t;
    private int _i;

    internal Parser(List<Token> tokens) => _t = tokens;

    private Token Cur => _t[_i];
    private bool IsPunct(string s) => Cur.Type == TokType.Punct && Cur.Text == s;
    private bool IsIdent(string s) => Cur.Type == TokType.Ident && Cur.Text == s;

    private void Expect(string punct)
    {
        if (!IsPunct(punct))
            throw new ExprCompileException($"Expected '{punct}' at position {Cur.Pos}, found '{Cur.Text}'.");
        _i++;
    }

    internal Node ParseAll()
    {
        var n = ParseExpr();
        if (Cur.Type != TokType.End)
            throw new ExprCompileException($"Unexpected trailing input '{Cur.Text}' at position {Cur.Pos}.");
        return n;
    }

    private Node ParseExpr() => ParseTernary();

    private Node ParseTernary()
    {
        var cond = ParseOr();
        if (!IsPunct("?")) return cond;
        _i++;
        var a = ParseExpr();
        Expect(":");
        var b = ParseExpr();
        return new TernaryNode(cond, a, b);
    }

    private Node ParseOr()
    {
        var left = ParseAnd();
        while (IsIdent("or")) { _i++; left = new BinaryNode("or", left, ParseAnd()); }
        return left;
    }

    private Node ParseAnd()
    {
        var left = ParseNot();
        while (IsIdent("and")) { _i++; left = new BinaryNode("and", left, ParseNot()); }
        return left;
    }

    private Node ParseNot()
    {
        if (IsIdent("not")) { _i++; return new UnaryNode("not", ParseNot()); }
        return ParseComparison();
    }

    private static readonly string[] CompareOps = ["==", "!=", "<", "<=", ">", ">="];

    private Node ParseComparison()
    {
        var left = ParseAdditive();
        if (Cur.Type != TokType.Punct || !CompareOps.Contains(Cur.Text)) return left;

        var op = Cur.Text;
        var pos = Cur.Pos;
        _i++;
        var right = ParseAdditive();

        // Non-associative on purpose. `a < b < c` reads as mathematics but
        // would evaluate as `(a < b) < c`, comparing a boolean to a number.
        // Rejecting it is better than being subtly wrong.
        if (Cur.Type == TokType.Punct && CompareOps.Contains(Cur.Text))
            throw new ExprCompileException(
                $"Comparison operators cannot be chained (position {pos}). " +
                $"Write 'a {op} b and b {Cur.Text} c' instead.");

        return new BinaryNode(op, left, right);
    }

    private Node ParseAdditive()
    {
        var left = ParseMultiplicative();
        while (IsPunct("+") || IsPunct("-"))
        {
            var op = Cur.Text; _i++;
            left = new BinaryNode(op, left, ParseMultiplicative());
        }
        return left;
    }

    private Node ParseMultiplicative()
    {
        var left = ParseUnary();
        while (IsPunct("*") || IsPunct("/") || IsPunct("%"))
        {
            var op = Cur.Text; _i++;
            left = new BinaryNode(op, left, ParseUnary());
        }
        return left;
    }

    private Node ParseUnary()
    {
        if (IsPunct("-")) { _i++; return new UnaryNode("-", ParseUnary()); }
        return ParsePrimary();
    }

    private Node ParsePrimary()
    {
        var tok = Cur;

        if (tok.Type == TokType.Number) { _i++; return new LiteralNode(ExprValue.Number(tok.Num)); }
        if (tok.Type == TokType.String) { _i++; return new LiteralNode(ExprValue.String(tok.Text)); }

        if (IsPunct("("))
        {
            _i++;
            var inner = ParseExpr();
            Expect(")");
            return inner;
        }

        if (tok.Type != TokType.Ident)
            throw new ExprCompileException($"Unexpected '{tok.Text}' at position {tok.Pos}.");

        switch (tok.Text)
        {
            case "true":  _i++; return new LiteralNode(ExprValue.Boolean(true));
            case "false": _i++; return new LiteralNode(ExprValue.Boolean(false));
            case "null":  _i++; return new LiteralNode(ExprValue.Null);
        }

        _i++;

        if (IsPunct("("))          // function call
        {
            _i++;
            var args = new List<Node>();
            if (!IsPunct(")"))
            {
                args.Add(ParseExpr());
                while (IsPunct(",")) { _i++; args.Add(ParseExpr()); }
            }
            Expect(")");
            return new CallNode(tok.Text, args);
        }

        return ParseReference(tok);
    }

    private Node ParseReference(Token root)
    {
        var parts = new List<string>();
        while (IsPunct("."))
        {
            _i++;
            if (Cur.Type != TokType.Ident)
                throw new ExprCompileException($"Expected a name after '.' at position {Cur.Pos}.");
            parts.Add(Cur.Text);
            _i++;
        }

        return root.Text switch
        {
            "p" when parts.Count == 1 => new RefNode("p", parts[0], "value"),
            "p" when parts.Count == 2 => new RefNode("p", parts[0], parts[1]),
            "p" => throw new ExprCompileException(
                       $"'p' takes a parameter code and an optional member (position {root.Pos})."),

            "asset" or "shift" or "entry" when parts.Count == 1
                => new RefNode(root.Text, null, parts[0]),

            "asset" or "shift" or "entry"
                => throw new ExprCompileException(
                       $"'{root.Text}' takes exactly one member (position {root.Pos})."),

            _ => throw new ExprCompileException(
                     $"Unknown identifier '{root.Text}' at position {root.Pos}.")
        };
    }
}
