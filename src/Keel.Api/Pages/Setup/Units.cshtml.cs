using System.Globalization;
using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;
using Npgsql;

namespace Keel.Api.Pages.Setup;

/// <summary>
/// Units of measure.
///
/// Carrying the conversion to SI rather than just the unit's name is a small
/// addition with outsized payoff: bar can be reported as psi for an American
/// customer, °C compared with °F, and a configuration check can notice that a
/// limit was set in one unit while the readings arrive in another. Storing
/// only "bar" as a label makes all three impossible.
///
///     value_in_SI = value * si_factor + si_offset
/// </summary>
public class UnitsModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.config";

    public static readonly string[] Dimensions =
    [
        "PRESSURE", "TEMPERATURE", "FLOW", "LEVEL", "MASS", "VOLUME",
        "TIME", "SPEED", "POWER", "ENERGY", "RATIO", "COUNT", "OTHER",
    ];

    public record Row(Guid Id, string Code, string Name, string Dimension,
                      decimal Factor, decimal Offset, int UsedBy);

    public List<Row> Rows { get; } = [];

    public async Task OnGetAsync()
    {
        await using var s = await OpenAsync();
        await using var cmd = Sql(s, """
            select u.id, u.code, u.name, u.dimension, u.si_factor, u.si_offset,
                   (select count(*) from keel.parameter_def p where p.uom_id = u.id)
              from keel.uom u
             where u.status = 'ACTIVE'
             order by u.dimension, u.code;
            """);
        await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await r.ReadAsync(HttpContext.RequestAborted))
            Rows.Add(new Row(r.GetGuid(0), r.GetString(1), r.GetString(2), r.GetString(3),
                             r.GetDecimal(4), r.GetDecimal(5), (int)r.GetInt64(6)));
    }

    public async Task<IActionResult> OnPostAsync()
    {
        var code = Request.Form["code"].ToString().Trim();
        var name = Request.Form["name"].ToString().Trim();
        var dimension = Request.Form["dimension"].ToString();
        var factor = Dec(Request.Form["factor"], 1m);
        var offset = Dec(Request.Form["offset"], 0m);

        if (code.Length == 0 || name.Length == 0)
        {
            FlashError = "A code and a name are both needed.";
            return Redirect("/setup/units");
        }
        if (factor == 0)
        {
            FlashError = "The SI factor cannot be zero — nothing converts by nothing.";
            return Redirect("/setup/units");
        }

        await using var s = await OpenAsync();
        try
        {
            await using var cmd = Sql(s, """
                insert into keel.uom (id, tenant_id, code, name, dimension,
                                      si_factor, si_offset)
                values (@id, keel.current_tenant_id(), @code, @name, @dim, @f, @o);
                """);
            cmd.Parameters.AddWithValue("id", Guid.CreateVersion7());
            cmd.Parameters.AddWithValue("code", code);
            cmd.Parameters.AddWithValue("name", name);
            cmd.Parameters.AddWithValue("dim", dimension);
            cmd.Parameters.AddWithValue("f", factor);
            cmd.Parameters.AddWithValue("o", offset);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
            await s.CommitAsync(HttpContext.RequestAborted);
            Flash = $"Added {code}.";
        }
        catch (PostgresException e) when (e.SqlState == "23505")
        {
            FlashError = $"There is already a unit with the code {code}.";
        }
        catch (PostgresException e)
        {
            FlashError = e.MessageText;
        }

        return Redirect("/setup/units");
    }

    private static decimal Dec(string? raw, decimal fallback) =>
        decimal.TryParse((raw ?? "").Trim(), NumberStyles.Any,
                         CultureInfo.InvariantCulture, out var d) ? d : fallback;
}
