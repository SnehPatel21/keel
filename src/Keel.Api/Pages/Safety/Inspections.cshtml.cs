using System.Globalization;
using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;
using Npgsql;
using NpgsqlTypes;

namespace Keel.Api.Pages.Safety;

/// <summary>
/// Mechanical integrity inspections and the deficiencies they find.
///
/// The inspection form is OSHA PSM 1910.119(j)(4)(iv) taken literally. That
/// clause is a field list, so it is the field list here, and every one of them
/// is required by the database rather than by this page:
///
///     the date of the inspection or test
///     the name of the person who performed it
///     the serial number or other identifier of the equipment
///     a description of the inspection or test performed
///     the results
///
/// And (j)(5): equipment found outside acceptable limits must be corrected
/// before further use — <em>or</em> operation may continue if necessary means
/// are taken to assure safe operation. Both branches exist. A deficiency
/// blocks the equipment until it is corrected, unless somebody signs for
/// continued operation with compensating measures and an expiry, which is the
/// second branch written down rather than assumed.
/// </summary>
public class InspectionsModel : ConsolePageModel
{
    protected override string RequiredPermission => "mi.inspect";

    public static readonly (string Code, string Label)[] Types =
    [
        ("VISUAL", "Visual"),
        ("THICKNESS", "Thickness measurement"),
        ("NDT", "Non-destructive testing"),
        ("PRESSURE_TEST", "Pressure test"),
        ("FUNCTIONAL", "Functional check"),
        ("CALIBRATION", "Calibration"),
        ("OTHER", "Other"),
    ];

    public record Deficiency(Guid Id, string AssetCode, string EquipmentId,
                             string Description, string Severity, string Status,
                             bool BlocksUse, string? Compensating,
                             DateTime? TempExpires, string? Measured, string? Limit);
    public record Inspection(Guid Id, string AssetCode, string EquipmentId,
                             DateTime InspectedAt, string PerformedBy, string Type,
                             string TestDescription, string Results, string Outcome,
                             DateTime? NextDue, string? RagesRef);
    public record Choice(Guid Id, string Code, string Name);

    public List<Deficiency> Deficiencies { get; } = [];
    public List<Inspection> Recent { get; } = [];
    public List<Choice> Assets { get; } = [];

    public int Blocking => Deficiencies.Count(d => d.BlocksUse && d.Status != "CORRECTED");

    public async Task OnGetAsync()
    {
        await using var s = await OpenAsync();

        await using (var cmd = Sql(s, """
            select d.id, a.code, d.equipment_identifier, d.description, d.severity,
                   d.status, d.blocks_further_use, d.temp_compensating_measures,
                   d.temp_expires_at, d.measured, d.acceptable_limit
              from keel.mi_deficiency d
              join keel.asset a on a.id = d.asset_id
             where d.status <> 'CORRECTED'
             order by case d.severity when 'CRITICAL' then 0 when 'HIGH' then 1
                                      when 'MEDIUM' then 2 else 3 end,
                      d.created_at desc;
            """))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Deficiencies.Add(new Deficiency(r.GetGuid(0), r.GetString(1), r.GetString(2),
                    r.GetString(3), r.GetString(4), r.GetString(5), r.GetBoolean(6),
                    r.IsDBNull(7) ? null : r.GetString(7),
                    r.IsDBNull(8) ? null : r.GetDateTime(8),
                    r.IsDBNull(9) ? null : r.GetString(9),
                    r.IsDBNull(10) ? null : r.GetString(10)));
        }

        await using (var cmd = Sql(s, """
            select i.id, a.code, i.equipment_identifier, i.inspected_at,
                   i.performed_by_printed_name, i.inspection_type,
                   i.test_description, i.results, i.outcome, i.next_due_at, i.rages_ref
              from keel.mi_inspection i
              join keel.asset a on a.id = i.asset_id
             order by i.inspected_at desc
             limit 50;
            """))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Recent.Add(new Inspection(r.GetGuid(0), r.GetString(1), r.GetString(2),
                    r.GetDateTime(3), r.GetString(4), r.GetString(5), r.GetString(6),
                    r.GetString(7), r.GetString(8),
                    r.IsDBNull(9) ? null : r.GetDateTime(9),
                    r.IsDBNull(10) ? null : r.GetString(10)));
        }

        await using (var cmd = Sql(s,
            "select id, code, name from keel.asset where status = 'ACTIVE' order by path;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Assets.Add(new Choice(r.GetGuid(0), r.GetString(1), r.GetString(2)));
        }
    }

    public async Task<IActionResult> OnPostRecordAsync()
    {
        var asset = Guid.TryParse(Request.Form["asset"], out var a) ? a : Guid.Empty;
        var equipmentId = Request.Form["equipmentId"].ToString().Trim();
        var type = Request.Form["type"].ToString();
        var testDescription = Request.Form["testDescription"].ToString().Trim();
        var results = Request.Form["results"].ToString().Trim();
        var outcome = Request.Form["outcome"].ToString();
        var ragesRef = Request.Form["ragesRef"].ToString().Trim();
        var procedureRef = Request.Form["procedureRef"].ToString().Trim();
        var deficiency = Request.Form["deficiency"].ToString().Trim();
        var severity = Request.Form["severity"].ToString();

        // Every field 1910.119(j)(4)(iv) names. Refused rather than defaulted,
        // because an inspection record missing one of them is not the record
        // the regulation asks for.
        if (asset == Guid.Empty || equipmentId.Length == 0 ||
            testDescription.Length == 0 || results.Length == 0)
        {
            FlashError = "Equipment, its identifier, what was tested and the results " +
                         "are all required — 1910.119(j)(4)(iv) names each of them.";
            return Redirect("/safety/inspections");
        }
        if (outcome != "ACCEPTABLE" && deficiency.Length == 0)
        {
            FlashError = "An inspection that was not acceptable has to say what is wrong.";
            return Redirect("/safety/inspections");
        }

        var months = int.TryParse(Request.Form["nextDueMonths"], out var m) ? m : 0;
        var measured = decimal.TryParse(Request.Form["measured"], NumberStyles.Any,
                                        CultureInfo.InvariantCulture, out var mv)
            ? mv : (decimal?)null;

        var inspectionId = Guid.CreateVersion7();
        await using var s = await OpenAsync();

        await using (var cmd = Sql(s, """
            insert into keel.mi_inspection
              (id, tenant_id, asset_id, inspected_at, performed_by,
               performed_by_printed_name, equipment_identifier, test_description,
               results, inspection_type, rages_ref, procedure_ref, outcome,
               measured_value, next_due_at)
            values (@id, keel.current_tenant_id(), @a, now(), @by, @name, @eq, @td,
                    @res, @ty, @rr, @pr, @out, @mv,
                    case when @months > 0 then now() + make_interval(months => @months) end);
            """))
        {
            cmd.Parameters.AddWithValue("id", inspectionId);
            cmd.Parameters.AddWithValue("a", asset);
            cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
            cmd.Parameters.AddWithValue("name", CurrentUser.PrintedName);
            cmd.Parameters.AddWithValue("eq", equipmentId);
            cmd.Parameters.AddWithValue("td", testDescription);
            cmd.Parameters.AddWithValue("res", results);
            cmd.Parameters.AddWithValue("ty", type);
            cmd.Parameters.AddWithValue("rr", ragesRef.Length > 0 ? ragesRef : (object)DBNull.Value);
            cmd.Parameters.AddWithValue("pr", procedureRef.Length > 0 ? procedureRef : (object)DBNull.Value);
            cmd.Parameters.AddWithValue("out", outcome);
            cmd.Parameters.Add(new NpgsqlParameter("mv", NpgsqlDbType.Numeric)
            {
                Value = measured is null ? DBNull.Value : measured.Value,
            });
            cmd.Parameters.AddWithValue("months", months);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }

        if (outcome != "ACCEPTABLE")
        {
            await using var cmd = Sql(s, """
                insert into keel.mi_deficiency
                  (tenant_id, asset_id, mi_inspection_id, equipment_identifier,
                   description, severity, blocks_further_use, raised_by)
                values (keel.current_tenant_id(), @a, @i, @eq, @d, @sev,
                        @sev in ('HIGH','CRITICAL'), @by);
                """);
            cmd.Parameters.AddWithValue("a", asset);
            cmd.Parameters.AddWithValue("i", inspectionId);
            cmd.Parameters.AddWithValue("eq", equipmentId);
            cmd.Parameters.AddWithValue("d", deficiency);
            cmd.Parameters.AddWithValue("sev", severity);
            cmd.Parameters.AddWithValue("by", CurrentUser.UserId);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }

        await s.CommitAsync(HttpContext.RequestAborted);

        Flash = outcome == "ACCEPTABLE"
            ? "Inspection recorded."
            : "Inspection recorded, and a deficiency raised. High and critical " +
              "deficiencies block the equipment from further use until corrected " +
              "or authorised — 1910.119(j)(5).";
        return Redirect("/safety/inspections");
    }

    /// <summary>
    /// The second branch of 1910.119(j)(5): operation may continue if
    /// "necessary means are taken to assure safe operation". Signed, with the
    /// compensating measures written down and an expiry, because that is what
    /// makes it a decision rather than a shrug.
    /// </summary>
    public async Task<IActionResult> OnPostAuthoriseAsync(Guid id)
    {
        var compensating = Request.Form["compensating"].ToString().Trim();
        var days = int.TryParse(Request.Form["days"], out var d) ? d : 7;
        var password = Request.Form["password"].ToString();

        if (compensating.Length == 0)
        {
            FlashError = "Say what assures safe operation while this stays uncorrected. " +
                         "That is the whole of the exemption in 1910.119(j)(5).";
            return Redirect("/safety/inspections");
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
                FlashError = "That password is not correct. Nothing has been signed.";
                return Redirect("/safety/inspections");
            }
            components.Add("password");
        }

        await using var s = await OpenAsync();
        await using var cmd = Sql(s, """
            select (r).status, (r).deny_message
              from keel.authorise_continued_operation(
                     @id, @u, @c, now() + make_interval(days => @d),
                     'PASSWORD', @comp) as r;
            """);
        cmd.Parameters.AddWithValue("id", id);
        cmd.Parameters.AddWithValue("u", u.UserId);
        cmd.Parameters.AddWithValue("c", compensating);
        cmd.Parameters.AddWithValue("d", days);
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
            Flash = "Authorised. The equipment may be used, and this expires — " +
                    "it is a temporary authorisation, not a correction.";
        else FlashError = deny.Length > 0 ? deny : "The signature was refused.";
        return Redirect("/safety/inspections");
    }

    public async Task<IActionResult> OnPostCorrectAsync(Guid id)
    {
        var description = Request.Form["correction"].ToString().Trim();
        if (description.Length == 0)
        {
            FlashError = "Say what was done to correct it.";
            return Redirect("/safety/inspections");
        }

        await using var s = await OpenAsync();
        await using (var cmd = Sql(s, """
            update keel.mi_deficiency
               set status = 'CORRECTED', corrected_at = now(), corrected_by = @by,
                   correction_description = @d
             where id = @id and status <> 'CORRECTED';
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
            cmd.Parameters.AddWithValue("d", description);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);

        Flash = "Corrected. The equipment is no longer blocked.";
        return Redirect("/safety/inspections");
    }
}
