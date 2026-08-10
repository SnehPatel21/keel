using System.Text.RegularExpressions;
using Keel.Ai;
using Xunit;

namespace Keel.AiTests;

/// <summary>
/// The catalog lives in C# and the queries live in SQL, and nothing but a
/// test keeps them in step.
///
/// A tool a model can select and the server cannot run is worse than a
/// missing tool: the model picks it, fills its arguments correctly, and the
/// request dies at the last moment for no reason the operator can see.
///
/// Checked from both sides. `db/tests/0017` asserts every name in
/// `keel.ai_implemented_tools()` executes; this asserts that list and the
/// catalog are the same set. Either alone would let one side grow.
/// </summary>
public class CatalogImplementationTests
{
    private static string MigrationText()
    {
        var dir = AppContext.BaseDirectory;
        while (dir is not null &&
               !File.Exists(Path.Combine(dir, "db", "migrations", "0028_ai_tool_queries.sql")))
        {
            dir = Path.GetDirectoryName(dir);
        }

        if (dir is null)
            throw new InvalidOperationException(
                "Could not locate db/migrations/0028_ai_tool_queries.sql.");

        return File.ReadAllText(Path.Combine(dir, "db", "migrations", "0028_ai_tool_queries.sql"));
    }

    /// <summary>
    /// Reads the list out of keel.ai_implemented_tools() rather than the
    /// dispatcher's branches. The function is the declaration; the branches
    /// are how it is met, and db/tests/0017 is what proves they meet it.
    /// </summary>
    private static HashSet<string> ImplementedTools()
    {
        var sql = MigrationText();

        var start = sql.IndexOf("create or replace function keel.ai_implemented_tools()",
                                StringComparison.Ordinal);
        Assert.True(start >= 0, "keel.ai_implemented_tools() is missing from 0028.");

        var arrayStart = sql.IndexOf("array[", start, StringComparison.Ordinal);
        var arrayEnd = sql.IndexOf("])", arrayStart, StringComparison.Ordinal);
        Assert.True(arrayStart >= 0 && arrayEnd > arrayStart,
            "keel.ai_implemented_tools() does not contain a readable array literal.");

        var body = sql[(arrayStart + "array[".Length)..arrayEnd];

        return Regex.Matches(body, @"'([a-z0-9_]+)'")
                    .Select(m => m.Groups[1].Value)
                    .ToHashSet(StringComparer.Ordinal);
    }

    [Fact]
    public void EveryCatalogToolHasAQueryBehindIt()
    {
        var implemented = ImplementedTools();
        var missing = ToolCatalog.All
            .Select(t => t.Name)
            .Where(n => !implemented.Contains(n))
            .OrderBy(n => n, StringComparer.Ordinal)
            .ToList();

        Assert.True(missing.Count == 0,
            "These tools are in the catalog and a model can select them, but no query " +
            "implements them. The request would fail at the last moment for no reason " +
            "the operator can see:\n  " + string.Join("\n  ", missing));
    }

    [Fact]
    public void EveryImplementedQueryIsReachableFromTheCatalog()
    {
        var catalog = ToolCatalog.All.Select(t => t.Name).ToHashSet(StringComparer.Ordinal);
        var orphaned = ImplementedTools()
            .Where(n => !catalog.Contains(n))
            .OrderBy(n => n, StringComparer.Ordinal)
            .ToList();

        // Not merely untidy: a query no tool exposes is a query nobody
        // validates arguments for, and the day someone wires it up they will
        // assume it was covered because it was written alongside ones that
        // were.
        Assert.True(orphaned.Count == 0,
            "These queries exist but no catalog tool reaches them:\n  " +
            string.Join("\n  ", orphaned));
    }

    [Fact]
    public void TheDispatcherRefusesAnUnknownToolRatherThanReturningNothing()
    {
        var sql = MigrationText();

        // The `else` of the dispatcher must raise. Returning an empty
        // envelope would let a typo look like "no results", which is the
        // single most misleading answer this system could give.
        Assert.Contains("raise exception 'No query is implemented for tool %'", sql,
            StringComparison.Ordinal);
    }

    [Fact]
    public void NoQueryTakesATenantArgument()
    {
        var sql = MigrationText();

        // Every query relies on RLS and the session tenant. A query reading
        // a tenant out of p_args would be one a model could point elsewhere.
        Assert.DoesNotContain("p_args ->> 'tenant", sql, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("p_tenant", sql, StringComparison.OrdinalIgnoreCase);
    }
}
