using Keel.Api.Console;
using Microsoft.AspNetCore.Mvc;
using Npgsql;

namespace Keel.Api.Pages.Setup;

/// <summary>
/// Pick lists and their options.
///
/// Two rules make these safe to leave in a plant engineer's hands.
///
/// An option is never deleted, only deactivated — a record captured in 2027
/// must still render "Slightly fouled" in 2037 even if the option went away in
/// 2031. Every captured value denormalises the label it was shown, so the
/// history is safe even from a rename.
///
/// And an option may be marked as raising a deviation by itself. "Fail" almost
/// always should be: it means an operator selecting it starts the deviation
/// workflow without having to remember to, which is the difference between a
/// process that works on a quiet Tuesday and one that works at 3am.
/// </summary>
public class ListsModel : ConsolePageModel
{
    protected override string RequiredPermission => "console.config";

    public record Option(Guid Id, int Ordinal, string Key, string Label,
                         bool IsDeviation, bool Active);
    public record Dict(Guid Id, string Code, string Name, int UsedBy, List<Option> Options);

    public List<Dict> Dicts { get; } = [];

    public async Task OnGetAsync()
    {
        await using var s = await OpenAsync();

        var byId = new Dictionary<Guid, Dict>();
        await using (var cmd = Sql(s, """
            select d.id, d.code, d.name,
                   (select count(*) from keel.parameter_def p where p.dictionary_id = d.id)
              from keel.dictionary d order by d.name;
            """))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
            {
                var d = new Dict(r.GetGuid(0), r.GetString(1), r.GetString(2),
                                 (int)r.GetInt64(3), []);
                Dicts.Add(d);
                byId[d.Id] = d;
            }
        }

        await using (var cmd = Sql(s, """
            select o.dictionary_id, o.id, o.ordinal, o.key, o.label,
                   o.is_deviation, o.active
              from keel.dictionary_option o
             order by o.dictionary_id, o.ordinal;
            """))
        await using (var r = await cmd.ExecuteReaderAsync(HttpContext.RequestAborted))
        {
            while (await r.ReadAsync(HttpContext.RequestAborted))
            {
                if (byId.TryGetValue(r.GetGuid(0), out var d))
                    d.Options.Add(new Option(r.GetGuid(1), r.GetInt32(2), r.GetString(3),
                                             r.GetString(4), r.GetBoolean(5), r.GetBoolean(6)));
            }
        }
    }

    public async Task<IActionResult> OnPostListAsync()
    {
        var code = Request.Form["code"].ToString().Trim();
        var name = Request.Form["name"].ToString().Trim();
        if (code.Length == 0 || name.Length == 0)
        {
            FlashError = "A code and a name are both needed.";
            return Redirect("/setup/lists");
        }

        await using var s = await OpenAsync();
        try
        {
            await using var cmd = Sql(s, """
                insert into keel.dictionary (id, tenant_id, code, name, created_by)
                values (@id, keel.current_tenant_id(), @code, @name, @by);
                """);
            cmd.Parameters.AddWithValue("id", Guid.CreateVersion7());
            cmd.Parameters.AddWithValue("code", code);
            cmd.Parameters.AddWithValue("name", name);
            cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
            await s.CommitAsync(HttpContext.RequestAborted);
            Flash = $"Added the list {name}.";
        }
        catch (PostgresException e) when (e.SqlState == "23505")
        {
            FlashError = $"There is already a list with the code {code}.";
        }
        return Redirect("/setup/lists");
    }

    public async Task<IActionResult> OnPostOptionAsync(Guid dictionaryId)
    {
        var key = Request.Form["key"].ToString().Trim().ToUpperInvariant();
        var label = Request.Form["label"].ToString().Trim();
        var deviation = Request.Form["deviation"] == "on";

        if (key.Length == 0 || label.Length == 0)
        {
            FlashError = "An option needs both a key and a label.";
            return Redirect("/setup/lists");
        }

        await using var s = await OpenAsync();
        try
        {
            await using var cmd = Sql(s, """
                insert into keel.dictionary_option
                  (id, tenant_id, dictionary_id, ordinal, key, label, is_deviation)
                select @id, keel.current_tenant_id(), @d,
                       coalesce(max(o.ordinal), 0) + 1, @k, @l, @dev
                  from keel.dictionary_option o where o.dictionary_id = @d;
                """);
            cmd.Parameters.AddWithValue("id", Guid.CreateVersion7());
            cmd.Parameters.AddWithValue("d", dictionaryId);
            cmd.Parameters.AddWithValue("k", key);
            cmd.Parameters.AddWithValue("l", label);
            cmd.Parameters.AddWithValue("dev", deviation);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
            await s.CommitAsync(HttpContext.RequestAborted);
            Flash = $"Added {label}.";
        }
        catch (PostgresException e) when (e.SqlState == "23505")
        {
            FlashError = $"That list already has an option keyed {key}.";
        }
        return Redirect("/setup/lists");
    }

    /// <summary>
    /// Deactivate an option. It stops being offered on new forms and stays
    /// readable on every record that already used it.
    /// </summary>
    public async Task<IActionResult> OnPostRetireAsync(Guid optionId)
    {
        await using var s = await OpenAsync();
        await using (var cmd = Sql(s, """
            update keel.dictionary_option
               set active = false, deactivated_at = now(), deactivated_by = @by
             where id = @id and active;
            """))
        {
            cmd.Parameters.AddWithValue("id", optionId);
            cmd.Parameters.AddWithValue("by", CurrentUser!.UserId);
            await cmd.ExecuteNonQueryAsync(HttpContext.RequestAborted);
        }
        await s.CommitAsync(HttpContext.RequestAborted);
        Flash = "Retired. Records that used it are unchanged.";
        return Redirect("/setup/lists");
    }
}
