using Npgsql;

namespace Keel.Api;

/// <summary>
/// Opens a connection with the request's tenant and actor bound to it.
///
/// EVERY database access in this API goes through here, and every one runs
/// inside a transaction. That is not tidiness:
///
///   SET LOCAL HAS NO EFFECT OUTSIDE A TRANSACTION.
///
/// Without one, `app.tenant_id` is silently never set. Row-level security
/// then matches nothing and the request returns an empty result that looks
/// like a correct answer. That exact bug shipped an Inspection Export
/// containing no records that still passed its own signature check
/// (docs/provenance.md, 2026-08-09), and it is far more dangerous here where
/// it would happen on every request.
///
/// So the connection is not handed back until `keel.current_tenant_id()` has
/// been called and returned. It RAISES when unset, which turns a silent empty
/// result into a loud failure.
/// </summary>
public sealed class TenantContext(NpgsqlDataSource dataSource)
{
    public async Task<Scope> OpenAsync(
        Guid tenantId, Guid actorId, string actorPrintedName,
        string source = "API", CancellationToken ct = default)
    {
        var conn = await dataSource.OpenConnectionAsync(ct);
        try
        {
            var tx = await conn.BeginTransactionAsync(ct);

            await using (var cmd = new NpgsqlCommand("""
                select set_config('app.tenant_id', @t, true),
                       set_config('app.actor_id', @a, true),
                       set_config('app.actor_printed_name', @n, true),
                       set_config('app.source', @s, true);
                """, conn, tx))
            {
                cmd.Parameters.AddWithValue("t", tenantId.ToString());
                cmd.Parameters.AddWithValue("a", actorId.ToString());
                cmd.Parameters.AddWithValue("n", actorPrintedName);
                cmd.Parameters.AddWithValue("s", source);
                await cmd.ExecuteNonQueryAsync(ct);
            }

            // The assertion. keel.current_tenant_id() raises when app.tenant_id
            // is unset, so reaching the next line proves the context took.
            await using (var check =
                         new NpgsqlCommand("select keel.current_tenant_id();", conn, tx))
            {
                var bound = (Guid)(await check.ExecuteScalarAsync(ct))!;
                if (bound != tenantId)
                {
                    throw new InvalidOperationException(
                        $"Tenant context bound to {bound}, expected {tenantId}.");
                }
            }

            return new Scope(conn, tx);
        }
        catch
        {
            await conn.DisposeAsync();
            throw;
        }
    }

    public sealed class Scope : IAsyncDisposable
    {
        internal Scope(NpgsqlConnection conn, NpgsqlTransaction tx)
        {
            Connection = conn;
            Transaction = tx;
        }

        public NpgsqlConnection Connection { get; }
        public NpgsqlTransaction Transaction { get; }

        public Task CommitAsync(CancellationToken ct = default) =>
            Transaction.CommitAsync(ct);

        public async ValueTask DisposeAsync()
        {
            // Rolls back if nobody committed. A read path never commits, and a
            // write path that threw must not.
            await Transaction.DisposeAsync();
            await Connection.DisposeAsync();
        }
    }
}
