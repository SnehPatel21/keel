namespace Keel.Expr;

/// <summary>
/// Validates a <c>matches()</c> pattern against the safe subset defined in
/// spec/keel-expr.md.
///
/// This replaces an evaluation timeout. A timeout is not a specification: two
/// conforming implementations would return different answers for the same
/// input depending on machine speed, and Dart's RegExp cannot express one at
/// all, so relying on it guaranteed the implementations would disagree.
/// Restricting the grammar makes matching linear, deterministic and identical
/// everywhere — and moves the failure to template approval, where a human can
/// act on it.
/// </summary>
public static class PatternGuard
{
    public const int MaxLength = 512;

    private const string EscapableChars = @".*+?[]()|\^$-dDwWsS";

    /// <summary>Throws <see cref="ExprCompileException"/> if the pattern is
    /// outside the safe subset.</summary>
    public static void Validate(string pattern)
    {
        if (pattern.Length > MaxLength)
            throw new ExprCompileException(
                $"matches(): pattern exceeds {MaxLength} characters.");

        var p = new PatternParser(pattern);
        p.ParseAlternation(depth: 0);
        p.ExpectEnd();
    }

    public static bool IsValid(string pattern)
    {
        try { Validate(pattern); return true; }
        catch (ExprCompileException) { return false; }
    }

    /// <summary>
    /// Recursive-descent parser over the permitted grammar. Its only outputs
    /// are "accepted" or a precise rejection: it does not build a tree,
    /// because matching itself is still delegated to the platform regex once
    /// the shape is known to be safe.
    /// </summary>
    private sealed class PatternParser(string s)
    {
        private int _i;

        private bool Eof => _i >= s.Length;
        private char Cur => s[_i];

        private Exception Fail(string why)
            => new ExprCompileException($"matches(): {why} at position {_i} in '{s}'.");

        internal void ExpectEnd()
        {
            if (!Eof) throw Fail($"unexpected '{Cur}'");
        }

        /// <returns>true when this branch contains a quantifier or alternation,
        /// which is what makes it unsafe to quantify as a group.</returns>
        internal bool ParseAlternation(int depth)
        {
            if (depth > 20) throw Fail("nesting is too deep");

            var risky = ParseConcat(depth);
            var alternated = false;

            while (!Eof && Cur == '|')
            {
                alternated = true;
                _i++;
                risky |= ParseConcat(depth);
            }

            return risky || alternated;
        }

        private bool ParseConcat(int depth)
        {
            var risky = false;
            while (!Eof && Cur != '|' && Cur != ')')
            {
                risky |= ParseRepeat(depth);
            }
            return risky;
        }

        private bool ParseRepeat(int depth)
        {
            var atomRisky = ParseAtom(depth);

            if (Eof) return atomRisky;

            if (Cur == '{')
                throw Fail("{n,m} repetition is not permitted");

            if (Cur is '*' or '+' or '?')
            {
                // THE RULE: a quantifier may not be applied to a group that
                // contains a quantifier or an alternation. (a+)+ and (a|aa)+
                // are the classic exponential-backtracking shapes.
                if (atomRisky)
                    throw Fail(
                        "a quantifier may not be applied to a group containing a " +
                        "quantifier or an alternation (this is the shape that " +
                        "backtracks exponentially); rewrite it, e.g. (abc|def)+ " +
                        "as (abc)+|(def)+");

                _i++;

                if (!Eof && Cur is '*' or '+' or '?')
                    throw Fail("stacked quantifiers are not permitted");

                return true; // this branch now contains a quantifier
            }

            return atomRisky;
        }

        /// <returns>true when the atom is a group whose body is risky.</returns>
        private bool ParseAtom(int depth)
        {
            if (Eof) throw Fail("unexpected end of pattern");

            switch (Cur)
            {
                case '(':
                    _i++;
                    // Reject (?: (?= (?! (?<  and every other inline construct.
                    if (!Eof && Cur == '?')
                        throw Fail("group modifiers such as (?:, (?=, (?! are not permitted");
                    var inner = ParseAlternation(depth + 1);
                    if (Eof || Cur != ')') throw Fail("unterminated group");
                    _i++;
                    return inner;

                case ')':
                    throw Fail("unmatched ')'");

                case '[':
                    ParseClass();
                    return false;

                case '.':
                case '^':
                case '$':
                    _i++;
                    return false;

                case '*':
                case '+':
                case '?':
                    throw Fail($"'{Cur}' has nothing to repeat");

                case '\\':
                    _i++;
                    if (Eof) throw Fail("pattern ends with a backslash");
                    if (!EscapableChars.Contains(Cur))
                        throw Fail($"'\\{Cur}' is not a permitted escape");
                    _i++;
                    return false;

                default:
                    _i++;
                    return false;
            }
        }

        private void ParseClass()
        {
            _i++; // [
            if (!Eof && Cur == '^') _i++;

            var items = 0;
            while (true)
            {
                if (Eof) throw Fail("unterminated character class");
                if (Cur == ']')
                {
                    if (items == 0) throw Fail("empty character class");
                    _i++;
                    return;
                }
                if (Cur == '[')
                    throw Fail("nested character classes are not permitted");

                if (Cur == '\\')
                {
                    _i++;
                    if (Eof) throw Fail("character class ends with a backslash");
                    if (!EscapableChars.Contains(Cur))
                        throw Fail($"'\\{Cur}' is not a permitted escape");
                }
                _i++;
                items++;

                // A range: the '-' is literal when it is the last character.
                if (!Eof && Cur == '-' && _i + 1 < s.Length && s[_i + 1] != ']')
                {
                    _i++;
                    if (Cur == '\\')
                    {
                        _i++;
                        if (Eof) throw Fail("character class ends with a backslash");
                    }
                    _i++;
                }
            }
        }
    }
}
