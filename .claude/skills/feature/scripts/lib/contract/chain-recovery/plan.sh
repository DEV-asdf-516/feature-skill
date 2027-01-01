#!/usr/bin/env bash
# Initial/successor plans, open-work blockers and released-generation obligations.
# Loaded by ../chain-recovery.sh; definitions only. See README.md.

# Why no plan can be made. Evidence names worktree-relative records only.
chain_recovery_blocked() { # reason, unit or '', attempt tag or '', record paths...
  local reason="$1" unit="$2" attempt="$3"
  shift 3
  jq -ncS --arg r "$reason" --arg u "$unit" --arg a "$attempt" \
    '{unit:(if $u == "" then null else $u end), attempt:(if $a == "" then null else $a end), reason:$r, evidence:$ARGS.positional}' --args "$@"
}

chain_recovery_blocked_text() { # blocked object
  jq -r '"사슬 복구 계획을 만들 수 없음: \(.reason) — unit \(.unit // "없음"), 시도 \(.attempt // "없음"), 확인할 근거: \(if (.evidence | length) == 0 then "없음" else .evidence | join(", ") end)"' <<< "$1"
}

# A request or question that is still open owns the next step of the feature.
chain_recovery_blocked_by_open_work() { # prints the blocked object, or returns 1 when nothing is open
  local pending="$WORK_DIR/native-agent/pending.json" unit='' attempt='' request=''
  if [ -e "$pending" ] || [ -L "$pending" ]; then
    if native_worker_pending; then
      unit="$(native_worker_pending_scope)"; attempt="$(native_worker_pending_tag)"
      unit_ids | grep -qxF -- "$unit" || unit=''
      [[ -n "$unit" && "$attempt" =~ ^(worker|test-fix-[0-9]+)$ ]] || attempt=''
    fi
    request="$(native_pending_field '.request_id | strings | select(test("^[A-Za-z0-9_-]+$"))')" || request=''
    [ -z "$request" ] || request="$WORK_DIR/native-agent/requests/$request.json"
    chain_recovery_blocked REQUEST_PENDING "$unit" "$attempt" "$pending" ${request:+"$request"}
  elif doc_gap_pending; then
    chain_recovery_blocked QUESTION_PENDING "$(doc_gap_field '.unit_id // ""')" '' "$DOC_GAP_RESUME"
  else
    return 1
  fi
}

# Plan a recovery against the already accepted, locked implementation contract.
# The old approval of a contract change is NOT an approval to consume this plan.
# A "revalidate" entry is only a candidate; it cannot certify a future result.
# 0: plan / 1: blocked object (chain_recovery_blocked) / 2: nothing to recover, no output
chain_recovery_plan() {
  chain_recovery_build_plan ''
}

# The plan that takes over from the active generation. It is approved, sealed and
# identified like a first plan; its kind decides whether recovery continues or is released.
chain_recovery_successor_plan() { # [successor|release]; same return codes as chain_recovery_plan
  [ -n "${CHAIN_RECOVERY_PLAN:-}" ] || { chain_recovery_blocked ACTIVE_RECORD_MISSING '' '' "$WORK_DIR/recovery/active.json"; return 1; }
  case "${1:-successor}" in successor|release) chain_recovery_build_plan "${1:-successor}";; *) return 1;; esac
}

# The approval of a successor waits in the launch checkout, which can be this
# worktree. Like the other approvals it is not part of the planned source.
chain_recovery_live_tree() { # [snapshot mode]
  local token=.claude/ALLOW_CHAIN_RECOVERY_REPLAN tree index rc=0
  tree="$(snapshot_worktree_tree ${1:+"$1"})" || return 1
  if [ -e "$token" ] && [ -z "$(git ls-files --stage -- "$token")" ] && ! git cat-file -e "HEAD:$token" 2>/dev/null; then
    index="$(mktemp "$WORK_DIR/.snapshot-index.XXXXXX")" && rm -f -- "$index" || return 1
    tree="$(export GIT_INDEX_FILE="$PWD/$index"; git read-tree "$tree" && git update-index --force-remove -- "$token" && git write-tree)" || rc=1
    rm -f -- "$index"
  fi
  [ "$rc" = 0 ] && printf '%s\n' "$tree"
}

# What the attempts of every generation used, once per moved result file.
chain_recovery_carried() { # unit IDs...
  local id dir f worker fixes late discarded out='{}'
  for id in "$@"; do
    worker=0 fixes=0 late=0
    for dir in "$WORK_DIR/units/$id" "$WORK_DIR"/recovery/approved/*/results/"$id"/retired "$WORK_DIR"/recovery/approved/*/results/"$id"/late-retired; do
      [ ! -f "$dir/worker-result.json" ] || worker=$((worker + 1))
      for f in "$dir"/test-fix-[0-9][0-9]-result.json; do [ ! -f "$f" ] || fixes=$((fixes + 1)); done
    done
    discarded="$(chain_recovery_discarded_calls "$id" all)" || return 1
    worker=$((worker + $(jq length <<< "$discarded")))
    for f in "$WORK_DIR"/recovery/approved/*/results/"$id"/late.json; do [ ! -f "$f" ] || late=$((late + 1)); done
    out="$(jq -c --arg id "$id" --argjson w "$worker" --argjson f "$fixes" --argjson l "$late" \
      '.[$id] = {worker_attempts:$w, test_fix_attempts:$f, late_repairs:$l}' <<< "$out")" || return 1
  done
  printf '%s\n' "$out"
}

chain_recovery_generation_digest() { # generation ID; every record that a successor stands on
  local dir="$WORK_DIR/recovery/approved/$1" list f
  list="$(cd "$dir" && { printf '%s\n' plan.json seal.json approval.receipt started; [ ! -d results ] || find results ! -type d; } | LC_ALL=C sort)" || return 1
  (set -o pipefail
    while IFS= read -r f; do
      [ -f "$dir/$f" ] && [ ! -L "$dir/$f" ] || exit 1
      printf '%s\0%s\0' "$f" "$(sha256_stdin < "$dir/$f")" || exit 1
    done <<< "$list" | sha256_stdin)
}

# Work that must be settled under its own protocol before a generation is replaced.
chain_recovery_replan_hold() { # prints the blocked object, or returns 1 when nothing is open
  local dir f unit
  ! chain_recovery_blocked_by_open_work || return 0
  for f in "${CONTRACT_CHANGE_TXN:-}" "${CONTRACT_CHANGE_HOLD_TXN:-}" "${CONTRACT_CHANGE_RESTORE_TXN:-}"; do
    [ -z "$f" ] || [ ! -e "$f" ] || { chain_recovery_blocked CONTRACT_CHANGE_INTERRUPTED '' '' "$f"; return 0; }
  done
  dir="$(chain_recovery_result_dir)/results"
  for f in "$dir"/*/retirement.started "$dir"/*/late-dispatch "$dir"/*/late-unretiring; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    case "${f##*/}" in
      retirement.started) [ ! -e "${f%/*}/attempt.ready" ] || continue;;
      late-dispatch) [ ! -e "${f%/*}/late.ready" ] || continue;;
    esac
    unit="${f%/*}"
    chain_recovery_blocked RETIREMENT_UNFINISHED "${unit##*/}" '' "$f"; return 0
  done
  for f in "$dir"/*/revalidate-running "$dir"/*/*/revalidate-running; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    [ ! -e "${f%/*}/revalidate-observed-fail.json" ] && [ ! -e "${f%/*}/revalidate-failed.json" ] || continue
    unit="${f#"$dir"/}"
    chain_recovery_blocked UNRECORDED_TEST_OUTCOME "${unit%%/*}" '' "$f"; return 0
  done
  return 1
}

# ---------- Obligations of released generations ----------
# A release leaves one immutable record; an obligation is one of its units. Only a
# finished generation that bound the release and checked the unit again closes it.
# Release metadata is a projection of the approved release, not fresh authority.
# Validate that projection even after the active pointer has been removed.
chain_recovery_release_record() { # released generation → exact obligation record
  local id="$1" base="$WORK_DIR/recovery" dir="$WORK_DIR/recovery/approved/$1" next plan expected file
  file="$base/obligations/$id.json"
  [ ! -L "$base/obligations" ] && [ -f "$file" ] && [ ! -L "$file" ] &&
    [ -f "$dir/superseded.json" ] && [ ! -L "$dir/superseded.json" ] &&
    [ -f "$dir/released" ] && [ ! -L "$dir/released" ] || return 1
  jq -es --arg id "$id" 'length==1 and (.[0] | .version==1 and .approval_id==$id)' "$dir/released" >/dev/null || return 1
  next="$(jq -esr 'select(length==1) | .[0] | select(.version==1 and .kind=="release") | .successor | strings' "$dir/superseded.json")" &&
    plan="$(chain_recovery_bound_plan "$next")" || return 1
  expected="$(jq -ce --arg id "$id" 'select(.version==2 and .kind=="release" and .predecessor.id==$id and
      (.obligations | length)==1 and .obligations[0].released==$id) |
    {version:1,released_from:.predecessor.id,units:.obligations[0].units,carried}' <<< "$plan")" &&
    jq -es --argjson expected "$expected" 'length==1 and .[0]==$expected' "$file" >/dev/null || return 1
  printf '%s\n' "$expected"
}

# A closure can claim only the released units bound in its approved plan and
# actually checked there. Markers alone cannot expand that approved scope.
chain_recovery_closure_units() { # closing generation, released generation → checked unit IDs
  local by="$1" released="$2" dir="$WORK_DIR/recovery/approved/$1" plan unit rec units='[]' action
  plan="$(chain_recovery_bound_plan "$by")" || return 1
  while IFS= read -r unit; do
    [ -n "$unit" ] || continue
    action="$(jq -er --arg u "$unit" '.units[] | select(.id==$u) | .action' <<< "$plan")" || return 1
    [ "$action" != preserve ] || continue
    if [ -f "$dir/results/$unit/attempt.ready" ] && [ ! -L "$dir/results/$unit/attempt.ready" ] &&
       cmp -s "$dir/results/$unit/attempt.ready" <(printf '%s\n' "$by"); then
      units="$(jq -c --arg u "$unit" '.+[$u]' <<< "$units")" || return 1
    else
      rec="$dir/results/$unit/revalidate.json"
      [ -e "$rec" ] || [ -L "$rec" ] || continue
      chain_recovery_receipt_integrity "$unit" "$rec" '' "$by" || return 1
      units="$(jq -c --arg u "$unit" '.+[$u]' <<< "$units")" || return 1
    fi
  done < <(jq -r --arg r "$released" '(.obligations // [])[] | select(.released==$r) | .units[]' <<< "$plan")
  printf '%s\n' "$units"
}

chain_recovery_open_obligations() { # → [{released, units}] still open for current units; 1 unreadable
  local dir="$WORK_DIR/recovery/obligations" f id closer closed closing by ids records='' out='[]' record expected
  [ ! -L "$dir" ] && { [ ! -e "$dir" ] || [ -d "$dir" ]; } &&
    [ ! -L "$WORK_DIR/recovery/approved" ] &&
    { [ ! -e "$WORK_DIR/recovery/approved" ] || [ -d "$WORK_DIR/recovery/approved" ]; } &&
    ids="$(unit_ids | jq -Rsc 'split("\n") | map(select(. != ""))')" || return 1
  # Discover both sides: deleting a projection (even its directory) is not release.
  for f in "$dir"/*.json "$WORK_DIR"/recovery/approved/*/superseded.json "$WORK_DIR"/recovery/approved/*/released; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    [ -f "$f" ] && [ ! -L "$f" ] || return 1
    if [ "${f##*/}" = released ]; then
      id="${f%/*}"; id="${id##*/}"
    elif [ "${f##*/}" = superseded.json ]; then
      jq -e '.kind=="release"' "$f" >/dev/null || continue
      id="${f%/*}"; id="${id##*/}"
    else id="${f##*/}"; id="${id%.json}"; fi
    [[ "$id" =~ ^[0-9a-f]{64}$ ]] || continue
    grep -qxF -- "$id" <<< "$records" || records="$records$id"$'\n'
  done
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    record="$(chain_recovery_release_record "$id")" || return 1
    closed='[]'
    for closer in "$dir/$id".closed-*.json; do
      [ -e "$closer" ] || [ -L "$closer" ] || continue
      [ -f "$closer" ] && [ ! -L "$closer" ] || return 1
      by="${closer##*.closed-}"; by="${by%.json}"
      closing="$(jq -ces --arg r "$id" --arg by "$by" 'select(length == 1) | .[0] | select(.version == 1 and .released == $r and .closed_by == $by) | .units | arrays' "$closer")" || return 1
      # Interrupted finishing does not close anything. A finished marker must
      # belong to that generation, and its closure must match its checked scope.
      f="$WORK_DIR/recovery/approved/$by/finished"
      [ -e "$f" ] || [ -L "$f" ] || continue
      [ -f "$f" ] && [ ! -L "$f" ] && jq -es --arg by "$by" 'length==1 and (.[0] | .version==1 and .approval_id==$by)' "$f" >/dev/null &&
        expected="$(chain_recovery_closure_units "$by" "$id")" && [ "$closing" = "$expected" ] || return 1
      closed="$(jq -c --argjson more "$closing" '. + $more' <<< "$closed")" || return 1
    done
    out="$(jq -c --arg r "$id" --argjson ids "$ids" --argjson closed "$closed" --argjson out "$out" '
      (.units - $closed) as $open | ($ids - ($ids - $open)) as $open |
      $out + (if $open == [] then [] else [{released:$r,units:$open}] end)' <<< "$record")" || return 1
  done <<< "$records"
  printf '%s\n' "$out"
}

chain_recovery_unit_obligated() { # unit; records that cannot be read keep the obligation
  local open
  open="$(chain_recovery_open_obligations)" || return 0
  jq -e --arg u "$1" 'any(.[]; .units | index($u) != null)' <<< "$open" >/dev/null
}

chain_recovery_close_obligations() { # before the finishing generation is marked finished
  local dir="$WORK_DIR/recovery/obligations" released units unit tmp record file
  while IFS= read -r released; do
    [ -n "$released" ] || continue
    units="$(chain_recovery_closure_units "$CHAIN_RECOVERY_ID" "$released")" || return 1
    record="$(jq -nc --arg r "$released" --arg by "$CHAIN_RECOVERY_ID" --argjson units "$units" '{version:1, released:$r, closed_by:$by, units:$units}')" || return 1
    file="$dir/$released.closed-$CHAIN_RECOVERY_ID.json"
    chain_recovery_write_once "$file" "$record" || return 1
  done < <(jq -r '(.obligations // [])[].released' <<< "$CHAIN_RECOVERY_PLAN")
}

chain_recovery_write_once() { # file, content; an existing record must be the same one
  local tmp
  [ ! -L "$1" ] || return 1
  if [ ! -e "$1" ]; then
    tmp="$(mktemp "$1.XXXXXX")" && printf '%s\n' "$2" > "$tmp" && ln "$tmp" "$1" && rm -f -- "$tmp" || return 1
  fi
  [ -f "$1" ] && cmp -s "$1" <(printf '%s\n' "$2")
}

# '' plans from the ordinary state. successor and release plan from the active generation.
chain_recovery_build_plan() { # ''|successor|release
  local kind="$1" id ids tree idx binding feature repo head mode evidence affected=0 later=0 blocked='' ud
  local units='[]' prior_done ignored paths text_sha marker valid reason verdict file obligations predecessor="" carried digest
  if ! { [ -f "$UNITS_MANIFEST_LOCK" ] && [ -f "$FEATURE_SCOPE_LOCK" ] && ids="$(unit_ids)" && [ -n "$ids" ]; }; then
    chain_recovery_blocked STATE_UNREADABLE '' '' "$UNITS_MANIFEST_LOCK" "$FEATURE_SCOPE_LOCK"; return 1
  fi
  feature="${CONTRACT_FEATURE_ID:-${FEATURE_ID:-}}"
  if ! { repo="$(pwd -P)" && head="$(git rev-parse --verify HEAD)" && [ -n "$feature" ] &&
      binding="$(chain_recovery_contract_binding)" &&
      tree="$(chain_recovery_live_tree chain-recovery-plan)" && idx="$(compute_index_fingerprint)"; }; then
    chain_recovery_blocked STATE_UNREADABLE '' ''; return 1
  fi
  obligations="$(chain_recovery_open_obligations)" || { chain_recovery_blocked STATE_UNREADABLE '' '' "$WORK_DIR/recovery/obligations"; return 1; }
  if [ -n "$kind" ]; then
    predecessor="$CHAIN_RECOVERY_ID"
  elif [ "$obligations" != '[]' ]; then
    kind=successor
    predecessor="$(chain_recovery_newest $(jq -r --arg d "$WORK_DIR/recovery/obligations" '.[] | "\($d)/\(.released).json"' <<< "$obligations"))" ||
      { chain_recovery_blocked STATE_UNREADABLE '' '' "$WORK_DIR/recovery/obligations"; return 1; }
    predecessor="${predecessor##*/}"; predecessor="${predecessor%.json}"
  fi
  for id in $ids; do
    [[ "$id" =~ ^[0-9]+-[a-z0-9][a-z0-9-]*$ ]] || { chain_recovery_blocked STATE_UNREADABLE '' '' "$UNITS_MANIFEST_LOCK"; return 1; }
    evidence=''; prior_done=''; text_sha=''; reason=''; verdict=''; ud="$WORK_DIR/units/$id"
    if [ -n "${CHAIN_RECOVERY_PLAN:-}" ] &&
       file="$(chain_recovery_newest "$(chain_recovery_result_dir)/results/$id"/verdict.json "$(chain_recovery_result_dir)/results/$id"/*/verdict.json)" &&
       [ "$(chain_recovery_newest "$file" "$ud/done.json")" = "$file" ]; then
      read -r verdict reason < <(jq -r '"\(.verdict) \(.reason)"' "$file") || { chain_recovery_blocked STATE_UNREADABLE "$id" '' "$file"; return 1; }
      [ "$verdict" = REPLAN_REQUIRED ] || reason=''
    fi
    if [ -f "$WORK_DIR/units/$id/done.json" ]; then
      evidence="$(chain_recovery_done_evidence "$id")" && prior_done="$(sha256_stdin < "$ud/done.json")" ||
        { chain_recovery_blocked COMPLETION_EVIDENCE_INVALID "$id" '' "$ud/done.json"; return 1; }
      valid=0
      if ( CHAIN_RECOVERY_PLAN=""; unit_done_valid "$id" record ); then valid=1; fi
      if [ "$verdict" = REPLAN_REQUIRED ]; then
        mode=rerun; affected=1
      elif [ "$valid" = 1 ]; then
        mode=revalidate
        if [ "$affected" = 1 ]; then later=1; reason=EARLIER_UNIT_CHANGES
        elif jq -e --arg u "$id" 'any(.[]; .units | index($u) != null)' <<< "$obligations" >/dev/null; then reason=RELEASE_OBLIGATION
        elif ! unit_handoff_checkpoint_valid "$id"; then
          reason=HANDOFF_EVIDENCE_CHANGED
          if ! unit_handoff_revalidation_eligible "$id"; then mode=rerun; affected=1; reason=HANDOFF_IMPLEMENTATION_REQUIRED; fi
        elif [ -n "${CHAIN_RECOVERY_PLAN:-}" ] && ! unit_done_valid "$id"; then reason=COMPLETION_NOT_ADMISSIBLE
        else mode=preserve; reason=COMPLETION_CURRENT; fi
      else
        reason=COMPLETION_INVALID
        [ "$affected" = 0 ] || later=1
        mode=rerun; affected=1
        marker="$WORK_DIR/units/$id/reverify.json"
        if [ -f "$marker" ] && [ ! -L "$marker" ] && [ ! -f "$WORK_DIR/units/$id/worker-rerun-owed.json" ]; then
          text_sha="$(sha256_stdin < "$marker")" || { chain_recovery_blocked STATE_UNREADABLE "$id" '' "$marker"; return 1; }
        fi
      fi
    elif [ -e "$WORK_DIR/units/$id/done.json" ] || [ -L "$WORK_DIR/units/$id/done.json" ]; then
      chain_recovery_blocked COMPLETION_EVIDENCE_INVALID "$id" '' "$ud/done.json"; return 1
    elif [ -f "$WORK_DIR/units/$id/before.tree" ]; then
      # A known partial attempt is carried forward in the worktree. Do not
      # consume its previous result as a new contract's implementation.
      # Whether anything has to be recovered is known only after the last unit.
      if ! evidence="$(chain_recovery_wip_evidence "$id")"; then
        blocked="${blocked:-$evidence}"
      elif [ -f "$ud/worker-before.tree" ] && [ ! -f "$ud/worker-after.tree" ] && [ "$(cat "$ud/worker-before.tree")" != "$tree" ]; then
        blocked="${blocked:-$(chain_recovery_blocked WORKTREE_CHANGED "$id" worker "$ud/worker-before.tree")}"
      fi
      mode=resume; affected=1; reason="${reason:-ATTEMPT_INCOMPLETE}"
    elif [ -n "$kind" ]; then
      chain_recovery_attempt_absent "$id" || { chain_recovery_blocked STATE_UNREADABLE "$id" '' "$ud"; return 1; }
      mode=resume; affected=1; reason="${reason:-NOT_STARTED}"
    else
      mode=continue; affected=1
    fi
    if [ "$kind" = release ]; then mode=preserve; text_sha=''; reason=RELEASED_FOR_CONTRACT_CHANGE; fi
    units="$(jq -c --arg id "$id" --arg mode "$mode" --arg evidence "$evidence" --arg done "$prior_done" --arg text_sha "$text_sha" --arg kind "$kind" --arg why "$reason" \
      '. + [(if $kind == "" then {} else {reason:$why} end) + {id:$id, action:$mode, prior_evidence:(if $evidence == "" then null else $evidence end), prior_done:(if $done == "" then null else $done end), text_approval:(if $text_sha == "" then null else $text_sha end)}]' <<< "$units")" || { chain_recovery_blocked STATE_UNREADABLE "$id" '' "$ud"; return 1; }
  done
  [ -n "$kind" ] || { [ "$affected" = 1 ] && [ "$later" = 1 ]; } || return 2
  if [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then ! chain_recovery_replan_hold || return 1
  else ! chain_recovery_blocked_by_open_work || return 1; fi
  [ -z "$blocked" ] || { printf '%s\n' "$blocked"; return 1; }
  paths="$(chain_recovery_ignored_paths)" && ignored="$(chain_recovery_ignored_manifest "$paths")" ||
    { chain_recovery_blocked STATE_UNREADABLE '' '' "$UNITS_MANIFEST_LOCK"; return 1; }
  [ "$tree" = "$(chain_recovery_live_tree chain-recovery-plan)" ] || { chain_recovery_blocked WORKTREE_CHANGED '' ''; return 1; }
  [ "$binding" = "$(chain_recovery_contract_binding)" ] && [ "$idx" = "$(compute_index_fingerprint)" ] ||
    { chain_recovery_blocked STATE_UNREADABLE '' '' "$CONTRACT_FILE" "$CONTRACT_STATE"; return 1; }
  if [ -n "$kind" ]; then
    carried="$(chain_recovery_carried $ids)" && digest="$(chain_recovery_generation_digest "$predecessor")" ||
      { chain_recovery_blocked STATE_UNREADABLE '' '' "$WORK_DIR/recovery/approved/$predecessor"; return 1; }
  fi
  jq -ncS --arg feature "$feature" --arg repo "$repo" --arg head "$head" \
    --arg tree "$tree" --arg idx "$idx" --arg binding "$binding" --argjson units "$units" --argjson ignored "$ignored" \
    --arg kind "$kind" --arg pred "$predecessor" --arg digest "${digest:-}" --argjson carried "${carried:-null}" --argjson obligations "$obligations" --argjson turns "$((1 + ${MAX_TEST_RETRIES:-0}))" \
    '{version:1, feature:$feature, worktree:$repo, head:$head, tree:$tree, index:$idx, contract_binding:$binding, units:$units,
      ignored_inputs:$ignored, ignored_coverage:"literal-test-inputs-only", final_repair_limit:1}
     | if $kind == "" then . else . + {version:2, kind:$kind, predecessor:{id:$pred, records_sha256:$digest}, carried:$carried,
         # The authority each action has in a version 1 plan, less the one repair that is counted across generations.
         grants:($units | map({key:.id, value:(if .action == "preserve" then {worker_calls:0, final_repair:0}
           else {worker_calls:$turns, final_repair:(if $carried[.id].late_repairs == 0 then 1 else 0 end)} end)}) | from_entries),
         obligations:(if $kind == "release" then [{released:$pred, units:($units | map(select(.prior_done != null) | .id))}] else $obligations end)} end'
}
