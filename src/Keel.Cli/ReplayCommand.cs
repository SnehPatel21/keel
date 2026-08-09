using System.Globalization;
using Npgsql;

namespace Keel.Cli;

/// <summary>
/// `keel replay` — what a proposed limit change would have cost, measured
/// against what actually happened.
///
/// The output is shaped for the argument it is meant to settle. A process
/// engineer wants the limit tighter; a shift manager will have to write the
/// deviations. "47 more breaches" does not settle that. "31 of them on
/// BLR-02 between 02:00 and 06:00" does, because now both of them are
/// looking at the same night shift.
/// </summary>
internal static class ReplayCommand
{
    internal static async Task<int> RunAsync(
        NpgsqlConnection conn, NpgsqlTransaction tx,
        string parameterCode, DateTimeOffset from, DateTimeOffset to,
        Dictionary<string, decimal?> proposed, string? assetCode)
    {
        // ---- the headline ------------------------------------------------
        await using (var cmd = new NpgsqlCommand("""
            select readings,
                   current_none, current_alert, current_action, current_spec,
                   proposed_none, proposed_alert, proposed_action, proposed_spec,
                   newly_breaching, no_longer_breaching
              from keel.replay_limits(@code, @from, @to, @lsl, @usl,
                                      @alo, @ahi, @llo, @lhi, @asset)
             where scope_kind = 'TOTAL';
            """, conn, tx))
        {
            Bind(cmd, parameterCode, from, to, proposed, assetCode);
            await using var r = await cmd.ExecuteReaderAsync();

            if (!await r.ReadAsync())
            {
                Console.WriteLine($"No readings of {parameterCode} in that window.");
                Console.WriteLine("A replay over no data is not a measurement, so there is");
                Console.WriteLine("nothing to report. Widen the window or check the code.");
                return 0;
            }

            var readings = r.GetInt64(0);
            var cur = (None: r.GetInt64(1), Alert: r.GetInt64(2),
                       Action: r.GetInt64(3), Spec: r.GetInt64(4));
            var pro = (None: r.GetInt64(5), Alert: r.GetInt64(6),
                       Action: r.GetInt64(7), Spec: r.GetInt64(8));
            var newly = r.GetInt64(9);
            var dropped = r.GetInt64(10);

            Console.WriteLine();
            Console.WriteLine($"Limit replay: {parameterCode}");
            Console.WriteLine($"  window   {from:yyyy-MM-dd HH:mm zzz} .. {to:yyyy-MM-dd HH:mm zzz}");
            Console.WriteLine($"  readings {readings:N0}" +
                              (assetCode is null ? "" : $"   asset {assetCode}"));
            Console.WriteLine($"  proposal {Describe(proposed)}");
            Console.WriteLine();
            Console.WriteLine("                  current   proposed     delta");
            Row("ALERT",  cur.Alert,  pro.Alert);
            Row("ACTION", cur.Action, pro.Action);
            Row("SPEC",   cur.Spec,   pro.Spec);
            Console.WriteLine();

            if (newly > 0)
                Console.WriteLine($"  {newly:N0} reading(s) that are within limits today would breach.");
            if (dropped > 0)
                Console.WriteLine($"  {dropped:N0} reading(s) that breach today would stop being flagged.");
            if (newly == 0 && dropped == 0)
                Console.WriteLine("  No reading changes from breaching to not, or back.");

            // The consequences, which is what the disagreement is about.
            var extraSpec = pro.Spec - cur.Spec;
            var extraAction = pro.Action - cur.Action;
            Console.WriteLine();
            Console.WriteLine($"  Deviation records:      {extraSpec:+#;-#;0}" +
                              "   (one per SPEC breach)");
            Console.WriteLine($"  Documented responses:   {extraAction:+#;-#;0}" +
                              "   (one per ACTION breach)");
        }

        // ---- where it lands ----------------------------------------------
        await PrintBreakdownAsync(conn, tx, "ASSET", "By asset",
            parameterCode, from, to, proposed, assetCode);
        await PrintBreakdownAsync(conn, tx, "SHIFT", "By shift",
            parameterCode, from, to, proposed, assetCode);
        await PrintBreakdownAsync(conn, tx, "HOUR_OF_DAY", "By hour of day (local)",
            parameterCode, from, to, proposed, assetCode);

        Console.WriteLine();
        Console.WriteLine("Both sides are recomputed from the recorded values: the baseline");
        Console.WriteLine("under today's limits, the proposal under the proposed ones. The");
        Console.WriteLine("classification stored on each reading is left alone — it is the");
        Console.WriteLine("record of how that reading was judged at the time.");
        return 0;
    }

    private static void Row(string label, long current, long proposed)
    {
        var delta = proposed - current;
        Console.WriteLine($"  {label,-14} {current,8:N0}  {proposed,9:N0}  {delta,+9:+#;-#;0}");
    }

    private static async Task PrintBreakdownAsync(
        NpgsqlConnection conn, NpgsqlTransaction tx, string scopeKind, string heading,
        string parameterCode, DateTimeOffset from, DateTimeOffset to,
        Dictionary<string, decimal?> proposed, string? assetCode)
    {
        await using var cmd = new NpgsqlCommand("""
            select scope_label, readings,
                   current_alert + current_action + current_spec    as cur_breach,
                   proposed_alert + proposed_action + proposed_spec as pro_breach,
                   current_action, proposed_action
              from keel.replay_limits(@code, @from, @to, @lsl, @usl,
                                      @alo, @ahi, @llo, @lhi, @asset)
             where scope_kind = @kind
               and (proposed_action <> current_action
                 or proposed_alert  <> current_alert
                 or proposed_spec   <> current_spec)
             order by (proposed_action - current_action) desc, scope_key
             limit 10;
            """, conn, tx);

        Bind(cmd, parameterCode, from, to, proposed, assetCode);
        cmd.Parameters.AddWithValue("kind", scopeKind);

        var rows = new List<(string Label, long Readings, long Cur, long Pro,
                             long CurAct, long ProAct)>();
        await using (var r = await cmd.ExecuteReaderAsync())
            while (await r.ReadAsync())
                rows.Add((r.GetString(0), r.GetInt64(1), r.GetInt64(2), r.GetInt64(3),
                          r.GetInt64(4), r.GetInt64(5)));

        // Only worth printing where something actually changes. A breakdown
        // full of zeroes buries the two lines that matter.
        if (rows.Count == 0) return;

        Console.WriteLine();
        Console.WriteLine($"  {heading}");
        foreach (var row in rows)
            Console.WriteLine($"    {row.Label,-28} {row.Readings,6:N0} " +
                              $"{(row.Readings == 1 ? "reading " : "readings")}   " +
                              $"ACTION {row.CurAct} -> {row.ProAct}");
    }

    private static void Bind(NpgsqlCommand cmd, string code,
        DateTimeOffset from, DateTimeOffset to,
        Dictionary<string, decimal?> proposed, string? assetCode)
    {
        cmd.Parameters.AddWithValue("code", code);
        cmd.Parameters.AddWithValue("from", from.UtcDateTime);
        cmd.Parameters.AddWithValue("to", to.UtcDateTime);
        foreach (var key in new[] { "lsl", "usl", "alo", "ahi", "llo", "lhi" })
            cmd.Parameters.AddWithValue(key,
                proposed.TryGetValue(key, out var v) && v is { } d ? d : DBNull.Value);
        cmd.Parameters.AddWithValue("asset", (object?)assetCode ?? DBNull.Value);
    }

    private static string Describe(Dictionary<string, decimal?> proposed)
    {
        var names = new Dictionary<string, string>
        {
            ["lsl"] = "lsl", ["usl"] = "usl",
            ["alo"] = "actionLo", ["ahi"] = "actionHi",
            ["llo"] = "alertLo",  ["lhi"] = "alertHi",
        };
        var parts = proposed.Where(kv => kv.Value is not null)
            .Select(kv => $"{names[kv.Key]} = " +
                          kv.Value!.Value.ToString(CultureInfo.InvariantCulture));
        var s = string.Join(", ", parts);
        return s.Length == 0 ? "(nothing — this is a no-op)" : s;
    }

    /// <summary>Parses --set actionHi=10.2 --set alertHi=9.5 into the six slots.</summary>
    internal static Dictionary<string, decimal?> ParseSets(IEnumerable<string> sets)
    {
        var slots = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
        {
            ["lsl"] = "lsl", ["usl"] = "usl",
            ["actionlo"] = "alo", ["actionhi"] = "ahi",
            ["alertlo"] = "llo",  ["alerthi"] = "lhi",
        };

        var result = new Dictionary<string, decimal?>();
        foreach (var s in sets)
        {
            var eq = s.IndexOf('=');
            if (eq <= 0)
                throw new ArgumentException($"--set expects name=value, got '{s}'.");

            var name = s[..eq].Trim();
            var value = s[(eq + 1)..].Trim();

            if (!slots.TryGetValue(name, out var slot))
                throw new ArgumentException(
                    $"'{name}' is not a limit. One of: lsl, usl, actionLo, actionHi, " +
                    "alertLo, alertHi.");

            if (!decimal.TryParse(value, NumberStyles.Number, CultureInfo.InvariantCulture,
                                  out var d))
                throw new ArgumentException($"'{value}' is not a number.");

            result[slot] = d;
        }
        return result;
    }
}
