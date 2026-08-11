using Keel.Api.Console;

namespace Keel.Api.Pages.Setup;

/// <summary>
/// Rounds and forms, and the versions of each.
///
/// Read-only, and that is the honest state of it rather than an oversight.
///
/// A version already in force is immutable — the database refuses to let its
/// content change, because a reading taken in March must render with March's
/// labels, units and limits forever. A change is therefore a NEW version, and
/// a new version becomes effective only when somebody OTHER than its author
/// signs it. That two-person rule is a constraint on the table, not a
/// convention in a screen.
///
/// Building an editor that respects all of that is a real piece of work —
/// draft, review, approve, publish, with an effective-from date and the old
/// version closed adjacent to it. Until it exists, `keel apply` and
/// `keel promote` do it properly from the config repository, and this screen
/// shows the result. A Save button that could not publish would be worse than
/// no Save button.
/// </summary>
public class TemplatesModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.config";

    /// <summary>
    /// Creating the template itself — the name and code a round is known by,
    /// separate from any version of its content. Versions are built on
    /// <see cref="TemplateEditModel"/>.
    /// </summary>
    public async Task<Microsoft.AspNetCore.Mvc.IActionResult> OnPostCreateAsync()
    {
        var code = Request.Form["code"].ToString().Trim().ToLowerInvariant();
        var name = Request.Form["name"].ToString().Trim();
        var category = Request.Form["category"].ToString().Trim();

        if (code.Length == 0 || name.Length == 0)
        {
            FlashError = "A code and a name are both needed.";
            return Redirect("/setup/templates");
        }

        var id = Guid.CreateVersion7();
        await using var s = await OpenAsync();
        try
        {
            await using var cmd = Sql(s, """
                insert into keel.template (id, tenant_id, code, name, category, created_by)
                values (@id, keel.current_tenant_id(), @c, @n, @cat, @by);
                """);
            cmd.Parameters.AddWithValue("id", id);
            cmd.Parameters.AddWithValue("c", code);
            cmd.Parameters.AddWithValue("n", name);
            cmd.Parameters.AddWithValue("cat",
                category.Length > 0 ? category : (object)DBNull.Value);
            cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
            await s.CommitAsync(HttpContext.RequestAborted);
        }
        catch (Npgsql.PostgresException e) when (e.SqlState == "23505")
        {
            FlashError = $"There is already a round with the code {code}.";
            return Redirect("/setup/templates");
        }

        Flash = "Created. Now build its first version.";
        return Redirect($"/setup/templates/{id}");
    }

    public record Version(Guid Id, int Number, string Status, int Parameters,
                          int Sections, string Period, DateTime? ApprovedAt,
                          string? ApprovedBy, int Entries);
    public record Template(Guid Id, string Code, string Name, string? Category,
                           List<Version> Versions);

    public List<Template> Templates { get; } = [];

    public async Task OnGetAsync()
    {
        await using var s = await OpenAsync();

        var byId = new Dictionary<Guid, Template>();
        await using (var cmd = Sql(s,
            "select id, code, name, category from keel.template order by name;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
            {
                var t = new Template(r.GetGuid(0), r.GetString(1), r.GetString(2),
                    r.IsDBNull(3) ? null : r.GetString(3), []);
                Templates.Add(t);
                byId[t.Id] = t;
            }
        }

        await using (var cmd = Sql(s, """
            select tv.template_id, tv.id, tv.version, tv.status::text,
                   (select count(*) from keel.section sec
                     join keel.template_parameter tp on tp.section_id = sec.id
                    where sec.template_version_id = tv.id),
                   (select count(*) from keel.section sec
                    where sec.template_version_id = tv.id),
                   coalesce(tv.effective_period::text, ''),
                   tv.approved_at,
                   (select u.printed_name from keel.app_user u where u.id = tv.approved_by),
                   (select count(*) from keel.log_entry e
                     where e.template_version_id = tv.id)
              from keel.template_version tv
             order by tv.template_id, tv.version desc;
            """))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
            {
                if (byId.TryGetValue(r.GetGuid(0), out var t))
                    t.Versions.Add(new Version(r.GetGuid(1), r.GetInt32(2), r.GetString(3),
                        (int)r.GetInt64(4), (int)r.GetInt64(5), r.GetString(6),
                        r.IsDBNull(7) ? null : r.GetDateTime(7),
                        r.IsDBNull(8) ? null : r.GetString(8),
                        (int)r.GetInt64(9)));
            }
        }
    }
}
