using System.Text;
using System.Text.Json;
using Keel.Attestation;
using Keel.Export;
using Npgsql;

namespace Keel.Cli;

internal static class ExportCommands
{
    /// <summary>
    /// Builds an Inspection Export for a tenant and date range.
    ///
    /// The exported entry rows carry `template_source_hash` and
    /// `attachment_hashes` alongside the entry's own columns, because the
    /// offline verifier must be able to rebuild the canonical form without
    /// joining back to a database it will not have.
    /// </summary>
    internal static async Task<int> ExportAsync(
        NpgsqlConnection conn, NpgsqlTransaction tx, Guid tenant,
        DateTimeOffset from, DateTimeOffset to,
        string outPath, System.Security.Cryptography.ECDsa? key, string? keyId,
        string generatedBy)
    {
        using var bundle = new InspectionBundleWriter(outPath);

        var entries = await JsonRowsAsync(conn, tx, """
            select jsonb_build_object(
                'id', e.id,
                'template_version_id', e.template_version_id,
                'template_source_hash', encode(tv.source_hash, 'hex'),
                'asset_id', e.asset_id,
                'observed_at_utc', to_char(e.observed_at_utc at time zone 'UTC',
                                           'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
                'observed_offset_min', e.observed_offset_min,
                'observed_tz', e.observed_tz,
                'batch_ref', e.batch_ref,
                'lot_ref', e.lot_ref,
                'status', e.status,
                'recorded_at_utc', e.recorded_at_utc,
                'late_entry_minutes', e.late_entry_minutes,
                'entered_by_printed_name', e.entered_by_printed_name,
                'supersedes_id', e.supersedes_id,
                'superseded_by_id', e.superseded_by_id,
                'correction_reason_code', e.correction_reason_code,
                'attachment_hashes', coalesce((
                    select jsonb_agg(encode(a.content_hash,'hex')
                                     order by encode(a.content_hash,'hex'))
                      from keel.attachment a
                     where a.entry_id = e.id and a.status = 'PRESENT'), '[]'::jsonb))::text
            from keel.log_entry e
            join keel.template_version tv on tv.id = e.template_version_id
            where e.observed_at_utc >= @from and e.observed_at_utc < @to
            order by e.observed_at_utc, e.id
            """, from, to);
        bundle.AddJsonl("data/entries.jsonl", entries);

        var values = await JsonRowsAsync(conn, tx, """
            select jsonb_build_object(
                'entry_id', v.entry_id,
                'template_parameter_id', v.template_parameter_id,
                'row_ordinal', v.row_ordinal,
                'num_value', v.num_value,
                'txt_value', v.txt_value,
                'bool_value', v.bool_value,
                'ts_value', case when v.ts_value is null then null
                                 else to_char(v.ts_value at time zone 'UTC',
                                              'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') end,
                'uom_code', v.uom_code,
                'label_at_capture', v.label_at_capture,
                'raw_value', v.raw_value,
                'not_recorded_reason_code', v.not_recorded_reason_code,
                'breach_level', v.breach_level,
                'source', v.source)::text
            from keel.parameter_value v
            where v.observed_at_utc >= @from and v.observed_at_utc < @to
            order by v.entry_id, v.template_parameter_id, v.row_ordinal
            """, from, to);
        bundle.AddJsonl("data/parameter_values.jsonl", values);

        var signatures = await JsonRowsAsync(conn, tx, """
            select jsonb_build_object(
                'id', s.id,
                'record_type', s.record_type,
                'record_id', s.record_id,
                'content_hash', encode(s.content_hash, 'hex'),
                'meaning_code', s.meaning_code,
                'meaning_text', s.meaning_text,
                'signer_printed_name', s.signer_printed_name,
                'signer_username', s.signer_username,
                'signer_role', s.signer_role,
                'executed_at_utc', to_char(s.executed_at_utc at time zone 'UTC',
                                           'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
                'utc_offset_min', s.utc_offset_min,
                'tz_id', s.tz_id,
                'auth_method', s.auth_method,
                'components', array_length(s.components_presented, 1),
                'invalidated_at', s.invalidated_at)::text
            from keel.signature s
            join keel.log_entry e on e.id = s.record_id
            where s.record_type = 'log_entry'
              and e.observed_at_utc >= @from and e.observed_at_utc < @to
            order by s.executed_at_utc
            """, from, to);
        bundle.AddJsonl("data/signatures.jsonl", signatures);

        // 11.10(e): the audit trail must be available for agency review. An
        // export without it is not a complete copy.
        //
        // Select by ORDINAL RANGE, not by timestamp.
        //
        // chain_ordinal is assigned in seq order, which for concurrent writers
        // is not exactly occurred_at order. Filtering the audit trail by time
        // can therefore skip an ordinal, and a skipped ordinal is precisely
        // what the verifier reports as "an audit event is missing". So the
        // window is converted to the ordinal span it touches, and everything
        // in that span is exported — denser than asked for, never sparser.
        var bounds = await ScalarPairAsync(conn, tx, """
            select coalesce(min(a.chain_ordinal), 0), coalesce(max(a.chain_ordinal), -1)
            from keel.audit_event a
            where a.occurred_at_utc >= @from and a.occurred_at_utc < @to
              and a.chain_ordinal is not null
            """, from, to);

        var unchained = await ScalarLongAsync(conn, tx, """
            select count(*) from keel.audit_event a
            where a.occurred_at_utc >= @from and a.occurred_at_utc < @to
              and a.chain_ordinal is null
            """, from, to);

        // Export is strictly read-only — the whole transaction is rolled back —
        // so it does not chain the tail itself. An unchained event has no hash,
        // and exporting one would produce an audit trail the offline verifier
        // must refuse. Better to stop here and say which command fixes it.
        if (unchained > 0)
        {
            Console.Error.WriteLine(
                $"REFUSING TO EXPORT: {unchained} audit event(s) in this window are not yet " +
                "chained, so they carry no integrity hash. An Inspection Export whose audit " +
                "trail cannot be verified is not a complete copy (21 CFR 11.10(b), (e)).\n" +
                "Run:  keel checkpoint --tenant <id> --key <private.pem>   then export again.");
            return 3;
        }

        var audit = await JsonRowsAsync(conn, tx, """
            select jsonb_build_object(
                'chain_ordinal', a.chain_ordinal,
                'id', a.id,
                'tenant_id', a.tenant_id,
                'entity', a.entity,
                'entity_id', a.entity_id,
                'entity_version', a.entity_version,
                'field', a.field,
                'action', a.action,
                'old_val', a.old_val,
                'new_val', a.new_val,
                'reason_code', a.reason_code,
                'reason_text', a.reason_text,
                'actor_id', a.actor_id,
                'actor_printed_name', a.actor_printed_name,
                'actor_username', a.actor_username,
                'actor_role', a.actor_role,
                'source', a.source,
                'device_id', a.device_id,
                -- host(): the digest renders inet without the mask, so the
                -- export must carry the same rendering or every hash differs.
                'ip', host(a.ip),
                'app_version', a.app_version,
                'signature_ref', a.signature_ref,
                'occurred_at_utc', to_char(a.occurred_at_utc at time zone 'UTC',
                                           'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
                'utc_offset_min', a.utc_offset_min,
                'tz_id', a.tz_id,
                'hash', encode(a.hash, 'hex'),
                'prev_hash', encode(a.prev_hash, 'hex'))::text
            from keel.audit_event a
            where a.chain_ordinal between @from_ordinal and @to_ordinal
            order by a.chain_ordinal
            """, ("from_ordinal", bounds.Min), ("to_ordinal", bounds.Max));
        bundle.AddJsonl("data/audit_events.jsonl", audit);

        // The checkpoints are what make the chain worth walking: each is signed
        // by a key the database never holds and commits to a head hash, so a
        // rewritten-and-rehashed chain still fails against them.
        var checkpoints = await JsonRowsAsync(conn, tx, """
            select jsonb_build_object(
                'tenant_id', c.tenant_id,
                'from_ordinal', c.from_ordinal,
                'to_ordinal', c.to_ordinal,
                'event_count', c.event_count,
                'head_hash_hex', c.head_hash_hex,
                'created_at', to_char(c.created_at at time zone 'UTC',
                                      'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
                'signature_alg', c.signature_alg,
                'signing_key_id', c.signing_key_id,
                'signature_b64', c.signature_b64,
                'signed_statement', c.signed_statement,
                'worm_uri', c.worm_uri)::text
            from keel.checkpoint_verification c
            where c.signature is not null
              and c.to_ordinal >= @from_ordinal
              and c.from_ordinal <= @to_ordinal
            order by c.from_ordinal
            """, ("from_ordinal", bounds.Min), ("to_ordinal", bounds.Max));
        bundle.AddJsonl("data/audit_checkpoints.jsonl", checkpoints);

        var templates = await JsonRowsAsync(conn, tx, """
            select jsonb_build_object(
                'id', tv.id, 'template_code', t.code, 'version', tv.version,
                'status', tv.status, 'effective_period', tv.effective_period::text,
                'source_hash', encode(tv.source_hash, 'hex'),
                'source_yaml', tv.source_yaml)::text
            from keel.template_version tv
            join keel.template t on t.id = tv.template_id
            where exists (select 1 from keel.log_entry e
                           where e.template_version_id = tv.id
                             and e.observed_at_utc >= @from and e.observed_at_utc < @to)
            order by t.code, tv.version
            """, from, to);
        bundle.AddJsonl("data/template_versions.jsonl", templates);

        // Human-readable rendition. HTML rather than PDF/A: rendering PDF
        // needs a headless browser service that is not part of this artifact
        // yet (see docs/provenance.md). HTML still satisfies 11.10(b)'s
        // "human readable form" and needs no software to open.
        var renditions = 0;
        foreach (var line in entries)
        {
            var e = JsonDocument.Parse(line).RootElement;
            var id = e.GetProperty("id").GetString()!;
            bundle.AddText($"renditions/entry-{id}.html",
                RenderEntryHtml(e, values, signatures));
            renditions++;
        }

        var manifest = JsonSerializer.Serialize(new
        {
            bundle = "keel-inspection-export-v1",
            generatedAtUtc = DateTimeOffset.UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"),
            generatedBy,
            tenantId = tenant,
            scope = new { fromUtc = from, toUtc = to },
            counts = new
            {
                entries = entries.Count,
                values = values.Count,
                signatures = signatures.Count,
                auditEvents = audit.Count,
                auditCheckpoints = checkpoints.Count,
                templateVersions = templates.Count,
                renditions
            },
            // Declared so the verifier's "ordinals A–B dense" finding can be
            // read against what the export set out to cover.
            auditChainSegment = bounds.Max >= bounds.Min
                ? new { fromOrdinal = bounds.Min, toOrdinal = bounds.Max }
                : null,
            note = "Verify with verify/keel-verify-bundle. Do not trust a copy that fails."
        }, new JsonSerializerOptions { WriteIndented = true });

        bundle.AddText("manifest.json", manifest);
        bundle.AddText("README.txt", InspectionBundleWriter.Readme);
        bundle.Finish(key, keyId);

        Console.WriteLine($"entries          : {entries.Count}");
        Console.WriteLine($"values           : {values.Count}");
        Console.WriteLine($"signatures       : {signatures.Count}");
        Console.WriteLine($"audit events     : {audit.Count}" +
                          (bounds.Max >= bounds.Min
                              ? $"  (ordinals {bounds.Min}-{bounds.Max})" : ""));
        Console.WriteLine($"audit checkpoints: {checkpoints.Count}" +
                          (checkpoints.Count == 0
                              ? "  (chain head is unattested — see docs/provenance.md)" : ""));
        Console.WriteLine($"template versions: {templates.Count}");
        Console.WriteLine($"renditions       : {renditions}");
        Console.WriteLine($"written          : {outPath}" +
                          (key is null ? "  (UNSIGNED)" : $"  signed with {keyId}"));
        return 0;
    }

    private static string RenderEntryHtml(JsonElement entry, List<string> values, List<string> signatures)
    {
        var id = entry.GetProperty("id").GetString()!;
        var sb = new StringBuilder();
        sb.Append("<!doctype html><meta charset=\"utf-8\"><title>Entry ").Append(id).Append("</title>");
        sb.Append("<style>body{font:14px/1.5 system-ui,sans-serif;margin:2rem;max-width:60rem}")
          .Append("table{border-collapse:collapse;width:100%;margin:1rem 0}")
          .Append("th,td{border:1px solid #ccc;padding:.4rem .6rem;text-align:left}")
          .Append("th{background:#f4f4f4}.b-SPEC{background:#fdd}.b-ACTION{background:#fe9}")
          .Append(".b-ALERT{background:#ffd}</style>");

        sb.Append("<h1>Log entry</h1><table>");
        foreach (var p in entry.EnumerateObject())
        {
            if (p.Name == "attachment_hashes") continue;
            sb.Append("<tr><th>").Append(Esc(p.Name)).Append("</th><td>")
              .Append(Esc(p.Value.ToString())).Append("</td></tr>");
        }
        sb.Append("</table>");

        sb.Append("<h2>Values</h2><table><tr><th>Parameter</th><th>Value</th><th>Unit</th>")
          .Append("<th>Breach</th><th>Not recorded</th></tr>");
        foreach (var line in values)
        {
            var v = JsonDocument.Parse(line).RootElement;
            if (v.GetProperty("entry_id").GetString() != id) continue;
            var breach = v.GetProperty("breach_level").GetString() ?? "NONE";
            sb.Append("<tr class=\"b-").Append(Esc(breach)).Append("\"><td>")
              .Append(Esc(Text(v, "label_at_capture"))).Append("</td><td>")
              .Append(Esc(Text(v, "num_value") ?? Text(v, "txt_value") ?? "")).Append("</td><td>")
              .Append(Esc(Text(v, "uom_code") ?? "")).Append("</td><td>")
              .Append(Esc(breach)).Append("</td><td>")
              .Append(Esc(Text(v, "not_recorded_reason_code") ?? "")).Append("</td></tr>");
        }
        sb.Append("</table>");

        // 11.50: the signature manifestation must appear in the human-readable
        // form, carrying the printed name, the time, and the MEANING.
        sb.Append("<h2>Signatures</h2><table><tr><th>Meaning</th><th>Signed by</th>")
          .Append("<th>Username</th><th>Executed (UTC)</th><th>Zone</th><th>Method</th></tr>");
        foreach (var line in signatures)
        {
            var s = JsonDocument.Parse(line).RootElement;
            if (s.GetProperty("record_id").GetString() != id) continue;
            sb.Append("<tr><td>").Append(Esc(Text(s, "meaning_text"))).Append("</td><td>")
              .Append(Esc(Text(s, "signer_printed_name"))).Append("</td><td>")
              .Append(Esc(Text(s, "signer_username") ?? "")).Append("</td><td>")
              .Append(Esc(Text(s, "executed_at_utc"))).Append("</td><td>")
              .Append(Esc(Text(s, "tz_id"))).Append("</td><td>")
              .Append(Esc(Text(s, "auth_method"))).Append("</td></tr>");
        }
        sb.Append("</table>");
        return sb.ToString();
    }

    private static string? Text(JsonElement e, string name)
        => e.TryGetProperty(name, out var v) && v.ValueKind != JsonValueKind.Null
            ? (v.ValueKind == JsonValueKind.String ? v.GetString() : v.GetRawText())
            : null;

    private static string Esc(string? s) => (s ?? "")
        .Replace("&", "&amp;").Replace("<", "&lt;").Replace(">", "&gt;");

    private static async Task<List<string>> JsonRowsAsync(
        NpgsqlConnection conn, NpgsqlTransaction tx, string sql,
        DateTimeOffset from, DateTimeOffset to)
    {
        var rows = new List<string>();
        await using var cmd = new NpgsqlCommand(sql, conn, tx);
        cmd.Parameters.AddWithValue("from", from.UtcDateTime);
        cmd.Parameters.AddWithValue("to", to.UtcDateTime);
        await using var r = await cmd.ExecuteReaderAsync();
        while (await r.ReadAsync()) rows.Add(r.GetString(0));
        return rows;
    }

    private static async Task<List<string>> JsonRowsAsync(
        NpgsqlConnection conn, NpgsqlTransaction tx, string sql,
        params (string Name, long Value)[] args)
    {
        var rows = new List<string>();
        await using var cmd = new NpgsqlCommand(sql, conn, tx);
        foreach (var (name, value) in args) cmd.Parameters.AddWithValue(name, value);
        await using var r = await cmd.ExecuteReaderAsync();
        while (await r.ReadAsync()) rows.Add(r.GetString(0));
        return rows;
    }

    private static async Task<(long Min, long Max)> ScalarPairAsync(
        NpgsqlConnection conn, NpgsqlTransaction tx, string sql,
        DateTimeOffset from, DateTimeOffset to)
    {
        await using var cmd = new NpgsqlCommand(sql, conn, tx);
        cmd.Parameters.AddWithValue("from", from.UtcDateTime);
        cmd.Parameters.AddWithValue("to", to.UtcDateTime);
        await using var r = await cmd.ExecuteReaderAsync();
        await r.ReadAsync();
        return (r.GetInt64(0), r.GetInt64(1));
    }

    private static async Task<long> ScalarLongAsync(
        NpgsqlConnection conn, NpgsqlTransaction tx, string sql,
        DateTimeOffset from, DateTimeOffset to)
    {
        await using var cmd = new NpgsqlCommand(sql, conn, tx);
        cmd.Parameters.AddWithValue("from", from.UtcDateTime);
        cmd.Parameters.AddWithValue("to", to.UtcDateTime);
        return (long)(await cmd.ExecuteScalarAsync())!;
    }
}
