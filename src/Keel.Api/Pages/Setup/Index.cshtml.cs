using Keel.Api.Console;

namespace Keel.Api.Pages.Setup;

/// <summary>
/// Where a plant engineer sets the plant up.
///
/// A landing page rather than a dump of everything, because these are five
/// different jobs done at different times: the asset tree is drawn once and
/// edited rarely, parameters and their limits change when process engineering
/// says so, and pick lists are the kind of thing somebody adds an option to on
/// a Tuesday afternoon.
/// </summary>
public class IndexModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.config";

    public int Assets { get; private set; }
    public int Parameters { get; private set; }
    public int Units { get; private set; }
    public int Lists { get; private set; }
    public int Templates { get; private set; }
    public int TemplatesInForce { get; private set; }
    public int People { get; private set; }
    public int Roles { get; private set; }
    public int Devices { get; private set; }

    public async Task OnGetAsync()
    {
        await using var s = await OpenAsync();

        // One round trip. Six counts across six tables is still one query, and
        // a landing page that issues six is a landing page that gets slow the
        // first time somebody has a real plant in it.
        await using var cmd = Sql(s, """
            select
              (select count(*) from keel.asset where status = 'ACTIVE'),
              (select count(*) from keel.parameter_def where status = 'ACTIVE'),
              (select count(*) from keel.uom where status = 'ACTIVE'),
              (select count(*) from keel.dictionary),
              (select count(*) from keel.template),
              (select count(*) from keel.template_version
                where status = 'EFFECTIVE' and effective_period @> now()),
              (select count(*) from keel.app_user where status <> 'DEACTIVATED'),
              (select count(*) from keel.role),
              (select count(*) from keel.device where status = 'ACTIVE');
            """);
        await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        if (await r.ReadAsync(HttpContext.RequestAborted))
        {
            Assets = (int)r.GetInt64(0);
            Parameters = (int)r.GetInt64(1);
            Units = (int)r.GetInt64(2);
            Lists = (int)r.GetInt64(3);
            Templates = (int)r.GetInt64(4);
            TemplatesInForce = (int)r.GetInt64(5);
            People = (int)r.GetInt64(6);
            Roles = (int)r.GetInt64(7);
            Devices = (int)r.GetInt64(8);
        }
    }
}
