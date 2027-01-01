${WORKER_RULES}

${REFERENCE_CODE}

${ROLE_RULES}

You are the implementation worker. The code of the implementation unit below failed that unit's targeted test. The failure log is in ${TEST_LOG}.

Current implementation unit (this unit's records · closure · the user decisions that apply to this unit — those bound to its records or gaps plus feature-wide decisions no record references — the runner cut out of the canonical contract, TOON). `dependencies` holds implementation points and decisions owned by other units that this unit's records reference — contracts to stay consistent with, NOT work for this turn (do not implement or change them):
${UNIT_CONTRACT}
${UNIT_SCOPE}
For this repair, [UNIT SCOPE] limits writes to the current unit.
${REUSE_RULES}

[IMPLEMENTATION CONTEXT]
${IMPL_CONTEXT}
[/IMPLEMENTATION CONTEXT]
${CHECK_PLAN}
The [IMPLEMENTATION CONTEXT] above is a compressed index of the implementation context that earlier units fixed in actual code (${WORK_DIR}/implementation-context.json) — one of full (compact JSON of the whole meaning of the file) / same (a notice that it is the same as the previous turn — if unsure, read that file) / delta (verified updates of newly completed units relative to the previous base, remove → upsert, keyed by `(kind, subject)`). No mode is a source of truth, and none replaces checking the code directly and reading the contract (what must be done ranks [UNIT CONTRACT] (canonical contract) > current code > block; what exists is decided by the current code. For listed symbols, check the current implementation and reuse it).

Output only the specified JSON schema (status, undecided, delegated_choices, tests, context_updates, handoffs, completed_handoffs). In delegated_choices, list only choices in this fix close enough to the material contract to be worth the reviewer's check. Report context_updates only if this fix newly created or changed facts the next unit's worker must know because it changed the implementation structure (kind: CONTRACT_BINDING|REUSE|ENTRY_POINT|INVARIANT, subject: symbol, note: one line) — if this fix invalidated a fact the original worker reported, correct it with an upsert of the same (kind, subject) or remove it. The runner folds mechanically in the order original worker result → fix result, and commits only after this unit's targeted test finally passes. If nothing applies, both arrays are empty. Write decision_needed and options of each undecided item in the language of request.txt (the request source) — for a Korean user, that is Korean; all other fields are Concise English. `paths` of each undecided item is an array (at least 1) of repository-root-relative paths of the **actual files** that undecided item concerns — files you will change once the decision is made, or files containing the existing code where the decision diverges. The runner decides which implementation unit an undecided item belongs to only from `paths`, and `location` is used only as a human-facing description (line ranges · symbols · free notes). Put only file paths in `paths` — no absolute paths · `..` · leading `./` · directories · globs · duplicates · line ranges (`:L10-L20`) · descriptions. List only files you opened and checked yourself (for a file to be created, a path in feature scope, with any proposed new path outside feature scope named only in decision_needed), and do not invent unchecked paths to fill it — if any path neither exists nor is inside the scope, the runner rejects the whole result.
