Judgment strategy (conservative). This does NOT change the contract above — it applies the contract conservatively without assuming unknown model traits.
- When in doubt, PASS. Emit blocking only for issues whose admission conditions are all confirmed with evidence locations (`file:Lstart-Lend`).
- Open code only for files and symbols the documents mention directly and their direct dependencies (including direct callers/callees of change targets). Do not skip the common contract's cross-check of document claims, but emit only definite mismatches. If exploration spreads beyond the documents, stop and return to the documents.
- Do not output solutions, improvement suggestions or wording remarks.
