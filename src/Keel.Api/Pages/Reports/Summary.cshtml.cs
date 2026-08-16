using System.Globalization;
using System.Text;
using Keel.Api.Console;
using Keel.Api.Reporting;
using Microsoft.AspNetCore.Mvc;

namespace Keel.Api.Pages.Reports;

/// <summary>
/// A traceable operational report. Aggregate cards are useful for a quick
/// read, but every number below can be followed to a template, parameter or
/// individual record without exporting raw data and losing the report scope.
/// </summary>
public class SummaryModel : ConsolePageModel
{
    protected override string RequiredPermission => "report.run";

    public record Row(string Asset, string AssetName, int Entries, int Readings,
                      int Alerts, int Actions, int Specs, int Late, int Unsigned);
    public record TemplateRow(string Template, int Entries, int Readings, int Breaches,
                              int Late, int Unsigned);
    public record ParameterRow(string Parameter, string? Uom, int Readings,
                               decimal? Minimum, decimal? Maximum, decimal? Average,
                               int Alerts, int Actions, int Specs, int NotRecorded);
    public record EntryRow(Guid Id, DateTime ObservedAt, string Asset, string AssetName,
                           string Template, string EnteredBy, string Status,
                           int LateMinutes, bool Signed, int Readings, int Breaches);
    public record Choice(Guid Id, string Code, string Name);

    public const int EntryDetailCap = 250;
    public List<Row> Rows { get; } = [];
    public List<TemplateRow> TemplateRows { get; } = [];
    public List<ParameterRow> ParameterRows { get; } = [];
    public List<EntryRow> EntryRows { get; } = [];
    public List<Choice> Assets { get; } = [];
    public List<Choice> Templates { get; } = [];

    public DateTime From { get; private set; }
    public DateTime To { get; private set; }
    public Guid? AssetId { get; private set; }
    public Guid? TemplateId { get; private set; }
    public string TenantName { get; private set; } = "";
    public DateTime GeneratedAt { get; } = DateTime.UtcNow;
    public bool EntryRowsTruncated { get; private set; }

    public int TotalEntries => Rows.Sum(r => r.Entries);
    public int TotalReadings => Rows.Sum(r => r.Readings);
    public int TotalBreaches => Rows.Sum(r => r.Alerts + r.Actions + r.Specs);
    public int TotalUnsigned => Rows.Sum(r => r.Unsigned);
    public int TotalLate => Rows.Sum(r => r.Late);
    public decimal ComplianceRate => TotalReadings == 0 ? 100 :
        Math.Round((TotalReadings - TotalBreaches) * 100m / TotalReadings, 1);

    public string ScopeLine
    {
        get
        {
            var parts = new List<string>
            {
                $"{From:dd MMM yyyy} to {To.AddDays(-1):dd MMM yyyy}",
                AssetId is null ? "all equipment" :
                    Assets.FirstOrDefault(a => a.Id == AssetId)?.Code ?? "one asset",
            };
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

        await LoadAssetRowsAsync(s);
        await LoadTemplateRowsAsync(s);
        await LoadParameterRowsAsync(s);
        await LoadEntryRowsAsync(s);

        var stem = $"operations-report-{From:yyyyMMdd}-{To.AddDays(-1):yyyyMMdd}";
        return format?.ToLowerInvariant() switch
        {
            "xlsx" => Xlsx(stem),
            "csv" => Csv(stem),
            _ => Page(),
        };
    }

    private const string Scope = """
        e.observed_at_utc >= @from and e.observed_at_utc < @to
        and e.status <> 'VOID' and e.superseded_by_id is null
        and (@asset::uuid is null or e.asset_id = @asset::uuid)
        and (@template::uuid is null or tv.template_id = @template::uuid)
        """;

    private void AddScope(Npgsql.NpgsqlCommand cmd)
    {
        cmd.Parameters.AddWithValue("from", From);
        cmd.Parameters.AddWithValue("to", To);
        cmd.Parameters.AddWithValue("asset", (object?)AssetId ?? DBNull.Value);
        cmd.Parameters.AddWithValue("template", (object?)TemplateId ?? DBNull.Value);
    }

    private async Task LoadAssetRowsAsync(TenantContext.Scope s)
    {
        await using var q = Sql(s, $$"""
            select coalesce(a.code, '—'), coalesce(a.name, 'Unassigned'),
                   count(distinct e.id), count(v.id),
                   count(*) filter (where v.breach_level = 'ALERT'),
                   count(*) filter (where v.breach_level = 'ACTION'),
                   count(*) filter (where v.breach_level = 'SPEC'),
                   count(distinct e.id) filter (where e.late_entry_minutes >= 240),
                   count(distinct e.id) filter (where not exists (
                       select 1 from keel.signature sg where sg.record_type = 'log_entry'
                         and sg.record_id = e.id and sg.invalidated_at is null))
              from keel.log_entry e
              join keel.template_version tv on tv.id = e.template_version_id
              left join keel.parameter_value v on v.entry_id = e.id
                                              and v.observed_at_utc = e.observed_at_utc
              left join keel.asset a on a.id = e.asset_id
             where {{Scope}}
             group by 1, 2 order by 1;
            """);
        AddScope(q);
        await using var r = await q.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await r.ReadAsync(HttpContext.RequestAborted))
            Rows.Add(new Row(r.GetString(0), r.GetString(1), (int)r.GetInt64(2),
                (int)r.GetInt64(3), (int)r.GetInt64(4), (int)r.GetInt64(5),
                (int)r.GetInt64(6), (int)r.GetInt64(7), (int)r.GetInt64(8)));
    }

    private async Task LoadTemplateRowsAsync(TenantContext.Scope s)
    {
        await using var q = Sql(s, $$"""
            select t.name, count(distinct e.id), count(v.id),
                   count(*) filter (where v.breach_level <> 'NONE'),
                   count(distinct e.id) filter (where e.late_entry_minutes >= 240),
                   count(distinct e.id) filter (where not exists (
                       select 1 from keel.signature sg where sg.record_type = 'log_entry'
                         and sg.record_id = e.id and sg.invalidated_at is null))
              from keel.log_entry e
              join keel.template_version tv on tv.id = e.template_version_id
              join keel.template t on t.id = tv.template_id
              left join keel.parameter_value v on v.entry_id = e.id
                                              and v.observed_at_utc = e.observed_at_utc
             where {{Scope}}
             group by t.name order by t.name;
            """);
        AddScope(q);
        await using var r = await q.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await r.ReadAsync(HttpContext.RequestAborted))
            TemplateRows.Add(new TemplateRow(r.GetString(0), (int)r.GetInt64(1),
                (int)r.GetInt64(2), (int)r.GetInt64(3), (int)r.GetInt64(4),
                (int)r.GetInt64(5)));
    }

    private async Task LoadParameterRowsAsync(TenantContext.Scope s)
    {
        await using var q = Sql(s, $$"""
            select coalesce(v.label_at_capture, pd.name), max(v.uom_code), count(v.id),
                   min(v.num_value), max(v.num_value), avg(v.num_value),
                   count(*) filter (where v.breach_level = 'ALERT'),
                   count(*) filter (where v.breach_level = 'ACTION'),
                   count(*) filter (where v.breach_level = 'SPEC'),
                   count(*) filter (where v.not_recorded_reason_code is not null)
              from keel.log_entry e
              join keel.template_version tv on tv.id = e.template_version_id
              join keel.parameter_value v on v.entry_id = e.id
                                           and v.observed_at_utc = e.observed_at_utc
              join keel.parameter_def pd on pd.id = v.parameter_def_id
             where {{Scope}}
             group by 1 order by 1;
            """);
        AddScope(q);
        await using var r = await q.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await r.ReadAsync(HttpContext.RequestAborted))
            ParameterRows.Add(new ParameterRow(r.GetString(0), r.IsDBNull(1) ? null : r.GetString(1),
                (int)r.GetInt64(2), r.IsDBNull(3) ? null : r.GetDecimal(3),
                r.IsDBNull(4) ? null : r.GetDecimal(4), r.IsDBNull(5) ? null : r.GetDecimal(5),
                (int)r.GetInt64(6), (int)r.GetInt64(7), (int)r.GetInt64(8), (int)r.GetInt64(9)));
    }

    private async Task LoadEntryRowsAsync(TenantContext.Scope s)
    {
        await using var q = Sql(s, $$"""
            select e.id, e.observed_at_utc, coalesce(a.code, '—'), coalesce(a.name, 'Unassigned'),
                   t.name, e.entered_by_printed_name, e.status::text,
                   coalesce(e.late_entry_minutes, 0), exists (
                       select 1 from keel.signature sg where sg.record_type = 'log_entry'
                         and sg.record_id = e.id and sg.invalidated_at is null),
                   count(v.id), count(*) filter (where v.breach_level <> 'NONE')
              from keel.log_entry e
              join keel.template_version tv on tv.id = e.template_version_id
              join keel.template t on t.id = tv.template_id
              left join keel.asset a on a.id = e.asset_id
              left join keel.parameter_value v on v.entry_id = e.id
                                              and v.observed_at_utc = e.observed_at_utc
             where {{Scope}}
             group by e.id, e.observed_at_utc, e.entered_by_printed_name, e.status,
                      e.late_entry_minutes, a.code, a.name, t.name
             order by e.observed_at_utc desc limit @cap;
            """);
        AddScope(q);
        q.Parameters.AddWithValue("cap", EntryDetailCap + 1);
        await using var r = await q.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await r.ReadAsync(HttpContext.RequestAborted))
        {
            if (EntryRows.Count == EntryDetailCap) { EntryRowsTruncated = true; break; }
            EntryRows.Add(new EntryRow(r.GetGuid(0), r.GetDateTime(1), r.GetString(2), r.GetString(3),
                r.GetString(4), r.GetString(5), r.GetString(6), r.GetInt32(7), r.GetBoolean(8),
                (int)r.GetInt64(9), (int)r.GetInt64(10)));
        }
    }

    private IActionResult Csv(string stem) => new FileCallbackResult("text/csv", stem + ".csv", async stream =>
    {
        await using var w = new StreamWriter(stream, new UTF8Encoding(true));
        await w.WriteLineAsync("# Keel — detailed operations report");
        await w.WriteLineAsync($"# {BreachesModel.Q(TenantName)},{BreachesModel.Q(ScopeLine)}");
        await w.WriteLineAsync($"# generated,{GeneratedAt:O}");
        await w.WriteLineAsync("observed_utc,record_id,asset,asset_name,template,entered_by,status,late_minutes,signed,readings,breaches");
        foreach (var row in EntryRows)
            await w.WriteLineAsync(string.Join(',', BreachesModel.Q(row.ObservedAt.ToString("O")),
                BreachesModel.Q(row.Id.ToString()), BreachesModel.Q(row.Asset), BreachesModel.Q(row.AssetName),
                BreachesModel.Q(row.Template), BreachesModel.Q(row.EnteredBy), BreachesModel.Q(row.Status),
                row.LateMinutes.ToString(CultureInfo.InvariantCulture), row.Signed ? "yes" : "no",
                row.Readings.ToString(CultureInfo.InvariantCulture), row.Breaches.ToString(CultureInfo.InvariantCulture)));
    });

    private IActionResult Xlsx(string stem) => new FileCallbackResult(
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", stem + ".xlsx", async stream =>
        {
            await using var w = await XlsxWriter.CreateAsync(stream, "Operations detail");
            await w.WriteHeaderAsync("Observed (UTC)", "Record", "Asset", "Asset name", "Template",
                "Entered by", "Status", "Late minutes", "Signed", "Readings", "Breaches");
            foreach (var row in EntryRows)
                await w.WriteRowAsync((row.ObservedAt.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture), false),
                    (row.Id.ToString(), false), (row.Asset, false), (row.AssetName, false), (row.Template, false),
                    (row.EnteredBy, false), (row.Status, false), (row.LateMinutes.ToString(CultureInfo.InvariantCulture), true),
                    (row.Signed ? "Yes" : "No", false), (row.Readings.ToString(CultureInfo.InvariantCulture), true),
                    (row.Breaches.ToString(CultureInfo.InvariantCulture), true));
        }, allowSynchronousIo: true);

    private async Task LoadChoicesAsync(TenantContext.Scope s)
    {
        await using (var cmd = Sql(s, "select id, code, name from keel.asset where status = 'ACTIVE' order by path;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Assets.Add(new Choice(r.GetGuid(0), r.GetString(1), r.GetString(2)));

        await using (var cmd = Sql(s, "select id, code, name from keel.template order by name;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Templates.Add(new Choice(r.GetGuid(0), r.GetString(1), r.GetString(2)));
    }
}