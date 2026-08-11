using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;
using Npgsql;
using NpgsqlTypes;

namespace Keel.Api.Pages;

/// <summary>
/// Correcting a record.
///
/// There is no UPDATE here, and there is no UPDATE anywhere on a captured
/// value. A correction writes a NEW entry carrying the corrected readings,
/// and links it to the original with a mandatory reason code; the original
/// becomes AMENDED and stays readable forever, showing what it said and who
/// changed it.
///
/// 21 CFR 11.10(e): record changes "shall not obscure previously recorded
/// information". EU GMP Annex 11 cl.9: the reason for a change shall be
/// documented. A screen that let somebody overwrite a reading would fail both,
/// and no amount of audit logging afterwards would fix it â€” the old value has
/// to still BE there, not merely be described in a log.
///
/// The pleasant side effect is that this is the same operation the device
/// performs offline (ENTRY_CORRECT), so two people correcting the same reading
/// are not a merge conflict. They are two corrections, both recorded.
/// </summary>
public class CorrectModel : ConsolePageModel
{
    // Correcting a record is a supervisory act, held separately from
    // recording one. An operator writes down what they saw; changing what the
    // record says afterwards is a different authority, and 21 CFR 11.10(g)
    // asks that only authorised individuals be able to alter a record.
    protected override string RequiredPermission => "entry.correct";

    /// <summary>
    /// A fixed vocabulary, not free text alone.
    ///
    /// Free text cannot be counted, and "how often are we correcting
    /// transcription errors on this round" is a question a plant should be
    /// able to answer. The note is still required â€” the code says what kind
    /// of mistake it was, the note says what happened.
    /// </summary>
    public static readonly (string Code, string Label)[] Reasons =
    [
        ("TRANSCRIPTION_ERROR", "Transcription error â€” the value was read correctly and written down wrong"),
        ("WRONG_PARAMETER",     "Recorded against the wrong parameter"),
        ("WRONG_ASSET",         "Recorded against the wrong asset"),
        ("INSTRUMENT_ERROR",    "Instrument was faulty or out of calibration"),
        ("UNIT_ERROR",          "Recorded in the wrong unit"),
        ("LATE_INFORMATION",    "Corrected once further information became available"),
        ("OTHER",               "Other â€” explain below"),
    ];


    public Guid EntryId { get; private set; }
    public Guid TemplateVersionId { get; private set; }
    public Guid? AssetId { get; private set; }
    public string Asset { get; private set; } = "";
    public string Template { get; private set; } = "";
    public int TemplateVersion { get; private set; }
    public DateTime ObservedAt { get; private set; }
    public string Status { get; private set; } = "";
    public int SignatureCount { get; private set; }
    public string? Blocked { get; private set; }

    public List<FieldSpec> Fields { get; private set; } = [];

    public async Task<IActionResult> OnGetAsync(Guid id)
    {
        await using var s = await OpenAsync();
        if (!await LoadAsync(s, id)) return NotFound();
        return Page();
    }

    public async Task<IActionResult> OnPostAsync(Guid id)
    {
        var reasonCode = Request.Form["reasonCode"].ToString().Trim();
        var reasonText = Request.Form["reasonText"].ToString().Trim();

        if (reasonCode.Length == 0 || reasonText.Length == 0)
        {
            FlashError = "A correction needs both a reason code and a note " +
                         "(EU GMP Annex 11 cl.9). Nothing has been changed.";
            return Redirect($"/correct/{id}");
        }

        await using var s = await OpenAsync();
        if (!await LoadAsync(s, id)) return NotFound();

        if (Blocked is not null)
        {
            FlashError = Blocked;
            return Redirect($"/entry/{id}");
        }

        // Did anything actually change? Correcting a record to say exactly what
        // it already said produces a superseding entry, an AMENDED original and
        // a reason code documenting a change that did not happen. Refusing is
        // both kinder and more honest than filing that.
        var changes = 0;
        foreach (var f in Fields)
        {
            var raw = Request.Form[$"p_{f.TemplateParameterId}"].ToString().Trim();
            if (!string.Equals(raw, f.Current ?? "", StringComparison.Ordinal)) changes++;
        }
        if (changes == 0)
        {
            FlashError = "Nothing was changed, so there is nothing to correct.";
            return Redirect($"/correct/{id}");
        }

        var newId = CaptureModel.Uuid7();

        // The new entry carries the ORIGINAL observed time. The correction was
        // made now, but the reading was true then, and observed_at means when
        // the thing was true. recorded_at moves; observed_at must not.
        await using (var cmd = Sql(s, """
            insert into keel.log_entry
              (id, tenant_id, template_version_id, asset_id, observed_at_utc,
               observed_offset_min, observed_tz, entered_by, entered_by_printed_name,
               status)
            select @new, tenant_id, template_version_id, asset_id, observed_at_utc,
                   observed_offset_min, observed_tz, @by, @name, 'DRAFT'
              from keel.log_entry where id = @old;
            """))
        {
            cmd.Parameters.AddWithValue("new", newId);
            cmd.Parameters.AddWithValue("old", id);
            cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
            cmd.Parameters.AddWithValue("name", CurrentUser.PrintedName);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }

        // Every reading is written to the new entry, not only the changed ones.
        // A correction produces a complete record, because a partial one would
        // make "what did this round say after the correction" a question you
        // answer by merging two rows in your head.
        var written = 0;
        foreach (var f in Fields)
        {
            written += await TemplateForm.WriteValueAsync(
                s.Connection, s.Transaction, newId, f,
                Request.Form[f.InputName].ToString(),
                Request.Form[f.ReasonName].ToString(),
                ObservedAt, HttpContext.RequestAborted);
        }

        await using (var cmd = Sql(s,
            "select keel.supersede_entry(@old, @new, @code, @text);"))
        {
            cmd.Parameters.AddWithValue("old", id);
            cmd.Parameters.AddWithValue("new", newId);
            cmd.Parameters.AddWithValue("code", reasonCode);
            cmd.Parameters.AddWithValue("text", reasonText);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }

        await s.CommitAsync(HttpContext.RequestAborted);

        Flash = $"Corrected. {written} reading(s) recorded; the original is kept " +
                "and marked AMENDED.";
        return Redirect($"/entry/{newId}");
    }

    private async Task<bool> LoadAsync(TenantContext.Scope s, Guid id)
    {
        EntryId = id;

        await using (var cmd = Sql(s, """
            select e.template_version_id, e.asset_id, coalesce(a.code, 'â€”'),
                   t.code, tv.version, e.observed_at_utc, e.status::text,
                   e.superseded_by_id,
                   (select count(*) from keel.signature sg
                     where sg.record_type = 'log_entry' and sg.record_id = e.id
                       and sg.invalidated_at is null)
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

            TemplateVersionId = r.GetGuid(0);
            AssetId = r.IsDBNull(1) ? null : r.GetGuid(1);
            Asset = r.GetString(2);
            Template = r.GetString(3);
            TemplateVersion = r.GetInt32(4);
            ObservedAt = r.GetDateTime(5);
            Status = r.GetString(6);
            var supersededBy = r.IsDBNull(7) ? (Guid?)null : r.GetGuid(7);
            SignatureCount = (int)r.GetInt64(8);

            // Correcting a correction is fine. Correcting the thing that was
            // already corrected is not â€” the chain would fork, and "what does
            // this record say now" would stop having one answer.
            if (supersededBy is { } sb)
                Blocked = $"This record has already been corrected. " +
                          $"Correct the current version instead: /entry/{sb}";
            else if (Status == "VOID")
                Blocked = "A void record cannot be corrected.";
        }

        // The same loader the capture screen uses, given the entry id so each
        // field arrives carrying what was recorded against it.
        Fields = await TemplateForm.LoadAsync(
            s.Connection, s.Transaction, TemplateVersionId, id,
            HttpContext.RequestAborted);

        return true;
    }
}
