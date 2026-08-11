using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;

namespace Keel.Api.Pages.Reports;

/// <summary>
/// The human readable form of one record â€” the thing an inspector is handed.
///
/// 21 CFR 11.50(a) is specific about what must appear on any human readable
/// form of a signed record: the printed name of the signer, the date and time
/// of signing, and the MEANING of the signature. Not the role, not a tick â€”
/// the meaning. All three are on this page, and the audit trail comes with it
/// because 11.10(e) requires the trail to be available for review and copying
/// for the same period as the record itself.
///
/// It renders in the browser and prints to PDF. That is deliberate: the
/// customer can change this layout, because it is HTML and CSS rather than a
/// binary report definition that needs a designer tool to open.
/// </summary>
public class EntryRecordModel : ConsolePageModel
{
    // The printable record is a report; it is the copy that leaves the building.
    protected override string RequiredPermission => "report.run";

    public record Value(string Parameter, string Shown, string? Uom, string Breach,
                        string? NotRecorded, string? Limits);
    public record Signature(string Meaning, string By, string Username, DateTime At,
                            string Tz, string Method, int Components, string State);
    public record Audit(long? Ordinal, string Action, string? Field, string? Old,
                        string? New, string? Reason, string Actor, DateTime At);

    public Guid EntryId { get; private set; }
    public string TenantName { get; private set; } = "";
    public string Status { get; private set; } = "";
    public string Asset { get; private set; } = "";
    public string AssetName { get; private set; } = "";
    public string Template { get; private set; } = "";
    public string TemplateName { get; private set; } = "";
    public int TemplateVersion { get; private set; }
    public string TemplateHash { get; private set; } = "";
    public DateTime ObservedAt { get; private set; }
    public DateTime RecordedAt { get; private set; }
    public string Tz { get; private set; } = "";
    public int LateMinutes { get; private set; }
    public string? LateReason { get; private set; }
    public string EnteredBy { get; private set; } = "";
    public string? BatchRef { get; private set; }
    public DateTime GeneratedAt { get; } = DateTime.UtcNow;
    public string GeneratedBy => CurrentUser?.PrintedName ?? "";

    public List<Value> Values { get; } = [];
    public List<Signature> Signatures { get; } = [];
    public List<Audit> AuditTrail { get; } = [];

    public async Task<IActionResult> OnGetAsync(Guid id)
    {
        EntryId = id;
        await using var s = await OpenAsync();

        await using (var cmd = Sql(s, "select name from keel.tenant where id = keel.current_tenant_id();"))
            TenantName = (await cmd.ExecuteScalarAsync(HttpContext.RequestAborted)) as string ?? "";

        await using (var cmd = Sql(s, """
            select e.status::text, coalesce(a.code, 'â€”'), coalesce(a.name, ''),
                   t.code, t.name, tv.version, encode(tv.source_hash, 'hex'),
                   e.observed_at_utc, e.recorded_at_utc, e.observed_tz,
                   coalesce(e.late_entry_minutes, 0), e.late_entry_reason_code,
                   e.entered_by_printed_name, e.batch_ref
              from keel.log_entry e
              join keel.template_version tv on tv.id = e.template_version_id
              join keel.template t on t.id = tv.template_id
              left join keel.asset a on a.id = e.asset_id
             where e.id = @id;
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            if (!await r.ReadAsync(HttpContext.RequestAborted)) return NotFound();

            Status = r.GetString(0);
            Asset = r.GetString(1);
            AssetName = r.GetString(2);
            Template = r.GetString(3);
            TemplateName = r.GetString(4);
            TemplateVersion = r.GetInt32(5);
            TemplateHash = r.GetString(6)[..16];
            ObservedAt = r.GetDateTime(7);
            RecordedAt = r.GetDateTime(8);
            Tz = r.GetString(9);
            LateMinutes = r.GetInt32(10);
            LateReason = r.IsDBNull(11) ? null : r.GetString(11);
            EnteredBy = r.GetString(12);
            BatchRef = r.IsDBNull(13) ? null : r.GetString(13);
        }

        // The label, the unit and the limits shown are the ones captured with
        // the value, not today's. A record from 2027 renders with 2027's
        // configuration forever â€” that is the whole point of binding a value
        // to an immutable template version.
        await using (var cmd = Sql(s, """
            select coalesce(v.label_at_capture, pd.name),
                   coalesce(v.txt_value,
                            v.num_value::text,
                            v.bool_value::text,
                            v.ts_value::text,
                            'â€”'),
                   v.uom_code, v.breach_level, v.not_recorded_reason_code,
                   nullif(concat_ws(' / ',
                       case when tp.alert_lo is not null or tp.alert_hi is not null
                            then 'alert ' || coalesce(tp.alert_lo::text,'â€“') || 'â€¦' || coalesce(tp.alert_hi::text,'â€“')
                            when pd.alert_lo is not null or pd.alert_hi is not null
                            then 'alert ' || coalesce(pd.alert_lo::text,'â€“') || 'â€¦' || coalesce(pd.alert_hi::text,'â€“') end,
                       case when tp.action_lo is not null or tp.action_hi is not null
                            then 'action ' || coalesce(tp.action_lo::text,'â€“') || 'â€¦' || coalesce(tp.action_hi::text,'â€“')
                            when pd.action_lo is not null or pd.action_hi is not null
                            then 'action ' || coalesce(pd.action_lo::text,'â€“') || 'â€¦' || coalesce(pd.action_hi::text,'â€“') end,
                       case when tp.lsl is not null or tp.usl is not null
                            then 'spec ' || coalesce(tp.lsl::text,'â€“') || 'â€¦' || coalesce(tp.usl::text,'â€“')
                            when pd.lsl is not null or pd.usl is not null
                            then 'spec ' || coalesce(pd.lsl::text,'â€“') || 'â€¦' || coalesce(pd.usl::text,'â€“') end), '')
              from keel.parameter_value v
              join keel.parameter_def pd on pd.id = v.parameter_def_id
              left join keel.template_parameter tp on tp.id = v.template_parameter_id
             where v.entry_id = @id
             order by v.row_ordinal, pd.name;
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Values.Add(new Value(r.GetString(0), r.GetString(1),
                    r.IsDBNull(2) ? null : r.GetString(2), r.GetString(3),
                    r.IsDBNull(4) ? null : r.GetString(4),
                    r.IsDBNull(5) ? null : r.GetString(5)));
        }

        await using (var cmd = Sql(s, """
            select sg.meaning_text, sg.signer_printed_name,
                   coalesce(sg.signer_username, ''), sg.executed_at_utc, sg.tz_id,
                   sg.auth_method, coalesce(array_length(sg.components_presented, 1), 0),
                   keel.signature_state(sg.id)
              from keel.signature sg
             where sg.record_type = 'log_entry' and sg.record_id = @id
               and sg.invalidated_at is null
             order by sg.executed_at_utc;
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Signatures.Add(new Signature(r.GetString(0), r.GetString(1), r.GetString(2),
                    r.GetDateTime(3), r.GetString(4), r.GetString(5), r.GetInt32(6),
                    r.IsDBNull(7) ? "UNKNOWN" : r.GetString(7)));
        }

        await using (var cmd = Sql(s, """
            select ae.chain_ordinal, ae.action, ae.field,
                   ae.old_val #>> '{}', ae.new_val #>> '{}',
                   coalesce(ae.reason_text, ae.reason_code), ae.actor_printed_name,
                   ae.occurred_at_utc
              from keel.audit_event ae
             where ae.entity = 'log_entry' and ae.entity_id = @id
             order by ae.seq;
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
                AuditTrail.Add(new Audit(
                    r.IsDBNull(0) ? null : r.GetInt64(0), r.GetString(1),
                    r.IsDBNull(2) ? null : r.GetString(2),
                    r.IsDBNull(3) ? null : r.GetString(3),
                    r.IsDBNull(4) ? null : r.GetString(4),
                    r.IsDBNull(5) ? null : r.GetString(5),
                    r.GetString(6), r.GetDateTime(7)));
        }

        // The audit trail is recorded against the entry, but the signature
        // attempts are recorded against the signature entity. Both belong on
        // the record an inspector reads, including the refused ones â€” 11.300(d)
        // exists precisely so a denied attempt leaves a mark.
        await using (var cmd = Sql(s, """
            select null::bigint, ae.action, ae.field,
                   ae.old_val #>> '{}', ae.new_val #>> '{}',
                   coalesce(ae.reason_text, ae.reason_code), ae.actor_printed_name,
                   ae.occurred_at_utc
              from keel.audit_event ae
             where ae.entity = 'signature' and ae.entity_id = @id
             order by ae.seq;
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
                AuditTrail.Add(new Audit(null, r.GetString(1),
                    r.IsDBNull(2) ? null : r.GetString(2),
                    r.IsDBNull(3) ? null : r.GetString(3),
                    r.IsDBNull(4) ? null : r.GetString(4),
                    r.IsDBNull(5) ? null : r.GetString(5),
                    r.GetString(6), r.GetDateTime(7)));
        }
        AuditTrail.Sort((a, b) => a.At.CompareTo(b.At));

        return Page();
    }
}
