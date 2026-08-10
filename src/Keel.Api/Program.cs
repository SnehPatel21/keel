using System.Text.Json;
using Keel.Api;
using Npgsql;

var builder = WebApplication.CreateBuilder(args);

// The application role, never a superuser. keel_app is NOBYPASSRLS, holds
// INSERT and SELECT on the audit trail and nothing more, and every table it
// touches has a tenant policy FORCED on it. The API is the least privileged
// thing in the system by design: if it is compromised, row-level security is
// still standing.
var connectionString =
    Environment.GetEnvironmentVariable("KEEL_DB")
    ?? builder.Configuration.GetConnectionString("keel")
    ?? "Host=localhost;Port=5433;Database=keel_dev;Username=keel_app;Password=keel_dev_only_pw";

var dataSourceBuilder = new NpgsqlDataSourceBuilder(connectionString);
var dataSource = dataSourceBuilder.Build();

builder.Services.AddSingleton(dataSource);
builder.Services.AddSingleton<TenantContext>();
builder.Services.AddSingleton<DeviceAuth>();
builder.Services.ConfigureHttpJsonOptions(o =>
{
    o.SerializerOptions.PropertyNamingPolicy = JsonNamingPolicy.CamelCase;
    o.SerializerOptions.DefaultIgnoreCondition =
        System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull;
});

var app = builder.Build();

// A malformed request must not return a stack trace, and a failed one must
// not return a 200 with an empty body. Both are ways a device concludes its
// data arrived when it did not.
app.UseExceptionHandler(handler => handler.Run(async context =>
{
    context.Response.StatusCode = 500;
    context.Response.ContentType = "application/json";
    await context.Response.WriteAsJsonAsync(new ApiError(
        "INTERNAL",
        "The request could not be completed. Nothing was applied.",
        "Retry. Operations are idempotent, so resending is safe."));
}));

app.MapGet("/health", async (NpgsqlDataSource ds, CancellationToken ct) =>
{
    try
    {
        await using var conn = await ds.OpenConnectionAsync(ct);
        await using var cmd = new NpgsqlCommand("select 1;", conn);
        await cmd.ExecuteScalarAsync(ct);
        return Results.Ok(new { status = "ok" });
    }
    catch (Exception)
    {
        // Deliberately not the exception text: a health endpoint is
        // unauthenticated, and connection strings turn up in exception
        // messages.
        return Results.Json(new { status = "database unreachable" }, statusCode: 503);
    }
});

app.MapSync();

app.Run();

/// <summary>Exposed so the test host can reach the entry point.</summary>
public partial class Program;
