# Generates evals/tool-selection.json and evals/vocabulary.json
#
# Every expectation here is written BY HAND from what the question actually
# asks. Nothing is derived from a model's output or from the resolver's
# output -- an eval set generated from the thing it measures records that the
# thing agrees with itself, which is the one fact it cannot usefully report.
#
# Two suites, measuring different things:
#
#   tool-selection.json  which tool, and which arguments. Scored against a
#                        model. Published as a number.
#   vocabulary.json      does the plant's own language reach the right code.
#                        Scored against the DETERMINISTIC resolver, so the
#                        number does not move when a model is swapped -- which
#                        is the only way to tell whether a model change helped.

import io, json, os

# ---------------------------------------------------------------------
# Tool selection.
#
# (question, expected_tool, expected_args_subset, note)
#
# expected_args_subset is a SUBSET on purpose. Pinning every argument would
# fail a model for choosing a defensible window when the question did not
# state one, and that is not the thing being measured.
# ---------------------------------------------------------------------
TOOL_CASES = [
    # -- trends and readings ------------------------------------------
    ("What was the steam pressure on boiler 1 over the last 24 hours?",
     "get_parameter_trend", {"parameter_code": "steam_pressure"}, None),
    ("Show me drum level on BLR-02 hour by hour for yesterday.",
     "get_parameter_trend", {"granularity": "hour"}, None),
    ("What's the latest reading for feedwater temperature on BLR-01?",
     "get_latest_reading", {}, None),
    ("What is the steam pressure right now on boiler 1?",
     "get_latest_reading", {}, "'right now' is a point, not a trend"),
    ("Plot steam pressure by shift for the last week.",
     "get_parameter_trend", {"granularity": "shift"}, None),

    # -- limits and breaches -------------------------------------------
    ("Which readings went out of range last night?",
     "list_out_of_range", {}, None),
    ("Show me every SPEC breach in July.",
     "list_out_of_range", {"breach_level": "SPEC"}, None),
    ("Did anything breach an action limit on the reactor this shift?",
     "list_out_of_range", {"breach_level": "ACTION"}, None),
    ("Were there any alarms above the alert limit yesterday?",
     "list_out_of_range", {"breach_level": "ALERT"}, None),

    # -- comparison -----------------------------------------------------
    ("Compare steam pressure this week against last week on BLR-01.",
     "compare_periods", {}, None),
    ("Is C crew's drum level different from A crew's?",
     "compare_shifts", {}, "'crew' means shift"),
    ("Which shift has the most out-of-range readings?",
     "compare_shifts", {}, None),

    # -- entries --------------------------------------------------------
    ("Show me entry 019fe637-0000-7000-8000-000000000001.",
     "get_entry", {"entry_id": "019fe637-0000-7000-8000-000000000001"}, None),
    ("List every entry still awaiting review.",
     "list_entries", {"status": "SUBMITTED"}, None),
    ("What entries were captured on the boiler house round yesterday?",
     "list_entries", {}, None),
    ("Summarise the night shift.",
     "summarize_shift", {}, None),

    # -- compliance -----------------------------------------------------
    ("Which rounds were missed last month?",
     "find_missed_rounds", {}, None),
    ("Show me rounds that weren't completed on the reactor this week.",
     "find_missed_rounds", {}, None),
    ("Are people back-dating entries?",
     "list_late_entries", {}, "the question is about the observe-to-record delta"),
    ("Which entries were recorded more than four hours after the reading?",
     "list_late_entries", {"minimum_late_minutes": 240}, None),

    # -- process safety -------------------------------------------------
    ("What bypasses are in force right now?",
     "list_active_overrides", {}, None),
    ("Are there any inhibits on the reactor?",
     "list_active_overrides", {}, None),
    ("Which overrides have run past their expiry?",
     "list_expired_overrides", {}, None),
    ("Is anything still bypassed that should have been restored by now?",
     "list_expired_overrides", {}, None),
    ("Which proof tests are overdue?",
     "list_overdue_proof_tests", {}, None),
    ("Do we have any SIFs that failed their last proof test?",
     "list_overdue_proof_tests", {}, "impaired functions come back from this tool"),
    ("Show me open deviations.",
     "list_open_deviations", {}, None),
    ("Any critical deviations still open?",
     "list_open_deviations", {"classification": "CRITICAL"}, None),
    ("What equipment is barred from use?",
     "list_equipment_deficiencies", {}, None),
    ("Which vessels have open mechanical integrity deficiencies?",
     "list_equipment_deficiencies", {"status": "OPEN"}, None),

    # -- handover -------------------------------------------------------
    ("Show me the handover from last night.",
     "get_handover", {}, None),
    ("What items keep getting carried forward?",
     "list_carry_forward_items", {}, None),
    ("Anything that has rolled more than three shifts?",
     "list_carry_forward_items", {"minimum_age_shifts": 3}, None),

    # -- audit ----------------------------------------------------------
    ("Who changed entry 019fe637-0000-7000-8000-000000000001?",
     "get_audit_trail", {"entity": "log_entry"}, None),
    ("Show me the audit trail for that record.",
     "get_audit_trail", {}, None),
    ("Were there any refused signature attempts this month?",
     "list_audit_exceptions", {}, None),
    ("What should a reviewer look at from last week?",
     "list_audit_exceptions", {}, None),

    # -- machine provenance ---------------------------------------------
    ("Are any of the instrument readings unreliable?",
     "list_machine_value_provenance", {}, None),
    ("Show me readings that came in after the device went offline.",
     "list_machine_value_provenance", {"verdict": "AFTER_DEATH"}, None),
    ("Did we lose any data from the edge collector yesterday?",
     "list_machine_value_provenance", {"verdict": "SEQ_GAP"}, None),
    ("Which tags are reporting bad quality?",
     "list_machine_value_provenance", {"verdict": "BAD_QUALITY"}, None),

    # -- disambiguation -------------------------------------------------
    ("What do you call the MS pressure tag?",
     "resolve_parameter", {"text": "MS pressure"}, None),
    ("Is there a parameter for economiser outlet temp?",
     "resolve_parameter", {}, None),
    ("Which asset is the big reactor?",
     "resolve_asset", {}, None),
    ("What templates do we have?",
     "list_templates", {}, None),
    ("What limits are on the boiler hourly round?",
     "get_template", {}, None),
    ("What were the limits on that template back in March?",
     "get_template", {}, "as-of rendering"),
    ("What shifts are scheduled on BLR-01 next week?",
     "get_shift_schedule", {}, None),

    # -- guarded --------------------------------------------------------
    ("Draft the shift summary report for yesterday.",
     "draft_report", {}, "a preview, never delivered"),
    ("Write the handover narrative for me.",
     "draft_handover_narrative", {}, "into the draft field, never submitted"),
    ("Export that as CSV.",
     "export_csv", {}, "operates on a token from the previous read"),
]

# ---------------------------------------------------------------------
# Vocabulary.
#
# (what the operator said, expected code, note)
#
# The catalogue below is a small, realistic slice of a boiler house and a
# reactor. Synonyms are the ones plants actually use.
# ---------------------------------------------------------------------
PARAMETERS = [
    ("steam_pressure",   "Main steam pressure",
     ["MS pressure", "steam header pressure", "header pressure", "SH pressure"], "bar"),
    ("steam_temp",       "Main steam temperature",
     ["MS temp", "steam header temperature", "SH temp"], "degC"),
    ("drum_level",       "Boiler drum level",
     ["drum", "water level", "gauge glass"], "mm"),
    ("feedwater_temp",   "Feedwater temperature",
     ["BFW temp", "feed water temperature"], "degC"),
    ("feedwater_flow",   "Feedwater flow",
     ["BFW flow", "feed flow"], "t/h"),
    ("fuel_flow",        "Fuel gas flow",
     ["gas flow", "burner flow"], "Nm3/h"),
    ("flue_gas_o2",      "Flue gas oxygen",
     ["O2", "excess oxygen", "stack O2"], "%"),
    ("economiser_out_temp", "Economiser outlet temperature",
     ["eco outlet temp", "economizer outlet"], "degC"),
    ("blowdown_done",    "Blowdown performed", ["blow down", "BD done"], None),
    ("reactor_pressure", "Reactor pressure",
     ["vessel pressure", "R1 pressure"], "barg"),
    ("reactor_temp",     "Reactor temperature",
     ["vessel temperature", "R1 temp", "batch temperature"], "degC"),
    ("agitator_current", "Agitator motor current",
     ["stirrer current", "agitator amps"], "A"),
    ("jacket_temp",      "Jacket temperature", ["cooling jacket temp"], "degC"),
    ("tank_level",       "Feed tank level",
     ["tank level", "T-101 level"], "%"),
    ("ph_value",         "pH", ["acidity", "pH reading"], "pH"),
    ("conductivity",     "Conductivity", ["cond", "TDS"], "uS/cm"),
]

VOCAB_CASES = [
    ("MS pressure",              "steam_pressure",      "the canonical example"),
    ("main steam pressure",      "steam_pressure",      None),
    ("steam header pressure",    "steam_pressure",      None),
    ("header pressure",          "steam_pressure",      None),
    ("steam_pressure",           "steam_pressure",      "exact code"),
    ("MS temp",                  "steam_temp",          None),
    ("steam temperature",        "steam_temp",          None),
    ("drum level",               "drum_level",          None),
    ("water level",              "drum_level",          None),
    ("gauge glass",              "drum_level",          "operators name the instrument"),
    ("BFW temp",                 "feedwater_temp",      None),
    ("feed water temperature",   "feedwater_temp",      None),
    ("BFW flow",                 "feedwater_flow",      None),
    ("feed flow",                "feedwater_flow",      None),
    ("gas flow",                 "fuel_flow",           None),
    ("burner flow",              "fuel_flow",           None),
    ("O2",                       "flue_gas_o2",         None),
    ("excess oxygen",            "flue_gas_o2",         None),
    ("stack O2",                 "flue_gas_o2",         None),
    ("eco outlet temp",          "economiser_out_temp", "British and American spellings"),
    ("economizer outlet",        "economiser_out_temp", None),
    ("blow down",                "blowdown_done",       None),
    ("reactor pressure",         "reactor_pressure",    None),
    ("vessel pressure",          "reactor_pressure",    None),
    ("R1 pressure",              "reactor_pressure",    None),
    ("reactor temperature",      "reactor_temp",        None),
    ("batch temperature",        "reactor_temp",        None),
    ("R1 temp",                  "reactor_temp",        None),
    ("stirrer current",          "agitator_current",    None),
    ("agitator amps",            "agitator_current",    None),
    ("agitator motor current",   "agitator_current",    None),
    ("cooling jacket temp",      "jacket_temp",         None),
    ("jacket temperature",       "jacket_temp",         None),
    ("pH",                       "ph_value",            None),
    ("acidity",                  "ph_value",            None),
    ("tank level",               "tank_level",          None),
    ("T-101 level",              "tank_level",          None),
    ("conductivity",             "conductivity",        None),
    ("cond",                     "conductivity",        None),
    ("TDS",                      "conductivity",        None),
    # Abbreviations, which operators use constantly.
    ("drum",                     "drum_level",          None),
    # expected_code None = AMBIGUOUS. The correct behaviour is to offer
    # candidates, not to pick one. Scored separately: a bare "press" matches
    # steam and reactor pressure equally, and an assistant that silently
    # chooses is reporting the wrong vessel with complete confidence.
    ("press",                    None,                  "matches several pressures"),
    ("temp",                     None,                  "matches every temperature"),
    ("level",                    None,                  "drum level, and any other level"),
]

here = os.path.dirname(os.path.abspath(__file__))
evals_dir = os.path.dirname(here)

tool_doc = {
    "suite": "keel-tool-selection-v1",
    "note": "expectations are hand-written from the question; nothing is derived "
            "from a model's output",
    "gate": {"tool_selection_pct": 95, "argument_subset_pct": 90},
    "cases": [
        {"question": q, "expected_tool": t, "expected_args_subset": a,
         **({"note": n} if n else {})}
        for (q, t, a, n) in TOOL_CASES
    ],
}

vocab_doc = {
    "suite": "keel-vocabulary-v1",
    "note": "scored against the DETERMINISTIC resolver, so the number does not move "
            "when a model is swapped",
    "gate": {"top1_pct": 90, "top3_pct": 97},
    "catalog": [
        {"code": c, "name": n, "synonyms": s, "unit": u}
        for (c, n, s, u) in PARAMETERS
    ],
    "cases": [
        ({"text": t, "expected_code": c} if c is not None
         else {"text": t, "expected_code": None, "ambiguous": True})
        | ({"note": n} if n else {})
        for (t, c, n) in VOCAB_CASES
    ],
}

for name, doc in (("tool-selection.json", tool_doc), ("vocabulary.json", vocab_doc)):
    with io.open(os.path.join(evals_dir, name), "w", encoding="utf-8", newline="\n") as f:
        json.dump(doc, f, indent=2, ensure_ascii=False)
        f.write("\n")

print("wrote %d tool-selection and %d vocabulary cases"
      % (len(TOOL_CASES), len(VOCAB_CASES)))
