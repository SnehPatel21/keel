using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;

namespace Keel.Api.Pages.Safety;

/// <summary>
/// The override register: every protection currently defeated.
///
/// This is the top shift-handover item in the process industries and almost
/// nothing in the mid-market has it. What makes it a register rather than a
/// list is the four things recorded together: who authorised it, what
/// compensating measure stands in for the protection while it is off, when
/// the authorisation expires, and — when it comes off — who verified the
/// protection was actually restored.
///
/// An override that outlives its expiry escalates and blocks the shift
/// handover. That is the whole point: a bypass nobody is chasing is how a
/// temporary measure becomes permanent.
/// </summary>
public class OverridesModel : ConsolePageModel
{
    protected override string RequiredPermission => "override.request";

    /// <summary>
    /// The kinds the database accepts, and only those. Writing a plausible
    /// list here instead of reading the schema's produced a form whose every
    /// submission failed a check constraint — the constraint was right and the
    /// screen was wrong, which is the correct way round but still a bug.
    /// </summary>
    public static readonly (string Code, string Label)[] Kinds =
    [
        ("BYPASS", "Bypass — protection removed from service"),
        ("INHIBIT", "Inhibit — signal suppressed at the logic solver"),
        ("FORCE", "Force — I/O held at a value"),
        ("DEFEAT", "Defeat — mechanical (chain, gag, blind)"),
        ("MOS", "Maintenance override switch"),
        ("ALARM_SUPPRESS", "Alarm suppressed"),
    ];

    public record Row(Guid Id, string AssetCode, string FunctionRef, string FunctionName,
                      string Kind, string Status, string Reason, string Compensating,
                      string RequestedBy, DateTime RequestedAt,
                      string? AuthorisedBy, DateTime? AuthorisedAt,
                      DateTime ExpiresAt, bool IsOverdue, decimal HoursOverdue,
                      int Extensions, int MaxExtensions, string? MocRef);
    public record Choice(Guid Id, string Code, string Name);

    public List<Row> Rows { get; } = [];
    public List<Choice> Assets { get; } = [];

    public int Overdue => Rows.Count(r => r.IsOverdue);

    public async Task OnGetAsync()
    {
        await using var s = await OpenAsync();
        await LoadAsync(s);
    }

    /// <summary>
    /// Requesting one. Deliberately not the same act as authorising it: the
    /// person who needs a protection bypassed to get work done is rarely the
    /// person who should decide the plant is safe without it.
    /// </summary>
    public async Task<IActionResult> OnPostRequestAsync()
    {
        var asset = Guid.TryParse(Request.Form["asset"], out var a) ? a : Guid.Empty;
        var functionRef = Request.Form["functionRef"].ToString().Trim();
        var functionName = Request.Form["functionName"].ToString().Trim();
        var kind = Request.Form["kind"].ToString();
        var reason = Request.Form["reason"].ToString().Trim();
        var compensating = Request.Form["compensating"].ToString().Trim();
        var mocRef = Request.Form["mocRef"].ToString().Trim();
        var hours = int.TryParse(Request.Form["hours"], out var h) ? h : 8;

        if (asset == Guid.Empty || functionRef.Length == 0 || reason.Length == 0)
        {
            FlashError = "Equipment, the function being bypassed, and a reason are all needed.";
            return Redirect("/safety/overrides");
        }
        if (compensating.Length == 0)
        {
            // The single most important field on the form. A bypass with no
            // compensating measure is an unprotected plant, and writing down
            // what stands in its place is what turns a request into a
            // decision somebody can actually take.
            FlashError = "Say what is compensating for the protection while it is off. " +
                         "A bypass with nothing standing in for it is not a control, " +
                         "it is an unprotected plant.";
            return Redirect("/safety/overrides");
        }
        if (hours is < 1 or > 720)
        {
            FlashError = "Choose an expiry between an hour and 30 days.";
            return Redirect("/safety/overrides");
        }

        await using var s = await OpenAsync();
        await using (var cmd = Sql(s, """
            insert into keel.override_register
              (tenant_id, asset_id, function_ref, function_name, kind, reason,
               compensating_measures, moc_ref, requested_by,
               requested_by_printed_name, expires_at)
            values (keel.current_tenant_id(), @a, @fr, @fn, @k, @r, @c, @m,
                    @by, @name, now() + make_interval(hours => @h));
            """))
        {
            cmd.Parameters.AddWithValue("a", asset);
            cmd.Parameters.AddWithValue("fr", functionRef);
            cmd.Parameters.AddWithValue("fn", functionName.Length > 0 ? functionName : functionRef);
            cmd.Parameters.AddWithValue("k", kind);
            cmd.Parameters.AddWithValue("r", reason);
            cmd.Parameters.AddWithValue("c", compensating);
            cmd.Parameters.AddWithValue("m", mocRef.Length > 0 ? mocRef : (object)DBNull.Value);
            cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
            cmd.Parameters.AddWithValue("name", CurrentUser.PrintedName);
            cmd.Parameters.AddWithValue("h", hours);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);

        Flash = "Requested. It does nothing until somebody with the authority signs for it.";
        return Redirect("/safety/overrides");
    }

    public async Task<IActionResult> OnPostAuthoriseAsync(Guid id)
        => await SignAsync(id, "authorise_override",
                           "Authorised. The clock is running and it will escalate at expiry.");

    public async Task<IActionResult> OnPostRemoveAsync(Guid id)
        => await SignAsync(id, "remove_override",
                           "Removed. The protection is back in service.");

    /// <summary>
    /// Extending, with a limit. An override that can be extended forever is a
    /// permanent change wearing a temporary label, so the count is recorded
    /// and capped, and each extension needs its own reason.
    /// </summary>
    public async Task<IActionResult> OnPostExtendAsync(Guid id)
    {
        var reason = Request.Form["reason"].ToString().Trim();
        var hours = int.TryParse(Request.Form["hours"], out var h) ? h : 8;

        if (reason.Length == 0)
        {
            FlashError = "An extension needs its own reason. \"Still needed\" is not one.";
            return Redirect("/safety/overrides");
        }

        await using var s = await OpenAsync();
        string result;
        await using (var cmd = Sql(s,
            "select keel.extend_override(@id, @u, now() + make_interval(hours => @h), @r);"))
        {
            cmd.Parameters.AddWithValue("id", id);
            cmd.Parameters.AddWithValue("u", CurrentUser!.UserId);
            cmd.Parameters.AddWithValue("h", hours);
            cmd.Parameters.AddWithValue("r", reason);
            result = (await cmd.ExecuteScalarAsync(HttpContext.RequestAborted)) as string ?? "";
        }
        await s.CommitAsync(HttpContext.RequestAborted);

        if (result is "EXTENDED") Flash = "Extended.";
        else FlashError = $"Refused: {result}";
        return Redirect("/safety/overrides");
    }

    private async Task<IActionResult> SignAsync(Guid id, string fn, string okMessage)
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
                return Redirect("/safety/overrides");
            }
            components.Add("password");
        }

        await using var s = await OpenAsync();
        await using var cmd = Sql(s, $"""
            select (r).status, (r).deny_message
              from keel.{fn}(@id, @u, 'PASSWORD', @c) as r;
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

        // Committed either way — a refused signature leaves its own audit row.
        await s.CommitAsync(HttpContext.RequestAborted);

        if (status == "SIGNED") Flash = okMessage;
        else FlashError = deny.Length > 0 ? deny : "The signature was refused.";
        return Redirect("/safety/overrides");
    }

    private async Task LoadAsync(TenantContext.Scope s)
    {
        await using (var cmd = Sql(s, """
            select o.id, o.asset_code, o.function_ref, o.function_name, o.kind,
                   o.status, o.reason, o.compensating_measures,
                   o.requested_by_printed_name, o.requested_at,
                   o.authorised_by_printed_name, o.authorised_at,
                   o.expires_at, o.is_overdue, o.hours_overdue,
                   o.extension_count, o.max_extensions, o.moc_ref
              from keel.override_active o
             order by o.is_overdue desc, o.expires_at;
            """))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
            {
                Rows.Add(new Row(r.GetGuid(0), r.GetString(1), r.GetString(2), r.GetString(3),
                    r.GetString(4), r.GetString(5), r.GetString(6), r.GetString(7),
                    r.GetString(8), r.GetDateTime(9),
                    r.IsDBNull(10) ? null : r.GetString(10),
                    r.IsDBNull(11) ? null : r.GetDateTime(11),
                    r.GetDateTime(12), r.GetBoolean(13), r.GetDecimal(14),
                    r.GetInt16(15), r.GetInt16(16),
                    r.IsDBNull(17) ? null : r.GetString(17)));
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
}
