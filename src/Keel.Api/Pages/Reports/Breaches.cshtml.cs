using System.Globalization;
using System.Text;
using Keel.Api.Console;
using Keel.Api.Reporting;
using Microsoft.AspNetCore.Http.Features;
using Microsoft.AspNetCore.Mvc;

namespace Keel.Api.Pages.Reports;

/// <summary>
/// Readings outside limits.
///
/// Scoped, not dumped. A report that returns every breach in the plant is a
/// data extract, and the person who asked for it wanted one boiler, one round
/// and one week — so equipment, round and severity are filters and the title
/// says which ones are on. An extract makes the reader do the filtering after
/// the fact, in Excel, where nobody can see what they excluded.
///
/// One query feeds the page, the CSV and the workbook, so the file a client
/// opens is the report they were looking at and not a second implementation
/// that drifted from it.
/// </summary>
public class BreachesModel : ConsolePageModel
{
    // Reports leave the building.
    protected override string RequiredPermission => "report.run";

    public record Row(string Asset, string Parameter, decimal? Value, string? Uom,
                      string Level, DateTime ObservedAt, string EnteredBy,
                      string Status, Guid EntryId);
    public record Choice(Guid Id, string Code, string Name);

    public List<Row> Rows { get; } = [];
    public List<Choice> Assets { get; } = [];
    public List<Choice> Templates { get; } = [];

    public DateTime From { get; private set; }
    public DateTime To { get; private set; }
    public Guid? AssetId { get; private set; }
    public Guid? TemplateId { get; private set; }
    public string Level { get; private set; } = "";
    public string TenantName { get; private set; } = "";
    public DateTime GeneratedAt { get; } = DateTime.UtcNow;

    public int Alerts => Rows.Count(r => r.Level == "ALERT");
    public int Actions => Rows.Count(r => r.Level == "ACTION");
    public int Specs => Rows.Count(r => r.Level == "SPEC");

    /// <summary>Truncation is stated rather than silent — see the query cap.</summary>
    public bool Truncated { get; private set; }
    public const int Cap = 5000;

    /// <summary>What the report is scoped to, in words, for the heading.</summary>
    public string ScopeLine
    {
        get
        {
            var parts = new List<string>
            {
                $"{From:dd MMM yyyy} to {To.AddDays(-1):dd MMM yyyy}",
            };
            if (AssetId is not null)
                parts.Add(Assets.FirstOrDefault(a => a.Id == AssetId)?.Code ?? "one asset");
            else
                parts.Add("all equipment");
            if (TemplateId is not null)
                parts.Add(Templates.FirstOrDefault(t => t.Id == TemplateId)?.Name ?? "one round");
            if (Level.Length > 0)
                parts.Add(Level.ToLowerInvariant() + " only");
            return string.Join(" · ", parts);
        }
    }

    public async Task<IActionResult> OnGetAsync(DateTime? from, DateTime? to, Guid? asset,
                                                Guid? template, string? level, string? format)
    {
        From = from ?? DateTime.Today.AddDays(-7);
        To = (to ?? DateTime.Today).AddDays(1);
        AssetId = asset;
        TemplateId = template;
        Level = level is "ALERT" or "ACTION" or "SPEC" ? level : "";

        await using var s = await OpenAsync();
        await LoadChoicesAsync(s);
        await LoadAsync(s);

        return format?.ToLowerInvariant() switch
        {
            "csv" => Csv(),
            "xlsx" => Xlsx(),
            _ => Page(),   // and PDF is this page, printed
        };
    }

    private async Task LoadChoicesAsync(TenantContext.Scope s)
    {
        // Only equipment and rounds that actually produced a breach in the
        // window. A filter list full of options that return nothing teaches
        // people the report is broken.
        await using (var cmd = Sql(s, """
            select distinct a.id, a.code, a.name
              from keel.parameter_value v
              join keel.log_entry e on e.id = v.entry_id
                                   and e.observed_at_utc = v.observed_at_utc
              join keel.asset a on a.id = e.asset_id
             where v.breach_level <> 'NONE'
               and v.observed_at_utc >= @from and v.observed_at_utc < @to
               and e.status <> 'VOID' and e.superseded_by_id is null
             order by a.code;
            """))
        {
            cmd.Parameters.AddWithValue("from", From);
            cmd.Parameters.AddWithValue("to", To);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Assets.Add(new Choice(r.GetGuid(0), r.GetString(1), r.GetString(2)));
        }

        await using (var cmd = Sql(s, """
            select distinct t.id, t.code, t.name
              from keel.parameter_value v
              join keel.log_entry e on e.id = v.entry_id
                                   and e.observed_at_utc = v.observed_at_utc
              join keel.template_version tv on tv.id = e.template_version_id
              join keel.template t on t.id = tv.template_id
             where v.breach_level <> 'NONE'
               and v.observed_at_utc >= @from and v.observed_at_utc < @to
               and e.status <> 'VOID' and e.superseded_by_id is null
             order by t.name;
            """))
        {
            cmd.Parameters.AddWithValue("from", From);
            cmd.Parameters.AddWithValue("to", To);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Templates.Add(new Choice(r.GetGuid(0), r.GetString(1), r.GetString(2)));
        }
    }

    private async Task LoadAsync(TenantContext.Scope s)
    {
        await using (var cmd = Sql(s, "select name from keel.tenant where id = keel.current_tenant_id();"))
            TenantName = (await cmd.ExecuteScalarAsync(HttpContext.RequestAborted)) as string ?? "";

        // Fetched one over the cap, so truncation can be reported rather than
        // guessed at from a suspiciously round row count.
        await using var q = Sql(s, """
            select coalesce(a.code, '—'), coalesce(v.label_at_capture, pd.name),
                   v.num_value, v.uom_code, v.breach_level, v.observed_at_utc,
                   e.entered_by_printed_name, e.status::text, e.id
              from keel.parameter_value v
              join keel.parameter_def pd on pd.id = v.parameter_def_id
              join keel.log_entry e on e.id = v.entry_id
                                   and e.observed_at_utc = v.observed_at_utc
              join keel.template_version tv on tv.id = e.template_version_id
              left join keel.asset a on a.id = e.asset_id
             where v.breach_level <> 'NONE'
               and v.observed_at_utc >= @from and v.observed_at_utc < @to
               and e.status <> 'VOID' and e.superseded_by_id is null
               and (@asset::uuid    is null or e.asset_id = @asset::uuid)
               and (@template::uuid is null or tv.template_id = @template::uuid)
               and (@level = ''     or v.breach_level = @level)
             order by v.observed_at_utc desc
             limit @cap;
            """);
        q.Parameters.AddWithValue("from", From);
        q.Parameters.AddWithValue("to", To);
        q.Parameters.AddWithValue("asset", (object?)AssetId ?? DBNull.Value);
        q.Parameters.AddWithValue("template", (object?)TemplateId ?? DBNull.Value);
        q.Parameters.AddWithValue("level", Level);
        q.Parameters.AddWithValue("cap", Cap + 1);

        await using var r = await q.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await r.ReadAsync(HttpContext.RequestAborted))
        {
            if (Rows.Count == Cap) { Truncated = true; break; }
            Rows.Add(new Row(
                r.GetString(0), r.GetString(1),
                r.IsDBNull(2) ? null : r.GetDecimal(2),
                r.IsDBNull(3) ? null : r.GetString(3),
                r.GetString(4), r.GetDateTime(5), r.GetString(6), r.GetString(7),
                r.GetGuid(8)));
        }
    }

    private string FileStem
    {
        get
        {
            var asset = AssetId is null ? "all" : Assets.FirstOrDefault(a => a.Id == AssetId)?.Code ?? "asset";
            var safe = new string(asset.Where(c => char.IsLetterOrDigit(c) || c is '-' or '_').ToArray());
            return $"breaches-{safe}-{From:yyyyMMdd}-{To.AddDays(-1):yyyyMMdd}";
        }
    }

    /// <summary>
    /// Streamed straight out, never buffered into a string first. A month of
    /// a busy plant is hundreds of thousands of rows, and building that in
    /// memory to hand it to the browser is how a report takes a server down.
    /// </summary>
    private IActionResult Csv()
    {
        return new FileCallbackResult("text/csv", FileStem + ".csv", async stream =>
        {
            await using var w = new StreamWriter(stream, new UTF8Encoding(true));
            // The scope travels with the file. A CSV on somebody's desktop six
            // months later cannot otherwise say what it was a report OF.
            await w.WriteLineAsync($"# Keel — readings outside limits");
            await w.WriteLineAsync($"# {Q(TenantName)},{Q(ScopeLine)}");
            await w.WriteLineAsync($"# generated,{GeneratedAt:O}");
            await w.WriteLineAsync(
                "observed_utc,asset,parameter,value,uom,breach_level,entered_by,status,entry_id");
            foreach (var row in Rows)
            {
                await w.WriteLineAsync(string.Join(',',
                    Q(row.ObservedAt.ToString("O", CultureInfo.InvariantCulture)),
                    Q(row.Asset), Q(row.Parameter),
                    Q(row.Value?.ToString(CultureInfo.InvariantCulture)),
                    Q(row.Uom), Q(row.Level), Q(row.EnteredBy), Q(row.Status),
                    Q(row.EntryId.ToString())));
            }
        });
    }

    /// <summary>
    /// The same rows as an .xlsx, so the number stays a number.
    ///
    /// CSV loses the type: a plant in a comma-decimal locale opens a CSV and
    /// Excel guesses, and 10,8 bar becomes one hundred and eight. Writing a
    /// real workbook removes the guess. Both formats come off the same
    /// <see cref="Rows"/> as the page, so there is nothing to drift.
    /// </summary>
    private IActionResult Xlsx()
    {
        return new FileCallbackResult(
            "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            FileStem + ".xlsx", async stream =>
            {
                await using var w = await XlsxWriter.CreateAsync(stream, "Breaches");
                await w.WriteHeaderAsync("Observed (UTC)", "Asset", "Parameter",
                    "Value", "Unit", "Breach", "Entered by", "Status", "Record");
                foreach (var row in Rows)
                {
                    await w.WriteRowAsync(
                        (row.ObservedAt.ToString("yyyy-MM-dd HH:mm:ss",
                            CultureInfo.InvariantCulture), false),
                        (row.Asset, false), (row.Parameter, false),
                        (row.Value?.ToString(CultureInfo.InvariantCulture), true),
                        (row.Uom, false), (row.Level, false),
                        (row.EnteredBy, false), (row.Status, false),
                        (row.EntryId.ToString(), false));
                }
            }, allowSynchronousIo: true);
    }

    /// <summary>
    /// Quotes a CSV field, and refuses to let one start a formula.
    ///
    /// A parameter named <c>=cmd|...</c> in a spreadsheet is a remote code
    /// execution waiting for somebody to click "enable content". Prefixing
    /// with an apostrophe is the standard defence and costs nothing.
    /// </summary>
    internal static string Q(string? v)
    {
        if (string.IsNullOrEmpty(v)) return "";
        var s = v;
        if (s.Length > 0 && (s[0] is '=' or '+' or '-' or '@' or '\t' or '\r'))
            s = "'" + s;
        return '"' + s.Replace("\"", "\"\"") + '"';
    }
}

/// <summary>Writes a response body from a callback, without buffering it.</summary>
public sealed class FileCallbackResult(
    string contentType, string fileName, Func<Stream, Task> write,
    bool allowSynchronousIo = false) : IActionResult
{
    public async Task ExecuteResultAsync(ActionContext context)
    {
        var response = context.HttpContext.Response;

        // .NET's ZipArchive has no asynchronous write path — not a slow one,
        // none at all: closing an entry writes its data descriptor through
        // Stream.Write. Kestrel forbids synchronous IO by default and is right
        // to, so the .xlsx path opts in explicitly for its own response rather
        // than the setting being turned on globally where it would silently
        // cover every handler. The memory bound comes from streaming rows into
        // the compressor as they are read, which is unaffected.
        if (allowSynchronousIo)
        {
            var body = context.HttpContext.Features.Get<IHttpBodyControlFeature>();
            if (body is not null) body.AllowSynchronousIO = true;
        }

        response.ContentType = contentType;
        response.Headers.ContentDisposition = $"attachment; filename=\"{fileName}\"";
        await write(response.Body);
    }
}
