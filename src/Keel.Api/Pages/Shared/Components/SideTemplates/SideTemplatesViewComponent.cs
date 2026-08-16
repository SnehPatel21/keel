using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;

namespace Keel.Api.Pages.Shared.Components.SideTemplates;

/// <summary>Shows a person's assigned checklists, or report filters, in the sidebar.</summary>
public sealed class SideTemplatesViewComponent(TenantContext tenants) : ViewComponent
{
    public sealed record Item(Guid Id, Guid? AssetId, string Name, string Frequency, string? Equipment);
    public sealed record Model(bool Capture, IReadOnlyList<Item> Items);

    public async Task<IViewComponentResult> InvokeAsync(ConsoleUser user, string mode)
    {
        var items = new List<Item>();
        await using var scope = await tenants.OpenAsync(user.TenantId, user.UserId,
            user.PrintedName, "CONSOLE", HttpContext.RequestAborted);
        var capture = string.Equals(mode, "capture", StringComparison.OrdinalIgnoreCase);
        var sql = capture
            ? """
              select tv.id, x.asset_id, t.name, t.frequency, a.code || ' - ' || a.name
                from keel.template_assignment x
                join keel.template t on t.id = x.template_id
                join keel.template_version tv on tv.template_id = t.id
                join keel.asset a on a.id = x.asset_id
               where x.user_id = @user and x.revoked_at is null
                 and tv.status = 'EFFECTIVE' and tv.effective_period @> now()
               order by t.frequency, t.name, a.path;
              """
            : """
              select t.id, null::uuid, t.name, t.frequency, null::text
                from keel.template t
               order by t.frequency, t.name;
              """;
        await using var cmd = new Npgsql.NpgsqlCommand(sql, scope.Connection, scope.Transaction);
        if (capture) cmd.Parameters.AddWithValue("user", user.UserId);
        await using var reader = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await reader.ReadAsync(HttpContext.RequestAborted))
            items.Add(new Item(reader.GetGuid(0), reader.IsDBNull(1) ? null : reader.GetGuid(1),
                reader.GetString(2), Label(reader.GetString(3)), reader.IsDBNull(4) ? null : reader.GetString(4)));
        return View(new Model(capture, items));
    }

    private static string Label(string value) => value.ToLowerInvariant() switch
    {
        "hourly" => "Hourly", "daily" => "Daily", "weekly" => "Weekly", "monthly" => "Monthly", _ => value,
    };
}