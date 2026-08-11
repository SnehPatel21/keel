using Keel.Api.Console;

namespace Keel.Api.Pages.Setup;

/// <summary>
/// The people who use the system.
///
/// Two rules from 21 CFR Part 11 shape this whole screen, and both are
/// enforced below it rather than by it.
///
/// 11.100(a): a username is unique to one person and is <em>never reused or
/// reassigned</em>. So users are deactivated, never deleted, and the database
/// keeps a reservation of every username that has ever existed. No
/// administrator can free one up — there is no button for it because there is
/// no mechanism for it.
///
/// 11.100(b): identity is verified before an electronic signature is assigned.
/// That verification is a fact about a person recorded by another person, so
/// it is captured with who did it and when, and a user without it cannot sign.
/// </summary>
public class UsersModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.users";

    public record Row(Guid Id, string Username, string PrintedName, string? Email,
                      string Status, bool HasPassword, bool IdentityVerified,
                      bool PolicyAccepted, string Roles, DateTime? LastSignIn,
                      bool Locked);

    public List<Row> Rows { get; } = [];
    public bool ShowInactive { get; private set; }

    public async Task OnGetAsync(bool inactive)
    {
        ShowInactive = inactive;
        await using var s = await OpenAsync();

        await using var cmd = Sql(s, """
            select u.id, u.username, u.printed_name, u.email, u.status,
                   u.password_hash is not null,
                   u.identity_verified_at is not null,
                   u.esig_policy_accepted_at is not null,
                   coalesce((select string_agg(r.name, ', ' order by r.name)
                               from keel.user_role ur
                               join keel.role r on r.id = ur.role_id
                              where ur.user_id = u.id and ur.revoked_at is null), ''),
                   (select max(se.created_at) from keel.user_session se
                     where se.user_id = u.id),
                   u.locked_until is not null and u.locked_until > now()
              from keel.app_user u
             where (@all or u.status <> 'DEACTIVATED')
             order by u.status, u.printed_name;
            """);
        cmd.Parameters.AddWithValue("all", inactive);

        await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await r.ReadAsync(HttpContext.RequestAborted))
        {
            Rows.Add(new Row(r.GetGuid(0), r.GetString(1), r.GetString(2),
                r.IsDBNull(3) ? null : r.GetString(3), r.GetString(4),
                r.GetBoolean(5), r.GetBoolean(6), r.GetBoolean(7), r.GetString(8),
                r.IsDBNull(9) ? null : r.GetDateTime(9), r.GetBoolean(10)));
        }
    }
}
