using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;

namespace Keel.Api.Pages;

/// <summary>
/// One shift handover, implementing HSE's three-element model literally.
///
///   1. PREPARATION by the outgoing shift. The handover opens at shift start
///      and accretes all shift; auto-composed items refresh, narrative is
///      written progressively. Both timestamps are kept so preparation time is
///      measurable.
///   2. EXCHANGE. The outgoing operator signs, meaning Responsibility
///      Transferred, and the record locks.
///   3. CROSS-CHECK by the incoming shift, item by item. Incoming cannot sign
///      until every item requiring acknowledgement has been acknowledged —
///      then signs, meaning Responsibility Assumed.
///
/// Two things this screen refuses to do, both deliberate.
///
/// An AUTO item cannot be deleted. It may be annotated or marked not
/// applicable with a reason, and that is all. Items silently dropping out of
/// the log is the single most common handover failure in the incident
/// literature, and a delete button is how it happens.
///
/// A blocking exception — an overdue proof test, an override that outlived its
/// authorisation, an unacknowledged critical deviation — stops the outgoing
/// signature. Not a warning: a stop.
/// </summary>
public class HandoverModel : ConsolePageModel
{
    protected override string RequiredPermission => "handover.give";

    public record Item(Guid Id, string Source, string Category, string Title,
                       string? Detail, string Priority, int AgeShifts,
                       bool RequiresAck, DateTime? AcknowledgedAt, string? AcknowledgedBy,
                       string? AckNote, string? NaReason, Guid? RefId, string? RefType);
    public record Blocker(string Category, string Title, string Reason);
    public record Sig(string Meaning, string By, DateTime At, string Tz);

    public Guid Id { get; private set; }
    public string Scope { get; private set; } = "";
    public string FromShift { get; private set; } = "";
    public string ToShift { get; private set; } = "";
    public DateTime FromStart { get; private set; }
    public DateTime ToStart { get; private set; }
    public string Status { get; private set; } = "";
    public string Method { get; private set; } = "";
    public string RiskLevel { get; private set; } = "";
    public string? Narrative { get; private set; }
    public string? DisputeReason { get; private set; }
    public int? PrepMinutes { get; private set; }

    public List<Item> Items { get; } = [];
    public List<Blocker> Blockers { get; } = [];
    public List<Sig> Signatures { get; } = [];

    public int Unacknowledged => Items.Count(i => i.RequiresAck &&
                                                 i.AcknowledgedAt is null &&
                                                 i.NaReason is null);

    public bool CanHandOver => Status is "DRAFT" or "READY" && Blockers.Count == 0;
    public bool CanAccept => Status == "HANDED_OVER" && Unacknowledged == 0;
    public bool Locked => Status is "HANDED_OVER" or "ACCEPTED" or "DISPUTED";

    public IEnumerable<IGrouping<string, Item>> ByCategory =>
        Items.GroupBy(i => i.Category).OrderBy(g => CategoryRank(g.Key));

    private static int CategoryRank(string c) => c switch
    {
        "OVERRIDE" => 0, "DEVIATION" => 1, "PERMIT" => 2, "ISOLATION" => 3,
        "ALARM" => 4, "INCIDENT" => 5, "PLANT_STATUS" => 6, "OPEN_TASK" => 7,
        "WORK_ORDER" => 8, "ENVIRONMENTAL" => 9, "PLANNED_ACTIVITY" => 10,
        "STAFFING" => 11, "MATERIAL" => 12, _ => 13,
    };

    public static string CategoryName(string c) => c switch
    {
        "PLANT_STATUS" => "Plant status",
        "DEVIATION" => "Deviations",
        "PERMIT" => "Permits to work",
        "ISOLATION" => "Isolations",
        "OVERRIDE" => "Overrides and bypasses",
        "ALARM" => "Alarms",
        "INCIDENT" => "Incidents",
        "OPEN_TASK" => "Incomplete rounds and tasks",
        "WORK_ORDER" => "Deferred work",
        "PLANNED_ACTIVITY" => "Planned for the incoming shift",
        "STAFFING" => "Staffing",
        "ENVIRONMENTAL" => "Environmental and regulatory",
        "INSTRUCTION" => "Standing orders",
        "MATERIAL" => "Materials and holds",
        _ => c,
    };

    public async Task<IActionResult> OnGetAsync(Guid id)
    {
        await using var s = await OpenAsync();
        return await LoadAsync(s, id) ? Page() : NotFound();
    }

    /// <summary>
    /// Refresh the auto-composed items from live data.
    ///
    /// Composition is idempotent and runs against the plant as it is right
    /// now, so pressing this during a shift picks up an override authorised an
    /// hour ago. It cannot remove what an operator wrote.
    /// </summary>
    public async Task<IActionResult> OnPostComposeAsync(Guid id)
    {
        await using var s = await OpenAsync();
        await using (var cmd = Sql(s, "select keel.compose_handover(@id);"))
        {
            cmd.Parameters.AddWithValue("id", id);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);
        Flash = "Refreshed from the plant as it is now.";
        return Redirect($"/handover/{id}");
    }

    public async Task<IActionResult> OnPostNarrativeAsync(Guid id)
    {
        var text = Request.Form["narrative"].ToString();
        var method = Request.Form["method"].ToString();

        await using var s = await OpenAsync();
        await using (var cmd = Sql(s, """
            update keel.handover set narrative = @n, method = @m
             where id = @id and status in ('DRAFT','READY');
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            cmd.Parameters.AddWithValue("n", string.IsNullOrWhiteSpace(text)
                ? DBNull.Value : text.Trim());
            cmd.Parameters.AddWithValue("m", method is "FACE_TO_FACE" or "TELEPHONE"
                or "REMOTE" or "WRITTEN_ONLY" ? method : "FACE_TO_FACE");
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);
        Flash = "Saved.";
        return Redirect($"/handover/{id}");
    }

    /// <summary>An operator's own item, added to what was composed for them.</summary>
    public async Task<IActionResult> OnPostAddAsync(Guid id)
    {
        var title = Request.Form["title"].ToString().Trim();
        var detail = Request.Form["detail"].ToString().Trim();
        var category = Request.Form["category"].ToString();
        var priority = Request.Form["priority"].ToString();

        if (title.Length == 0)
        {
            FlashError = "An item needs a title.";
            return Redirect($"/handover/{id}");
        }

        await using var s = await OpenAsync();
        await using (var cmd = Sql(s, """
            insert into keel.handover_item
              (tenant_id, handover_id, source, category, title, detail, priority,
               requires_ack)
            values (keel.current_tenant_id(), @h, 'MANUAL', @c, @t, @d, @p, true);
            """))
        {
            cmd.Parameters.AddWithValue("h", id);
            cmd.Parameters.AddWithValue("c", category);
            cmd.Parameters.AddWithValue("t", title);
            cmd.Parameters.AddWithValue("d", detail.Length > 0 ? detail : (object)DBNull.Value);
            cmd.Parameters.AddWithValue("p", priority);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);
        Flash = "Added.";
        return Redirect($"/handover/{id}");
    }

    /// <summary>
    /// Not applicable, with a reason — the only way an AUTO item leaves the
    /// list, and it does not actually leave: it stays visible, struck through,
    /// with the reason beside it.
    /// </summary>
    public async Task<IActionResult> OnPostNotApplicableAsync(Guid id, Guid itemId)
    {
        var reason = Request.Form["naReason"].ToString().Trim();
        if (reason.Length == 0)
        {
            FlashError = "Say why it does not apply. That is the whole difference " +
                         "between this and deleting it.";
            return Redirect($"/handover/{id}");
        }

        await using var s = await OpenAsync();
        await using (var cmd = Sql(s,
            "update keel.handover_item set na_reason = @r where id = @i;"))
        {
            cmd.Parameters.AddWithValue("i", itemId);
            cmd.Parameters.AddWithValue("r", reason);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);
        Flash = "Marked not applicable. It stays on the record with your reason.";
        return Redirect($"/handover/{id}");
    }

    /// <summary>Element 3: the incoming shift ticks items one at a time.</summary>
    public async Task<IActionResult> OnPostAckAsync(Guid id, Guid itemId)
    {
        var note = Request.Form["ackNote"].ToString().Trim();

        await using var s = await OpenAsync();
        await using (var cmd = Sql(s,
            "select keel.acknowledge_handover_item(@i, @u, @n);"))
        {
            cmd.Parameters.AddWithValue("i", itemId);
            cmd.Parameters.AddWithValue("u", CurrentUser!.UserId);
            cmd.Parameters.AddWithValue("n", note.Length > 0 ? note : (object)DBNull.Value);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);
        return Redirect($"/handover/{id}");
    }

    /// <summary>Element 2: the outgoing signature. Responsibility Transferred.</summary>
    public async Task<IActionResult> OnPostHandOverAsync(Guid id)
        => await SignAsync(id, "hand_over", "Handed over.");

    /// <summary>Element 3 complete: Responsibility Assumed.</summary>
    public async Task<IActionResult> OnPostAcceptAsync(Guid id)
        => await SignAsync(id, "accept_handover", "Accepted. Responsibility is yours.");

    private async Task<IActionResult> SignAsync(Guid id, string fn, string okMessage)
    {
        var password = Request.Form["password"].ToString();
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
                return Redirect($"/handover/{id}");
            }
            components.Add("password");
        }

        await using var s = await OpenAsync();
        await using var cmd = Sql(s, $"""
            select (r).status, (r).deny_code, (r).deny_message
              from keel.{fn}(@h, @u, 'PASSWORD', @c) as r;
            """);
        cmd.Parameters.AddWithValue("h", id);
        cmd.Parameters.AddWithValue("u", u.UserId);
        cmd.Parameters.AddWithValue("c", components.ToArray());

        string status = "", deny = "";
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            if (await r.ReadAsync(HttpContext.RequestAborted))
            {
                status = r.GetString(0);
                deny = r.IsDBNull(2) ? "" : r.GetString(2);
            }
        }

        // Committed either way: a refusal writes its own audit row, and rolling
        // back would destroy the record that somebody tried.
        await s.CommitAsync(HttpContext.RequestAborted);

        if (status == "SIGNED") Flash = okMessage;
        else FlashError = deny.Length > 0 ? deny : "The signature was refused.";

        return Redirect($"/handover/{id}");
    }

    private async Task<bool> LoadAsync(TenantContext.Scope s, Guid id)
    {
        Id = id;

        await using (var cmd = Sql(s, """
            select a.code, fs.shift_code, ts.shift_code,
                   fs.starts_at_utc, ts.starts_at_utc,
                   h.status, h.method, h.risk_level, h.narrative, h.dispute_reason,
                   keel.handover_prep_minutes(h)
              from keel.handover h
              join keel.shift_instance fs on fs.id = h.from_shift_instance_id
              join keel.shift_instance ts on ts.id = h.to_shift_instance_id
              join keel.asset a on a.id = h.scope_asset_id
             where h.id = @id;
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            if (!await r.ReadAsync(HttpContext.RequestAborted)) return false;

            Scope = r.GetString(0);
            FromShift = r.GetString(1);
            ToShift = r.GetString(2);
            FromStart = r.GetDateTime(3);
            ToStart = r.GetDateTime(4);
            Status = r.GetString(5);
            Method = r.GetString(6);
            RiskLevel = r.GetString(7);
            Narrative = r.IsDBNull(8) ? null : r.GetString(8);
            DisputeReason = r.IsDBNull(9) ? null : r.GetString(9);
            PrepMinutes = r.IsDBNull(10) ? null : r.GetInt32(10);
        }

        await using (var cmd = Sql(s, """
            select i.id, i.source, i.category, i.title, i.detail, i.priority,
                   i.age_shifts, i.requires_ack, i.acknowledged_at,
                   (select u.printed_name from keel.app_user u where u.id = i.acknowledged_by),
                   i.ack_note, i.na_reason, i.ref_id, i.ref_type
              from keel.handover_item i
             where i.handover_id = @id
             order by case i.priority when 'CRITICAL' then 0 when 'HIGH' then 1
                                      when 'NORMAL' then 2 else 3 end,
                      i.age_shifts desc, i.created_at;
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
            {
                Items.Add(new Item(r.GetGuid(0), r.GetString(1), r.GetString(2),
                    r.GetString(3), r.IsDBNull(4) ? null : r.GetString(4),
                    r.GetString(5), r.GetInt32(6), r.GetBoolean(7),
                    r.IsDBNull(8) ? null : r.GetDateTime(8),
                    r.IsDBNull(9) ? null : r.GetString(9),
                    r.IsDBNull(10) ? null : r.GetString(10),
                    r.IsDBNull(11) ? null : r.GetString(11),
                    r.IsDBNull(12) ? null : r.GetGuid(12),
                    r.IsDBNull(13) ? null : r.GetString(13)));
            }
        }

        await using (var cmd = Sql(s,
            "select category, title, reason from keel.handover_blocking_exceptions(@id);"))
        {
            cmd.Parameters.AddWithValue("id", id);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Blockers.Add(new Blocker(r.GetString(0), r.GetString(1), r.GetString(2)));
        }

        await using (var cmd = Sql(s, """
            select sg.meaning_text, sg.signer_printed_name, sg.executed_at_utc, sg.tz_id
              from keel.signature sg
             where sg.record_type = 'handover' and sg.record_id = @id
               and sg.invalidated_at is null
             order by sg.executed_at_utc;
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Signatures.Add(new Sig(r.GetString(0), r.GetString(1),
                                       r.GetDateTime(2), r.GetString(3)));
        }

        return true;
    }
}
