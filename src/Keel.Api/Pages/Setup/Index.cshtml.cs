using Keel.Api.Console;

namespace Keel.Api.Pages.Setup;

/// <summary>Simple starting point for equipment, checklists and people setup.</summary>
public class IndexModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.config";
    public int Assets { get; private set; }
    public int Parameters { get; private set; }
    public int Units { get; private set; }
    public int Lists { get; private set; }
    public int Templates { get; private set; }
    public int TemplatesInForce { get; private set; }
    public int Assignments { get; private set; }
    public int People { get; private set; }
    public int Roles { get; private set; }
    public int Devices { get; private set; }

    public async Task OnGetAsync()
    {
        await using var s = await OpenAsync();
        await using var cmd = Sql(s, """
            select
              (select count(*) from keel.asset where status = 'ACTIVE'),
              (select count(*) from keel.parameter_def where status = 'ACTIVE'),
              (select count(*) from keel.uom where status = 'ACTIVE'),
              (select count(*) from keel.dictionary),
              (select count(*) from keel.template),
              (select count(*) from keel.template_version where status = 'EFFECTIVE' and effective_period @> now()),
              (select count(*) from keel.template_assignment where revoked_at is null),
              (select count(*) from keel.app_user where status <> 'DEACTIVATED'),
              (select count(*) from keel.role),
              (select count(*) from keel.device where status = 'ACTIVE');
            """);
        await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        if (!await r.ReadAsync(HttpContext.RequestAborted)) return;
        Assets = (int)r.GetInt64(0); Parameters = (int)r.GetInt64(1); Units = (int)r.GetInt64(2);
        Lists = (int)r.GetInt64(3); Templates = (int)r.GetInt64(4); TemplatesInForce = (int)r.GetInt64(5);
        Assignments = (int)r.GetInt64(6); People = (int)r.GetInt64(7); Roles = (int)r.GetInt64(8);
        Devices = (int)r.GetInt64(9);
    }
}