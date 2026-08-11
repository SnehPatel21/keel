using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;

namespace Keel.Api.Pages.Safety;

/// <summary>
/// Deviations: excursions and abnormal conditions, from the moment they are
/// raised to the moment somebody signs that they are closed.
///
/// Closing one needs two things the database enforces rather than this screen:
/// a root cause and a corrective action must be recorded first, and the person
/// who investigated cannot be the person who verifies the closure. The second
/// is EU GMP Annex 11 cl.6 again — the same rule as verifying a reading, for
/// the same reason.
/// </summary>
public class DeviationsModel : ConsolePageModel
{
    protected override string RequiredPermission => "deviation.raise";

    public record Row(Guid Id, string Title, string Description, string Classification,
                      string Category, string Status, string? AssetCode,
                      DateTime OccurredFrom, string? RootCause, string? Corrective,
                      string RaisedBy, DateTime RaisedAt, string? CapaRef);
    public record Choice(Guid Id, string Code, string Name);

    public static readonly (string Code, string Label)[] Categories =
    [
        ("PROCESS", "Process excursion"),
        ("EQUIPMENT", "Equipment"),
        ("PROCEDURE", "Procedure not followed"),
        ("QUALITY", "Quality"),
        ("ENVIRONMENTAL", "Environmental"),
        ("SAFETY", "Safety"),
        ("OTHER", "Other"),
    ];

    public List<Row> Rows { get; } = [];
    public List<Choice> Assets { get; } = [];
    public bool ShowClosed { get; private set; }

    public async Task OnGetAsync(bool closed)
    {
        ShowClosed = closed;
        await using var s = await OpenAsync();

        await using (var cmd = Sql(s, """
            select d.id, d.title, d.description, d.classification, d.category,
                   d.status, a.code, d.occurred_from_utc, d.root_cause,
                   d.corrective_action,
                   (select u.printed_name from keel.app_user u where u.id = d.raised_by),
                   d.raised_at, d.capa_ref
              from keel.deviation d
              left join keel.asset a on a.id = d.asset_id
             where (@all or d.status not in ('CLOSED','CANCELLED'))
             order by case d.classification when 'CRITICAL' then 0
                                            when 'MAJOR' then 1 else 2 end,
                      d.occurred_from_utc desc
             limit 200;
            """))
        {
            cmd.Parameters.AddWithValue("all", closed);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
            {
                Rows.Add(new Row(r.GetGuid(0), r.GetString(1), r.GetString(2),
                    r.GetString(3), r.GetString(4), r.GetString(5),
                    r.IsDBNull(6) ? null : r.GetString(6), r.GetDateTime(7),
                    r.IsDBNull(8) ? null : r.GetString(8),
                    r.IsDBNull(9) ? null : r.GetString(9),
                    r.IsDBNull(10) ? "" : r.GetString(10), r.GetDateTime(11),
                    r.IsDBNull(12) ? null : r.GetString(12)));
            }
        }

        await using (var cmd = Sql(s,
            "select id, code, name from keel.asset where status = 'ACTIVE' order by path;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Assets.Add(new Choice(r.GetGuid(0), r.GetString(1), r.GetString(2)));
        }
    }

    public async Task<IActionResult> OnPostRaiseAsync()
    {
        var title = Request.Form["title"].ToString().Trim();
        var description = Request.Form["description"].ToString().Trim();
        var immediate = Request.Form["immediate"].ToString().Trim();
        var classification = Request.Form["classification"].ToString();
        var category = Request.Form["category"].ToString();
        var asset = Guid.TryParse(Request.Form["asset"], out var a) ? a : (Guid?)null;

        if (title.Length == 0 || description.Length == 0 || immediate.Length == 0)
        {
            FlashError = "A deviation needs a title, what happened, and what was " +
                         "done about it immediately.";
            return Redirect("/safety/deviations");
        }

        await using var s = await OpenAsync();
        await using (var cmd = Sql(s, """
            insert into keel.deviation
              (tenant_id, asset_id, occurred_from_utc, classification, category,
               title, description, immediate_action, raised_by, raised_by_printed_name)
            values (keel.current_tenant_id(), @a, now(), @cl, @cat, @t, @d, @i,
                    @by, @name);
            """))
        {
            cmd.Parameters.AddWithValue("a", (object?)asset ?? DBNull.Value);
            cmd.Parameters.AddWithValue("cl", classification);
            cmd.Parameters.AddWithValue("cat", category);
            cmd.Parameters.AddWithValue("t", title);
            cmd.Parameters.AddWithValue("d", description);
            cmd.Parameters.AddWithValue("i", immediate);
            cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
            cmd.Parameters.AddWithValue("name", CurrentUser.PrintedName);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);

        Flash = "Raised. It appears on every shift handover in that area until it is closed.";
        return Redirect("/safety/deviations");
    }

    /// <summary>The investigation: root cause and what will be done about it.</summary>
    public async Task<IActionResult> OnPostInvestigateAsync(Guid id)
    {
        var rootCause = Request.Form["rootCause"].ToString().Trim();
        var method = Request.Form["method"].ToString().Trim();
        var corrective = Request.Form["corrective"].ToString().Trim();
        var preventive = Request.Form["preventive"].ToString().Trim();
        var capa = Request.Form["capa"].ToString().Trim();

        if (rootCause.Length == 0 || corrective.Length == 0)
        {
            FlashError = "A root cause and a corrective action are both needed before " +
                         "this can be closed.";
            return Redirect("/safety/deviations");
        }

        await using var s = await OpenAsync();
        await using (var cmd = Sql(s, """
            update keel.deviation
               set root_cause = @rc, root_cause_method = @m,
                   corrective_action = @ca, preventive_action = @pa,
                   capa_ref = @capa,
                   status = case when status = 'OPEN' then 'INVESTIGATING' else status end
             where id = @id and status not in ('CLOSED','CANCELLED');
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            cmd.Parameters.AddWithValue("rc", rootCause);
            cmd.Parameters.AddWithValue("m", method.Length > 0 ? method : (object)DBNull.Value);
            cmd.Parameters.AddWithValue("ca", corrective);
            cmd.Parameters.AddWithValue("pa", preventive.Length > 0 ? preventive : (object)DBNull.Value);
            cmd.Parameters.AddWithValue("capa", capa.Length > 0 ? capa : (object)DBNull.Value);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);

        Flash = "Investigation saved. Somebody other than you now has to verify and close it.";
        return Redirect("/safety/deviations");
    }

    public async Task<IActionResult> OnPostCloseAsync(Guid id)
    {
        var password = Request.Form["password"].ToString();
        var auth = HttpContext.RequestServices.GetRequiredService<ConsoleAuth>();
        var u = CurrentUser!;

        var components = new List<string> { "userid" };
        if (!u.InContinuousSession || password.Length > 0)
        {
            if (password.Length == 0 ||
                !await auth.VerifyPasswordAsync(u.TenantId, u.UserId, password,
                                                HttpContext.RequestAborted))
            {
                FlashError = "That password is not correct. Nothing has been signed.";
                return Redirect("/safety/deviations");
            }
            components.Add("password");
        }

        await using var s = await OpenAsync();
        await using var cmd = Sql(s, """
            select (r).status, (r).deny_message
              from keel.close_deviation(@id, @u, 'PASSWORD', @c) as r;
            """);
        cmd.Parameters.AddWithValue("id", id);
        cmd.Parameters.AddWithValue("u", u.UserId);
        cmd.Parameters.AddWithValue("c", components.ToArray());

        string status = "", deny = "";
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            if (await r.ReadAsync(HttpContext.RequestAborted))
            {
                status = r.GetString(0);
                deny = r.IsDBNull(1) ? "" : r.GetString(1);
            }
        }
        await s.CommitAsync(HttpContext.RequestAborted);

        if (status == "SIGNED") Flash = "Closed, and verified by somebody other than the investigator.";
        else FlashError = deny.Length > 0 ? deny : "The signature was refused.";
        return Redirect("/safety/deviations");
    }
}
