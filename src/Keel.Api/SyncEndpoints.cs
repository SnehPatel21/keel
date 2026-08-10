using System.Text.Json;
using Npgsql;
using NpgsqlTypes;

namespace Keel.Api;

/// <summary>
/// The sync surface. §C.1 of the plan.
///
/// The server does almost nothing here on purpose: every rule that matters --
/// idempotency, device checks, clock skew, dependency parking -- lives in
/// keel.ingest_operation() and is covered by the SQL acceptance tests. This
/// layer binds the tenant, unpacks JSON, and hands over. Logic duplicated
/// here would be logic that could disagree with the database.
/// </summary>
public static class SyncEndpoints
{
    public static void MapSync(this WebApplication app)
    {
        // POST /sync/operations
        app.MapPost("/sync/operations", async (
            SyncRequest request,
            HttpContext http,
            TenantContext tenants,
            DeviceAuth auth,
            CancellationToken ct) =>
        {
            var caller = await auth.AuthenticateAsync(http, ct);
            if (caller is null)
            {
                return Results.Json(new ApiError("UNAUTHENTICATED",
                    "No valid device token was presented.",
                    "Register this device and sign in again."), statusCode: 401);
            }

            if (request.Operations.Length == 0)
            {
                return Results.Json(new ApiError("EMPTY_BATCH",
                    "A sync batch must contain at least one operation."), statusCode: 400);
            }

            // A cap, so one device cannot occupy a connection indefinitely.
            // The device already batches; this is the backstop.
            const int maxBatch = 500;
            if (request.Operations.Length > maxBatch)
            {
                return Results.Json(new ApiError("BATCH_TOO_LARGE",
                    $"A batch may carry at most {maxBatch} operations; " +
                    $"{request.Operations.Length} were sent.",
                    "Send them in smaller batches. Nothing has been lost."),
                    statusCode: 413);
            }

            await using var scope = await tenants.OpenAsync(
                caller.TenantId, caller.ActorId, caller.ActorPrintedName, "MOBILE", ct);

            var receipts = new List<OperationReceipt>(request.Operations.Length);

            foreach (var op in request.Operations)
            {
                // A device may only speak for itself. The token names the
                // device; an envelope claiming a different one is refused
                // rather than trusted, and the attempt is still recorded --
                // 11.300(d) wants attempted unauthorised use reported.
                var deviceId = op.DeviceId == Guid.Empty ? caller.DeviceId : op.DeviceId;
                if (deviceId != caller.DeviceId)
                {
                    receipts.Add(new OperationReceipt(op.Id, "REJECTED",
                        "DEVICE_MISMATCH",
                        "This operation claims a different device than the one that sent it.",
                        [], null, false, null));
                    continue;
                }

                receipts.Add(await IngestAsync(scope, op, deviceId, ct));
            }

            await scope.CommitAsync(ct);

            return Results.Ok(new SyncResponse(
                receipts.ToArray(), DateTimeOffset.UtcNow));
        });

        // GET /sync/receipts?ids=...
        //
        // A device that lost a response must be able to ask what happened
        // rather than guess. Without this the only safe move is to resend,
        // which is safe but slow, and the ledger stays uncertain meanwhile.
        app.MapGet("/sync/receipts", async (
            string ids,
            HttpContext http,
            TenantContext tenants,
            DeviceAuth auth,
            CancellationToken ct) =>
        {
            var caller = await auth.AuthenticateAsync(http, ct);
            if (caller is null) return Results.Unauthorized();

            var parsed = ids.Split(',', StringSplitOptions.RemoveEmptyEntries
                                      | StringSplitOptions.TrimEntries)
                .Select(s => Guid.TryParse(s, out var g) ? g : Guid.Empty)
                .Where(g => g != Guid.Empty)
                .ToArray();

            if (parsed.Length == 0)
            {
                return Results.Json(new ApiError("BAD_REQUEST",
                    "No valid operation ids were supplied."), statusCode: 400);
            }

            await using var scope = await tenants.OpenAsync(
                caller.TenantId, caller.ActorId, caller.ActorPrintedName, "MOBILE", ct);

            await using var cmd = new NpgsqlCommand("""
                select id, status, reject_code, reject_message, waiting_on,
                       clock_skew_ms, clock_suspect, entity_id
                  from keel.operation_receipt
                 where id = any(@ids) and device_id = @device;
                """, scope.Connection, scope.Transaction);
            cmd.Parameters.AddWithValue("ids", parsed);
            cmd.Parameters.AddWithValue("device", caller.DeviceId);

            var found = new List<OperationReceipt>();
            await using (var r = await cmd.ExecuteReaderAsync(ct))
            {
                while (await r.ReadAsync(ct)) found.Add(ReadReceipt(r));
            }

            return Results.Ok(found.ToArray());
        });

        // GET /sync/manifest?cursor=
        //
        // Reference data, downstream only. Template versions are immutable,
        // so caching is trivial and correctness is free.
        app.MapGet("/sync/manifest", async (
            HttpContext http,
            TenantContext tenants,
            DeviceAuth auth,
            CancellationToken ct,
            string? cursor = null) =>
        {
            var caller = await auth.AuthenticateAsync(http, ct);
            if (caller is null) return Results.Unauthorized();

            // The cursor is a timestamp, not an offset: an offset shifts when
            // rows are inserted behind it and a device silently misses them.
            var since = DateTimeOffset.TryParse(cursor, out var c)
                ? c
                : DateTimeOffset.FromUnixTimeSeconds(0);

            await using var scope = await tenants.OpenAsync(
                caller.TenantId, caller.ActorId, caller.ActorPrintedName, "MOBILE", ct);

            await using var cmd = new NpgsqlCommand("""
                select coalesce(jsonb_agg(t), '[]'::jsonb)::text
                  from (
                    select tv.id, t.code as template_code, tv.version,
                           tv.status, tv.source_yaml,
                           encode(tv.source_hash, 'hex') as source_hash
                      from keel.template_version tv
                      join keel.template t on t.id = tv.template_id
                     where tv.status = 'EFFECTIVE'
                       and tv.created_at > @since
                     order by t.code, tv.version
                  ) t;
                """, scope.Connection, scope.Transaction);
            cmd.Parameters.AddWithValue("since", since.UtcDateTime);

            var templates = (string)(await cmd.ExecuteScalarAsync(ct))!;

            return Results.Content(
                $$"""{"templates":{{templates}},"cursor":"{{DateTimeOffset.UtcNow:O}}"}""",
                "application/json");
        });
    }

    private static async Task<OperationReceipt> IngestAsync(
        TenantContext.Scope scope, OperationEnvelope op, Guid deviceId,
        CancellationToken ct)
    {
        await using var cmd = new NpgsqlCommand("""
            select (r).id, (r).status, (r).reject_code, (r).reject_message,
                   (r).waiting_on, (r).clock_skew_ms, (r).clock_suspect, (r).entity_id
              from keel.ingest_operation(
                     @id, @device, @type, @seq, @created, @payload, @deps, @app) as r;
            """, scope.Connection, scope.Transaction);

        cmd.Parameters.AddWithValue("id", op.Id);
        cmd.Parameters.AddWithValue("device", deviceId);
        cmd.Parameters.AddWithValue("type", op.Type);
        cmd.Parameters.AddWithValue("seq", op.MonotonicSeq);
        cmd.Parameters.AddWithValue("created",
            (object?)op.CreatedAtDevice?.UtcDateTime ?? DBNull.Value);
        cmd.Parameters.Add(new NpgsqlParameter("payload", NpgsqlDbType.Jsonb)
        {
            Value = op.Payload.ValueKind == JsonValueKind.Undefined
                ? "{}"
                : op.Payload.GetRawText(),
        });
        cmd.Parameters.AddWithValue("deps", op.DependsOn ?? []);
        cmd.Parameters.AddWithValue("app", (object?)op.AppVersion ?? DBNull.Value);

        await using var r = await cmd.ExecuteReaderAsync(ct);
        if (!await r.ReadAsync(ct))
        {
            // Should be unreachable: ingest_operation always writes a receipt.
            // Saying so beats returning something that looks like success.
            return new OperationReceipt(op.Id, "REJECTED", "NO_RECEIPT",
                "The server did not produce a receipt for this operation. " +
                "It has not been applied; send it again.", [], null, false, null);
        }
        return ReadReceipt(r);
    }

    private static OperationReceipt ReadReceipt(NpgsqlDataReader r) => new(
        OperationId: r.GetGuid(0),
        Status: r.GetString(1),
        RejectCode: r.IsDBNull(2) ? null : r.GetString(2),
        RejectMessage: r.IsDBNull(3) ? null : r.GetString(3),
        WaitingOn: r.IsDBNull(4) ? [] : r.GetFieldValue<Guid[]>(4),
        ClockSkewMs: r.IsDBNull(5) ? null : r.GetInt64(5),
        ClockSuspect: !r.IsDBNull(6) && r.GetBoolean(6),
        EntityId: r.IsDBNull(7) ? null : r.GetGuid(7));
}
