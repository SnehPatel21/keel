using System.Text.Json;
using Keel.Api;
using Keel.Api.Console;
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
builder.Services.AddSingleton<ConsoleAuth>();

// The web console. Server-rendered on purpose: one process, one language,
// no build chain, and the same renderer produces the printable reports.
builder.Services.AddRazorPages();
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

    // A device gets JSON it can act on; a person gets a page they can read.
    // Returning JSON to a browser would show an operator a stack-trace-shaped
    // blob and tell them nothing about whether their work was saved.
    var isApi = context.Request.Path.StartsWithSegments("/sync")
             || context.Request.Path.StartsWithSegments("/health");

    if (isApi)
    {
        context.Response.ContentType = "application/json";
        await context.Response.WriteAsJsonAsync(new ApiError(
            "INTERNAL",
            "The request could not be completed. Nothing was applied.",
            "Retry. Operations are idempotent, so resending is safe."));
        return;
    }

    context.Response.ContentType = "text/html; charset=utf-8";
    await context.Response.WriteAsync("""
        <!doctype html><meta charset="utf-8"><title>Something went wrong</title>
        <link rel="stylesheet" href="/keel.css">
        <main style="max-width:560px;margin:9vh auto;padding:0 20px">
          <h1>Something went wrong</h1>
          <p>That page could not be shown. <strong>Nothing you entered has been
          lost</strong> &mdash; anything already saved is still saved.</p>
          <p><a class="btn" href="/">Back to the dashboard</a></p>
        </main>
        """);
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

app.UseStaticFiles();
app.MapRazorPages();
app.MapSync();

app.Run();

/// <summary>Exposed so the test host can reach the entry point.</summary>
public partial class Program;
