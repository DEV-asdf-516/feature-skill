#!/usr/bin/env bash
# Cancelled-generation resume identity and archiving interrupted checks.
# Loaded by ../chain-recovery.sh; definitions only. See README.md.

chain_recovery_cancel_resume_id() {
  local dir; dir="$(chain_recovery_result_dir)"
  [ -f "$dir/cancelled.json" ] && [ ! -L "$dir/cancelled.json" ] &&
    jq -es --arg p "$CHAIN_RECOVERY_ID" '
      length==1 and (.[0] | .version==1 and .id==$p and .status=="CANCELLED")' "$dir/cancelled.json" >/dev/null || return 1
  (printf 'resume-cancelled\n'; cat "$dir/cancelled.json") | sha256_stdin
}

# No durable verdict means no authority to dispatch a worker. An explicit
# cancel and tree/index-bound resume may retry the deterministic check. Archive
# the ambiguous attempt rather than treating its log or absence as PASS/FAIL.
chain_recovery_archive_unrecorded_tests() {
  local dir="$1" resume="$2" id phase dest pending nonce archive pass
  for id in $(unit_ids); do
    for phase in '' /final-worker /final-text /final-preserve /final-late "$dir/results/$id"/late-recheck-* "$dir/results/$id"/final-provisional-*; do
      if [[ "$phase" == "$dir/results/$id"/final-provisional-* || "$phase" == "$dir/results/$id"/late-recheck-* ]]; then
        [[ "${phase##*/}" =~ ^(final-provisional|late-recheck)-[a-f0-9]{40,64}-[a-f0-9]{64}$ ]] && [ -d "$phase" ] || continue
        phase="/${phase##*/}"
      fi
      dest="$dir/results/$id$phase"
      pending="$dest/revalidate-running"
      [ -e "$pending" ] || [ -L "$pending" ] || continue
      [ ! -L "$dir/results/$id" ] && [ ! -L "$dest" ] && [ -f "$pending" ] && [ ! -L "$pending" ] || return 1
      local verdict
      for verdict in revalidate-observed-fail.json revalidate-failed.json; do
        [ ! -e "$dest/$verdict" ] && [ ! -L "$dest/$verdict" ] || continue 2
      done
      nonce="$(cat "$pending")" || return 1
      [[ "$nonce" =~ ^revalidate-receipt\.[a-zA-Z0-9]{6}$ ]] || return 1
      # An earlier successful check may still be needed as the evidence
      # that this unit is provisional. Keep it; only its matching run_id
      # can settle this reservation. A malformed receipt is not abandoned.
      pass="$dest/revalidate.json"
      if [ -e "$pass" ] || [ -L "$pass" ]; then
        [ -f "$pass" ] && [ ! -L "$pass" ] || return 1
        chain_recovery_receipt_integrity "$id" "$pass" || return 1
        jq -e --arg n "$nonce" '(.run_id | type=="string" and test("^revalidate-receipt\\.[a-zA-Z0-9]{6}$")) and
          .run_id != $n' "$pass" >/dev/null || continue
      fi
      archive="$dest/interrupted-$resume-$nonce"
      if [ -e "$archive" ] || [ -L "$archive" ]; then
        [ -f "$archive" ] && [ ! -L "$archive" ] && [ "$archive" -ef "$pending" ] || return 1
      else
        ln "$pending" "$archive" || return 1
      fi
      rm -f -- "$pending" || return 1
    done
  done
}

chain_recovery_resume_cancelled() {
  local dir resume tree idx approvals="$LAUNCH_ROOT/.claude"
  dir="$(chain_recovery_result_dir)" && resume="$(chain_recovery_cancel_resume_id)" || return 2
  [ -f "$approvals/ALLOW_CHAIN_RECOVERY" ] && [ ! -L "$approvals/ALLOW_CHAIN_RECOVERY" ] &&
    cmp -s "$approvals/ALLOW_CHAIN_RECOVERY" <(printf '%s\n' "$resume") || return 2
  [ ! -e "$(native_pending_file)" ] && [ ! -L "$(native_pending_file)" ] || return 3
  tree="$(snapshot_worktree_tree chain-recovery-plan)" && idx="$(compute_index_fingerprint)" || return 1
  chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || chain_recovery_gap_permitted || return 1
  jq -e --arg tree "$tree" --arg idx "$idx" '.tree==$tree and .index==$idx' "$dir/cancelled.json" >/dev/null || return 1
  [ ! -e "$dir/resumed-$resume.json" ] && [ ! -L "$dir/resumed-$resume.json" ] || return 1
  if cmp -s "$approvals/ALLOW_CHAIN_RECOVERY_CANCEL" <(printf '%s\n' "$CHAIN_RECOVERY_ID"); then
    mv "$approvals/ALLOW_CHAIN_RECOVERY_CANCEL" "$dir/cancel.receipt" || return 1
  fi
  chain_recovery_archive_unrecorded_tests "$dir" "$resume" || return 1
  mv "$dir/cancelled.json" "$dir/resumed-$resume.json" || return 1
  mv "$approvals/ALLOW_CHAIN_RECOVERY" "$dir/resumed-$resume.token" || return 1
  return 0
}

chain_recovery_cancel_if_requested() {
  local flag="$LAUNCH_ROOT/.claude/ALLOW_CHAIN_RECOVERY_CANCEL" dir tree idx tmp nonce
  dir="$(chain_recovery_result_dir)"
  # A cancelled prefix is still not an ordinary complete chain. Keep the
  # active pointer as a quarantine; neither old DONE nor a new run may use it.
  if [ -e "$dir/cancelled.json" ] || [ -L "$dir/cancelled.json" ]; then
    chain_recovery_resume_cancelled
    return
  fi
  if [ ! -e "$flag" ] && [ ! -L "$flag" ]; then return 0; fi
  [ -f "$flag" ] && [ ! -L "$flag" ] && cmp -s "$flag" <(printf '%s\n' "$CHAIN_RECOVERY_ID") || return 1
  [ ! -e "$(native_pending_file)" ] && [ ! -L "$(native_pending_file)" ] || return 3
  tree="$(snapshot_worktree_tree chain-recovery-plan)" && idx="$(compute_index_fingerprint)" || return 1
  tmp="$(mktemp "$dir/cancel.XXXXXX")" || return 1
  nonce="$(new_invocation_id)" && [ -n "$nonce" ] || return 1
  jq -nc --arg id "$CHAIN_RECOVERY_ID" --arg tree "$tree" --arg idx "$idx" --arg nonce "$nonce" \
    '{version:1, id:$id, tree:$tree, index:$idx, nonce:$nonce, status:"CANCELLED"}' > "$tmp" || return 1
  ln "$tmp" "$dir/cancelled.json" || return 1
  if cmp -s "$flag" <(printf '%s\n' "$CHAIN_RECOVERY_ID"); then mv "$flag" "$dir/cancel.receipt" || return 2; fi
  return 2
}
