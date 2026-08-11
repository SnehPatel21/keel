using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;

namespace Keel.Api.Pages.Setup;

/// <summary>
/// The asset tree.
///
/// One self-referencing table with an ISA-95 role on each node, not the seven
/// flat master tables this replaces. Levels are skippable — ISA-88 permits
/// excluding them, and a plant that has no work centre between an area and a
/// pump should not have to invent one.
///
/// Physical location is deliberately NOT in this tree. Assets move and
/// buildings do not, and forcing "building" into an equipment hierarchy breaks
/// every mapping to a customer's ERP.
/// </summary>
public class AssetsModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.config";

    public record Row(Guid Id, string Code, string Name, string Level, string? Type,
                      string Path, int Depth, string? Tz, string? Criticality,
                      bool Active, int Children);

    public List<Row> Rows { get; } = [];
    public bool ShowInactive { get; private set; }

    public async Task OnGetAsync(bool inactive)
    {
        ShowInactive = inactive;
        await using var s = await OpenAsync();

        // Ordered by the materialised path, which is what makes the indented
        // tree fall out of a flat query — no recursion in the page, and the
        // depth is just how many labels the path has.
        await using var cmd = Sql(s, """
            select a.id, a.code, a.name, a.level_role::text, a.asset_type,
                   a.path::text, nlevel(a.path), a.tz_id, a.criticality,
                   a.status = 'ACTIVE',
                   (select count(*) from keel.asset c where c.parent_id = a.id)
              from keel.asset a
             where (@all or a.status = 'ACTIVE')
             order by a.path;
            """);
        cmd.Parameters.AddWithValue("all", inactive);

        await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await r.ReadAsync(HttpContext.RequestAborted))
        {
            Rows.Add(new Row(r.GetGuid(0), r.GetString(1), r.GetString(2), r.GetString(3),
                r.IsDBNull(4) ? null : r.GetString(4), r.GetString(5), r.GetInt32(6),
                r.IsDBNull(7) ? null : r.GetString(7),
                r.IsDBNull(8) ? null : r.GetString(8),
                r.GetBoolean(9), (int)r.GetInt64(10)));
        }
    }

    /// <summary>
    /// Deactivate, never delete.
    ///
    /// Records point at assets for as long as the records are kept, which for
    /// a regulated plant is decades. Deleting one would orphan its history;
    /// worse, reusing the code afterwards would silently reattribute old
    /// readings to a different piece of equipment.
    /// </summary>
    public async Task<IActionResult> OnPostDeactivateAsync(Guid id, string reason)
    {
        if (string.IsNullOrWhiteSpace(reason))
        {
            FlashError = "Say why it is being taken out of service.";
            return Redirect("/setup/assets");
        }

        await using var s = await OpenAsync();
        await using (var cmd = Sql(s, """
            update keel.asset
               set status = 'INACTIVE', deactivated_at = now(),
                   deactivated_by = @by, deactivation_reason = @reason
             where id = @id and status = 'ACTIVE';
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
            cmd.Parameters.AddWithValue("reason", reason.Trim());
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);

        Flash = "Taken out of service. Its records are untouched.";
        return Redirect("/setup/assets?inactive=true");
    }
}
