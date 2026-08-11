using System.Globalization;
using System.Text;
using Keel.Api.Console;
using Keel.Api.Reporting;
using Microsoft.AspNetCore.Mvc;

namespace Keel.Api.Pages.Reports;

/// <summary>
/// What happened over a period, by equipment. The report a plant manager
/// reads on a Monday.
///
/// Scoped by equipment and round like the breach report, and for the same
/// reason: a summary of the whole plant answers a question nobody asked. The
/// filters travel with the export links so a downloaded file is the report on
/// screen.
/// </summary>
public class SummaryModel : ConsolePageModel
{
    // Reports leave the building.
    protected override string RequiredPermission => "report.run";

    public record Row(string Asset, string AssetName, int Entries, int Readings,
                      int Alerts, int Actions, int Specs, int Late, int Unsigned);
    public record Choice(Guid Id, string Code, string Name);

    public List<Row> Rows { get; } = [];
    public List<Choice> Assets { get; } = [];
    public List<Choice> Templates { get; } = [];

    public DateTime From { get; private set; }
    public DateTime To { get; private set; }
    public Guid? AssetId { get; private set; }
    public Guid? TemplateId { get; private set; }
    public string TenantName { get; private set; } = "";
    public DateTime GeneratedAt { get; } = DateTime.UtcNow;

    public int TotalEntries => Rows.Sum(r => r.Entries);
    public int TotalReadings => Rows.Sum(r => r.Readings);
    public int TotalBreaches => Rows.Sum(r => r.Alerts + r.Actions + r.Specs);
    public int TotalUnsigned => Rows.Sum(r => r.Unsigned);

    public string ScopeLine
    {
        get
        {
            var parts = new List<string>
            {
                $"{From:dd MMM yyyy} to {To.AddDays(-1):dd MMM yyyy}",
            };
            parts.Add(AssetId is null
                ? "all equipment"
                : Assets.FirstOrDefault(a => a.Id == AssetId)?.Code ?? "one asset");
            if (TemplateId is not null)
                parts.Add(Templates.FirstOrDefault(t => t.Id == TemplateId)?.Name ?? "one round");
            return string.Join(" · ", parts);
        }
    }

    public async Task<IActionResult> OnGetAsync(DateTime? from, DateTime? to,
                                                Guid? asset, Guid? template, string? format)
    {
        From = from ?? DateTime.Today.AddDays(-7);
        To = (to ?? DateTime.Today).AddDays(1);
        AssetId = asset;
        TemplateId = template;

        await using var s = await OpenAsync();
        await LoadChoicesAsync(s);

        await using (var cmd = Sql(s, "select name from keel.tenant where id = keel.current_tenant_id();"))
            TenantName = (await cmd.ExecuteScalarAsync(HttpContext.RequestAborted)) as string ?? "";

        await using (var q = Sql(s, """
            select coalesce(a.code, '—'), coalesce(a.name, 'Unassigned'),
                   count(distinct e.id)                                          as entries,
                   count(v.id)                                                   as readings,
                   count(*) filter (where v.breach_level = 'ALERT')               as alerts,
                   count(*) filter (where v.breach_level = 'ACTION')              as actions,
                   count(*) filter (where v.breach_level = 'SPEC')                as specs,
                   count(distinct e.id) filter (where e.late_entry_minutes >= 240) as late,
                   count(distinct e.id) filter (where not exists (
                        select 1 from keel.signature sg
                         where sg.record_type = 'log_entry' and sg.record_id = e.id
                           and sg.invalidated_at is null))                        as unsigned
              from keel.log_entry e
              join keel.template_version tv on tv.id = e.template_version_id
              left join keel.parameter_value v on v.entry_id = e.id
                                              and v.observed_at_utc = e.observed_at_utc
              left join keel.asset a on a.id = e.asset_id
             where e.observed_at_utc >= @from and e.observed_at_utc < @to
               and e.status <> 'VOID' and e.superseded_by_id is null
               and (@asset::uuid    is null or e.asset_id = @asset::uuid)
               and (@template::uuid is null or tv.template_id = @template::uuid)
             group by 1, 2
             order by 1;
            """))
        {
            q.Parameters.AddWithValue("from", From);
            q.Parameters.AddWithValue("to", To);
            q.Parameters.AddWithValue("asset", (object?)AssetId ?? DBNull.Value);
            q.Parameters.AddWithValue("template", (object?)TemplateId ?? DBNull.Value);
            await using var r = await q.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
            {
                Rows.Add(new Row(r.GetString(0), r.GetString(1),
                    (int)r.GetInt64(2), (int)r.GetInt64(3), (int)r.GetInt64(4),
                    (int)r.GetInt64(5), (int)r.GetInt64(6), (int)r.GetInt64(7),
                    (int)r.GetInt64(8)));
            }
        }

        var stem = $"summary-{From:yyyyMMdd}-{To.AddDays(-1):yyyyMMdd}";

        if (string.Equals(format, "xlsx", StringComparison.OrdinalIgnoreCase))
        {
            return new FileCallbackResult(
                "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
                stem + ".xlsx", async stream =>
                {
                    await using var w = await XlsxWriter.CreateAsync(stream, "Summary");
                    await w.WriteHeaderAsync("Asset", "Name", "Entries", "Readings",
                        "Alert", "Action", "Spec", "Late", "Unsigned");
                    foreach (var row in Rows)
                    {
                        await w.WriteRowAsync(
                            (row.Asset, false), (row.AssetName, false),
                            (row.Entries.ToString(CultureInfo.InvariantCulture), true),
                            (row.Readings.ToString(CultureInfo.InvariantCulture), true),
                            (row.Alerts.ToString(CultureInfo.InvariantCulture), true),
                            (row.Actions.ToString(CultureInfo.InvariantCulture), true),
                            (row.Specs.ToString(CultureInfo.InvariantCulture), true),
                            (row.Late.ToString(CultureInfo.InvariantCulture), true),
                            (row.Unsigned.ToString(CultureInfo.InvariantCulture), true));
                    }
                }, allowSynchronousIo: true);
        }

        if (string.Equals(format, "csv", StringComparison.OrdinalIgnoreCase))
        {
            return new FileCallbackResult("text/csv", stem + ".csv", async stream =>
            {
                await using var w = new StreamWriter(stream, new UTF8Encoding(true));
                await w.WriteLineAsync("# Keel — operations summary");
                await w.WriteLineAsync($"# {BreachesModel.Q(TenantName)},{BreachesModel.Q(ScopeLine)}");
                await w.WriteLineAsync($"# generated,{GeneratedAt:O}");
                await w.WriteLineAsync(
                    "asset,asset_name,entries,readings,alert,action,spec,late,unsigned");
                foreach (var row in Rows)
                {
                    await w.WriteLineAsync(string.Join(',',
                        BreachesModel.Q(row.Asset), BreachesModel.Q(row.AssetName),
                        row.Entries.ToString(CultureInfo.InvariantCulture),
                        row.Readings.ToString(CultureInfo.InvariantCulture),
                        row.Alerts.ToString(CultureInfo.InvariantCulture),
                        row.Actions.ToString(CultureInfo.InvariantCulture),
                        row.Specs.ToString(CultureInfo.InvariantCulture),
                        row.Late.ToString(CultureInfo.InvariantCulture),
                        row.Unsigned.ToString(CultureInfo.InvariantCulture)));
                }
            });
        }

        return Page();
    }

    private async Task LoadChoicesAsync(TenantContext.Scope s)
    {
        await using (var cmd = Sql(s,
            "select id, code, name from keel.asset where status = 'ACTIVE' order by path;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Assets.Add(new Choice(r.GetGuid(0), r.GetString(1), r.GetString(2)));
        }

        await using (var cmd = Sql(s,
            "select id, code, name from keel.template order by name;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Templates.Add(new Choice(r.GetGuid(0), r.GetString(1), r.GetString(2)));
        }
    }
}
