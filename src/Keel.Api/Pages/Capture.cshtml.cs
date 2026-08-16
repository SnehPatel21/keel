using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;

namespace Keel.Api.Pages;

/// <summary>Completing a checklist assigned to the signed-in person.</summary>
public class CaptureModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.capture";

    public record AssetOption(Guid Id, string Code, string Name);
    public record TemplateOption(Guid VersionId, string Code, string Name, string Frequency, int Version);

    public List<AssetOption> Assets { get; } = [];
    public List<TemplateOption> Templates { get; } = [];
    public List<FieldSpec> Fields { get; private set; } = [];
    public Guid? SelectedAsset { get; private set; }
    public Guid? SelectedTemplate { get; private set; }
    public string ObservedAt { get; private set; } = DateTime.Now.ToString("yyyy-MM-ddTHH:mm");

    public async Task OnGetAsync(Guid? asset, Guid? template, string? observed)
    {
        SelectedAsset = asset;
        SelectedTemplate = template;
        if (!string.IsNullOrWhiteSpace(observed)) ObservedAt = observed;

        await using var s = await OpenAsync();
        await LoadChoicesAsync(s, asset);
        if (template is { } tv && Templates.Any(t => t.VersionId == tv))
            Fields = await TemplateForm.LoadAsync(s.Connection, s.Transaction, tv, null,
                HttpContext.RequestAborted);
    }

    public async Task<IActionResult> OnPostAsync()
    {
        var asset = Guid.Parse(Request.Form["asset"]!);
        var templateVersion = Guid.Parse(Request.Form["template"]!);
        var observedLocal = DateTime.Parse(Request.Form["observed"]!);
        var observed = new DateTimeOffset(observedLocal, TimeZoneInfo.Local.GetUtcOffset(observedLocal));

        await using var s = await OpenAsync();
        await using (var assignment = Sql(s, """
            select exists (
                select 1 from keel.template_assignment x
                join keel.template_version tv on tv.template_id = x.template_id
               where x.user_id = @user and x.asset_id = @asset and x.revoked_at is null
                 and tv.id = @version and tv.status = 'EFFECTIVE' and tv.effective_period @> now())
            """))
        {
            assignment.Parameters.AddWithValue("user", CurrentUser!.UserId);
            assignment.Parameters.AddWithValue("asset", asset);
            assignment.Parameters.AddWithValue("version", templateVersion);
            if (!(bool)(await assignment.ExecuteScalarAsync(HttpContext.RequestAborted))!)
            {
                FlashError = "That checklist is not assigned to you for this equipment.";
                return Redirect("/capture");
            }
        }

        Fields = await TemplateForm.LoadAsync(s.Connection, s.Transaction, templateVersion, null,
            HttpContext.RequestAborted);
        var entryId = Uuid7();
        await using (var cmd = Sql(s, "select keel.ensure_value_partition(@t);"))
        {
            cmd.Parameters.AddWithValue("t", observed.UtcDateTime);
            await cmd.ExecuteScalarAsync(HttpContext.RequestAborted);
        }
        await using (var cmd = Sql(s, """
            insert into keel.log_entry
              (id, tenant_id, template_version_id, asset_id, observed_at_utc,
               observed_offset_min, observed_tz, entered_by, entered_by_printed_name, status)
            values (@id, keel.current_tenant_id(), @tv, @asset, @obs, @off, @tz,
                    @by, @name, 'DRAFT');
            """))
        {
            cmd.Parameters.AddWithValue("id", entryId);
            cmd.Parameters.AddWithValue("tv", templateVersion);
            cmd.Parameters.AddWithValue("asset", asset);
            cmd.Parameters.AddWithValue("obs", observed.UtcDateTime);
            cmd.Parameters.AddWithValue("off", (short)observed.Offset.TotalMinutes);
            cmd.Parameters.AddWithValue("tz", TimeZoneInfo.Local.Id);
            cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
            cmd.Parameters.AddWithValue("name", CurrentUser.PrintedName);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }

        var written = 0;
        foreach (var f in Fields)
            written += await TemplateForm.WriteValueAsync(s.Connection, s.Transaction, entryId, f,
                Request.Form[f.InputName].ToString(), Request.Form[f.ReasonName].ToString(),
                observed.UtcDateTime, HttpContext.RequestAborted);

        int breaches;
        await using (var cmd = Sql(s, "select count(*) from keel.parameter_value where entry_id = @e and breach_level <> 'NONE';"))
        {
            cmd.Parameters.AddWithValue("e", entryId);
            breaches = (int)(long)(await cmd.ExecuteScalarAsync(HttpContext.RequestAborted))!;
        }
        await s.CommitAsync(HttpContext.RequestAborted);
        Flash = breaches == 0 ? $"Saved {written} field(s). Nothing outside limits."
            : $"Saved {written} field(s). {breaches} outside limits - check it now.";
        return Redirect($"/entry/{entryId}");
    }

    private async Task LoadChoicesAsync(TenantContext.Scope s, Guid? selectedAsset)
    {
        await using (var cmd = Sql(s, """
            select distinct a.id, a.code, a.name
              from keel.template_assignment x join keel.asset a on a.id = x.asset_id
             where x.user_id = @user and x.revoked_at is null and a.status = 'ACTIVE'
             order by a.code;
            """))
        {
            cmd.Parameters.AddWithValue("user", CurrentUser!.UserId);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Assets.Add(new AssetOption(r.GetGuid(0), r.GetString(1), r.GetString(2)));
        }
        await using (var cmd = Sql(s, """
            select distinct tv.id, t.code, t.name, t.frequency, tv.version
              from keel.template_assignment x
              join keel.template t on t.id = x.template_id
              join keel.template_version tv on tv.template_id = t.id
             where x.user_id = @user and x.revoked_at is null
               and (@asset::uuid is null or x.asset_id = @asset::uuid)
               and tv.status = 'EFFECTIVE' and tv.effective_period @> now()
             order by t.frequency, t.name;
            """))
        {
            cmd.Parameters.AddWithValue("user", CurrentUser!.UserId);
            cmd.Parameters.AddWithValue("asset", (object?)selectedAsset ?? DBNull.Value);
            await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Templates.Add(new TemplateOption(r.GetGuid(0), r.GetString(1), r.GetString(2),
                    r.GetString(3), r.GetInt32(4)));
        }
    }

    internal static Guid Uuid7()
    {
        var bytes = new byte[16]; Random.Shared.NextBytes(bytes);
        var ms = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        bytes[0] = (byte)(ms >> 40); bytes[1] = (byte)(ms >> 32); bytes[2] = (byte)(ms >> 24);
        bytes[3] = (byte)(ms >> 16); bytes[4] = (byte)(ms >> 8); bytes[5] = (byte)ms;
        bytes[6] = (byte)((bytes[6] & 0x0F) | 0x70); bytes[8] = (byte)((bytes[8] & 0x3F) | 0x80);
        Array.Reverse(bytes, 0, 4); Array.Reverse(bytes, 4, 2); Array.Reverse(bytes, 6, 2);
        return new Guid(bytes);
    }
}