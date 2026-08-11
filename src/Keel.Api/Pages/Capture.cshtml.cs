using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;

namespace Keel.Api.Pages;

/// <summary>
/// Recording a round.
///
/// The form is drawn from the template version that is in force, not from
/// anything hard-coded, and the entry binds to that version id. That is what
/// makes a reading taken today still render with today's labels, units and
/// limits in ten years' time, after the template has moved on four times.
///
/// The fields themselves come from <see cref="TemplateForm"/>, shared with the
/// correction screen, so every parameter type renders the same way on both.
/// </summary>
public class CaptureModel : ConsolePageModel
{
    // Recording a round.
    protected override string RequiredPermission => "console.capture";

    public record AssetOption(Guid Id, string Code, string Name);
    public record TemplateOption(Guid VersionId, string Code, string Name, int Version);

    public List<AssetOption> Assets { get; } = [];
    public List<TemplateOption> Templates { get; } = [];
    public List<FieldSpec> Fields { get; private set; } = [];

    public Guid? SelectedAsset { get; private set; }
    public Guid? SelectedTemplate { get; private set; }
    public string ObservedAt { get; private set; } =
        DateTime.Now.ToString("yyyy-MM-ddTHH:mm");

    public async Task OnGetAsync(Guid? asset, Guid? template, string? observed)
    {
        SelectedAsset = asset;
        SelectedTemplate = template;
        if (!string.IsNullOrWhiteSpace(observed)) ObservedAt = observed;

        await using var s = await OpenAsync();
        await LoadChoicesAsync(s);
        if (template is { } tv)
            Fields = await TemplateForm.LoadAsync(
                s.Connection, s.Transaction, tv, null, HttpContext.RequestAborted);
    }

    public async Task<IActionResult> OnPostAsync()
    {
        var asset = Guid.Parse(Request.Form["asset"]!);
        var templateVersion = Guid.Parse(Request.Form["template"]!);
        var observedLocal = DateTime.Parse(Request.Form["observed"]!);
        // The browser gives a local wall-clock time. It is converted here and
        // the offset is stored alongside, because "14:30" is not a moment
        // until you say where.
        var observed = new DateTimeOffset(observedLocal,
            TimeZoneInfo.Local.GetUtcOffset(observedLocal));

        await using var s = await OpenAsync();
        Fields = await TemplateForm.LoadAsync(
            s.Connection, s.Transaction, templateVersion, null, HttpContext.RequestAborted);

        var entryId = Uuid7();
        await using (var cmd = Sql(s, "select keel.ensure_value_partition(@t);"))
        {
            cmd.Parameters.AddWithValue("t", observed.UtcDateTime);
            await cmd.ExecuteScalarAsync(HttpContext.RequestAborted);
        }

        await using (var cmd = Sql(s, """
            insert into keel.log_entry
              (id, tenant_id, template_version_id, asset_id, observed_at_utc,
               observed_offset_min, observed_tz, entered_by, entered_by_printed_name,
               status)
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
        {
            written += await TemplateForm.WriteValueAsync(
                s.Connection, s.Transaction, entryId, f,
                Request.Form[f.InputName].ToString(),
                Request.Form[f.ReasonName].ToString(),
                observed.UtcDateTime, HttpContext.RequestAborted);
        }

        // The database classified every value against the limits in force at
        // this instant, on the way in. Read the verdict back rather than
        // recomputing it here — two classifiers is one too many.
        int breaches;
        await using (var cmd = Sql(s,
            "select count(*) from keel.parameter_value " +
            "where entry_id = @e and breach_level <> 'NONE';"))
        {
            cmd.Parameters.AddWithValue("e", entryId);
            breaches = (int)(long)(await cmd.ExecuteScalarAsync(HttpContext.RequestAborted))!;
        }

        await s.CommitAsync(HttpContext.RequestAborted);

        Flash = breaches == 0
            ? $"Saved {written} reading(s). Nothing outside limits."
            : $"Saved {written} reading(s). {breaches} outside limits — check it now.";

        return Redirect($"/entry/{entryId}");
    }

    private async Task LoadChoicesAsync(TenantContext.Scope s)
    {
        await using (var cmd = Sql(s,
            "select id, code, name from keel.asset where status = 'ACTIVE' " +
            "order by path;"))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Assets.Add(new AssetOption(r.GetGuid(0), r.GetString(1), r.GetString(2)));
        }

        // Only what is EFFECTIVE right now. A draft is not something an
        // operator should be able to record against.
        await using (var cmd = Sql(s, """
            select tv.id, t.code, t.name, tv.version
              from keel.template_version tv
              join keel.template t on t.id = tv.template_id
             where tv.status = 'EFFECTIVE' and tv.effective_period @> now()
             order by t.name;
            """))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Templates.Add(new TemplateOption(
                    r.GetGuid(0), r.GetString(1), r.GetString(2), r.GetInt32(3)));
        }
    }

    /// <summary>Time-ordered id, matching what the device generates.</summary>
    internal static Guid Uuid7()
    {
        var bytes = new byte[16];
        Random.Shared.NextBytes(bytes);
        var ms = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        bytes[0] = (byte)(ms >> 40); bytes[1] = (byte)(ms >> 32);
        bytes[2] = (byte)(ms >> 24); bytes[3] = (byte)(ms >> 16);
        bytes[4] = (byte)(ms >> 8);  bytes[5] = (byte)ms;
        bytes[6] = (byte)((bytes[6] & 0x0F) | 0x70);
        bytes[8] = (byte)((bytes[8] & 0x3F) | 0x80);

        // Npgsql writes a Guid in big-endian for uuid, but Guid(byte[]) reads
        // the first three groups little-endian. Reverse them so the value that
        // lands in the database is the one built above.
        Array.Reverse(bytes, 0, 4);
        Array.Reverse(bytes, 4, 2);
        Array.Reverse(bytes, 6, 2);
        return new Guid(bytes);
    }
}
