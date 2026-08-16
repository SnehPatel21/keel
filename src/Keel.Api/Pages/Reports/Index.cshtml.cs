using Keel.Api.Console;

namespace Keel.Api.Pages.Reports;

/// <summary>
/// The reports launcher.
///
/// Scope is chosen HERE rather than after the report has already run over the
/// whole plant. A launcher that only asks for dates trains people to run
/// everything and filter it afterwards in Excel, where nobody can see what
/// they excluded — and on a real plant "everything" is the report that times
/// out.
/// </summary>
public class IndexModel : ConsolePageModel
{
    protected override string RequiredPermission => "report.run";

    public record Choice(Guid Id, string Code, string Name);

    public string From { get; private set; } = "";
    public string To { get; private set; } = "";
    public Guid? TemplateId { get; private set; }
    public List<Choice> Assets { get; } = [];
    public List<Choice> Templates { get; } = [];

    public async Task OnGetAsync(Guid? template)
    {
        TemplateId = template;
        // A week back to today. Long enough to have something in it, short
        // enough that the first run of any report is fast.
        From = DateTime.Today.AddDays(-7).ToString("yyyy-MM-dd");
        To = DateTime.Today.ToString("yyyy-MM-dd");

        await using var s = await OpenAsync();

        await using (var cmd = Sql(s,
            "select id, code, name from keel.asset where status = 'ACTIVE' order by path;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Assets.Add(new Choice(r.GetGuid(0), r.GetString(1), r.GetString(2)));
        }

        // Templates, not template versions: a report spans versions. Asking a
        // person to pick "Boiler round v3" when they mean "the boiler round"
        // is asking them to know something they should not have to.
        await using (var cmd = Sql(s,
            "select id, code, name from keel.template order by name;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Templates.Add(new Choice(r.GetGuid(0), r.GetString(1), r.GetString(2)));
        }
    }
}
