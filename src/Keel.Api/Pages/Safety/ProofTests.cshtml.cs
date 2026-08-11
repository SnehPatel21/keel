using System.Globalization;
using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;

namespace Keel.Api.Pages.Safety;

/// <summary>
/// Proof tests on safety instrumented functions — IEC 61511 cl.16.3.
///
/// The rule this screen exists to enforce, and the one most systems get
/// wrong: <strong>only a PASS restarts the interval.</strong> A failed test
/// proves the function was not working; treating it as "tested" would reset
/// the clock on a device that has just been shown to be broken. So a FAIL
/// leaves the due date where it was and the function stays overdue until a
/// passing test is recorded.
///
/// A function that is overdue, or impaired with no compensating override,
/// blocks the shift handover. That is configured per shift pattern, and it is
/// the reason this register has to be visible rather than merely enforced.
/// </summary>
public class ProofTestsModel : ConsolePageModel
{
    protected override string RequiredPermission => "prooftest.perform";

    public record Row(Guid Id, string Tag, string Name, string AssetCode,
                      string SilTarget, int IntervalMonths, DateTime? LastTested,
                      DateTime? NextDue, int? DaysUntilDue, int? DaysPastDue,
                      bool IsOverdue, bool Impaired, string? LastResult);

    public List<Row> Rows { get; } = [];

    public int Overdue => Rows.Count(r => r.IsOverdue);
    public int Impaired => Rows.Count(r => r.Impaired);

    public async Task OnGetAsync()
    {
        await using var s = await OpenAsync();
        await using var cmd = Sql(s, """
            select p.safety_function_id, p.tag, p.name, p.asset_code, p.sil_target,
                   p.interval_months, p.last_tested_at, p.next_due_at,
                   p.days_until_due, p.days_past_due, p.is_overdue,
                   p.impaired_without_override, p.last_result
              from keel.proof_test_status p
             order by p.is_overdue desc, p.next_due_at nulls first;
            """);
        await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await r.ReadAsync(HttpContext.RequestAborted))
        {
            Rows.Add(new Row(r.GetGuid(0), r.GetString(1), r.GetString(2), r.GetString(3),
                r.IsDBNull(4) ? "—" : r.GetString(4), r.GetInt32(5),
                r.IsDBNull(6) ? null : r.GetDateTime(6),
                r.IsDBNull(7) ? null : r.GetDateTime(7),
                r.IsDBNull(8) ? null : (int)r.GetDecimal(8),
                r.IsDBNull(9) ? null : (int)r.GetDecimal(9),
                r.GetBoolean(10), r.GetBoolean(11),
                r.IsDBNull(12) ? null : r.GetString(12)));
        }
    }

    public async Task<IActionResult> OnPostRecordAsync(Guid id)
    {
        var procedure = Request.Form["procedure"].ToString().Trim();
        var result = Request.Form["result"].ToString();
        var findings = Request.Form["findings"].ToString().Trim();
        var coverage = decimal.TryParse(Request.Form["coverage"], NumberStyles.Any,
                                        CultureInfo.InvariantCulture, out var c) ? c : 100m;
        var password = Request.Form["password"].ToString();

        if (procedure.Length == 0)
        {
            FlashError = "Name the procedure you tested against. A test with no " +
                         "procedure cannot be repeated or audited.";
            return Redirect("/safety/proof-tests");
        }
        if (result is not ("PASS" or "FAIL" or "PARTIAL"))
        {
            FlashError = "Say whether it passed.";
            return Redirect("/safety/proof-tests");
        }
        if (result != "PASS" && findings.Length == 0)
        {
            FlashError = "A test that did not pass must say what was found.";
            return Redirect("/safety/proof-tests");
        }

        var auth = HttpContext.RequestServices.GetRequiredService<ConsoleAuth>();
        var u = CurrentUser!;
        var components = new List<string> { "userid" };
        if (!u.InContinuousSession || password.Length > 0)
        {
            if (password.Length == 0 ||
                !await auth.VerifyPasswordAsync(u.TenantId, u.UserId, password,
                                                HttpContext.RequestAborted))
            {
                FlashError = "That password is not correct. Nothing has been recorded.";
                return Redirect("/safety/proof-tests");
            }
            components.Add("password");
        }

        await using var s = await OpenAsync();
        await using var cmd = Sql(s, """
            select (r).status, (r).deny_message
              from keel.record_proof_test(@sif, @by, @proc, now(), @res, @find,
                                          @cov, 'PASSWORD', @comp) as r;
            """);
        cmd.Parameters.AddWithValue("sif", id);
        cmd.Parameters.AddWithValue("by", u.UserId);
        cmd.Parameters.AddWithValue("proc", procedure);
        cmd.Parameters.AddWithValue("res", result);
        cmd.Parameters.AddWithValue("find", findings.Length > 0 ? findings : (object)DBNull.Value);
        cmd.Parameters.AddWithValue("cov", coverage);
        cmd.Parameters.AddWithValue("comp", components.ToArray());

        string status = "", deny = "";
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            if (await r.ReadAsync(HttpContext.RequestAborted))
            {
                status = r.GetString(0);
                deny = r.IsDBNull(1) ? "" : r.GetString(1);
            }
        }
        await s.CommitAsync(HttpContext.RequestAborted);

        if (status == "SIGNED")
        {
            Flash = result == "PASS"
                ? "Recorded. The interval restarts from today."
                : "Recorded. The interval does NOT restart — the function stays due, " +
                  "because a test it failed is not a test it passed.";
        }
        else FlashError = deny.Length > 0 ? deny : "The signature was refused.";

        return Redirect("/safety/proof-tests");
    }
}
