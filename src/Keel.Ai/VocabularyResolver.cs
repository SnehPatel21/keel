namespace Keel.Ai;

/// <summary>One vocabulary entry: a parameter or an asset, and its aliases.</summary>
public sealed record VocabularyEntry(
    string Code,
    string Name,
    IReadOnlyList<string> Synonyms,
    string? Unit = null,
    string? Type = null);

public sealed record Candidate(string Code, string Name, double Score, string MatchedOn);

/// <summary>
/// Turns plant vocabulary into codes.
///
/// In this domain the hard problem is not the join key, it is that the panel
/// operator says "MS pressure", the P&amp;ID says "steam header pressure", and
/// the tag is steam_pressure. So retrieval is over the parameter catalog --
/// codes, names, synonyms, units -- and not over the DDL.
///
/// This implementation is deliberately LEXICAL and deterministic: no
/// embeddings, no model, no network. Three reasons, in order of importance:
///
///   1. It can be scored. `evals/vocabulary.json` gives a published number
///      for the disambiguation layer that does not move when a model is
///      swapped, which is the only way to tell whether a change to the
///      *model* helped.
///   2. It is the floor. Any embedding layer has to beat this to justify a
///      vector store in every on-prem install, and until someone measures
///      that, the extra container is unearned.
///   3. It runs air-gapped with no GPU. A plant that cannot reach a model at
///      all still gets disambiguation.
///
/// It returns RANKED CANDIDATES, never a single answer. Picking silently
/// between "reactor 1 pressure" and "reactor 11 pressure" is how an
/// assistant reports the wrong vessel with complete confidence.
/// </summary>
public sealed class VocabularyResolver
{
    private readonly IReadOnlyList<VocabularyEntry> _entries;

    public VocabularyResolver(IReadOnlyList<VocabularyEntry> entries) => _entries = entries;

    /// <summary>Below this, a match is noise and is not offered at all.</summary>
    public const double MinimumScore = 0.30;

    public IReadOnlyList<Candidate> Resolve(string text, int max = 5)
    {
        var queryTokens = Tokenise(text);
        if (queryTokens.Count == 0) return [];

        var scored = new List<Candidate>();

        foreach (var e in _entries)
        {
            var best = 0.0;
            var matchedOn = "";

            void Consider(string field, string label, double weight)
            {
                var s = Score(queryTokens, Tokenise(field)) * weight;
                if (s > best) { best = s; matchedOn = label; }
            }

            // An exact code match is not a ranking question.
            if (string.Equals(e.Code, text.Trim(), StringComparison.OrdinalIgnoreCase))
            {
                scored.Add(new Candidate(e.Code, e.Name, 1.0, "code"));
                continue;
            }

            Consider(e.Code, "code", 1.00);
            Consider(e.Name, "name", 0.95);
            foreach (var syn in e.Synonyms) Consider(syn, "synonym", 0.95);
            if (e.Unit is not null) Consider(e.Unit, "unit", 0.40);
            if (e.Type is not null) Consider(e.Type, "type", 0.55);

            if (best >= MinimumScore)
                scored.Add(new Candidate(e.Code, e.Name, Math.Round(best, 4), matchedOn));
        }

        return scored
            .OrderByDescending(c => c.Score)
            .ThenBy(c => c.Code, StringComparer.Ordinal)   // stable, so evals are stable
            .Take(max)
            .ToList();
    }

    /// <summary>
    /// True when the top candidate is far enough ahead to act on without
    /// asking. The margin matters more than the score: two plausible
    /// candidates a hair apart is precisely when a human should choose.
    /// </summary>
    public bool IsUnambiguous(IReadOnlyList<Candidate> candidates, double margin = 0.15)
        => candidates.Count == 1
           || (candidates.Count > 1 && candidates[0].Score - candidates[1].Score >= margin);

    // -- scoring -----------------------------------------------------------

    private static double Score(List<string> query, List<string> target)
    {
        if (target.Count == 0) return 0;

        var matched = 0.0;
        foreach (var q in query)
        {
            var best = 0.0;
            foreach (var t in target)
            {
                if (t == q) { best = 1.0; break; }
                // A query token that prefixes a target token: "press" for
                // "pressure". Operators abbreviate constantly.
                if (t.StartsWith(q, StringComparison.Ordinal) && q.Length >= 3)
                    best = Math.Max(best, 0.85);
                else if (q.StartsWith(t, StringComparison.Ordinal) && t.Length >= 3)
                    best = Math.Max(best, 0.75);
            }
            matched += best;
        }

        // Coverage of the QUERY, penalised by how much of the target went
        // unused. Without the penalty, "pressure" matches a parameter called
        // "pressure differential across the economiser inlet filter" as well
        // as it matches "pressure".
        var queryCoverage  = matched / query.Count;
        var targetCoverage = Math.Min(1.0, matched / target.Count);
        return queryCoverage * (0.75 + 0.25 * targetCoverage);
    }

    private static List<string> Tokenise(string s)
    {
        var tokens = new List<string>();
        var current = new System.Text.StringBuilder();

        foreach (var ch in s)
        {
            if (char.IsLetterOrDigit(ch)) current.Append(char.ToLowerInvariant(ch));
            else if (current.Length > 0) { tokens.Add(current.ToString()); current.Clear(); }
        }
        if (current.Length > 0) tokens.Add(current.ToString());

        // Words that carry no discriminating power in a plant vocabulary.
        // "the pressure" and "pressure" must score identically.
        tokens.RemoveAll(t => t is "the" or "a" or "an" or "of" or "for" or "on" or "in"
                                or "at" or "to" or "is" or "was" or "what" or "s");
        return tokens;
    }
}
