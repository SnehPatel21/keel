using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;
using Npgsql;

namespace Keel.Api.Pages.Setup;

/// <summary>
/// One role, and the permissions it carries.
///
/// The permission list is read from the database rather than hard-coded here,
/// so a permission added by a migration appears on this screen without anybody
/// remembering to update it. The reverse — a screen listing permissions that
/// no longer exist — is the failure mode that makes a permissions UI
/// untrustworthy, and it is avoided by not having a second list.
/// </summary>
public class RoleEditModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.roles";

    public record Perm(string Code, string Category, string Description, bool Held);

    public Guid? Id { get; private set; }
    public bool IsNew => Id is null;

    public string Code { get; private set; } = "";
    public string Name { get; private set; } = "";
    public int Holders { get; private set; }

    public List<Perm> Permissions { get; } = [];

    /// <summary>
    /// Categories in the order a person thinks about them, with the ones that
    /// grant authority over other people last — those are the ones somebody
    /// scrolling quickly should have to pass everything else to reach.
    /// </summary>
    private static readonly string[] Order =
    [
        "CONSOLE", "ENTRY", "SIGNATURE", "HANDOVER", "PROCESS_SAFETY",
        "DEVIATION", "REPORT", "AUDIT", "CONFIG", "EDGE", "AI", "ADMIN",
    ];

    public IEnumerable<IGrouping<string, Perm>> Grouped =>
        Permissions.GroupBy(p => p.Category)
                   .OrderBy(g => Array.IndexOf(Order, g.Key) is var i && i >= 0
                                 ? i : int.MaxValue)
                   .ThenBy(g => g.Key);

    public async Task<IActionResult> OnGetAsync(Guid? id)
    {
        Id = id;
        await using var s = await OpenAsync();

        if (id is not null)
        {
            await using var cmd = Sql(s, """
                select r.code, r.name,
                       (select count(*) from keel.user_role ur
                         where ur.role_id = r.id and ur.revoked_at is null)
                  from keel.role r where r.id = @id;
                """);
            cmd.Parameters.AddWithValue("id", id);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            if (!await r.ReadAsync(HttpContext.RequestAborted)) return NotFound();
            Code = r.GetString(0);
            Name = r.GetString(1);
            Holders = (int)r.GetInt64(2);
        }

        await LoadPermissionsAsync(s, id);
        return Page();
    }

    public async Task<IActionResult> OnPostAsync(Guid? id)
    {
        Code = Request.Form["code"].ToString().Trim().ToUpperInvariant();
        Name = Request.Form["name"].ToString().Trim();
        var wanted = Request.Form["perm"].Select(v => v!).ToHashSet();

        if (Code.Length == 0 || Name.Length == 0)
        {
            FlashError = "A code and a name are both needed.";
            return Redirect(id is null ? "/setup/roles/new" : $"/setup/roles/{id}");
        }

        await using var s = await OpenAsync();
        var roleId = id ?? Guid.CreateVersion7();

        try
        {
            if (id is null)
            {
                await using var cmd = Sql(s, """
                    insert into keel.role (id, tenant_id, code, name)
                    values (@id, keel.current_tenant_id(), @c, @n);
                    """);
                cmd.Parameters.AddWithValue("id", roleId);
                cmd.Parameters.AddWithValue("c", Code);
                cmd.Parameters.AddWithValue("n", Name);
                await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
            }
            else
            {
                await using var cmd = Sql(s, "update keel.role set name = @n where id = @id;");
                cmd.Parameters.AddWithValue("id", roleId);
                cmd.Parameters.AddWithValue("n", Name);
                await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
            }

            // Replace the set. role_permission has no history of its own — the
            // audit trail carries the change, which is where a question about
            // "when did this role gain that permission" is answered.
            await using (var cmd = Sql(s, """
                delete from keel.role_permission
                 where role_id = @id and not (permission_code = any(@keep));
                """))
            {
                cmd.Parameters.AddWithValue("id", roleId);
                cmd.Parameters.AddWithValue("keep", wanted.ToArray());
                await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
            }
            await using (var cmd = Sql(s, """
                insert into keel.role_permission (role_id, permission_code)
                select @id, p from unnest(@want::text[]) p
                 where exists (select 1 from keel.permission x where x.code = p)
                on conflict do nothing;
                """))
            {
                cmd.Parameters.AddWithValue("id", roleId);
                cmd.Parameters.AddWithValue("want", wanted.ToArray());
                await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
            }

            await s.CommitAsync(HttpContext.RequestAborted);
        }
        catch (PostgresException e) when (e.SqlState == "23505")
        {
            FlashError = $"There is already a role with the code {Code}.";
            return Redirect(id is null ? "/setup/roles/new" : $"/setup/roles/{id}");
        }

        Flash = $"Saved {Name} with {wanted.Count} permission(s). It applies to " +
                "everyone holding the role on their next request.";
        return Redirect("/setup/roles");
    }

    private async Task LoadPermissionsAsync(TenantContext.Scope s, Guid? roleId)
    {
        await using var cmd = Sql(s, """
            select p.code, p.category, p.description,
                   exists (select 1 from keel.role_permission rp
                            where rp.permission_code = p.code
                              and rp.role_id = @r::uuid)
              from keel.permission p
             order by p.category, p.code;
            """);
        cmd.Parameters.AddWithValue("r", (object?)roleId ?? DBNull.Value);

        await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await r.ReadAsync(HttpContext.RequestAborted))
            Permissions.Add(new Perm(r.GetString(0), r.GetString(1), r.GetString(2),
                                     r.GetBoolean(3)));
    }
}
