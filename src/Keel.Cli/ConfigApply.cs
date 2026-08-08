using System.Security.Cryptography;
using System.Text;
using Keel.Config;
using Npgsql;

namespace Keel.Cli;

/// <summary>
/// Applies a validated config tree to the database.
///
/// THE RULE THAT MAKES THIS COMPLIANT: apply NEVER mutates a published
/// template version. It creates a DRAFT. Publishing is a separate act that
/// requires a distinct approver, so the CLI structurally cannot bypass the
/// approval workflow that 21 CFR 11.10(k) requires over systems documentation.
/// That is a property of the code path, not a promise in a procedure.
/// </summary>
internal static class ConfigApply
{
    internal sealed record Outcome(string ResourceRef, string Action, string? Detail);

    internal static async Task<List<Outcome>> ApplyAsync(
        NpgsqlConnection conn, NpgsqlTransaction tx,
        ConfigSet set, Guid tenantId, Guid actorId, string? reason)
    {
        var outcomes = new List<Outcome>();

        foreach (var u in set.Uoms)          await UpsertUomAsync(conn, tx, u, tenantId, outcomes);
        foreach (var d in set.Dictionaries)  await UpsertDictionaryAsync(conn, tx, d, tenantId, actorId, outcomes);
        foreach (var p in set.Parameters)    await UpsertParameterAsync(conn, tx, p, tenantId, actorId, outcomes);
        foreach (var t in set.Templates)     await ApplyTemplateAsync(conn, tx, t, tenantId, actorId, reason, outcomes);

        return outcomes;
    }

    // ------------------------------------------------------------------ UoM

    private static async Task UpsertUomAsync(NpgsqlConnection c, NpgsqlTransaction tx,
        UomResource u, Guid tenant, List<Outcome> o)
    {
        await using var cmd = new NpgsqlCommand("""
            insert into keel.uom (tenant_id, code, name, dimension, si_factor, si_offset)
            values (@t, @code, @name, @dim, @f, @off)
            on conflict (tenant_id, code) do update
               set name = excluded.name, dimension = excluded.dimension,
                   si_factor = excluded.si_factor, si_offset = excluded.si_offset
            returning (xmax = 0) as inserted;
            """, c, tx);
        cmd.Parameters.AddWithValue("t", tenant);
        cmd.Parameters.AddWithValue("code", u.Metadata.Code);
        cmd.Parameters.AddWithValue("name", u.Metadata.Name);
        cmd.Parameters.AddWithValue("dim", u.Spec.Dimension);
        cmd.Parameters.AddWithValue("f", u.Spec.SiFactor);
        cmd.Parameters.AddWithValue("off", u.Spec.SiOffset);

        var inserted = (bool)(await cmd.ExecuteScalarAsync() ?? false);
        o.Add(new Outcome(u.Ref, inserted ? "created" : "unchanged/updated", null));
    }

    // ----------------------------------------------------------- Dictionary

    private static async Task UpsertDictionaryAsync(NpgsqlConnection c, NpgsqlTransaction tx,
        DictionaryResource d, Guid tenant, Guid actor, List<Outcome> o)
    {
        Guid dictId;
        await using (var cmd = new NpgsqlCommand("""
            insert into keel.dictionary (tenant_id, code, name, created_by)
            values (@t, @code, @name, @by)
            on conflict (tenant_id, code) do update set name = excluded.name
            returning id;
            """, c, tx))
        {
            cmd.Parameters.AddWithValue("t", tenant);
            cmd.Parameters.AddWithValue("code", d.Metadata.Code);
            cmd.Parameters.AddWithValue("name", d.Metadata.Name);
            cmd.Parameters.AddWithValue("by", actor);
            dictId = (Guid)(await cmd.ExecuteScalarAsync())!;
        }

        // Options are never deleted, only deactivated: captured values
        // denormalise their label, but the key must remain resolvable.
        var ordinal = 0;
        var keys = new List<string>();
        foreach (var opt in d.Spec.Options)
        {
            ordinal++;
            keys.Add(opt.Key);
            await using var cmd = new NpgsqlCommand("""
                insert into keel.dictionary_option
                    (tenant_id, dictionary_id, ordinal, key, label, color, is_deviation, active)
                values (@t, @d, @ord, @k, @l, @c, @dev, true)
                on conflict (dictionary_id, key) do update
                   set ordinal = excluded.ordinal, label = excluded.label,
                       color = excluded.color, is_deviation = excluded.is_deviation,
                       active = true, deactivated_at = null, deactivated_by = null;
                """, c, tx);
            cmd.Parameters.AddWithValue("t", tenant);
            cmd.Parameters.AddWithValue("d", dictId);
            cmd.Parameters.AddWithValue("ord", ordinal);
            cmd.Parameters.AddWithValue("k", opt.Key);
            cmd.Parameters.AddWithValue("l", opt.Label);
            cmd.Parameters.AddWithValue("c", (object?)opt.Color ?? DBNull.Value);
            cmd.Parameters.AddWithValue("dev", opt.Deviation);
            await cmd.ExecuteNonQueryAsync();
        }

        await using (var cmd = new NpgsqlCommand("""
            update keel.dictionary_option
               set active = false, deactivated_at = now(), deactivated_by = @by
             where dictionary_id = @d and not (key = any(@keys)) and active;
            """, c, tx))
        {
            cmd.Parameters.AddWithValue("d", dictId);
            cmd.Parameters.AddWithValue("keys", keys.ToArray());
            cmd.Parameters.AddWithValue("by", actor);
            var deactivated = await cmd.ExecuteNonQueryAsync();
            o.Add(new Outcome(d.Ref, "applied",
                deactivated > 0 ? $"{deactivated} option(s) deactivated" : null));
        }
    }

    // ------------------------------------------------------------ Parameter

    private static async Task UpsertParameterAsync(NpgsqlConnection c, NpgsqlTransaction tx,
        ParameterResource p, Guid tenant, Guid actor, List<Outcome> o)
    {
        var s = p.Spec;
        await using var cmd = new NpgsqlCommand("""
            insert into keel.parameter_def
                (tenant_id, code, name, data_type, uom_id, precision, multiplying_factor,
                 lsl, usl, alert_lo, alert_hi, action_lo, action_hi,
                 dictionary_id, max_length, is_critical, is_regulatory, synonyms, created_by)
            values (@t, @code, @name, @dt::keel.param_data_type,
                    (select id from keel.uom where tenant_id = @t and code = @uom),
                    @prec, @mf, @lsl, @usl, @alo, @ahi, @clo, @chi,
                    (select id from keel.dictionary where tenant_id = @t and code = @dict),
                    @maxlen, @crit, @reg, @syn, @by)
            on conflict (tenant_id, code) do update
               set name = excluded.name, data_type = excluded.data_type,
                   uom_id = excluded.uom_id, precision = excluded.precision,
                   multiplying_factor = excluded.multiplying_factor,
                   lsl = excluded.lsl, usl = excluded.usl,
                   alert_lo = excluded.alert_lo, alert_hi = excluded.alert_hi,
                   action_lo = excluded.action_lo, action_hi = excluded.action_hi,
                   dictionary_id = excluded.dictionary_id, max_length = excluded.max_length,
                   is_critical = excluded.is_critical, is_regulatory = excluded.is_regulatory,
                   synonyms = excluded.synonyms
            returning (xmax = 0) as inserted;
            """, c, tx);

        cmd.Parameters.AddWithValue("t", tenant);
        cmd.Parameters.AddWithValue("code", p.Metadata.Code);
        cmd.Parameters.AddWithValue("name", p.Metadata.Name);
        cmd.Parameters.AddWithValue("dt", s.DataType);
        cmd.Parameters.AddWithValue("uom", (object?)s.Uom ?? DBNull.Value);
        cmd.Parameters.AddWithValue("prec", (object?)s.Precision ?? DBNull.Value);
        cmd.Parameters.AddWithValue("mf", (object?)s.MultiplyingFactor ?? DBNull.Value);
        cmd.Parameters.AddWithValue("lsl", (object?)s.SpecLimits?.Lo ?? DBNull.Value);
        cmd.Parameters.AddWithValue("usl", (object?)s.SpecLimits?.Hi ?? DBNull.Value);
        cmd.Parameters.AddWithValue("alo", (object?)s.AlertLimits?.Lo ?? DBNull.Value);
        cmd.Parameters.AddWithValue("ahi", (object?)s.AlertLimits?.Hi ?? DBNull.Value);
        cmd.Parameters.AddWithValue("clo", (object?)s.ActionLimits?.Lo ?? DBNull.Value);
        cmd.Parameters.AddWithValue("chi", (object?)s.ActionLimits?.Hi ?? DBNull.Value);
        cmd.Parameters.AddWithValue("dict", (object?)s.Dictionary ?? DBNull.Value);
        cmd.Parameters.AddWithValue("maxlen", (object?)s.MaxLength ?? DBNull.Value);
        cmd.Parameters.AddWithValue("crit", s.Critical);
        cmd.Parameters.AddWithValue("reg", s.Regulatory);
        cmd.Parameters.AddWithValue("syn", s.Synonyms.ToArray());
        cmd.Parameters.AddWithValue("by", actor);

        var inserted = (bool)(await cmd.ExecuteScalarAsync() ?? false);
        o.Add(new Outcome(p.Ref, inserted ? "created" : "updated", null));
    }

    // ------------------------------------------------------------- Template

    private static async Task ApplyTemplateAsync(NpgsqlConnection c, NpgsqlTransaction tx,
        TemplateResource t, Guid tenant, Guid actor, string? reason, List<Outcome> o)
    {
        var yaml = ConfigLoader.ToCanonicalYaml(t);
        var hash = SHA256.HashData(Encoding.UTF8.GetBytes(yaml));

        Guid templateId;
        await using (var cmd = new NpgsqlCommand("""
            insert into keel.template (tenant_id, code, name, category, created_by)
            values (@t, @code, @name, @cat, @by)
            on conflict (tenant_id, code) do update
               set name = excluded.name, category = excluded.category
            returning id;
            """, c, tx))
        {
            cmd.Parameters.AddWithValue("t", tenant);
            cmd.Parameters.AddWithValue("code", t.Metadata.Code);
            cmd.Parameters.AddWithValue("name", t.Metadata.Name);
            cmd.Parameters.AddWithValue("cat", (object?)t.Metadata.Category ?? DBNull.Value);
            cmd.Parameters.AddWithValue("by", actor);
            templateId = (Guid)(await cmd.ExecuteScalarAsync())!;
        }

        // Is the currently-in-force version already exactly this?
        await using (var cmd = new NpgsqlCommand("""
            select 1 from keel.template_version
             where template_id = @tpl and status = 'EFFECTIVE' and source_hash = @h;
            """, c, tx))
        {
            cmd.Parameters.AddWithValue("tpl", templateId);
            cmd.Parameters.AddWithValue("h", hash);
            if (await cmd.ExecuteScalarAsync() is not null)
            {
                o.Add(new Outcome(t.Ref, "unchanged", "matches the effective version"));
                return;
            }
        }

        // Reuse an existing DRAFT rather than stacking versions on repeated
        // applies. A draft has not been relied on by anyone, so replacing its
        // content is legitimate; a published version's is not.
        Guid? draftId = null;
        int nextVersion;
        await using (var cmd = new NpgsqlCommand("""
            select (select id from keel.template_version
                     where template_id = @tpl and status = 'DRAFT'
                     order by version desc limit 1),
                   coalesce((select max(version) from keel.template_version
                              where template_id = @tpl), 0) + 1;
            """, c, tx))
        {
            cmd.Parameters.AddWithValue("tpl", templateId);
            await using var r = await cmd.ExecuteReaderAsync();
            await r.ReadAsync();
            if (!await r.IsDBNullAsync(0)) draftId = r.GetGuid(0);
            nextVersion = r.GetInt32(1);
        }

        string action;
        Guid versionId;
        if (draftId is not null)
        {
            versionId = draftId.Value;
            await Exec(c, tx, "delete from keel.template_parameter where section_id in " +
                              "(select id from keel.section where template_version_id = @v)",
                       ("v", versionId));
            await Exec(c, tx, "delete from keel.section where template_version_id = @v",
                       ("v", versionId));
            await Exec(c, tx, "update keel.template_version set source_yaml = @y, source_hash = @h, " +
                              "change_reason = coalesce(@r, change_reason) where id = @v",
                       ("y", yaml), ("h", hash), ("r", (object?)reason ?? DBNull.Value), ("v", versionId));
            action = "draft updated";
        }
        else
        {
            await using var cmd = new NpgsqlCommand("""
                insert into keel.template_version
                    (tenant_id, template_id, version, status, source_yaml, source_hash,
                     schedule_pattern_code, signature_steps, created_by, change_reason)
                values (@t, @tpl, @v, 'DRAFT', @y, @h, @sched, @sig::jsonb, @by, @r)
                returning id;
                """, c, tx);
            cmd.Parameters.AddWithValue("t", tenant);
            cmd.Parameters.AddWithValue("tpl", templateId);
            cmd.Parameters.AddWithValue("v", nextVersion);
            cmd.Parameters.AddWithValue("y", yaml);
            cmd.Parameters.AddWithValue("h", hash);
            cmd.Parameters.AddWithValue("sched", (object?)t.Spec.Schedule ?? DBNull.Value);
            cmd.Parameters.AddWithValue("sig",
                System.Text.Json.JsonSerializer.Serialize(t.Spec.Signatures));
            cmd.Parameters.AddWithValue("by", actor);
            cmd.Parameters.AddWithValue("r", (object?)reason ?? DBNull.Value);
            versionId = (Guid)(await cmd.ExecuteScalarAsync())!;
            action = $"draft v{nextVersion} created";
        }

        await WriteSectionsAsync(c, tx, t, tenant, versionId);
        o.Add(new Outcome(t.Ref, action, "NOT published - run `keel promote` with an approver"));
    }

    private static async Task WriteSectionsAsync(NpgsqlConnection c, NpgsqlTransaction tx,
        TemplateResource t, Guid tenant, Guid versionId)
    {
        var sOrd = 0;
        foreach (var s in t.Spec.Sections)
        {
            sOrd++;
            Guid sectionId;
            await using (var cmd = new NpgsqlCommand("""
                insert into keel.section
                    (tenant_id, template_version_id, ordinal, code, title,
                     repeat_mode, repeat_source, min_rows, max_rows, visible_when)
                values (@t, @v, @ord, @code, @title, @mode, @src::jsonb, @min, @max, @vis)
                returning id;
                """, c, tx))
            {
                cmd.Parameters.AddWithValue("t", tenant);
                cmd.Parameters.AddWithValue("v", versionId);
                cmd.Parameters.AddWithValue("ord", sOrd);
                cmd.Parameters.AddWithValue("code", s.Code);
                cmd.Parameters.AddWithValue("title", s.Title);
                cmd.Parameters.AddWithValue("mode", s.Repeat?.Mode ?? "NONE");
                cmd.Parameters.AddWithValue("src", s.Repeat?.AssetFilter is null
                    ? DBNull.Value
                    : System.Text.Json.JsonSerializer.Serialize(new { assetFilter = s.Repeat.AssetFilter }));
                cmd.Parameters.AddWithValue("min", (object?)s.Repeat?.MinRows ?? DBNull.Value);
                cmd.Parameters.AddWithValue("max", (object?)s.Repeat?.MaxRows ?? DBNull.Value);
                cmd.Parameters.AddWithValue("vis", (object?)s.VisibleWhen ?? DBNull.Value);
                sectionId = (Guid)(await cmd.ExecuteScalarAsync())!;
            }

            var pOrd = 0;
            foreach (var p in s.Parameters)
            {
                pOrd++;
                await using var cmd = new NpgsqlCommand("""
                    insert into keel.template_parameter
                        (tenant_id, section_id, parameter_def_id, ordinal, required,
                         lsl, usl, alert_lo, alert_hi, action_lo, action_hi,
                         default_value, visible_when, required_when, calc_expr, calc_version,
                         photo_required, help_text)
                    values (@t, @s,
                            (select id from keel.parameter_def where tenant_id = @t and code = @code),
                            @ord, @req, @lsl, @usl, @alo, @ahi, @clo, @chi,
                            @def, @vis, @rw, @calc, @cv, @photo, @help);
                    """, c, tx);
                cmd.Parameters.AddWithValue("t", tenant);
                cmd.Parameters.AddWithValue("s", sectionId);
                cmd.Parameters.AddWithValue("code", p.Ref);
                cmd.Parameters.AddWithValue("ord", pOrd);
                cmd.Parameters.AddWithValue("req", p.Required);
                cmd.Parameters.AddWithValue("lsl", (object?)p.Overrides?.SpecLo ?? DBNull.Value);
                cmd.Parameters.AddWithValue("usl", (object?)p.Overrides?.SpecHi ?? DBNull.Value);
                cmd.Parameters.AddWithValue("alo", (object?)p.Overrides?.AlertLo ?? DBNull.Value);
                cmd.Parameters.AddWithValue("ahi", (object?)p.Overrides?.AlertHi ?? DBNull.Value);
                cmd.Parameters.AddWithValue("clo", (object?)p.Overrides?.ActionLo ?? DBNull.Value);
                cmd.Parameters.AddWithValue("chi", (object?)p.Overrides?.ActionHi ?? DBNull.Value);
                cmd.Parameters.AddWithValue("def", (object?)p.DefaultValue ?? DBNull.Value);
                cmd.Parameters.AddWithValue("vis", (object?)p.VisibleWhen ?? DBNull.Value);
                cmd.Parameters.AddWithValue("rw", (object?)p.RequiredWhen ?? DBNull.Value);
                cmd.Parameters.AddWithValue("calc", (object?)p.Computed ?? DBNull.Value);
                cmd.Parameters.AddWithValue("cv", p.Computed is null ? DBNull.Value : 1);
                cmd.Parameters.AddWithValue("photo", p.PhotoRequired);
                cmd.Parameters.AddWithValue("help", (object?)p.HelpText ?? DBNull.Value);
                await cmd.ExecuteNonQueryAsync();
            }
        }
    }

    private static async Task Exec(NpgsqlConnection c, NpgsqlTransaction tx,
                                   string sql, params (string, object)[] ps)
    {
        await using var cmd = new NpgsqlCommand(sql, c, tx);
        foreach (var (n, v) in ps) cmd.Parameters.AddWithValue(n, v);
        await cmd.ExecuteNonQueryAsync();
    }
}
