using Keel.Api.Console;

namespace Keel.Api.Pages;

/// <summary>
/// How the product works, in the words a person would use.
///
/// This page exists because somebody who had been shown the console said "it
/// looks confusing, I'm not sure how everything works" — and they were right.
/// Every screen explained itself locally, and nothing explained the shape of
/// the whole thing: which screen you start on, what happens to a reading after
/// you type it, why some buttons refuse you.
///
/// It is generated against the signed-in person rather than written as static
/// help, so it names the equipment and rounds THEY actually have and tells
/// them what they personally can and cannot do. Help that describes a product
/// in general is help nobody reads twice.
/// </summary>
public class GuideModel : ConsolePageModel
{
    public int Assets { get; private set; }
    public int Rounds { get; private set; }
    public int RecordsThisWeek { get; private set; }
    public int AwaitingSignature { get; private set; }
    public string? FirstAssetCode { get; private set; }
    public Guid? FirstAssetId { get; private set; }
    public Guid? FirstTemplateVersionId { get; private set; }
    public string? FirstTemplateName { get; private set; }

    /// <summary>True when the plant has nothing in it yet.</summary>
    public bool Fresh => Assets == 0 || Rounds == 0;

    public async Task OnGetAsync()
    {
        await using var s = await OpenAsync();

        await using (var cmd = Sql(s, """
            select
              (select count(*) from keel.asset where status = 'ACTIVE'),
              (select count(*) from keel.template_version
                where status = 'EFFECTIVE' and effective_period @> now()),
              (select count(*) from keel.log_entry
                where observed_at_utc > now() - interval '7 days'
                  and status <> 'VOID' and superseded_by_id is null),
              (select count(*) from keel.log_entry e
                where e.status not in ('VOID','APPROVED')
                  and e.superseded_by_id is null
                  and not exists (select 1 from keel.signature sg
                                   where sg.record_type = 'log_entry'
                                     and sg.record_id = e.id
                                     and sg.invalidated_at is null));
            """))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            if (await r.ReadAsync(HttpContext.RequestAborted))
            {
                Assets = (int)r.GetInt64(0);
                Rounds = (int)r.GetInt64(1);
                RecordsThisWeek = (int)r.GetInt64(2);
                AwaitingSignature = (int)r.GetInt64(3);
            }
        }

        // A concrete starting point, so "try it" is a link rather than an
        // instruction to go and find something.
        await using (var cmd = Sql(s, """
            select a.id, a.code, tv.id, t.name
              from keel.asset a
              cross join lateral (
                    select tv.id, tv.template_id from keel.template_version tv
                     where tv.status = 'EFFECTIVE' and tv.effective_period @> now()
                     order by tv.version desc limit 1
                   ) tv
              join keel.template t on t.id = tv.template_id
             where a.status = 'ACTIVE'
             order by a.path
             limit 1;
            """))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            if (await r.ReadAsync(HttpContext.RequestAborted))
            {
                FirstAssetId = r.GetGuid(0);
                FirstAssetCode = r.GetString(1);
                FirstTemplateVersionId = r.GetGuid(2);
                FirstTemplateName = r.GetString(3);
            }
        }
    }
}
