using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;

namespace Keel.Api.Pages;

/// <summary>
/// Shift handovers: the ones open now and the ones already done.
///
/// This is the feature the whole product is built around. 49 CFR 192.631(b)
/// requires pipeline operators to have "a method of recording controller
/// shift-changes and any hand-over of responsibility", and (c) requires the
/// content of the exchange to be defined. HSE's three-element model — prepare,
/// exchange, cross-check — is what the workflow implements, and it is why a
/// handover has two signatures rather than one: a one-sided log entry is not a
/// handover, it is a note.
/// </summary>
public class HandoversModel : ConsolePageModel
{
    protected override string RequiredPermission => "handover.give";

    public record Row(Guid Id, string Scope, string FromShift, string ToShift,
                      DateTime FromStart, DateTime ToStart, string Status,
                      string Method, int Items, int Unacknowledged, int Blocking,
                      int OldestCarry, int? PrepMinutes);

    public List<Row> Open { get; } = [];
    public List<Row> Recent { get; } = [];

    public async Task OnGetAsync()
    {
        await using var s = await OpenAsync();

        await using var cmd = Sql(s, """
            select h.id, a.code,
                   fs.shift_code, ts.shift_code,
                   fs.starts_at_utc, ts.starts_at_utc,
                   h.status, h.method,
                   (select count(*) from keel.handover_item i where i.handover_id = h.id),
                   (select count(*) from keel.handover_item i
                     where i.handover_id = h.id and i.requires_ack
                       and i.acknowledged_at is null and i.na_reason is null),
                   (select count(*) from keel.handover_blocking_exceptions(h.id)),
                   coalesce((select max(i.age_shifts) from keel.handover_item i
                              where i.handover_id = h.id), 0),
                   keel.handover_prep_minutes(h)
              from keel.handover h
              join keel.shift_instance fs on fs.id = h.from_shift_instance_id
              join keel.shift_instance ts on ts.id = h.to_shift_instance_id
              join keel.asset a on a.id = h.scope_asset_id
             order by fs.starts_at_utc desc
             limit 60;
            """);

        await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        while (await r.ReadAsync(HttpContext.RequestAborted))
        {
            var row = new Row(r.GetGuid(0), r.GetString(1), r.GetString(2), r.GetString(3),
                r.GetDateTime(4), r.GetDateTime(5), r.GetString(6), r.GetString(7),
                (int)r.GetInt64(8), (int)r.GetInt64(9), (int)r.GetInt64(10),
                r.GetInt32(11), r.IsDBNull(12) ? null : r.GetInt32(12));

            if (row.Status is "ACCEPTED") Recent.Add(row); else Open.Add(row);
        }
    }
}
