using System.Security.Cryptography;
using System.Text;
using Npgsql;

namespace Keel.Api;

public sealed record Caller(
    Guid TenantId, Guid DeviceId, Guid ActorId, string ActorPrintedName);

/// <summary>
/// Who is on the other end of a sync request.
///
/// PRODUCTION SHAPE, AND WHAT THIS IS. The plan specifies mutually
/// authenticated TLS: the device holds a client certificate, the server
/// pins it, and nothing else can speak. That is a deployment concern -- it
/// lives in the reverse proxy and the certificate authority, not in this
/// file -- and it is not wired here.
///
/// What IS here is a bearer token per device, stored as a SHA-256 hash and
/// never in the clear, so a database dump does not hand over every device's
/// credentials. It is a real second factor behind mTLS rather than a
/// substitute for it, and the token is bound to one device so a stolen one
/// cannot speak for the fleet.
///
/// The lookup runs as the application role with RLS in force, but the token
/// hash is unique across tenants, so the tenant is DERIVED from the token
/// rather than supplied by the caller. A caller who could name their own
/// tenant would only be constrained by RLS, which is a second line of
/// defence and should never be the first.
/// </summary>
public sealed class DeviceAuth(NpgsqlDataSource dataSource)
{
    public async Task<Caller?> AuthenticateAsync(HttpContext http, CancellationToken ct)
    {
        var header = http.Request.Headers.Authorization.ToString();
        if (!header.StartsWith("Bearer ", StringComparison.Ordinal)) return null;

        var token = header["Bearer ".Length..].Trim();
        if (token.Length is < 16 or > 512) return null;

        var hash = SHA256.HashData(Encoding.UTF8.GetBytes(token));

        // A SECURITY DEFINER lookup: authentication has to happen before a
        // tenant is known, and RLS needs a tenant. Deliberately the only
        // place in the API that runs outside a tenant context, and it returns
        // exactly one row of exactly the fields needed to establish one.
        await using var conn = await dataSource.OpenConnectionAsync(ct);
        await using var cmd = new NpgsqlCommand(
            "select tenant_id, device_id, actor_id, actor_printed_name " +
            "from keel.authenticate_device(@hash);", conn);
        cmd.Parameters.AddWithValue("hash", hash);

        await using var r = await cmd.ExecuteReaderAsync(ct);
        if (!await r.ReadAsync(ct)) return null;

        return new Caller(r.GetGuid(0), r.GetGuid(1), r.GetGuid(2), r.GetString(3));
    }

    /// <summary>
    /// Issues a token. Returned once, in the clear, and never recoverable --
    /// only its hash is stored. A system that can show you a token again is
    /// a system that stored it.
    /// </summary>
    public static (string Token, byte[] Hash) NewToken()
    {
        var bytes = RandomNumberGenerator.GetBytes(32);
        var token = Convert.ToBase64String(bytes)
            .Replace('+', '-').Replace('/', '_').TrimEnd('=');
        return (token, SHA256.HashData(Encoding.UTF8.GetBytes(token)));
    }
}
