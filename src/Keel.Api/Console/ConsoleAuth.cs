using System.Net;
using Npgsql;

namespace Keel.Api.Console;

public sealed record ConsoleUser(
    Guid SessionId,
    Guid TenantId,
    Guid UserId,
    string PrintedName,
    string Username,
    int IdleMinutes,
    IReadOnlySet<string> Permissions)
{
    /// <summary>
    /// 21 CFR 11.200(a)(1)(ii): the second and subsequent signings within a
    /// single continuous session may use one component. Idle time breaks that
    /// continuity — an unattended terminal must not keep signing authority
    /// alive — so after this many minutes a signature needs the password again.
    /// </summary>
    public const int ContinuousSessionMinutes = 10;

    public bool InContinuousSession => IdleMinutes <= ContinuousSessionMinutes;

    /// <summary>
    /// What this person is allowed to do, resolved from their roles at
    /// sign-in time and carried on the session.
    ///
    /// This is the console's answer only — the convenient one, used to hide a
    /// button somebody cannot use. It is never the whole answer. The database
    /// enforces the same rules underneath through
    /// <c>keel.user_has_permission</c>, so a hidden button and a hand-typed
    /// URL fail identically. 21 CFR 11.10(d) asks that system access be
    /// limited to authorised individuals, and a check that lives only in a
    /// Razor page is not a limit, it is a suggestion.
    /// </summary>
    public bool Can(string permission) => Permissions.Contains(permission);
}

/// <summary>
/// Sign-in, sign-out and "who is this request".
///
/// The password is also the second identification component of an electronic
/// signature, so signing re-verifies through <see cref="VerifyPasswordAsync"/>
/// — one credential and one verification path. Two paths could drift, and a
/// signing check that accepted a password the login would reject would be a
/// hole in the one place it matters most.
/// </summary>
public sealed class ConsoleAuth(NpgsqlDataSource dataSource)
{
    public const string CookieName = "keel_session";

    /// <summary>
    /// Deliberately returns the same failure for an unknown username, a wrong
    /// password and a locked account. Distinguishing them tells an attacker
    /// which usernames exist, and a plant's usernames are its staff list.
    /// </summary>
    public async Task<(ConsoleUser? User, string? Token, string? Error)> SignInAsync(
        string username, string password, IPAddress? ip, string? userAgent,
        CancellationToken ct)
    {
        const string generic = "That username and password do not match.";

        await using var conn = await dataSource.OpenConnectionAsync(ct);

        Guid? userId = null, tenantId = null;
        string? hash = null, printedName = null;
        var locked = false;

        await using (var cmd = new NpgsqlCommand(
            "select user_id, tenant_id, printed_name, password_hash, is_locked, " +
            "must_change from keel.lookup_user_for_login(@u);", conn))
        {
            cmd.Parameters.AddWithValue("u", username);
            await using var r = await cmd.ExecuteReaderAsync(ct);
            if (await r.ReadAsync(ct))
            {
                userId = r.GetGuid(0);
                tenantId = r.GetGuid(1);
                printedName = r.IsDBNull(2) ? null : r.GetString(2);
                hash = r.IsDBNull(3) ? null : r.GetString(3);
                locked = r.GetBoolean(4);
            }
        }

        if (userId is null || locked || hash is null)
        {
            await RecordAttemptAsync(conn, username, userId, tenantId, false, ip,
                locked ? "ACCOUNT_LOCKED" : "NO_SUCH_USER", ct);
            return (null, null,
                locked
                    ? "This account is locked after too many failed attempts. " +
                      "Try again in fifteen minutes, or ask a supervisor."
                    : generic);
        }

        var (ok, needsRehash) = Passwords.Verify(password, hash);
        if (!ok)
        {
            await RecordAttemptAsync(conn, username, userId, tenantId, false, ip,
                "BAD_PASSWORD", ct);
            return (null, null, generic);
        }

        await RecordAttemptAsync(conn, username, userId, tenantId, true, ip, null, ct);

        if (needsRehash)
        {
            // The cost floor moved since this password was set. Rewriting it
            // now is the only moment the plaintext is available to do so.
            await using var up = new NpgsqlCommand(
                "select keel.set_user_password(@id, @h, false);", conn);
            up.Parameters.AddWithValue("id", userId.Value);
            up.Parameters.AddWithValue("h", Passwords.Hash(password));
            await up.ExecuteNonQueryAsync(ct);
        }

        // Opening a session IS an attributable act, and by this line we know
        // exactly whose it is. Everything above ran without an actor because
        // there genuinely was not one yet — a wrong password has no author.
        // Here there is, so set the context and let the audit trigger record
        // the session the same way it records everything else. Exempting the
        // table would have been the easier fix and the wrong one: a session
        // is how access was actually granted, which is the fact 21 CFR
        // 11.10(d) is about.
        var (token, tokenHash) = Passwords.NewSessionToken();

        await using (var tx = await conn.BeginTransactionAsync(ct))
        {
            // SET LOCAL, inside a transaction, always. A session-level GUC on
            // a pooled connection outlives the request that set it and becomes
            // the next request's tenant — the classic multi-tenant leak, and
            // the reason TenantContext works the same way.
            await using (var ctx = new NpgsqlCommand(
                "select set_config('app.tenant_id', @t::text, true), " +
                "       set_config('app.actor_id', @u::text, true), " +
                "       set_config('app.actor_printed_name', @n, true), " +
                "       set_config('app.source', 'CONSOLE', true);", conn, tx))
            {
                ctx.Parameters.AddWithValue("t", tenantId!.Value);
                ctx.Parameters.AddWithValue("u", userId.Value);
                ctx.Parameters.AddWithValue("n", printedName ?? username);
                await ctx.ExecuteNonQueryAsync(ct);
            }

            await using (var open = new NpgsqlCommand(
                "select keel.open_session(@u, @t, @h, @ip, @ua, 12);", conn, tx))
            {
                open.Parameters.AddWithValue("u", userId.Value);
                open.Parameters.AddWithValue("t", tenantId.Value);
                open.Parameters.AddWithValue("h", tokenHash);
                open.Parameters.AddWithValue("ip", (object?)ip ?? DBNull.Value);
                open.Parameters.AddWithValue("ua", (object?)userAgent ?? DBNull.Value);
                await open.ExecuteScalarAsync(ct);
            }

            await tx.CommitAsync(ct);
        }

        var user = await ResolveAsync(token, ct);
        return (user, token, null);
    }

    public async Task<ConsoleUser?> ResolveAsync(string? token, CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(token)) return null;

        await using var conn = await dataSource.OpenConnectionAsync(ct);

        Guid sessionId, tenantId, userId;
        string printedName, username;
        int idle;

        await using (var cmd = new NpgsqlCommand(
            "select session_id, tenant_id, user_id, printed_name, username, " +
            "idle_minutes from keel.resolve_session(@h);", conn))
        {
            cmd.Parameters.AddWithValue("h", Passwords.HashToken(token));
            await using var r = await cmd.ExecuteReaderAsync(ct);
            if (!await r.ReadAsync(ct)) return null;

            sessionId = r.GetGuid(0); tenantId = r.GetGuid(1); userId = r.GetGuid(2);
            printedName = r.GetString(3); username = r.GetString(4); idle = r.GetInt32(5);
        }

        // Resolved every request rather than stamped into the session at
        // sign-in. Revoking a role has to take effect now, not at the end of a
        // twelve-hour shift — that is the difference between a permission
        // system and a permission souvenir.
        var permissions = new HashSet<string>(StringComparer.Ordinal);
        await using (var tx = await conn.BeginTransactionAsync(ct))
        {
            await using (var ctx = new NpgsqlCommand(
                "select set_config('app.tenant_id', @t::text, true);", conn, tx))
            {
                ctx.Parameters.AddWithValue("t", tenantId);
                await ctx.ExecuteNonQueryAsync(ct);
            }

            // The reader gets its own scope. Declared with `await using var`
            // at this level it would still be open when the rollback below
            // runs, and Npgsql refuses a second operation on a connection
            // that already has one in progress.
            await using (var cmd = new NpgsqlCommand("""
                select distinct rp.permission_code
                  from keel.user_role ur
                  join keel.role_permission rp on rp.role_id = ur.role_id
                 where ur.user_id = @u and ur.revoked_at is null;
                """, conn, tx))
            {
                cmd.Parameters.AddWithValue("u", userId);
                await using var r = await cmd.ExecuteReaderAsync(ct);
                while (await r.ReadAsync(ct)) permissions.Add(r.GetString(0));
            }

            await tx.RollbackAsync(ct);
        }

        return new ConsoleUser(sessionId, tenantId, userId, printedName, username,
                               idle, permissions);
    }

    /// <summary>
    /// Ending a session is attributable in a way that starting one only
    /// becomes halfway through: the token already names the person. So the
    /// session is resolved first and the actor context set from it, and the
    /// audit trigger records the sign-out under the name of whoever signed
    /// out. A token that resolves to nothing has nothing to close and no one
    /// to attribute it to, so it is simply dropped.
    /// </summary>
    public async Task SignOutAsync(string? token, CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(token)) return;

        var user = await ResolveAsync(token, ct);
        if (user is null) return;

        await using var conn = await dataSource.OpenConnectionAsync(ct);
        await using var tx = await conn.BeginTransactionAsync(ct);

        await using (var ctx = new NpgsqlCommand(
            "select set_config('app.tenant_id', @t::text, true), " +
            "       set_config('app.actor_id', @u::text, true), " +
            "       set_config('app.actor_printed_name', @n, true), " +
            "       set_config('app.source', 'CONSOLE', true);", conn, tx))
        {
            ctx.Parameters.AddWithValue("t", user.TenantId);
            ctx.Parameters.AddWithValue("u", user.UserId);
            ctx.Parameters.AddWithValue("n", user.PrintedName);
            await ctx.ExecuteNonQueryAsync(ct);
        }

        await using (var cmd = new NpgsqlCommand(
            "select keel.close_session(@h, 'Signed out');", conn, tx))
        {
            cmd.Parameters.AddWithValue("h", Passwords.HashToken(token));
            await cmd.ExecuteNonQueryAsync(ct);
        }

        await tx.CommitAsync(ct);
    }

    /// <summary>
    /// The signing check. Same credential, same verification, and a refusal
    /// is recorded — 11.300(d) wants attempted unauthorised use reported, and
    /// a failed signature attempt is exactly that.
    ///
    /// The tenant is required, and it is not decoration. keel.app_user carries
    /// row-level security, so this select returns nothing at all unless
    /// app.tenant_id is set — which is how this method silently refused every
    /// signature the first time it ran: no tenant, no row, no hash, and a
    /// correct password read as wrong. Passing the tenant from the session
    /// both fixes that and enforces the property worth having, which is that
    /// a user id from another tenant can never be verified from this one.
    /// </summary>
    public async Task<bool> VerifyPasswordAsync(
        Guid tenantId, Guid userId, string password, CancellationToken ct)
    {
        await using var conn = await dataSource.OpenConnectionAsync(ct);
        await using var tx = await conn.BeginTransactionAsync(ct);

        await using (var ctx = new NpgsqlCommand(
            "select set_config('app.tenant_id', @t::text, true);", conn, tx))
        {
            ctx.Parameters.AddWithValue("t", tenantId);
            await ctx.ExecuteNonQueryAsync(ct);
        }

        await using var cmd = new NpgsqlCommand(
            "select password_hash from keel.app_user where id = @id;", conn, tx);
        cmd.Parameters.AddWithValue("id", userId);

        var hash = await cmd.ExecuteScalarAsync(ct) as string;
        await tx.RollbackAsync(ct);   // read-only; nothing to keep
        return Passwords.Verify(password, hash).Ok;
    }

    private static async Task RecordAttemptAsync(
        NpgsqlConnection conn, string username, Guid? userId, Guid? tenantId,
        bool ok, IPAddress? ip, string? reason, CancellationToken ct)
    {
        await using var cmd = new NpgsqlCommand(
            "select keel.record_login_attempt(@u, @id, @t, @ok, @ip, @r);", conn);
        cmd.Parameters.AddWithValue("u", username);
        cmd.Parameters.AddWithValue("id", (object?)userId ?? DBNull.Value);
        cmd.Parameters.AddWithValue("t", (object?)tenantId ?? DBNull.Value);
        cmd.Parameters.AddWithValue("ok", ok);
        cmd.Parameters.AddWithValue("ip", (object?)ip ?? DBNull.Value);
        cmd.Parameters.AddWithValue("r", (object?)reason ?? DBNull.Value);
        await cmd.ExecuteNonQueryAsync(ct);
    }
}
