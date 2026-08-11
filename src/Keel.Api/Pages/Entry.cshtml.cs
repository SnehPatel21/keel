using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;
using Npgsql;

namespace Keel.Api.Pages;

/// <summary>
/// One entry, its readings, its signatures, and its audit trail.
///
/// This is the screen an inspector is shown. Everything on it is what the
/// record actually says: the labels and limits are the ones captured at the
/// time, and the signature manifestations carry the printed name, the moment
/// and the MEANING, because 21 CFR 11.50 requires all three on any human
/// readable form of the record.
/// </summary>
public class EntryModel : ConsolePageModel
{
    public record Value(string Parameter, decimal? Num, string? Text, string? Uom,
                        string Breach, string? NotRecorded);
    public record Signature(string Meaning, string By, string Username,
                            DateTime At, string Tz, string Method, int Components,
                            string State);
    public record Audit(long? Ordinal, string Action, string? Field, string? Old,
                        string? New, string? Reason, string Actor, DateTime At);
    public record Meaning(string Code, string Text);

    public Guid EntryId { get; private set; }
    public string Status { get; private set; } = "";
    public string Asset { get; private set; } = "";
    public string Template { get; private set; } = "";
    public int TemplateVersion { get; private set; }
    public DateTime ObservedAt { get; private set; }
    public DateTime RecordedAt { get; private set; }
    public int LateMinutes { get; private set; }
    public string EnteredBy { get; private set; } = "";

    public List<Value> Values { get; } = [];
    public List<Signature> Signatures { get; } = [];
    public List<Audit> AuditTrail { get; } = [];
    public List<Meaning> AvailableMeanings { get; } = [];

    public bool NeedsPassword { get; private set; } = true;

    /// <summary>The record this one corrected, if any.</summary>
    public Guid? Supersedes { get; private set; }
    /// <summary>The record that corrected this one, if any.</summary>
    public Guid? SupersededBy { get; private set; }
    public string? CorrectionReason { get; private set; }

    public async Task<IActionResult> OnGetAsync(Guid id)
    {
        EntryId = id;
        await using var s = await OpenAsync();
        if (!await LoadAsync(s, id)) return NotFound();
        return Page();
    }

    public async Task<IActionResult> OnPostSignAsync(Guid id, string meaning, string? password)
    {
        var auth = HttpContext.RequestServices.GetRequiredService<ConsoleAuth>();
        var u = CurrentUser!;

        // 11.200(a)(1): both components, unless this is a continuing session.
        var components = new List<string> { "userid" };
        if (!u.InContinuousSession || !string.IsNullOrEmpty(password))
        {
            if (string.IsNullOrEmpty(password) ||
                !await auth.VerifyPasswordAsync(u.TenantId, u.UserId, password,
                                                HttpContext.RequestAborted))
            {
                FlashError = "That password is not correct. Nothing has been signed.";
                return Redirect($"/entry/{id}");
            }
            components.Add("password");
        }

        await using var s = await OpenAsync();
        await using var cmd = Sql(s, """
            select (r).status, (r).deny_code, (r).deny_message
              from keel.sign_entry(@e, @u, @m, 'PASSWORD', @c) as r;
            """);
        cmd.Parameters.AddWithValue("e", id);
        cmd.Parameters.AddWithValue("u", u.UserId);
        cmd.Parameters.AddWithValue("m", meaning);
        cmd.Parameters.AddWithValue("c", components.ToArray());

        string status = "", denyMessage = "";
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            if (await r.ReadAsync(HttpContext.RequestAborted))
            {
                status = r.GetString(0);
                denyMessage = r.IsDBNull(2) ? "" : r.GetString(2);
            }
        }

        // Committed either way. A refusal writes a SIGN_DENIED audit row, and
        // rolling back would destroy the record that somebody tried — which
        // is exactly what 11.300(d) asks to be kept.
        await s.CommitAsync(HttpContext.RequestAborted);

        if (status == "SIGNED") Flash = "Signed.";
        else FlashError = denyMessage.Length > 0 ? denyMessage : "The signature was refused.";

        return Redirect($"/entry/{id}");
    }

    private async Task<bool> LoadAsync(TenantContext.Scope s, Guid id)
    {
        NeedsPassword = !CurrentUser!.InContinuousSession;

        await using (var cmd = Sql(s, """
            select e.status::text, coalesce(a.code, '—'), t.code, tv.version,
                   e.observed_at_utc, e.recorded_at_utc,
                   coalesce(e.late_entry_minutes, 0), e.entered_by_printed_name,
                   e.supersedes_id, e.superseded_by_id,
                   nullif(concat_ws(' — ', e.correction_reason_code,
                                    e.correction_reason_text), '')
              from keel.log_entry e
              join keel.template_version tv on tv.id = e.template_version_id
              join keel.template t on t.id = tv.template_id
              left join keel.asset a on a.id = e.asset_id
             where e.id = @id;
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            if (!await r.ReadAsync(HttpContext.RequestAborted)) return false;

            Status = r.GetString(0);
            Asset = r.GetString(1);
            Template = r.GetString(2);
            TemplateVersion = r.GetInt32(3);
            ObservedAt = r.GetDateTime(4);
            RecordedAt = r.GetDateTime(5);
            LateMinutes = r.GetInt32(6);
            EnteredBy = r.GetString(7);
            Supersedes = r.IsDBNull(8) ? null : r.GetGuid(8);
            SupersededBy = r.IsDBNull(9) ? null : r.GetGuid(9);
            CorrectionReason = r.IsDBNull(10) ? null : r.GetString(10);
        }

        await using (var cmd = Sql(s, """
            select coalesce(v.label_at_capture, pd.name), v.num_value, v.txt_value,
                   v.uom_code, v.breach_level, v.not_recorded_reason_code
              from keel.parameter_value v
              join keel.parameter_def pd on pd.id = v.parameter_def_id
             where v.entry_id = @id
             order by v.row_ordinal, pd.name;
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
            {
                Values.Add(new Value(
                    r.GetString(0),
                    r.IsDBNull(1) ? null : r.GetDecimal(1),
                    r.IsDBNull(2) ? null : r.GetString(2),
                    r.IsDBNull(3) ? null : r.GetString(3),
                    r.GetString(4),
                    r.IsDBNull(5) ? null : r.GetString(5)));
            }
        }

        await using (var cmd = Sql(s, """
            select sg.meaning_text, sg.signer_printed_name,
                   coalesce(sg.signer_username, ''), sg.executed_at_utc, sg.tz_id,
                   sg.auth_method, coalesce(array_length(sg.components_presented, 1), 0),
                   keel.signature_state(sg.id)
              from keel.signature sg
             where sg.record_type = 'log_entry' and sg.record_id = @id
             order by sg.executed_at_utc;
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
            {
                Signatures.Add(new Signature(
                    r.GetString(0), r.GetString(1), r.GetString(2), r.GetDateTime(3),
                    r.GetString(4), r.GetString(5), r.GetInt32(6),
                    r.IsDBNull(7) ? "UNKNOWN" : r.GetString(7)));
            }
        }

        await using (var cmd = Sql(s, """
            select ae.chain_ordinal, ae.action, ae.field,
                   ae.old_val #>> '{}', ae.new_val #>> '{}',
                   coalesce(ae.reason_text, ae.reason_code), ae.actor_printed_name,
                   ae.occurred_at_utc
              from keel.audit_event ae
             where ae.entity = 'log_entry' and ae.entity_id = @id
             order by ae.seq
             limit 60;
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
            {
                AuditTrail.Add(new Audit(
                    r.IsDBNull(0) ? null : r.GetInt64(0), r.GetString(1),
                    r.IsDBNull(2) ? null : r.GetString(2),
                    r.IsDBNull(3) ? null : r.GetString(3),
                    r.IsDBNull(4) ? null : r.GetString(4),
                    r.IsDBNull(5) ? null : r.GetString(5),
                    r.GetString(6), r.GetDateTime(7)));
            }
        }

        // Only meanings this person actually holds the right to use, and not
        // one already on the record. Offering a button that will be refused
        // teaches people to distrust the buttons.
        await using (var cmd = Sql(s, """
            select m.code, m.text
              from keel.signature_meaning m
             where m.code in ('PERFORM','VERIFY','REVIEW','APPROVE')
               and keel.user_has_permission(@u, m.permission_code)
               and not exists (select 1 from keel.signature x
                                where x.record_type = 'log_entry'
                                  and x.record_id = @id
                                  and x.meaning_code = m.code
                                  and x.invalidated_at is null)
             order by case m.code when 'PERFORM' then 1 when 'VERIFY' then 2
                                  when 'REVIEW' then 3 else 4 end;
            """))
        {
            cmd.Parameters.AddWithValue("u", CurrentUser.UserId);
            cmd.Parameters.AddWithValue("id", id);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
                AvailableMeanings.Add(new Meaning(r.GetString(0), r.GetString(1)));
        }

        return true;
    }
}
