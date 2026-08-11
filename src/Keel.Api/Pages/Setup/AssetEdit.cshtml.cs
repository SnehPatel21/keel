using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;
using Npgsql;

namespace Keel.Api.Pages.Setup;

/// <summary>
/// Adding or editing one piece of equipment.
///
/// The code is the stable identity — it appears on records, in exports and in
/// config-as-code — so it can be set once and not afterwards. Everything else
/// is editable, because a name changing is a rename and a code changing is a
/// different asset wearing the same records.
/// </summary>
public class AssetEditModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.config";

    /// <summary>
    /// ISA-95 roles, in the order they nest. A plant may skip any of them
    /// except the unit — that is ISA-88's rule, not ours, and the list is
    /// ordered rather than alphabetical so the shape of a plant is legible
    /// from the dropdown.
    /// </summary>
    public static readonly (string Code, string Label)[] Levels =
    [
        ("ENTERPRISE",       "Enterprise — the company"),
        ("SITE",             "Site — a plant or works"),
        ("AREA",             "Area — a part of a site"),
        ("WORK_CENTER",      "Work centre — a production line or cell"),
        ("WORK_UNIT",        "Work unit — a boiler, reactor, pump"),
        ("EQUIPMENT_MODULE", "Equipment module — part of a unit"),
        ("CONTROL_MODULE",   "Control module — a single valve or sensor"),
    ];

    public record ParentOption(Guid Id, string Code, string Name, string Path, int Depth);

    public Guid? Id { get; private set; }
    public bool IsNew => Id is null;

    public string Code { get; private set; } = "";
    public string Name { get; private set; } = "";
    public string Level { get; private set; } = "WORK_UNIT";
    public string? Type { get; private set; }
    public Guid? ParentId { get; private set; }
    public string? Tz { get; private set; }
    public string? Criticality { get; private set; }
    public string? Path { get; private set; }
    public bool Active { get; private set; } = true;

    public List<ParentOption> Parents { get; } = [];

    public async Task<IActionResult> OnGetAsync(Guid? id)
    {
        Id = id;
        await using var s = await OpenAsync();
        await LoadParentsAsync(s, id);

        if (id is null) return Page();

        await using var cmd = Sql(s, """
            select code, name, level_role::text, asset_type, parent_id, tz_id,
                   criticality, path::text, status = 'ACTIVE'
              from keel.asset where id = @id;
            """);
        cmd.Parameters.AddWithValue("id", id);
        await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        if (!await r.ReadAsync(HttpContext.RequestAborted)) return NotFound();

        Code = r.GetString(0);
        Name = r.GetString(1);
        Level = r.GetString(2);
        Type = r.IsDBNull(3) ? null : r.GetString(3);
        ParentId = r.IsDBNull(4) ? null : r.GetGuid(4);
        Tz = r.IsDBNull(5) ? null : r.GetString(5);
        Criticality = r.IsDBNull(6) ? null : r.GetString(6);
        Path = r.GetString(7);
        Active = r.GetBoolean(8);
        return Page();
    }

    public async Task<IActionResult> OnPostAsync(Guid? id)
    {
        Id = id;
        Code = Request.Form["code"].ToString().Trim();
        Name = Request.Form["name"].ToString().Trim();
        Level = Request.Form["level"].ToString();
        Type = Blank(Request.Form["type"]);
        Tz = Blank(Request.Form["tz"]);
        Criticality = Blank(Request.Form["criticality"]);
        ParentId = Guid.TryParse(Request.Form["parent"], out var p) ? p : null;

        if (Code.Length == 0 || Name.Length == 0)
        {
            FlashError = "A code and a name are both needed.";
            return Redirect(id is null ? "/setup/assets/new" : $"/setup/assets/{id}");
        }

        await using var s = await OpenAsync();
        try
        {
            if (id is null)
            {
                var newId = Guid.CreateVersion7();
                await using var cmd = Sql(s, """
                    insert into keel.asset
                      (id, tenant_id, parent_id, level_role, asset_type, code, name,
                       tz_id, criticality, created_by)
                    values (@id, keel.current_tenant_id(), @parent, @level::keel.asset_level_role,
                            @type, @code, @name, @tz, @crit, @by);
                    """);
                Bind(cmd);
                cmd.Parameters.AddWithValue("id", newId);
                cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
                await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
                await s.CommitAsync(HttpContext.RequestAborted);
                Flash = $"Added {Code}.";
            }
            else
            {
                // The code is not in the update list. It is the stable identity
                // that records, exports and config-as-code refer to.
                await using var cmd = Sql(s, """
                    update keel.asset
                       set name = @name, level_role = @level::keel.asset_level_role,
                           asset_type = @type, parent_id = @parent,
                           tz_id = @tz, criticality = @crit
                     where id = @id;
                    """);
                Bind(cmd);
                cmd.Parameters.AddWithValue("id", id);
                await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
                await s.CommitAsync(HttpContext.RequestAborted);
                Flash = $"Saved {Code}.";
            }
        }
        catch (PostgresException e) when (e.SqlState == "23505")
        {
            FlashError = $"There is already equipment with the code {Code}.";
            return Redirect(id is null ? "/setup/assets/new" : $"/setup/assets/{id}");
        }
        catch (PostgresException e)
        {
            // The database's own message, not a paraphrase. Its constraints
            // carry the reason with them and rewording them here would mean
            // maintaining the explanation in two places.
            FlashError = e.MessageText;
            return Redirect(id is null ? "/setup/assets/new" : $"/setup/assets/{id}");
        }

        return Redirect("/setup/assets");

        void Bind(NpgsqlCommand cmd)
        {
            cmd.Parameters.AddWithValue("code", Code);
            cmd.Parameters.AddWithValue("name", Name);
            cmd.Parameters.AddWithValue("level", Level);
            cmd.Parameters.AddWithValue("type", (object?)Type ?? DBNull.Value);
            cmd.Parameters.AddWithValue("parent", (object?)ParentId ?? DBNull.Value);
            cmd.Parameters.AddWithValue("tz", (object?)Tz ?? DBNull.Value);
            cmd.Parameters.AddWithValue("crit", (object?)Criticality ?? DBNull.Value);
        }
    }

    private static string? Blank(string? v) =>
        string.IsNullOrWhiteSpace(v) ? null : v.Trim();

    private async Task LoadParentsAsync(TenantContext.Scope s, Guid? excluding)
    {
        // An asset cannot be its own ancestor, so its own subtree is excluded
        // from the parent list. Without this the tree can be made into a loop,
        // and the path trigger will recurse until Postgres stops it.
        // @ex is cast explicitly. Its only appearances are "is null" and an
        // equality inside a subquery, and Postgres cannot infer a type from
        // either — it reports "could not determine data type of parameter $1"
        // and the page 500s before it ever renders.
        await using var cmd = Sql(s, """
            select a.id, a.code, a.name, a.path::text, nlevel(a.path)
              from keel.asset a
             where a.status = 'ACTIVE'
               and (@ex::uuid is null
                    or not a.path <@ (select p.path from keel.asset p
                                       where p.id = @ex::uuid))
             order by a.path;
            """);
        cmd.Parameters.AddWithValue("ex", (object?)excluding ?? DBNull.Value);

        await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await r.ReadAsync(HttpContext.RequestAborted))
            Parents.Add(new ParentOption(r.GetGuid(0), r.GetString(1), r.GetString(2),
                                         r.GetString(3), r.GetInt32(4)));
    }
}
