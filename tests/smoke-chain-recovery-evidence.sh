#!/usr/bin/env bash
# Focused recovery evidence regressions. Real record readers/state transitions,
# synthetic trees and bounded-check transport; no model, network, build or full smoke.
# smoke-shards: receipts | obligations | discards | context | outcomes | input-bindings | legacy-freshness | obligation-presence | final-resume | final-corrupt | final-refresh | parent-integrity | run-binding | binding-matrix | binding-compat
set -eu
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPDIR="$(cd "${TMPDIR:-/tmp}" && pwd -P)"; export TMPDIR
TMP="$(mktemp -d "${TMPDIR:-/tmp}/chain-evidence.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
source "$ROOT/tests/case-select.sh"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
sha256_stdin() { shasum -a 256 | awk '{print $1}'; }
TREE="$(printf '%040d' 1)"; OTHER="$(printf '%040d' 2)"; HASH="$(printf '%064d' 3)"
EMPTY="$(printf '[]' | sha256_stdin)"
fixture() {
  WORK_DIR="$TMP/$1"; mkdir -p "$WORK_DIR/units/u"; FEATURE_SKILL_DIR="$ROOT/.claude/skills/feature"
  source "$FEATURE_SKILL_DIR/scripts/lib/contract/chain-recovery.sh"
  chain_recovery_contract_binding() { echo "$HASH"; }
  CHAIN_RECOVERY_PLAN="$(jq -nc --arg t "$TREE" --arg h "$HASH" '{version:1,tree:$t,units:[{id:"u",action:"revalidate",prior_evidence:$h}]}')"
  CHAIN_RECOVERY_ID="$(printf '%s\n' "$CHAIN_RECOVERY_PLAN" | sha256_stdin)"
  DIR="$WORK_DIR/recovery/approved/$CHAIN_RECOVERY_ID"; mkdir -p "$DIR/results/u"
  seal "$CHAIN_RECOVERY_PLAN"
  printf '{}\n' > "$WORK_DIR/units/u/done-tree.json"
  printf 'PASS\n' > "$WORK_DIR/units/u/targeted-test-01.log"
  jq -nc --arg h "$HASH" '{fingerprint:$h}' > "$WORK_DIR/units/u/contract.json"
}
seal() { # actual immutable plan binding, without a pack (never exercising activation)
  local plan="$1" id dir
  id="$(printf '%s\n' "$plan" | sha256_stdin)"; dir="$WORK_DIR/recovery/approved/$id"; mkdir -p "$dir"
  printf '%s\n' "$plan" > "$dir/plan.json"
  jq -nc --arg id "$id" --arg h "$HASH" '{version:1,approval_id:$id,plan_sha256:$id,prior_evidence_sha256:$h}' > "$dir/seal.json"
  printf '%s\n' "$id" > "$dir/approval.receipt"
}
# Ordinary external inputs are fixed. Each case reloads all real recovery functions.
snapshot_worktree_tree() { echo "$TREE"; }
chain_recovery_contract_binding() { echo "$HASH"; }
unit_contract_dir() { echo "$WORK_DIR/units/$1"; }
unit_check_configured() { return 1; }
unit_ids() { echo u; }
log() { :; }
write_receipt() { chain_recovery_write_receipt u "$DIR/results/u" "$HASH" "$TREE" "$EMPTY" '[]' revalidate-receipt.abcdef "$WORK_DIR/units/u/targeted-test-01.log"; }

if smoke_case receipts; then (
  fixture receipts
  chain_recovery_done_evidence() { echo "$HASH"; }
  chain_recovery_live_ignored_manifest() { printf '[]'; }
  chain_recovery_live_ignored_sha() { echo "$EMPTY"; }
  chain_recovery_inputs_current() { return 0; }
  write_receipt; rec="$DIR/results/u/revalidate.json"; cp "$rec" "$TMP/pristine"
  chain_recovery_receipt_inputs u "$rec" || fail 'valid PASS inputs rejected'
  jq --arg t "$OTHER" '.tree=$t' "$rec" > "$TMP/edit"; mv "$TMP/edit" "$rec"
  ! chain_recovery_receipt_inputs u "$rec" || fail 'P1-01: changed receipt tree accepted as PASS'
  ! chain_recovery_receipt_intact u "$rec" "$HASH" || fail 'changed receipt reused at initial check'
  ! chain_recovery_late_pass_receipt u "$rec" "$OTHER" "$EMPTY" "$HASH" || fail 'changed receipt reused by late repair'
  cp "$TMP/pristine" "$rec"
  chain_recovery_receipt_inputs u "$rec" || fail 'valid saved lineage rejected after replay'
  # Progress can advance without rewriting the original verified snapshot.
  jq -nc --arg id "$CHAIN_RECOVERY_ID" --arg t "$OTHER" '{version:1,id:$id,tree:$t}' > "$DIR/progress.json"
  chain_recovery_receipt_intact u "$rec" "$HASH" || fail 'later progress invalidated historical PASS'
  rm "$DIR/progress.json"
  jq 'del(.lineage_done_tree_sha256)' "$rec" > "$TMP/edit"; mv "$TMP/edit" "$rec"
  ! chain_recovery_receipt_intact u "$rec" "$HASH" || fail 'partial new witness masquerades as legacy v2'
  cp "$TMP/pristine" "$rec"
  # Earlier v2 is retained, not relabeled corrupt, but must run a fresh check.
  jq 'del(.lineage_version,.lineage_progress_tree,.lineage_done_tree_sha256)' "$rec" > "$TMP/edit"; mv "$TMP/edit" "$rec"
  chain_recovery_receipt_intact u "$rec" "$HASH" || fail 'legacy v2 wrongly declared corrupt'
  all_units_done() { return 0; }
  chain_recovery_final_link() { return 1; }
  chain_recovery_final_mode() { echo final-provisional; }
  chain_recovery_revalidate() { printf '%s\n' "$2" >> "$WORK_DIR/checks"; return 0; }
  chain_recovery_close_obligations() { return 0; }
  jq -nc --arg id "$CHAIN_RECOVERY_ID" '{version:1,approval_id:$id}' > "$WORK_DIR/recovery/active.json"
  saved_id="$CHAIN_RECOVERY_ID"; saved_plan="$CHAIN_RECOVERY_PLAN"
  chain_recovery_finish_units || fail 'legacy v2 cannot refresh and finish'
  [ "$(cat "$WORK_DIR/checks")" = "final-provisional-$TREE-$EMPTY" ] || fail 'legacy v2 bypassed fresh check'
  CHAIN_RECOVERY_ID="$saved_id"; CHAIN_RECOVERY_PLAN="$saved_plan"
  cp "$TMP/pristine" "$rec"
  rm "$DIR/finished" "$WORK_DIR/checks"
  jq -nc --arg id "$CHAIN_RECOVERY_ID" '{version:1,approval_id:$id}' > "$WORK_DIR/recovery/active.json"
  chain_recovery_finish_units || fail 'current witnessed PASS cannot finish'
  [ ! -e "$WORK_DIR/checks" ] || fail 'already-current witnessed PASS reruns unnecessarily'
  CHAIN_RECOVERY_ID="$saved_id"; CHAIN_RECOVERY_PLAN="$saved_plan"
  chain_recovery_done_evidence() { echo "$HASH"; }
  late="$DIR/results/u/late-recheck-$TREE-$EMPTY"; mkdir "$late"
  jq 'del(.lineage_version,.lineage_progress_tree,.lineage_done_tree_sha256)' "$rec" > "$late/revalidate.json"
  ! chain_recovery_late_pass_current u "$DIR/results/u" || fail 'legacy late PASS claims freshness'
  chain_recovery_late_pass_provisional u "$DIR/results/u" || fail 'legacy late PASS cannot become provisional'
  # A v1 receipt keeps its existing schema and check semantics.
  jq '.version=1 | del(.lineage_version,.lineage_sha256,.lineage_progress_tree,.lineage_done_tree_sha256,.test_executed)' "$TMP/pristine" > "$rec"
  chain_recovery_receipt_intact u "$rec" "$HASH" || fail 'legacy v1 rejected'
  pass 'P1-01: tree mutation rejected in normal/late readers; legacy v2 refreshes, v1 preserved'
) || exit; smoke_case_done receipts; fi

if smoke_case obligations; then (
  fixture obligations
  pred="$CHAIN_RECOVERY_ID"
  release="$(jq -nc --arg p "$pred" --arg t "$TREE" '{version:2,kind:"release",tree:$t,predecessor:{id:$p},carried:{},obligations:[{released:$p,units:["u"]}]}')"
  next="$(printf '%s\n' "$release" | sha256_stdin)"; seal "$release"
  mkdir -p "$WORK_DIR/recovery/obligations"
  jq -nc --arg n "$next" '{version:1,successor:$n,kind:"release"}' > "$DIR/superseded.json"
  jq -nc --arg p "$pred" '{version:1,approval_id:$p}' > "$DIR/released"
  record="$WORK_DIR/recovery/obligations/$pred.json"
  jq -c '{version:1,released_from:.predecessor.id,units:.obligations[0].units,carried}' <<< "$release" > "$record"
  cp "$record" "$TMP/obligation"
  [ "$(chain_recovery_open_obligations | jq -r '.[0].units[0]')" = u ] || fail 'valid release obligation missing'
  jq '.units=[]' "$record" > "$TMP/edit"; mv "$TMP/edit" "$record"
  ! chain_recovery_open_obligations >/dev/null || fail 'P1-02: edited empty obligation removes revalidation'
  ! chain_recovery_generation_closed "$DIR" || fail 'altered release declares generation closed'
  cp "$TMP/obligation" "$record"; rm "$record"
  ! chain_recovery_open_obligations >/dev/null || fail 'deleted obligation is treated as none'
  rmdir "$WORK_DIR/recovery/obligations"
  ! chain_recovery_open_obligations >/dev/null || fail 'deleted directory is treated as none'
  mkdir "$WORK_DIR/recovery/obligations"; cp "$TMP/obligation" "$record"
  chain_recovery_generation_closed "$DIR" || fail 'intact released generation not closed'
  closing="$(jq -nc --arg p "$pred" --arg t "$TREE" '{version:1,tree:$t,units:[{id:"u",action:"revalidate"}],obligations:[{released:$p,units:["u"]}]}')"
  by="$(printf '%s\n' "$closing" | sha256_stdin)"; seal "$closing"; bd="$WORK_DIR/recovery/approved/$by"
  jq -nc --arg by "$by" '{version:1,approval_id:$by}' > "$bd/finished"
  jq -nc --arg p "$pred" --arg by "$by" '{version:1,released:$p,closed_by:$by,units:["u"]}' > "$WORK_DIR/recovery/obligations/$pred.closed-$by.json"
  ! chain_recovery_open_obligations >/dev/null || fail 'closure with no actual checked unit accepted'
  mkdir -p "$bd/results/u"; printf '%s\n' "$by" > "$bd/results/u/attempt.ready"
  [ "$(chain_recovery_open_obligations)" = '[]' ] || fail 'bound checked closure rejected'
  # Moving/removing release metadata cannot hide its released marker either.
  rm "$record" "$DIR/superseded.json"
  ! chain_recovery_open_obligations >/dev/null || fail 'released marker lost its obligation'
  pass 'P1-02: release/closure match approved scope; empty, missing and unproved records fail closed'
) || exit; smoke_case_done obligations; fi

if smoke_case discards; then (
  fixture discards
  CHAIN_RECOVERY_PLAN='{"version":2,"grants":{"u":{"worker_calls":2}}}'
  mkdir -p "$WORK_DIR/native-agent/requests" "$WORK_DIR/native-agent/results"
  chain_recovery_attempt_mark u attempt.ready
  chain_recovery_open_worker_gap() { return 1; }
  chain_recovery_discarded_request() { echo "$RID"; }
  chain_recovery_decide() { CHAIN_RECOVERY_VERDICT_JSON='{}'; VERDICT="$3 $4"; return 2; }
  request() { # id state [DENIED]
    RID="$1"
    jq -nc --arg id "$RID" --arg t "$TREE" --arg state "$2" --arg deny "${3:-}" --arg root "$(pwd -P)" '
      {version:1,request_id:$id,role:"WORKER",slot:"WORKER|u|worker",backend:"claude_native",state:"ABANDONED",abandoned_from_state:$state,
       abandoned_dispatch_evidence:(if $deny=="" then null else {verdict:$deny} end),pre_tree:$t,pre_state:{before_tree:$t},worktree_root:$root}' > "$WORK_DIR/native-agent/requests/$RID.json"
    jq -nc --arg id "$RID" '{version:1,request_id:$id,agent_id:"agent"}' > "$WORK_DIR/native-agent/results/$RID.capture.json"
    echo "$TREE" > "$WORK_DIR/units/u/worker-before.tree"
  }
  request r1 RESULT_READY
  [ "$(chain_recovery_attempt_turns u)" = 1 ] || fail 'live attempt missing'
  chain_recovery_retire_discarded_worker u || fail 'official discard retirement failed'
  [ "$(chain_recovery_attempt_turns u)" = 1 ] || fail 'P1-03: retired executed request refunded its call'
  chain_recovery_dispatch_permitted u false '' || fail 'second granted call refused'
  request r2 RESULT_READY; chain_recovery_retire_discarded_worker u
  [ "$(chain_recovery_attempt_turns u)" = 2 ] || fail 'two discards not counted'
  ! chain_recovery_dispatch_permitted u false '' || fail 'third worker call granted'
  request r3 PREPARED; chain_recovery_retire_discarded_worker u
  request r4 DISPATCHED DENIED; chain_recovery_retire_discarded_worker u
  [ "$(chain_recovery_attempt_turns u)" = 2 ] || fail 'PREPARED/DENIED charged as executed'
  mkdir -p "$WORK_DIR/recovery/approved/duplicate/results/u"
  cp -R "$DIR/results/u/discarded" "$WORK_DIR/recovery/approved/duplicate/results/u/"
  [ "$(chain_recovery_carried u | jq -r '.u.worker_attempts')" = 2 ] || fail 'carried counts missing or duplicated'
  rm "$WORK_DIR/native-agent/results/r1.capture.json"
  ! chain_recovery_attempt_turns u >/dev/null || fail 'uncertain completion silently refunded'
  ! chain_recovery_dispatch_permitted u false '' || fail 'uncertain call permits dispatch'
  [ "$VERDICT" = 'BLOCKED_UNSAFE ATTEMPT_BUDGET_UNREADABLE' ] || fail 'uncertainty is incorrectly reported as exhausted allowance'
  jq -nc '{version:1,request_id:"r1",agent_id:"agent"}' > "$WORK_DIR/native-agent/results/r1.capture.json"
  echo '{"previous_gap_witnesses":{},"previous_discarded_requests":["r1","r2"]}' > "$DIR/results/u/late.json"
  chain_recovery_attempt_mark u late.ready
  [ "$(chain_recovery_attempt_turns u)" = 0 ] || fail 'late repair inherits consumed earlier slots'
  echo "$TREE" > "$WORK_DIR/units/u/worker-before.tree"
  [ "$(chain_recovery_attempt_turns u)" = 1 ] || fail 'late repair new worker not counted'
  pass 'P1-03: retired requests count once across generations; PREPARED/DENIED excluded; late allowance resets'
) || exit; smoke_case_done discards; fi

if smoke_case context; then (
  fixture context
  CONTRACT_FILE="$WORK_DIR/contract.json"; echo '{"implementation":{"tests":[]}}' > "$CONTRACT_FILE"
  unit_ids() { printf 'p\nu\n'; }
  unit_json() { jq -nc --arg id "$1" '{scope:{files:[("src/"+$id)]},implementation_refs:[],test_refs:[]}'; }
  chain_recovery_action() { echo rerun; }
  chain_recovery_tree_required() { return 0; }
  chain_recovery_tree_delta() { echo '[]'; }
  mkdir -p "$WORK_DIR/units/p" "$DIR/results/p"
  echo ready > "$DIR/results/p/attempt.ready"
  echo '{"completed_at":"now"}' > "$WORK_DIR/units/u/done.json"
  jq -nc --arg t "$TREE" '{version:1,unit_id:"u",completed_at:"now",tree:$t}' > "$WORK_DIR/units/u/done-tree.json"
  old='{"updates":[{"upsert":[{"kind":"CONSTRAINT","subject":"API","value":"v1"}],"remove":[]},{"upsert":[],"remove":[{"kind":"CONSTRAINT","subject":"API"}]}]}'
  printf '%s\n' "$old" > "$WORK_DIR/units/p/context-updates.json"
  tar -cf "$DIR/unit-evidence.tar" -C "$WORK_DIR" units/p/context-updates.json
  jq '.updates|=reverse' <<< "$old" > "$WORK_DIR/units/p/context-updates.json"
  rc=0; chain_recovery_reuse_candidate u "$OTHER" || rc=$?
  [ "$rc" = 1 ] && [ "$CHAIN_RECOVERY_WHY_REASON" = CONTEXT_CHANGED ] || fail 'P2-08: reversed context operations considered equal'
  jq '.updates += [{upsert:[{kind:"REUSE",subject:"src/p",value:"irrelevant"}],remove:[]}]' <<< "$old" > "$WORK_DIR/units/p/context-updates.json"
  chain_recovery_reuse_candidate u "$OTHER" || fail 'irrelevant path-local REUSE still blocks'
  printf '%s\n' "$old" > "$WORK_DIR/units/p/context-updates.json"
  chain_recovery_reuse_candidate u "$OTHER" || fail 'same ordered context rejected'
  pass 'P2-08: operation order retained; irrelevant REUSE and identical context remain reusable'
) || exit; smoke_case_done context; fi

if smoke_case outcomes; then (
  fixture outcomes
  source "$FEATURE_SKILL_DIR/scripts/fast-check.sh"
  TARGETED_TEST_UNSET_ENV=''; TEST_ENV_FAILURE_PATTERN='Cannot connect to the Docker daemon'
  chain_recovery_done_evidence() { echo "$HASH"; }
  chain_recovery_live_ignored_manifest() { printf '[]'; }
  chain_recovery_live_ignored_sha() { echo "$EMPTY"; }
  chain_recovery_inputs_current() { return 0; }
  chain_recovery_scope_matches() { return 0; }
  chain_recovery_reuse_candidate() { return 0; }
  unit_done_valid() { return 0; }
  unit_json() { echo '{"targeted_test":{"argv":["bash","-c","test stub"],"timeout_sec":5}}'; }
  unit_test_command_require() { UNIT_TEST_ARGV0="$2"; }
  unit_check_run() { return 0; }
  unit_verify_last_n() { echo 0; }
  bounded_group_run() { echo "$OUTPUT" > "$5"; BOUNDED_EXIT_CODE=1; BOUNDED_TIMED_OUT=0; BOUNDED_GROUP_CLEANUP=clean; }
  chain_recovery_decide() { VERDICT="$3 $4"; case "$3" in RERUN_REQUIRED) return 1;; RETRY_CHECK|BLOCKED_UNSAFE) return 2;; esac; }
  rm "$WORK_DIR/units/u/targeted-test-01.log"
  OUTPUT='Cannot connect to the Docker daemon'; rc=0
  chain_recovery_revalidate u || rc=$?
  [ "$rc" = 2 ] && [ "$VERDICT" = 'RETRY_CHECK TARGETED_TEST_INCONCLUSIVE' ] && [ ! -e "$DIR/results/u/revalidate-failed.json" ] && [ ! -e "$DIR/results/u/revalidate-running" ] || fail "P1-06: environment failure permits worker repair: $rc $VERDICT"
  rm "$WORK_DIR/units/u/targeted-test-01.log"
  OUTPUT='Assertion failed: expected true'; rc=0
  chain_recovery_revalidate u || rc=$?
  [ "$rc" = 1 ] && [ "$VERDICT" = 'RERUN_REQUIRED TARGETED_TEST_FAILED' ] && [ -f "$DIR/results/u/revalidate-failed.json" ] || fail 'assertion failure no longer permits approved repair'
  # Interrupted old-v2 publication is retained, then refreshed once without a worker.
  for legacy in old-v2 v1; do
  fixture "reservation-$legacy"
  chain_recovery_done_evidence() { echo "$HASH"; }
  chain_recovery_live_ignored_manifest() { printf '[]'; }
  chain_recovery_live_ignored_sha() { echo "$EMPTY"; }
  chain_recovery_inputs_current() { return 0; }
  chain_recovery_scope_matches() { return 0; }
  chain_recovery_decide() { VERDICT="$3 $4"; case "$3" in RERUN_REQUIRED) return 1;; RETRY_CHECK|BLOCKED_UNSAFE) return 2;; esac; }
  unit_check_configured() { return 1; }
  write_receipt; rec="$DIR/results/u/revalidate.json"
  jq --arg form "$legacy" 'del(.lineage_version,.lineage_progress_tree,.lineage_done_tree_sha256) | if $form=="v1" then .version=1 | del(.run_id,.lineage_sha256,.test_executed) else . end' "$rec" > "$TMP/edit"; mv "$TMP/edit" "$rec"
  expected=LEGACY_RECEIPT_UNVERIFIED; [ "$legacy" != v1 ] || expected=UNRECORDED_OUTCOME
  echo revalidate-receipt.abcdef > "$DIR/results/u/revalidate-running"
  rc=0; chain_recovery_revalidate u || rc=$?
  [ "$rc" = 2 ] && [ "$VERDICT" = "RETRY_CHECK $expected" ] && [ ! -e "$DIR/results/u/revalidate-running" ] || fail "$legacy interrupted PASS was accepted or declared corrupt"
  unit_verify_last_n() { echo 1; }
  bounded_group_run() { echo PASS > "$5"; BOUNDED_EXIT_CODE=0; BOUNDED_TIMED_OUT=0; BOUNDED_GROUP_CLEANUP=clean; }
  chain_recovery_reuse_candidate() { return 0; }
  chain_recovery_revalidate u || fail 'old-v2 fresh check cannot resume'
  jq -e '.lineage_progress_tree and .lineage_done_tree_sha256' "$rec" >/dev/null || fail 'fresh check did not migrate legacy witness'
  done
  pass 'P1-06: environmental exit1 retryable; assertion exit1 deterministic; v1/old-v2 reservation refreshes once'
) || exit; smoke_case_done outcomes; fi

if smoke_case input-bindings; then (
  mkdir "$TMP/input-repo"; cd "$TMP/input-repo"
  git init -q; git config user.name fixture; git config user.email fixture@example.invalid
  printf 'input.dat\n' > .gitignore; printf 'true\n' > verify.sh
  git add .; git commit -qm fixture; TREE="$(git write-tree)"
  fixture input-bindings
  UNITS_MANIFEST_LOCK="$WORK_DIR/units.lock.json"
  echo '{"units":[{"id":"u","targeted_test":{"argv":["bash","verify.sh"]},"scope":{"files":["verify.sh"]}}]}' > "$UNITS_MANIFEST_LOCK"
  reference_path_inside() { printf '%s\n' "$1"; }
  compute_index_fingerprint() { git ls-files --stage | sha256_stdin; }
  snapshot_worktree_tree() { git write-tree; }
  chain_recovery_done_evidence() { echo "$HASH"; }
  chain_recovery_stop_verdict() { :; }
  chain_recovery_stop_at() { :; }
  chain_recovery_final_link() { return 1; }
  chain_recovery_close_obligations() { return 0; }
  all_units_done() { chain_recovery_unit_admissible u; }
  # The approved source did not yet read the ignored file.
  [ "$(chain_recovery_live_ignored_manifest u)" = '[]' ] || fail 'fixture initial ignored inputs not empty'
  printf 'grep OK input.dat\n' > verify.sh; git add verify.sh; TREE="$(git write-tree)"
  CHAIN_RECOVERY_PLAN="$(jq -c --arg root "$PWD" --arg head "$(git rev-parse HEAD)" --arg idx "$(compute_index_fingerprint)" --arg h "$HASH" '.+{worktree:$root,head:$head,index:$idx,contract_binding:$h,ignored_inputs:[]}' <<< "$CHAIN_RECOVERY_PLAN")"
  CHAIN_RECOVERY_ID="$(printf '%s\n' "$CHAIN_RECOVERY_PLAN" | sha256_stdin)"; seal "$CHAIN_RECOVERY_PLAN"
  DIR="$WORK_DIR/recovery/approved/$CHAIN_RECOVERY_ID"; mkdir -p "$DIR/results/u"
  jq -nc --arg id "$CHAIN_RECOVERY_ID" --arg t "$TREE" '{version:1,id:$id,tree:$t}' > "$DIR/progress.json"
  echo OK > input.dat; bash verify.sh > "$WORK_DIR/units/u/targeted-test-01.log"
  observed="$(chain_recovery_live_ignored_manifest u)"; digest="$(printf '%s' "$observed" | sha256_stdin)"
  chain_recovery_write_receipt u "$DIR/results/u" "$HASH" "$TREE" "$digest" "$observed" revalidate-receipt.abcdef "$WORK_DIR/units/u/targeted-test-01.log"
  rec="$DIR/results/u/revalidate.json"; cp "$rec" "$TMP/input-pass"
  # Latest genuine receipt must finish with zero extra checks.
  (
    chain_recovery_revalidate() { echo check >> "$WORK_DIR/checks"; return 2; }
    jq -nc --arg id "$CHAIN_RECOVERY_ID" '{version:1,approval_id:$id}' > "$WORK_DIR/recovery/active.json"
    chain_recovery_finish_units || fail 'valid newest receipt cannot finish'
    [ ! -e "$WORK_DIR/checks" ] || fail 'valid newest receipt repeats check'
  ) || exit
  rm "$DIR/finished"
  echo FAIL > input.dat; ! bash verify.sh >/dev/null || fail 'fixture must actually fail'
  chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || fail 'approved empty input projection unexpectedly changed'
  ! chain_recovery_receipt_inputs u "$rec" || fail 'changed input without receipt edit accepted'
  now="$(chain_recovery_live_ignored_sha u)"
  for form in v2 old-v2 v1; do
    jq --arg h "$now" --arg f "$form" '.ignored_inputs_sha256=$h |
      if $f=="v1" then .version=1 | del(.lineage_version,.lineage_sha256,.lineage_progress_tree,.lineage_done_tree_sha256,.test_executed,.run_id)
      elif $f=="old-v2" then del(.lineage_version,.lineage_progress_tree,.lineage_done_tree_sha256) else . end' "$TMP/input-pass" > "$rec"
    ! chain_recovery_receipt_inputs u "$rec" || fail "R2 P1-02: $form saved manifest mismatch takes current-hash shortcut"
    ! chain_recovery_receipt_intact u "$rec" "$HASH" || fail "$form mismatch accepted by normal reader"
    ! chain_recovery_late_pass_receipt u "$rec" "$TREE" "$now" "$HASH" || fail "$form mismatch accepted by late reader"
    (
      chain_recovery_revalidate() { echo check >> "$WORK_DIR/checks"; return 2; }
      jq -nc --arg id "$CHAIN_RECOVERY_ID" '{version:1,approval_id:$id}' > "$WORK_DIR/recovery/active.json"
      ! chain_recovery_finish_units || fail "$form mismatched inputs finished"
      [ ! -e "$DIR/finished" ] && [ ! -e "$WORK_DIR/checks" ] || fail "$form mismatch not stopped before checking"
    ) || exit
  done
  # A pending new-v2 PASS must use the same consistency predicate before replay.
  jq --arg h "$now" '.ignored_inputs_sha256=$h' "$TMP/input-pass" > "$rec"
  echo revalidate-receipt.abcdef > "$DIR/results/u/revalidate-running"
  chain_recovery_decide() { VERDICT="$3 $4"; return 2; }
  rc=0; chain_recovery_revalidate u || rc=$?
  [ "$rc" = 2 ] && [ "$VERDICT" = 'BLOCKED_UNSAFE RECEIPT_MISMATCH' ] || fail 'inconsistent interrupted PASS accepted'
  # The unchanged witnessed publication resumes without running the check again.
  echo OK > input.dat; cp "$TMP/input-pass" "$rec"
  bounded_group_run() { fail 'current pending PASS unexpectedly repeats its test'; }
  chain_recovery_decide() { VERDICT="$3 $4"; [ "$3" = REVALIDATED_PASS ]; }
  chain_recovery_revalidate u || fail 'valid current pending PASS could not resume'
  [ "$VERDICT" = 'REVALIDATED_PASS CHECKS_PASSED' ] && [ ! -e "$DIR/results/u/revalidate-running" ] || fail 'valid current pending PASS not consumed'
  pass 'R2 P1-02: real ignored input changed; all receipt forms/readers reject manifest/hash disagreement; current v2 skips checks'
  mkdir "$TMP/work-repo"; cd "$TMP/work-repo"
  git init -q; git config user.name fixture; git config user.email fixture@example.invalid
  printf 'input.dat\n.agent-work/\n' > .gitignore
  printf 'grep OK input.dat\njq -r .status .agent-work/run-state.json\ncat .agent-work/last-result.json .agent-work/units/u/done.json\n' > verify.sh
  git add .; git commit -qm fixture; echo OK > input.dat; mkdir -p .agent-work
  for WORK_DIR in .agent-work "$PWD/.agent-work"; do
    rm -f .agent-work/last-result.json
    echo '{"status":"RUNNING","updated_at":"1"}' > .agent-work/run-state.json
    UNITS_MANIFEST_LOCK="$WORK_DIR/units.lock.json"
    echo '{"units":[{"id":"u","targeted_test":{"argv":["bash","verify.sh"]},"scope":{"files":["verify.sh"]}}]}' > "$UNITS_MANIFEST_LOCK"
    paths="$(chain_recovery_ignored_paths u)" || fail "ignored paths unreadable with WORK_DIR=$WORK_DIR"
    [ "$paths" = input.dat ] || fail "runner work dir read as a test input with WORK_DIR=$WORK_DIR: $(printf '%s' "$paths" | tr '\n' ' ')"
    before="$(chain_recovery_live_ignored_manifest u)"
    echo '{"status":"NEED_USER","updated_at":"2"}' > .agent-work/run-state.json; echo '{}' > .agent-work/last-result.json
    [ "$(chain_recovery_live_ignored_manifest u)" = "$before" ] || fail "runner state writes changed the ignored inputs with WORK_DIR=$WORK_DIR"
    echo CHANGED > input.dat
    [ "$(chain_recovery_live_ignored_manifest u)" != "$before" ] || fail "real ignored input change missed with WORK_DIR=$WORK_DIR"
    echo OK > input.dat
  done
  pass 'runner work dir state (present, rewritten or absent) is never a test input; real ignored inputs still bind; relative and absolute WORK_DIR'
) || exit; smoke_case_done input-bindings; fi

if smoke_case legacy-freshness; then (
  fixture legacy-freshness
  chain_recovery_live_ignored_manifest() { printf '[]'; }
  chain_recovery_live_ignored_sha() { echo "$EMPTY"; }
  chain_recovery_inputs_current() { return 0; }
  chain_recovery_done_evidence() { echo "$HASH"; }
  chain_recovery_final_link() { return 1; }
  chain_recovery_stop_at() { :; }
  chain_recovery_stop_verdict() { :; }
  all_units_done() { chain_recovery_unit_admissible u; }
  write_receipt; rec="$DIR/results/u/revalidate.json"; cp "$rec" "$TMP/legacy-pass"
  TREE="$OTHER"; jq -nc --arg id "$CHAIN_RECOVERY_ID" --arg t "$TREE" '{version:1,id:$id,tree:$t}' > "$DIR/progress.json"
  chain_recovery_revalidate() { echo check >> "$WORK_DIR/checks"; return 2; }
  for form in v1 old-v2; do
    for tree in original changed; do
      jq --arg f "$form" --arg tree "$tree" --arg t "$TREE" '
        if $f=="v1" then .version=1 | del(.lineage_version,.lineage_sha256,.lineage_progress_tree,.lineage_done_tree_sha256,.test_executed,.run_id,.contract_binding,.unit_contract_fingerprint,.unit_check)
        else del(.lineage_version,.lineage_progress_tree,.lineage_done_tree_sha256) end |
        if $tree=="changed" then .tree=$t else . end' "$TMP/legacy-pass" > "$rec"
      chain_recovery_receipt_intact u "$rec" "$HASH" || fail "$form valid old schema declared corrupt"
      rm -f "$WORK_DIR/checks"; jq -nc --arg id "$CHAIN_RECOVERY_ID" '{version:1,approval_id:$id}' > "$WORK_DIR/recovery/active.json"
      rc=0; chain_recovery_finish_units || rc=$?
      [ "$rc" = 2 ] && [ -f "$WORK_DIR/checks" ] && [ "$(wc -l < "$WORK_DIR/checks" | tr -d ' ')" = 1 ] && [ ! -e "$DIR/finished" ] || fail "R2 P1-03: $form $tree tree skips current check"
      late="$DIR/results/u/late-recheck-$TREE-$EMPTY"; mkdir -p "$late"; cp "$rec" "$late/revalidate.json"
      ! chain_recovery_late_pass_current u "$DIR/results/u" || fail "$form late PASS claims current verification"
      rm "$late/revalidate.json"
    done
  done
  pass 'R2 P1-03: v1 and old-v2 remain historical evidence; original/edited tree each requests one current check and cannot finish'
) || exit; smoke_case_done legacy-freshness; fi

if smoke_case obligation-presence; then (
  fixture obligation-presence
  pred="$CHAIN_RECOVERY_ID"
  release="$(jq -nc --arg p "$pred" --arg t "$TREE" '{version:2,kind:"release",tree:$t,predecessor:{id:$p},carried:{},obligations:[{released:$p,units:["u"]}]}')"
  next="$(printf '%s\n' "$release" | sha256_stdin)"; seal "$release"
  mkdir -p "$WORK_DIR/recovery/obligations"
  jq -nc --arg n "$next" '{version:1,successor:$n,kind:"release"}' > "$DIR/superseded.json"
  jq -nc --arg p "$pred" '{version:1,approval_id:$p}' > "$DIR/released"
  jq -c '{version:1,released_from:.predecessor.id,units:.obligations[0].units,carried}' <<< "$release" > "$WORK_DIR/recovery/obligations/$pred.json"
  CHAIN_RECOVERY_PLAN=''
  source "$FEATURE_SKILL_DIR/scripts/lib/contract/unit.sh"
  unit_ids() { echo u; }; unit_spec_hash() { echo "$HASH"; }; unit_contract_status() { echo CURRENT; }
  unit_contract_dir() { echo "$WORK_DIR/units/$1"; }
  jq -nc --argjson v "$UNIT_DONE_VERSION" --arg h "$HASH" '{version:$v,unit_id:"u",spec_hash:$h,worker_status:"DONE",targeted_test_status:"PASS",unit_contract_fingerprint:$h}' > "$WORK_DIR/units/u/done.json"
  unit_done_valid u record || fail 'fixture ordinary DONE invalid'
  ! all_units_done || fail 'valid open release obligation ignored'
  mv "$WORK_DIR/recovery/approved" "$WORK_DIR/kept-approved"
  ! chain_recovery_open_obligations >/dev/null || fail 'missing approved record is not detected by reader'
  ! all_units_done || fail 'R2 P1-04: only obligations survive but old DONE becomes valid'
  for side in approved obligations; do
    # Broken links in either presence branch must route to the same failed reader.
    [ "$side" = approved ] || mv "$WORK_DIR/recovery/obligations" "$WORK_DIR/kept-obligations"
    ln -s "$WORK_DIR/missing" "$WORK_DIR/recovery/$side"
    unit_recovery_records_present || fail "$side broken link not recognized as remaining records"
    ! chain_recovery_open_obligations >/dev/null || fail "$side broken link treated as empty"
    ! all_units_done || fail "$side broken link permits DONE"
    rm "$WORK_DIR/recovery/$side"
  done
  # Restoring only approved records also retains the missing-projection hold.
  mv "$WORK_DIR/kept-approved" "$WORK_DIR/recovery/approved"
  ! all_units_done || fail 'only approved survives but old DONE becomes valid'
  mv "$WORK_DIR/kept-obligations" "$WORK_DIR/recovery/obligations"
  ! all_units_done || fail 'restored open release should remain obligated'
  rm -r "$WORK_DIR/recovery"
  all_units_done || fail 'no recovery records should keep ordinary DONE valid'
  pass 'R2 P1-04: either-side loss and dangling links hold ordinary DONE; no-recovery control stays valid'
) || exit; smoke_case_done obligation-presence; fi


# Use the real finish/revalidate/receipt/verdict transition, with an actual short
# shell check and Git trees. Only external contract/scope proofs are fixed here.
final_fixture() {
  local name="$1" form="$2" initial
  mkdir "$TMP/repo-$name"; cd "$TMP/repo-$name"
  git init -q; git config user.name fixture; git config user.email fixture@example.invalid
  printf 'input.dat\n' > .gitignore; printf 'printf PASS\\n\n' > verify.sh
  git add .; git commit -qm fixture; TREE="$(git write-tree)"
  fixture "$name"
  source "$FEATURE_SKILL_DIR/scripts/fast-check.sh"
  TARGETED_TEST_UNSET_ENV=''; TEST_ENV_FAILURE_PATTERN=''; UNIT_CHECK_CMD=''
  snapshot_worktree_tree() { git write-tree; }
  chain_recovery_done_evidence() { echo "$HASH"; }
  chain_recovery_inputs_current() { return 0; }
  chain_recovery_scope_matches() { return 0; }
  chain_recovery_live_ignored_manifest() { jq -nc --arg h "$(sha256_stdin < input.dat)" '[{path:"input.dat",sha256:$h}]'; }
  chain_recovery_live_ignored_sha() { chain_recovery_live_ignored_manifest | tr -d '\n' | sha256_stdin; }
  unit_done_valid() { return 0; }
  all_units_done() { chain_recovery_unit_admissible u; }
  unit_json() { echo '{"targeted_test":{"argv":["bash","verify.sh"],"timeout_sec":5}}'; }
  unit_test_command_require() { UNIT_TEST_ARGV0="$2"; }
  unit_check_run() { return 0; }
  unit_verify_last_n() { find "$1" -maxdepth 1 -name 'targeted-test-*.log' | wc -l | tr -d ' '; }
  bounded_group_run() {
    local output="$5" rc=0
    shift 6
    printf 'check\n' >> "$WORK_DIR/checks"
    "$@" > "$output" 2>&1 || rc=$?
    BOUNDED_EXIT_CODE="$rc"; BOUNDED_TIMED_OUT=0; BOUNDED_GROUP_CLEANUP=clean
  }
  # The actual verdict writer/decider uses this data-only feature-run helper.
  recovery_verdict_json() {
    jq -nc --arg g "$1" --arg u "$2" --arg p "$3" --arg v "$5" --arg r "$6" --argjson e "$7" --arg t "$8" \
      '{generation:$g,unit:$u,phase:$p,verdict:$v,reason:$r,test_executed:$e,test_result:$t,model_call_allowed:($v=="RERUN_REQUIRED")}'
  }
  recovery_guard_publish() { FEATURE_RESULT_RECOVERY="$(recovery_verdict_json "$CHAIN_RECOVERY_ID" '' initial none "$1" "$2" false '')"; }
  chain_recovery_close_obligations() { return 0; }
  echo OK > input.dat
  initial="$(chain_recovery_live_ignored_manifest u)"; INPUTS="$(chain_recovery_live_ignored_sha u)"
  chain_recovery_write_receipt u "$DIR/results/u" "$HASH" "$TREE" "$INPUTS" "$initial" revalidate-receipt.abcdef "$WORK_DIR/units/u/targeted-test-01.log"
  if [ "$form" = v1 ]; then
    jq '.version=1 | del(.lineage_version,.lineage_sha256,.lineage_progress_tree,.lineage_done_tree_sha256,.test_executed,.run_id,.contract_binding,.unit_contract_fingerprint,.unit_check)' "$DIR/results/u/revalidate.json" > "$TMP/edit"
    mv "$TMP/edit" "$DIR/results/u/revalidate.json"
  else
    # A genuine current-v2 parent PASS is now an ancestor of approved progress.
    printf 'grep OK input.dat\n' > verify.sh; git add verify.sh; TREE="$(git write-tree)"
    jq -nc --arg id "$CHAIN_RECOVERY_ID" --arg t "$TREE" '{version:1,id:$id,tree:$t}' > "$DIR/progress.json"
  fi
  jq -nc --arg id "$CHAIN_RECOVERY_ID" '{version:1,approval_id:$id}' > "$WORK_DIR/recovery/active.json"
  CHILD="$DIR/results/u/final-provisional-$TREE-$INPUTS"
}
final_interrupt() {
  local rc=0
  ( chain_recovery_close_obligations() { exit 97; }; chain_recovery_finish_units ) || rc=$?
  [ "$rc" = 97 ] && [ -f "$WORK_DIR/recovery/active.json" ] && [ ! -e "$DIR/finished" ] || fail 'fixture did not interrupt immediately before closure'
  [ "$(wc -l < "$WORK_DIR/checks" | tr -d ' ')" = 1 ] && [ ! -e "$CHILD/revalidate-running" ] || fail 'fixture did not finish exactly one check and release reservation'
  jq -e '.verdict=="REVALIDATED_PASS"' "$CHILD/verdict.json" >/dev/null || fail 'fixture PASS verdict missing'
  chain_recovery_late_pass_receipt u "$CHILD/revalidate.json" "$TREE" "$INPUTS" "$HASH" || fail 'generated child receipt is not valid'
}

if smoke_case final-resume; then (
  bad=0
  for form in v1 v2; do (
    final_fixture "resume-$form" "$form"; final_interrupt
    cp "$CHILD/revalidate.json" "$WORK_DIR/first-receipt"; cp "$CHILD/verdict.json" "$WORK_DIR/first-verdict"
    chain_recovery_finish_units || fail "$form exact resume failed"
    count="$(wc -l < "$WORK_DIR/checks" | tr -d ' ')"
    printf '[OBSERVE] %s exact resume cumulative_checks=%s\n' "$form" "$count"
    [ "$count" = 1 ] && cmp -s "$WORK_DIR/first-receipt" "$CHILD/revalidate.json" && cmp -s "$WORK_DIR/first-verdict" "$CHILD/verdict.json" || fail "R3 P1-01: $form completed child repeated or replaced"
    [ -f "$DIR/finished" ] || fail "$form valid resume did not finish"
  ) || bad=1; done
  [ "$bad" = 0 ] || exit 1
  pass 'R3 P1-01: real finish interruption from v1 and v2 resumes at one check, preserving receipt/run_id/verdict'
) || exit; smoke_case_done final-resume; fi

if smoke_case final-corrupt; then (
  for field in ignored_inputs_sha256 targeted_test_log_sha256 unit_contract_fingerprint run_id; do (
    final_fixture "corrupt-$field" v1; final_interrupt
    if [ "$field" = run_id ]; then value=''; else value="$(printf '%064d' 9)"; fi
    jq --arg f "$field" --arg v "$value" '.[$f]=$v' "$CHILD/revalidate.json" > "$TMP/edit"; mv "$TMP/edit" "$CHILD/revalidate.json"
    cp "$CHILD/revalidate.json" "$WORK_DIR/corrupt-receipt"
    rc=0; chain_recovery_finish_units || rc=$?
    count="$(wc -l < "$WORK_DIR/checks" | tr -d ' ')"
    printf '[OBSERVE] tampered %s resume_exit=%s cumulative_checks=%s\n' "$field" "$rc" "$count"
    [ "$rc" = 2 ] && [ "$count" = 1 ] && [ ! -e "$DIR/finished" ] && cmp -s "$WORK_DIR/corrupt-receipt" "$CHILD/revalidate.json" || fail "R3 P1-01: corrupt $field child overwritten or admitted"
    jq -e '.verdict=="BLOCKED_UNSAFE" and .reason=="RECEIPT_MISMATCH" and .model_call_allowed==false' "$CHILD/verdict.json" >/dev/null || fail 'receipt mismatch must stop before another check or worker'
  ) || exit; done
  pass 'R3 P1-01: inconsistent child manifest/log/contract/execution proof stops before checks, preserves evidence and cannot finish'
) || exit; smoke_case_done final-corrupt; fi

if smoke_case final-refresh; then (
  for change in source inputs legacy-v1 legacy-v2; do (
    final_fixture "refresh-$change" v1; final_interrupt
    case "$change" in
      source) echo '# changed' >> verify.sh; git add verify.sh;;
      inputs) echo CHANGED > input.dat;;
      legacy-*)
        jq --arg f "$change" 'del(.lineage_version,.lineage_progress_tree,.lineage_done_tree_sha256) | if $f=="legacy-v1" then .version=1 | del(.lineage_sha256,.test_executed,.run_id,.contract_binding,.unit_contract_fingerprint,.unit_check) else . end' "$CHILD/revalidate.json" > "$TMP/edit"
        mv "$TMP/edit" "$CHILD/revalidate.json";;
    esac
    cp "$CHILD/revalidate.json" "$WORK_DIR/previous-receipt"
    if [[ "$change" == legacy-* ]]; then
      # Interrupt again after the one necessary legacy refresh, then resume it.
      rc=0; ( chain_recovery_close_obligations() { exit 97; }; chain_recovery_finish_units ) || rc=$?
      [ "$rc" = 97 ] && [ "$(wc -l < "$WORK_DIR/checks" | tr -d ' ')" = 2 ] || fail 'legacy child did not refresh exactly once'
      old_hash="$(sha256_stdin < "$WORK_DIR/previous-receipt")"
      cmp -s "$WORK_DIR/previous-receipt" "$CHILD/revalidate-prior-$old_hash.json" || fail 'legitimate legacy child lost when replaced'
      cp "$CHILD/revalidate.json" "$WORK_DIR/refreshed-receipt"
      chain_recovery_finish_units || fail 'refreshed legacy child cannot resume'
      [ "$(wc -l < "$WORK_DIR/checks" | tr -d ' ')" = 2 ] && cmp -s "$WORK_DIR/refreshed-receipt" "$CHILD/revalidate.json" || fail 'refreshed legacy child checks again'
    else
      rc=0; chain_recovery_finish_units || rc=$?
      [ "$rc" = 2 ] && [ ! -e "$DIR/finished" ] && cmp -s "$WORK_DIR/previous-receipt" "$CHILD/revalidate.json" || fail "$change drift lost its obligation or overwrote evidence"
    fi
  ) || exit; done
  pass 'R3 P1-01: source/input drift remains open; legitimate old child is archived and refreshed once without repeat'
) || exit; smoke_case_done final-refresh; fi


parent_fixture() {
  final_fixture "$1" v1
  CHAIN_RECOVERY_PLAN="$(jq -c --arg p "$HASH" '.obligations=[{released:$p,units:["u"]}]' <<< "$CHAIN_RECOVERY_PLAN")"
  CHAIN_RECOVERY_ID="$(printf '%s\n' "$CHAIN_RECOVERY_PLAN" | sha256_stdin)"; seal "$CHAIN_RECOVERY_PLAN"
  DIR="$WORK_DIR/recovery/approved/$CHAIN_RECOVERY_ID"; mkdir -p "$DIR/results/u"
  jq -nc --arg id "$CHAIN_RECOVERY_ID" '{version:1,approval_id:$id}' > "$WORK_DIR/recovery/active.json"
  source "$FEATURE_SKILL_DIR/scripts/lib/contract/unit.sh"
  source "$FEATURE_SKILL_DIR/scripts/unit-run.sh"
  unit_ids() { echo u; }; unit_spec_hash() { echo "$HASH"; }; unit_contract_status() { echo CURRENT; }
  unit_contract_dir() { echo "$WORK_DIR/units/$1"; }
  unit_json() { echo '{"targeted_test":{"argv":["bash","verify.sh"],"timeout_sec":5}}'; }
  unit_check_require_readonly_restored() { return 0; }
  unit_check_evidence_current() { return 0; }
  native_worker_pending() { return 1; }
  chain_recovery_reuse_candidate() { return 0; }
  stop_need_user() { printf 'STOP %s\n' "$1"; exit 94; }
  env_error() { fail "$*"; }
  jq -nc --argjson v "$UNIT_DONE_VERSION" --arg h "$HASH" '{version:$v,unit_id:"u",spec_hash:$h,worker_status:"DONE",targeted_test_status:"PASS",unit_contract_fingerprint:$h}' > "$WORK_DIR/units/u/done.json"
  chain_recovery_revalidate u || fail 'actual initial check failed'
  [ "$(wc -l < "$WORK_DIR/checks" | tr -d ' ')" = 1 ] || fail 'actual initial check must run once'
  REC="$DIR/results/u/revalidate.json"
  late="$DIR/results/u/late-recheck-$TREE-$INPUTS"; mkdir -p "$late"
}

if smoke_case parent-integrity; then (
  bad=0
  for kind in normal corrupt; do (
    parent_fixture "parent-$kind"
    rc=0; ( chain_recovery_close_obligations() { exit 97; }; chain_recovery_finish_units ) || rc=$?
    [ "$rc" = 97 ] || fail 'parent finish did not reach close interruption'
    if [ "$kind" = corrupt ]; then jq --arg h "$(printf '%064d' 9)" '.unit_contract_fingerprint=$h' "$REC" > "$TMP/edit"; mv "$TMP/edit" "$REC"; fi
    cp "$REC" "$WORK_DIR/saved-receipt"; cp "$REC" "$late/revalidate.json"
    results=''
    for call in 'chain_recovery_receipt_intact u "$REC" "$HASH"' 'unit_done_valid u' 'chain_recovery_catch_up u' 'run_unit u' 'chain_recovery_late_pass_current u "$DIR/results/u"' 'chain_recovery_finish_units'; do
      rc=0; ( eval "$call" ) > "$WORK_DIR/call.log" 2>&1 || rc=$?
      results="$results $rc"
    done
    printf '[OBSERVE] %s parent intact/done/catchup/run_unit/late/finish=%s checks=%s\n' "$kind" "$results" "$(wc -l < "$WORK_DIR/checks" | tr -d ' ')"
    if [ "$kind" = normal ]; then [ "$results" = ' 0 0 0 0 0 0' ] || fail 'normal current receipt not reusable'
    else
      [ "$results" = ' 1 1 1 94 1 2' ] && [ ! -e "$DIR/finished" ] || fail 'R4 P1-01: contradictory ordinary parent still grants completion'
    fi
    [ "$(wc -l < "$WORK_DIR/checks" | tr -d ' ')" = 1 ] && cmp -s "$REC" "$WORK_DIR/saved-receipt" || fail 'reader changed evidence or repeated check'
  ) || bad=1; done
  [ "$bad" = 0 ] || exit 1
  pass 'R4 P1-01: actual unit_done/catchup/run_unit/late/finish agree, current good PASS costs one check and contradictory parent is retained'
) || exit; smoke_case_done parent-integrity; fi

if smoke_case run-binding; then (
  parent_fixture run-binding
  parent_run="$(jq -r .run_id "$REC")"
  printf 'grep OK input.dat\n' > verify.sh; git add verify.sh; TREE="$(git write-tree)"
  jq -nc --arg id "$CHAIN_RECOVERY_ID" --arg t "$TREE" '{version:1,id:$id,tree:$t}' > "$DIR/progress.json"
  CHILD="$DIR/results/u/final-provisional-$TREE-$INPUTS"
  rc=0; ( chain_recovery_close_obligations() { exit 97; }; chain_recovery_finish_units ) || rc=$?
  [ "$rc" = 97 ] && [ "$(wc -l < "$WORK_DIR/checks" | tr -d ' ')" = 2 ] || fail 'actual second check did not complete before interruption'
  [ "$parent_run" != "$(jq -r .run_id "$CHILD/revalidate.json")" ] || fail 'fixture did not create distinct real run ids'
  printf '[OBSERVE] actual writer parent_run=%s child_run=%s parent_binding=%s child_binding=%s lineage_version=%s\n' "$parent_run" "$(jq -r .run_id "$CHILD/revalidate.json")" "$(jq -r .lineage_sha256 "$REC")" "$(jq -r .lineage_sha256 "$CHILD/revalidate.json")" "$(jq -r '.lineage_version // "legacy"' "$CHILD/revalidate.json")"
  cp "$CHILD/revalidate.json" "$WORK_DIR/child-valid"
  cp "$WORK_DIR/recovery/active.json" "$WORK_DIR/saved-active"
  ( chain_recovery_finish_units ) || fail 'valid second actual receipt cannot finish'
  [ "$(wc -l < "$WORK_DIR/checks" | tr -d ' ')" = 2 ] && cmp -s "$CHILD/revalidate.json" "$WORK_DIR/child-valid" || fail 'normal child resumed with another check'
  rm "$DIR/finished"; cp "$WORK_DIR/saved-active" "$WORK_DIR/recovery/active.json"
  jq --arg n "$parent_run" '.run_id=$n' "$CHILD/revalidate.json" > "$TMP/edit"; mv "$TMP/edit" "$CHILD/revalidate.json"
  cp "$CHILD/revalidate.json" "$WORK_DIR/child-transplanted"
  irc=0; chain_recovery_receipt_intact u "$CHILD/revalidate.json" "$HASH" || irc=$?
  rc=0; chain_recovery_finish_units || rc=$?
  printf '[OBSERVE] transplanted actual run id intact=%s finish=%s cumulative_checks=%s\n' "$irc" "$rc" "$(wc -l < "$WORK_DIR/checks" | tr -d ' ')"
  [ "$irc" = 1 ] && [ "$rc" = 2 ] && [ ! -e "$DIR/finished" ] && [ "$(wc -l < "$WORK_DIR/checks" | tr -d ' ')" = 2 ] && cmp -s "$CHILD/revalidate.json" "$WORK_DIR/child-transplanted" || fail 'R4 P2-01: another real run id accepted for different check'
  pass 'R4 P2-01: canonical persisted execution binding preserves normal resume and rejects another actual run id without checks'
) || exit; smoke_case_done run-binding; fi

if smoke_case binding-matrix; then (
  parent_fixture binding-matrix; cp "$REC" "$WORK_DIR/pristine"
  for field in version id unit contract_binding unit_contract_fingerprint done_evidence tree verdict test_executed run_id ignored_inputs_sha256 ignored_inputs targeted_test_log targeted_test_log_sha256 unit_check lineage_sha256 lineage_progress_tree lineage_done_tree_sha256 lineage_version; do
    jq --arg f "$field" --arg bad "$(printf '%064d' 9)" --arg tree "$OTHER" '
      if $f=="version" then .version=1 elif $f=="test_executed" then .test_executed=false
      elif $f=="unit" then .unit="v" elif $f=="verdict" then .verdict="FAIL"
      elif $f=="run_id" then .run_id="revalidate-receipt.OTHER1"
      elif $f=="tree" or $f=="lineage_progress_tree" then .[$f]=$tree
      elif $f=="ignored_inputs" then .ignored_inputs=[] elif $f=="targeted_test_log" then .targeted_test_log+=".other"
      elif $f=="unit_check" then .unit_check={path:"other",sha256:$bad}
      elif $f=="lineage_version" then del(.lineage_version) else .[$f]=$bad end' "$WORK_DIR/pristine" > "$REC"
    cp "$REC" "$late/revalidate.json"
    ! chain_recovery_receipt_intact u "$REC" "$HASH" || fail "$field intact reader disagrees"
    ! unit_done_valid u || fail "$field ordinary DONE accepted"
    ! chain_recovery_late_pass_current u "$DIR/results/u" || fail "$field late PASS accepted"
    ! chain_recovery_receipt_inputs u "$REC" || fail "$field input shortcut accepted"
    ! chain_recovery_closure_units "$CHAIN_RECOVERY_ID" "$HASH" >/dev/null || fail "$field historical closure accepted"
    ( unit_ids() { printf 'u\nv\n'; }; ! chain_recovery_before_new_worker v ) || fail "$field before-worker shortcut accepted"
    echo revalidate-receipt.OTHER2 > "$DIR/results/u/revalidate-running"
    ! chain_recovery_archive_unrecorded_tests "$DIR" resume || fail "$field cancellation ignored contradiction"
    rm "$DIR/results/u/revalidate-running"
  done
  cp "$WORK_DIR/pristine" "$REC"
  old_hash="$(chain_recovery_receipt_lineage_base u "$REC" "$CHAIN_RECOVERY_ID")"
  jq --arg h "$old_hash" '.lineage_sha256=$h' "$REC" > "$TMP/edit"; mv "$TMP/edit" "$REC"
  ! chain_recovery_receipt_intact u "$REC" "$HASH" || fail 'new digest corruption downgraded into old proof'
  pass 'R4 integrity matrix: 19 single-field contradictions rejected across ordinary/late/inputs/closure/before-worker/cancel; no new-proof downgrade'
) || exit; smoke_case_done binding-matrix; fi

if smoke_case binding-compat; then (
  for form in old-v1 old-v2 old-witnessed-v2; do (
    parent_fixture "compat-$form"
    old_hash="$(chain_recovery_receipt_lineage_base u "$REC" "$CHAIN_RECOVERY_ID")"
    jq --arg f "$form" --arg h "$old_hash" 'del(.lineage_version) | .lineage_sha256=$h |
      if $f=="old-v1" then .version=1 | del(.lineage_sha256,.lineage_progress_tree,.lineage_done_tree_sha256,.test_executed,.run_id,.contract_binding,.unit_contract_fingerprint,.unit_check)
      elif $f=="old-v2" then del(.lineage_progress_tree,.lineage_done_tree_sha256) else . end' "$REC" > "$TMP/edit"; mv "$TMP/edit" "$REC"
    cp "$REC" "$WORK_DIR/old-receipt"
    chain_recovery_receipt_intact u "$REC" "$HASH" && chain_recovery_receipt_legacy "$REC" || fail "$form legitimate absence considered contradiction"
    [ "$(chain_recovery_closure_units "$CHAIN_RECOVERY_ID" "$HASH")" = '["u"]' ] || fail "$form historical closed evidence demanded a recheck"
    rc=0; ( chain_recovery_close_obligations() { exit 97; }; chain_recovery_finish_units ) || rc=$?
    [ "$rc" = 97 ] && [ "$(wc -l < "$WORK_DIR/checks" | tr -d ' ')" = 2 ] && cmp -s "$REC" "$WORK_DIR/old-receipt" || fail "$form refresh did not preserve historical parent"
    chain_recovery_finish_units || fail "$form refreshed child cannot finish"
    [ "$(wc -l < "$WORK_DIR/checks" | tr -d ' ')" = 2 ] || fail "$form refreshed child checked again"
  ) || exit; done
  (
    parent_fixture approved-evolution
    chain_recovery_contract_binding() { printf '%064d\n' 8; }
    chain_recovery_finish_units || fail 'approved unrelated scope evolution rejected valid unit receipt'
    [ "$(wc -l < "$WORK_DIR/checks" | tr -d ' ')" = 1 ] || fail 'approved unrelated evolution triggered redundant check'
    jq --arg h "$(printf '%064d' 8)" '.fingerprint=$h' "$WORK_DIR/units/u/contract.json" > "$TMP/edit"; mv "$TMP/edit" "$WORK_DIR/units/u/contract.json"
    [ "$(chain_recovery_closure_units "$(jq -r .id "$REC")" "$HASH")" = '["u"]' ] || fail 'historical closure bound to later unit contract'
  ) || exit
  pass 'R4 compatibility: v1/unwitnessed-v2/old-witnessed-v2 remain historical, active refresh once; approved scope evolution and already closed history preserved'
) || exit; smoke_case_done binding-compat; fi
