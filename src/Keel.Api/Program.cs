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

// CORS, for the Flutter web build during development only.
//
// Explicit origins, never AllowAnyOrigin: a wildcard plus credentials is the
// standard way an internal API becomes reachable from any page the operator
// happens to have open. Enabled by KEEL_DEV_CORS so it cannot be switched on
// by accident in a deployment.
// `KEEL_DEV_CORS=localhost` allows any http://localhost:PORT or
// http://127.0.0.1:PORT origin, because `flutter run -d chrome` serves from
// a port it picks at launch. Anything else is treated as an explicit,
// comma-separated origin list.
var devCorsOrigins = Environment.GetEnvironmentVariable("KEEL_DEV_CORS");
if (!string.IsNullOrWhiteSpace(devCorsOrigins))
{
    builder.Services.AddCors(o => o.AddDefaultPolicy(p =>
    {
        if (devCorsOrigins.Trim().Equals("localhost", StringComparison.OrdinalIgnoreCase))
        {
            // Still not AllowAnyOrigin: the host must be loopback, so a page
            // on the public internet cannot reach this API even if the
            // browser sends the request.
            p.SetIsOriginAllowed(origin =>
                Uri.TryCreate(origin, UriKind.Absolute, out var u) &&
                (u.Host == "localhost" || u.Host == "127.0.0.1" || u.Host == "[::1]"));
        }
        else
        {
            p.WithOrigins(devCorsOrigins.Split(',',
                StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries));
        }
        p.AllowAnyHeader().AllowAnyMethod();
    }));
}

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

if (!string.IsNullOrWhiteSpace(devCorsOrigins))
{
    app.UseCors();
    app.Logger.LogWarning(
        "Development CORS is enabled for {Origins}. This must not be set in a " +
        "deployment.", devCorsOrigins);
}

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
