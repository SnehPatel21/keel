using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.RazorPages;

namespace Keel.Api.Pages;

public class LoginModel(ConsoleAuth auth) : PageModel
{
    public string? Error { get; private set; }
    public string? Username { get; private set; }
    public string Next { get; private set; } = "/";

    public void OnGet(string? next) => Next = Safe(next);

    public async Task<IActionResult> OnPostAsync(
        string? username, string? password, string? next)
    {
        Next = Safe(next);
        Username = username;

        if (string.IsNullOrWhiteSpace(username) || string.IsNullOrEmpty(password))
        {
            Error = "Enter your username and password.";
            return Page();
        }

        var (user, token, error) = await auth.SignInAsync(
            username, password,
            HttpContext.Connection.RemoteIpAddress,
            Request.Headers.UserAgent.ToString(),
            HttpContext.RequestAborted);

        if (user is null || token is null)
        {
            Error = error;
            return Page();
        }

        Response.Cookies.Append(ConsoleAuth.CookieName, token, new CookieOptions
        {
            HttpOnly = true,
            SameSite = SameSiteMode.Lax,
            // Set over TLS in a deployment; left off here so the demo works on
            // plain http://localhost. This is the one place that has to change.
            Secure = Request.IsHttps,
            Path = "/",
            MaxAge = TimeSpan.FromHours(12),
        });

        return Redirect(Next);
    }

    public async Task<IActionResult> OnPostSignOutAsync()
    {
        await auth.SignOutAsync(Request.Cookies[ConsoleAuth.CookieName],
                                HttpContext.RequestAborted);
        Response.Cookies.Delete(ConsoleAuth.CookieName);
        return Redirect("/login");
    }

    /// <summary>
    /// Only a local path. An open redirect on a sign-in page is how a
    /// phishing link ends up carrying a real session somewhere else.
    /// </summary>
    private static string Safe(string? next) =>
        !string.IsNullOrWhiteSpace(next)
        && next.StartsWith('/')
        && !next.StartsWith("//", StringComparison.Ordinal)
            ? next
            : "/";
}
