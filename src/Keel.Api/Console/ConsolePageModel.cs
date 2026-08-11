using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.Filters;
using Microsoft.AspNetCore.Mvc.RazorPages;
using Npgsql;

namespace Keel.Api.Console;

/// <summary>
/// Every console page that requires a signed-in user.
///
/// The tenant scope is opened per request and disposed with it, so a page
/// cannot accidentally query outside its tenant: `app.tenant_id` is set
/// inside a transaction and row-level security does the rest. The one thing
/// a page must never do is take a tenant from the URL — see
/// <see cref="OpenAsync"/>.
/// </summary>
public abstract class ConsolePageModel : PageModel
{
    public ConsoleUser? CurrentUser { get; private set; }

    /// <summary>Set by a page to show a message after a redirect.</summary>
    [TempData] public string? Flash { get; set; }
    [TempData] public string? FlashError { get; set; }

    /// <summary>
    /// The permission this page requires, or null for any signed-in user.
    ///
    /// Declared on the page rather than checked inside each handler, so a new
    /// handler on an existing page cannot be added without the check. The
    /// failure mode of a per-handler check is that somebody adds OnPostAsync
    /// and forgets; the failure mode of this one is that the page is
    /// inaccessible, which somebody notices in a minute.
    /// </summary>
    protected virtual string? RequiredPermission => null;

    /// <summary>Convenience for a view deciding whether to draw a button.</summary>
    public bool Can(string permission) => CurrentUser?.Can(permission) == true;

    public override async Task OnPageHandlerExecutionAsync(
        PageHandlerExecutingContext context, PageHandlerExecutionDelegate next)
    {
        var auth = HttpContext.RequestServices.GetRequiredService<ConsoleAuth>();
        var token = Request.Cookies[ConsoleAuth.CookieName];
        CurrentUser = await auth.ResolveAsync(token, HttpContext.RequestAborted);

        if (CurrentUser is null)
        {
            // Where they were going, so signing in returns them to it rather
            // than dumping them on the dashboard.
            var back = Request.Path + Request.QueryString;
            context.Result = Redirect($"/login?next={Uri.EscapeDataString(back)}");
            return;
        }

        // 403, not a redirect to sign-in. Sending an authenticated person back
        // to the login page to solve a permissions problem is a loop they
        // cannot escape, and it tells them the wrong thing about why they were
        // stopped.
        if (RequiredPermission is { } need && !CurrentUser.Can(need))
        {
            context.Result = new ForbiddenPageResult(need, CurrentUser.PrintedName);
            return;
        }

        await next();
    }

    /// <summary>
    /// Opens the request's tenant scope.
    ///
    /// The tenant comes from the SESSION, never from a route or query value.
    /// A page that accepted a tenant from the URL would be constrained only
    /// by row-level security, and RLS is the second line of defence — it
    /// should never be the first.
    /// </summary>
    protected Task<TenantContext.Scope> OpenAsync(string source = "CONSOLE")
    {
        var tenants = HttpContext.RequestServices.GetRequiredService<TenantContext>();
        var u = CurrentUser!;
        return tenants.OpenAsync(u.TenantId, u.UserId, u.PrintedName, source,
                                 HttpContext.RequestAborted);
    }

    protected static NpgsqlCommand Sql(TenantContext.Scope s, string sql) =>
        new(sql, s.Connection, s.Transaction);
}

/// <summary>
/// A 403 that says which permission was missing and who was asking.
///
/// Naming the permission is deliberate. "Access denied" sends the person to
/// their supervisor, who sends them to IT, who has to reproduce it to find out
/// what to grant. Naming it means the first conversation is the right one. It
/// leaks nothing an authenticated user of this tenant should not know: that
/// permissions exist and what this one is called.
/// </summary>
public sealed class ForbiddenPageResult(string permission, string who) : IActionResult
{
    public async Task ExecuteResultAsync(ActionContext context)
    {
        var res = context.HttpContext.Response;
        res.StatusCode = StatusCodes.Status403Forbidden;
        res.ContentType = "text/html; charset=utf-8";
        await res.WriteAsync($"""
            <!doctype html><html lang="en"><head><meta charset="utf-8">
            <meta name="viewport" content="width=device-width,initial-scale=1">
            <title>Not permitted — Keel</title>
            <link rel="stylesheet" href="/keel.css"></head><body><main>
            <h1>Not permitted</h1>
            <p class="subtitle">{System.Net.WebUtility.HtmlEncode(who)} does not
            hold the permission this page needs.</p>
            <div class="panel">
              <p class="eyebrow">Missing permission</p>
              <p class="mono">{System.Net.WebUtility.HtmlEncode(permission)}</p>
              <p class="hint">Ask an administrator to grant it through a role.
              Permissions are granted to roles and roles to people — never
              directly — so that who can do what is answerable from the role
              list rather than from a per-user audit.</p>
            </div>
            <p><a class="btn ghost" href="/">Back to the dashboard</a></p>
            </main></body></html>
            """);
    }
}
