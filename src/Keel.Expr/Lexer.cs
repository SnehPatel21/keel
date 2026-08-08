using System.Globalization;
using System.Text;

namespace Keel.Expr;

internal enum TokType
{
    Number, String, Ident, Punct, End
}

internal readonly record struct Token(TokType Type, string Text, int Pos, decimal Num = 0);

internal sealed class Lexer
{
    private readonly string _src;
    private int _i;

    internal Lexer(string src) => _src = src;

    internal List<Token> Tokenize()
    {
        var tokens = new List<Token>();
        while (true)
        {
            SkipWhitespace();
            if (_i >= _src.Length) { tokens.Add(new Token(TokType.End, "", _i)); return tokens; }

            var start = _i;
            var c = _src[_i];

            if (char.IsAsciiDigit(c) || (c == '.' && _i + 1 < _src.Length && char.IsAsciiDigit(_src[_i + 1])))
            {
                tokens.Add(ReadNumber(start));
            }
            else if (c is '\'' or '"')
            {
                tokens.Add(ReadString(start));
            }
            else if (char.IsLetter(c) || c == '_')
            {
                while (_i < _src.Length && (char.IsLetterOrDigit(_src[_i]) || _src[_i] == '_')) _i++;
                tokens.Add(new Token(TokType.Ident, _src[start.._i], start));
            }
            else
            {
                tokens.Add(ReadPunct(start));
            }
        }
    }

    private void SkipWhitespace()
    {
        while (_i < _src.Length && char.IsWhiteSpace(_src[_i])) _i++;
    }

    private Token ReadNumber(int start)
    {
        while (_i < _src.Length && char.IsAsciiDigit(_src[_i])) _i++;
        if (_i < _src.Length && _src[_i] == '.')
        {
            _i++;
            while (_i < _src.Length && char.IsAsciiDigit(_src[_i])) _i++;
        }
        var text = _src[start.._i];
        // No exponent syntax: it invites a float mental model, and every value
        // this language sees is a plant reading, not a physics constant.
        if (_i < _src.Length && (_src[_i] is 'e' or 'E'))
            throw new ExprCompileException($"Exponent notation is not supported (position {start}).");
        if (!decimal.TryParse(text, NumberStyles.Number, CultureInfo.InvariantCulture, out var d))
            throw new ExprCompileException($"Number '{text}' is out of range at position {start}.");
        return new Token(TokType.Number, text, start, d);
    }

    private Token ReadString(int start)
    {
        var quote = _src[_i++];
        var sb = new StringBuilder();
        while (true)
        {
            if (_i >= _src.Length)
                throw new ExprCompileException($"Unterminated string starting at position {start}.");
            var c = _src[_i++];
            if (c == quote) break;
            if (c != '\\') { sb.Append(c); continue; }

            if (_i >= _src.Length)
                throw new ExprCompileException($"Unterminated escape at position {_i}.");
            var e = _src[_i++];
            sb.Append(e switch
            {
                '\\' => '\\', '\'' => '\'', '"' => '"',
                'n' => '\n', 't' => '\t', 'r' => '\r',
                _ => throw new ExprCompileException($"Unknown escape '\\{e}' at position {_i - 1}.")
            });
        }
        return new Token(TokType.String, sb.ToString(), start);
    }

    private Token ReadPunct(int start)
    {
        // Two-character operators first, so '<=' never lexes as '<' then '='.
        if (_i + 1 < _src.Length)
        {
            var two = _src.Substring(_i, 2);
            if (two is "==" or "!=" or "<=" or ">=")
            {
                _i += 2;
                return new Token(TokType.Punct, two, start);
            }
        }

        var c = _src[_i];
        if ("+-*/%<>?:(),.".Contains(c))
        {
            _i++;
            return new Token(TokType.Punct, c.ToString(), start);
        }

        // '=' alone is the classic slip. Say so rather than "unexpected character".
        if (c == '=')
            throw new ExprCompileException(
                $"'=' is not an operator at position {start}; use '==' for comparison.");

        throw new ExprCompileException($"Unexpected character '{c}' at position {start}.");
    }
}
