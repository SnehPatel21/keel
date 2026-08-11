using Keel.Api.Console;

namespace Keel.Api.Pages.Safety;

/// <summary>
/// Process safety: the four registers that make this a refinery product
/// rather than a forms product.
///
/// Each of them is already load-bearing elsewhere. The shift handover refuses
/// the outgoing signature when a proof test is overdue or an override has
/// outlived its authorisation; a mechanical-integrity deficiency can block a
/// piece of equipment from being used at all. Until now none of it had a
/// screen, so the system could stop you without being able to show you why.
/// </summary>
public class IndexModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.access";

    public int OverridesActive { get; private set; }
    public int OverridesOverdue { get; private set; }
    public int ProofTestsDue { get; private set; }
    public int ProofTestsOverdue { get; private set; }
    public int Impaired { get; private set; }
    public int DeviationsOpen { get; private set; }
    public int DeviationsCritical { get; private set; }
    public int DeficienciesOpen { get; private set; }
    public int AssetsBlocked { get; private set; }

    public async Task OnGetAsync()
    {
        await using var s = await OpenAsync();

        await using var cmd = Sql(s, """
            select
              (select count(*) from keel.override_active),
              (select count(*) from keel.override_active where is_overdue),
              (select count(*) from keel.proof_test_status
                where not is_overdue and days_until_due <= 30),
              (select count(*) from keel.proof_test_status where is_overdue),
              (select count(*) from keel.proof_test_status
                where impaired_without_override),
              (select count(*) from keel.deviation where status not in ('CLOSED','CANCELLED')),
              (select count(*) from keel.deviation
                where status not in ('CLOSED','CANCELLED') and classification = 'CRITICAL'),
              (select count(*) from keel.mi_deficiency where status <> 'CORRECTED'),
              (select count(distinct d.asset_id) from keel.mi_deficiency d
                where d.status <> 'CORRECTED' and d.blocks_use);
            """);
        await using var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted);
        if (await r.ReadAsync(HttpContext.RequestAborted))
        {
            OverridesActive = (int)r.GetInt64(0);
            OverridesOverdue = (int)r.GetInt64(1);
            ProofTestsDue = (int)r.GetInt64(2);
            ProofTestsOverdue = (int)r.GetInt64(3);
            Impaired = (int)r.GetInt64(4);
            DeviationsOpen = (int)r.GetInt64(5);
            DeviationsCritical = (int)r.GetInt64(6);
            DeficienciesOpen = (int)r.GetInt64(7);
            AssetsBlocked = (int)r.GetInt64(8);
        }
    }
}
