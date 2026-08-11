using System.Security.Cryptography;
using System.Text;
using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;
using Npgsql;

namespace Keel.Api.Pages.Setup;

/// <summary>
/// Building a round: sections, the parameters in them, and the path from
/// draft to in force.
///
/// The whole screen is shaped by one rule it cannot break. A version that is
/// EFFECTIVE is frozen — a database trigger refuses any change to its
/// sections or parameters — because a reading taken in March has to render
/// with March's labels, units and limits for as long as the record is kept.
/// So there is no "edit this round". There is only:
///
///     new version (a copy of the one in force)
///       → edit the draft freely
///       → submit for review
///       → somebody ELSE approves and publishes it
///
/// That last step is a table constraint, not a convention:
/// <c>approved_by &lt;&gt; created_by</c>. A version approved by its own author
/// is not a review, and the database says so rather than this page.
/// </summary>
public class TemplateEditModel : ConsolePageModel
{
    protected override string RequiredPermission => "template.author";

    public record SectionRow(Guid Id, int Ordinal, string Code, string Title,
                             List<ParamRow> Parameters);
    public record ParamRow(Guid Id, int Ordinal, Guid ParameterDefId, string Code,
                           string Name, string DataType, string? Uom, bool Required,
                           string? HelpText);
    public record Choice(Guid Id, string Code, string Name, string DataType);
    public record VersionRow(Guid Id, int Number, string Status, string Period,
                             int Entries, string? ApprovedBy);

    public Guid TemplateId { get; private set; }
    public string TemplateCode { get; private set; } = "";
    public string TemplateName { get; private set; } = "";
    public string? Category { get; private set; }

    public Guid? VersionId { get; private set; }
    public int VersionNumber { get; private set; }
    public string VersionStatus { get; private set; } = "";
    public string? ChangeReason { get; private set; }
    public string? CreatedBy { get; private set; }
    public Guid? CreatedById { get; private set; }
    public string? ApprovedBy { get; private set; }
    public bool Frozen => VersionStatus is "EFFECTIVE" or "SUPERSEDED" or "RETIRED";

    public List<SectionRow> Sections { get; } = [];
    public List<Choice> AvailableParameters { get; } = [];
    public List<VersionRow> Versions { get; } = [];

    /// <summary>
    /// You cannot approve what you wrote. Checked here only to decide what to
    /// draw — the constraint underneath is what actually enforces it.
    /// </summary>
    public bool CanApprove => VersionStatus == "IN_REVIEW"
                              && CreatedById != CurrentUser!.UserId
                              && Can("template.approve");

    public bool IsAuthor => CreatedById == CurrentUser!.UserId;

    public async Task<IActionResult> OnGetAsync(Guid id, Guid? version)
    {
        await using var s = await OpenAsync();
        return await LoadAsync(s, id, version) ? Page() : NotFound();
    }

    // --------------------------------------------------------------- version
    /// <summary>
    /// Start a new draft, copying the version currently in force.
    ///
    /// Copying rather than starting blank is the difference between a change
    /// somebody will actually make and one they will avoid: a round with
    /// eleven parameters is not being retyped to move one limit.
    /// </summary>
    public async Task<IActionResult> OnPostNewVersionAsync(Guid id)
    {
        var reason = Request.Form["reason"].ToString().Trim();
        if (reason.Length == 0)
        {
            FlashError = "Say why this version exists. 21 CFR 11.10(k) asks for " +
                         "change control over records like this one, and \"updated\" " +
                         "is not a reason.";
            return Redirect($"/setup/templates/{id}");
        }

        var newId = Guid.CreateVersion7();
        await using var s = await OpenAsync();

        // The source hash is over the version's content and is recomputed when
        // it is published; at draft time it only needs to be present and
        // distinct.
        var seed = SHA256.HashData(Encoding.UTF8.GetBytes(newId.ToString()));

        Guid? source = null;
        await using (var cmd = Sql(s, """
            insert into keel.template_version
              (id, tenant_id, template_id, version, created_by, source_hash,
               change_reason)
            select @new, tenant_id, id,
                   coalesce((select max(v.version) from keel.template_version v
                              where v.template_id = t.id), 0) + 1,
                   @by, @hash, @reason
              from keel.template t where t.id = @t
            returning (select v.id from keel.template_version v
                        where v.template_id = @t and v.status = 'EFFECTIVE' limit 1);
            """))
        {
            cmd.Parameters.AddWithValue("new", newId);
            cmd.Parameters.AddWithValue("t", id);
            cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
            cmd.Parameters.AddWithValue("hash", seed);
            cmd.Parameters.AddWithValue("reason", reason);
            var v = await cmd.ExecuteScalarAsync(HttpContext.RequestAborted);
            source = v is Guid g ? g : null;
        }

        if (source is { } src)
        {
            // Sections first, keeping a map from old id to new so the
            // parameters land in the right ones.
            await using (var cmd = Sql(s, """
                with copied as (
                    insert into keel.section
                      (tenant_id, template_version_id, ordinal, code, title,
                       repeat_mode, repeat_source, min_rows, max_rows, visible_when)
                    select tenant_id, @new, ordinal, code, title,
                           repeat_mode, repeat_source, min_rows, max_rows, visible_when
                      from keel.section where template_version_id = @src
                    returning id, code
                )
                insert into keel.template_parameter
                  (tenant_id, section_id, parameter_def_id, ordinal, required,
                   required_when, photo_required, help_text,
                   lsl, usl, alert_lo, alert_hi, action_lo, action_hi,
                   default_value, visible_when, calc_expr, calc_version, tag_binding)
                select tp.tenant_id, c.id, tp.parameter_def_id, tp.ordinal, tp.required,
                       tp.required_when, tp.photo_required, tp.help_text,
                       tp.lsl, tp.usl, tp.alert_lo, tp.alert_hi, tp.action_lo, tp.action_hi,
                       tp.default_value, tp.visible_when, tp.calc_expr, tp.calc_version,
                       tp.tag_binding
                  from keel.template_parameter tp
                  join keel.section os on os.id = tp.section_id
                  join copied c on c.code = os.code
                 where os.template_version_id = @src;
                """))
            {
                cmd.Parameters.AddWithValue("new", newId);
                cmd.Parameters.AddWithValue("src", src);
                await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
            }
        }

        await s.CommitAsync(HttpContext.RequestAborted);
        Flash = source is null
            ? "Draft created. Add sections and parameters to it."
            : "Draft created as a copy of the version in force. Edit it freely — " +
              "nothing changes for anyone until it is published.";
        return Redirect($"/setup/templates/{id}?version={newId}");
    }

    public async Task<IActionResult> OnPostSubmitAsync(Guid id, Guid version)
    {
        await using var s = await OpenAsync();

        int parameters;
        await using (var cmd = Sql(s, """
            select count(*) from keel.section sec
              join keel.template_parameter tp on tp.section_id = sec.id
             where sec.template_version_id = @v;
            """))
        {
            cmd.Parameters.AddWithValue("v", version);
            parameters = (int)(long)(await cmd.ExecuteScalarAsync(HttpContext.RequestAborted))!;
        }
        if (parameters == 0)
        {
            FlashError = "A round with no parameters records nothing. Add some first.";
            return Redirect($"/setup/templates/{id}?version={version}");
        }

        await using (var cmd = Sql(s,
            "update keel.template_version set status = 'IN_REVIEW' " +
            "where id = @v and status = 'DRAFT';"))
        {
            cmd.Parameters.AddWithValue("v", version);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);

        Flash = "Submitted for review. Somebody other than you now has to approve it.";
        return Redirect($"/setup/templates/{id}?version={version}");
    }

    /// <summary>
    /// Approve and publish, in one signed act.
    ///
    /// Splitting them would create a state where a version is approved but not
    /// in force and nobody remembers to push it. The constraint on the table
    /// rejects an approver who is the author, so this method does not need to
    /// check — and deliberately does not, because a check here that drifted
    /// from the constraint would be worse than none.
    /// </summary>
    public async Task<IActionResult> OnPostPublishAsync(Guid id, Guid version)
    {
        var password = Request.Form["password"].ToString();
        var auth = HttpContext.RequestServices.GetRequiredService<ConsoleAuth>();
        var u = CurrentUser!;

        if (password.Length == 0 ||
            !await auth.VerifyPasswordAsync(u.TenantId, u.UserId, password,
                                            HttpContext.RequestAborted))
        {
            FlashError = "That password is not correct. Nothing has been published.";
            return Redirect($"/setup/templates/{id}?version={version}");
        }

        await using var s = await OpenAsync();
        try
        {
            await using (var cmd = Sql(s, """
                update keel.template_version
                   set status = 'APPROVED', approved_by = @by, approved_at = now()
                 where id = @v and status = 'IN_REVIEW';
                """))
            {
                cmd.Parameters.AddWithValue("v", version);
                cmd.Parameters.AddWithValue("by", u.UserId);
                await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
            }

            await using (var cmd = Sql(s,
                "select keel.publish_template_version(@v, @by, now());"))
            {
                cmd.Parameters.AddWithValue("v", version);
                cmd.Parameters.AddWithValue("by", u.UserId);
                await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
            }

            await s.CommitAsync(HttpContext.RequestAborted);
        }
        catch (PostgresException e) when (e.ConstraintName == "template_version_approver_distinct")
        {
            FlashError = "You wrote this version, so you cannot approve it. " +
                         "A version approved by its own author is not a review.";
            return Redirect($"/setup/templates/{id}?version={version}");
        }
        catch (PostgresException e)
        {
            FlashError = e.MessageText;
            return Redirect($"/setup/templates/{id}?version={version}");
        }

        Flash = "Published and in force. The version it replaced is closed at exactly " +
                "the same instant, and every record captured against it still renders " +
                "with its own labels and limits.";
        return Redirect($"/setup/templates/{id}?version={version}");
    }

    // -------------------------------------------------------------- sections
    public async Task<IActionResult> OnPostAddSectionAsync(Guid id, Guid version)
    {
        var code = Request.Form["code"].ToString().Trim().ToLowerInvariant();
        var title = Request.Form["title"].ToString().Trim();

        if (code.Length == 0 || title.Length == 0)
        {
            FlashError = "A section needs a code and a title.";
            return Redirect($"/setup/templates/{id}?version={version}");
        }

        await using var s = await OpenAsync();
        try
        {
            await using var cmd = Sql(s, """
                insert into keel.section (tenant_id, template_version_id, ordinal, code, title)
                select keel.current_tenant_id(), @v,
                       coalesce(max(sec.ordinal), 0) + 1, @c, @t
                  from keel.section sec where sec.template_version_id = @v;
                """);
            cmd.Parameters.AddWithValue("v", version);
            cmd.Parameters.AddWithValue("c", code);
            cmd.Parameters.AddWithValue("t", title);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
            await s.CommitAsync(HttpContext.RequestAborted);
        }
        catch (PostgresException e)
        {
            FlashError = e.MessageText;
        }
        return Redirect($"/setup/templates/{id}?version={version}");
    }

    public async Task<IActionResult> OnPostRemoveSectionAsync(Guid id, Guid version, Guid sectionId)
    {
        await using var s = await OpenAsync();
        await using (var cmd = Sql(s,
            "delete from keel.template_parameter where section_id = @s;"))
        {
            cmd.Parameters.AddWithValue("s", sectionId);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await using (var cmd = Sql(s, "delete from keel.section where id = @s;"))
        {
            cmd.Parameters.AddWithValue("s", sectionId);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);
        return Redirect($"/setup/templates/{id}?version={version}");
    }

    // ------------------------------------------------------------ parameters
    public async Task<IActionResult> OnPostAddParameterAsync(Guid id, Guid version, Guid sectionId)
    {
        var parameterDefId = Guid.TryParse(Request.Form["parameterDefId"], out var p)
            ? p : Guid.Empty;
        var helpText = Request.Form["helpText"].ToString().Trim();
        var required = Request.Form["required"] == "on";

        if (parameterDefId == Guid.Empty)
        {
            FlashError = "Choose a parameter.";
            return Redirect($"/setup/templates/{id}?version={version}");
        }

        await using var s = await OpenAsync();
        try
        {
            await using var cmd = Sql(s, """
                insert into keel.template_parameter
                  (tenant_id, section_id, parameter_def_id, ordinal, required, help_text)
                select keel.current_tenant_id(), @s, @p,
                       coalesce(max(tp.ordinal), 0) + 1, @req, @help
                  from keel.template_parameter tp where tp.section_id = @s;
                """);
            cmd.Parameters.AddWithValue("s", sectionId);
            cmd.Parameters.AddWithValue("p", parameterDefId);
            cmd.Parameters.AddWithValue("req", required);
            cmd.Parameters.AddWithValue("help",
                helpText.Length > 0 ? helpText : (object)DBNull.Value);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
            await s.CommitAsync(HttpContext.RequestAborted);
        }
        catch (PostgresException e) when (e.SqlState == "23505")
        {
            FlashError = "That parameter is already in this section.";
        }
        catch (PostgresException e)
        {
            FlashError = e.MessageText;
        }
        return Redirect($"/setup/templates/{id}?version={version}");
    }

    public async Task<IActionResult> OnPostRemoveParameterAsync(Guid id, Guid version, Guid tpId)
    {
        await using var s = await OpenAsync();
        await using (var cmd = Sql(s, "delete from keel.template_parameter where id = @t;"))
        {
            cmd.Parameters.AddWithValue("t", tpId);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);
        return Redirect($"/setup/templates/{id}?version={version}");
    }

    // ----------------------------------------------------------------------
    private async Task<bool> LoadAsync(TenantContext.Scope s, Guid id, Guid? version)
    {
        TemplateId = id;

        await using (var cmd = Sql(s,
            "select code, name, category from keel.template where id = @id;"))
        {
            cmd.Parameters.AddWithValue("id", id);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            if (!await r.ReadAsync(HttpContext.RequestAborted)) return false;
            TemplateCode = r.GetString(0);
            TemplateName = r.GetString(1);
            Category = r.IsDBNull(2) ? null : r.GetString(2);
        }

        await using (var cmd = Sql(s, """
            select tv.id, tv.version, tv.status::text,
                   coalesce(tv.effective_period::text, ''),
                   (select count(*) from keel.log_entry e where e.template_version_id = tv.id),
                   (select u.printed_name from keel.app_user u where u.id = tv.approved_by)
              from keel.template_version tv
             where tv.template_id = @id
             order by tv.version desc;
            """))
        {
            cmd.Parameters.AddWithValue("id", id);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Versions.Add(new VersionRow(r.GetGuid(0), r.GetInt32(1), r.GetString(2),
                    r.GetString(3), (int)r.GetInt64(4),
                    r.IsDBNull(5) ? null : r.GetString(5)));
        }

        // Default to the draft if there is one, else whatever is in force.
        VersionId = version
            ?? Versions.FirstOrDefault(v => v.Status is "DRAFT" or "IN_REVIEW")?.Id
            ?? Versions.FirstOrDefault(v => v.Status == "EFFECTIVE")?.Id
            ?? Versions.FirstOrDefault()?.Id;

        if (VersionId is null) return true;

        await using (var cmd = Sql(s, """
            select tv.version, tv.status::text, tv.change_reason, tv.created_by,
                   (select u.printed_name from keel.app_user u where u.id = tv.created_by),
                   (select u.printed_name from keel.app_user u where u.id = tv.approved_by)
              from keel.template_version tv where tv.id = @v;
            """))
        {
            cmd.Parameters.AddWithValue("v", VersionId);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            if (await r.ReadAsync(HttpContext.RequestAborted))
            {
                VersionNumber = r.GetInt32(0);
                VersionStatus = r.GetString(1);
                ChangeReason = r.IsDBNull(2) ? null : r.GetString(2);
                CreatedById = r.IsDBNull(3) ? null : r.GetGuid(3);
                CreatedBy = r.IsDBNull(4) ? null : r.GetString(4);
                ApprovedBy = r.IsDBNull(5) ? null : r.GetString(5);
            }
        }

        var sections = new Dictionary<Guid, SectionRow>();
        await using (var cmd = Sql(s, """
            select sec.id, sec.ordinal, sec.code, sec.title
              from keel.section sec
             where sec.template_version_id = @v
             order by sec.ordinal;
            """))
        {
            cmd.Parameters.AddWithValue("v", VersionId);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
            {
                var row = new SectionRow(r.GetGuid(0), r.GetInt32(1), r.GetString(2),
                                         r.GetString(3), []);
                Sections.Add(row);
                sections[row.Id] = row;
            }
        }

        await using (var cmd = Sql(s, """
            select tp.section_id, tp.id, tp.ordinal, pd.id, pd.code, pd.name,
                   pd.data_type::text, u.code, tp.required, tp.help_text
              from keel.template_parameter tp
              join keel.parameter_def pd on pd.id = tp.parameter_def_id
              left join keel.uom u on u.id = pd.uom_id
              join keel.section sec on sec.id = tp.section_id
             where sec.template_version_id = @v
             order by tp.ordinal;
            """))
        {
            cmd.Parameters.AddWithValue("v", VersionId);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
            {
                if (sections.TryGetValue(r.GetGuid(0), out var sec))
                    sec.Parameters.Add(new ParamRow(r.GetGuid(1), r.GetInt32(2),
                        r.GetGuid(3), r.GetString(4), r.GetString(5), r.GetString(6),
                        r.IsDBNull(7) ? null : r.GetString(7), r.GetBoolean(8),
                        r.IsDBNull(9) ? null : r.GetString(9)));
            }
        }

        await using (var cmd = Sql(s, """
            select pd.id, pd.code, pd.name, pd.data_type::text
              from keel.parameter_def pd
             where pd.status = 'ACTIVE'
             order by pd.code;
            """))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
                AvailableParameters.Add(new Choice(r.GetGuid(0), r.GetString(1),
                                                   r.GetString(2), r.GetString(3)));
        }

        return true;
    }
}
