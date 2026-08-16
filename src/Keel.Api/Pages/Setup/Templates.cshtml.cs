using Keel.Api.Console;

namespace Keel.Api.Pages.Setup;

/// <summary>Checklist catalogue and its controlled form versions.</summary>
public class TemplatesModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.config";

    public async Task<Microsoft.AspNetCore.Mvc.IActionResult> OnPostCreateAsync()
    {
        var code = Request.Form["code"].ToString().Trim().ToLowerInvariant();
        var name = Request.Form["name"].ToString().Trim();
        var category = Request.Form["category"].ToString().Trim();
        var frequency = Request.Form["frequency"].ToString().Trim().ToUpperInvariant();
        if (frequency is not ("HOURLY" or "DAILY" or "WEEKLY" or "MONTHLY")) frequency = "DAILY";
        if (code.Length == 0 || name.Length == 0)
        {
            FlashError = "A code and checklist name are both needed.";
            return Redirect("/setup/templates");
        }
        var id = Guid.CreateVersion7();
        await using var s = await OpenAsync();
        try
        {
            await using var cmd = Sql(s, """
                insert into keel.template (id, tenant_id, code, name, category, frequency, created_by)
                values (@id, keel.current_tenant_id(), @code, @name, @category, @frequency, @by);
                """);
            cmd.Parameters.AddWithValue("id", id); cmd.Parameters.AddWithValue("code", code);
            cmd.Parameters.AddWithValue("name", name);
            cmd.Parameters.AddWithValue("category", category.Length > 0 ? category : (object)DBNull.Value);
            cmd.Parameters.AddWithValue("frequency", frequency); cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted); await s.CommitAsync(HttpContext.RequestAborted);
        }
        catch (Npgsql.PostgresException e) when (e.SqlState == "23505")
        {
            FlashError = $"There is already a checklist with the code {code}.";
            return Redirect("/setup/templates");
        }
        Flash = "Checklist created. Now add its fields and publish its first version.";
        return Redirect($"/setup/templates/{id}");
    }

    public record Version(Guid Id, int Number, string Status, int Parameters, int Sections, string Period, DateTime? ApprovedAt, string? ApprovedBy, int Entries);
    public record Template(Guid Id, string Code, string Name, string? Category, string Frequency, List<Version> Versions);
    public List<Template> Templates { get; } = [];

    public async Task OnGetAsync()
    {
        await using var s = await OpenAsync(); var byId = new Dictionary<Guid, Template>();
        await using (var cmd = Sql(s, "select id, code, name, category, frequency from keel.template order by frequency, name;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
            while (await r.ReadAsync(HttpContext.RequestAborted))
            {
                var t = new Template(r.GetGuid(0), r.GetString(1), r.GetString(2), r.IsDBNull(3) ? null : r.GetString(3), r.GetString(4), []);
                Templates.Add(t); byId[t.Id] = t;
            }
        await using var cmdVersions = Sql(s, """
            select tv.template_id, tv.id, tv.version, tv.status::text,
                   (select count(*) from keel.section sec join keel.template_parameter tp on tp.section_id = sec.id where sec.template_version_id = tv.id),
                   (select count(*) from keel.section sec where sec.template_version_id = tv.id), coalesce(tv.effective_period::text, ''), tv.approved_at,
                   (select u.printed_name from keel.app_user u where u.id = tv.approved_by),
                   (select count(*) from keel.log_entry e where e.template_version_id = tv.id)
              from keel.template_version tv order by tv.template_id, tv.version desc;
            """);
        await using var reader = await cmdVersions.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await reader.ReadAsync(HttpContext.RequestAborted))
            if (byId.TryGetValue(reader.GetGuid(0), out var t))
                t.Versions.Add(new Version(reader.GetGuid(1), reader.GetInt32(2), reader.GetString(3), (int)reader.GetInt64(4), (int)reader.GetInt64(5), reader.GetString(6), reader.IsDBNull(7) ? null : reader.GetDateTime(7), reader.IsDBNull(8) ? null : reader.GetString(8), (int)reader.GetInt64(9)));
    }
}