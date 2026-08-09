using System.Text.Json;
using System.Text.Json.Nodes;

namespace Keel.Ai;

public enum ArgKind { String, Integer, Number, Boolean, Timestamp, Date, Enum, Uuid }

/// <summary>One typed argument of a tool.</summary>
public sealed record ToolArg(
    string Name,
    ArgKind Kind,
    string Description,
    bool Required = false,
    string[]? AllowedValues = null,
    long? Minimum = null,
    long? Maximum = null);

/// <summary>
/// Read, or a guarded action.
///
/// A guarded action never takes effect on its own: it returns a preview and
/// a token, and a human does the rest. There is no tool that writes a value,
/// applies a signature or closes a shift, and that is enforced by the
/// catalog containing none rather than by a prompt asking for none.
/// </summary>
public enum ToolKind { Read, GuardedAction }

public sealed record ToolDef(
    string Name,
    ToolKind Kind,
    string Category,
    string Description,
    IReadOnlyList<ToolArg> Args)
{
    /// <summary>
    /// OpenAI-compatible function schema. Emitted rather than hand-written
    /// so the schema the model sees and the validation the server applies
    /// can never drift apart.
    /// </summary>
    public JsonObject ToJsonSchema()
    {
        var props = new JsonObject();
        var required = new JsonArray();

        foreach (var a in Args)
        {
            var p = new JsonObject
            {
                ["type"] = a.Kind switch
                {
                    ArgKind.Integer => "integer",
                    ArgKind.Number  => "number",
                    ArgKind.Boolean => "boolean",
                    _               => "string",
                },
                ["description"] = a.Description,
            };

            switch (a.Kind)
            {
                case ArgKind.Timestamp: p["format"] = "date-time"; break;
                case ArgKind.Date:      p["format"] = "date";      break;
                case ArgKind.Uuid:      p["format"] = "uuid";      break;
            }

            if (a.AllowedValues is { Length: > 0 })
                p["enum"] = new JsonArray(a.AllowedValues.Select(v => (JsonNode)v!).ToArray());
            if (a.Minimum is { } min) p["minimum"] = min;
            if (a.Maximum is { } max) p["maximum"] = max;

            props[a.Name] = p;
            if (a.Required) required.Add(a.Name);
        }

        return new JsonObject
        {
            ["name"] = Name,
            ["description"] = Description,
            ["parameters"] = new JsonObject
            {
                ["type"] = "object",
                ["properties"] = props,
                ["required"] = required,
                // No unlisted arguments. A model that invents one is telling
                // us it has misunderstood the tool, and silently dropping it
                // would let that misunderstanding produce an answer.
                ["additionalProperties"] = false,
            },
        };
    }
}

/// <summary>
/// Every question the assistant can ask, and nothing else.
///
/// tenant_id is deliberately absent from every signature. It is injected
/// server-side from the session, so a model has no way to name a tenant --
/// and row-level security underneath would refuse it even if it did.
/// </summary>
public static class ToolCatalog
{
    private const string Granularity = "granularity";

    private static ToolArg From => new("from", ArgKind.Timestamp,
        "Start of the window, inclusive, ISO 8601 with an offset.", Required: true);
    private static ToolArg To => new("to", ArgKind.Timestamp,
        "End of the window, exclusive, ISO 8601 with an offset.", Required: true);
    private static ToolArg AssetCode(bool required = false) => new("asset_code", ArgKind.String,
        "Asset code, e.g. BLR-01. Use resolve_asset first when the user gave a name.",
        Required: required);
    private static ToolArg ParameterCode(bool required = false) => new("parameter_code", ArgKind.String,
        "Parameter code, e.g. steam_pressure. Use resolve_parameter first when the user "
        + "used plant vocabulary.", Required: required);
    private static ToolArg Limit => new("limit", ArgKind.Integer,
        "Maximum rows to return. Results are capped regardless and the response says so.",
        Minimum: 1, Maximum: 5000);

    public static readonly IReadOnlyList<ToolDef> All =
    [
        // ---- read / aggregate ------------------------------------------
        new("get_parameter_trend", ToolKind.Read, "Read",
            "Time series for one parameter on one asset, bucketed.",
            [ParameterCode(true), AssetCode(true), From, To,
             new(Granularity, ArgKind.Enum, "Bucket size.", true,
                 ["raw","hour","shift","day","week","month"])]),

        new("get_latest_reading", ToolKind.Read, "Read",
            "The most recent recorded value of a parameter on an asset.",
            [ParameterCode(true), AssetCode(true)]),

        new("list_out_of_range", ToolKind.Read, "Read",
            "Readings that breached an alert, action or spec limit in a window.",
            [From, To, AssetCode(),
             new("breach_level", ArgKind.Enum, "Lowest severity to include.", false,
                 ["ALERT","ACTION","SPEC"]),
             Limit]),

        new("compare_periods", ToolKind.Read, "Read",
            "Summary statistics for one parameter across two windows.",
            [ParameterCode(true), AssetCode(true),
             new("period_a_from", ArgKind.Timestamp, "Start of the first window.", true),
             new("period_a_to",   ArgKind.Timestamp, "End of the first window.", true),
             new("period_b_from", ArgKind.Timestamp, "Start of the second window.", true),
             new("period_b_to",   ArgKind.Timestamp, "End of the second window.", true)]),

        new("compare_shifts", ToolKind.Read, "Read",
            "Compare a parameter across shift codes over a date range.",
            [ParameterCode(true), AssetCode(), From, To]),

        new("get_entry", ToolKind.Read, "Read",
            "One log entry with its values and signatures.",
            [new("entry_id", ArgKind.Uuid, "The entry's identifier.", true)]),

        new("list_entries", ToolKind.Read, "Read",
            "Log entries in a window, optionally filtered by asset, template or status.",
            [From, To, AssetCode(),
             new("template_code", ArgKind.String, "Template code."),
             new("status", ArgKind.Enum, "Workflow status.", false,
                 ["DRAFT","SUBMITTED","IN_REVIEW","APPROVED","REJECTED","AMENDED","VOID"]),
             Limit]),

        new("summarize_shift", ToolKind.Read, "Read",
            "Everything recorded during one shift instance: entries, breaches, "
            + "rounds, deviations.",
            [new("shift_instance_id", ArgKind.Uuid, "The shift instance.", true)]),

        // ---- compliance / operations -----------------------------------
        new("find_missed_rounds", ToolKind.Read, "Compliance",
            "Round steps that were due and not completed.",
            [From, To, AssetCode(), Limit]),

        new("list_late_entries", ToolKind.Read, "Compliance",
            "Entries recorded materially later than they were observed.",
            [From, To,
             new("minimum_late_minutes", ArgKind.Integer,
                 "Only entries at least this late.", false, Minimum: 1),
             Limit]),

        new("list_active_overrides", ToolKind.Read, "Compliance",
            "Bypasses, inhibits and forces currently in force, with their "
            + "compensating measures and expiry.",
            [AssetCode(), Limit]),

        new("list_expired_overrides", ToolKind.Read, "Compliance",
            "Overrides past their authorised expiry while the protection is still bypassed.",
            [AssetCode(), Limit]),

        new("list_overdue_proof_tests", ToolKind.Read, "Compliance",
            "Safety instrumented functions past their proof test due date, and "
            + "impaired functions with no compensating measure.",
            [AssetCode(), Limit]),

        new("list_open_deviations", ToolKind.Read, "Compliance",
            "Deviations not yet closed.",
            [From, To, AssetCode(),
             new("classification", ArgKind.Enum, "Deviation severity classification.", false,
                 ["MINOR","MAJOR","CRITICAL"]),
             Limit]),

        new("list_equipment_deficiencies", ToolKind.Read, "Compliance",
            "Mechanical integrity deficiencies, including equipment barred from "
            + "further use and expired temporary authorisations.",
            [AssetCode(),
             new("status", ArgKind.Enum, "Deficiency status.", false,
                 ["OPEN","TEMP_AUTHORISED","CORRECTED","CLOSED"]),
             Limit]),

        new("get_handover", ToolKind.Read, "Compliance",
            "One shift handover: its items, acknowledgements and signatures.",
            [new("handover_id", ArgKind.Uuid, "The handover.", true)]),

        new("list_carry_forward_items", ToolKind.Read, "Compliance",
            "Handover items that have rolled from shift to shift without being closed.",
            [new("minimum_age_shifts", ArgKind.Integer,
                 "Only items at least this many shifts old.", false, Minimum: 1),
             AssetCode(), Limit]),

        new("get_audit_trail", ToolKind.Read, "Compliance",
            "Audit events for one record.",
            [new("entity", ArgKind.String, "Entity name, e.g. log_entry.", true),
             new("entity_id", ArgKind.Uuid, "The record's identifier.", true), Limit]),

        new("list_audit_exceptions", ToolKind.Read, "Compliance",
            "Audit events worth a reviewer's attention: denied signatures, "
            + "corrections, voids, reopens.",
            [From, To, Limit]),

        new("list_machine_value_provenance", ToolKind.Read, "Compliance",
            "Machine-sourced readings whose provenance is in question: bad quality, "
            + "published after a death certificate, or inside a sequence gap.",
            [From, To, AssetCode(),
             new("verdict", ArgKind.Enum, "Provenance verdict.", false,
                 ["BAD_QUALITY","AFTER_DEATH","NO_SESSION","SEQ_GAP","UNCERTAIN","TRUSTED"]),
             Limit]),

        // ---- reference / disambiguation --------------------------------
        new("resolve_parameter", ToolKind.Read, "Reference",
            "Turn plant vocabulary into a parameter code. Call this first whenever "
            + "the user did not give an exact code.",
            [new("text", ArgKind.String, "What the user called it.", true),
             new("asset_code", ArgKind.String,
                 "Narrow to parameters seen on this asset.")]),

        new("resolve_asset", ToolKind.Read, "Reference",
            "Turn plant vocabulary into an asset code.",
            [new("text", ArgKind.String, "What the user called it.", true),
             new("asset_type", ArgKind.String, "Narrow to this type, e.g. BOILER.")]),

        new("list_templates", ToolKind.Read, "Reference",
            "Templates and their effective versions.",
            [new("category", ArgKind.String, "Template category.")]),

        new("get_template", ToolKind.Read, "Reference",
            "One template version: its sections, parameters and limits.",
            [new("template_code", ArgKind.String, "Template code.", true),
             new("as_of", ArgKind.Timestamp,
                 "Which version was in force at this instant. Defaults to now.")]),

        new("get_shift_schedule", ToolKind.Read, "Reference",
            "Shift instances for an asset over a date range.",
            [AssetCode(true),
             new("from_date", ArgKind.Date, "First local date.", true),
             new("to_date",   ArgKind.Date, "Last local date.", true)]),

        // ---- guarded actions -------------------------------------------
        new("draft_report", ToolKind.GuardedAction, "Guarded",
            "Render a report to a PREVIEW only. It is never delivered, filed or "
            + "signed; a person does that.",
            [new("report_code", ArgKind.String, "Report template code.", true),
             From, To, AssetCode()]),

        new("draft_handover_narrative", ToolKind.GuardedAction, "Guarded",
            "Compose narrative text from the handover's structured facts, into the "
            + "draft field for the outgoing operator to edit and sign. Never submitted.",
            [new("handover_id", ArgKind.Uuid, "The handover.", true)]),

        new("export_csv", ToolKind.GuardedAction, "Guarded",
            "Export the result of a previous read. Operates on a token from an "
            + "earlier call, never on free-form input.",
            [new("result_token", ArgKind.String,
                 "Token returned by a previous read call.", true)]),
    ];

    public static ToolDef? Find(string name)
        => All.FirstOrDefault(t => string.Equals(t.Name, name, StringComparison.Ordinal));

    /// <summary>The whole catalog as the model sees it.</summary>
    public static JsonArray ToJsonSchema()
        => new(All.Select(t => (JsonNode)t.ToJsonSchema()).ToArray());

    public static string ToJsonSchemaString()
        => ToJsonSchema().ToJsonString(new JsonSerializerOptions { WriteIndented = true });
}
