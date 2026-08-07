using System.Text;
using System.Text.Json;

namespace Keel.Canonical;

/// <summary>
/// Keel Canonical Form (KCF) v1.
///
/// Normative specification: <c>spec/canonicalisation.md</c>.
/// Conformance fixture: <c>spec/canon-conformance.json</c>, which this
/// implementation and the PostgreSQL implementation (<c>keel.kcf()</c>) must
/// both pass byte-for-byte.
///
/// This is deliberately written without reference to how PostgreSQL renders
/// jsonb. If the two implementations were derived from one another the
/// offline verifier would prove nothing.
/// </summary>
public static class KeelCanonical
{
    public const int Version = 1;

    /// <summary>UTF-8 encoder that throws on lone surrogates rather than
    /// silently substituting U+FFFD. Corrupt input must fail loudly inside a
    /// mechanism whose purpose is proving data was not corrupted.</summary>
    private static readonly UTF8Encoding Utf8Strict = new(
        encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    /// <summary>Canonicalises a JSON document supplied as text.</summary>
    public static string Serialize(string json)
    {
        using var doc = JsonDocument.Parse(json, new JsonDocumentOptions
        {
            CommentHandling = JsonCommentHandling.Disallow,
            AllowTrailingCommas = false
        });
        return Serialize(doc.RootElement);
    }

    /// <summary>Canonicalises a parsed JSON value.</summary>
    public static string Serialize(JsonElement element)
    {
        var sb = new StringBuilder();
        Write(element, sb);
        return sb.ToString();
    }

    /// <summary>Canonical UTF-8 bytes. This is what gets hashed or signed.</summary>
    public static byte[] SerializeToUtf8(JsonElement element)
        => Utf8Strict.GetBytes(Serialize(element));

    public static byte[] SerializeToUtf8(string json)
        => Utf8Strict.GetBytes(Serialize(json));

    private static void Write(JsonElement e, StringBuilder sb)
    {
        switch (e.ValueKind)
        {
            case JsonValueKind.Null:
                sb.Append("null");
                break;

            case JsonValueKind.True:
                sb.Append("true");
                break;

            case JsonValueKind.False:
                sb.Append("false");
                break;

            case JsonValueKind.Number:
                // GetRawText() preserves the source digits. Parsing to double
                // or decimal here would silently truncate high-precision
                // process values -- the exact failure KCF exists to avoid.
                sb.Append(NormalizeNumber(e.GetRawText()));
                break;

            case JsonValueKind.String:
                WriteString(e.GetString()!, sb);
                break;

            case JsonValueKind.Array:
                sb.Append('[');
                var firstItem = true;
                foreach (var item in e.EnumerateArray())
                {
                    if (!firstItem) sb.Append(',');
                    firstItem = false;
                    Write(item, sb);          // order is preserved
                }
                sb.Append(']');
                break;

            case JsonValueKind.Object:
                WriteObject(e, sb);
                break;

            default:
                throw new InvalidOperationException($"KCF: unsupported JSON value kind {e.ValueKind}");
        }
    }

    private static void WriteObject(JsonElement e, StringBuilder sb)
    {
        // Sort by raw UTF-8 bytes, unsigned. Not by length, not by UTF-16 code
        // unit, not by any culture-aware comparison -- Ordinal on a .NET string
        // compares UTF-16 units, which disagrees with UTF-8 byte order for
        // astral-plane keys.
        var members = new List<(string Name, byte[] Utf8, JsonElement Value)>();
        foreach (var p in e.EnumerateObject())
            members.Add((p.Name, Utf8Strict.GetBytes(p.Name), p.Value));

        members.Sort(static (a, b) => CompareUtf8(a.Utf8, b.Utf8));

        for (var i = 1; i < members.Count; i++)
        {
            if (CompareUtf8(members[i - 1].Utf8, members[i].Utf8) == 0)
                throw new InvalidOperationException(
                    $"KCF: duplicate object key '{members[i].Name}'. Canonicalisation must not " +
                    "choose a winner; reject the input instead.");
        }

        sb.Append('{');
        for (var i = 0; i < members.Count; i++)
        {
            if (i > 0) sb.Append(',');
            WriteString(members[i].Name, sb);
            sb.Append(':');
            Write(members[i].Value, sb);
        }
        sb.Append('}');
    }

    private static int CompareUtf8(byte[] a, byte[] b)
    {
        var n = Math.Min(a.Length, b.Length);
        for (var i = 0; i < n; i++)
        {
            if (a[i] != b[i]) return a[i] < b[i] ? -1 : 1;
        }
        return a.Length.CompareTo(b.Length);
    }

    private static void WriteString(string s, StringBuilder sb)
    {
        sb.Append('"');
        foreach (var c in s)
        {
            switch (c)
            {
                case '"':  sb.Append("\\\""); break;
                case '\\': sb.Append("\\\\"); break;
                case '\b': sb.Append("\\b");  break;
                case '\t': sb.Append("\\t");  break;
                case '\n': sb.Append("\\n");  break;
                case '\f': sb.Append("\\f");  break;
                case '\r': sb.Append("\\r");  break;
                default:
                    if (c < 0x20)
                        sb.Append("\\u").Append(((int)c).ToString("x4"));
                    else
                        // Everything else literal: solidus, DEL, and all
                        // non-ASCII are NOT escaped.
                        sb.Append(c);
                    break;
            }
        }
        sb.Append('"');
    }

    /// <summary>
    /// Exact decimal normalisation, performed on the digit text. No binary
    /// floating point is involved at any point.
    /// </summary>
    internal static string NormalizeNumber(string raw)
    {
        var s = raw.Trim();
        if (s.Length == 0) throw new FormatException("KCF: empty number");

        var negative = false;
        var i = 0;
        if (s[i] == '+') i++;
        else if (s[i] == '-') { negative = true; i++; }

        var intPart = new StringBuilder();
        while (i < s.Length && char.IsAsciiDigit(s[i])) intPart.Append(s[i++]);

        var fracPart = new StringBuilder();
        if (i < s.Length && s[i] == '.')
        {
            i++;
            while (i < s.Length && char.IsAsciiDigit(s[i])) fracPart.Append(s[i++]);
        }

        var exponent = 0;
        if (i < s.Length && (s[i] == 'e' || s[i] == 'E'))
        {
            i++;
            var expNeg = false;
            if (i < s.Length && (s[i] == '+' || s[i] == '-')) { expNeg = s[i] == '-'; i++; }

            var expDigits = new StringBuilder();
            while (i < s.Length && char.IsAsciiDigit(s[i])) expDigits.Append(s[i++]);
            if (expDigits.Length == 0) throw new FormatException($"KCF: malformed exponent in '{raw}'");

            // Clamp: an exponent this large cannot be represented as plain
            // decimal in any sane amount of memory, and cannot arise from a
            // PostgreSQL numeric column.
            if (expDigits.Length > 6) throw new OverflowException($"KCF: exponent out of range in '{raw}'");
            exponent = int.Parse(expDigits.ToString());
            if (expNeg) exponent = -exponent;
        }

        if (i != s.Length) throw new FormatException($"KCF: malformed number '{raw}'");

        // digits, with the decimal point notionally after `pointPos` of them.
        var digits = intPart.ToString() + fracPart.ToString();
        var pointPos = intPart.Length + exponent;

        if (digits.Length == 0) throw new FormatException($"KCF: no digits in '{raw}'");

        // Zero has exactly one representation, and it is unsigned.
        if (digits.AsSpan().TrimStart('0').IsEmpty) return "0";

        string result;
        if (pointPos <= 0)
            result = "0." + new string('0', -pointPos) + digits;
        else if (pointPos >= digits.Length)
            result = digits + new string('0', pointPos - digits.Length);
        else
            result = digits[..pointPos] + "." + digits[pointPos..];

        if (result.Contains('.'))
        {
            result = result.TrimEnd('0');
            if (result.EndsWith('.')) result = result[..^1];
        }

        // Strip leading zeros from the integer part, keeping one.
        var dot = result.IndexOf('.');
        var head = dot < 0 ? result : result[..dot];
        var tail = dot < 0 ? "" : result[dot..];
        head = head.TrimStart('0');
        if (head.Length == 0) head = "0";
        result = head + tail;

        return negative ? "-" + result : result;
    }
}
