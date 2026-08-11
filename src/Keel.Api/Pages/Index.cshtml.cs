using Keel.Api.Console;
using Npgsql;

namespace Keel.Api.Pages;

public class IndexModel : ConsolePageModel
{
    public record Breach(string Asset, string Parameter, decimal? Value, string? Uom,
                         string Level, DateTime At, Guid EntryId);
    public record Blocker(string Kind, string What, string Detail);

    public int PendingReview { get; private set; }
    public int BreachesToday { get; private set; }
    public int OpenDeviations { get; private set; }
    public int LateEntries { get; private set; }

    public List<Breach> RecentBreaches { get; } = [];
    public List<Blocker> Blockers { get; } = [];

    public async Task OnGetAsync()
    {
        await using var s = await OpenAsync();

        // One round trip for the four counters. A dashboard that issues a
        // query per tile is a dashboard that gets slower every time somebody
        // adds one.
        await using (var cmd = Sql(s, """
            select
              (select count(*) from keel.log_entry
                where status in ('SUBMITTED','IN_REVIEW'))                as pending_review,
              (select count(*) from keel.parameter_value
                where breach_level <> 'NONE'
                  and observed_at_utc >= now() - interval '24 hours')     as breaches_today,
              (select count(*) from keel.deviation
                where status in ('OPEN','UNDER_INVESTIGATION'))           as open_deviations,
              (select count(*) from keel.log_entry
                where late_entry_minutes >= 240
                  and observed_at_utc >= now() - interval '30 days')      as late_entries;
            """))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            if (await r.ReadAsync(HttpContext.RequestAborted))
            {
                PendingReview = (int)r.GetInt64(0);
                BreachesToday = (int)r.GetInt64(1);
                OpenDeviations = (int)r.GetInt64(2);
                LateEntries = (int)r.GetInt64(3);
            }
        }

        await using (var cmd = Sql(s, """
            select coalesce(a.code, '-'), coalesce(v.label_at_capture, p.name),
                   v.num_value, v.uom_code, v.breach_level, v.observed_at_utc, v.entry_id
              from keel.parameter_value v
              join keel.parameter_def p on p.id = v.parameter_def_id
              join keel.log_entry e on e.id = v.entry_id
                                   and e.observed_at_utc = v.observed_at_utc
              left join keel.asset a on a.id = e.asset_id
             where v.breach_level <> 'NONE'
               and e.status <> 'VOID' and e.superseded_by_id is null
             order by v.observed_at_utc desc
             limit 12;
            """))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
            {
                RecentBreaches.Add(new Breach(
                    r.GetString(0), r.GetString(1),
                    r.IsDBNull(2) ? null : r.GetDecimal(2),
                    r.IsDBNull(3) ? null : r.GetString(3),
                    r.GetString(4), r.GetDateTime(5), r.GetGuid(6)));
            }
        }

        // What would stop a shift being handed over right now. This is the
        // process-safety story on one screen, and no generic checklist tool
        // has it.
        await using (var cmd = Sql(s, """
            select 'Proof test' as kind, tag as what,
                   coalesce(days_past_due, 0)::text || ' days past due' as detail
              from keel.proof_test_status
             where is_overdue or impaired_without_override
            union all
            select 'Override', function_ref,
                   'expired ' || round(hours_overdue)::text || ' hours ago'
              from keel.override_active where is_overdue
            union all
            select 'Equipment', equipment_identifier,
                   case when authorisation_expired then 'authorisation expired'
                        else 'barred from further use' end
              from keel.mi_open_deficiency
             where blocks_use_now or authorisation_expired
            union all
            select 'Deviation', title, 'critical, still open'
              from keel.deviation
             where classification = 'CRITICAL'
               and status in ('OPEN','UNDER_INVESTIGATION')
             limit 20;
            """))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
                Blockers.Add(new Blocker(r.GetString(0), r.GetString(1), r.GetString(2)));
        }
    }
}
