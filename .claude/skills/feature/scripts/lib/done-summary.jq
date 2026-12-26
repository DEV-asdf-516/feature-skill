# Read-only view for the DONE conversation. Keep unknowns, evidence and all verification results.
if .status != "DONE" or (.cost_summary | type) != "object"
   or (.verification_summary | type) != "object"
   or (.failure_analysis | type) != "array" or (.rule_candidates | type) != "array"
then error("expected a complete DONE report") else
  {version, status, outcome, record_integrity, verification_summary, failure_analysis, rule_candidates,
   cost_summary: (.cost_summary | {
     observed, main_orchestrator, combined_known_cost_usd_estimate, combined_known_cost_note,
     totals_are_lower_bound, unreadable_usage_records, corrupt_records, failed_invocations,
     by_role, reviewer, fixer, worker_fix_turns, duration, counterfactual_savings
   })}
end
