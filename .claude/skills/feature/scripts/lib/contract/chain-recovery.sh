#!/usr/bin/env bash
# Non-destructive unit recovery core. Sourced by the runner; no work at source time.

# Identity of the authority inputs that cannot change underneath a recovery. The
# worker's output and implementation context are deliberately not part of this
# identity: they change as each approved unit is completed.
chain_recovery_contract_binding() {
  local path digest
  (set -o pipefail; {
    # Path-independent policy strings are pinned with the actual inputs but
    # never copied to the plan as raw commands.
    printf '%s\0' "${UNIT_CHECK_CMD:-}" "${TARGETED_TEST_UNSET_ENV:-}" "${TARGETED_TEST_TIMEOUT_SEC:-}" \
      "${UNIT_CHECK_POLICY_PATHS:-}" "${TEST_CMD:-}" "${LINT_CMD:-}"
    for path in "$CONTRACT_FILE" "$CONTRACT_STATE" "$DECISIONS_JOURNAL" "$CONTRACT_REQUEST_TXT" \
                "$UNITS_MANIFEST_LOCK" "$FEATURE_SCOPE_LOCK"; do
      [ ! -L "$path" ] || return 1
      if [ -f "$path" ]; then
        digest="$(sha256_stdin < "$path")" || return 1
        printf '%s\0' "$digest"
      elif [ ! -e "$path" ]; then
        printf 'missing\0'
      else
        return 1
      fi
    done
  } | sha256_stdin)
}

chain_recovery_done_evidence() { # unit ID
  local dir="$WORK_DIR/units/$1" path digest
  [ -f "$dir/done.json" ] && [ ! -L "$dir" ] || return 1
  (set -o pipefail; {
    for path in done.json done-tree.json before.tree worker-result.json context-updates.json worker-rerun-owed.json scope.json; do
      if [ "$path" = worker-rerun-owed.json ] && [ "${2:-}" = before-text-check ]; then
        printf 'missing\0'; continue
      fi
      [ ! -L "$dir/$path" ] || return 1
      if [ -f "$dir/$path" ]; then
        digest="$(sha256_stdin < "$dir/$path")" || return 1
        printf '%s\0' "$digest"
      elif [ ! -e "$dir/$path" ]; then
        printf 'missing\0'
      else
        return 1
      fi
    done
  } | sha256_stdin)
}

# Discover directly declared paths and literal file tokens in named test
# scripts. This is a bounded read, not execution or dependency inference.
chain_recovery_ignored_paths() {
  local manifest="$UNITS_MANIFEST_LOCK" candidates p size rc
  candidates="$(jq -r --arg unit "${1:-}" '
    .units[] | select($unit=="" or .id==$unit) | (.targeted_test.argv // [])[], (.scope.files // [])[]' "$manifest")" || return 1
  (set -o pipefail
    {
      printf '%s\n' "$candidates"
      printf '%s\n' "${UNIT_CHECK_POLICY_PATHS:-}" | tr ' ' '\n'
      while IFS= read -r p; do
        p="${p#./}"
        [[ "${p##*/}" == *.* ]] || continue
        case "${p##*.}" in sh|bash|py|js|mjs|cjs|ts) ;; *) continue;; esac
        [ -f "$p" ] && [ ! -L "$p" ] && [ "$(reference_path_inside "$p")" = "$p" ] || continue
        size="$(wc -c < "$p")" || exit 1
        [ "$size" -le 65536 ] || continue
        # Only recognize literal operands at known read sites. In particular
        # do not infer inputs from argv of printf/tee or from destinations of
        # shell output redirections. The script is never evaluated.
        jq -Rr '
          def literals: scan("\"[^\"]*\"|\u0027[^\u0027]*\u0027|[\\p{L}\\p{N}_./-]+")
            | if startswith("\"") or startswith("\u0027") then .[1:-1] else . end
            | select(explode | all(.[]; . >= 32 and . != 127 and . != 36 and . != 96));
          def quoted: "\"[^\"]*\"|\u0027[^\u0027]*\u0027";
          def input: "[0-9]*<(?![<&])[ \\t]*(?:" + quoted + "|[^ \\t<>|;&\u0027\"]+)";
          def output: "(?:[0-9]*>&[0-9-]+|(?:[0-9]*>>?\\|?|&>>?)[ \\t]*(?:" + quoted + "|[^ \\t<>|;&\u0027\"]+))";
          def commands: scan("(?:" + quoted + "|" + output + "|[^\u0027\"|;&])+");
          def sites: scan("(?:" + quoted + "|" + output + "|" + input + "|[^\u0027\"<>|;& \\t]+)");
          commands
          | sub("^\\s*(?:(?:if|elif|then|!|exec)[ \\t]+)*"; "") as $line
          | ($line | sub("^(?:[A-Za-z_][A-Za-z0-9_]*=(?:" + quoted + "|[^ \\t]+)?[ \\t]+)*"; "")
             | select(test("^(grep|egrep|fgrep|cat|cmp|diff|cut|head|tail|wc|sort|uniq|sha256sum|shasum|jq|test|\\[)[ \\t]"))
             | sites | select(test("^" + output + "$") | not) | literals),
            ($line | sites | select(test("^" + input + "$")) | sub("^[0-9]*<[ \\t]*"; "") | literals)' < "$p" || exit 1
      done <<< "$candidates"
    } | LC_ALL=C sort -u | while IFS= read -r p; do
      p="${p#./}"
      case "$p" in ''|/*|-*|..|../*|*/../*|*/..) continue;; esac
      [[ "$p" != *[[:cntrl:]]* ]] || exit 1
      rc=0; git check-ignore -q -- "$p" 2>/dev/null || rc=$?
      [ "$rc" -ne 1 ] || continue
      [ "$rc" -eq 0 ] || exit 1
      if [ ! -e "$p" ] && [ ! -L "$p" ]; then
        # Record absence too: creation of a relevant ignored file is drift.
        case "$p" in */) continue;; esac
        printf '%s\n' "$p"
        continue
      fi
      # Plain files are copied exactly. Refuse ignored directories or aliases
      # at an actually named existing input, not unknown sibling caches.
      if [ -d "$p" ] && [ ! -L "$p" ]; then
        if grep -Fxq -- "$p" <<< "$candidates" || grep -Fxq -- "./$p" <<< "$candidates"; then
          printf '복구 보존 대상인 ignored 디렉터리는 명시 파일로 좁혀야 합니다: %s\n' "$p" >&2
          exit 1
        fi
        continue
      fi
      if ! [ -f "$p" ] || [ -L "$p" ] || ! [ "$(reference_path_inside "$p")" = "$p" ]; then
        printf '복구 보존 대상인 ignored 입력을 안전하게 고정할 수 없습니다: %s\n' "$p" >&2
        exit 1
      fi
      printf '%s\n' "$p"
    done | LC_ALL=C sort -u
  )
}

chain_recovery_ignored_manifest() { # newline-delimited validated file list
  local p mode sha
  (set -o pipefail
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      case "$p" in ''|/*|-*|..|../*|*/../*|*/..) exit 1;; esac
      [[ "$p" != *[[:cntrl:]]* ]] || exit 1
      if [ ! -e "$p" ] && [ ! -L "$p" ]; then
        jq -nc --arg p "$p" '{path:$p,absent:true}' || exit 1
        continue
      fi
      [ -f "$p" ] && [ ! -L "$p" ] && [ "$(reference_path_inside "$p")" = "$p" ] || exit 1
      mode="$(stat -c %a -- "$p" 2>/dev/null || stat -f %Lp -- "$p" 2>/dev/null)" || exit 1
      sha="$(sha256_stdin < "$p")" || exit 1
      jq -nc --arg p "$p" --arg m "$mode" --arg sha "$sha" '{path:$p,mode:$m,sha256:$sha}' || exit 1
    done <<< "$1" | jq -csS '.'
  )
}

# Re-scan the current scripts, not just the plan allowlist. An authorized
# worker can add a new literal dependency without changing the contract argv.
chain_recovery_live_ignored_manifest() {
  local paths
  paths="$(chain_recovery_ignored_paths "${1:-}")" || return 1
  chain_recovery_ignored_manifest "$paths"
}

chain_recovery_live_ignored_sha() {
  local manifest
  manifest="$(chain_recovery_live_ignored_manifest "${1:-}")" || return 1
  printf '%s' "$manifest" | sha256_stdin
}

chain_recovery_check_ignored_copy() { # preservation directory, canonical plan
  local expected actual
  expected="$(jq -ceS '.ignored_inputs // []' <<< "$2")" || return 1
  [ "$expected" != '[]' ] || return 0
  [ -d "$1/ignored-inputs" ] && [ ! -L "$1/ignored-inputs" ] || return 1
  actual="$(cd "$1/ignored-inputs" && chain_recovery_ignored_manifest "$(jq -r '.[].path' <<< "$expected")")" || return 1
  [ "$expected" = "$actual" ]
}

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
  local id dir f worker fixes late out='{}'
  for id in "$@"; do
    worker=0 fixes=0 late=0
    for dir in "$WORK_DIR/units/$id" "$WORK_DIR"/recovery/approved/*/results/"$id"/retired "$WORK_DIR"/recovery/approved/*/results/"$id"/late-retired; do
      [ ! -f "$dir/worker-result.json" ] || worker=$((worker + 1))
      for f in "$dir"/test-fix-[0-9][0-9]-result.json; do [ ! -f "$f" ] || fixes=$((fixes + 1)); done
    done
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

# A plan that resumes a unit without any attempt binds that absence.
chain_recovery_attempt_absent() { # unit
  local f ud="$WORK_DIR/units/$1"
  [ ! -L "$ud" ] || return 1
  for f in "$ud"/before.tree "$ud"/done.json "$ud"/done-tree.json "$ud"/worker-before.tree "$ud"/worker-after.tree "$ud"/worker-result.json \
      "$ud"/test-fix-*-before.tree "$ud"/test-fix-*-after.tree "$ud"/test-fix-*-result.json; do
    [ ! -e "$f" ] && [ ! -L "$f" ] || return 1
  done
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
chain_recovery_open_obligations() { # → [{released, units}] still open for current units; 1 unreadable
  local dir="$WORK_DIR/recovery/obligations" f id closer closed closing by ids out='[]'
  [ -e "$dir" ] || [ -L "$dir" ] || { printf '[]\n'; return 0; }
  [ -d "$dir" ] && [ ! -L "$dir" ] && ids="$(unit_ids | jq -Rsc 'split("\n") | map(select(. != ""))')" || return 1
  for f in "$dir"/*.json; do
    id="${f##*/}"; id="${id%.json}"
    [[ "$id" =~ ^[0-9a-f]{64}$ ]] || continue
    [ -f "$f" ] && [ ! -L "$f" ] || return 1
    closed='[]'
    for closer in "$dir/$id".closed-*.json; do
      [ -f "$closer" ] && [ ! -L "$closer" ] || continue
      by="${closer##*.closed-}"; by="${by%.json}"
      closing="$(jq -ces --arg r "$id" --arg by "$by" 'select(length == 1) | .[0] | select(.version == 1 and .released == $r and .closed_by == $by) | .units | arrays' "$closer")" || return 1
      # A closure counts once its generation finished; before that its checks can still be repeated.
      [ ! -f "$WORK_DIR/recovery/approved/$by/finished" ] || closed="$(jq -c --argjson more "$closing" '. + $more' <<< "$closed")" || return 1
    done
    out="$(jq -ces --arg r "$id" --argjson ids "$ids" --argjson closed "$closed" --argjson out "$out" '
      select(length == 1) | .[0] | select(.version == 1 and .released_from == $r) | (.units - $closed) as $open | ($ids - ($ids - $open)) as $open
      | $out + (if $open == [] then [] else [{released:$r, units:$open}] end)' "$f")" || return 1
  done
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
    units='[]'
    while IFS= read -r unit; do
      if chain_recovery_attempt_phase "$unit" attempt.ready || [ -f "$(chain_recovery_result_dir)/results/$unit/revalidate.json" ]; then
        units="$(jq -c --arg u "$unit" '. + [$u]' <<< "$units")" || return 1
      fi
    done < <(jq -r --arg r "$released" '.obligations[] | select(.released == $r) | .units[]' <<< "$CHAIN_RECOVERY_PLAN")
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

# Write the recovery checkpoint only after independently proving that the pack
# can be indexed and that the tree and staged entries are readable from it.
# There is no automatic restore of the user's worktree or index.
# Scope object validation to the sealed bare repository, never the user index.
chain_recovery_bare_git() { # bare repository, git argv...
  local bare="$1"
  shift
  env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git --git-dir="$bare" "$@"
}

chain_recovery_save_pack() { # destination directory, exact planned tree
  local dest="$1" tree="$2" index oid modes fmt
  index="$(git rev-parse --path-format=absolute --git-path index)" || return 1
  [ -f "$index" ] && [ ! -L "$index" ] || return 1
  [ -z "$(git rev-parse --shared-index-path)" ] || return 1
  fmt="$(git rev-parse --show-object-format)" || return 1
  cp -p "$index" "$dest/index" || return 1
  (
    set -e -o pipefail
    git init --quiet --bare --object-format="$fmt" "$dest/repo" || exit 1
    export GIT_OPTIONAL_LOCKS=0
    # Index object roots can include staged blobs different from the visible
    # working files. Gitlinks name commits held in the submodule, not this pack.
    {
      printf '%s\n' "$tree"
      GIT_INDEX_FILE="$dest/index" git ls-files --stage -z |
        while IFS= read -r -d '' modes; do
          modes="${modes%%$'\t'*}"
          [ "${modes%% *}" != 160000 ] || continue
          oid="${modes#* }"
          printf '%s\n' "${oid%% *}"
        done
    } > "$dest/object-roots" || exit 1
    git pack-objects --revs --stdout < "$dest/object-roots" | chain_recovery_bare_git "$dest/repo" index-pack --stdin --strict >/dev/null || exit 1
    while IFS= read -r oid; do chain_recovery_bare_git "$dest/repo" cat-file -e "$oid" || exit 1; done < "$dest/object-roots"
    chain_recovery_bare_git "$dest/repo" cat-file -e "$tree^{tree}" || exit 1
    chain_recovery_bare_git "$dest/repo" fsck --no-reflogs --no-dangling --no-progress --full --no-cache "$tree" >/dev/null 2>&1
  )
}

# This writes only recovery artifacts. The caller must already hold the runner
# lock, validate the explicit approval, and reject conflicting native requests.
# Sealing the manifest is the first durable effect; a half-written backup has
# no resume authority. Retrying a seal must never recopy over historical data.
chain_recovery_seal() { # exact approved canonical plan, 64-digit approval ID, [kind when it succeeds the active generation]
  local approved="$1" id="$2" kind="${3:-}" base="$WORK_DIR/recovery" fresh sealed existing
  [[ "$id" =~ ^[0-9a-f]{64}$ ]] || return 1
  [ "$id" = "$(printf '%s\n' "$approved" | sha256_stdin)" ] || return 1
  [ ! -L "$base" ] && [ ! -L "$base/approved" ] || return 1
  if [ -n "$kind" ]; then [ "$(chain_recovery_active_id)" = "$CHAIN_RECOVERY_ID" ] || return 1
  else [ ! -e "$base/active.json" ] && [ ! -L "$base/active.json" ] || return 1; fi
  sealed="$base/approved/$id"
  # An archived/consumed approval cannot create a second recovery.
  [ ! -e "$sealed" ] && [ ! -L "$sealed" ] || return 2
  existing="$(chain_recovery_build_plan "$kind")" && [ "$existing" = "$approved" ] || return 1
  (
    set -e -o pipefail
    umask 077
    mkdir -p "$base/approved" || exit 1
    fresh="$(mktemp -d "$base/preparing.XXXXXX")" || exit 1
    printf '%s\n' "$approved" > "$fresh/plan.json" || exit 1
    local p
    mkdir -p "$fresh/ignored-inputs" || exit 1
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      [ -f "$p" ] && [ ! -L "$p" ] && [ "$(reference_path_inside "$p")" = "$p" ] || exit 1
      mkdir -p "$fresh/ignored-inputs/$(dirname -- "$p")" || exit 1
      cp -p -- "$p" "$fresh/ignored-inputs/$p" || exit 1
    done < <(jq -r '.ignored_inputs[] | select(.absent != true) | .path' <<< "$approved")
    chain_recovery_check_ignored_copy "$fresh" "$approved" || exit 1
    chain_recovery_save_pack "$fresh" "$(jq -r .tree <<< "$approved")" || exit 1
    # Preserve old result/closure and attempt history; do not copy the real
    # .git directory, model output outside this work area, or other features.
    tar -cf "$fresh/unit-evidence.tar" -C "$WORK_DIR" units || exit 1
    tar -tf "$fresh/unit-evidence.tar" >/dev/null || exit 1
    [ "$(chain_recovery_build_plan "$kind")" = "$approved" ] || exit 1
    jq -nc --arg id "$id" --arg p "$(sha256_stdin < "$fresh/plan.json")" \
      --arg u "$(sha256_stdin < "$fresh/unit-evidence.tar")" \
      --arg i "$(sha256_stdin < "$fresh/index")" --arg r "$(sha256_stdin < "$fresh/object-roots")" \
      '{version:1, approval_id:$id, plan_sha256:$p, prior_evidence_sha256:$u, index_sha256:$i, object_roots_sha256:$r}' > "$fresh/seal.json" || exit 1
    mv "$fresh" "$sealed"
  )
}

# Recheck the sealed bytes and the restoration objects on entry (not on the
# ordinary unit path). A receipt cannot authorize writes without intact evidence.
chain_recovery_check_pack() { # approved directory, exact canonical plan
  local dir="$1" plan="$2" name expected roots tree oid
  [ -d "$dir/repo" ] && [ ! -L "$dir/repo" ] || return 1
  for name in index unit-evidence.tar object-roots; do
    [ -f "$dir/$name" ] && [ ! -L "$dir/$name" ] || return 1
  done
  expected="$(jq -er .index_sha256 "$dir/seal.json")" &&
    [ "$expected" = "$(sha256_stdin < "$dir/index")" ] || return 1
  expected="$(jq -er .prior_evidence_sha256 "$dir/seal.json")" &&
    [ "$expected" = "$(sha256_stdin < "$dir/unit-evidence.tar")" ] || return 1
  roots="$(jq -er .object_roots_sha256 "$dir/seal.json")" &&
    [ "$roots" = "$(sha256_stdin < "$dir/object-roots")" ] || return 1
  tree="$(jq -er '.tree | select(test("^[0-9a-f]{40,64}$"))' <<< "$plan")" || return 1
  (
    while IFS= read -r oid; do
      [[ "$oid" =~ ^[0-9a-f]{40,64}$ ]] && chain_recovery_bare_git "$dir/repo" cat-file -e "$oid" || exit 1
    done < "$dir/object-roots"
    chain_recovery_bare_git "$dir/repo" fsck --no-reflogs --no-dangling --no-progress --full --no-cache "$tree" >/dev/null 2>&1
  )
}

# The active pointer is separate from the old ledger and unit records. It is
# meaningful only with the original approval and the exact sealed plan.
chain_recovery_active_id() {
  local active="$WORK_DIR/recovery/active.json"
  [ ! -L "$WORK_DIR/recovery" ] && [ ! -L "$active" ] && [ -f "$active" ] || return 1
  jq -esr 'select(length == 1) | .[0] | select(keys == ["approval_id","version"] and .version == 1) | .approval_id | select(type == "string" and test("^[0-9a-f]{64}$"))' "$active"
}

chain_recovery_read_active() { # the active plan of version 1 or 2
  local base="$WORK_DIR/recovery" id plan
  id="$(chain_recovery_active_id)" || return 1
  local dir="$base/approved/$id"
  [ ! -L "$base/approved" ] && [ ! -L "$dir" ] && [ ! -L "$dir/plan.json" ] && [ -f "$dir/plan.json" ] || return 1
  plan="$(cat "$dir/plan.json")" || return 1
  [ "$(printf '%s\n' "$plan" | sha256_stdin)" = "$id" ] || return 1
  jq -e '.version == 1 or (.version == 2 and .kind == "successor")' <<< "$plan" >/dev/null || return 1
  [ -f "$dir/seal.json" ] && [ ! -L "$dir/seal.json" ] || return 1
  jq -e --arg id "$id" '.version == 1 and .approval_id == $id and .plan_sha256 == $id' "$dir/seal.json" >/dev/null || return 1
  [ ! -L "$dir/approval.receipt" ] && [ -f "$dir/approval.receipt" ] &&
    cmp -s "$dir/approval.receipt" <(printf '%s\n' "$id") || return 1
  chain_recovery_check_pack "$dir" "$plan" && chain_recovery_check_ignored_copy "$dir" "$plan" || return 1
  printf '%s\n' "$plan"
}

chain_recovery_activate() { # exact plan; separately supplied single-use approval file
  local plan="$1" approval="$2" id base="$WORK_DIR/recovery" dir current
  id="$(printf '%s\n' "$plan" | sha256_stdin)" || return 1
  dir="$base/approved/$id"
  [ -f "$approval" ] && [ ! -L "$approval" ] || return 2
  # No token from a different plan, multi-line approval, or approvals stored
  # under paths supplied by the plan itself.
  [ "$(cat "$approval")" = "$id" ] && [ "$(wc -c < "$approval" | tr -d '[:space:]')" = 65 ] || return 2
  current="$(chain_recovery_plan)" && [ "$current" = "$plan" ] || return 1
  if [ ! -e "$dir" ]; then
    chain_recovery_seal "$plan" "$id" || return 1
  else
    # Sealing can have finished immediately before interruption. Reactivate
    # only the same pending approval, never a cancelled or completed run.
    [ ! -e "$dir/started" ] && [ ! -e "$dir/finished" ] || return 2
    [ ! -L "$dir" ] && [ ! -L "$dir/plan.json" ] && cmp -s "$dir/plan.json" <(printf '%s\n' "$plan") || return 1
    [ ! -L "$dir/seal.json" ] && jq -e --arg id "$id" '.version == 1 and .approval_id == $id and .plan_sha256 == $id' "$dir/seal.json" >/dev/null || return 1
  fi
  [ ! -e "$base/active.json" ] && [ ! -L "$base/active.json" ] || return 2
  chain_recovery_check_pack "$dir" "$plan" || return 1
  (
    set -e -o pipefail
    umask 077
    local tmp
    # Persist the exact proof before publishing an active pointer. A crash in
    # between leaves no authority-bearing pointer and the original token remains.
    if [ ! -e "$dir/approval.receipt" ]; then
      tmp="$(mktemp "$dir/approval.XXXXXX")" || exit 1
      cp "$approval" "$tmp" || exit 1
      cmp -s "$tmp" <(printf '%s\n' "$id") || exit 1
      ln "$tmp" "$dir/approval.receipt" || exit 1
      rm -f "$tmp"
    fi
    [ ! -L "$dir/approval.receipt" ] && cmp -s "$dir/approval.receipt" <(printf '%s\n' "$id") || exit 1
    tmp="$(mktemp "$base/active.XXXXXX")" || exit 1
    jq -nc --arg id "$id" '{version:1, approval_id:$id}' > "$tmp" || exit 1
    # link is exclusive: never replace a different active transaction.
    ln "$tmp" "$base/active.json" || exit 1
    mv "$tmp" "$dir/started" || exit 1
    # Once active exists this exact approval can no longer start again, even
    # if its receipt fails to move. Do not give any other token an effect.
    if [ "$(cat "$approval")" = "$id" ]; then mv "$approval" "$dir/consumed.token"; fi
  )
}

# ---------- Supersession ----------
# recovery/supersede/<successor id>/ holds the approved plan, the approval and the
# journal. Each step can be repeated; the pointer moves by one rename, so exactly one
# generation is active until a release takes the pointer away together with its obligations.
chain_recovery_supersede_open() { # → successor ID of the incomplete journal; 1 none, 2 a journal that cannot be read
  local file id
  for file in "$WORK_DIR"/recovery/supersede/*/journal.json; do
    [ -e "$file" ] || [ -L "$file" ] || continue
    id="${file%/*}"; id="${id##*/}"
    [ -f "$file" ] && [ ! -L "$file" ] && [ ! -L "${file%/*}" ] &&
      jq -es --arg id "$id" 'length == 1 and (.[0] | .version == 1 and .successor == $id and (.steps | type == "array"))' "$file" >/dev/null || return 2
    if ! jq -e '.steps | index("TOKEN_CONSUMED") != null' "$file" >/dev/null; then printf '%s\n' "$id"; return 0; fi
  done
  return 1
}

chain_recovery_supersede_step() { # journal directory, completed step
  local tmp
  [ "${FEATURE_CHAIN_RECOVERY_FAULT:-}" != "supersede-before-$2" ] || exit 97
  tmp="$(mktemp "$1/journal.XXXXXX")" && jq -c --arg s "$2" '.steps |= (if index($s) then . else . + [$s] end)' "$1/journal.json" > "$tmp" && mv "$tmp" "$1/journal.json" || return 1
  [ "${FEATURE_CHAIN_RECOVERY_FAULT:-}" != "supersede-$2" ] || exit 97
}

chain_recovery_supersede() { # successor plan, approval file; 0 applied or resumed, 1 refused, 2 held
  local plan="$1" approval="$2" id kind dir open tmp
  id="$(printf '%s\n' "$plan" | sha256_stdin)" && kind="$(jq -er '.kind' <<< "$plan")" || return 1
  dir="$WORK_DIR/recovery/supersede/$id"
  if open="$(chain_recovery_supersede_open)"; then
    [ "$open" = "$id" ] || return 1
    chain_recovery_supersede_resume "$id"; return
  fi
  [ -f "$approval" ] && [ ! -L "$approval" ] && cmp -s "$approval" <(printf '%s\n' "$id") || return 1
  ! chain_recovery_replan_hold >/dev/null || return 2
  [ ! -e "$WORK_DIR/recovery/approved/$id" ] && [ ! -L "$WORK_DIR/recovery/approved/$id" ] && [ ! -L "$WORK_DIR/recovery/supersede" ] && [ ! -L "$dir" ] &&
    [ ! -e "$dir/journal.json" ] && [ "$(chain_recovery_successor_plan "$kind")" = "$plan" ] || return 1
  mkdir -p "$dir" && chain_recovery_write_once "$dir/plan.json" "$plan" && chain_recovery_write_once "$dir/approval.receipt" "$id" &&
    tmp="$(mktemp "$dir/journal.XXXXXX")" &&
    jq -nc --arg s "$id" --arg p "$CHAIN_RECOVERY_ID" --arg k "$kind" '{version:1, successor:$s, predecessor:$p, kind:$k, steps:[]}' > "$tmp" &&
    jq -c '.steps = ["VERIFIED"]' "$tmp" > "$tmp.new" && mv "$tmp.new" "$tmp" && mv "$tmp" "$dir/journal.json" || return 1
  [ "${FEATURE_CHAIN_RECOVERY_FAULT:-}" != supersede-VERIFIED ] || exit 97
  chain_recovery_supersede_resume "$id"
}

# Until SEALED is recorded the transition still stands on the live state: the predecessor
# must be the verified active generation and the plan must come out the same again. After
# that the journal and the sealed successor are the only inputs, and once the pointer has
# moved the approval, consumed or still waiting, is what completion needs. Writes nothing.
chain_recovery_supersede_ready() { # successor ID; 0 its journal can be completed, with the predecessor loaded while the successor is not sealed yet
  local id="$1" base="$WORK_DIR/recovery" dir plan kind pred sealed f token
  dir="$base/supersede/$id" sealed="$base/approved/$id"
  [ -f "$dir/plan.json" ] && [ ! -L "$dir/plan.json" ] && plan="$(cat "$dir/plan.json")" && [ "$(printf '%s\n' "$plan" | sha256_stdin)" = "$id" ] &&
    [ ! -L "$dir/approval.receipt" ] && cmp -s "$dir/approval.receipt" <(printf '%s\n' "$id") &&
    read -r kind pred < <(jq -r '"\(.kind) \(.predecessor.id)"' <<< "$plan") &&
    jq -e --arg p "$pred" --arg k "$kind" '.predecessor == $p and .kind == $k' "$dir/journal.json" >/dev/null || return 1
  if ! jq -e '.steps | index("SEALED") != null' "$dir/journal.json" >/dev/null; then
    [ "$(chain_recovery_active_id)" = "$pred" ] && CHAIN_RECOVERY_PLAN="$(chain_recovery_read_active)" || return 1
    CHAIN_RECOVERY_ID="$pred"
    [ "$(chain_recovery_build_plan "$kind")" = "$plan" ] || return 1
    if [ ! -e "$sealed" ] && [ ! -L "$sealed" ]; then return 0; fi
    for f in started finished superseded.json; do [ ! -e "$sealed/$f" ] && [ ! -L "$sealed/$f" ] || return 1; done
  fi
  if jq -e '.steps | index("POINTER_SWITCHED") != null' "$dir/journal.json" >/dev/null; then
    token="$sealed/consumed.token"
    [ -e "$token" ] || [ -L "$token" ] || token="$LAUNCH_ROOT/.claude/ALLOW_CHAIN_RECOVERY_REPLAN"
    [ -f "$token" ] && [ ! -L "$token" ] && cmp -s "$token" "$sealed/approval.receipt" || return 1
  fi
  [ ! -L "$sealed" ] && [ ! -L "$sealed/plan.json" ] && cmp -s "$sealed/plan.json" "$dir/plan.json" &&
    [ ! -L "$sealed/seal.json" ] && jq -e --arg id "$id" '.version == 1 and .approval_id == $id and .plan_sha256 == $id' "$sealed/seal.json" >/dev/null &&
    chain_recovery_check_pack "$sealed" "$plan" && chain_recovery_check_ignored_copy "$sealed" "$plan"
}

chain_recovery_supersede_resume() { # successor ID; 0 complete, 1 it cannot be completed
  local id="$1" base="$WORK_DIR/recovery" dir plan kind pred sealed active tmp token="$LAUNCH_ROOT/.claude/ALLOW_CHAIN_RECOVERY_REPLAN"
  dir="$base/supersede/$id" sealed="$base/approved/$id"
  chain_recovery_supersede_ready "$id" && plan="$(cat "$dir/plan.json")" && read -r kind pred < <(jq -r '"\(.kind) \(.predecessor.id)"' <<< "$plan") || return 1
  if [ ! -e "$sealed" ]; then
    chain_recovery_seal "$plan" "$id" "$kind" && chain_recovery_check_pack "$sealed" "$plan" || return 1
  fi
  chain_recovery_write_once "$sealed/approval.receipt" "$id" && chain_recovery_supersede_step "$dir" SEALED || return 1
  chain_recovery_write_once "$base/approved/$pred/superseded.json" "$(jq -nc --arg s "$id" --arg k "$kind" '{version:1, successor:$s, kind:$k}')" &&
    chain_recovery_supersede_step "$dir" PREDECESSOR_MARKED || return 1
  if [ "$kind" = successor ]; then
    active="$(chain_recovery_active_id)" || return 1
    if [ "$active" = "$pred" ]; then
      tmp="$(mktemp "$base/active.XXXXXX")" && jq -nc --arg id "$id" '{version:1, approval_id:$id}' > "$tmp" && mv "$tmp" "$base/active.json" || return 1
    elif [ "$active" != "$id" ]; then return 1; fi
    chain_recovery_write_once "$sealed/started" "$(cat "$base/active.json")" || return 1
  else
    [ ! -L "$base/obligations" ] && mkdir -p "$base/obligations" &&
      chain_recovery_write_once "$base/obligations/$pred.json" "$(jq -c '{version:1, released_from:.predecessor.id, units:.obligations[0].units, carried}' <<< "$plan")" || return 1
    if [ -e "$base/active.json" ] || [ -L "$base/active.json" ]; then
      [ "$(chain_recovery_active_id)" = "$pred" ] && [ ! -e "$base/approved/$pred/released" ] && mv "$base/active.json" "$base/approved/$pred/released" || return 1
    fi
    [ -f "$base/approved/$pred/released" ] && [ ! -L "$base/approved/$pred/released" ] || return 1
  fi
  chain_recovery_supersede_step "$dir" POINTER_SWITCHED || return 1
  # Only the approval of this transition is consumed; any other token stays.
  if [ ! -e "$sealed/consumed.token" ] && [ -f "$token" ] && [ ! -L "$token" ] && cmp -s "$token" "$sealed/approval.receipt"; then
    mv "$token" "$sealed/consumed.token" || return 1
  fi
  [ ! -L "$sealed/consumed.token" ] && cmp -s "$sealed/consumed.token" "$sealed/approval.receipt" || return 1
  chain_recovery_supersede_step "$dir" TOKEN_CONSUMED || return 1
  log "사슬 복구 $pred: 승인된 $kind 계획 $id 로 교체했습니다. 이전 세대의 기록은 그대로 보존했습니다."
}

# An approval acts only on the plan that the status query shows for this very state.
chain_recovery_apply_replan() { # 0 nothing applied, 3 applied, 1 a started transition could not be completed
  local token="$LAUNCH_ROOT/.claude/ALLOW_CHAIN_RECOVERY_REPLAN" want status key rc
  [ -e "$token" ] || [ -L "$token" ] || return 0
  if [ -f "$token" ] && [ ! -L "$token" ] && want="$(cat "$token")" && [[ "$want" =~ ^[0-9a-f]{64}$ ]] && cmp -s "$token" <(printf '%s\n' "$want") &&
     status="$(chain_recovery_status)"; then
    for key in replan release; do
      [ "$(jq -r --arg k "$key" '.[$k].id // ""' <<< "$status")" = "$want" ] || continue
      rc=0; chain_recovery_supersede "$(jq -cS --arg k "$key" '.[$k].plan' <<< "$status")" "$token" || rc=$?
      [ "$rc" != 0 ] || return 3
      ! chain_recovery_supersede_open >/dev/null || return 1
      break
    done
  fi
  log "[WARN] $token 의 승인은 지금 보이는 후속·해제 계획과 맞지 않거나 끝나지 않은 작업이 있어 적용하지 않았습니다. 승인 파일과 현재 세대는 그대로입니다."
}

chain_recovery_generation_closed() { # approved directory of a started generation
  local dir="$1" next kind
  [ ! -f "$dir/finished" ] || [ -L "$dir/finished" ] || return 0
  [ -f "$dir/superseded.json" ] && [ ! -L "$dir/superseded.json" ] &&
    read -r next kind < <(jq -r 'select(.version == 1) | "\(.successor) \(.kind)"' "$dir/superseded.json") && [[ "$next" =~ ^[0-9a-f]{64}$ ]] || return 1
  case "$kind" in
    successor) [ -f "${dir%/*}/$next/started" ] && [ ! -L "${dir%/*}/$next/started" ];;
    release) [ -f "$WORK_DIR/recovery/obligations/${dir##*/}.json" ] && [ ! -L "$WORK_DIR/recovery/obligations/${dir##*/}.json" ];;
    *) return 1;;
  esac
}

# If activation published the exact approval and then stopped before moving
# the token, consume only the matching residue. A different token is untouched.
chain_recovery_finish_activation() {
  local dir token="$LAUNCH_ROOT/.claude/ALLOW_CHAIN_RECOVERY" active="$WORK_DIR/recovery/active.json"
  dir="$(chain_recovery_result_dir)"
  if [ ! -e "$dir/started" ] && [ ! -L "$dir/started" ]; then
    ln "$active" "$dir/started" || return 1
  fi
  [ -f "$dir/started" ] && [ ! -L "$dir/started" ] && cmp -s "$active" "$dir/started" || return 1
  if [ ! -e "$dir/consumed.token" ] && [ ! -L "$dir/consumed.token" ] &&
     [ -f "$token" ] && [ ! -L "$token" ] && cmp -s "$token" "$dir/approval.receipt"; then
    mv "$token" "$dir/consumed.token" || return 1
  fi
}

chain_recovery_inputs_same_source() { # canonical activated plan; 1 mismatch, 2 a git read failed without an answer
  local plan="$1" repo head idx expected actual
  expected="$(jq -ceS '.ignored_inputs // []' <<< "$plan")" || return 1
  if [ "$expected" != '[]' ]; then
    actual="$(chain_recovery_ignored_manifest "$(jq -r '.[].path' <<< "$expected")")" || return 1
    [ "$actual" = "$expected" ] || return 1
  fi
  repo="$(pwd -P)" && head="$(git rev-parse --verify HEAD)" &&
    idx="$(compute_index_fingerprint)" || return 2
  jq -e --arg root "$repo" --arg head "$head" --arg idx "$idx"     '.worktree == $root and .head == $head and .index == $idx' <<< "$plan" >/dev/null
}

chain_recovery_inputs_current() { # canonical activated plan; 1 mismatch, 2 a git read failed without an answer
  local binding receipt
  chain_recovery_inputs_same_source "$1" || return "$?"
  binding="$(chain_recovery_contract_binding)" || return 1
  if jq -e --arg b "$binding" '.contract_binding == $b' <<< "$1" >/dev/null; then return 0; fi
  receipt="$(chain_recovery_result_dir)/gap-accepted.json"
  [ -f "$receipt" ] && [ ! -L "$receipt" ] &&
    jq -es --arg plan "$CHAIN_RECOVERY_ID" --arg b "$binding" '
      length==1 and (.[0] | .version==1 and .plan_id==$plan and .binding==$b)' "$receipt" >/dev/null
}

# The official DOC_GAP checkpoint authorizes only a narrow document/ledger
# transition, not a change to scope, policy, index, or working files.
chain_recovery_gap_fixed() { # optionally, validated old unit and feature lock SHA-256
  local p
  (set -o pipefail; {
    contract_change_policy_sha || return 1
    printf '%s\0' "${TARGETED_TEST_UNSET_ENV:-}" "${TARGETED_TEST_TIMEOUT_SEC:-}" "${UNIT_CHECK_TIMEOUT_SEC:-}"
    p="$CONTRACT_REQUEST_TXT"
    [ -f "$p" ] && [ ! -L "$p" ] && sha256_stdin < "$p" || return 1
    if [ "$#" = 2 ]; then
      [[ "$1" =~ ^[0-9a-f]{64}$ && "$2" =~ ^[0-9a-f]{64}$ ]] || return 1
      printf '%s\n' "$1" "$2"
    else
      for p in "$UNITS_MANIFEST_LOCK" "$FEATURE_SCOPE_LOCK"; do
        [ -f "$p" ] && [ ! -L "$p" ] || return 1
        sha256_stdin < "$p" || return 1
      done
    fi
    jq -ceS 'del(.journal,.canonical_sha256,.updated_at,.pending)' "$CONTRACT_STATE"
  } | sha256_stdin)
}

chain_recovery_scope_targets_permitted() { # canonical unit_files object
  local unit
  unit="$(doc_gap_field '.unit_id')" || return 1
  jq -e --arg id "$unit" --argjson files "$1" '
    . as $plan | ($files|type=="object" and has($id)) and
    all(($files | keys[]) ; . as $target |
      $target == $id or any($plan.units[]; .id == $target and .action == "continue"))' <<< "$CHAIN_RECOVERY_PLAN" >/dev/null
}

# Do not adopt arbitrary new locks. The existing DOC_GAP procedure binds the
# applied list to a fresh user decision. Compare each before/after hash to
# the sealed pre-gap lock and a replay of the official deterministic projection.
chain_recovery_gap_extended_fixed() { # witness file
  local witness="$1" tag uf st sha f original expected live
  st="$(doc_gap_field '.scope_extension.state')" || return 1
  case "$st" in APPLYING|APPLIED) ;; *) return 1;; esac
  tag="$(doc_gap_field '.scope_extension.gap_tag')" || return 1
  uf="$(doc_gap_field '.scope_extension.unit_files | tojson')" || return 1
  chain_recovery_scope_targets_permitted "$uf" || return 1
  [ "$(doc_gap_field '.scope_extension.base_frozen_hash')" = "$(doc_gap_field '.manifests_hash')" ] || return 1
  [ "$(_doc_gap_answer_sha "$tag")" = "$(doc_gap_field '.scope_extension.decision_sha256')" ] || return 1
  # Compare the exact normalized path list in the actual latest answer, not
  # just an extension journal that names the same answer.
  jq -es --arg tag "$tag" --argjson files "$uf" '
    map(select(.type=="USER_DECISION" and .scope=="impl" and .link.key==$tag)) | last |
    ((.scope_extension // []) | map({key:.unit,value:(.paths|sort)}) | from_entries)
      == ($files | with_entries(.value |= sort))' "$DECISIONS_JOURNAL" >/dev/null || return 1
  for f in "$UNITS_MANIFEST_LOCK" "$FEATURE_SCOPE_LOCK"; do
    [ -f "$f" ] && [ ! -L "$f" ] || return 1
    original="$(jq -er --arg p "$f" '.locks[$p]' "$witness")" || return 1
    expected="$(set -o pipefail; _doc_gap_ext_transform "$f" "$uf" | sha256_stdin)" || return 1
    jq -e --arg p "$f" --arg b "$original" --arg e "$expected" '
      [.scope_extension.manifests[] | select(.path==$p)] |
      length==1 and .[0].base_sha256==$b and .[0].approved_sha256==$e' "$DOC_GAP_RESUME" >/dev/null || return 1
    live="$(sha256_stdin < "$f")" || return 1
    [ "$live" = "$expected" ] || { [ "$st" = APPLYING ] && [ "$live" = "$original" ]; } || return 1
  done
  chain_recovery_gap_fixed "$(jq -r --arg p "$UNITS_MANIFEST_LOCK" '.locks[$p]' "$witness")" \
    "$(jq -r --arg p "$FEATURE_SCOPE_LOCK" '.locks[$p]' "$witness")"
}
chain_recovery_gap_description() { # immutable fields of the recorded event
  [ ! -L "$DOC_GAP_RESUME" ] && jq -ceS '
    select(.origin=="worker" and (.unit_id|type=="string" and length>0)) |
    {event_id, origin, unit_id, result, source_tree, contract_base, contract_base_sha,
     gaps, prior_gaps, journal_lines, journal_prefix_sha256, gap_impl_fingerprint, manifests_hash,
     base_kind, base_consensus_review, base_consensus_round, base_pass_fingerprint, prior_scope_extensions} +
     (if has("recovery_answer") then {recovery_answer} else {} end)' "$DOC_GAP_RESUME"
}

chain_recovery_attempt_number() { # unit
  if chain_recovery_attempt_phase "$1" late.ready; then printf '2\n'; else printf '1\n'; fi
}

chain_recovery_current_gap_witness() { # unit, gap witness path
  local id="$1" path="$2" attempt
  attempt="$(chain_recovery_attempt_number "$id")" || return 1
  [ -f "$path" ] && [ ! -L "$path" ] &&
    jq -es --arg p "$CHAIN_RECOVERY_ID" --arg u "$id" --argjson n "$attempt" '
      length==1 and (.[0] | .version==1 and .plan_id==$p and .event.unit_id==$u and .recovery_attempt==$n)' "$path" >/dev/null
}

# An accepted worker's new question replaces the checkpoint and its contract
# base. Prepare exact evidence before either live rename; restart commits only
# the recorded bytes and never invokes a worker to reconstruct the question.
chain_recovery_gap_file_sha() {
  [ ! -L "$1" ] || return 1
  if [ -f "$1" ]; then
    sha256_stdin < "$1"
  elif [ ! -e "$1" ]; then
    printf 'missing\n'
  else
    return 1
  fi
}

chain_recovery_gap_publish_slot_clear() {
  local marker
  marker="$(chain_recovery_result_dir)/gap-publish.pending"
  [ ! -e "$marker" ] && [ ! -L "$marker" ] &&
    [ ! -e "$marker.intent" ] && [ ! -L "$marker.intent" ] &&
    [ ! -L "$DOC_GAP_RESUME.tmp" ] && [ ! -L "$DOC_GAP_CONTRACT_BASE.tmp" ]
}

chain_recovery_gap_publish_prepare() { # unit, validated result, worktree, worker acceptance data
  local id="$1" result="$2" tree="$3" accept="$4" d marker binding old_gap old_base gap base worker
  chain_recovery_gap_publish_slot_clear || return 1
  d="$(chain_recovery_result_dir)"; marker="$d/gap-publish.pending"
  binding="$(chain_recovery_contract_binding)" &&
    old_gap="$(chain_recovery_gap_file_sha "$DOC_GAP_RESUME")" &&
    old_base="$(chain_recovery_gap_file_sha "$DOC_GAP_CONTRACT_BASE")" &&
    gap="$(chain_recovery_gap_file_sha "$DOC_GAP_RESUME.tmp")" &&
    base="$(chain_recovery_gap_file_sha "$CONTRACT_FILE")" &&
    worker="$(chain_recovery_gap_file_sha "$result")" || return 1
  # The fixed intent is itself discoverable after interruption. The exclusive
  # promotion must never be the only place the validated result is referenced.
  (set -o noclobber; jq -nc --arg p "$CHAIN_RECOVERY_ID" --arg u "$id" --arg r "$result" --arg t "$tree" \
    --arg b "$binding" --arg og "$old_gap" --arg ob "$old_base" --arg g "$gap" --arg nb "$base" --arg w "$worker" \
    --argjson a "$accept" \
    '{version:3, plan:$p, unit:$u, result:$r, tree:$t, binding:$b, old_gap:$og, old_base:$ob, gap:$g, base:$nb, worker:$w, acceptance:$a}' > "$marker.intent")
}

# A logical worker key can be rebound. Check the actual adapter target, both
# before and after promotion; a staged record must never hide a different ID.
chain_recovery_gap_session_id() { # backend, key
  local backend="$1" f="$WORK_DIR/.session-$2" field p id resolved=""
  case "$backend" in
    claude_cli) field="" ;;
    claude_native) f+=".native.json"; field=agent_id ;;
    codex_cli|codex_app_server) f+=".codex.json"; field=thread_id ;;
    *) return 1 ;;
  esac
  for p in "$f" "$f.new"; do
    [ ! -L "$p" ] || return 1
    [ -e "$p" ] || continue
    [ -f "$p" ] || return 1
    if [ -z "$field" ]; then
      id="$(cat "$p")" || return 1
    else
      id="$(jq -ers --arg field "$field" 'select(length==1) | .[0][$field] | strings' "$p")" || return 1
    fi
    [[ "$id" =~ ^[[:alnum:]_.:-]+$ ]] && { [ -z "$resolved" ] || [ "$id" = "$resolved" ]; } || return 1
    resolved="$id"
  done
  [ -n "$resolved" ] || return 1
  if [ "$backend" = codex_app_server ]; then
    p="$(codex_app_turn_record "$2")" &&
      [ -f "$p" ] && [ ! -L "$p" ] &&
      [ "$(codex_app_record_field "$p" '.thread_id // empty')" = "$resolved" ] || return 1
  fi
  printf '%s' "$resolved"
}

chain_recovery_gap_accept_validated_worker() { # saved acceptance data, result path, intent, admitted marker
  local acceptance="$1" tag="${2##*/}" key label backend cli gen native comp extras identity
  tag="${tag%-result.json}"
  IFS=$'\t' read -r key label backend cli gen comp < <(jq -er --arg t "$tag" '
    select(.key=="feature-worker" and (.label|type=="string" and startswith($t+"-") and test("^[a-zA-Z0-9_-]+$"))
      and (.generation|type=="string" and test("^[0-9]+$"))
      and (.compaction=="false" or .compaction=="true" or .compaction=="unknown" or .compaction=="")) |
    [.key,.label,.backend,.cli,.generation,(if .compaction=="" then "unknown" else .compaction end)] | @tsv' <<< "$acceptance") || return 1
  native="$(jq -er '.native | select(type=="string" and test("^[a-zA-Z0-9_-]*$"))' <<< "$acceptance")" &&
    extras="$(jq -c '.extras // null' <<< "$acceptance")" &&
    identity="$(jq -er '.identity | strings | select(length>0)' <<< "$acceptance")" &&
    [ "$(role_backend WORKER)" = "$backend" ] && [ "$(role_cli WORKER)" = "$cli" ] &&
    jq -es --arg k "$key" --arg c "$cli" --arg n "$gen" '
      length==1 and (.[0] | .session==$k and .cli==$c and ((.generation // 1)|tostring)==$n)' "$WORK_DIR/worker-session.json" >/dev/null || return 1
  [ "$(chain_recovery_gap_session_id "$backend" "$key")" = "$identity" ] || return 1
  [ -e "$4" ] || ln "$3" "$4" || return 1
  local FEATURE_WORKER_SESSION="$key" NATIVE_LAST_REQUEST_ID="$native"
  if [ "$(session_last_accepted_label "$key" || true)" != "$label" ]; then
    role_session_accept WORKER "$key" "$label" || return 1
  fi
  [ "$(chain_recovery_gap_session_id "$backend" "$key")" = "$identity" ] || return 1
  if ! jq -e --arg k "$key" --arg l "$label" '.sessions[$k].call==$l' "$WORK_DIR/worker-delivered.json" >/dev/null 2>&1; then
    delivery_record_accept "$WORK_DIR/worker-delivered.json" "$key" "$label" "$comp" "$gen" "$extras" || return 1
  fi
  worker_session_sync_id && worker_session_mark_bound
}

chain_recovery_gap_publish_finish() {
  local d marker intent proof acceptance unit result tree binding expected_gap expected_base expected_worker old_gap old_base gap base staged checkpoint desc
  d="$(chain_recovery_result_dir)"; marker="$d/gap-publish.pending"
  intent="$marker.intent"
  if [ ! -e "$marker" ] && [ ! -L "$marker" ] && [ ! -e "$intent" ] && [ ! -L "$intent" ]; then return 0; fi
  [ -f "$intent" ] && [ ! -L "$intent" ] && [ ! -L "$marker" ] || return 1
  if [ -e "$marker" ]; then [ -f "$marker" ] && cmp -s "$marker" "$intent" || return 1; fi
  proof="$intent"
  IFS=$'\t' read -r unit result tree binding expected_gap expected_base expected_worker old_gap old_base < <(
    jq -ers --arg p "$CHAIN_RECOVERY_ID" '
      def sha: type=="string" and test("^[0-9a-f]{64}$");
      def tree: type=="string" and test("^[0-9a-f]{40}([0-9a-f]{24})?$");
      select(length==1) | .[0] |
      select(.version==3 and .plan==$p and (.acceptance|type=="object") and (.unit|type=="string" and test("^[a-zA-Z0-9_-]+$"))
        and (.result|type=="string") and (.tree|tree) and
        ([.binding,.gap,.base,.worker]|all(sha)) and
        ([.old_gap,.old_base]|all(.=="missing" or sha))) |
      [.unit,.result,.tree,.binding,.gap,.base,.worker,.old_gap,.old_base] | @tsv' "$proof"
  ) || return 1
  [[ "$result" == "$WORK_DIR/units/$unit/"*-result.json && "${result%/*}" == "$WORK_DIR/units/$unit" &&
    "${result##*/}" =~ ^(worker|test-fix-[0-9][0-9])-result\.json$ ]] &&
    chain_recovery_attempt_phase "$unit" attempt.ready &&
    chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" &&
    [ "$(chain_recovery_contract_binding)" = "$binding" ] &&
    [ "$(chain_recovery_gap_file_sha "$CONTRACT_FILE")" = "$expected_base" ] &&
    [ "$(chain_recovery_gap_file_sha "$result")" = "$expected_worker" ] &&
    [ "$(cat "${result%-result.json}-after.tree" 2>/dev/null)" = "$tree" ] &&
    [ ! -L "${result%-result.json}-after.tree" ] &&
    worker_result_valid "$result" && jq -e '.status=="UNDECIDED"' "$result" >/dev/null &&
    [ "$(snapshot_worktree_tree)" = "$tree" ] || return 1
  gap="$(chain_recovery_gap_file_sha "$DOC_GAP_RESUME")" &&
    base="$(chain_recovery_gap_file_sha "$DOC_GAP_CONTRACT_BASE")" &&
    staged="$(chain_recovery_gap_file_sha "$DOC_GAP_RESUME.tmp")" || return 1
  [ ! -L "$DOC_GAP_CONTRACT_BASE.tmp" ] || return 1
  if [ "$gap" = "$expected_gap" ]; then
    [ "$base" = "$expected_base" ] || return 1
    checkpoint="$DOC_GAP_RESUME"
  else
    [ "$gap" = "$old_gap" ] && [ "$staged" = "$expected_gap" ] &&
      { [ "$base" = "$old_base" ] || [ "$base" = "$expected_base" ]; } || return 1
    checkpoint="$DOC_GAP_RESUME.tmp"
  fi
  desc="$(jq -ces --arg u "$unit" --arg r "$result" --arg t "$tree" --arg b "$expected_base" --arg f "$DOC_GAP_CONTRACT_BASE" '
    select(length==1) | .[0] | select(.next_step=="WAITING_USER" and .origin=="worker" and
      .unit_id==$u and .result==$r and .source_tree==$t and .contract_base==$f and .contract_base_sha==$b)' "$checkpoint")" &&
    chain_recovery_gap_predecessors_current "$unit" "$desc" || return 1
  acceptance="$(jq -ce '.acceptance' "$proof")" || return 1
  chain_recovery_gap_accept_validated_worker "$acceptance" "$result" "$intent" "$marker" || return 1
  if [ "$base" != "$expected_base" ]; then
    cp "$CONTRACT_FILE" "$DOC_GAP_CONTRACT_BASE.tmp" &&
      mv "$DOC_GAP_CONTRACT_BASE.tmp" "$DOC_GAP_CONTRACT_BASE" || return 1
  fi
  if [ "$gap" != "$expected_gap" ]; then
    mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME" || return 1
  fi
  local published event
  event="$(doc_gap_field '.event_id')" && [[ "$event" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
  published="$d/published-question-$event"
  # A separately published, exact intent preserves the proof even when the
  # question witness is interrupted or missing. Never infer ownership again.
  if [ -e "$published" ] || [ -L "$published" ]; then
    [ -f "$published" ] && [ ! -L "$published" ] && cmp -s "$published" "$intent" || return 1
  else
    ln "$intent" "$published" || return 1
  fi
  chain_recovery_gap_witness "$acceptance" && rm -f -- "$marker" && rm -f -- "$intent"
}

chain_recovery_restore_gap_witness() { # WAITING_USER; no worker replay
  local event unit result tree proof dir acceptance
  event="$(doc_gap_field '.event_id')" && [[ "$event" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
  dir="$(chain_recovery_result_dir)"
  proof="$dir/published-question-$event"
  [ ! -e "$dir/gap-$event.json" ] && [ ! -L "$dir/gap-$event.json" ] &&
    [ -f "$proof" ] && [ ! -L "$proof" ] || return 1
  unit="$(doc_gap_field '.unit_id')" && result="$(doc_gap_field '.result')" &&
    tree="$(doc_gap_field '.source_tree')" &&
    [[ "$result" == "$WORK_DIR/units/$unit/"*-result.json && "${result%/*}" = "$WORK_DIR/units/$unit" ]] || return 1
  acceptance="$(jq -ces --arg p "$CHAIN_RECOVERY_ID" --arg u "$unit" --arg r "$result" --arg t "$tree" \
    --arg g "$(chain_recovery_gap_file_sha "$DOC_GAP_RESUME")" \
    --arg b "$(chain_recovery_gap_file_sha "$DOC_GAP_CONTRACT_BASE")" \
    --arg w "$(chain_recovery_gap_file_sha "$result")" \
    --arg c "$(chain_recovery_contract_binding)" '
    select(length==1) | .[0] |
    select(.version==3 and .plan==$p and .unit==$u and .result==$r and .tree==$t and
      (.gap|test("^[0-9a-f]{64}$")) and .gap==$g and .base==$b and .worker==$w and .binding==$c) |
    .acceptance | objects' "$proof")" || return 1
  chain_recovery_gap_witness "$acceptance"
}

# Historical questions retain this owner as part of the receipt's witness
# digest. Compare only the question being delivered against the live session.
chain_recovery_gap_owner_current() { # official question witness
  local backend identity
  backend="$(role_backend WORKER)" &&
    identity="$(jq -ers --arg b "$backend" '
      select(length==1) | .[0].worker_owner |
      select(.backend==$b and .key=="feature-worker") | .identity | strings | select(length>0)' "$1")" &&
    [ "$(chain_recovery_gap_session_id "$backend" feature-worker)" = "$identity" ]
}

chain_recovery_gap_witness() { # stored and validated publisher acceptance
  local desc id result fixed dir f tmp owner
  owner="$(jq -ce '{key,backend,identity} | select(.key=="feature-worker" and (.identity|type=="string" and length>0))' <<< "$1")" || return 1
  local backend
  backend="$(role_backend WORKER)" &&
    [ "$(jq -r .backend <<< "$owner")" = "$backend" ] &&
    [ "$(chain_recovery_gap_session_id "$backend" feature-worker)" = "$(jq -r .identity <<< "$owner")" ] || return 1
  chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || return 1
  desc="$(chain_recovery_gap_description)" || return 1
  id="$(jq -er .unit_id <<< "$desc")" || return 1
  chain_recovery_attempt_phase "$id" attempt.ready || return 1
  result="$(jq -er .result <<< "$desc")" || return 1
  [ "${result%/*}" = "$WORK_DIR/units/$id" ] && [ ! -L "$result" ] &&
    worker_result_valid "$result" && jq -e '.status=="UNDECIDED"' "$result" >/dev/null &&
    doc_gap_source_unchanged || return 1
  [ "$(doc_gap_field '.contract_base_sha')" = "$(contract_file_sha "$CONTRACT_FILE")" ] &&
    [ "$(doc_gap_field '.journal_lines')" = "$(contract_journal_lines)" ] || return 1
  chain_recovery_gap_predecessors_current "$id" "$desc" || return 1
  fixed="$(chain_recovery_gap_fixed)" || return 1
  dir="$(chain_recovery_result_dir)"
  f="$(doc_gap_field '.event_id')"
  [[ "$f" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
  if [ -e "$dir/gap-$f.json" ] || [ -L "$dir/gap-$f.json" ]; then
    chain_recovery_gap_permitted
    return
  fi
  tmp="$(mktemp "$dir/gap-witness.XXXXXX")" || return 1
  jq -nc --arg plan "$CHAIN_RECOVERY_ID" --arg fixed "$fixed" --arg result "$(sha256_stdin < "$result")" --argjson event "$desc" --argjson attempt "$(chain_recovery_attempt_number "$id")" --argjson owner "$owner" \
    --arg u "$UNITS_MANIFEST_LOCK" --arg us "$(sha256_stdin < "$UNITS_MANIFEST_LOCK")" \
    --arg f "$FEATURE_SCOPE_LOCK" --arg fs "$(sha256_stdin < "$FEATURE_SCOPE_LOCK")" \
    '{version:1, plan_id:$plan, fixed:$fixed, result_sha:$result, event:$event, recovery_attempt:$attempt, worker_owner:$owner, locks:{($u):$us,($f):$fs}}' > "$tmp" &&
    mv "$tmp" "$dir/gap-$f.json"
}

chain_recovery_gap_permitted() {
  local desc f result recorder n base fixed
  case "$(doc_gap_next_step)" in WAITING_USER|WORKER_PENDING) ;; *) return 1;; esac
  chain_recovery_inputs_same_source "$CHAIN_RECOVERY_PLAN" && doc_gap_source_unchanged || return 1
  [ ! -e "$(native_pending_file)" ] && [ ! -L "$(native_pending_file)" ] || return 1
  desc="$(chain_recovery_gap_description)" || return 1
  f="$(jq -er .event_id <<< "$desc")" || return 1
  [[ "$f" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
  recorder="$(chain_recovery_result_dir)/gap-$f.json"
  chain_recovery_current_gap_witness "$(jq -er .unit_id <<< "$desc")" "$recorder" &&
    chain_recovery_gap_owner_current "$recorder" || return 1
  result="$(jq -er .result <<< "$desc")" || return 1
  [ -f "$result" ] && [ ! -L "$result" ] || return 1
  [ ! -L "$DECISIONS_JOURNAL" ] || return 1
  case "$(doc_gap_field '.scope_extension.state // ""')" in
    "") fixed="$(chain_recovery_gap_fixed)" || return 1;;
    *) fixed="$(chain_recovery_gap_extended_fixed "$recorder")" || return 1;;
  esac
  jq -es --arg plan "$CHAIN_RECOVERY_ID" --arg fixed "$fixed" --arg r "$(sha256_stdin < "$result")" --argjson e "$desc" '
    length==1 and (.[0] | .version==1 and .plan_id==$plan and .fixed==$fixed and .result_sha==$r and .event==$e)' "$recorder" >/dev/null || return 1
  base="$(jq -er .contract_base <<< "$desc")" || return 1
  [ "$base" = "$DOC_GAP_CONTRACT_BASE" ] && [ ! -L "$base" ] &&
    [ "$(sha256_stdin < "$base")" = "$(jq -er .contract_base_sha <<< "$desc")" ] || return 1
  doc_gap_resolution_scope_ok || return 1
  n="$(jq -er '.journal_lines | select(type=="number" and .>=0 and floor==.)' <<< "$desc")" || return 1
  [ ! -L "$DECISIONS_JOURNAL" ] || return 1
  if [ -f "$DECISIONS_JOURNAL" ]; then
    ( set -o pipefail
      tail -n +"$((n + 1))" "$DECISIONS_JOURNAL" | jq -es --argjson event "$desc" '
        all(.[]; . as $d | .type=="USER_DECISION" and .scope=="impl" and
          any($event.gaps[]; .key==$d.link.key and .link_kind==$d.link.kind and .question==$d.question))' >/dev/null
    ) || return 1
  fi
}

# Keep approval by event: the rolling receipt is only the current pointer.
# A later approved question must not erase the contract binding of an answer
# that is still consumed in this recovery attempt.
chain_recovery_gap_witness_digest() { # event id
  local event="$1" witness
  [[ "$event" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
  witness="$(chain_recovery_result_dir)/gap-$event.json"
  [ -f "$witness" ] && [ ! -L "$witness" ] &&
    jq -es --arg p "$CHAIN_RECOVERY_ID" --arg e "$event" '
      length==1 and (.[0] | .version==1 and .plan_id==$p and .event.event_id==$e and
        (.recovery_attempt==1 or .recovery_attempt==2))' "$witness" >/dev/null &&
    sha256_stdin < "$witness"
}

chain_recovery_gap_approval_digest() { # event id, historical contract binding
  local event="$1" binding="$2" witness path
  [[ "$event" =~ ^[a-zA-Z0-9_-]+$ && "$binding" =~ ^[0-9a-f]{64}$ ]] || return 1
  witness="$(chain_recovery_gap_witness_digest "$event")" || return 1
  path="$(chain_recovery_result_dir)/approved-gap-$event.json"
  [ -f "$path" ] && [ ! -L "$path" ] &&
    jq -es --arg p "$CHAIN_RECOVERY_ID" --arg e "$event" --arg b "$binding" --arg w "$witness" '
      length==1 and (.[0] | .version==1 and .plan_id==$p and .gap_event==$e and
        .binding==$b and .question_sha256==$w)' "$path" >/dev/null &&
    printf '%s\n' "$witness"
}

chain_recovery_gap_approval_current() {
  chain_recovery_gap_approval_digest "$@" >/dev/null
}

chain_recovery_gap_accept_binding() {
  local dir tmp binding event saved rolling witness
  chain_recovery_gap_permitted && doc_gap_resolved_current || return 1
  binding="$(chain_recovery_contract_binding)" && event="$(doc_gap_field '.event_id')" || return 1
  [[ "$event" =~ ^[a-zA-Z0-9_-]+$ && "$binding" =~ ^[0-9a-f]{64}$ ]] || return 1
  dir="$(chain_recovery_result_dir)"
  saved="$dir/approved-gap-$event.json"; rolling="$dir/gap-accepted.json"
  [ ! -L "$saved" ] && [ ! -L "$rolling" ] && [ ! -d "$saved" ] && [ ! -d "$rolling" ] || return 1
  witness="$(chain_recovery_gap_witness_digest "$event")" || return 1
  tmp="$(mktemp "$dir/gap-accepted.XXXXXX")" || return 1
  if ! jq -nc --arg p "$CHAIN_RECOVERY_ID" --arg b "$binding" --arg e "$event" --arg w "$witness" \
      '{version:1, plan_id:$p, binding:$b, gap_event:$e, question_sha256:$w}' > "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  # Publish only the first verified binding for this exact event.
  if ! ln "$tmp" "$saved" 2>/dev/null &&
     ! chain_recovery_gap_approval_current "$event" "$binding"; then
    rm -f -- "$tmp"
    return 1
  fi
  mv "$tmp" "$rolling"
}

# A late repair may itself produce an official, later answered DOC_GAP.
# Resume that already-dispatched attempt from its recorded source and
# answer, not from the input snapshot that authorized its first call.
chain_recovery_worker_gap_current() { # unit
  local id="$1" receipt result event
  chain_recovery_open_worker_gap "$id" &&
    doc_gap_resolved_current && chain_recovery_gap_permitted || return 1
  receipt="$(chain_recovery_result_dir)/gap-accepted.json"
  event="$(doc_gap_field '.event_id')" &&
    [ -f "$receipt" ] && [ ! -L "$receipt" ] &&
    jq -es --arg id "$CHAIN_RECOVERY_ID" --arg e "$event" '
      length==1 and (.[0] | .version==1 and .plan_id==$id and .gap_event==$e)' "$receipt" >/dev/null || return 1
  result="$(doc_gap_field '.result')" &&
    [[ "$result" == "$WORK_DIR/units/$id/"*-result.json && "${result%/*}" == "$WORK_DIR/units/$id" ]] &&
    [ -f "${result%-result.json}-before.tree" ] && [ ! -L "${result%-result.json}-before.tree" ] &&
    [ -f "${result%-result.json}-after.tree" ] && [ ! -L "${result%-result.json}-after.tree" ] &&
    [ "$(cat "${result%-result.json}-after.tree")" = "$(doc_gap_field '.source_tree')" ] &&
    jq -es 'length == 1 and .[0].status == "UNDECIDED"' "$result" >/dev/null
}

# Find the numbered ancestor of a gap raised by an answer in the reusable
# worker slot. The current witness freezes prior_gaps; the ancestor's own
# witness must still match its numbered result and question.
chain_recovery_gap_numbered_ancestor() { # unit, unit dir, current event id
  local id="$1" ud="$2" event="$3" dir witness priors prior source tag digest before older matched attempt prev
  [[ "$event" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
  dir="$(chain_recovery_result_dir)"
  witness="$dir/gap-$event.json"
  chain_recovery_current_gap_witness "$id" "$witness" || return 1
  attempt="$(chain_recovery_attempt_number "$id")" || return 1
  priors="$(jq -ces --arg e "$event" --arg u "$id" --arg d "$ud/" '
    select(length==1) | .[0] |
    select(.event.event_id==$e and .event.origin=="worker" and .event.result==($d+"worker-result.json")) |
    select(.event.prior_gaps | type=="array") |
    [.event.prior_gaps[] | select(.origin=="worker" and .unit_id==$u and
      (.result | type=="string" and startswith($d) and (ltrimstr($d) | test("^test-fix-[0-9]{2}-result[.]json$"))))]' "$witness")" || return 1
  local latest=""
  while IFS= read -r prior; do
    [ -n "$prior" ] || continue
    source="$(jq -er .result <<< "$prior")" || return 1
    tag="${source##*/}"; tag="${tag%-result.json}"
    matched=""
    for older in "$dir"/gap-*.json; do
      [ -f "$older" ] && [ ! -L "$older" ] && [ "$older" != "$witness" ] || continue
      jq -es --arg p "$CHAIN_RECOVERY_ID" --arg u "$id" --arg r "$source" --argjson g "$prior" '
        length==1 and (.[0] | .version==1 and .plan_id==$p and
          .event.origin=="worker" and .event.unit_id==$u and .event.result==$r and
          any(.event.gaps[]; .key==$g.key and .question==$g.question and .options==$g.options))' "$older" >/dev/null || continue
      [ -z "$matched" ] || return 1
      matched="$older"
    done
    [ -n "$matched" ] || return 1
    prev="$(jq -er '.recovery_attempt | select(.==1 or .==2)' "$matched")" || return 1
    if [ "$prev" = "$attempt" ]; then
      [ -f "$source" ] && [ ! -L "$source" ] &&
        [ -f "${source%-result.json}-after.tree" ] && [ ! -L "${source%-result.json}-after.tree" ] &&
        jq -es 'length==1 and .[0].status=="UNDECIDED"' "$source" >/dev/null || return 1
      digest="$(sha256_stdin < "$source")" && before="$(cat "${source%-result.json}-after.tree")" || return 1
      latest="$tag"
    elif [ "$prev" = 1 ] && [ "$attempt" = 2 ]; then
      local archived="$dir/results/$id/late-evidence.tar" old_sha key
      key="${matched##*/}"
      chain_recovery_late_archive_valid "$id" &&
        old_sha="$(sha256_stdin < "$matched")" &&
        jq -es --arg k "$key" --arg h "$old_sha" 'length==1 and .[0].previous_gap_witnesses[$k]==$h'           "$dir/results/$id/late.json" >/dev/null &&
        digest="$(set -o pipefail; tar -xOf "$archived" "units/$id/$tag-result.json" | sha256_stdin)" &&
        before="$(tar -xOf "$archived" "units/$id/$tag-after.tree")" || return 1
    else
      return 1
    fi
    jq -es --arg h "$digest" --arg t "$before"       'length==1 and (.[0] | .result_sha==$h and .event.source_tree==$t)' "$matched" >/dev/null || return 1
  done < <(jq -c '.[]' <<< "$priors")
  [ -z "$latest" ] || printf '%s\n' "$latest"
}

# A valid receipt for the current approved answer is enough to rule out
# another dispatch, even if the ordering proof needed to resume is damaged.
chain_recovery_gap_answer_already_accepted() { # unit, preceding numbered tag, unit dir
  local event binding
  chain_recovery_open_worker_gap "$1" || return 1
  event="$(doc_gap_field '.event_id')" && binding="$(chain_recovery_contract_binding)" || return 1
  chain_recovery_worker_accepted "$1" worker "$3" "$event:$binding:worker" ||
    chain_recovery_worker_accepted "$1" worker "$3" "$event:$binding:$2"
}

# Record an authorized answer at its actual provider boundary. Its reusable
# worker slot can be indistinguishable from the previous slot after a no-op;
# an invalid or missing acceptance receipt must never permit a second dispatch.
chain_recovery_gap_dispatched_current() { # unit, event:binding:source-tag
  local id="$1" answer="$2" event binding tag dir witness marker
  [[ "$answer" =~ ^([a-zA-Z0-9_-]+):([0-9a-f]{64}):(worker|test-fix-[0-9][0-9])$ ]] || return 1
  event="${BASH_REMATCH[1]}"; binding="${BASH_REMATCH[2]}"; tag="${BASH_REMATCH[3]}"
  dir="$(chain_recovery_result_dir)"
  witness="$dir/gap-$event.json"; marker="$dir/dispatched-gap-$event"
  chain_recovery_gap_approval_current "$event" "$binding" &&
    [ -f "$marker" ] && [ ! -L "$marker" ] &&
    cmp -s "$marker" <(printf '%s\n' "$CHAIN_RECOVERY_ID:$id:$answer") &&
    jq -es --arg u "$id" --arg r "$WORK_DIR/units/$id/$tag-result.json" '
      length==1 and (.[0].event | .unit_id==$u and .origin=="worker" and .result==$r)' "$witness" >/dev/null
}

# The runner can apply an authorized answer and immediately return another
# question, without producing a DONE snapshot. The next official checkpoint
# records that exact input alongside the new question, including across a
# restart between publishing the checkpoint and its witness.
chain_recovery_gap_predecessors_current() { # unit, immutable event JSON
  local id="$1" desc="$2" dir previous event key parent seen=()
  dir="$(chain_recovery_result_dir)"
  while :; do
    event="$(jq -er '.event_id | select(type=="string" and test("^[a-zA-Z0-9_-]+$"))' <<< "$desc")" || return 1
    for key in "${seen[@]}"; do [ "$event" != "$key" ] || return 1; done
    seen+=("$event")
    previous="$(jq -er 'if has("recovery_answer") then .recovery_answer | select(type=="string" and length>0) else "" end' <<< "$desc")" || return 1
    [ -n "$previous" ] || return 0
    chain_recovery_gap_dispatched_current "$id" "$previous" || return 1
    parent="${previous%%:*}"
    desc="$(jq -ces 'select(length==1) | .[0].event' "$dir/gap-$parent.json")" || return 1
  done
}

chain_recovery_gap_dispatch_record() { # unit, event:binding:source-tag, issue|resume
  local id="$1" answer="$2" mode="$3" dir event record desc
  [[ "$answer" =~ ^([a-zA-Z0-9_-]+):([0-9a-f]{64}):(worker|test-fix-[0-9][0-9])$ ]] || return 1
  event="${BASH_REMATCH[1]}"
  chain_recovery_gap_approval_current "$event" "${BASH_REMATCH[2]}" || return 1
  dir="$(chain_recovery_result_dir)"
  record="$dir/dispatched-gap-$event"
  chain_recovery_current_gap_witness "$id" "$dir/gap-$event.json" &&
    chain_recovery_gap_owner_current "$dir/gap-$event.json" || return 1
  desc="$(jq -ces 'select(length==1) | .[0].event' "$dir/gap-$event.json")" &&
    chain_recovery_gap_predecessors_current "$id" "$desc" || return 1
  if [ "$mode" = issue ]; then
    [ ! -e "$record" ] && [ ! -L "$record" ] &&
      (set -o noclobber; printf '%s\n' "$CHAIN_RECOVERY_ID:$id:$answer" > "$record")
  else
    [ "$mode" = resume ] && [ -f "$record" ] && [ ! -L "$record" ] &&
      cmp -s "$record" <(printf '%s\n' "$CHAIN_RECOVERY_ID:$id:$answer")
  fi
}

chain_recovery_gap_dispatch_seen() { # current event
  local event="$1" record
  [[ "$event" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
  record="$(chain_recovery_result_dir)/dispatched-gap-$event"
  [ -e "$record" ] || [ -L "$record" ]
}

# A saved approval can make the contract match the plan again. An undispatched
# answer never becomes eligible for a fresh worker.
chain_recovery_gap_undeliverable() { # → the unit whose approved answer cannot reach its worker; 1 none
  local unit
  [ "$(doc_gap_next_step)" = WORKER_PENDING ] && unit="$(doc_gap_field '.unit_id')" && chain_recovery_open_worker_gap "$unit" &&
    ! chain_recovery_gap_dispatch_seen "$(doc_gap_field '.event_id')" && printf '%s\n' "$unit"
}

chain_recovery_order_uncertain() {
  chain_recovery_stop_verdict "$1" 1 WORKER_OUTCOME_UNCERTAIN "$(chain_recovery_result_dir)/results/$1" "$WORK_DIR/units/$1"
  stop_need_user WORKER_OUTCOME_UNCERTAIN "unit $1: 수용된 복구 워커의 승인 이력 또는 수정 순서를 확인할 수 없습니다. 원본 근거를 복원한 뒤 일반 재실행하십시오. 문맥과 완료 기록은 갱신하지 않았으며 워커를 자동 재호출하지 않습니다."
}

# A numbered fix can be the official answer's direct or chained source.
# Its UNDECIDED evidence remains immutable and is older than the answer.
chain_recovery_gap_worker_supersedes() { # unit, old fix tag, unit dir, live tree
  local id="$1" tag="$2" ud="$3" tree="$4" event src before binding receipt witness delivered desc
  chain_recovery_open_worker_gap "$id" || return 1
  event="$(doc_gap_field '.event_id')" && [[ "$event" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
  src="$(doc_gap_field '.result')" || return 1
  delivered="$tag"
  if [ "$src" = "$ud/worker-result.json" ]; then
    delivered=worker
    [ "$(chain_recovery_gap_numbered_ancestor "$id" "$ud" "$event")" = "$tag" ] || return 1
  else
    [ "$src" = "$ud/$tag-result.json" ] && [ -f "$src" ] && [ ! -L "$src" ] &&
      jq -es 'length==1 and .[0].status=="UNDECIDED"' "$src" >/dev/null || return 1
  fi
  receipt="$(chain_recovery_result_dir)/gap-accepted.json"
  witness="$(chain_recovery_result_dir)/gap-$event.json"
  [ -f "$receipt" ] && [ ! -L "$receipt" ] && chain_recovery_current_gap_witness "$id" "$witness" || return 1
  binding="$(chain_recovery_contract_binding)" &&
    jq -es --arg p "$CHAIN_RECOVERY_ID" --arg e "$event" --arg b "$binding" '
      length==1 and (.[0] | .version==1 and .plan_id==$p and .gap_event==$e and .binding==$b)' "$receipt" >/dev/null || return 1
  before="$(doc_gap_field '.source_tree')" && desc="$(chain_recovery_gap_description)" || return 1
  # A chained answer replaces its own source in the worker slot. The
  # accepted receipt validates the replacement, not the old source bytes.
  jq -es --arg p "$CHAIN_RECOVERY_ID" --argjson d "$desc" '
    length==1 and (.[0] | .version==1 and .plan_id==$p and .event==$d)' "$witness" >/dev/null || return 1
  if [ "$delivered" != worker ]; then
    jq -es --arg h "$(sha256_stdin < "$src")" '.[0].result_sha==$h' "$witness" >/dev/null || return 1
  fi
  chain_recovery_worker_accepted "$id" worker "$ud" "$event:$binding:$delivered" &&
    [ "$(cat "$ud/worker-before.tree")" = "$before" ] &&
    [ "$(cat "$ud/worker-after.tree")" = "$tree" ] &&
    worker_result_valid "$ud/worker-result.json" &&
    jq -e '.status=="DONE"' "$ud/worker-result.json" >/dev/null &&
    unit_worker_contract_current "$id" "$ud"
}

chain_recovery_action() { # id; activated plan is already verified at runner entry
  jq -er --arg id "$1" '.units[] | select(.id == $id) | .action' <<< "$CHAIN_RECOVERY_PLAN"
}

chain_recovery_result_dir() {
  printf '%s\n' "$WORK_DIR/recovery/approved/$CHAIN_RECOVERY_ID"
}

# ---------- Verdicts ----------
# Every recovery decision leaves one record in the vocabulary REUSE_ELIGIBLE, REVALIDATED_PASS, RERUN_REQUIRED,
# RETRY_CHECK, REPLAN_REQUIRED, BLOCKED_UNSAFE. The record explains a decision; it is never a receipt that
# authorizes one, so losing it cannot turn a stop into a reuse. CHAIN_RECOVERY_VERDICT_JSON also carries a
# verdict whose directory must not be written (a symlink), so that the stop can still publish it.
chain_recovery_verdict() { # unit, phase (a result mode), verdict, reason, test_executed, test_result or '', evidence...
  chain_recovery_verdict_build "$@" && chain_recovery_verdict_write "$1" "$2"
}

chain_recovery_verdict_build() { # as chain_recovery_verdict; leaves the object in CHAIN_RECOVERY_VERDICT_JSON and writes nothing
  local unit="$1" verdict="$3" reason="$4" executed="$5" result="$6" phase="$2" attempt=none f
  shift 6
  CHAIN_RECOVERY_VERDICT_FILE=""
  case "$phase" in late-recheck-*) phase=late-recheck;; final-provisional-*) phase=final-provisional;; esac
  for f in "$WORK_DIR/units/$unit"/worker-before.tree "$WORK_DIR/units/$unit"/worker-result.json "$WORK_DIR/units/$unit"/test-fix-[0-9][0-9]-*; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    f="${f##*/}"
    case "$f" in worker-*) attempt=worker;; *) attempt="${f:0:11}";; esac
  done
  if [ "$phase" = late-recheck ] || [ "$phase" = final-late ] || chain_recovery_attempt_phase "$unit" late.ready; then attempt=late; fi
  CHAIN_RECOVERY_VERDICT_JSON="$(recovery_verdict_json "$CHAIN_RECOVERY_ID" "$unit" "$phase" "$attempt" "$verdict" "$reason" "$executed" "$result" "$@")"
}

chain_recovery_verdict_link() { # unit, result mode → the symlink on the way to its verdict; 1 none
  local dest f
  dest="$(chain_recovery_result_dir)/results"
  local path=("$dest" "$dest/$1")
  dest="$dest/$1"
  case "$2" in initial|text-only) ;; *) dest="$dest/$2"; path+=("$dest");; esac
  for f in "${path[@]}" "$dest/verdict.json"; do
    [ ! -L "$f" ] || { printf '%s\n' "$f"; return 0; }
  done
  return 1
}

chain_recovery_verdict_write() { # unit, result mode; the built verdict, never through a symlink
  local dest tmp
  dest="$(chain_recovery_result_dir)/results/$1"
  case "$2" in initial|text-only) ;; *) dest="$dest/$2";; esac
  ! chain_recovery_verdict_link "$1" "$2" >/dev/null && mkdir -p "$dest" || return 1
  tmp="$(mktemp "$dest/verdict.XXXXXX")" && printf '%s\n' "$CHAIN_RECOVERY_VERDICT_JSON" > "$tmp" && mv "$tmp" "$dest/verdict.json" || return 1
  CHAIN_RECOVERY_VERDICT_FILE="$dest/verdict.json"
  log "$(jq -r '"unit \(.unit): 복구 판정 \(.verdict) (\(.reason), \(.phase), 검사 시작 \(.test_executed), 결과 \(.test_result // "없음"))"' <<< "$CHAIN_RECOVERY_VERDICT_JSON") — $CHAIN_RECOVERY_VERDICT_FILE"
}

# Record the outcome of a reuse decision and return what it permits:
# 0 the kept completion, 1 the approved rerun, 2 neither.
chain_recovery_decide() { # same arguments as chain_recovery_verdict
  local unit="$1" mode="$2" verdict="$3"
  shift 3
  # A preserve unit has no worker authority, and a failed late attempt used the last one.
  case "$verdict:$mode" in RERUN_REQUIRED:final-preserve|RERUN_REQUIRED:final-late) verdict=REPLAN_REQUIRED;; esac
  if ! chain_recovery_verdict "$unit" "$mode" "$verdict" "$@"; then
    case "$verdict" in RETRY_CHECK|REPLAN_REQUIRED|BLOCKED_UNSAFE) return 2;; esac
    # An outcome that could not be recorded permits nothing.
    CHAIN_RECOVERY_VERDICT_JSON="$(jq -c '.verdict="RETRY_CHECK" | .reason="RECORD_FAILED" | .next_action="retry-check" | .model_call_allowed=false' <<< "$CHAIN_RECOVERY_VERDICT_JSON")"
    return 2
  fi
  case "$verdict" in REVALIDATED_PASS|REUSE_ELIGIBLE) return 0;; RERUN_REQUIRED) return 1;; *) return 2;; esac
}

# Classify a failed guard for the stop that follows it. A stop verdict that the
# guarded step recorded or published itself wins: it names the check that really failed.
chain_recovery_stop_verdict() { # unit or '', the guard's return code (2: no answer), reason, evidence...
  chain_recovery_stop_at "$1" initial "${@:2}"
}

chain_recovery_stop_at() { # unit or '', phase (a result mode), then as chain_recovery_stop_verdict
  [ -z "${FEATURE_RESULT_RECOVERY:-}" ] || return 0
  case "$(jq -r '.verdict' <<< "${CHAIN_RECOVERY_VERDICT_JSON:-null}" 2>/dev/null)" in
    RETRY_CHECK|REPLAN_REQUIRED|BLOCKED_UNSAFE) FEATURE_RESULT_RECOVERY="$CHAIN_RECOVERY_VERDICT_JSON"; return 0;;
  esac
  chain_recovery_guard_verdict "$@"
  [ -z "$1" ] || chain_recovery_verdict_write "$1" "$2" || :
  FEATURE_RESULT_RECOVERY="$CHAIN_RECOVERY_VERDICT_JSON"
}

# The verdict of a failed guard, for the stop that publishes it and for the status that
# foretells it. Nothing is written.
chain_recovery_guard_verdict() { # as chain_recovery_stop_at; the object is left in CHAIN_RECOVERY_VERDICT_JSON
  local unit="$1" mode="$2" rc="$3" reason="$4" verdict=BLOCKED_UNSAFE link
  shift 4
  if [ "$rc" = 2 ]; then verdict=RETRY_CHECK; reason=GIT_EXEC_ERROR; fi
  if [ -z "$unit" ]; then
    recovery_guard_publish "$verdict" "$reason" "$@"
    CHAIN_RECOVERY_VERDICT_JSON="${FEATURE_RESULT_RECOVERY:-}"
    return 0
  fi
  if link="$(chain_recovery_verdict_link "$unit" "$mode")" && [ "${*: -1}" != "$link" ]; then set -- "$@" "$link"; fi
  chain_recovery_verdict_build "$unit" "$mode" "$verdict" "$reason" false '' "$@"
}

# Where the unit loop would first record this unit, when that is behind a symlink.
chain_recovery_loop_link() { # unit → "mode link"; 1 none
  local mode=initial late tree inputs link
  late="$(chain_recovery_result_dir)/results/$1/late.json"
  if { [ -e "$late" ] || [ -L "$late" ]; } && ! chain_recovery_attempt_phase "$1" late.ready &&
     tree="$(snapshot_worktree_tree)" && inputs="$(chain_recovery_live_ignored_sha "$1")"; then mode="late-recheck-$tree-$inputs"; fi
  link="$(chain_recovery_verdict_link "$1" "$mode")" && printf '%s %s\n' "$mode" "$link"
}

chain_recovery_final_mode() { # unit → the name of its final check
  if [ -f "$(chain_recovery_result_dir)/results/$1/late.json" ] && ! chain_recovery_attempt_phase "$1" late.ready; then echo late-recheck
  elif chain_recovery_attempt_phase "$1" late.ready; then echo final-late
  elif chain_recovery_attempt_phase "$1" attempt.ready; then echo final-worker
  elif [ "$(chain_recovery_action "$1")" = preserve ]; then echo final-preserve
  else echo final-provisional; fi
}

chain_recovery_final_link() { # current tree → "unit mode link" of the first unit whose final check is behind a symlink; 1 none
  local id mode inputs link
  for id in $(unit_ids); do
    mode="$(chain_recovery_final_mode "$id")"
    case "$mode" in late-recheck|final-provisional) inputs="$(chain_recovery_live_ignored_sha "$id")" || continue; mode="$mode-$1-$inputs";; esac
    if link="$(chain_recovery_verdict_link "$id" "$mode")"; then printf '%s %s %s\n' "$id" "$mode" "$link"; return 0; fi
  done
  return 1
}

chain_recovery_verdict_text() { # the published or last recorded verdict, for a stop detail
  jq -r '"판정 \(.verdict), 사유 \(.reason), 근거 \(if (.evidence | length) == 0 then "없음" else .evidence | join(", ") end). 다음: "
    + if .verdict == "RETRY_CHECK" then "원인을 없앤 뒤 같은 러너 명령을 다시 실행하십시오(검사부터 다시 하며 새 승인은 필요 없습니다)."
      elif .verdict == "REPLAN_REQUIRED" then "이 계획의 권한으로는 계속할 수 없습니다. --contract-impact --json 이 보이는 후속 계획(replan) 또는 계약 변경을 위한 해제 계획(release)을 사용자에게 승인받아 그 ID 한 줄을 .claude/ALLOW_CHAIN_RECOVERY_REPLAN 에 쓰고 같은 러너 명령을 다시 실행하십시오."
      else "근거가 가리키는 기록·소스·입력을 승인하거나 마지막으로 검증한 상태로 복원한 뒤 같은 러너 명령을 다시 실행하십시오." end' <<< "${FEATURE_RESULT_RECOVERY:-$CHAIN_RECOVERY_VERDICT_JSON}"
}

# An 008 text-only approval remains effective during recovery. Seal the
# test ordinal and original approval first so a post-test crash can adopt
# only the official new DONE, never the historical result.
chain_recovery_scope_matches() { # locked per-unit scope
  local expected actual
  [ -f "$2/scope.json" ] && [ ! -L "$2/scope.json" ] || return 1
  expected="$(unit_json "$1" | jq -ceS --argjson v "$FEATURE_SCOPE_VERSION" '
    select(type == "object") | {version:$v,files:.scope.files,new_file_roots:(.scope.new_file_roots // [])}')"
  actual="$(jq -cesS 'select(length == 1) | .[0]' "$2/scope.json")"
  [ -n "$expected" ] && [ "$expected" = "$actual" ]
}

# PASS receipts are version 2. Version 1 receipts of earlier runtimes stay valid with the
# fields they have. The contract binding is recorded, not compared: an approved answer
# changes it within a generation, and the completion evidence already pins the unit contract.
CHAIN_RECOVERY_RECEIPT_JQ='def receipt_fields: .version == 1 or (.version == 2 and .test_executed == true
  and all(.contract_binding, .unit_contract_fingerprint, .lineage_sha256; type == "string" and test("^[0-9a-f]{64}$"))
  and (.run_id | type == "string" and length > 0)
  and (.unit_check == null or (.unit_check | (.path | type == "string") and (.sha256 | type == "string" and test("^[0-9a-f]{64}$"))))); '

chain_recovery_write_receipt() { # unit, result directory, done evidence, tree, ignored inputs digest, ignored manifest, run id, log
  local ud="$WORK_DIR/units/$1" dir binding fingerprint sealed progress done_tree lineage check=null hash
  dir="$(chain_recovery_result_dir)"
  # The lineage digest covers what the reuse stands on: the sealed history, the approved
  # tree, this unit's DONE tree and the accepted progress that leads to the checked tree.
  binding="$(chain_recovery_contract_binding)" && fingerprint="$(jq -er '.fingerprint' "$(unit_contract_dir "$1")/contract.json")" &&
    sealed="$(jq -er '.prior_evidence_sha256' "$dir/seal.json")" && progress="$(chain_recovery_progress_tree)" &&
    done_tree="$(sha256_stdin < "$ud/done-tree.json")" &&
    lineage="$(printf '%s\0' "$CHAIN_RECOVERY_ID" "$1" "$sealed" "$(jq -r .tree <<< "$CHAIN_RECOVERY_PLAN")" "$done_tree" "$progress" "$4" | sha256_stdin)" &&
    hash="$(sha256_stdin < "$8")" || return 1
  if unit_check_configured; then
    check="$(jq -c --arg p "$ud/unit-check/last.json" --arg h "$(sha256_stdin < "$ud/unit-check/last.json")" '{path:$p, seq, status, sha256:$h}' "$ud/unit-check/last.json")" || return 1
  fi
  jq -nc --arg id "$CHAIN_RECOVERY_ID" --arg u "$1" --arg binding "$binding" --arg fp "$fingerprint" --arg evidence "$3" --arg lineage "$lineage" --argjson check "$check" \
    --arg run "$7" --arg tree "$4" --arg inputs "$5" --argjson observed "$6" --arg log "$8" --arg hash "$hash" \
    '{version:2, id:$id, unit:$u, contract_binding:$binding, unit_contract_fingerprint:$fp, done_evidence:$evidence, lineage_sha256:$lineage, unit_check:$check,
      tree:$tree, verdict:"PASS", test_executed:true, run_id:$run, ignored_inputs_sha256:$inputs, ignored_inputs:$observed, targeted_test_log:$log, targeted_test_log_sha256:$hash}' > "$2/revalidate.json.tmp" &&
    mv "$2/revalidate.json.tmp" "$2/revalidate.json"
}

# A PASS receipt left by this generation may be superseded by a fresh check, but
# one that no longer matches its own evidence was altered and must not be replaced.
chain_recovery_receipt_intact() { # unit, receipt, current completion evidence; 0 absent or intact
  local rec="$2" log
  [ -e "$rec" ] || [ -L "$rec" ] || return 0
  [ -f "$rec" ] && [ ! -L "$rec" ] || return 1
  log="$(jq -esr --arg id "$CHAIN_RECOVERY_ID" --arg u "$1" --arg e "$3" '
    select(length == 1) | .[0] | select(.id == $id and .unit == $u and .verdict == "PASS" and .done_evidence == $e) | .targeted_test_log | strings' "$rec" 2>/dev/null)" || return 1
  [[ "${log%/*}" == "$WORK_DIR/units/$1" && "${log##*/}" == targeted-test-*.log ]] && [ -f "$log" ] && [ ! -L "$log" ] &&
    [ "$(sha256_stdin < "$log")" = "$(jq -r '.targeted_test_log_sha256' "$rec")" ]
}

# The last confirmed failure of an approved text-only check, as "<reason> <targeted test result>".
chain_recovery_text_failure() { # unit dir, approval hash, prior done hash, first ordinal
  [ -f "$1/targeted-test.history.jsonl" ] || return 1
  jq -ser --arg a "$2" --arg d "$3" --argjson n "$4" '
    map(select(.requires_worker==true and .reverify_approval_sha256==$a and .reverify_prior_done_sha256==$d and .n>$n)) | last | objects |
    if .exit_code == 0 then "UNIT_CHECK_FAILED PASS" else "TARGETED_TEST_FAILED FAIL" end' "$1/targeted-test.history.jsonl"
}

chain_recovery_try_text_approval() { # 0 reused, 1 worker path, 2 neither; always records a verdict
  local id="$1" ud="$WORK_DIR/units/$1" dest approval before rec n target tree row path prior inputs observed run rc=0
  local out=(chain_recovery_decide "$1" text-only)
  read -r approval before < <(jq -er --arg id "$id" '
    .units[] | select(.id==$id and .text_approval!=null) | [.text_approval,.prior_done] | @tsv' <<< "$CHAIN_RECOVERY_PLAN") ||
    { "${out[@]}" RERUN_REQUIRED NO_TEXT_APPROVAL false '' "$(chain_recovery_result_dir)/plan.json"; return; }
  dest="$(chain_recovery_result_dir)/results/$id"
  rec="$dest/text-started.json"
  tree="$(snapshot_worktree_tree)" && observed="$(chain_recovery_live_ignored_manifest "$id")" &&
    inputs="$(printf '%s' "$observed" | sha256_stdin)" || { "${out[@]}" RETRY_CHECK GIT_EXEC_ERROR false ''; return; }
  if [ -e "$dest/revalidate.json" ] || [ -L "$dest/revalidate.json" ]; then
    prior="$(chain_recovery_done_evidence "$id")" && chain_recovery_receipt_intact "$id" "$dest/revalidate.json" "$prior" ||
      { "${out[@]}" BLOCKED_UNSAFE RECEIPT_MISMATCH false '' "$dest/revalidate.json"; return; }
  fi
  if [ ! -e "$rec" ] && [ ! -L "$rec" ]; then
    if [ -L "$ud/reverify.json" ] || [ -L "$ud/done.json" ]; then "${out[@]}" BLOCKED_UNSAFE RECORD_SYMLINKED false '' "$ud/reverify.json" "$ud/done.json"; return; fi
    [ -f "$ud/reverify.json" ] && [ -f "$ud/done.json" ] || { "${out[@]}" RERUN_REQUIRED TEXT_APPROVAL_CONSUMED false '' "$ud/reverify.json"; return; }
    [ "$(sha256_stdin < "$ud/reverify.json")" = "$approval" ] &&
      [ "$(sha256_stdin < "$ud/done.json")" = "$before" ] || { "${out[@]}" BLOCKED_UNSAFE EVIDENCE_MISMATCH false '' "$ud/reverify.json" "$ud/done.json"; return; }
    unit_contract_text_only "$id" >/dev/null || { "${out[@]}" RERUN_REQUIRED CONTRACT_NOT_TEXT_ONLY false '' "$CONTRACT_FILE"; return; }
    chain_recovery_reuse_candidate "$id" "$tree" ||
      { "${out[@]}" "$CHAIN_RECOVERY_WHY" "$CHAIN_RECOVERY_WHY_REASON" false '' "${CHAIN_RECOVERY_WHY_EVIDENCE[@]}"; return; }
    "${out[@]}" REUSE_ELIGIBLE CANDIDATE false '' "$ud/done-tree.json" || return 2
    target="$(jq -er '.target_fingerprint' "$ud/reverify.json")" || { "${out[@]}" BLOCKED_UNSAFE EVIDENCE_MISMATCH false '' "$ud/reverify.json"; return; }
    n="$(unit_verify_last_n "$ud")" && [ ! -L "$dest" ] && mkdir -p "$dest" &&
    (set -o noclobber; jq -nc --arg id "$CHAIN_RECOVERY_ID" --arg u "$id" --arg a "$approval" --arg d "$before" --arg t "$target" \
       --arg tree "$tree" --arg inputs "$inputs" --argjson n "$n" '{id:$id,unit:$u,approval:$a,old_done:$d,target:$t,tree:$tree,ignored_inputs_sha256:$inputs,ordinal:$n}' > "$rec") ||
      { "${out[@]}" RETRY_CHECK RECORD_FAILED false '' "$rec"; return; }
  fi
  [ ! -L "$rec" ] && jq -es --arg id "$CHAIN_RECOVERY_ID" --arg u "$id" --arg a "$approval" --arg d "$before" --arg tree "$tree" --arg inputs "$inputs" '
    length==1 and (.[0] | .id==$id and .unit==$u and .approval==$a and .old_done==$d and .tree==$tree and .ignored_inputs_sha256==$inputs and (.ordinal | type=="number"))' "$rec" >/dev/null &&
    target="$(jq -er '.target' "$rec")" && n="$(jq -er '.ordinal' "$rec")" || { "${out[@]}" BLOCKED_UNSAFE EVIDENCE_MISMATCH false '' "$rec"; return; }
  if [ -f "$ud/reverify.json" ] && [ ! -f "$ud/worker-rerun-owed.json" ] &&
     [ "$(sha256_stdin < "$ud/done.json")" = "$before" ]; then
    [ ! -L "$ud/reverify.json" ] && [ "$(sha256_stdin < "$ud/reverify.json")" = "$approval" ] || { "${out[@]}" BLOCKED_UNSAFE EVIDENCE_MISMATCH false '' "$ud/reverify.json"; return; }
    chain_recovery_scope_matches "$id" "$ud" || { "${out[@]}" BLOCKED_UNSAFE SCOPE_LOCK_MISMATCH false '' "$ud/scope.json" "$UNITS_MANIFEST_LOCK"; return; }
    unit_reverify_confirmed "$id" "$ud" || rc=$?
  fi
  if [ "$rc" != 0 ] || [ -f "$ud/worker-rerun-owed.json" ]; then
    # The check can also refuse before it runs, for example when the marker no longer matches the contract.
    if row="$(chain_recovery_text_failure "$ud" "$approval" "$before" "$n")"; then
      "${out[@]}" RERUN_REQUIRED "${row% *}" true "${row#* }" "$ud/targeted-test.history.jsonl"
    else
      "${out[@]}" RERUN_REQUIRED TEXT_APPROVAL_STALE false '' "$ud/targeted-test.history.jsonl"
    fi
    return
  fi
  rc=0; chain_recovery_check_source "$id" "$tree" "$inputs" || rc=$?
  case "$rc" in
    0) ;;
    2) "${out[@]}" RETRY_CHECK GIT_EXEC_ERROR true ''; return;;
    *) "${out[@]}" BLOCKED_UNSAFE SOURCE_CHANGED_DURING_CHECK true ''; return;;
  esac
  ( CHAIN_RECOVERY_PLAN=""; unit_done_valid "$id" record ) &&
    [ "$(sha256_stdin < "$ud/done.json")" != "$before" ] &&
    jq -e --arg t "$target" '(.contract_determinations | last) | .decision=="unaffected_text_only" and .target_fingerprint==$t' "$ud/done.json" >/dev/null ||
    { "${out[@]}" BLOCKED_UNSAFE EVIDENCE_MISMATCH true '' "$ud/done.json"; return; }
  row="$(jq -sce --arg a "$approval" --arg d "$before" --argjson n "$n" '
    map(select(.reverify==true and .reverify_approval_sha256==$a and .reverify_prior_done_sha256==$d and .n>$n)) |
    last | select(.status=="PASS" and .exit_code==0 and .requires_worker==false)' "$ud/targeted-test.history.jsonl")" &&
    path="$(jq -er '.log' <<< "$row")" &&
    [[ "$path" == "$ud/targeted-test-"*.log && "${path%/*}" == "$ud" ]] &&
    [ -f "$path" ] && [ ! -L "$path" ] &&
    prior="$(chain_recovery_done_evidence "$id")" ||
    { "${out[@]}" BLOCKED_UNSAFE EVIDENCE_MISMATCH true '' "$ud/targeted-test.history.jsonl"; return; }
  run="${path##*/}"
  chain_recovery_write_receipt "$id" "$dest" "$prior" "$tree" "$inputs" "$observed" "${run%.log}" "$path" ||
    { "${out[@]}" RETRY_CHECK RECORD_FAILED true '' "$dest/revalidate.json"; return; }
  "${out[@]}" REVALIDATED_PASS CHECKS_PASSED true PASS "$dest/revalidate.json" "$path"
}

chain_recovery_unit_admissible() { # id; precedes ordinary done validation
  local id="$1" action pending prior name rec log digest inputs
  if [ -z "${CHAIN_RECOVERY_PLAN:-}" ]; then
    ! chain_recovery_unit_obligated "$id" || return 1
    return 0
  fi
  action="$(chain_recovery_action "$id")" || return 1
  case "$action" in
    preserve)
      prior="$(chain_recovery_done_evidence "$id")" || return 1
      [ "$prior" = "$(jq -er --arg unit "$id" '.units[] | select(.id == $unit) | .prior_evidence' <<< "$CHAIN_RECOVERY_PLAN")" ]
      return;;
    rerun|revalidate|continue|resume) ;;
    *) return 1;;
  esac
  pending="$(chain_recovery_result_dir)/results/$id"
  if [ -e "$pending/late.json" ] || [ -L "$pending/late.json" ]; then
    [ -f "$pending/late.json" ] && [ ! -L "$pending/late.json" ] &&
      chain_recovery_late_archive_valid "$id" || return 1
    if ! chain_recovery_attempt_phase "$id" late.ready; then
      chain_recovery_late_pass_current "$id" "$pending" ||
        chain_recovery_late_pass_provisional "$id" "$pending" || return 1
      return 0
    fi
    name="$WORK_DIR/units/$id/done.json"
    [ -f "$name" ] && [ ! -L "$name" ] || return 1
    jq -es --arg g "$CHAIN_RECOVERY_ID" 'length==1 and .[0].recovery_id==$g and .[0].recovery_attempt==2' "$name" >/dev/null &&
      worker_unit_done_tree "$id" >/dev/null
    return
  fi
  if ! chain_recovery_attempt_phase "$id" attempt.ready &&
     { [ -e "$pending/revalidate-failed.json" ] || [ -L "$pending/revalidate-failed.json" ] ||
       [ -e "$pending/revalidate-running" ] || [ -L "$pending/revalidate-running" ]; }; then
    return 1
  fi
  if ! chain_recovery_attempt_phase "$id" attempt.ready &&
     [ ! -L "$pending/revalidate.json" ] && [ -f "$pending/revalidate.json" ]; then
    [ "$action" = revalidate ] || { [ "$action" = rerun ] && [ -f "$pending/text-started.json" ] && [ ! -L "$pending/text-started.json" ]; } || return 1
    prior="$(chain_recovery_done_evidence "$id")" || return 1
    rec="$pending/revalidate.json"
    jq -es --arg id "$id" --arg plan "$CHAIN_RECOVERY_ID" --arg evidence "$prior" "$CHAIN_RECOVERY_RECEIPT_JQ"'
      length == 1 and (.[0] |
      receipt_fields and .unit == $id and .id == $plan and .verdict == "PASS" and .done_evidence == $evidence
      and (.targeted_test_log_sha256 | type == "string" and test("^[0-9a-f]{64}$")))' "$rec" >/dev/null || return 1
    log="$(jq -r '.targeted_test_log' "$rec")" || return 1
    digest="$(jq -r '.targeted_test_log_sha256' "$rec")" || return 1
    [[ "$log" == "$WORK_DIR/units/$id/targeted-test-"*.log ]] &&
      [[ "${log%/*}" == "$WORK_DIR/units/$id" ]] &&
      [ -f "$log" ] && [ ! -L "$log" ] &&
      [ "$(sha256_stdin < "$log")" = "$digest" ] &&
      chain_recovery_receipt_inputs "$id" "$rec" || return 1
    return 0
  fi
  # A rerun must have produced a *new* DONE after retiring the old attempt.
  # Retiring or archiving the old attempt by itself is never completion.
  [ -f "$pending/attempt.ready" ] && [ ! -L "$pending/attempt.ready" ] &&
    [ "$(cat "$pending/attempt.ready")" = "$CHAIN_RECOVERY_ID" ] || return 1
  name="$WORK_DIR/units/$id/done.json"
  [ -f "$name" ] && [ ! -L "$name" ] || return 1
  jq -es --arg id "$CHAIN_RECOVERY_ID" 'length == 1 and .[0].recovery_id == $id' "$name" >/dev/null &&
    worker_unit_done_tree "$id" >/dev/null
}

# Preserve a provisional ancestor while consuming only a proven successor:
# its old literal inputs must still be byte-identical. A new dispatch or final
# closure will obtain a fresh PASS when an approved source adds dependencies.
chain_recovery_receipt_inputs() { # unit, provisional receipt; 1 mismatch, 2 a snapshot or read failed without an answer
  local id="$1" rec="$2" current old inputs tested live progress next found=0
  jq -es "$CHAIN_RECOVERY_RECEIPT_JQ"'length == 1 and (.[0] | receipt_fields)' "$rec" >/dev/null || return 1
  current="$(chain_recovery_live_ignored_manifest "$id")" && inputs="$(printf '%s' "$current" | sha256_stdin)" || return 2
  if jq -e --arg i "$inputs" '.ignored_inputs_sha256==$i' "$rec" >/dev/null; then return 0; fi
  old="$(jq -ceS '.ignored_inputs | select(type=="array")' "$rec")" || return 1
  jq -e --arg s "$(printf '%s' "$old" | sha256_stdin)" '.ignored_inputs_sha256==$s' "$rec" >/dev/null || return 1
  jq -en --argjson previous "$old" --argjson now "$current" '
    ($now|length)>($previous|length) and all($previous[]; . as $entry | $now|index($entry)!=null)' >/dev/null || return 1
  tested="$(jq -er '.tree' "$rec")" || return 1
  live="$(snapshot_worktree_tree)" || return 2
  progress="$(chain_recovery_progress_tree)" || return "$?"
  [ "$tested" != "$live" ] || return 1
  [ "$progress" != "$live" ] || return 0
  for next in $(unit_ids); do
    if [ "$next" = "$id" ]; then found=1; continue; fi
    if [ "$found" = 1 ] &&
       { chain_recovery_accepted_successor "$next" "$progress" "$live" ||
         chain_recovery_worker_gap_current "$next"; }; then return 0; fi
  done
  return 1
}

# A unit whose late repair was authorized but never started needs a PASS on the
# current context, or that repair, before anything builds on it.
chain_recovery_settle_late() { # unit; 0 a current PASS settles it, 3 the unit loop must run the repair, 2 stop with a verdict
  local id="$1" dest rc=0
  dest="$(chain_recovery_result_dir)/results/$id"
  if chain_recovery_late_pass_current "$id" "$dest"; then return 0; fi
  chain_recovery_late_pass_provisional "$id" "$dest" || rc=$?
  if [ "$rc" = 0 ]; then
    chain_recovery_start_late "$id" || rc=$?
    case "$rc" in 3) return 0;; 0) return 3;; esac
  fi
  chain_recovery_stop_at "$id" late-recheck "$rc" LATE_EVIDENCE_MISMATCH "$dest/late.json"
  return 2
}

# A confirmed failure of a final check takes the unit's one late repair. Without
# that authority the plan cannot continue, and no other failure is presented as that.
chain_recovery_final_failure() { # unit, result mode, checked tree, checked inputs; 3 repair authorized, 2 stop with a verdict
  local id="$1" mode="$2" tree="$3" inputs="$4" failed rc=0 reason executed result verdict=REPLAN_REQUIRED
  failed="$(chain_recovery_result_dir)/results/$id/$mode/revalidate-failed.json"
  if chain_recovery_authorize_late "$id" "${failed%/*}" "$tree"; then return 3; fi
  read -r reason executed result < <(jq -r '"\(.reason) \(.test_executed) \(.test_result // "")"' <<< "$CHAIN_RECOVERY_VERDICT_JSON")
  if [ -f "$failed" ] && chain_recovery_late_repair_unused "$id"; then
    chain_recovery_check_source "$id" "$tree" "$inputs" || rc=$?
    [ "$rc" != 0 ] || [ "$(chain_recovery_done_evidence "$id")" = "$(jq -r .prior_evidence "$failed")" ] || rc=1
    case "$rc" in
      0) verdict=RETRY_CHECK reason=RECORD_FAILED;;
      2) verdict=RETRY_CHECK reason=GIT_EXEC_ERROR;;
      *) verdict=BLOCKED_UNSAFE reason=SOURCE_CHANGED_DURING_CHECK;;
    esac
  fi
  chain_recovery_decide "$id" "$mode" "$verdict" "$reason" "$executed" "$result" "$failed" || :
  return 2
}

chain_recovery_before_new_worker() { # only when the recovery runner wants a NEW worker; 0 proceed, 3 restart the unit loop, 2 stop with a verdict
  local next="$1" id rec tree inputs dir rc mode
  [ -n "${CHAIN_RECOVERY_PLAN:-}" ] || return 0
  dir="$(chain_recovery_result_dir)"
  tree="$(snapshot_worktree_tree)" || { chain_recovery_stop_at "$next" initial 2 GIT_EXEC_ERROR; return 2; }
  for id in $(unit_ids); do
    [ "$id" != "$next" ] || break
    if [ -f "$dir/results/$id/late.json" ] && ! chain_recovery_attempt_phase "$id" late.ready; then
      chain_recovery_settle_late "$id" || return "$?"
      continue
    fi
    rec="$dir/results/$id/revalidate.json"
    [ -f "$rec" ] && [ ! -L "$rec" ] || continue
    chain_recovery_attempt_phase "$id" attempt.ready && continue
    inputs="$(chain_recovery_live_ignored_sha "$id")" || { chain_recovery_stop_at "$id" final-provisional 2 GIT_EXEC_ERROR; return 2; }
    if jq -e --arg i "$inputs" '.ignored_inputs_sha256==$i' "$rec" >/dev/null; then continue; fi
    mode="final-provisional-$tree-$inputs"
    rc=0; chain_recovery_receipt_inputs "$id" "$rec" || rc=$?
    [ "$rc" = 0 ] || { chain_recovery_stop_at "$id" "$mode" "$rc" TEST_INPUTS_CHANGED "$rec"; return 2; }
    chain_recovery_revalidate "$id" "$mode" || rc=$?
    case "$rc" in
      0) ;;
      1) chain_recovery_final_failure "$id" "$mode" "$tree" "$inputs"; return;;
      *) return 2;;
    esac
  done
}

# The unit loop can pivot to repair a predecessor before the next
# invocation. Its unused before.tree does not authorize or describe a call.
chain_recovery_rebind_unused_before() { # unit, previously checked current tree
  local id="$1" tree="$2" ud="$WORK_DIR/units/$1" f saved
  [ "$(snapshot_worktree_tree)" = "$tree" ] || return 1
  [ -f "$ud/before.tree" ] && [ ! -L "$ud/before.tree" ] || return 1
  cmp -s "$ud/before.tree" <(printf '%s\n' "$tree") && return 0
  [ ! -e "$(native_pending_file)" ] && [ ! -L "$(native_pending_file)" ] || return 1
  [ "$tree" = "$(chain_recovery_progress_tree)" ] || return 1
  for f in "$ud"/done.json "$ud"/worker-{before.tree,after.tree,result.json} "$ud"/test-fix-*; do
    case "$f" in *-before.tree|*-after.tree|*-result.json|*/done.json) ;; *) continue;; esac
    [ ! -e "$f" ] && [ ! -L "$f" ] || return 1
  done
  saved="$(mktemp -d "$(chain_recovery_result_dir)/results/$id/unused-before.XXXXXX")" &&
    ln "$ud/before.tree" "$saved/before.tree" &&
    printf '%s\n' "$tree" > "$saved/new.tree" && mv "$saved/new.tree" "$ud/before.tree"
}

chain_recovery_attempt_phase() { # unit, phase
  local path="$(chain_recovery_result_dir)/results/$1/$2"
  [ -f "$path" ] && [ ! -L "$path" ] && cmp -s "$path" <(printf '%s\n' "$CHAIN_RECOVERY_ID")
}

chain_recovery_attempt_mark() { # unit, phase
  local path="$(chain_recovery_result_dir)/results/$1/$2" tmp
  ! [ -L "${path%/*}" ] && mkdir -p "${path%/*}" || return 1
  if [ -e "$path" ] || [ -L "$path" ]; then
    chain_recovery_attempt_phase "$1" "$2"
    return
  fi
  tmp="$(mktemp "$path.XXXXXX")" || return 1
  printf '%s\n' "$CHAIN_RECOVERY_ID" > "$tmp" && mv "$tmp" "$path"
}

# A result file and matching tree alone may have survived retirement or a
# partially accepted worker return. Only a receipt from this recovery attempt
chain_recovery_numbered_acceptances_current() { # unit, dir, observed retry count
  local id="$1" ud="$2" observed="$3" prefix receipt ordinal
  prefix="$(chain_recovery_result_dir)/results/$id/accepted-test-fix-"
  for receipt in "$prefix"*; do
    [ -e "$receipt" ] || [ -L "$receipt" ] || continue
    ordinal="${receipt#"$prefix"}"
    [[ "$ordinal" =~ ^[0-9][0-9]$ ]] &&
      [ "$((10#$ordinal))" -ge 1 ] &&
      [ "$((10#$ordinal))" -le "$observed" ] &&
      chain_recovery_worker_accepted "$id" "test-fix-$ordinal" "$ud" || return 1
  done
}

# can authorize a test-only resume.
chain_recovery_worker_receipt() { # unit, tag, out dir, [delivered gap]
  local id="$1" tag="$2" ud="$3" gap="${4:-}" p hash
  chain_recovery_attempt_phase "$id" attempt.ready || return 1
  ( set -o pipefail
    {
      printf '%s\0' "$CHAIN_RECOVERY_ID" "$id" "$tag"
      for p in "$ud/$tag-before.tree" "$ud/$tag-after.tree" "$ud/$tag-result.json"; do
        [ -f "$p" ] && [ ! -L "$p" ] || return 1
        hash="$(sha256_stdin < "$p")" || return 1
        printf '%s\0' "$hash"
      done
      # The event line is part of the acceptance, not optional metadata.
      if [ -n "$gap" ]; then printf 'answered-gap:%s\0' "$gap"; fi
    } | sha256_stdin
  )
}

# DONE answers reuse the worker slot, so seal their accepted bytes in execution
# order before publishing the live receipt. The live receipt commits to the
# head; each sealed answer commits to the previous one.
chain_recovery_answer_dir() { # unit, [initial to read a retired attempt]
  local id="$1" root
  root="$(chain_recovery_result_dir)/results/$id"
  if [ "${2:-}" != initial ] && chain_recovery_attempt_phase "$id" late.ready; then
    root="$root/late-answers"
  fi
  [ ! -L "$root" ] || return 1
  printf '%s\n' "$root"
}

# A superseded checkpoint may still name the earlier approved answer. Only
# the sealed, completed attempt can establish that this is not a pending send.
chain_recovery_gap_retired() { # unit, event
  local id="$1" event="$2" dir path record root gap md digest
  chain_recovery_attempt_phase "$id" late.ready && chain_recovery_late_archive_valid "$id" || return 1
  root="$(chain_recovery_answer_dir "$id" initial)" || return 1
  [ ! -L "$root/late-retired" ] || return 1
  path="$root/late-retired/accepted-worker"
  [ -f "$path" ] && [ ! -L "$path" ] &&
    jq -es --arg h "$(sha256_stdin < "$path")" 'length==1 and .[0].previous_worker_receipt==$h' "$root/late.json" >/dev/null || return 1
  record="$(sed -n '2p' "$path")" || return 1
  gap="${record#answered-gap:}"
  [[ "$record" == "answered-gap:$event:"* ]] &&
    md="$(chain_recovery_answer_snapshot "$id" "$event" "" initial)" &&
    digest="$(jq -er .receipt <<< "$md")" &&
    digest="$(chain_recovery_answer_live_digest "$id" "$gap" "$digest" initial)" &&
    cmp -s "$path" <(printf '%s\n%s\n' "$digest" "$record")
}

chain_recovery_open_worker_gap() { # unit
  [ "$(doc_gap_next_step)" = WORKER_PENDING ] &&
    [ "$(doc_gap_field '.origin')" = worker ] &&
    [ "$(doc_gap_field '.unit_id')" = "$1" ] &&
    ! chain_recovery_gap_retired "$1" "$(doc_gap_field '.event_id')"
}

chain_recovery_preserve_initial_worker() { # unit, live unit dir
  local id="$1" ud="$2" root prefix path tmp f
  root="$(chain_recovery_answer_dir "$id")" || return 1
  prefix="$root/initial-worker"
  path="$(chain_recovery_result_dir)/results/$id/accepted-worker"
  [ ! -L "$path" ] && [ ! -L "$prefix" ] || return 1
  if [ ! -e "$path" ]; then
    # No receipt is legitimate only when the live worker really asked a
    # question. Never discard a DONE (or missing/damaged) reusable slot.
    [ ! -e "$prefix" ] &&
      [ "$(chain_recovery_fold_fix_status "$id" "$ud" worker)" = UNDECIDED ]
    return
  fi
  [ -f "$path" ] || return 1
  # A prior answer already includes its original worker (if any).
  [ "$(wc -l < "$path")" -eq 1 ] || return 0
  if [ -d "$prefix" ]; then
    chain_recovery_initial_worker_digest "$id" "$(cat "$path")" >/dev/null
    return
  fi
  chain_recovery_worker_accepted "$id" worker "$ud" &&
    jq -es 'length==1 and .[0].status=="DONE"' "$ud/worker-result.json" >/dev/null || return 1
  mkdir -p "$root" || return 1
  tmp="$(mktemp -d "$root/initial-staging.XXXXXX")" || return 1
  for f in worker-before.tree worker-after.tree worker-result.json; do
    cp -- "$ud/$f" "$tmp/$f" || return 1
  done
  mv -- "$tmp" "$prefix"
}

chain_recovery_initial_worker_digest() { # unit, expected integrated receipt
  local id="$1" expected="$2" root d
  root="$(chain_recovery_answer_dir "$id")" || return 1
  root="$root/initial-worker"
  [ ! -L "$root" ] && [ -d "$root" ] &&
    d="$(chain_recovery_worker_receipt "$id" worker "$root")" &&
    [ "$d" = "$expected" ] &&
    jq -es 'length==1 and .[0].status=="DONE"' "$root/worker-result.json" >/dev/null
}

chain_recovery_answer_initial_current() { # unit, initial receipt or empty
  local id="$1" expected="$2" root
  if [ -n "$expected" ]; then
    chain_recovery_initial_worker_digest "$id" "$expected"
  else
    root="$(chain_recovery_answer_dir "$id")" || return 1
    [ ! -e "$root/initial-worker" ] && [ ! -L "$root/initial-worker" ]
  fi
}

chain_recovery_answer_snapshot() { # unit, event, [expected seal hash]
  local id="$1" event="$2" expected="${3:-}" root meta gap digest gap_binding witness desc
  [[ "$event" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
  root="$(chain_recovery_answer_dir "$id" "${4:-}")" || return 1
  root="$root/answer-$event"
  meta="$root/answer.json"
  [ -d "$root" ] && [ ! -L "$root" ] && [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  [ -z "$expected" ] || [ "$(sha256_stdin < "$meta")" = "$expected" ] || return 1
  gap="$(jq -ers --arg e "$event" '
    select(length==1) | .[0] | select(.version==1 and .event==$e and
      (.previous==null or (.previous|type=="object" and
        (.event|type=="string" and test("^[a-zA-Z0-9_-]+$")) and
        (.sha|type=="string" and test("^[0-9a-f]{64}$"))))) |
    .gap | select(type=="string" and test("^[a-zA-Z0-9_-]+:[0-9a-f]{64}:(worker|test-fix-[0-9]{2})$"))' "$meta")" || return 1
  # Strip the source tag before checking the historical contract binding.
  gap_binding="${gap#*:}"; gap_binding="${gap_binding%:*}"
  [ "${gap%%:*}" = "$event" ] &&
    witness="$(chain_recovery_gap_approval_digest "$event" "$gap_binding")" &&
    jq -es --arg w "$witness" 'length==1 and .[0].question_sha256==$w' "$meta" >/dev/null &&
    chain_recovery_gap_dispatched_current "$id" "$gap" &&
    desc="$(jq -ces 'select(length==1) | .[0].event' "$(chain_recovery_result_dir)/gap-$event.json")" &&
    chain_recovery_gap_predecessors_current "$id" "$desc" &&
    digest="$(chain_recovery_worker_receipt "$id" worker "$root" "$gap")" &&
    jq -es --arg r "$digest" 'length==1 and .[0].receipt==$r' "$meta" >/dev/null &&
    jq -es 'length==1 and .[0].status=="DONE"' "$root/worker-result.json" >/dev/null || return 1
  cat "$meta"
}

chain_recovery_answer_live_digest() { # unit, delivered gap, unsealed receipt digest
  local id="$1" gap="$2" digest="$3" event root meta sha
  event="${gap%%:*}"
  root="$(chain_recovery_answer_dir "$id" "${4:-}")" || return 1
  root="$root/answer-$event"
  meta="$(chain_recovery_answer_snapshot "$id" "$event" "" "${4:-}")" || return 1
  jq -es --arg g "$gap" --arg h "$digest"     'length==1 and .[0].gap==$g and .[0].receipt==$h' <<< "$meta" >/dev/null || return 1
  sha="$(sha256_stdin < "$root/answer.json")" || return 1
  printf '%s\0%s\0' "$digest" "$sha" | sha256_stdin
}

chain_recovery_answer_inventory() { # unit, linked event IDs
  local id="$1" dir path event expected item
  shift
  dir="$(chain_recovery_answer_dir "$id")" || return 1
  for path in "$dir"/answer-*; do
    [ -e "$path" ] || [ -L "$path" ] || continue
    case "${path##*/}" in answer-staging.*) continue;; esac
    event="${path##*/answer-}"
    expected=0
    for item in "$@"; do [ "$item" != "$event" ] || expected=1; done
    [ "$expected" -eq 1 ] || return 1
  done
}

# At this point worker-result may already hold the new result. Verify the
# preceding receipt against its sealed bytes rather than against this slot.
chain_recovery_answer_previous() { # unit
  local id="$1" dir path record gap event meta digest previous_sha
  dir="$(chain_recovery_answer_dir "$id")" || return 1
  path="$(chain_recovery_result_dir)/results/$id/accepted-worker"
  if [ ! -e "$path" ] && [ ! -L "$path" ]; then
    chain_recovery_answer_initial_current "$id" "" &&
      chain_recovery_answer_inventory "$id" || return 1
    printf 'null\n'; return
  fi
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  record="$(sed -n '2p' "$path")" || return 1
  if [ -z "$record" ]; then
    grep -Exq '[0-9a-f]{64}' "$path" && [ "$(wc -l < "$path")" -eq 1 ] &&
      chain_recovery_answer_inventory "$id" &&
      chain_recovery_initial_worker_digest "$id" "$(cat "$path")" || return 1
    printf 'null\n'; return
  fi
  [[ "$record" =~ ^answered-gap:([a-zA-Z0-9_-]+):[0-9a-f]{64}:(worker|test-fix-[0-9][0-9])$ ]] || return 1
  event="${BASH_REMATCH[1]}"; gap="${record#answered-gap:}"
  meta="$(chain_recovery_answer_snapshot "$id" "$event")" &&
    digest="$(jq -er .receipt <<< "$meta")" &&
    digest="$(chain_recovery_answer_live_digest "$id" "$gap" "$digest")" &&
    cmp -s "$path" <(printf '%s\n%s\n' "$digest" "$record") &&
    previous_sha="$(sha256_stdin < "$dir/answer-$event/answer.json")" || return 1
  local first="$event" cur="$event" sha="$previous_sha" seen=() prior
  while [ -n "$cur" ]; do
    for prior in "${seen[@]}"; do [ "$cur" != "$prior" ] || return 1; done
    seen+=("$cur")
    meta="$(chain_recovery_answer_snapshot "$id" "$cur" "$sha")" &&
      cur="$(jq -r '.previous.event // ""' <<< "$meta")" &&
      sha="$(jq -r '.previous.sha // ""' <<< "$meta")" || return 1
  done
  local initial
  initial="$(jq -er '.initial // ""' <<< "$meta")" &&
    chain_recovery_answer_initial_current "$id" "$initial" &&
    chain_recovery_answer_inventory "$id" "${seen[@]}" || return 1
  jq -nc --arg e "$first" --arg h "$previous_sha" '{event:$e,sha:$h}'
}

chain_recovery_answer_seal() { # unit, live unit dir, delivered gap, receipt
  local id="$1" ud="$2" gap="$3" receipt="$4" event dir root previous tmp file initial="" live binding witness
  event="${gap%%:*}"
  dir="$(chain_recovery_answer_dir "$id")" || return 1
  mkdir -p "$dir" || return 1
  root="$dir/answer-$event"
  [ ! -e "$root" ] && [ ! -L "$root" ] || return 1
  previous="$(chain_recovery_answer_previous "$id")" || return 1
  binding="${gap#*:}"; binding="${binding%:*}"
  witness="$(chain_recovery_gap_approval_digest "$event" "$binding")" || return 1
  tmp="$(mktemp -d "$dir/answer-staging.XXXXXX")" || return 1
  for file in worker-before.tree worker-after.tree worker-result.json; do
    cp -- "$ud/$file" "$tmp/$file" || return 1
  done
  if [ "$previous" = null ] && [ -d "$dir/initial-worker" ]; then
    live="$(chain_recovery_result_dir)/results/$id/accepted-worker"
    initial="$(cat "$live")" && chain_recovery_initial_worker_digest "$id" "$initial" || return 1
  fi
  jq -nc --arg e "$event" --arg g "$gap" --arg r "$receipt" --argjson p "$previous" --arg initial "$initial" --arg w "$witness" \
    '{version:1,event:$e,gap:$g,receipt:$r,previous:$p,initial:$initial,question_sha256:$w}' > "$tmp/answer.json" &&
    mv -- "$tmp" "$root"
}

chain_recovery_accept_worker() { # unit, tag, dir, [delivered gap event:contract-binding:source-tag]
  local path receipt tmp event="${4:-}"
  receipt="$(chain_recovery_worker_receipt "$@")" || return 1
  path="$(chain_recovery_result_dir)/results/$1/accepted-$2"
  [ ! -L "$path" ] || return 1
  [ -z "$event" ] || [[ "$event" =~ ^[a-zA-Z0-9_-]+:[0-9a-f]{64}(:worker|:test-fix-[0-9][0-9])?$ ]] || return 1
  if [ -n "$event" ]; then
    [ "$2" = worker ] &&
      chain_recovery_answer_seal "$1" "$3" "$event" "$receipt" &&
      receipt="$(chain_recovery_answer_live_digest "$1" "$event" "$receipt")" || return 1
  fi
  tmp="$(mktemp "$path.XXXXXX")" || return 1
  {
    printf '%s\n' "$receipt"
    [ -z "$event" ] || printf 'answered-gap:%s\n' "$event"
  } > "$tmp" && mv "$tmp" "$path"
}

chain_recovery_worker_accepted() { # unit, tag, dir, [required gap event:contract-binding:source-tag]
  local path receipt record approval_event approval_binding accepted_gap="" event="${4:-}"
  path="$(chain_recovery_result_dir)/results/$1/accepted-$2"
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  record="$(sed -n '2p' "$path")" || return 1
  if [ -n "$record" ]; then
    [[ "$record" =~ ^answered-gap:([a-zA-Z0-9_-]+):([0-9a-f]{64})(:worker|:test-fix-[0-9][0-9])?$ ]] || return 1
    approval_event="${BASH_REMATCH[1]}"; approval_binding="${BASH_REMATCH[2]}"
    chain_recovery_gap_approval_current "$approval_event" "$approval_binding" || return 1
    accepted_gap="${record#answered-gap:}"
  fi
  receipt="$(chain_recovery_worker_receipt "$1" "$2" "$3" "$accepted_gap")" || return 1
  if [ -n "$accepted_gap" ]; then
    [ "$2" = worker ] && receipt="$(chain_recovery_answer_live_digest "$1" "$accepted_gap" "$receipt")" || return 1
  fi
  if [ -n "$event" ]; then
    [[ "$event" =~ ^[a-zA-Z0-9_-]+:[0-9a-f]{64}(:worker|:test-fix-[0-9][0-9])?$ ]] &&
      cmp -s "$path" <(printf '%s\nanswered-gap:%s\n' "$receipt" "$event")
  else
    # One-line receipts remain valid for the normal acceptance check,
    # but never prove that a subsequently approved answer was delivered.
    awk -F: -v digest="$receipt" '
      NR==1 {valid=($0==digest)}
      NR==2 {valid=(valid && $1=="answered-gap" &&
        $2 ~ /^[a-zA-Z0-9_-]+$/ && $3 ~ /^[0-9a-f]+$/ && length($3)==64 &&
        (NF==3 || (NF==4 && $4 ~ /^(worker|test-fix-[0-9][0-9])$/)))}
      END {exit !(valid && NR<=2)}' "$path"
  fi
}

# A worker turn may contribute to the fold only through its immutable
# acceptance receipt. An intentionally skipped UNDECIDED is not a missing,
# malformed, or unaccepted DONE: verify its separately recorded question.
chain_recovery_fold_fix_status() { # unit, dir, worker or numbered tag
  local id="$1" ud="$2" tag="$3" dir src status receipt hash before witness
  dir="$(chain_recovery_result_dir)"
  src="$ud/$tag-result.json"; receipt="$dir/results/$id/accepted-$tag"
  [ -f "$src" ] && [ ! -L "$src" ] || return 1
  status="$(jq -ers 'select(length==1) | .[0].status | select(.=="DONE" or .=="UNDECIDED")' "$src")" || return 1
  if [ "$status" = DONE ]; then
    chain_recovery_worker_accepted "$id" "$tag" "$ud" || return 1
  else
    [ ! -e "$receipt" ] && [ ! -L "$receipt" ] &&
      [ -f "$ud/$tag-after.tree" ] && [ ! -L "$ud/$tag-after.tree" ] || return 1
    hash="$(sha256_stdin < "$src")" && before="$(cat "$ud/$tag-after.tree")" || return 1
    for witness in "$dir"/gap-*.json; do
      chain_recovery_current_gap_witness "$id" "$witness" || continue
      if jq -es --arg p "$CHAIN_RECOVERY_ID" --arg u "$id" --arg r "$src" --arg h "$hash" --arg b "$before" '
        length==1 and (.[0] | .version==1 and .plan_id==$p and .result_sha==$h and
          .event.origin=="worker" and .event.unit_id==$u and .event.result==$r and .event.source_tree==$b)' "$witness" >/dev/null; then
        printf 'UNDECIDED\n'
        return 0
      fi
    done
    return 1
  fi
  printf 'DONE\n'
}

# Determine where an accepted answer belongs among the numbered turns.
chain_recovery_answer_event_ordinal() { # unit, dir, observed retries, event, source tag
  local id="$1" ud="$2" fixes="$3" event="$4" tag="$5" dir witness src hash before i
  dir="$(chain_recovery_result_dir)"
  if [ "$tag" = worker ]; then
    tag="$(chain_recovery_gap_numbered_ancestor "$id" "$ud" "$event")" || return 1
  else
    witness="$dir/gap-$event.json"
    src="$ud/$tag-result.json"
    chain_recovery_current_gap_witness "$id" "$witness" &&
      [ -f "$src" ] && [ ! -L "$src" ] &&
      [ -f "$ud/$tag-after.tree" ] && [ ! -L "$ud/$tag-after.tree" ] &&
      jq -es 'length==1 and .[0].status=="UNDECIDED"' "$src" >/dev/null || return 1
    hash="$(sha256_stdin < "$src")" && before="$(cat "$ud/$tag-after.tree")" || return 1
    jq -es --arg p "$CHAIN_RECOVERY_ID" --arg e "$event" --arg u "$id" --arg r "$src" --arg h "$hash" --arg b "$before" '
      length==1 and (.[0] | .version==1 and .plan_id==$p and .result_sha==$h and
        .event.event_id==$e and .event.origin=="worker" and .event.unit_id==$u and
        .event.result==$r and .event.source_tree==$b)' "$witness" >/dev/null || return 1
  fi
  if [ -z "$tag" ]; then printf '0
'; return; fi
  [[ "$tag" =~ ^test-fix-([0-9][0-9])$ ]] || return 1
  i="$((10#${BASH_REMATCH[1]}))"
  [ "$i" -gt 0 ] && [ "$i" -le "$fixes" ] || return 1
  printf '%s\n' "$i"
}

# Walk the receipt-bound history and return oldest first. Each prior link
# identifies exact bytes rather than inferring past answers from a glob.
chain_recovery_answer_history() { # unit, dir, observed retries, head event
  local id="$1" ud="$2" fixes="$3" event="$4" root meta sha="" gap tag ord last="$3" i
  local records=() seen=() prior
  root="$(chain_recovery_answer_dir "$id")" || return 1
  while [ -n "$event" ]; do
    for prior in "${seen[@]}"; do [ "$event" != "$prior" ] || return 1; done
    seen+=("$event")
    meta="$(chain_recovery_answer_snapshot "$id" "$event" "$sha")" &&
      gap="$(jq -er .gap <<< "$meta")" &&
      tag="${gap##*:}" &&
      ord="$(chain_recovery_answer_event_ordinal "$id" "$ud" "$fixes" "$event" "$tag")" || return 1
    [ "$ord" -le "$last" ] || return 1
    last="$ord"
    records+=("$ord"$'\t'"$root/answer-$event/worker-result.json")
    event="$(jq -r '.previous.event // ""' <<< "$meta")" &&
      sha="$(jq -r '.previous.sha // ""' <<< "$meta")" || return 1
  done
  chain_recovery_answer_inventory "$id" "${seen[@]}" || return 1
  local initial
  initial="$(jq -er '.initial // ""' <<< "$meta")" || return 1
  chain_recovery_answer_initial_current "$id" "$initial" || return 1
  if [ -n "$initial" ]; then
    printf '0\t%s\n' "$root/initial-worker/worker-result.json"
  fi
  for ((i=${#records[@]}-1; i>=0; i--)); do printf '%s\n' "${records[$i]}"; done
}

# Compatibility helper for existing inspection. The execution fold uses
# the entire history, not just the latest answer's ordinal.
chain_recovery_answer_fix_ordinal() { # unit, dir, observed retries
  local id="$1" ud="$2" fixes="$3" path record history
  path="$(chain_recovery_result_dir)/results/$id/accepted-worker"
  chain_recovery_worker_accepted "$id" worker "$ud" || return 1
  record="$(sed -n '2p' "$path")" || return 1
  if [[ "$record" =~ ^answered-gap:([a-zA-Z0-9_-]+): ]]; then
    history="$(chain_recovery_answer_history "$id" "$ud" "$fixes" "${BASH_REMATCH[1]}")" || return 1
    tail -n1 <<< "$history" | cut -f1
  else
    printf '0
'
  fi
}

chain_recovery_validated_context_inputs() { # unit, dir, observed retries
  local id="$1" ud="$2" fixes="$3" head record history i tag status n f
  local inputs=() ordinals=() answers=() j=0
  head="$(chain_recovery_result_dir)/results/$id/accepted-worker"
  chain_recovery_worker_accepted "$id" worker "$ud" &&
    jq -es 'length==1 and .[0].status=="DONE"' "$ud/worker-result.json" >/dev/null &&
    chain_recovery_numbered_acceptances_current "$id" "$ud" "$fixes" || return 1
  record="$(sed -n '2p' "$head")" || return 1
  if [[ "$record" =~ ^answered-gap:([a-zA-Z0-9_-]+): ]]; then
    history="$(chain_recovery_answer_history "$id" "$ud" "$fixes" "${BASH_REMATCH[1]}")" &&
      [ -n "$history" ] || return 1
    while IFS=$'\t' read -r n f; do ordinals+=("$n"); answers+=("$f"); done <<< "$history"
  else
    chain_recovery_answer_inventory "$id" || return 1
    inputs+=("$ud/worker-result.json")
  fi
  for ((i=0; i<=fixes; i++)); do
    if [ "$i" -ne 0 ]; then
      tag="test-fix-$(printf '%02d' "$i")"
      status="$(chain_recovery_fold_fix_status "$id" "$ud" "$tag")" || return 1
      if [ "$status" = DONE ]; then inputs+=("$ud/$tag-result.json"); fi
      [ "$status" = DONE ] || [ "${#answers[@]}" -gt 0 ] || return 1
    fi
    while [ "$j" -lt "${#answers[@]}" ] && [ "${ordinals[$j]}" = "$i" ]; do
      inputs+=("${answers[$j]}"); j=$((j+1))
    done
  done
  [ "$j" -eq "${#answers[@]}" ] || return 1
  printf '%s\n' "${inputs[@]}"
}

# Compare the live and already-retired halves to the sealed preapproval
# bytes, before advancing a partial move. Only names in the attempt namespace
# are read; this never extracts model-supplied paths to the worktree.
chain_recovery_retirement_inventory_valid() {
  local unit="$1" live="$2" retired="$3" archive="$4" name p f expected actual
  (
    set -o pipefail
    {
      tar -tf "$archive" || exit 1
      for p in "$live" "$retired"; do
        [ ! -L "$p" ] || exit 1
        for f in "$p"/*; do
          [ -e "$f" ] || [ -L "$f" ] || continue
          printf 'units/%s/%s\n' "$unit" "${f##*/}"
        done
      done
    } | LC_ALL=C sort -u | while IFS= read -r name; do
      [[ "$name" == "units/$unit/"* ]] || continue
      name="${name#units/$unit/}"
      case "$name" in
        before.tree|done.json|done-tree.json|worker-before.tree|worker-after.tree|worker-result.json|test-fix-*-before.tree|test-fix-*-after.tree|test-fix-*-result.json) ;;
        *) continue;;
      esac
      [[ "$name" != */* ]] || exit 1
      f="$live/$name"
      [ ! -L "$f" ] && [ ! -L "$retired/$name" ] || exit 1
      if [ -e "$retired/$name" ]; then
        [ ! -e "$f" ] || exit 1
        f="$retired/$name"
      fi
      [ -f "$f" ] || exit 1
      expected="$(set -o pipefail; tar -xOf "$archive" "units/$unit/$name" | sha256_stdin)" || exit 1
      actual="$(sha256_stdin < "$f")" && [ "$actual" = "$expected" ] || exit 1
    done
  )
}

chain_recovery_retire_attempt() { # unit id; active already preserved both trees and evidence
  local id="$1" dir="$WORK_DIR/units/$1" dest f entry
  dest="$(chain_recovery_result_dir)/results/$id"
  [ ! -L "$dir" ] && [ ! -L "$dest" ] || return 1
  if [ -e "$dest/attempt.ready" ] || [ -L "$dest/attempt.ready" ]; then
    chain_recovery_attempt_phase "$id" attempt.ready
    return
  fi
  if ! chain_recovery_attempt_phase "$id" retirement.started; then
    local planned actual action
    action="$(chain_recovery_action "$id")" || return 1
    case "$action" in
      rerun|revalidate)
        local text="$dest/text-started.json"
        if [ "$action" = rerun ] && [ -f "$text" ] && [ ! -L "$text" ] && [ -f "$dir/worker-rerun-owed.json" ] &&
           jq -es --slurpfile start "$text" --slurpfile owed "$dir/worker-rerun-owed.json" '
             any(.[]; .requires_worker==true and .reverify_approval_sha256==$start[0].approval and
               .reverify_prior_done_sha256==$start[0].old_done and .n>$start[0].ordinal and
               .reverify_contract==$owed[0].unit_contract_fingerprint)' "$dir/targeted-test.history.jsonl" >/dev/null; then
          actual="$(chain_recovery_done_evidence "$id" before-text-check)" || return 1
        else
          actual="$(chain_recovery_done_evidence "$id")" || return 1
        fi;;
      resume) actual="$(chain_recovery_wip_evidence "$id")" || return 1;;
      *) return 1;;
    esac
    planned="$(jq -er --arg id "$id" '.units[] | select(.id == $id) | .prior_evidence' <<< "$CHAIN_RECOVERY_PLAN")" || return 1
    [ "$planned" = "$actual" ] || return 1
  fi
  # An outstanding native request still owns these attempt files.
  [ ! -e "$(native_pending_file)" ] && [ ! -L "$(native_pending_file)" ] || return 1
  (
    set -e
    umask 077
    chain_recovery_attempt_mark "$id" retirement.started || exit 1
    [ ! -L "$dest/retired" ] && mkdir -p "$dest/retired" || exit 1
    chain_recovery_retirement_inventory_valid "$id" "$dir" "$dest/retired" "$(chain_recovery_result_dir)/unit-evidence.tar" || exit 1
    # Move only the old attempt namespace. Preserve the current contract
    # snapshot, numbered test logs and worker failure obligations in place.
    for f in "$dir"/before.tree "$dir"/done.json "$dir"/done-tree.json "$dir"/worker-before.tree "$dir"/worker-after.tree \
        "$dir"/worker-result.json "$dir"/test-fix-*-before.tree "$dir"/test-fix-*-after.tree "$dir"/test-fix-*-result.json; do
      [ ! -L "$f" ] || exit 1
      [ -e "$f" ] || continue
      [ -f "$f" ] || exit 1
      entry="$dest/retired/${f##*/}"
      [ ! -e "$entry" ] && [ ! -L "$entry" ] || exit 1
      mv "$f" "$entry" || exit 1
    done
    chain_recovery_retirement_inventory_valid "$id" "$dir" "$dest/retired" "$(chain_recovery_result_dir)/unit-evidence.tar" || exit 1
    chain_recovery_attempt_mark "$id" attempt.ready
  )
}

# A late deterministic failure on a unit whose approved action already
# allows worker repair receives one more scoped attempt. Preserve both the
# old source tree and its entire attempt record before moving any of it.
chain_recovery_late_repair_unused() { # unit whose action authorizes a worker and whose single final repair is left
  local late="$(chain_recovery_result_dir)/results/$1/late.json"
  case "$(chain_recovery_action "$1")" in rerun|revalidate|resume|continue) ;; *) return 1;; esac
  jq -e --arg u "$1" 'if .version == 2 then .grants[$u].final_repair == 1 else .final_repair_limit == 1 end' <<< "$CHAIN_RECOVERY_PLAN" >/dev/null &&
    [ ! -e "$late" ] && [ ! -L "$late" ]
}

# Worker and test-fix turns of the unit's current attempt. A delivered answer reuses
# the worker slot, so its dispatch record counts as a turn of its own.
chain_recovery_attempt_turns() { # unit
  local id="$1" dir f turns=0 event earlier='{}'
  dir="$(chain_recovery_result_dir)"
  for f in "$WORK_DIR/units/$id"/worker-before.tree "$WORK_DIR/units/$id"/test-fix-[0-9][0-9]-before.tree; do
    [ ! -e "$f" ] || turns=$((turns + 1))
  done
  if chain_recovery_attempt_phase "$id" late.ready; then earlier="$(jq -c '.previous_gap_witnesses // {}' "$dir/results/$id/late.json")" || return 1; fi
  for f in "$dir"/dispatched-gap-*; do
    [ -f "$f" ] || continue
    [[ "$(cat "$f")" == "$CHAIN_RECOVERY_ID:$id:"* ]] || continue
    event="gap-${f##*/dispatched-gap-}.json"
    jq -e --arg e "$event" 'has($e)' <<< "$earlier" >/dev/null || turns=$((turns + 1))
  done
  printf '%s\n' "$turns"
}

chain_recovery_budget_exhausted() { # unit, test_executed, test_result or '', evidence...; records the verdict for the stop that follows
  local id="$1"
  shift
  chain_recovery_decide "$id" initial REPLAN_REQUIRED BUDGET_EXHAUSTED "$@" || :
  FEATURE_RESULT_RECOVERY="$CHAIN_RECOVERY_VERDICT_JSON"
}

chain_recovery_dispatch_permitted() { # as chain_recovery_budget_exhausted; 0 one more turn is granted
  local grant turns
  jq -e '.version == 2' <<< "$CHAIN_RECOVERY_PLAN" >/dev/null || return 0
  if grant="$(jq -er --arg u "$1" '.grants[$u].worker_calls' <<< "$CHAIN_RECOVERY_PLAN")" && turns="$(chain_recovery_attempt_turns "$1")" && [ "$turns" -lt "$grant" ]; then return 0; fi
  chain_recovery_budget_exhausted "$@"
  return 1
}

chain_recovery_authorize_late() { # id, failure directory, final source tree
  local id="$1" failed="$2/revalidate-failed.json" tree="$3" dest old temp inputs old_worker="" had_attempt=false witnesses='{}' witness digest
  dest="$(chain_recovery_result_dir)/results/$id"
  chain_recovery_late_repair_unused "$id" && [ -f "$failed" ] && [ ! -L "$failed" ] || return 1
  old="$(chain_recovery_done_evidence "$id")" && inputs="$(chain_recovery_live_ignored_sha "$id")" || return 1
  if chain_recovery_attempt_phase "$id" attempt.ready; then had_attempt=true; fi
  jq -es --arg p "$CHAIN_RECOVERY_ID" --arg u "$id" --arg e "$old" --arg t "$tree" --arg i "$inputs" '
    length==1 and (.[0] | .id==$p and .unit==$u and .prior_evidence==$e and .tree==$t and .ignored_inputs_sha256==$i and
    (.reason=="unit-check" or .reason=="targeted-test"))' "$failed" >/dev/null || return 1
  [ ! -L "$dest/accepted-worker" ] || return 1
  if [ -f "$dest/accepted-worker" ]; then old_worker="$(sha256_stdin < "$dest/accepted-worker")" || return 1; fi
  for witness in "$(chain_recovery_result_dir)"/gap-*.json; do
    chain_recovery_current_gap_witness "$id" "$witness" || continue
    digest="$(sha256_stdin < "$witness")" &&
      witnesses="$(jq -c --arg k "${witness##*/}" --arg h "$digest" '.+{($k):$h}' <<< "$witnesses")" || return 1
  done
  temp="$(mktemp -d "$dest/late-prepare.XXXXXX")" || return 1
  tar -cf "$temp/units.tar" -C "$WORK_DIR" "units/$id" || return 1
  [ "$old" = "$(chain_recovery_done_evidence "$id")" ] &&
    [ "$tree" = "$(snapshot_worktree_tree)" ] && [ "$inputs" = "$(chain_recovery_live_ignored_sha "$id")" ] || return 1
  [ ! -e "$dest/late-evidence.tar" ] && [ ! -L "$dest/late-evidence.tar" ] ||
    mv "$dest/late-evidence.tar" "$temp/unpublished.tar" || return 1
  mv "$temp/units.tar" "$dest/late-evidence.tar" || return 1
  jq -nc --arg p "$CHAIN_RECOVERY_ID" --arg u "$id" --arg t "$tree" --arg e "$old" \
    --arg s "$(sha256_stdin < "$dest/late-evidence.tar")" --arg i "$inputs" --argjson had "$had_attempt" --arg wr "$old_worker" --argjson gw "$witnesses" \
    '{id:$p,unit:$u,tree:$t,done_evidence:$e,archive_sha:$s,ignored_inputs_sha256:$i,previous_attempt_ready:$had,previous_worker_receipt:$wr,previous_gap_witnesses:$gw}' > "$temp/receipt" &&
    ln "$temp/receipt" "$dest/late.json"
}

chain_recovery_late_archive_valid() {
  local id="$1" dest archive sha
  dest="$(chain_recovery_result_dir)/results/$id"
  archive="$dest/late-evidence.tar"
  [ -f "$dest/late.json" ] && [ ! -L "$dest/late.json" ] &&
    [ -f "$archive" ] && [ ! -L "$archive" ] || return 1
  sha="$(sha256_stdin < "$archive")" || return 1
  jq -es --arg p "$CHAIN_RECOVERY_ID" --arg u "$id" --arg s "$sha" '
    length==1 and (.[0] | .id==$p and .unit==$u and .archive_sha==$s)' "$dest/late.json" >/dev/null
}

# An ignored file may change after we recorded the failure but before old
# attempt files are touched. Do not use that failure as worker authority.
# A current PASS resolves the obligation for this exact source/input snapshot
# while leaving every former observation and the old DONE intact.
chain_recovery_late_pass_receipt() { # unit, file, expected tree, expected inputs, done evidence
  local id="$1" record="$2" tree="$3" inputs="$4" prior="$5" path sha
  [ ! -L "${record%/*}" ] && [ -f "$record" ] && [ ! -L "$record" ] || return 1
  path="$(jq -esr --arg p "$CHAIN_RECOVERY_ID" --arg u "$id" --arg t "$tree" --arg i "$inputs" --arg e "$prior" "$CHAIN_RECOVERY_RECEIPT_JQ"'
    select(length==1) | .[0] | select(receipt_fields and .id==$p and .unit==$u and .tree==$t and .ignored_inputs_sha256==$i
      and .done_evidence==$e and .verdict=="PASS") | .targeted_test_log | strings' "$record")" || return 1
  sha="$(jq -er '.targeted_test_log_sha256' "$record")" || return 1
  [[ "${path%/*}" == "$WORK_DIR/units/$id" && "${path##*/}" == targeted-test-*.log ]] &&
    [ -f "$path" ] && [ ! -L "$path" ] && [ "$sha" = "$(sha256_stdin < "$path")" ]
}

chain_recovery_late_pass_current() { # id, result directory
  local id="$1" tree inputs prior
  tree="$(snapshot_worktree_tree)" && inputs="$(chain_recovery_live_ignored_sha "$id")" &&
    prior="$(chain_recovery_done_evidence "$id")" || return 1
  chain_recovery_late_pass_receipt "$id" "$2/late-recheck-$tree-$inputs/revalidate.json" "$tree" "$inputs" "$prior"
}

# A recovered baseline can be provisional again after subsequent authorized
# work. Use its durable PASS to traverse only proven progress/accepted output.
# New calls and final completion still need a PASS on the current context.
chain_recovery_late_pass_provisional() { # id, result directory; 1 no usable PASS, 2 a snapshot or read failed without an answer
  local id="$1" dest="$2" file phase tree inputs prior current progress next found=0
  current="$(snapshot_worktree_tree)" || return 2
  progress="$(chain_recovery_progress_tree)" || return "$?"
  prior="$(chain_recovery_done_evidence "$id")" || return 1
  if [ "$current" != "$progress" ]; then
    for next in $(unit_ids); do
      [ "$next" != "$id" ] || { found=1; continue; }
      if [ "$found" = 1 ] &&
         { chain_recovery_accepted_successor "$next" "$progress" "$current" ||
           chain_recovery_worker_gap_current "$next"; }; then found=2; break; fi
    done
    [ "$found" = 2 ] || return 1
  fi
  for file in "$dest"/late-recheck-*/revalidate.json; do
    phase="${file%/*}"; phase="${phase##*/}"
    [[ "$phase" =~ ^late-recheck-([a-f0-9]{40,64})-([a-f0-9]{64})$ ]] || continue
    tree="${BASH_REMATCH[1]}"; inputs="${BASH_REMATCH[2]}"
    [ "$tree" != "$current" ] || continue
    chain_recovery_late_pass_receipt "$id" "$file" "$tree" "$inputs" "$prior" &&
      chain_recovery_receipt_inputs "$id" "$file" && return 0
  done
  return 1
}

# The new-call receipt binds both the checked tree and ignored inputs. A
# repair selected earlier in the chain can legitimately advance the tree.
chain_recovery_late_dispatch_tree() { # unit
  local id="$1" proof="$(chain_recovery_result_dir)/results/$1/late-dispatch"
  [ -f "$proof" ] && [ ! -L "$proof" ] &&
    jq -esr --arg p "$CHAIN_RECOVERY_ID" --arg u "$id" '
      select(length==1) | .[0] | select(.id==$p and .unit==$u) |
      .tree | select(type=="string" and test("^[a-f0-9]{40,64}$"))' "$proof"
}

chain_recovery_late_dispatch_current() { # unit[, already-sampled tree]
  local id="$1" tree="${2:-}" proof inputs authorized
  proof="$(chain_recovery_result_dir)/results/$id/late-dispatch"
  authorized="$(chain_recovery_late_dispatch_tree "$id")" || return 1
  [ -n "$tree" ] || tree="$(snapshot_worktree_tree)" || return 1
  [ "$authorized" = "$tree" ] && inputs="$(chain_recovery_live_ignored_sha "$id")" &&
    jq -es --arg i "$inputs" 'length==1 and .[0].ignored_inputs_sha256==$i' "$proof" >/dev/null
}

chain_recovery_late_source_current() { # allow only the current verified progress tree; 1 mismatch, 2 no answer
  local tree="$1" progress live
  chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || return "$?"
  progress="$(chain_recovery_progress_tree)" || return "$?"
  live="$(snapshot_worktree_tree)" || return 2
  [ "$tree" = "$progress" ] && [ "$tree" = "$live" ]
}

# An interrupted retirement is reversible metadata, unlike a dispatched
# worker. Restore only the sealed old records before testing changed inputs.
# Every original byte remains in the archive; never rewrite worktree or index.
chain_recovery_unretire_late() { # id, late result directory, unit dir
  local id="$1" dest="$2" ud="$3" old="$2/late-retired" f dst
  chain_recovery_late_archive_valid "$id" || return 1
  [ ! -e "$(native_pending_file)" ] && [ ! -L "$(native_pending_file)" ] || return 1
  [ ! -L "$old" ] || return 1
  local tree discard
  tree="$(snapshot_worktree_tree)" && chain_recovery_late_source_current "$tree" || return 1
  if ! chain_recovery_attempt_phase "$id" late-unretiring; then
    if chain_recovery_attempt_phase "$id" late.ready; then
      # Once retirement committed, any live pre-call marker belongs to
      # the new attempt and can mean it already dispatched.
      for f in "$ud"/worker-before.tree "$ud"/test-fix-*-before.tree; do
        [ ! -e "$f" ] && [ ! -L "$f" ] || return 1
      done
    fi
    chain_recovery_attempt_mark "$id" late-unretiring || return 1
  fi
  if chain_recovery_attempt_phase "$id" late.ready &&
     { [ -e "$old/before.tree" ] || [ -L "$old/before.tree" ]; } &&
     { [ -e "$ud/before.tree" ] || [ -L "$ud/before.tree" ]; }; then
    # run_unit may have written its new starting tree without making a
    # request. Archive that exact generated marker, not the old proof.
    local dispatch_tree
    dispatch_tree="$(chain_recovery_late_dispatch_tree "$id")" &&
      [ ! -L "$ud/before.tree" ] && [ -f "$ud/before.tree" ] &&
      cmp -s "$ud/before.tree" <(printf '%s\n' "$dispatch_tree") || return 1
    discard="$(mktemp -d "$dest/late-unused.XXXXXX")" &&
      mv "$ud/before.tree" "$discard/before.tree" || return 1
  fi
  chain_recovery_retirement_inventory_valid "$id" "$ud" "$old" "$dest/late-evidence.tar" || return 1
  for f in "$old"/*; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    case "${f##*/}" in
      accepted-worker|accepted-test-fix-*) dst="$dest/${f##*/}";;
      before.tree|done.json|done-tree.json|worker-before.tree|worker-after.tree|worker-result.json|test-fix-*-before.tree|test-fix-*-after.tree|test-fix-*-result.json)
        dst="$ud/${f##*/}";;
      *) return 1;;
    esac
    [ -f "$f" ] && [ ! -L "$f" ] && [ ! -e "$dst" ] && [ ! -L "$dst" ] && mv "$f" "$dst" || return 1
  done
  if jq -e '.previous_attempt_ready==false' "$dest/late.json" >/dev/null; then
    rm -f -- "$dest/attempt.ready" || return 1
  else
    jq -e '.previous_attempt_ready==true' "$dest/late.json" >/dev/null || return 1
  fi
  rm -f -- "$dest/late.ready" "$dest/late-dispatch" &&
    { [ ! -d "$old" ] || rmdir "$old"; } && rm -f -- "$dest/late-unretiring"
}

# 0 the repair may start, 3 a recheck on new inputs passed, 1 mismatch, 2 no answer or a recorded stop verdict
chain_recovery_start_late() { # restartable archive of an explicitly authorized late attempt
  local id="$1" ud="$WORK_DIR/units/$1" dest retired f target tree inputs proof rc=0
  dest="$(chain_recovery_result_dir)/results/$id"
  retired="$dest/late-retired"
  chain_recovery_late_archive_valid "$id" || return 1
  if chain_recovery_attempt_phase "$id" late-unretiring; then
    chain_recovery_unretire_late "$id" "$dest" "$ud" || return 1
  elif chain_recovery_attempt_phase "$id" late.ready; then
    # Existing accepted output, unlike a new call, must be resumed into
    # checks with the inputs named by that output, not the pre-call set.
    native_worker_pending "$id" && return 0
    chain_recovery_worker_gap_current "$id" && return 0
    local before current
    before="$(chain_recovery_progress_tree)" || return "$?"
    current="$(snapshot_worktree_tree)" || return 2
    if chain_recovery_accepted_successor "$id" "$before" "$current" ||
       chain_recovery_late_dispatch_current "$id"; then return 0; fi
    chain_recovery_unretire_late "$id" "$dest" "$ud" || return 1
  elif { [ -e "$dest/late-dispatch" ] || [ -L "$dest/late-dispatch" ]; } &&
      ! chain_recovery_late_dispatch_current "$id"; then
    # Retirement might have moved only part of its inventory.
    chain_recovery_unretire_late "$id" "$dest" "$ud" || return 1
  fi
  [ ! -e "$(native_pending_file)" ] && [ ! -L "$(native_pending_file)" ] || return 1
  tree="$(snapshot_worktree_tree)" || return 2
  chain_recovery_late_source_current "$tree" || return "$?"
  inputs="$(chain_recovery_live_ignored_sha "$id")" || return 2
  if [ -e "$dest/late-dispatch" ] || [ -L "$dest/late-dispatch" ]; then
    chain_recovery_late_dispatch_current "$id" "$tree" || return 1
  else
    if ! jq -e --arg t "$tree" --arg i "$inputs" '.tree==$t and .ignored_inputs_sha256==$i' "$dest/late.json" >/dev/null; then
      [ ! -e "$retired" ] && [ ! -L "$retired" ] || return 1
      chain_recovery_revalidate "$id" "late-recheck-$tree-$inputs" || rc=$?
      case "$rc" in
        0) chain_recovery_late_pass_current "$id" "$dest" && return 3; return 1;;
        1) :;; # A fresh failure can use the same scoped one-attempt authority.
        *) return 2;;
      esac
    fi
    chain_recovery_late_source_current "$tree" &&
      [ "$inputs" = "$(chain_recovery_live_ignored_sha "$id")" ] || return 1
    proof="$(mktemp "$dest/dispatch.XXXXXX")" &&
      jq -nc --arg p "$CHAIN_RECOVERY_ID" --arg u "$id" --arg t "$tree" --arg i "$inputs" \
        '{id:$p,unit:$u,tree:$t,ignored_inputs_sha256:$i}' > "$proof" &&
      ln "$proof" "$dest/late-dispatch" || return 1
  fi
  [ ! -L "$retired" ] && mkdir -p "$retired" || return 1
  chain_recovery_retirement_inventory_valid "$id" "$ud" "$retired" "$dest/late-evidence.tar" || return 1
  for f in "$ud"/before.tree "$ud"/done.json "$ud"/done-tree.json "$ud"/worker-before.tree "$ud"/worker-after.tree \
      "$ud"/worker-result.json "$ud"/test-fix-*-before.tree "$ud"/test-fix-*-after.tree "$ud"/test-fix-*-result.json \
      "$dest"/accepted-worker "$dest"/accepted-test-fix-*; do
    [ ! -L "$f" ] || return 1
    [ -e "$f" ] || continue
    target="$retired/${f##*/}"
    [ -f "$f" ] && [ ! -e "$target" ] && [ ! -L "$target" ] && mv "$f" "$target" || return 1
  done
  chain_recovery_retirement_inventory_valid "$id" "$ud" "$retired" "$dest/late-evidence.tar" &&
    chain_recovery_attempt_mark "$id" attempt.ready && chain_recovery_attempt_mark "$id" late.ready
}

# Why a unit is not a reuse candidate, for the caller that records the verdict.
chain_recovery_why() { # verdict, reason, evidence... ; returns the candidacy code: 1 rerun, 2 not decidable
  CHAIN_RECOVERY_WHY="$1" CHAIN_RECOVERY_WHY_REASON="$2"
  shift 2
  CHAIN_RECOVERY_WHY_EVIDENCE=("$@")
  [ "$CHAIN_RECOVERY_WHY" != RERUN_REQUIRED ] || return 1
  return 2
}

# Recorded trees live in the repository; the sealed pack is the second store.
chain_recovery_tree_required() { # tree id, the record naming it; 0 stored, 2 otherwise
  local rc=0
  git cat-file -e "$1" 2>/dev/null || rc=$?
  if [ "$rc" = 1 ]; then
    rc=0; chain_recovery_bare_git "$(chain_recovery_result_dir)/repo" cat-file -e "$1" 2>/dev/null || rc=$?
  fi
  case "$rc" in
    0) return 0;;
    1) chain_recovery_why BLOCKED_UNSAFE EVIDENCE_OBJECT_MISSING "$2";;
    *) chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$2";;
  esac
}

# Read-only git over both stores; nothing is copied between them.
chain_recovery_both_stores_git() {
  GIT_ALTERNATE_OBJECT_DIRECTORIES="$PWD/$(chain_recovery_result_dir)/repo/objects" git "$@"
}

chain_recovery_tree_delta() { # before, after, [diff filter] → JSON array of paths
  (set -o pipefail
    chain_recovery_both_stores_git diff --name-only -z --no-renames ${3:+"--diff-filter=$3"} "$1" "$2" -- |
      jq -Rsc 'split("\u0000") | map(select(length > 0))')
}

# A failed tree read is unsafe only when an object below a recorded tree is
# provably in neither store. Anything else gave no answer.
chain_recovery_tree_read_failed() { # evidence, tree ids...
  local evidence="$1" tree listing
  shift
  for tree in "$@"; do
    listing="$(chain_recovery_both_stores_git rev-list --objects --missing=print --no-object-names "$tree" 2>/dev/null)" || continue
    if grep -q '^?' <<< "$listing"; then chain_recovery_why BLOCKED_UNSAFE EVIDENCE_OBJECT_MISSING "$evidence"; return; fi
  done
  chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$evidence"
}

# The change a completed unit delivered, as "<before tree> <DONE tree>" in
# CHAIN_RECOVERY_CHANGE. Only the sealed records that the approved plan bound count:
# their digest is the plan's prior_evidence, computed as chain_recovery_done_evidence does.
# The archive hash was verified on entry, so a proven change is kept for the rest of the run.
chain_recovery_sealed_change() { # completed unit; 0 accepted, 1 not proven, 2 not decidable
  local id="$1" archive members name digest digests=() planned done_record done_tree before
  archive="$(chain_recovery_result_dir)/unit-evidence.tar"
  CHAIN_RECOVERY_CHANGE="$(sed -n "s/^$CHAIN_RECOVERY_ID $id //p" <<< "${CHAIN_RECOVERY_CHANGES:-}")"
  [ -z "$CHAIN_RECOVERY_CHANGE" ] || return 0
  planned="$(jq -r --arg u "$id" '.units[] | select(.id == $u and .prior_done != null) | .prior_evidence // ""' <<< "$CHAIN_RECOVERY_PLAN")" &&
    members="$(tar -tf "$archive")" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$archive"; return; }
  for name in done.json done-tree.json before.tree worker-result.json context-updates.json worker-rerun-owed.json scope.json; do
    digest=missing
    if grep -qxF -- "units/$id/$name" <<< "$members"; then
      digest="$(set -o pipefail; tar -xOf "$archive" "units/$id/$name" | sha256_stdin)" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$archive"; return; }
    else
      case "$name" in done.json|done-tree.json|before.tree) chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$archive" "$WORK_DIR/units/$id/$name"; return;; esac
    fi
    digests+=("$digest")
  done
  [ -n "$planned" ] && [ "$planned" = "$(printf '%s\0' "${digests[@]}" | sha256_stdin)" ] ||
    { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$archive" "$WORK_DIR/units/$id/done.json"; return; }
  done_record="$(tar -xOf "$archive" "units/$id/done.json")" && done_tree="$(tar -xOf "$archive" "units/$id/done-tree.json")" &&
    before="$(tar -xOf "$archive" "units/$id/before.tree")" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$archive"; return; }
  done_tree="$(jq -ern --arg u "$id" --argjson d "$done_record" --argjson t "$done_tree" '
    select($d.worker_status == "DONE" and $d.targeted_test_status == "PASS" and $d.unit_id == $u
      and ($d.completed_at | type == "string" and length > 0)
      and $t.version == 1 and $t.unit_id == $u and $t.completed_at == $d.completed_at) | $t.tree | strings' 2>/dev/null)" &&
    [[ "$before" =~ ^[0-9a-f]{40,64}$ && "$done_tree" =~ ^[0-9a-f]{40,64}$ ]] ||
    { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$archive" "$WORK_DIR/units/$id/done-tree.json"; return; }
  chain_recovery_tree_required "$before" "$WORK_DIR/units/$id/before.tree" &&
    chain_recovery_tree_required "$done_tree" "$WORK_DIR/units/$id/done-tree.json" || return "$?"
  CHAIN_RECOVERY_CHANGE="$before $done_tree"
  CHAIN_RECOVERY_CHANGES="${CHAIN_RECOVERY_CHANGES:-}$CHAIN_RECOVERY_ID $id $CHAIN_RECOVERY_CHANGE"$'\n'
}

# Follow a unit that was in progress at approval through its recorded attempts.
# An attempt that changed nothing adds no link; one that changed the tree needs a DONE result.
chain_recovery_sealed_attempts() { # unit, tree before it; the tree after it is left in CHAIN_RECOVERY_CHANGE
  local id="$1" end="$2" archive members tag before="" after result
  archive="$(chain_recovery_result_dir)/unit-evidence.tar"
  members="$(tar -tf "$archive")" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$archive"; return; }
  if grep -qxF -- "units/$id/before.tree" <<< "$members"; then
    before="$(tar -xOf "$archive" "units/$id/before.tree")" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$archive"; return; }
  fi
  [ "$before" = "$end" ] || { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$archive" "$WORK_DIR/units/$id/before.tree"; return; }
  for tag in worker $(sed -nE "s#^units/$id/(test-fix-[0-9][0-9])-after[.]tree\$#\1#p" <<< "$members" | LC_ALL=C sort); do
    grep -qxF -- "units/$id/$tag-after.tree" <<< "$members" || continue
    grep -qxF -- "units/$id/$tag-before.tree" <<< "$members" ||
      { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$archive" "$WORK_DIR/units/$id/$tag-before.tree"; return; }
    before="$(tar -xOf "$archive" "units/$id/$tag-before.tree")" && after="$(tar -xOf "$archive" "units/$id/$tag-after.tree")" ||
      { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$archive"; return; }
    [[ "$after" =~ ^[0-9a-f]{40,64}$ ]] && [ "$before" = "$end" ] ||
      { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$archive" "$WORK_DIR/units/$id/$tag-before.tree"; return; }
    [ "$after" != "$before" ] || continue
    result=""
    if grep -qxF -- "units/$id/$tag-result.json" <<< "$members"; then
      result="$(tar -xOf "$archive" "units/$id/$tag-result.json")" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$archive"; return; }
    fi
    jq -es 'length == 1 and .[0].status == "DONE"' <<< "$result" >/dev/null 2>&1 ||
      { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$archive" "$WORK_DIR/units/$id/$tag-result.json"; return; }
    chain_recovery_tree_required "$after" "$WORK_DIR/units/$id/$tag-after.tree" || return "$?"
    end="$after"
  done
  CHAIN_RECOVERY_CHANGE="$end"
}

# Every change after this unit's DONE must be an accepted one, linked by equal
# tree ids from that DONE through the approved tree to the current progress.
# Logs, commit messages, rename detection and patch shape never fill a gap.
chain_recovery_lineage_proven() { # unit, current tree; 0 proven, 1 not proven, 2 not decidable
  local id="$1" current="$2" dir unit state end="" progress
  dir="$(chain_recovery_result_dir)"
  # Missing history permits a rerun only on a source this generation accounts
  # for, so an unexplained change after approval is refused before history is read.
  if [ -f "$dir/progress.json" ] && [ ! -L "$dir/progress.json" ] && ! cat "$dir/progress.json" >/dev/null 2>&1; then
    chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$dir/progress.json"; return
  fi
  progress="$(chain_recovery_progress_tree)" && [ "$progress" = "$current" ] ||
    { chain_recovery_why BLOCKED_UNSAFE SOURCE_CHANGED_AFTER_APPROVAL "$dir/plan.json" "$dir/progress.json"; return; }
  for unit in $(unit_ids); do
    [ -n "$end" ] || [ "$unit" = "$id" ] || continue
    state="$(jq -er --arg u "$unit" '.units[] | select(.id == $u) | if .prior_done != null then "completed" elif .prior_evidence != null then "open" else "untouched" end' <<< "$CHAIN_RECOVERY_PLAN")" ||
      { chain_recovery_why BLOCKED_UNSAFE EVIDENCE_MISMATCH "$dir/plan.json"; return; }
    case "$state" in
      completed)
        chain_recovery_sealed_change "$unit" || return "$?"
        [ -z "$end" ] || [ "${CHAIN_RECOVERY_CHANGE% *}" = "$end" ] ||
          { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$dir/unit-evidence.tar" "$WORK_DIR/units/$unit/before.tree"; return; }
        end="${CHAIN_RECOVERY_CHANGE#* }";;
      open)
        chain_recovery_sealed_attempts "$unit" "$end" || return "$?"
        end="$CHAIN_RECOVERY_CHANGE";;
    esac
  done
  [ -n "$end" ] && [ "$end" = "$(jq -r .tree <<< "$CHAIN_RECOVERY_PLAN")" ] ||
    { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$dir/unit-evidence.tar" "$dir/plan.json"; return; }
}

CHAIN_RECOVERY_IN_SCOPE_JQ='def in_scope($s): . as $p | (($s.files // []) | index($p)) != null
  or any(($s.new_file_roots // [])[]; (sub("/+$"; "") + "/") as $r | $p | startswith($r)); '

# Removal is confirmed only by a delivered path that is gone or by a later
# unit's contract. Any other loss is left to the checks and the final review.
chain_recovery_result_removed() { # unit, current tree; 0 confirmed, 1 not confirmed, 2 not decidable
  local id="$1" current="$2" scope refs delivered gone rc=0 before done_tree record="$WORK_DIR/units/$1/done-tree.json"
  chain_recovery_sealed_change "$id" || return 2
  before="${CHAIN_RECOVERY_CHANGE% *}" done_tree="${CHAIN_RECOVERY_CHANGE#* }"
  chain_recovery_tree_required "$current" "$record" || return 2
  delivered="$(chain_recovery_tree_delta "$before" "$done_tree" AM)" || { chain_recovery_tree_read_failed "$record" "$before" "$done_tree"; return 2; }
  scope="$(unit_json "$id" | jq -ce '.scope')" &&
    delivered="$(jq -c --argjson s "$scope" "$CHAIN_RECOVERY_IN_SCOPE_JQ"'map(select(in_scope($s)))' <<< "$delivered")" ||
    { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$UNITS_MANIFEST_LOCK"; return 2; }
  gone="$(set -o pipefail; chain_recovery_both_stores_git ls-tree -r --name-only -z "$current" | jq -Rsc --argjson d "$delivered" '$d - split("\u0000")')" ||
    { chain_recovery_tree_read_failed "$record" "$current"; return 2; }
  if [ "$gone" != '[]' ]; then
    chain_recovery_why RERUN_REQUIRED RESULT_REMOVED "$record" "$(jq -r '.[0]' <<< "$gone")" || :
    return 0
  fi
  refs="$(jq -ce --arg u "$id" '(.units | map(.id) | index($u)) as $i | {own:.units[$i].implementation_refs, later:[.units[$i + 1:][].implementation_refs[]]}' "$UNITS_MANIFEST_LOCK")" ||
    { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$UNITS_MANIFEST_LOCK"; return 2; }
  jq -e --argjson r "$refs" '
    def symbols($ids; $actions): [.implementation.points[] | select(.id as $p | $ids | index($p)) | .symbols[]? | select(.action as $a | $actions | index($a)) | {path, name}];
    symbols($r.own; ["ADD","MODIFY"]) as $own | any(symbols($r.later; ["REMOVE"])[]; . as $s | any($own[]; . == $s))' "$CONTRACT_FILE" >/dev/null || rc=$?
  case "$rc" in
    0) chain_recovery_why RERUN_REQUIRED RESULT_REMOVED "$CONTRACT_FILE" || :; return 0;;
    1) return 1;;
    *) chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$CONTRACT_FILE"; return 2;;
  esac
}

# Stronger than a pathname comparison: retain a checkpoint only when the
# sealed lineage, the existing contract, scope inputs, declared dependency
# references, and preceding rolling context still support it. A candidate still
# has to pass the normal deterministic checks on the current tree.
chain_recovery_reuse_candidate() { # id, current tree; 0 candidate, 1 not a candidate, 2 not decidable; the cause is in chain_recovery_why
  local id="$1" current="$2" old dir scope delta deps changed_refs prev action live historic rc=0 record="$WORK_DIR/units/$1/done-tree.json"
  dir="$(chain_recovery_result_dir)"
  old="$(jq -ers --arg u "$id" 'select(length == 2) | .[0] as $d | .[1]
    | select(.version == 1 and .unit_id == $u and .completed_at == $d.completed_at) | .tree | strings | select(test("^[0-9a-f]{40,64}$"))' "$WORK_DIR/units/$id/done.json" "$record" 2>/dev/null)" ||
    { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$record"; return; }
  scope="$(unit_json "$id" | jq -ce '.scope')" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$UNITS_MANIFEST_LOCK"; return; }
  chain_recovery_tree_required "$old" "$record" || return "$?"
  delta="$(chain_recovery_tree_delta "$old" "$current")" || { chain_recovery_tree_read_failed "$record" "$old" "$current"; return; }
  jq -e --argjson s "$scope" "$CHAIN_RECOVERY_IN_SCOPE_JQ"'any(.[]; in_scope($s))' <<< "$delta" >/dev/null || rc=$?
  case "$rc" in
    1) ;; # Byte-identical in its scope: the recorded trees themselves are the proof.
    0)
      chain_recovery_lineage_proven "$id" "$current" || return "$?"
      chain_recovery_result_removed "$id" "$current" || rc=$?
      case "$rc" in 0) return 1;; 1) ;; *) return 2;; esac;;
    *) chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$UNITS_MANIFEST_LOCK"; return;;
  esac
  deps="$(jq -ce --argjson unit "$(unit_json "$id")" '
    $unit.test_refs as $owned |
    [$unit.implementation_refs[], (.implementation.tests[]? |
      .id as $id | select($owned | index($id)) | .implementation_refs[])] | unique' "$CONTRACT_FILE")" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$CONTRACT_FILE"; return; }
  for prev in $(unit_ids); do
    [ "$prev" != "$id" ] || break
    action="$(chain_recovery_action "$prev")" || { chain_recovery_why BLOCKED_UNSAFE EVIDENCE_MISMATCH "$dir/plan.json"; return; }
    case "$action" in rerun|revalidate|continue|resume) ;; *) continue;; esac
    [ -f "$dir/results/$prev/attempt.ready" ] || continue
    changed_refs="$(unit_json "$prev" | jq -ce '.implementation_refs + .test_refs')" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$UNITS_MANIFEST_LOCK"; return; }
    rc=0
    jq -en --argjson deps "$deps" --argjson refs "$changed_refs" \
      'all($refs[]; . as $r | ($deps | index($r)) == null)' >/dev/null || rc=$?
    case "$rc" in
      0) ;;
      1) chain_recovery_why RERUN_REQUIRED DEPENDENCY_CHANGED "$CONTRACT_FILE" "$dir/results/$prev/attempt.ready"; return;;
      *) chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$CONTRACT_FILE"; return;;
    esac
    [ "$action" != continue ] || continue
    record="$WORK_DIR/units/$prev/context-updates.json"
    historic="$(tar -tf "$dir/unit-evidence.tar")" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$dir/unit-evidence.tar"; return; }
    grep -qxF -- "units/$prev/context-updates.json" <<< "$historic" && [ -f "$record" ] ||
      { chain_recovery_why RERUN_REQUIRED CONTEXT_CHANGED "$record"; return; }
    historic="$(set -o pipefail; tar -xOf "$dir/unit-evidence.tar" "units/$prev/context-updates.json" | jq -ceS '[.updates[] | {upsert,remove}]')" &&
      live="$(jq -ceS '[.updates[] | {upsert,remove}]' "$record")" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$record"; return; }
    if [ "$historic" != "$live" ]; then
      local previous_scope
      previous_scope="$(unit_json "$prev" | jq -ce '.scope')" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$UNITS_MANIFEST_LOCK"; return; }
      # A path-scoped REUSE note on a preceding unit's own file is not
      # an interface/constraint change on this unit. Preserve other kinds,
      # ambiguous subjects and notes on overlapping scope as dependencies.
      rc=0
      jq -en --argjson old "$historic" --argjson new "$live" --argjson a "$previous_scope" --argjson b "$scope" "$CHAIN_RECOVERY_IN_SCOPE_JQ"'
        def relevant: . as $x | ($x.kind != "REUSE") or ($x.subject | in_scope($a) | not) or ($x.subject | in_scope($b));
        def projection: {upsert:[.[].upsert[] | select(relevant)],remove:[.[].remove[] | select(relevant)]};
        ($old | projection) == ($new | projection)' >/dev/null || rc=$?
      case "$rc" in
        0) ;;
        1) chain_recovery_why RERUN_REQUIRED CONTEXT_CHANGED "$record"; return;;
        *) chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$record"; return;;
      esac
    fi
  done
}

# What a rerun worker must keep working: later completed units whose accepted
# change touched this unit's scope, from the sealed trees and the contract.
chain_recovery_later_changes_block() { # unit → block text or none; 1 a recorded object is in neither store, 2 not readable
  local id="$1" unit scope paths refs seen=0 rc lines=""
  case "$(chain_recovery_action "$id")" in revalidate|rerun) ;; *) echo none; return 0;; esac
  scope="$(unit_json "$id" | jq -ce '.scope')" || return 2
  for unit in $(unit_ids); do
    if [ "$seen" = 0 ]; then [ "$unit" != "$id" ] || seen=1; continue; fi
    jq -e --arg u "$unit" 'any(.units[]; .id == $u and .prior_done != null)' <<< "$CHAIN_RECOVERY_PLAN" >/dev/null || continue
    rc=0; chain_recovery_sealed_change "$unit" || rc=$?
    [ "$rc" != 1 ] || continue
    if [ "$rc" = 0 ]; then
      paths="$(chain_recovery_tree_delta "${CHAIN_RECOVERY_CHANGE% *}" "${CHAIN_RECOVERY_CHANGE#* }")" ||
        { rc=2; chain_recovery_tree_read_failed "$unit" "${CHAIN_RECOVERY_CHANGE% *}" "${CHAIN_RECOVERY_CHANGE#* }" || :; }
    fi
    if [ "$rc" != 0 ]; then
      [ "$CHAIN_RECOVERY_WHY" != BLOCKED_UNSAFE ] || return 1
      return 2
    fi
    paths="$(jq -r --argjson s "$scope" "$CHAIN_RECOVERY_IN_SCOPE_JQ"'map(select(in_scope($s))) | join(",")' <<< "$paths")" &&
      refs="$(unit_json "$unit" | jq -r '.implementation_refs | join(",")')" || return 2
    [ -z "$paths" ] || lines="$lines${lines:+$'\n'}unit=$unit implementation_refs=$refs paths=$paths"
  done
  printf '%s\n' "${lines:-none}"
}

# A confirmed failure is a result of this recovery generation, not a retryable
# timeout. Save it before handing control back to the worker path.
chain_recovery_record_failure() { # unit, planned evidence, checked tree, reason, [result directory]
  local dest tmp
  dest="${5:-$(chain_recovery_result_dir)/results/$1}" || return 1
  [ ! -L "$dest" ] && mkdir -p "$dest" || return 1
  tmp="$(mktemp "$dest/revalidate-failed.XXXXXX")" || return 1
  jq -nc --arg id "$CHAIN_RECOVERY_ID" --arg unit "$1" --arg evidence "$2" --arg tree "$3" --arg reason "$4" --arg inputs "${6:-}" '{version:1,id:$id,unit:$unit,prior_evidence:$evidence,tree:$tree,reason:$reason,ignored_inputs_sha256:$inputs}' > "$tmp" &&
    mv "$tmp" "$dest/revalidate-failed.json"
}

chain_recovery_observe_failure() { # reserve stable proof independent from final failure publication
  local id="$1" prior="$2" tree="$3" why="$4" dest="$5" nonce="$6" inputs="$7" tmp
  tmp="$(mktemp "$dest/outcome.XXXXXX")" || return 1
  jq -nc --arg g "$CHAIN_RECOVERY_ID" --arg u "$id" --arg e "$prior" --arg t "$tree" --arg r "$why" --arg n "$nonce" --arg inputs "$inputs" \
    '{id:$g,unit:$u,prior_evidence:$e,tree:$t,reason:$r,run_id:$n,ignored_inputs_sha256:$inputs}' > "$tmp" &&
    mv "$tmp" "$dest/revalidate-observed-fail.json"
}

chain_recovery_publish_observed_failure() {
  local dest="$4" witness="$4/revalidate-observed-fail.json" why nonce inputs="$5"
  [ -f "$witness" ] && [ ! -L "$witness" ] &&
    [ -f "$dest/revalidate-running" ] && [ ! -L "$dest/revalidate-running" ] || return 1
  nonce="$(cat "$dest/revalidate-running")" || return 1
  why="$(jq -esr --arg g "$CHAIN_RECOVERY_ID" --arg u "$1" --arg t "$3" --arg e "$2" --arg n "$nonce" --arg inputs "$inputs" '
    select(length==1) | .[0] | select(.id==$g and .unit==$u and .tree==$t and .prior_evidence==$e and .run_id==$n and .ignored_inputs_sha256==$inputs) |
    .reason | select(.=="unit-check" or .=="targeted-test")' "$witness")" || return 1
  chain_recovery_record_failure "$1" "$2" "$3" "$why" "$dest" "$inputs" &&
    rm -f -- "$dest/revalidate-running"
}

# The tree, ignored inputs and plan inputs that a check started from must still hold after it.
chain_recovery_check_source() { # unit, tree, ignored inputs digest; 1 changed, 2 no answer
  local tree inputs
  tree="$(snapshot_worktree_tree)" && inputs="$(chain_recovery_live_ignored_sha "$1")" || return 2
  [ "$tree" = "$2" ] && [ "$inputs" = "$3" ] || return 1
  chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN"
}

# A reservation whose outcome was never recorded is neither PASS nor FAIL.
# Keep it under another name so that the next ordinary run checks again.
chain_recovery_release_reservation() { # pending reservation, its nonce
  local archive="${1%/*}/interrupted-retry-$2"
  [[ "$2" =~ ^revalidate-receipt\.[a-zA-Z0-9]{6}$ ]] || return 1
  if ! ln "$1" "$archive" 2>/dev/null; then
    [ -f "$archive" ] && [ ! -L "$archive" ] && [ "$archive" -ef "$1" ] || return 1
  fi
  rm -f -- "$1"
}

chain_recovery_decide_failure() { # unit, mode, directory of a verified revalidate-failed.json, [test log]
  local reason=TARGETED_TEST_FAILED result=FAIL
  # A unit-check violation is confirmed before the targeted test starts.
  if jq -e '.reason == "unit-check"' "$3/revalidate-failed.json" >/dev/null; then reason=UNIT_CHECK_FAILED result=''; fi
  chain_recovery_decide "$1" "$2" RERUN_REQUIRED "$reason" true "$result" "$3/revalidate-failed.json" ${4:+"$4"}
}

chain_recovery_revalidate() { # unit ID, [mode]; 0 reused, 1 approved rerun, 2 neither (callers do not continue); always records a verdict
  local id="$1" mode="${2:-initial}" ud="$WORK_DIR/units/$1" dest prior tree n argv0 arg timeout check_rc=0 pending receipt nonce inputs observed rc=0
  local argv=() unset_env=() output="" result="" out=(chain_recovery_decide "$1" "${2:-initial}")
  dest="$(chain_recovery_result_dir)/results/$id"
  [ "$mode" = initial ] || dest="$dest/$mode"
  prior="$(chain_recovery_done_evidence "$id")" || { "${out[@]}" BLOCKED_UNSAFE EVIDENCE_MISMATCH false '' "$ud/done.json"; return; }
  case "$mode" in
  late-recheck-*|final-provisional-*)
    [[ "$mode" =~ ^(late-recheck|final-provisional)-[a-f0-9]{40,64}-[a-f0-9]{64}$ ]] || return 2
    ( CHAIN_RECOVERY_PLAN=""; unit_done_valid "$id" record ) || { "${out[@]}" BLOCKED_UNSAFE DONE_INVALID false '' "$ud/done.json"; return; };;
  final-worker|final-text|final-preserve|final-late)
    unit_done_valid "$id" || { "${out[@]}" BLOCKED_UNSAFE DONE_INVALID false '' "$ud/done.json"; return; };;
  *)
    [ "$prior" = "$(jq -er --arg id "$id" '.units[] | select(.id == $id) | .prior_evidence' <<< "$CHAIN_RECOVERY_PLAN")" ] ||
      { "${out[@]}" BLOCKED_UNSAFE EVIDENCE_MISMATCH false '' "$ud/done.json" "$(chain_recovery_result_dir)/plan.json"; return; };;
  esac
  ! observed="$(chain_recovery_verdict_link "$id" "$mode")" || { "${out[@]}" BLOCKED_UNSAFE RECORD_SYMLINKED false '' "$observed"; return; }
  tree="$(snapshot_worktree_tree)" && observed="$(chain_recovery_live_ignored_manifest "$id")" &&
    inputs="$(printf '%s' "$observed" | sha256_stdin)" || { "${out[@]}" RETRY_CHECK GIT_EXEC_ERROR false ''; return; }
  if [ -e "$dest/revalidate-failed.json" ] || [ -L "$dest/revalidate-failed.json" ]; then
    [ -f "$dest/revalidate-failed.json" ] && [ ! -L "$dest/revalidate-failed.json" ] &&
    jq -es --arg id "$CHAIN_RECOVERY_ID" --arg unit "$id" --arg evidence "$prior" --arg tree "$tree" --arg inputs "$inputs" '
      length == 1 and (.[0] | .version==1 and .id==$id and .unit==$unit and .prior_evidence==$evidence and .tree==$tree and .ignored_inputs_sha256==$inputs and
      (.reason=="unit-check" or .reason=="targeted-test"))' "$dest/revalidate-failed.json" >/dev/null ||
      { "${out[@]}" BLOCKED_UNSAFE FAILURE_RECORD_MISMATCH true '' "$dest/revalidate-failed.json"; return; }
    chain_recovery_decide_failure "$id" "$mode" "$dest"
    return
  fi
  pending="$dest/revalidate-running"
  if [ -e "$pending" ] || [ -L "$pending" ]; then
    if [ -e "$dest/revalidate-observed-fail.json" ] || [ -L "$dest/revalidate-observed-fail.json" ]; then
      chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" &&
        chain_recovery_publish_observed_failure "$id" "$prior" "$tree" "$dest" "$inputs" ||
        { "${out[@]}" BLOCKED_UNSAFE FAILURE_RECORD_MISMATCH true '' "$dest/revalidate-observed-fail.json"; return; }
      chain_recovery_decide_failure "$id" "$mode" "$dest"
      return
    fi
    # The same completed test could have published PASS before interrupted
    # housekeeping. Bind the receipt to this run, not a previous PASS.
    receipt="$dest/revalidate.json"
    [ -f "$pending" ] && [ ! -L "$pending" ] && [ ! -L "$receipt" ] && nonce="$(cat "$pending")" ||
      { "${out[@]}" BLOCKED_UNSAFE RESERVATION_INVALID true '' "$pending" "$receipt"; return; }
    if [ -e "$receipt" ]; then
      jq -es --arg n "$nonce" 'if length != 1 or (.[0] | type) != "object" then error("not one receipt") else .[0].run_id == $n end' "$receipt" >/dev/null 2>&1 || rc=$?
    else
      rc=1
    fi
    case "$rc" in
      0) ;;
      1)
        chain_recovery_release_reservation "$pending" "$nonce" ||
          { "${out[@]}" BLOCKED_UNSAFE RESERVATION_INVALID true '' "$pending"; return; }
        "${out[@]}" RETRY_CHECK UNRECORDED_OUTCOME true '' "$dest/interrupted-retry-$nonce"
        return;;
      *) "${out[@]}" BLOCKED_UNSAFE RECEIPT_MISMATCH true '' "$receipt"; return;;
    esac
    local persisted_log persisted_hash
    persisted_log="$(jq -esr --arg id "$CHAIN_RECOVERY_ID" --arg u "$id" --arg n "$nonce" --arg e "$prior" --arg t "$tree" --arg inputs "$inputs" "$CHAIN_RECOVERY_RECEIPT_JQ"'
      select(length==1) | .[0] | select(receipt_fields and .id==$id and .unit==$u and .run_id==$n and .done_evidence==$e and .tree==$t and .verdict=="PASS" and .ignored_inputs_sha256==$inputs) |
      .targeted_test_log | strings' "$receipt")" &&
      persisted_hash="$(jq -er '.targeted_test_log_sha256' "$receipt")" &&
      [[ "$persisted_log" == "$ud/targeted-test-"*.log && "${persisted_log%/*}" == "$ud" ]] &&
      [ -f "$persisted_log" ] && [ ! -L "$persisted_log" ] &&
      [ "$(sha256_stdin < "$persisted_log")" = "$persisted_hash" ] &&
      chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || { "${out[@]}" BLOCKED_UNSAFE RECEIPT_MISMATCH true '' "$receipt"; return; }
    rm -f -- "$pending" || { "${out[@]}" RETRY_CHECK RECORD_FAILED true '' "$pending"; return; }
    "${out[@]}" REVALIDATED_PASS CHECKS_PASSED true PASS "$receipt" "$persisted_log"
    return
  fi
  if [ "$mode" = initial ]; then
    chain_recovery_receipt_intact "$id" "$dest/revalidate.json" "$prior" || { "${out[@]}" BLOCKED_UNSAFE RECEIPT_MISMATCH false '' "$dest/revalidate.json"; return; }
    ( CHAIN_RECOVERY_PLAN=""; unit_done_valid "$id" record ) || { "${out[@]}" RERUN_REQUIRED DONE_INVALID false '' "$ud/done.json"; return; }
  fi
  # The persisted scope passed to unit_check_run must match the locked scope
  # used to compute its evidence fingerprints.
  chain_recovery_scope_matches "$id" "$ud" || { "${out[@]}" BLOCKED_UNSAFE SCOPE_LOCK_MISMATCH false '' "$ud/scope.json" "$UNITS_MANIFEST_LOCK"; return; }
  # The final freshness pass need not re-prove a lineage already reconciled
  # in this generation. It does have to rerun the deterministic checks.
  if [ "$mode" = initial ]; then
    chain_recovery_reuse_candidate "$id" "$tree" ||
      { "${out[@]}" "$CHAIN_RECOVERY_WHY" "$CHAIN_RECOVERY_WHY_REASON" false '' "${CHAIN_RECOVERY_WHY_EVIDENCE[@]}"; return; }
    "${out[@]}" REUSE_ELIGIBLE CANDIDATE false '' "$ud/done-tree.json" || return 2
  fi
  # Run the original deterministic suite sans worker. Do not accept a bare
  # no-op command as the only current evidence.
  while IFS= read -r -d '' arg; do argv+=("$arg"); done < <(unit_json "$id" | jq -j '.targeted_test.argv[] | ., "\u0000"')
  [ "${#argv[@]}" -gt 0 ] && timeout="$(unit_json "$id" | jq -r '.targeted_test.timeout_sec // empty')" ||
    { "${out[@]}" RETRY_CHECK GIT_EXEC_ERROR false '' "$UNITS_MANIFEST_LOCK"; return; }
  argv0="${argv[0]}"
  case "${argv0##*/}" in true|:) "${out[@]}" RERUN_REQUIRED NOOP_TEST false '' "$UNITS_MANIFEST_LOCK"; return;; esac
  unit_test_command_require "$id" "$argv0"; argv[0]="$UNIT_TEST_ARGV0"
  # Reserve the attempt before starting either check. Only a fully recorded
  # verdict, or an actually observed timeout/inconclusive outcome, closes it.
  mkdir -p "$dest" && receipt="$(mktemp "$dest/revalidate-receipt.XXXXXX")" && nonce="${receipt##*/}" &&
    printf '%s\n' "$nonce" > "$receipt" && ln "$receipt" "$pending" && rm -f -- "$receipt" ||
    { "${out[@]}" RETRY_CHECK RECORD_FAILED false '' "$pending"; return; }
  unit_check_run "$id" "$ud" "unit $id chain recovery" || check_rc=$?
  case "$check_rc" in 0|10|20) ;; *) rm -f -- "$pending"; "${out[@]}" RETRY_CHECK UNIT_CHECK_ERROR true '' "$ud/unit-check"; return;; esac
  chain_recovery_check_source "$id" "$tree" "$inputs" || rc=$?
  if [ "$rc" = 0 ] && [ "$check_rc" = 20 ]; then
    chain_recovery_observe_failure "$id" "$prior" "$tree" unit-check "$dest" "$nonce" "$inputs" &&
      chain_recovery_publish_observed_failure "$id" "$prior" "$tree" "$dest" "$inputs" || { "${out[@]}" RETRY_CHECK RECORD_FAILED true '' "$dest"; return; }
    chain_recovery_decide_failure "$id" "$mode" "$dest"
    return
  fi
  if [ "$rc" = 0 ]; then
    for n in $TARGETED_TEST_UNSET_ENV; do unset_env+=(-u "$n"); done
    n="$(( $(unit_verify_last_n "$ud") + 1 ))"
    output="$ud/targeted-test-$(printf '%02d' "$n").log"
    [ ! -e "$output" ] && [ ! -L "$output" ] || { "${out[@]}" BLOCKED_UNSAFE LOG_PATH_OCCUPIED true '' "$output"; return; }
    bounded_group_run "unit $id recovery test" "${timeout:-${TARGETED_TEST_TIMEOUT_SEC:-1800}}" 10 "$output.timeout" "$output" "$PWD" env ${unset_env[@]+"${unset_env[@]}"} "${argv[@]}" ||
      { "${out[@]}" RETRY_CHECK TEST_EXEC_ERROR true '' "$output"; return; }
    test_outcome_classify
    case "$TEST_OUTCOME" in TIMEOUT|INCONCLUSIVE) result="$TEST_OUTCOME";; esac
    chain_recovery_check_source "$id" "$tree" "$inputs" || rc=$?
    [ "$rc" != 0 ] || [ "$prior" = "$(chain_recovery_done_evidence "$id")" ] || rc=1
  fi
  case "$rc" in
    0) ;;
    2) "${out[@]}" RETRY_CHECK GIT_EXEC_ERROR true "$result" ${output:+"$output"}; return;;
    *) "${out[@]}" BLOCKED_UNSAFE SOURCE_CHANGED_DURING_CHECK true "$result" "$ud/done.json" ${output:+"$output"}; return;;
  esac
  if [ -n "$result" ]; then
    rm -f -- "$pending"
    "${out[@]}" RETRY_CHECK "TARGETED_TEST_$result" true "$result" "$output"
    return
  fi
  if [ "$BOUNDED_EXIT_CODE" != 0 ]; then
    chain_recovery_observe_failure "$id" "$prior" "$tree" targeted-test "$dest" "$nonce" "$inputs" &&
      chain_recovery_publish_observed_failure "$id" "$prior" "$tree" "$dest" "$inputs" || { "${out[@]}" RETRY_CHECK RECORD_FAILED true '' "$dest" "$output"; return; }
    chain_recovery_decide_failure "$id" "$mode" "$dest" "$output"
    return
  fi
  chain_recovery_write_receipt "$id" "$dest" "$prior" "$tree" "$inputs" "$observed" "$nonce" "$output" &&
    rm -f -- "$pending" || { "${out[@]}" RETRY_CHECK RECORD_FAILED true '' "$dest/revalidate.json"; return; }
  "${out[@]}" REVALIDATED_PASS CHECKS_PASSED true PASS "$dest/revalidate.json" "$output" || return "$?"
  log "unit $id: 복구 완료 증거 보존, 현 계약·targeted test 재검증 통과(재검증에서 새 워커 없음)"
}

chain_recovery_finish_units() { # 0 finished, 3 continue the unit loop, 2 stop with a verdict
  local base="$WORK_DIR/recovery" dest id rec tested tree progress rc=0 mode snapshot inputs empty link
  dest="$(chain_recovery_result_dir)"
  [ -n "$CHAIN_RECOVERY_PLAN" ] && all_units_done || { chain_recovery_stop_verdict "" 1 DONE_INVALID "$WORK_DIR/units"; return 2; }
  chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || { chain_recovery_stop_verdict "" "$?" APPROVED_INPUTS_CHANGED "$dest/plan.json" "$CONTRACT_FILE" "$UNITS_MANIFEST_LOCK"; return 2; }
  tree="$(snapshot_worktree_tree)" && snapshot="$(chain_recovery_live_ignored_sha)" && empty="$(printf '[]' | sha256_stdin)" ||
    { chain_recovery_stop_verdict "" 2 GIT_EXEC_ERROR; return 2; }
  progress="$(chain_recovery_progress_tree)" || rc=$?
  [ "$rc" != 0 ] || [ "$tree" = "$progress" ] || rc=1
  [ "$rc" = 0 ] || { chain_recovery_stop_verdict "" "$rc" SOURCE_CHANGED "$dest/plan.json" "$dest/progress.json"; return 2; }
  if read -r id mode link < <(chain_recovery_final_link "$tree"); then chain_recovery_stop_at "$id" "$mode" 1 RECORD_SYMLINKED "$link"; return 2; fi
  for id in $(unit_ids); do
    mode="$(chain_recovery_final_mode "$id")"
    if [ "$mode" = late-recheck ]; then
      chain_recovery_settle_late "$id" || return "$?"
      continue
    fi
    inputs="$(chain_recovery_live_ignored_sha "$id")" || { chain_recovery_stop_at "$id" "$mode" 2 GIT_EXEC_ERROR; return 2; }
    if [ "$mode" = final-provisional ]; then
      rec="$dest/results/$id/revalidate.json"
      [ -e "$rec" ] || [ -L "$rec" ] || continue
      [ ! -L "$rec" ] && tested="$(jq -er '.tree | select(type=="string" and test("^[0-9a-f]{40,64}$"))' "$rec")" ||
        { chain_recovery_stop_at "$id" "$mode" 1 RECEIPT_MISMATCH "$rec"; return 2; }
      if [ "$tested" = "$tree" ] && jq -e --arg i "$inputs" '.ignored_inputs_sha256 == $i' "$rec" >/dev/null; then continue; fi
      mode="final-provisional-$tree-$inputs"
    else
      tested="$(worker_unit_done_tree "$id")" || { chain_recovery_stop_at "$id" "$mode" 1 DONE_INVALID "$WORK_DIR/units/$id/done-tree.json"; return 2; }
      if [ "$tested" = "$tree" ] && [ "$inputs" = "$empty" ]; then continue; fi
    fi
    # Targeted tests can load files outside declared unit/check paths, so only
    # a PASS on the exact current tree closes a checkpoint. Preserved code has
    # no authority to rerun, but its original check still has to pass here.
    rc=0; chain_recovery_revalidate "$id" "$mode" || rc=$?
    case "$rc" in
      0) ;;
      1) chain_recovery_final_failure "$id" "$mode" "$tree" "$inputs"; return;;
      *) return 2;;
    esac
  done
  if inputs="$(chain_recovery_live_ignored_sha)" && progress="$(snapshot_worktree_tree)"; then
    [ "$tree" = "$progress" ] && [ "$snapshot" = "$inputs" ] || { chain_recovery_stop_verdict "" 1 SOURCE_CHANGED_DURING_CHECK "$dest/plan.json" "$dest/progress.json"; return 2; }
  else chain_recovery_stop_verdict "" 2 GIT_EXEC_ERROR; return 2; fi
  [ -f "$base/active.json" ] && [ ! -L "$base/active.json" ] && [ ! -e "$dest/finished" ] && [ ! -L "$dest/finished" ] ||
    { chain_recovery_stop_verdict "" 1 ACTIVE_RECORD_INVALID "$base/active.json" "$dest/finished"; return 2; }
  chain_recovery_close_obligations || { recovery_guard_publish RETRY_CHECK RECORD_FAILED "$base/obligations"; return 2; }
  mv "$base/active.json" "$dest/finished" || { recovery_guard_publish RETRY_CHECK RECORD_FAILED "$dest/finished"; return 2; }
  log "사슬 복구 $CHAIN_RECOVERY_ID: unit 완료 검증과 보존 기록을 확정했습니다. 기존 최종 리뷰·검증으로 진행합니다."
  CHAIN_RECOVERY_PLAN=""; CHAIN_RECOVERY_ID=""
}

chain_recovery_progress_tree() { # 1 an invalid record, 2 an unreadable one
  local dir record
  dir="$(chain_recovery_result_dir)"
  if [ -e "$dir/progress.json" ] || [ -L "$dir/progress.json" ]; then
    [ -f "$dir/progress.json" ] && [ ! -L "$dir/progress.json" ] || return 1
    record="$(cat "$dir/progress.json")" || return 2
    jq -esr --arg id "$CHAIN_RECOVERY_ID" 'select(length == 1) | .[0] |
      select(.version == 1 and .id == $id) | .tree | select(type == "string" and test("^[0-9a-f]{40,64}$"))' <<< "$record" || return 1
  else
    jq -er '.tree | select(type == "string" and test("^[0-9a-f]{40,64}$"))' <<< "$CHAIN_RECOVERY_PLAN" || return 1
  fi
}

chain_recovery_source_permitted() { # next unit ID, after runner lock; 1 mismatch, 2 a snapshot or read failed without an answer
  local id="$1" prev tree
  chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || return "$?"
  # Native workers use their existing pre-state, result and scope checks. A
  # pending request for any other unit/site cannot authorize source drift here.
  if [ -e "$(native_pending_file)" ] || [ -L "$(native_pending_file)" ]; then
    native_worker_pending "$id" || return 1
    return 0
  fi
  prev="$(chain_recovery_progress_tree)" || return "$?"
  tree="$(chain_recovery_live_tree)" || return 2
  [ "$prev" = "$tree" ] && return 0
  if [ "$(doc_gap_next_step)" = WORKER_PENDING ] &&
      [ "$(doc_gap_field '.unit_id')" = "$id" ] &&
      doc_gap_resolved_current && chain_recovery_gap_permitted; then
    return 0
  fi
  chain_recovery_accepted_successor "$id" "$prev" "$tree"
}

chain_recovery_accepted_successor() { # unit, last proven tree, candidate tree
  local id="$1" prev="$2" tree="$3" dest f tag
  dest="$(chain_recovery_result_dir)/results/$id"
  [ -f "$dest/attempt.ready" ] && [ ! -L "$dest/attempt.ready" ] &&
    [ "$(cat "$dest/attempt.ready")" = "$CHAIN_RECOVERY_ID" ] || return 1
  local ud="$WORK_DIR/units/$id"
  [ -f "$ud/before.tree" ] && [ "$(cat "$ud/before.tree")" = "$prev" ] || return 1
  # After an interrupted completed turn, defer acceptance to run_unit. It
  # rechecks the recorded tree, result, contract, scope and normal tests.
  for f in "$ud"/test-fix-*-after.tree "$ud/worker-after.tree"; do
    [ -f "$f" ] && [ "$(cat "$f")" = "$tree" ] || continue
    tag="${f##*/}"; tag="${tag%-after.tree}"
    chain_recovery_worker_accepted "$id" "$tag" "$ud" &&
      worker_result_valid "$ud/$tag-result.json" &&
      jq -e '.status == "DONE"' "$ud/$tag-result.json" >/dev/null &&
      unit_worker_contract_current "$id" "$ud" && return 0
  done
  return 1
}

chain_recovery_progress_record() { # after ordinary result acceptance; 1 mismatch, 2 a snapshot, read or write failed without an answer
  local id="$1" dir tree tmp
  unit_done_valid "$id" || return 1
  chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || return "$?"
  dir="$(chain_recovery_result_dir)"
  tree="$(snapshot_worktree_tree)" && tmp="$(mktemp "$dir/progress.XXXXXX")" || return 2
  jq -nc --arg id "$CHAIN_RECOVERY_ID" --arg unit "$id" --arg tree "$tree" \
    '{version:1, id:$id, unit:$unit, tree:$tree}' > "$tmp" && mv "$tmp" "$dir/progress.json" || return 2
}

# A worker's durable DONE can survive a crash before the recovery progress
# record. Advance only from that attempt's approved source to its exact DONE
# tree. Do not take the current filesystem as a substitute checkpoint.
chain_recovery_catch_up() { # already valid completed unit; 1 mismatch, 2 a snapshot, read or write failed without an answer
  local id="$1" ud="$WORK_DIR/units/$1" dest before start after current
  dest="$(chain_recovery_result_dir)/results/$id"
  [ -f "$dest/attempt.ready" ] || return 0
  before="$(chain_recovery_progress_tree)" || return "$?"
  [ -f "$ud/before.tree" ] || return 0
  start="$(cat "$ud/before.tree")" || return 2
  [ "$start" = "$before" ] || return 0
  cat "$ud/done.json" "$ud/done-tree.json" >/dev/null || return 2
  after="$(worker_unit_done_tree "$id")" || return 1
  current="$(snapshot_worktree_tree)" || return 2
  [ "$current" = "$after" ] || return 0
  chain_recovery_progress_record "$id"
}

# A worker request ends as ABANDONED through discard or an approved contract
# change. Prove that the request of the unit's last worker call is that one, has
# ended and left nothing behind. Whether the current tree still equals the tree
# before the call, and whether a request is open, is judged by the plan: earlier
# units legitimately change the tree before the turn of this unit comes.
chain_recovery_discarded_request() { # unit → stdout: request ID / 1 blocked object
  local id="$1" ud="$WORK_DIR/units/$1" nd="$WORK_DIR/native-agent" record="$WORK_DIR/worker-delivered.json" slot="WORKER|$1|worker"
  local f filter rid candidates='' order label place best=0 chosen='' chosen_label='' unrecorded='' pointer request fields line
  local verdict pre_tree before_tree ended key root path before start violations same_label=0
  before="$ud/worker-before.tree"
  for f in "$nd" "$nd/abandoned" "$nd/requests" "$record"; do
    [ ! -L "$f" ] || { chain_recovery_blocked STATE_UNREADABLE "$id" worker "$f"; return 1; }
  done
  # Collect from both sides, so that a damaged pointer or request is reported
  # as damaged instead of looking like a missing discard.
  for f in "$nd"/abandoned/*.pending.json "$nd"/requests/*.json; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    rid="${f##*/}"
    case "$f" in
      "$nd"/abandoned/*) rid="${rid%.pending.json}"; filter='.slot == $s';;
      *) rid="${rid%.json}"; filter='.slot == $s and .state == "ABANDONED"';;
    esac
    jq -es --arg s "$slot" "length == 1 and (.[0] | $filter)" "$f" >/dev/null 2>&1 || continue
    grep -qxF -- "$rid" <<< "$candidates" || candidates="$candidates$rid"$'\n'
  done
  [ -n "$candidates" ] || { chain_recovery_blocked DISCARD_RECORD_MISSING "$id" worker "$before" "$nd/abandoned"; return 1; }
  order="$(jq -r '.calls | keys_unsorted[]' "$record" 2>/dev/null)" || order=''
  while IFS= read -r rid; do
    [ -n "$rid" ] || continue
    label="$(jq -r '.label | strings' "$nd/requests/$rid.json" 2>/dev/null)" || label=''
    place="$(grep -nxF -- "$label" <<< "$order" | cut -d: -f1)"; place="${place:-0}"
    if [ "$place" = 0 ]; then unrecorded="$unrecorded$rid $label"$'\n'
    elif [ "$place" -gt "$best" ]; then same_label=0; best="$place"; chosen="$rid"; chosen_label="$label"
    elif [ "$place" = "$best" ]; then same_label=1
    fi
  done <<< "$candidates"
  # A request missing from the call record may be the newer one, and its label
  # says nothing about the order (the clock may have moved back). An older
  # recorded discard must not vouch for it, so the unrecorded one is judged and
  # ends in a block.
  read -r rid label <<< "$unrecorded" || true
  if [ -n "$rid" ]; then chosen="$rid"; chosen_label="$label"; fi
  rid="$chosen"; pointer="$nd/abandoned/$rid.pending.json"; request="$nd/requests/$rid.json"
  for f in "$pointer" "$request"; do
    if [ ! -e "$f" ] && [ ! -L "$f" ]; then chain_recovery_blocked DISCARD_RECORD_MISSING "$id" worker "$f"; return 1; fi
    if [ -L "$f" ] || [ ! -f "$f" ]; then chain_recovery_blocked STATE_UNREADABLE "$id" worker "$f"; return 1; fi
  done
  fields="$(jq -rn --slurpfile p "$pointer" --slurpfile r "$request" --arg id "$rid" --arg s "$slot" --arg feature "${CONTRACT_FEATURE_ID:-${FEATURE_ID:-}}" '
    if ($p | length) != 1 or ($r | length) != 1 or ($p[0] | type) != "object" or ($r[0] | type) != "object" then error("not one record") else . end
    | $p[0] as $p | $r[0] as $r
    | if $p.request_id == $id and $r.request_id == $id and $p.role == "WORKER" and $r.role == "WORKER" and $p.slot == $s and $r.slot == $s
        and ($r.request_path | type) == "string" and $p.request_path == $r.request_path and $r.backend == "claude_native" and $r.state == "ABANDONED"
        and (($r.feature_id // "") as $f | $f == "" or $f == $feature)
        and ($r.label | type == "string" and test("^worker-[0-9]{8}-[0-9]{6}$"))
      then "MATCH", $r.label, ($r.pre_tree | tostring), ($r.pre_state | if type == "object" then .before_tree else null end | tostring),
        ($r.abandoned_from_state == "PREPARED" or ($r.abandoned_dispatch_evidence | type == "object" and .verdict == "DENIED")),
        ($r.session_key | tostring), ($r.worktree_root | tostring), $r.request_path
      else "MISMATCH" end' 2>/dev/null)" || { chain_recovery_blocked STATE_UNREADABLE "$id" worker "$pointer" "$request"; return 1; }
  { IFS= read -r verdict; IFS= read -r label; IFS= read -r pre_tree; IFS= read -r before_tree; IFS= read -r ended; IFS= read -r key; IFS= read -r root; IFS= read -r path; } <<< "$fields" || true
  if [ "$verdict" != MATCH ] || [ "$(cd "$root" 2>/dev/null && pwd -P)" != "$(pwd -P)" ] ||
     [ "${path##*/}" != "$rid.json" ] || [ "$(cd "${path%/*}" 2>/dev/null && pwd -P)" != "$(cd "$nd/requests" && pwd -P)" ]; then
    chain_recovery_blocked DISCARD_RECORD_MISMATCH "$id" worker "$pointer" "$request"; return 1
  fi
  if [ -e "$ud/worker-result.json" ] || [ -L "$ud/worker-result.json" ]; then
    chain_recovery_blocked DISCARD_RECORD_MISMATCH "$id" worker "$ud/worker-result.json" "$request"; return 1
  fi
  start="$(cat "$ud/before.tree")"
  if ! [[ "$pre_tree" =~ ^[0-9a-f]{40,64}$ ]] || [ "$before_tree" != "$pre_tree" ] || [ "$(cat "$before")" != "$pre_tree" ] ||
     ! git cat-file -e "$pre_tree^{tree}" 2>/dev/null || ! git cat-file -e "$start^{tree}" 2>/dev/null; then
    chain_recovery_blocked TREE_MISMATCH "$id" worker "$before" "$request" "$ud/before.tree"; return 1
  fi
  if [ "$start" != "$pre_tree" ]; then
    [ -f "$ud/scope.json" ] && [ ! -L "$ud/scope.json" ] && feature_scope_valid_file "$ud/scope.json" &&
      line="$(read_worker_baseline_tree)" &&
      violations="$(SCOPE_MANIFEST_OVERRIDE="$ud/scope.json" feature_scope_violations "$start" "$pre_tree" "$line")" ||
      { chain_recovery_blocked STATE_UNREADABLE "$id" worker "$ud/scope.json"; return 1; }
    [ -z "$violations" ] || { chain_recovery_blocked TREE_MISMATCH "$id" worker "$ud/before.tree" "$before" "$ud/scope.json"; return 1; }
  fi
  f="$nd/results/$rid.capture.json"
  if [ "$ended" != true ] && { [ ! -f "$f" ] || [ -L "$f" ]; }; then
    chain_recovery_blocked REQUEST_MAY_BE_RUNNING "$id" worker "$request" "$f"; return 1
  fi
  verdict="$(jq -rs --argjson v "$DELIVERY_RECORD_VERSION" --arg l "$label" --arg k "$key" --arg u "$id" "$DELIVERY_RECORD_VALID_JQ"'
    if length != 1 or (.[0] | record_valid | not) then "MISSING" else
      (.[0].calls // {}) as $c | ($c | keys_unsorted) as $order | ($order | index($l)) as $i
      | if $i == null or $c[$l].session_key != $k then "MISSING"
        elif ($c[$l] | if has("issued") then .issued else 1 end) != 1 or any($order[$i + 1:][]; $c[.] | (has("unit") | not) or .unit == $u) then "LATER"
        elif ($c[$l] | has("unit") and .unit != $u) then "MISMATCH" else "LAST" end end' "$record" 2>/dev/null)" || verdict=MISSING
  [ "$verdict" != LAST ] || [ "$same_label" = 0 ] || verdict=LATER
  case "$verdict" in
    LAST) printf '%s' "$rid";;
    LATER) chain_recovery_blocked LATER_ATTEMPT "$id" worker "$record" "$request"; return 1;;
    MISMATCH) chain_recovery_blocked DISCARD_RECORD_MISMATCH "$id" worker "$record" "$request"; return 1;;
    *) chain_recovery_blocked CALL_RECORD_MISSING "$id" worker "$record" "$request"; return 1;;
  esac
}

# Only terminal attempts may be retired. A before-tree with no after-tree is an
# uncertain outcome, unless the records prove that this very worker request was
# discarded. A test-fix attempt has no such proof.
chain_recovery_wip_evidence() { # id → stdout: digest / 1 blocked object
  local id="$1" dir="$WORK_DIR/units/$1" f tag name digest rid nd="$WORK_DIR/native-agent"
  local parts=() files=()
  [ -f "$dir/before.tree" ] && [ ! -L "$dir" ] && [ ! -L "$dir/before.tree" ] && digest="$(sha256_stdin < "$dir/before.tree")" ||
    { chain_recovery_blocked STATE_UNREADABLE "$id" '' "$dir/before.tree"; return 1; }
  parts=("$digest")
  for f in "$dir"/worker-before.tree "$dir"/test-fix-*-before.tree; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    tag="${f%-before.tree}"; name="${tag##*/}"
    for f in "$tag-before.tree" "$tag-after.tree" "$tag-result.json"; do
      if [ -L "$f" ] || { [ -e "$f" ] && [ ! -f "$f" ]; }; then chain_recovery_blocked STATE_UNREADABLE "$id" "$name" "$f"; return 1; fi
    done
    if [ -f "$tag-after.tree" ]; then
      parts+=("$name"); files=("$tag-before.tree" "$tag-after.tree" "$tag-result.json")
    elif [ "$name" = worker ]; then
      rid="$(chain_recovery_discarded_request "$id")" || { printf '%s\n' "$rid"; return 1; }
      parts+=(discarded-worker); files=("$tag-before.tree" "$nd/abandoned/$rid.pending.json" "$nd/requests/$rid.json")
    else
      chain_recovery_blocked TEST_FIX_UNFINISHED "$id" "$name" "$tag-before.tree" "$tag-after.tree"; return 1
    fi
    for f in "${files[@]}"; do
      digest=missing
      [ ! -f "$f" ] || digest="$(sha256_stdin < "$f")" || { chain_recovery_blocked STATE_UNREADABLE "$id" "$name" "$f"; return 1; }
      parts+=("$digest")
    done
  done
  [ "${#parts[@]}" -gt 1 ] || { chain_recovery_blocked DISCARD_RECORD_MISSING "$id" '' "$dir/before.tree" "$dir/worker-before.tree"; return 1; }
  printf '%s\0' "${parts[@]}" | sha256_stdin
}

# Only the plain first request of this recovery's attempt may be issued again.
# An accepted result, an answered question or the extra attempt after a late
# failure keeps its own rules, even when its request was discarded.
chain_recovery_retire_discarded_worker() { # unit, after chain_recovery_wip_evidence and the current tree were checked
  local id="$1" ud="$WORK_DIR/units/$1" dest rid f
  dest="$(chain_recovery_result_dir)/results/$id"
  [ ! -L "$dest" ] && chain_recovery_attempt_phase "$id" attempt.ready || return 1
  for f in "$dest"/accepted-* "$dest/late.json" "$dest/late.ready" "$ud"/test-fix-*-before.tree "$ud"/test-fix-*-after.tree "$ud"/test-fix-*-result.json; do
    [ ! -e "$f" ] && [ ! -L "$f" ] || return 1
  done
  ! chain_recovery_open_worker_gap "$id" || return 1
  rid="$(chain_recovery_discarded_request "$id")" &&
    jq -e '(.pre_state.answered_gap_binding // "") == ""' "$WORK_DIR/native-agent/requests/$rid.json" >/dev/null || return 1
  dest="$dest/discarded"
  [ ! -L "$dest" ] && [ ! -L "$dest/$rid" ] && mkdir -p "$dest/$rid" || return 1
  dest="$dest/$rid/worker-before.tree"
  [ ! -e "$dest" ] && [ ! -L "$dest" ] && mv "$ud/worker-before.tree" "$dest"
}

# Records are written once and renamed into place, so their file order is the
# order of the decisions; recorded_at has only seconds.
chain_recovery_newest() { # paths... → the newest regular file, or 1
  local files=() f
  for f in "$@"; do
    [ -f "$f" ] && [ ! -L "$f" ] && [ ! -L "${f%/*}" ] && files+=("$f")
  done
  [ "${#files[@]}" -gt 0 ] || return 1
  ls -t -- "${files[@]}" | sed -n 1p
}

# What the user approves: the plan, its effect and cost per unit, and how to apply it.
chain_recovery_replan_preview() { # successor|release, apply command
  local kind="$1" plan id bound
  plan="$(chain_recovery_successor_plan "$kind")" || { jq -nc --argjson b "$plan" '{blocked:$b}'; return; }
  id="$(printf '%s\n' "$plan" | sha256_stdin)" &&
    bound="$(jq -nc --arg units "$(sha256_stdin < "$UNITS_MANIFEST_LOCK")" --arg scope "$(sha256_stdin < "$FEATURE_SCOPE_LOCK")" \
      --arg context "$([ ! -f "$IMPL_CONTEXT_FILE" ] || sha256_stdin < "$IMPL_CONTEXT_FILE")" --arg sealed "$(jq -r .prior_evidence_sha256 "$(chain_recovery_result_dir)/seal.json")" \
      '{units_lock_sha256:$units, scope_lock_sha256:$scope, rolling_context_sha256:(if $context == "" then null else $context end), sealed_evidence_sha256:$sealed}')" || return 1
  jq -nc --arg id "$id" --argjson plan "$plan" --argjson bound "$bound" --arg command "$2" '
    {id:$id, plan:$plan, bound:$bound,
     units:($plan.units | map($plan.grants[.id] as $g | {id, action, reason, effect:({preserve:"keep-completion", revalidate:"recheck"}[.action] // "call-worker"),
       max_worker_turns:($g.worker_calls * (1 + $g.final_repair)), final_repair:$g.final_repair, used:$plan.carried[.id]})),
     max_worker_turns:($plan.grants | map(.worker_calls * (1 + .final_repair)) | add),
     approval_file:".claude/ALLOW_CHAIN_RECOVERY_REPLAN",
     approval_action:"사용자 승인 뒤 원본 체크아웃의 .claude/ALLOW_CHAIN_RECOVERY_REPLAN 에 이 id 한 줄을 씁니다.", apply_command:$command}'
}

chain_recovery_status_superseding() { # successor ID of the incomplete journal, command
  local FEATURE_RESULT_RECOVERY="" journal="$WORK_DIR/recovery/supersede/$1"
  if ! chain_recovery_supersede_ready "$1"; then recovery_guard_publish BLOCKED_UNSAFE SUPERSESSION_INCOMPLETE "$journal/journal.json"; fi
  if ! jq -e . "$journal/plan.json" >/dev/null 2>&1; then return 1; fi
  jq -c --arg id "$1" --arg command "$2" --argjson verdict "${FEATURE_RESULT_RECOVERY:-null}" '{plan_id:$id, status:"SUPERSEDING", next_unit:null, next_action:null, next_role:"none", reason:null, resume_approval_id:null,
    units:(.units | map({id, action})), cost:"UNKNOWN", state:"SUPERSEDING", verdict:null, next_command:$command,
    condition:"중단된 세대 교체가 있습니다. 다음 실행이 새 승인 없이 같은 기록으로 마저 끝냅니다."}
    | if $verdict == null then . else . + {next_action:$verdict.next_action, reason:$verdict.reason, verdict:$verdict,
        condition:"중단된 세대 교체를 이어 갈 수 없습니다. 소스·index·계약·이전 세대 기록과 봉인한 후속 세대를 승인 시점의 상태로 복원한 뒤 실행합니다. 승인 소비만 남은 교체는 .claude/ALLOW_CHAIN_RECOVERY_REPLAN 에 그 후속 ID 한 줄이 있어야 합니다."} end' "$journal/plan.json"
}

chain_recovery_status_turn() { # completed unit → the first later unit that is not complete, or nothing
  local id found=0
  for id in $(unit_ids); do
    if [ "$found" = 1 ] && ! unit_done_valid "$id"; then printf '%s\n' "$id"; return 0; fi
    [ "$id" != "$1" ] || found=1
  done
}

# A guard that stops the next run before any check leaves no record to read, so the status
# derives the same verdict from the same guard. A record of that very stop is shown as it is.
chain_recovery_status_guard() { # unit or '', mode, guard rc, reason, condition, evidence...; fills the fields of chain_recovery_status
  local FEATURE_RESULT_RECOVERY=""
  chain_recovery_guard_verdict "$1" "$2" "$3" "$4" "${@:6}"
  jq -ne --argjson a "$verdict" --argjson b "$CHAIN_RECOVERY_VERDICT_JSON" '($a | del(.recorded_at)?) == ($b | del(.recorded_at))' >/dev/null || verdict="$CHAIN_RECOVERY_VERDICT_JSON"
  next="$1" role=none state="" reason="$(jq -r .reason <<< "$verdict")" action="$(jq -r .next_action <<< "$verdict")"
  if [ "$action" = retry-check ]; then status=ACTIVE condition="작업 트리·index·기록을 읽지 못한 원인을 없앤 뒤 실행합니다. 새 승인은 필요 없습니다."
  else status=STALE condition="$5"; fi
}

chain_recovery_status_source() { # unit whose turn it is or '', guard rc; the source guard of the unit loop or of the final checks
  local dir
  dir="$(chain_recovery_result_dir)"
  if [ "$2" = 1 ] && { [ -e "$(native_pending_file)" ] || [ -L "$(native_pending_file)" ]; }; then
    chain_recovery_status_guard "$1" initial 1 NATIVE_REQUEST_PENDING "열린 native 요청을 끝낸 뒤 실행합니다." "$(native_pending_file)"
  else
    chain_recovery_status_guard "$1" initial "$2" SOURCE_CHANGED "작업 트리를 승인하거나 마지막으로 검증한 복구 상태로 되돌린 뒤 실행합니다." "$dir/plan.json" "$dir/progress.json"
  fi
}

chain_recovery_status() { # read-only, also used by --contract-impact
  local id action="" status=ACTIVE state="" next="" role=none dir results resume="" reason="" valid newest file verdict=null decided="" phase="" run command condition="" mode passed open turn link rc=0 extra='{}'
  run="bash $SKILL_DIR/scripts/feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID}"
  open="$(chain_recovery_supersede_open)" || rc=$?
  case "$rc" in 0) chain_recovery_status_superseding "$open" "$run"; return;; 1) ;; *) return 1;; esac
  CHAIN_RECOVERY_PLAN="$(chain_recovery_read_active)" || return 1
  CHAIN_RECOVERY_ID="$(printf '%s\n' "$CHAIN_RECOVERY_PLAN" | sha256_stdin)" || return 1
  dir="$(chain_recovery_result_dir)"
  command="$run"
  if [ -e "$dir/cancelled.json" ] || [ -L "$dir/cancelled.json" ]; then
    status=CANCELLED
    resume="$(chain_recovery_cancel_resume_id)" || return 1
    condition="같은 계획을 이어 가려면 사용자 승인을 받아 resume_approval_id 를 .claude/ALLOW_CHAIN_RECOVERY 에 기록한 뒤 실행합니다."
  elif chain_recovery_gap_permitted && [ "$(doc_gap_next_step)" = WAITING_USER ]; then
    status=WAITING_USER
    next="$(doc_gap_field '.unit_id')" || return 1
    action=answer command=""
    condition="대기 중인 질문의 답을 --record-decision 으로 기록하고 계약에 반영해야 합니다."
    if file="$(chain_recovery_newest "$dir/results/$next"/verdict.json "$dir/results/$next"/*/verdict.json)"; then verdict="$(jq -c . "$file")" || return 1; fi
  elif ! chain_recovery_gap_permitted && next="$(chain_recovery_gap_undeliverable)"; then
    chain_recovery_status_guard "$next" initial 1 GAP_BINDING_MISMATCH "승인된 답을 원래 워커 대화에 보낼 근거를 복원한 뒤 실행합니다." "$DOC_GAP_RESUME"
  elif rc=0; chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || rc=$?; [ "$rc" != 0 ]; then
    status=STALE
    condition="승인한 계약·범위·index·검사 입력으로 되돌린 뒤 실행합니다."
    # An answer that was accepted for this recovery is allowed to change the contract.
    chain_recovery_gap_permitted ||
      chain_recovery_status_guard "" initial "$rc" APPROVED_INPUTS_CHANGED "$condition" "$dir/plan.json" "$CONTRACT_FILE" "$UNITS_MANIFEST_LOCK" "$FEATURE_SCOPE_LOCK"
  else
    for id in $(unit_ids); do
      results="$dir/results/$id" valid=0 verdict=null decided="" phase="" reason="" newest=""
      if unit_done_valid "$id"; then valid=1; fi
      if file="$(chain_recovery_newest "$results"/verdict.json "$results"/*/verdict.json)"; then
        verdict="$(jq -c . "$file")" && read -r decided phase reason < <(jq -r '"\(.verdict) \(.phase) \(.reason)"' <<< "$verdict") || return 1
      fi
      # A check that started after the last verdict and left no outcome.
      if newest="$(chain_recovery_newest "$results"/verdict.json "$results"/*/verdict.json "$results"/revalidate-running "$results"/*/revalidate-running)" &&
         [ "${newest##*/}" = revalidate-running ] && [ ! -e "${newest%/*}/revalidate-failed.json" ]; then decided=UNRECORDED; fi
      if [ "$valid" = 1 ]; then
        # A stop is the last record of its run, so anything newer means that a later
        # run went past it. A confirmed failure holds until accepted progress.
        passed=("$dir/progress.json")
        case "$decided" in RETRY_CHECK|BLOCKED_UNSAFE|UNRECORDED) passed+=("$dir"/results/*/* "$dir"/results/*/*/verdict.json);; esac
        [ -z "$newest" ] || [ "$(chain_recovery_newest "$newest" "${passed[@]}")" = "$newest" ] || continue
        case "$decided:$phase" in
          RETRY_CHECK:*|BLOCKED_UNSAFE:*|REPLAN_REQUIRED:*|UNRECORDED:*) ;;
          RERUN_REQUIRED:final-*) [ ! -e "$results/late.json" ] || continue;;
          :) # A generation begun by an earlier runtime recorded the failure without a verdict.
            for mode in final-preserve final-late final-worker final-text; do
              [ -e "$results/$mode/revalidate-failed.json" ] || continue
              case "$mode" in final-preserve|final-late) decided=REPLAN_REQUIRED phase=$mode;; *) [ -e "$results/late.json" ] || phase=$mode;; esac
              break
            done
            [ -n "$phase" ] || continue;;
          *) continue;;
        esac
      fi
      next="$id"
      action="$(chain_recovery_action "$id")" || return 1
      if [ "$valid" = 1 ] || [ -f "$results/late.json" ]; then action=repair; fi
      # A completed unit waits for the final checks, which follow every open unit.
      turn="$id"
      if [ "$valid" = 1 ]; then turn="$(chain_recovery_status_turn "$id")"; fi
      rc=0; chain_recovery_source_permitted "${turn:-$id}" || rc=$?
      if [ "$rc" != 0 ] && ! { [ "$valid" = 1 ] && [ "$phase" = initial ]; }; then
        chain_recovery_status_source "$turn" "$rc"
        break
      elif [ -n "$turn" ] && read -r mode link < <(chain_recovery_loop_link "$turn"); then
        chain_recovery_status_guard "$turn" "$mode" 1 RECORD_SYMLINKED "링크로 바뀐 복구 기록 경로를 원래 디렉터리와 파일로 되돌린 뒤 실행합니다." "$link"
        break
      elif [ -z "$turn" ] && read -r turn mode link < <(chain_recovery_final_link "$(chain_recovery_progress_tree)"); then
        chain_recovery_status_guard "$turn" "$mode" 1 RECORD_SYMLINKED "링크로 바뀐 복구 기록 경로를 원래 디렉터리와 파일로 되돌린 뒤 실행합니다." "$link"
        break
      elif native_worker_pending "$id"; then
        role=resume-existing decided=""
      else
        case "$decided:$action" in
          UNRECORDED:*) status=STALE; condition="결과가 기록되지 않은 검사가 있습니다. 다음 실행은 그 예약을 보관하고 멈추며, 같은 명령을 한 번 더 실행하면 검사부터 다시 합니다.";;
          RETRY_CHECK:*) condition="verdict 의 evidence 가 가리키는 검사 중단 원인을 없앤 뒤 실행합니다. 새 승인은 필요 없습니다.";;
          BLOCKED_UNSAFE:*) status=STALE; condition="verdict 의 evidence 가 가리키는 기록·소스·입력을 승인하거나 마지막으로 검증한 상태로 복원한 뒤 실행합니다.";;
          REPLAN_REQUIRED:*) status=STALE
            if [ "$verdict" = null ]; then condition="이전 런타임이 판정 없이 남긴 마지막 검사 실패입니다. 일반 실행이 모델을 부르지 않고 판정을 기록하면 후속 계획을 볼 수 있습니다."
            else state=REPLAN_REQUIRED command=""; condition="이 계획에 남은 권한으로는 계속할 수 없습니다. 일반 실행은 모델을 부르지 않고 같은 판정으로 멈춥니다."; fi;;
          *:preserve) status=STALE; condition="보존하기로 승인한 완료 기록을 승인 시점의 상태로 복원한 뒤 실행합니다.";;
          *:continue|*:resume|RERUN_REQUIRED:*) role=worker;;
          :repair) role=conditional-worker;;
          *:revalidate|*:rerun)
            if chain_recovery_attempt_phase "$id" attempt.ready || [ -f "$results/revalidate-failed.json" ]; then role=worker
            elif [ "$action" = rerun ] && ! jq -e --arg id "$id" 'any(.units[]; .id==$id and .text_approval!=null)' <<< "$CHAIN_RECOVERY_PLAN" >/dev/null; then role=worker
            elif [ "$verdict" = null ]; then role=conditional-worker; fi;;
        esac
      fi
      case "$decided:$action" in
        UNRECORDED:*) action=inspect reason=UNRECORDED_TEST_OUTCOME;;
        RETRY_CHECK:*) action=retry-check;;
        BLOCKED_UNSAFE:*) action=resolve-unsafe;;
        REPLAN_REQUIRED:*) action=""; [ "$phase" = initial ] || reason=FINAL_REVALIDATION_FAILED;;
        *:repair) reason=FINAL_REVALIDATION_FAILED;;
        *) reason="";;
      esac
      break
    done
    if [ -z "$next" ] && [ -z "$action" ]; then
      verdict=null reason=""
      rc=0; chain_recovery_source_permitted "$id" || rc=$?
      if [ "$rc" != 0 ]; then chain_recovery_status_source "" "$rc"
      elif read -r turn mode link < <(chain_recovery_final_link "$(chain_recovery_progress_tree)"); then
        chain_recovery_status_guard "$turn" "$mode" 1 RECORD_SYMLINKED "링크로 바뀐 복구 기록 경로를 원래 디렉터리와 파일로 되돌린 뒤 실행합니다." "$link"
      else role=review-after-checks; fi
    fi
  fi
  if [ "$state" = REPLAN_REQUIRED ]; then
    extra="$(jq -nc --argjson replan "$(chain_recovery_replan_preview successor "$run")" --argjson release "$(chain_recovery_replan_preview release "$run")" '{replan:$replan, release:$release}')" || return 1
    if jq -e '.replan.id != null' <<< "$extra" >/dev/null; then
      action=replan command="$run"
      condition="이 계획에 남은 권한으로는 계속할 수 없습니다. replan(이어서 복구) 또는 release(계약 변경을 위해 해제) 중 사용자가 승인한 쪽의 id 한 줄을 .claude/ALLOW_CHAIN_RECOVERY_REPLAN 에 쓴 뒤 실행합니다. 승인 없이 실행하면 같은 판정으로 멈춥니다."
    else
      condition="$(chain_recovery_blocked_text "$(jq -c .replan.blocked <<< "$extra")"). 이 근거를 먼저 해결해야 후속 계획을 만들 수 있습니다."
    fi
  fi
  jq -nc --arg plan "$CHAIN_RECOVERY_ID" --arg status "$status" --arg unit "$next" --arg action "$action" \
    --arg role "$role" --arg resume "$resume" --arg reason "$reason" --argjson units "$(jq -c '[.units[] | {id, action}]' <<< "$CHAIN_RECOVERY_PLAN")" \
    --arg state "${state:-$status}" --argjson verdict "$verdict" --arg command "$command" --arg condition "$condition" --argjson extra "$extra" \
    'def nn: if . == "" then null else . end;
     {plan_id:$plan,status:$status,next_unit:($unit|nn),next_action:($action|nn),
      next_role:$role,reason:($reason|nn),resume_approval_id:($resume|nn),units:$units,cost:"UNKNOWN",
      state:$state,verdict:$verdict,next_command:($command|nn),condition:($condition|nn)} + $extra'
}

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
        jq -es --arg g "$CHAIN_RECOVERY_ID" --arg u "$id" --arg n "$nonce" "$CHAIN_RECOVERY_RECEIPT_JQ"'
          length==1 and (.[0] | receipt_fields and .id==$g and .unit==$u and .verdict=="PASS"
            and (.tree | type=="string" and test("^[a-f0-9]{40,64}$"))
            and (.run_id | type=="string" and test("^revalidate-receipt\\.[a-zA-Z0-9]{6}$"))) and
          .[0].run_id != $n' "$pass" >/dev/null || continue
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
