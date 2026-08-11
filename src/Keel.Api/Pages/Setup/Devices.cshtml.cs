using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;

namespace Keel.Api.Pages.Setup;

/// <summary>
/// Registered devices and their tokens.
///
/// The token is shown exactly once, on the screen that issues it, and then
/// never again — only its SHA-256 reaches the database. That is not caution
/// for its own sake: a token an administrator can look up later is a token an
/// administrator can be phished for, and a stolen device token submits
/// records under somebody's name.
///
/// It follows that "I lost it" is not recoverable, and should not be. Revoke
/// and issue a new one; the device re-registers in a minute, and the old token
/// stops working the moment you press the button.
/// </summary>
public class DevicesModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.devices";

    public record Row(Guid Id, string Label, string? Platform, string Status,
                      string? Asset, int ActiveTokens, DateTime? LastUsed,
                      int Operations);
    public record Choice(Guid Id, string Code, string Name);

    public List<Row> Rows { get; } = [];
    public List<Choice> Assets { get; } = [];
    public List<Choice> Users { get; } = [];

    /// <summary>Shown once, immediately after issuing. Never stored.</summary>
    [TempData] public string? IssuedToken { get; set; }
    [TempData] public string? IssuedFor { get; set; }

    public async Task OnGetAsync()
    {
        await using var s = await OpenAsync();

        await using (var cmd = Sql(s, """
            select d.id, d.label, d.platform, d.status, a.code,
                   (select count(*) from keel.device_token t
                     where t.device_id = d.id and t.revoked_at is null
                       and t.expires_at > now()),
                   (select max(t.last_used_at) from keel.device_token t
                     where t.device_id = d.id),
                   (select count(*) from keel.operation_receipt o
                     where o.device_id = d.id)
              from keel.device d
              left join keel.asset a on a.id = d.assigned_asset_id
             order by d.label;
            """))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Rows.Add(new Row(r.GetGuid(0), r.GetString(1),
                    r.IsDBNull(2) ? null : r.GetString(2), r.GetString(3),
                    r.IsDBNull(4) ? null : r.GetString(4),
                    (int)r.GetInt64(5),
                    r.IsDBNull(6) ? null : r.GetDateTime(6),
                    (int)r.GetInt64(7)));
        }

        await using (var cmd = Sql(s,
            "select id, code, name from keel.asset where status = 'ACTIVE' order by path;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Assets.Add(new Choice(r.GetGuid(0), r.GetString(1), r.GetString(2)));
        }

        await using (var cmd = Sql(s,
            "select id, username, printed_name from keel.app_user " +
            "where status = 'ACTIVE' order by printed_name;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Users.Add(new Choice(r.GetGuid(0), r.GetString(1), r.GetString(2)));
        }
    }

    public async Task<IActionResult> OnPostRegisterAsync()
    {
        var label = Request.Form["label"].ToString().Trim();
        var platform = Request.Form["platform"].ToString().Trim();
        var asset = Guid.TryParse(Request.Form["asset"], out var a) ? a : (Guid?)null;

        if (label.Length == 0)
        {
            FlashError = "Give it a label somebody can recognise on a shelf.";
            return Redirect("/setup/devices");
        }

        await using var s = await OpenAsync();
        await using (var cmd = Sql(s, """
            insert into keel.device (id, tenant_id, label, platform,
                                     assigned_asset_id, registered_by)
            values (@id, keel.current_tenant_id(), @l, @p, @a, @by);
            """))
        {
            cmd.Parameters.AddWithValue("id", Guid.CreateVersion7());
            cmd.Parameters.AddWithValue("l", label);
            cmd.Parameters.AddWithValue("p", platform.Length > 0 ? platform : (object)DBNull.Value);
            cmd.Parameters.AddWithValue("a", (object?)asset ?? DBNull.Value);
            cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);

        Flash = $"Registered {label}. It cannot sync until you issue it a token.";
        return Redirect("/setup/devices");
    }

    public async Task<IActionResult> OnPostIssueAsync(Guid deviceId)
    {
        var actor = Guid.TryParse(Request.Form["actor"], out var u) ? u : (Guid?)null;
        if (actor is null)
        {
            FlashError = "Say which person's readings this device submits. Every " +
                         "record needs somebody's name on it.";
            return Redirect("/setup/devices");
        }

        var (token, hash) = Passwords.NewDeviceToken();

        await using var s = await OpenAsync();
        await using (var cmd = Sql(s,
            "select keel.issue_device_token(@d, @h, @a, @by);"))
        {
            cmd.Parameters.AddWithValue("d", deviceId);
            cmd.Parameters.AddWithValue("h", hash);
            cmd.Parameters.AddWithValue("a", actor.Value);
            cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }

        string label = "";
        await using (var cmd = Sql(s, "select label from keel.device where id = @d;"))
        {
            cmd.Parameters.AddWithValue("d", deviceId);
            label = (await cmd.ExecuteScalarAsync(HttpContext.RequestAborted)) as string ?? "";
        }

        await s.CommitAsync(HttpContext.RequestAborted);

        IssuedToken = token;
        IssuedFor = label;
        return Redirect("/setup/devices");
    }

    public async Task<IActionResult> OnPostRevokeAsync(Guid deviceId)
    {
        var reason = Request.Form["reason"].ToString().Trim();
        if (reason.Length == 0)
        {
            FlashError = "Say why. A revoked token is a security event and it is recorded.";
            return Redirect("/setup/devices");
        }

        await using var s = await OpenAsync();
        await using (var cmd = Sql(s, "select keel.revoke_device_tokens(@d, @by, @r);"))
        {
            cmd.Parameters.AddWithValue("d", deviceId);
            cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
            cmd.Parameters.AddWithValue("r", reason);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);

        Flash = "Revoked. That device stops syncing on its next attempt, and it " +
                "keeps whatever it has not sent — nothing is lost.";
        return Redirect("/setup/devices");
    }
}
