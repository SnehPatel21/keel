using Keel.Api.Console;

namespace Keel.Api.Pages.Setup;

/// <summary>
/// The parameter catalogue: everything the plant records.
///
/// Parameters live here once and are referenced by any number of rounds, which
/// is what lets a limit change in one place and take effect everywhere — and
/// what lets a value be trended across templates, because every reading
/// carries the parameter it belongs to, not just the form field it was typed
/// into.
/// </summary>
public class ParametersModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.config";

    public record Row(Guid Id, string Code, string Name, string DataType, string? Uom,
                      decimal? Lsl, decimal? Usl, decimal? AlertLo, decimal? AlertHi,
                      decimal? ActionLo, decimal? ActionHi, bool Critical,
                      string? List, int UsedBy, bool Active);

    public List<Row> Rows { get; } = [];
    public string? Query { get; private set; }

    public async Task OnGetAsync(string? q)
    {
        Query = q;
        await using var s = await OpenAsync();

        await using var cmd = Sql(s, """
            select pd.id, pd.code, pd.name, pd.data_type::text, u.code,
                   pd.lsl, pd.usl, pd.alert_lo, pd.alert_hi,
                   pd.action_lo, pd.action_hi, pd.is_critical, d.name,
                   (select count(distinct sec.template_version_id)
                      from keel.template_parameter tp
                      join keel.section sec on sec.id = tp.section_id
                     where tp.parameter_def_id = pd.id),
                   pd.status = 'ACTIVE'
              from keel.parameter_def pd
              left join keel.uom u on u.id = pd.uom_id
              left join keel.dictionary d on d.id = pd.dictionary_id
             where @q = '' or pd.code ilike '%' || @q || '%'
                            or pd.name ilike '%' || @q || '%'
                            or exists (select 1 from unnest(pd.synonyms) sy
                                        where sy ilike '%' || @q || '%')
             order by pd.code
             limit 500;
            """);
        cmd.Parameters.AddWithValue("q", q?.Trim() ?? "");

        await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await r.ReadAsync(HttpContext.RequestAborted))
        {
            Rows.Add(new Row(r.GetGuid(0), r.GetString(1), r.GetString(2), r.GetString(3),
                r.IsDBNull(4) ? null : r.GetString(4),
                r.IsDBNull(5) ? null : r.GetDecimal(5),
                r.IsDBNull(6) ? null : r.GetDecimal(6),
                r.IsDBNull(7) ? null : r.GetDecimal(7),
                r.IsDBNull(8) ? null : r.GetDecimal(8),
                r.IsDBNull(9) ? null : r.GetDecimal(9),
                r.IsDBNull(10) ? null : r.GetDecimal(10),
                r.GetBoolean(11),
                r.IsDBNull(12) ? null : r.GetString(12),
                (int)r.GetInt64(13), r.GetBoolean(14)));
        }
    }
}
