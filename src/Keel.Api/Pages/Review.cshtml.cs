using Keel.Api.Console;
using Npgsql;

namespace Keel.Api.Pages;

/// <summary>
/// The supervisor's queue: what has been captured and not yet reviewed.
///
/// Ordered oldest first on purpose. A review queue sorted newest-first hides
/// the thing that has been waiting longest, which is the one that matters.
/// </summary>
public class ReviewModel : ConsolePageModel
{
    // The pending queue is a reviewer's screen.
    protected override string RequiredPermission => "entry.review";

    public record Row(Guid Id, string Asset, string Template, DateTime ObservedAt,
                      string EnteredBy, string Status, int Breaches, int Signatures,
                      int AgeHours);

    public List<Row> Rows { get; } = [];

    public async Task OnGetAsync()
    {
        await using var s = await OpenAsync();
        await using var cmd = Sql(s, """
            select e.id, coalesce(a.code, 'â€”'), t.code, e.observed_at_utc,
                   e.entered_by_printed_name, e.status::text,
                   (select count(*) from keel.parameter_value v
                     where v.entry_id = e.id and v.breach_level <> 'NONE'),
                   (select count(*) from keel.signature sg
                     where sg.record_type = 'log_entry' and sg.record_id = e.id
                       and sg.invalidated_at is null),
                   (extract(epoch from (now() - e.observed_at_utc)) / 3600)::int
              from keel.log_entry e
              join keel.template_version tv on tv.id = e.template_version_id
              join keel.template t on t.id = tv.template_id
              left join keel.asset a on a.id = e.asset_id
             where e.status in ('DRAFT','SUBMITTED','IN_REVIEW')
               and e.superseded_by_id is null
             order by e.observed_at_utc asc
             limit 200;
            """);

        await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await r.ReadAsync(HttpContext.RequestAborted))
        {
            Rows.Add(new Row(r.GetGuid(0), r.GetString(1), r.GetString(2),
                r.GetDateTime(3), r.GetString(4), r.GetString(5),
                (int)r.GetInt64(6), (int)r.GetInt64(7), r.GetInt32(8)));
        }
    }
}
