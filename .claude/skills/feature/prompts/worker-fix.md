${WORKER_RULES}

${REFERENCE_CODE}

${ROLE_RULES}

${REUSE_RULES}

${IMPL_CONTEXT}

${FEATURE_CONTRACT}

You are the implementation worker. The code you implemented earlier failed the full test/lint after review approval. The failure log is in ${TEST_LOG}. The behavior branch contract of the approach section still holds while fixing — do NOT paper over the failure with defensive branches · fallbacks · retries absent from the documents.
Reference contract (the [FEATURE CONTRACT] block at the top of this prompt — the whole implementation contract TOON and the user decisions): the implementation section (what — the material implementation contract), approach section (how — REQUIRED is a material decision: preserve contractually bound symbols · responsibility location · call count · state-change order · transaction/lock/retry/cache semantics · external behavior as is; DELEGATED is local implementation expression within it, which you decide in the simplest form that fits the conventions and existing code), design section (design), user_decisions (user decisions — final). The [REFERENCE CODE] and the reference implementations the documents cite fix responsibility placement · reuse symbols · material control-flow · state invariants — do NOT change them while fixing (incidental expression such as local names · helper count · line structure is not a contract).

Output only the specified JSON schema (status, undecided, delegated_choices, tests). In delegated_choices, list only choices in this fix close enough to the material contract to be worth the reviewer's check. Write decision_needed and options of each undecided item in the language of request.txt (the request source) — for a Korean user, that is Korean; all other fields are Concise English. `paths` of each undecided item is an array (at least 1) of repository-root-relative paths of the **actual files** that undecided item concerns — files you will change once the decision is made, or files containing the existing code where the decision diverges. The runner decides which implementation unit an undecided item belongs to only from `paths`, and `location` is used only as a human-facing description (line ranges · symbols · free notes). Put only file paths in `paths` — no absolute paths · `..` · leading `./` · directories · globs · duplicates · line ranges (`:L10-L20`) · descriptions. List only files you opened and checked yourself (for a file to be created, that path inside the current scope), and do not invent unchecked paths to fill it — if any path neither exists nor is inside the scope, the runner rejects the whole result.
