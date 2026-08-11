using Keel.Api.Console;

namespace Keel.Api.Pages.Setup;

/// <summary>
/// Roles: the only place a permission is ever granted.
///
/// Nothing in Keel grants a permission directly to a person. That is not
/// squeamishness about an extra table — it is what makes "who can approve a
/// record" a question you answer by reading five role definitions rather than
/// by auditing four hundred users. IEC 62443-4-1 asks for an account and role
/// matrix as a shippable document; this screen is that document, generated
/// from the thing it describes rather than maintained beside it.
/// </summary>
public class RolesModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.roles";

    public record Row(Guid Id, string Code, string Name, int Permissions, int Holders);

    public List<Row> Rows { get; } = [];

    public async Task OnGetAsync()
    {
        await using var s = await OpenAsync();
        await using var cmd = Sql(s, """
            select r.id, r.code, r.name,
                   (select count(*) from keel.role_permission rp where rp.role_id = r.id),
                   (select count(*) from keel.user_role ur
                     where ur.role_id = r.id and ur.revoked_at is null)
              from keel.role r order by r.name;
            """);
        await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await r.ReadAsync(HttpContext.RequestAborted))
            Rows.Add(new Row(r.GetGuid(0), r.GetString(1), r.GetString(2),
                             (int)r.GetInt64(3), (int)r.GetInt64(4)));
    }
}
