using Npgsql;
using NpgsqlTypes;

namespace Keel.Api.Console;

/// <summary>One option on a pick list, as captured in the dictionary.</summary>
public sealed record FieldOption(string Key, string Label, bool IsDeviation);

/// <summary>
/// One input on a round form, resolved from the template version.
///
/// Everything a screen needs to draw the field AND everything the database
/// needs to store its value, in one shape — because the two used to be built
/// separately on the capture screen and the correction screen, and a
/// parameter type that rendered on one and not the other was a bug waiting
/// for a customer to find.
/// </summary>
public sealed record FieldSpec(
    Guid TemplateParameterId,
    string Code,
    string Name,
    string DataType,
    string? Uom,
    bool Required,
    string Section,
    string? HelpText,
    decimal? Lsl, decimal? Usl,
    decimal? AlertLo, decimal? AlertHi,
    decimal? ActionLo, decimal? ActionHi,
    IReadOnlyList<FieldOption> Options,
    string? Current,
    string? CurrentNotRecorded,
    string CurrentBreach)
{
    public string InputName => $"p_{TemplateParameterId}";
    public string ReasonName => $"r_{TemplateParameterId}";

    /// <summary>The three tiers, as a person reads them.</summary>
    public IReadOnlyList<string> LimitSummary
    {
        get
        {
            var l = new List<string>();
            static string R(decimal? lo, decimal? hi) =>
                $"{lo?.ToString() ?? "–"} … {hi?.ToString() ?? "–"}";
            if (AlertLo is not null || AlertHi is not null) l.Add($"alert {R(AlertLo, AlertHi)}");
            if (ActionLo is not null || ActionHi is not null) l.Add($"action {R(ActionLo, ActionHi)}");
            if (Lsl is not null || Usl is not null) l.Add($"spec {R(Lsl, Usl)}");
            return l;
        }
    }
}

/// <summary>
/// Loading a template's fields, and writing the values back.
///
/// One implementation, used by capture and by correction. The alternative was
/// two, and two is how a form ends up accepting a value on one screen that
/// the other cannot show.
/// </summary>
public static class TemplateForm
{
    /// <summary>
    /// Reads the fields of a template version, optionally with the values an
    /// existing entry recorded against them.
    ///
    /// Limits resolve template-parameter-first, falling back to the parameter
    /// catalogue: a round may tighten a limit for one asset without changing
    /// what the parameter means everywhere else.
    /// </summary>
    public static async Task<List<FieldSpec>> LoadAsync(
        NpgsqlConnection conn, NpgsqlTransaction tx,
        Guid templateVersionId, Guid? entryId, CancellationToken ct)
    {
        var fields = new List<FieldSpec>();
        var options = new Dictionary<Guid, List<FieldOption>>();

        await using (var cmd = new NpgsqlCommand("""
            select tp.id, o.key, o.label, o.is_deviation
              from keel.section sec
              join keel.template_parameter tp on tp.section_id = sec.id
              join keel.parameter_def pd on pd.id = tp.parameter_def_id
              join keel.dictionary_option o on o.dictionary_id = pd.dictionary_id
             where sec.template_version_id = @tv and o.active
             order by tp.id, o.ordinal;
            """, conn, tx))
        {
            cmd.Parameters.AddWithValue("tv", templateVersionId);
            await using var r = await cmd.ExecuteReaderAsync(ct);
            while (await r.ReadAsync(ct))
            {
                var id = r.GetGuid(0);
                if (!options.TryGetValue(id, out var list))
                    options[id] = list = [];
                list.Add(new FieldOption(r.GetString(1), r.GetString(2), r.GetBoolean(3)));
            }
        }

        await using (var cmd = new NpgsqlCommand("""
            select tp.id, pd.code, pd.name, pd.data_type::text, u.code,
                   tp.required, sec.title, tp.help_text,
                   coalesce(tp.lsl, pd.lsl), coalesce(tp.usl, pd.usl),
                   coalesce(tp.alert_lo, pd.alert_lo), coalesce(tp.alert_hi, pd.alert_hi),
                   coalesce(tp.action_lo, pd.action_lo), coalesce(tp.action_hi, pd.action_hi),
                   coalesce(v.txt_value, v.num_value::text, v.bool_value::text,
                            to_char(v.ts_value, 'YYYY-MM-DD"T"HH24:MI')),
                   v.not_recorded_reason_code,
                   coalesce(v.breach_level, 'NONE')
              from keel.section sec
              join keel.template_parameter tp on tp.section_id = sec.id
              join keel.parameter_def pd on pd.id = tp.parameter_def_id
              left join keel.uom u on u.id = pd.uom_id
              left join keel.parameter_value v
                     on v.template_parameter_id = tp.id
                    and v.entry_id = @entry
             where sec.template_version_id = @tv
             order by sec.ordinal, tp.ordinal;
            """, conn, tx))
        {
            cmd.Parameters.AddWithValue("tv", templateVersionId);
            cmd.Parameters.AddWithValue("entry", (object?)entryId ?? DBNull.Value);

            await using var r = await cmd.ExecuteReaderAsync(ct);
            while (await r.ReadAsync(ct))
            {
                var id = r.GetGuid(0);
                fields.Add(new FieldSpec(
                    id, r.GetString(1), r.GetString(2), r.GetString(3),
                    r.IsDBNull(4) ? null : r.GetString(4),
                    r.GetBoolean(5), r.GetString(6),
                    r.IsDBNull(7) ? null : r.GetString(7),
                    r.IsDBNull(8) ? null : r.GetDecimal(8),
                    r.IsDBNull(9) ? null : r.GetDecimal(9),
                    r.IsDBNull(10) ? null : r.GetDecimal(10),
                    r.IsDBNull(11) ? null : r.GetDecimal(11),
                    r.IsDBNull(12) ? null : r.GetDecimal(12),
                    r.IsDBNull(13) ? null : r.GetDecimal(13),
                    options.TryGetValue(id, out var o) ? o : [],
                    r.IsDBNull(14) ? null : r.GetString(14),
                    r.IsDBNull(15) ? null : r.GetString(15),
                    r.GetString(16)));
            }
        }

        return fields;
    }

    /// <summary>
    /// Writes one submitted value, in the column its type belongs in.
    ///
    /// The typed columns are the point: a numeric reading in num_value can be
    /// trended, averaged and compared against a limit, and the database
    /// classifies it on the way in. The same number in a text column is a
    /// string that happens to look like a number, and every one of those
    /// operations becomes a cast that fails on the first "approx 9.5".
    ///
    /// Returns the number of rows written, which is 0 when the operator left
    /// the field blank and gave no reason.
    /// </summary>
    public static async Task<int> WriteValueAsync(
        NpgsqlConnection conn, NpgsqlTransaction tx,
        Guid entryId, FieldSpec f, string raw, string notRecorded,
        DateTime observedUtc, CancellationToken ct)
    {
        raw = raw.Trim();
        notRecorded = notRecorded.Trim();
        if (raw.Length == 0 && notRecorded.Length == 0) return 0;

        object num = DBNull.Value, txt = DBNull.Value, bit = DBNull.Value, ts = DBNull.Value;

        if (raw.Length > 0)
        {
            switch (f.DataType)
            {
                case "NUMERIC" or "COUNTER":
                    if (decimal.TryParse(raw, out var d)) num = d;
                    else txt = raw;   // keep what they typed rather than lose it
                    break;

                case "BOOLEAN":
                    bit = raw is "true" or "TRUE" or "yes" or "PASS" or "1";
                    break;

                case "DATE" or "TIME" or "DATETIME":
                    if (DateTime.TryParse(raw, out var when))
                        ts = DateTime.SpecifyKind(when, DateTimeKind.Utc);
                    else txt = raw;
                    break;

                default:
                    txt = raw;
                    break;
            }
        }

        await using var cmd = new NpgsqlCommand("""
            insert into keel.parameter_value
              (tenant_id, entry_id, template_parameter_id, parameter_def_id,
               num_value, txt_value, bool_value, ts_value,
               observed_at_utc, not_recorded_reason_code)
            select keel.current_tenant_id(), @e, tp.id, tp.parameter_def_id,
                   @num, @txt, @bit, @ts, @obs, @reason
              from keel.template_parameter tp where tp.id = @tp;
            """, conn, tx);
        cmd.Parameters.AddWithValue("e", entryId);
        cmd.Parameters.AddWithValue("tp", f.TemplateParameterId);
        cmd.Parameters.AddWithValue("obs", observedUtc);
        cmd.Parameters.Add(new NpgsqlParameter("num", NpgsqlDbType.Numeric) { Value = num });
        cmd.Parameters.AddWithValue("txt", txt);
        cmd.Parameters.Add(new NpgsqlParameter("bit", NpgsqlDbType.Boolean) { Value = bit });
        cmd.Parameters.Add(new NpgsqlParameter("ts", NpgsqlDbType.TimestampTz) { Value = ts });
        cmd.Parameters.AddWithValue("reason",
            raw.Length == 0 && notRecorded.Length > 0 ? notRecorded : (object)DBNull.Value);

        return await cmd.ExecuteNonQueryAsync(ct);
    }
}
