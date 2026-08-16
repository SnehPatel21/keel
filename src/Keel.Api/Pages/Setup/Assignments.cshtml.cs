using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;
using Npgsql;

namespace Keel.Api.Pages.Setup;

/// <summary>Assigns one checklist on one piece of equipment to one person.</summary>
public class AssignmentsModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.config";

    public record Choice(Guid Id, string Label);
    public record Row(Guid Id, string Person, string Checklist, string Frequency,
                      string Equipment, DateTime AssignedAt);

    public List<Choice> People { get; } = [];
    public List<Choice> Checklists { get; } = [];
    public List<Choice> Equipment { get; } = [];
    public List<Row> Rows { get; } = [];

    public async Task OnGetAsync()
    {
        await using var s = await OpenAsync();
        await LoadAsync(s);
    }

    public async Task<IActionResult> OnPostCreateAsync(Guid person, Guid checklist, Guid equipment)
    {
        await using var s = await OpenAsync();
        try
        {
            await using var cmd = Sql(s, """
                insert into keel.template_assignment
                  (tenant_id, template_id, asset_id, user_id, assigned_by)
                values (keel.current_tenant_id(), @template, @asset, @person, @by);
                """);
            cmd.Parameters.AddWithValue("template", checklist);
            cmd.Parameters.AddWithValue("asset", equipment);
            cmd.Parameters.AddWithValue("person", person);
            cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
            await s.CommitAsync(HttpContext.RequestAborted);
            Flash = "Checklist assigned.";
        }
        catch (PostgresException e) when (e.SqlState == "23505")
        {
            FlashError = "That person is already assigned this checklist for that equipment.";
        }
        return Redirect("/setup/assignments");
    }

    public async Task<IActionResult> OnPostRevokeAsync(Guid id)
    {
        await using var s = await OpenAsync();
        await using var cmd = Sql(s, """
            update keel.template_assignment
               set revoked_at = now(), revoked_by = @by, revoke_reason = 'Removed in setup'
             where id = @id and revoked_at is null;
            """);
        cmd.Parameters.AddWithValue("id", id);
        cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
        await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        await s.CommitAsync(HttpContext.RequestAborted);
        Flash = "Assignment removed.";
        return Redirect("/setup/assignments");
    }

    private async Task LoadAsync(TenantContext.Scope s)
    {
        await using (var cmd = Sql(s, "select id, printed_name from keel.app_user where status = 'ACTIVE' order by printed_name;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
            while (await r.ReadAsync(HttpContext.RequestAborted)) People.Add(new(r.GetGuid(0), r.GetString(1)));

        await using (var cmd = Sql(s, "select id, name || ' (' || lower(frequency) || ')' from keel.template order by frequency, name;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
            while (await r.ReadAsync(HttpContext.RequestAborted)) Checklists.Add(new(r.GetGuid(0), r.GetString(1)));

        await using (var cmd = Sql(s, "select id, code || ' - ' || name from keel.asset where status = 'ACTIVE' order by path;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
            while (await r.ReadAsync(HttpContext.RequestAborted)) Equipment.Add(new(r.GetGuid(0), r.GetString(1)));

        await using (var cmd = Sql(s, """
            select x.id, u.printed_name, t.name, t.frequency, a.code || ' - ' || a.name, x.assigned_at
              from keel.template_assignment x
              join keel.app_user u on u.id = x.user_id
              join keel.template t on t.id = x.template_id
              join keel.asset a on a.id = x.asset_id
             where x.revoked_at is null
             order by u.printed_name, t.frequency, t.name, a.path;
            """))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Rows.Add(new(r.GetGuid(0), r.GetString(1), r.GetString(2), r.GetString(3), r.GetString(4), r.GetDateTime(5)));
    }
}