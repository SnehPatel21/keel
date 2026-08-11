using System.Globalization;
using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;
using Npgsql;
using NpgsqlTypes;

namespace Keel.Api.Pages.Setup;

/// <summary>
/// Adding or editing one parameter.
///
/// Editing a limit here changes what future readings are judged against. It
/// does NOT reclassify readings already taken: each value carries the verdict
/// it was given at the time, because a record has to say how it was judged
/// then, not how it would be judged now. Use Limit Replay to see what a
/// proposed limit would have done to a period before committing to it.
/// </summary>
public class ParameterEditModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.config";

    /// <summary>
    /// Only the types the capture form can actually render. Offering
    /// MATRIX_GROUP or TAG_LINKED here would let somebody configure a
    /// parameter that no screen can collect, which is a worse failure than
    /// not offering it.
    /// </summary>
    public static readonly (string Code, string Label)[] Types =
    [
        ("NUMERIC",       "Number — with limits"),
        ("TEXT",          "Short text"),
        ("LONGTEXT",      "Notes"),
        ("BOOLEAN",       "Yes / no"),
        ("SINGLE_SELECT", "Pick one from a list"),
        ("DATE",          "Date"),
        ("TIME",          "Time"),
        ("DATETIME",      "Date and time"),
        ("COUNTER",       "Counter — a running total"),
    ];

    public record Choice(Guid Id, string Code, string Name);

    public Guid? Id { get; private set; }
    public bool IsNew => Id is null;

    public string Code { get; private set; } = "";
    public string Name { get; private set; } = "";
    public string DataType { get; private set; } = "NUMERIC";
    public Guid? UomId { get; private set; }
    public Guid? DictionaryId { get; private set; }
    public decimal? Lsl, Usl, AlertLo, AlertHi, ActionLo, ActionHi;
    public bool Critical { get; private set; }
    public bool Regulatory { get; private set; }
    public string Synonyms { get; private set; } = "";
    public int UsedBy { get; private set; }

    public List<Choice> Units { get; } = [];
    public List<Choice> Lists { get; } = [];

    public async Task<IActionResult> OnGetAsync(Guid? id)
    {
        Id = id;
        await using var s = await OpenAsync();
        await LoadChoicesAsync(s);

        if (id is null) return Page();

        await using var cmd = Sql(s, """
            select pd.code, pd.name, pd.data_type::text, pd.uom_id, pd.dictionary_id,
                   pd.lsl, pd.usl, pd.alert_lo, pd.alert_hi, pd.action_lo, pd.action_hi,
                   pd.is_critical, pd.is_regulatory,
                   array_to_string(pd.synonyms, ', '),
                   (select count(*) from keel.template_parameter tp
                     where tp.parameter_def_id = pd.id)
              from keel.parameter_def pd where pd.id = @id;
            """);
        cmd.Parameters.AddWithValue("id", id);
        await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        if (!await r.ReadAsync(HttpContext.RequestAborted)) return NotFound();

        Code = r.GetString(0);
        Name = r.GetString(1);
        DataType = r.GetString(2);
        UomId = r.IsDBNull(3) ? null : r.GetGuid(3);
        DictionaryId = r.IsDBNull(4) ? null : r.GetGuid(4);
        Lsl = r.IsDBNull(5) ? null : r.GetDecimal(5);
        Usl = r.IsDBNull(6) ? null : r.GetDecimal(6);
        AlertLo = r.IsDBNull(7) ? null : r.GetDecimal(7);
        AlertHi = r.IsDBNull(8) ? null : r.GetDecimal(8);
        ActionLo = r.IsDBNull(9) ? null : r.GetDecimal(9);
        ActionHi = r.IsDBNull(10) ? null : r.GetDecimal(10);
        Critical = r.GetBoolean(11);
        Regulatory = r.GetBoolean(12);
        Synonyms = r.GetString(13);
        UsedBy = (int)r.GetInt64(14);
        return Page();
    }

    public async Task<IActionResult> OnPostAsync(Guid? id)
    {
        Id = id;
        Code = Request.Form["code"].ToString().Trim();
        Name = Request.Form["name"].ToString().Trim();
        DataType = Request.Form["dataType"].ToString();
        UomId = Guid.TryParse(Request.Form["uom"], out var u) ? u : null;
        DictionaryId = Guid.TryParse(Request.Form["dictionary"], out var d) ? d : null;
        Critical = Request.Form["critical"] == "on";
        Regulatory = Request.Form["regulatory"] == "on";
        Synonyms = Request.Form["synonyms"].ToString();

        Lsl = Num("lsl"); Usl = Num("usl");
        AlertLo = Num("alertLo"); AlertHi = Num("alertHi");
        ActionLo = Num("actionLo"); ActionHi = Num("actionHi");

        var back = id is null ? "/setup/parameters/new" : $"/setup/parameters/{id}";

        if (Code.Length == 0 || Name.Length == 0)
        {
            FlashError = "A code and a name are both needed.";
            return Redirect(back);
        }

        // Limits that cross over are almost always a typo, and the one that
        // matters is alert-inside-action: a value can then be past the action
        // limit without ever having been an alert, and the tiers stop meaning
        // what the screen says they mean.
        if (Wrong(AlertLo, AlertHi) || Wrong(ActionLo, ActionHi) || Wrong(Lsl, Usl))
        {
            FlashError = "A lower limit cannot be above its upper limit.";
            return Redirect(back);
        }
        if (AlertHi is { } ah && ActionHi is { } ach && ah > ach)
        {
            FlashError = "The alert limit must be reached before the action limit, " +
                         "so the upper alert cannot be above the upper action.";
            return Redirect(back);
        }
        if (AlertLo is { } al && ActionLo is { } acl && al < acl)
        {
            FlashError = "The lower alert limit cannot be below the lower action limit.";
            return Redirect(back);
        }

        await using var s = await OpenAsync();
        try
        {
            if (id is null)
            {
                await using var cmd = Sql(s, """
                    insert into keel.parameter_def
                      (id, tenant_id, code, name, data_type, uom_id, dictionary_id,
                       lsl, usl, alert_lo, alert_hi, action_lo, action_hi,
                       is_critical, is_regulatory, synonyms, created_by)
                    values (@id, keel.current_tenant_id(), @code, @name,
                            @type::keel.param_data_type, @uom, @dict,
                            @lsl, @usl, @alo, @ahi, @aclo, @achi,
                            @crit, @reg, @syn, @by);
                    """);
                Bind(cmd);
                cmd.Parameters.AddWithValue("id", Guid.CreateVersion7());
                cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
                await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
                await s.CommitAsync(HttpContext.RequestAborted);
                Flash = $"Added {Code}.";
            }
            else
            {
                await using var cmd = Sql(s, """
                    update keel.parameter_def
                       set name = @name, data_type = @type::keel.param_data_type,
                           uom_id = @uom, dictionary_id = @dict,
                           lsl = @lsl, usl = @usl,
                           alert_lo = @alo, alert_hi = @ahi,
                           action_lo = @aclo, action_hi = @achi,
                           is_critical = @crit, is_regulatory = @reg, synonyms = @syn
                     where id = @id;
                    """);
                Bind(cmd);
                cmd.Parameters.AddWithValue("id", id);
                await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
                await s.CommitAsync(HttpContext.RequestAborted);
                Flash = $"Saved {Code}. Readings already taken keep the verdict " +
                        "they were given; only future ones use the new limits.";
            }
        }
        catch (PostgresException e) when (e.SqlState == "23505")
        {
            FlashError = $"There is already a parameter with the code {Code}.";
            return Redirect(back);
        }
        catch (PostgresException e)
        {
            FlashError = e.MessageText;
            return Redirect(back);
        }

        return Redirect("/setup/parameters");

        void Bind(NpgsqlCommand cmd)
        {
            cmd.Parameters.AddWithValue("code", Code);
            cmd.Parameters.AddWithValue("name", Name);
            cmd.Parameters.AddWithValue("type", DataType);
            cmd.Parameters.AddWithValue("uom", (object?)UomId ?? DBNull.Value);
            cmd.Parameters.AddWithValue("dict", (object?)DictionaryId ?? DBNull.Value);
            Dec(cmd, "lsl", Lsl); Dec(cmd, "usl", Usl);
            Dec(cmd, "alo", AlertLo); Dec(cmd, "ahi", AlertHi);
            Dec(cmd, "aclo", ActionLo); Dec(cmd, "achi", ActionHi);
            cmd.Parameters.AddWithValue("crit", Critical);
            cmd.Parameters.AddWithValue("reg", Regulatory);
            cmd.Parameters.AddWithValue("syn", Synonyms
                .Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries));
        }
    }

    private static bool Wrong(decimal? lo, decimal? hi) =>
        lo is { } l && hi is { } h && l > h;

    private static void Dec(NpgsqlCommand cmd, string name, decimal? v) =>
        cmd.Parameters.Add(new NpgsqlParameter(name, NpgsqlDbType.Numeric)
        {
            Value = v is null ? DBNull.Value : v.Value,
        });

    private decimal? Num(string field)
    {
        var raw = Request.Form[field].ToString().Trim();
        return raw.Length > 0 &&
               decimal.TryParse(raw, NumberStyles.Any, CultureInfo.InvariantCulture, out var d)
            ? d : null;
    }

    private async Task LoadChoicesAsync(TenantContext.Scope s)
    {
        await using (var cmd = Sql(s,
            "select id, code, name from keel.uom where status = 'ACTIVE' order by code;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Units.Add(new Choice(r.GetGuid(0), r.GetString(1), r.GetString(2)));
        }

        await using (var cmd = Sql(s,
            "select id, code, name from keel.dictionary order by name;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Lists.Add(new Choice(r.GetGuid(0), r.GetString(1), r.GetString(2)));
        }
    }
}
