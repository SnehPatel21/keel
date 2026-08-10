using System.Text.Json;
using System.Text.Json.Serialization;

namespace Keel.Api;

/// <summary>
/// One operation as the device sends it. §C.2 of the plan.
///
/// `id` is client-generated UUIDv7 and is the idempotency key: the server's
/// entire de-duplication is `on conflict (id) do nothing`, which gives
/// exactly-once semantics over an at-least-once transport.
/// </summary>
public sealed record OperationEnvelope(
    [property: JsonPropertyName("id")] Guid Id,
    [property: JsonPropertyName("type")] string Type,
    [property: JsonPropertyName("deviceId")] Guid DeviceId,
    [property: JsonPropertyName("monotonicSeq")] long MonotonicSeq,
    [property: JsonPropertyName("createdAtDevice")] DateTimeOffset? CreatedAtDevice,
    [property: JsonPropertyName("payload")] JsonElement Payload,
    [property: JsonPropertyName("dependsOn")] Guid[]? DependsOn = null,
    [property: JsonPropertyName("appVersion")] string? AppVersion = null);

public sealed record SyncRequest(
    [property: JsonPropertyName("operations")] OperationEnvelope[] Operations);

/// <summary>
/// A typed receipt, never a bare 200.
///
/// The device must always be able to learn what happened to something it
/// sent, including that it was refused and why. A refusal that arrives as an
/// HTTP status and no more is a refusal the operator can do nothing about.
/// </summary>
public sealed record OperationReceipt(
    [property: JsonPropertyName("operationId")] Guid OperationId,
    [property: JsonPropertyName("status")] string Status,
    [property: JsonPropertyName("rejectCode")] string? RejectCode,
    [property: JsonPropertyName("rejectMessage")] string? RejectMessage,
    [property: JsonPropertyName("waitingOn")] Guid[] WaitingOn,
    [property: JsonPropertyName("clockSkewMs")] long? ClockSkewMs,
    [property: JsonPropertyName("clockSuspect")] bool ClockSuspect,
    [property: JsonPropertyName("entityId")] Guid? EntityId);

public sealed record SyncResponse(
    [property: JsonPropertyName("receipts")] OperationReceipt[] Receipts,
    [property: JsonPropertyName("serverTimeUtc")] DateTimeOffset ServerTimeUtc);

/// <summary>A refusal the caller can act on, rather than a status code.</summary>
public sealed record ApiError(
    [property: JsonPropertyName("code")] string Code,
    [property: JsonPropertyName("message")] string Message,
    [property: JsonPropertyName("remedy")] string? Remedy = null);

[JsonSerializable(typeof(SyncRequest))]
[JsonSerializable(typeof(SyncResponse))]
[JsonSerializable(typeof(OperationReceipt[]))]
[JsonSerializable(typeof(ApiError))]
internal partial class ApiJsonContext : JsonSerializerContext;
