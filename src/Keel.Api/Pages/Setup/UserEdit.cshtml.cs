using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;
using Npgsql;

namespace Keel.Api.Pages.Setup;

/// <summary>
/// One person: who they are, what they may do, and whether they can sign.
///
/// Four separate actions, each its own form, because they are four different
/// decisions and a single Save that did all of them would let somebody verify
/// an identity by accident while fixing a typo in an email address.
/// </summary>
public class UserEditModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.users";

    /// <summary>
    /// The e-signature accountability policy version people accept.
    ///
    /// 11.10(j) requires a written policy holding individuals accountable for
    /// actions taken under their electronic signature. Recording WHICH version
    /// somebody accepted matters, because the policy will be revised and
    /// "they accepted the policy" stops being a useful sentence the moment
    /// there are two of them.
    /// </summary>
    public const string PolicyVersion = "v1";

    public record RoleOption(Guid Id, string Code, string Name, bool Held, int Permissions);

    public Guid? Id { get; private set; }
    public bool IsNew => Id is null;

    public string Username { get; private set; } = "";
    public string PrintedName { get; private set; } = "";
    public string? Email { get; private set; }
    public string? EmployeeId { get; private set; }
    public string Status { get; private set; } = "ACTIVE";
    public bool HasPassword { get; private set; }
    public bool MustChange { get; private set; }
    public DateTime? IdentityVerifiedAt { get; private set; }
    public string? IdentityVerifiedBy { get; private set; }
    public string? IdentityEvidence { get; private set; }
    public DateTime? PolicyAcceptedAt { get; private set; }
    public string? PolicyAcceptedVersion { get; private set; }
    public bool Locked { get; private set; }

    public List<RoleOption> Roles { get; } = [];

    public bool CanSign => HasPassword && IdentityVerifiedAt is not null
                                       && PolicyAcceptedAt is not null;

    public async Task<IActionResult> OnGetAsync(Guid? id)
    {
        Id = id;
        await using var s = await OpenAsync();
        await LoadRolesAsync(s, id);

        if (id is null) return Page();
        return await LoadAsync(s, id.Value) ? Page() : NotFound();
    }

    // ---------------------------------------------------------------- create
    public async Task<IActionResult> OnPostCreateAsync()
    {
        var username = Request.Form["username"].ToString().Trim().ToLowerInvariant();
        var printedName = Request.Form["printedName"].ToString().Trim();
        var email = Blank(Request.Form["email"]);
        var employeeId = Blank(Request.Form["employeeId"]);

        if (username.Length == 0 || printedName.Length == 0)
        {
            FlashError = "A username and a printed name are both needed.";
            return Redirect("/setup/users/new");
        }

        var newId = Guid.CreateVersion7();
        await using var s = await OpenAsync();
        try
        {
            await using (var cmd = Sql(s, """
                insert into keel.app_user
                  (id, tenant_id, username, printed_name, email, employee_id,
                   status, created_by)
                values (@id, keel.current_tenant_id(), @u, @n, @e, @emp,
                        'INVITED', @by);
                """))
            {
                cmd.Parameters.AddWithValue("id", newId);
                cmd.Parameters.AddWithValue("u", username);
                cmd.Parameters.AddWithValue("n", printedName);
                cmd.Parameters.AddWithValue("e", (object?)email ?? DBNull.Value);
                cmd.Parameters.AddWithValue("emp", (object?)employeeId ?? DBNull.Value);
                cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
                await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
            }
            await s.CommitAsync(HttpContext.RequestAborted);
        }
        catch (PostgresException e) when (e.SqlState is "23505" or "23514")
        {
            // The username reservation is what produces this for a name that
            // belonged to somebody years ago, and its message says so better
            // than a paraphrase would.
            FlashError = e.MessageText.Contains("reserv", StringComparison.OrdinalIgnoreCase)
                ? e.MessageText
                : $"The username {username} is already taken, or has been used before " +
                  "and can never be issued again (21 CFR 11.100(a)).";
            return Redirect("/setup/users/new");
        }

        Flash = $"Created {printedName}. Next: set a password, verify their " +
                "identity, and give them a role.";
        return Redirect($"/setup/users/{newId}");
    }

    // ------------------------------------------------------------- details
    public async Task<IActionResult> OnPostDetailsAsync(Guid id)
    {
        var printedName = Request.Form["printedName"].ToString().Trim();
        if (printedName.Length == 0)
        {
            FlashError = "A printed name is required — it is what appears on records.";
            return Redirect($"/setup/users/{id}");
        }

        await using var s = await OpenAsync();
        await using (var cmd = Sql(s, """
            update keel.app_user
               set printed_name = @n, email = @e, employee_id = @emp
             where id = @id;
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            cmd.Parameters.AddWithValue("n", printedName);
            cmd.Parameters.AddWithValue("e", (object?)Blank(Request.Form["email"]) ?? DBNull.Value);
            cmd.Parameters.AddWithValue("emp", (object?)Blank(Request.Form["employeeId"]) ?? DBNull.Value);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);

        Flash = "Saved. Records already written keep the name they were written " +
                "with — that is deliberate.";
        return Redirect($"/setup/users/{id}");
    }

    // ------------------------------------------------------------- password
    public async Task<IActionResult> OnPostPasswordAsync(Guid id)
    {
        var pw = Request.Form["password"].ToString();
        var mustChange = Request.Form["mustChange"] == "on";

        if (pw.Length < 12)
        {
            FlashError = "At least 12 characters. This password is also the second " +
                         "component of their electronic signature.";
            return Redirect($"/setup/users/{id}");
        }

        // Hashed here, never in the database. The database stores the result
        // and has no way to compute it, so a dump of it is not a list of
        // passwords.
        var hash = Passwords.Hash(pw);

        await using var s = await OpenAsync();
        await using (var cmd = Sql(s, "select keel.set_user_password(@id, @h, @mc);"))
        {
            cmd.Parameters.AddWithValue("id", id);
            cmd.Parameters.AddWithValue("h", hash);
            cmd.Parameters.AddWithValue("mc", mustChange);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        // Setting a password on an invited account activates it.
        await using (var cmd = Sql(s,
            "update keel.app_user set status = 'ACTIVE' where id = @id and status = 'INVITED';"))
        {
            cmd.Parameters.AddWithValue("id", id);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);

        Flash = "Password set. Give it to them in person or over a channel you trust — " +
                "it is not emailed, because this system does not send it anywhere.";
        return Redirect($"/setup/users/{id}");
    }

    // ------------------------------------------------------------- identity
    public async Task<IActionResult> OnPostVerifyAsync(Guid id)
    {
        var evidence = Request.Form["evidence"].ToString().Trim();
        if (evidence.Length == 0)
        {
            FlashError = "Say what you checked. \"Verified\" with no evidence is not a record.";
            return Redirect($"/setup/users/{id}");
        }
        if (id == CurrentUser!.UserId)
        {
            // The whole point is that somebody else checked.
            FlashError = "You cannot verify your own identity. Ask another administrator.";
            return Redirect($"/setup/users/{id}");
        }

        await using var s = await OpenAsync();
        await using (var cmd = Sql(s, """
            update keel.app_user
               set identity_verified_at = now(), identity_verified_by = @by,
                   identity_evidence_ref = @ev
             where id = @id;
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            cmd.Parameters.AddWithValue("by", CurrentUser.UserId);
            cmd.Parameters.AddWithValue("ev", evidence);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);

        Flash = "Identity verified, recorded against your name (21 CFR 11.100(b)).";
        return Redirect($"/setup/users/{id}");
    }

    public async Task<IActionResult> OnPostPolicyAsync(Guid id)
    {
        await using var s = await OpenAsync();
        await using (var cmd = Sql(s, """
            update keel.app_user
               set esig_policy_version = @v, esig_policy_accepted_at = now()
             where id = @id;
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            cmd.Parameters.AddWithValue("v", PolicyVersion);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);

        Flash = $"Recorded acceptance of the e-signature policy, {PolicyVersion}.";
        return Redirect($"/setup/users/{id}");
    }

    // ---------------------------------------------------------------- roles
    public async Task<IActionResult> OnPostRolesAsync(Guid id)
    {
        var wanted = Request.Form["role"].Select(v => Guid.Parse(v!)).ToHashSet();

        await using var s = await OpenAsync();

        // Revoked, not deleted. "This person used to hold that role" is a fact
        // an auditor asks about when they are looking at a signature from a
        // year ago.
        await using (var cmd = Sql(s, """
            update keel.user_role
               set revoked_at = now(), revoked_by = @by
             where user_id = @id and revoked_at is null
               and not (role_id = any(@keep));
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
            cmd.Parameters.AddWithValue("keep", wanted.ToArray());
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }

        await using (var cmd = Sql(s, """
            insert into keel.user_role (tenant_id, user_id, role_id, granted_by)
            select keel.current_tenant_id(), @id, r, @by
              from unnest(@want::uuid[]) r
             where not exists (select 1 from keel.user_role ur
                                where ur.user_id = @id and ur.role_id = r
                                  and ur.revoked_at is null);
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            cmd.Parameters.AddWithValue("by", CurrentUser.UserId);
            cmd.Parameters.AddWithValue("want", wanted.ToArray());
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }

        await s.CommitAsync(HttpContext.RequestAborted);
        Flash = "Roles updated. It takes effect on their next request, not their next sign-in.";
        return Redirect($"/setup/users/{id}");
    }

    // ----------------------------------------------------------- deactivate
    public async Task<IActionResult> OnPostDeactivateAsync(Guid id)
    {
        var reason = Request.Form["reason"].ToString().Trim();
        if (reason.Length == 0)
        {
            FlashError = "Say why. It goes on the record.";
            return Redirect($"/setup/users/{id}");
        }
        if (id == CurrentUser!.UserId)
        {
            FlashError = "You cannot deactivate yourself.";
            return Redirect($"/setup/users/{id}");
        }

        await using var s = await OpenAsync();
        await using (var cmd = Sql(s, """
            update keel.app_user
               set status = 'DEACTIVATED', deactivated_at = now(),
                   deactivated_by = @by, deactivation_reason = @r
             where id = @id and status <> 'DEACTIVATED';
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            cmd.Parameters.AddWithValue("by", CurrentUser.UserId);
            cmd.Parameters.AddWithValue("r", reason);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        // Their open sessions end now, not when they expire.
        await using (var cmd = Sql(s, """
            update keel.user_session
               set revoked_at = now(), revoked_reason = 'Account deactivated'
             where user_id = @id and revoked_at is null;
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);

        Flash = "Deactivated, and their sessions ended. Their records and " +
                "signatures are untouched, and their username stays reserved.";
        return Redirect("/setup/users?inactive=true");
    }

    // ----------------------------------------------------------------------
    private static string? Blank(string? v) =>
        string.IsNullOrWhiteSpace(v) ? null : v.Trim();

    private async Task<bool> LoadAsync(TenantContext.Scope s, Guid id)
    {
        await using var cmd = Sql(s, """
            select u.username, u.printed_name, u.email, u.employee_id, u.status,
                   u.password_hash is not null, u.password_must_change,
                   u.identity_verified_at,
                   (select v.printed_name from keel.app_user v
                     where v.id = u.identity_verified_by),
                   u.identity_evidence_ref,
                   u.esig_policy_accepted_at, u.esig_policy_version,
                   u.locked_until is not null and u.locked_until > now()
              from keel.app_user u where u.id = @id;
            """);
        cmd.Parameters.AddWithValue("id", id);
        await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        if (!await r.ReadAsync(HttpContext.RequestAborted)) return false;

        Username = r.GetString(0);
        PrintedName = r.GetString(1);
        Email = r.IsDBNull(2) ? null : r.GetString(2);
        EmployeeId = r.IsDBNull(3) ? null : r.GetString(3);
        Status = r.GetString(4);
        HasPassword = r.GetBoolean(5);
        MustChange = r.GetBoolean(6);
        IdentityVerifiedAt = r.IsDBNull(7) ? null : r.GetDateTime(7);
        IdentityVerifiedBy = r.IsDBNull(8) ? null : r.GetString(8);
        IdentityEvidence = r.IsDBNull(9) ? null : r.GetString(9);
        PolicyAcceptedAt = r.IsDBNull(10) ? null : r.GetDateTime(10);
        PolicyAcceptedVersion = r.IsDBNull(11) ? null : r.GetString(11);
        Locked = r.GetBoolean(12);
        return true;
    }

    private async Task LoadRolesAsync(TenantContext.Scope s, Guid? userId)
    {
        await using var cmd = Sql(s, """
            select r.id, r.code, r.name,
                   exists (select 1 from keel.user_role ur
                            where ur.role_id = r.id and ur.user_id = @u::uuid
                              and ur.revoked_at is null),
                   (select count(*) from keel.role_permission rp where rp.role_id = r.id)
              from keel.role r
             order by r.name;
            """);
        cmd.Parameters.AddWithValue("u", (object?)userId ?? DBNull.Value);

        await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await r.ReadAsync(HttpContext.RequestAborted))
            Roles.Add(new RoleOption(r.GetGuid(0), r.GetString(1), r.GetString(2),
                                     r.GetBoolean(3), (int)r.GetInt64(4)));
    }
}
