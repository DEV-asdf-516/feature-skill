#!/usr/bin/env bash
# Recovery-owned DOC_GAP publication, witnesses, approvals and chained answers.
# Loaded by ../chain-recovery.sh; definitions only. See README.md.

# The official DOC_GAP checkpoint authorizes only a narrow document/ledger
# transition, not a change to scope, policy, index, or working files.
chain_recovery_gap_fixed() { # [witness [validated old unit and feature lock SHA-256]]
  local p
  (set -o pipefail; {
    contract_change_policy_sha || return 1
    printf '%s\0' "${TARGETED_TEST_UNSET_ENV:-}" "${TARGETED_TEST_TIMEOUT_SEC:-}" "${UNIT_CHECK_TIMEOUT_SEC:-}"
    p="$CONTRACT_REQUEST_TXT"
    [ -f "$p" ] && [ ! -L "$p" ] && sha256_stdin < "$p" || return 1
    if [ "$#" = 3 ]; then
      [[ "$2" =~ ^[0-9a-f]{64}$ && "$3" =~ ^[0-9a-f]{64}$ ]] || return 1
      printf '%s\n' "$2" "$3"
    else
      for p in "$UNITS_MANIFEST_LOCK" "$FEATURE_SCOPE_LOCK"; do
        [ -f "$p" ] && [ ! -L "$p" ] || return 1
        sha256_stdin < "$p" || return 1
      done
    fi
    chain_recovery_gap_frozen_state "${1:-}"
  } | sha256_stdin)
}

# G1 replaces last_accept as part of accepting the linked DEC. Compare the
# original receipt in the frozen hash only after verifying this exact transition.
# Older witnesses keep their original, stricter full-state comparison.
chain_recovery_gap_frozen_state() { # witness path or empty when sealing the question
  local witness="${1:-/dev/null}" current
  current="$(contract_file_sha "$CONTRACT_FILE")" && [ -n "$current" ] || return 1
  jq -ceS --slurpfile w "$witness" --arg now "$current" '
    select(.canonical_sha256==$now and .pending==null)
    | if ($w[0].prior_receipt // null) != null and $now != $w[0].event.contract_base_sha then
        select(.last_accept=={role:"ORCHESTRATOR", stage:null, round:null, checkpoint_sha256:null,
          base_sha:$w[0].event.contract_base_sha, new_sha:$now})
        | del(.last_accept) + ($w[0].prior_receipt | with_entries(select(.key=="last_accept")))
      else . end
    | del(.journal,.canonical_sha256,.updated_at,.pending)' "$CONTRACT_STATE"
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
  chain_recovery_gap_fixed "$witness" "$(jq -r --arg p "$UNITS_MANIFEST_LOCK" '.locks[$p]' "$witness")" \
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
    --slurpfile state "$CONTRACT_STATE" \
    '{version:1, plan_id:$plan, fixed:$fixed, result_sha:$result, event:$event, recovery_attempt:$attempt, worker_owner:$owner,
      prior_receipt:($state[0] | with_entries(select(.key=="last_accept"))), locks:{($u):$us,($f):$fs}}' > "$tmp" &&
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
    "") fixed="$(chain_recovery_gap_fixed "$recorder")" || return 1;;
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
    # Bash 3.2 with nounset treats the first empty array expansion as unbound.
    for key in ${seen[@]+"${seen[@]}"}; do [ "$event" != "$key" ] || return 1; done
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
