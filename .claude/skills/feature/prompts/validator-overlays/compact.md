Judgment strategy (compact). This does NOT change the contract above — it only sets an efficient order for applying it.
- For each candidate issue, check the matching admission conditions (the six REVISE_DOC conditions, the four ASK_USER conditions, or the confirmed-contract conflict exception). Drop the candidate if any needed condition cannot be confirmed.
- Close a candidate that ends with a document comparison as DIRECT_MISMATCH. Open execution-path tracing (REACHABLE_FAILURE) ONLY IF the BLOCK decision depends on that path, within the common contract's evidence exploration scope.
- Run each cross-check of document claims from the common contract exactly once.
- Do not output reasoning, summaries or alternative reviews that are not used for the verdict.
