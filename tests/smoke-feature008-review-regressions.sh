#!/usr/bin/env bash
# Isolated regression cases for baseline reuse, reverify, and DOC_GAP ordering.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
S="${TEST_FEATURE008_SOURCE_ROOT:-$ROOT}/.claude/skills/feature/scripts"
T="$(mktemp -d "${TMPDIR:-/tmp}/f008-reg-XXXXXX")"
trap 'test -z "$T" || rm -rf "$T"' EXIT
extract() { awk -v name="$2" 'index($0,name "() {")==1 {p=1} p {print} p && /^}$/ {exit}' "$1"; }
eval "$(extract "$S/lib/runtime.sh" compute_index_fingerprint)"
eval "$(extract "$S/lib/runtime.sh" reference_path_inside)"
eval "$(sed -n '/^BASELINE_ENV_UNSET_ARGS=/p' "$S/baseline-check.sh")"
eval "$(extract "$S/baseline-check.sh" baseline_env_fingerprint)"
eval "$(extract "$S/baseline-check.sh" baseline_check_run)"
eval "$(extract "$S/baseline-check.sh" baseline_attribution)"
eval "$(extract "$S/lib/unit/reverify.sh" unit_test_command_require)"
eval "$(extract "$S/lib/unit/reverify.sh" unit_reverify_confirmed)"
eval "$(extract "$S/lib/contract/unit.sh" unit_worker_rerun_owe)"
eval "$(extract "$S/contract-impact.sh" apply_unit_contract_impact)"
eval "$(extract "$S/lib/state/escalation.sh" consensus_next_action)"
sha256_stdin() { shasum -a 256 | awk '{print $1}'; }
log() { :; }
env_error() { printf 'ERROR %s\n' "$*" >&2; exit 91; }
stop_need_user() { printf '%s\n' "$1" > "$WORK_DIR/stop"; exit 92; }
snapshot_worktree_tree() { printf 'same-worktree\n'; }
baseline_ignored_digest() { printf 'digest\n'; }
test_outcome_classify() {
  TEST_OUTCOME_CAUSE=""
  if [ "${BOUNDED_EXIT_CODE:-0}" = 0 ]; then TEST_OUTCOME=PASS; else TEST_OUTCOME=FAIL; fi
}
bounded_group_run() {
  local dest="$5" at="$6"; shift 6
  BOUNDED_EXIT_CODE=0
  (cd "$at" && "$@") > "$dest" 2>&1 || BOUNDED_EXIT_CODE=$?
  BOUNDED_TIMED_OUT=0 BOUNDED_GROUP_CLEANUP=not_applicable
}
check_index() (
  cd "$T"; git init -q; mkdir state1; WORK_DIR="$PWD/state1"
  printf 'old\n' > f; git add f; git -c user.name=t -c user.email=t@example.invalid commit -qm base
  printf 'changed\n' > f
  BASELINE_RECORD_VERSION="$(sed -n 's/^BASELINE_RECORD_VERSION=//p' "$S/baseline-check.sh")"
  TEST_CMD='git diff --cached --quiet'; LINT_CMD=true
  baseline_check_run EARLY same-worktree
  git add f
  set +e; (baseline_check_run EARLY same-worktree); local rc=$?; set -e
  [ "$rc" = 92 ] && [ "$(cat "$WORK_DIR/stop")" = BASELINE_CHECK_FAILED ] || return 1
  TEST_CMD=true; LINT_CMD='git update-index --assume-unchanged f'
  set +e; (baseline_check_run WORKER_ENTRY same-worktree); rc=$?; set -e
  [ "$rc" = 92 ] && [ "$(cat "$WORK_DIR/stop")" = BASELINE_CHECK_BYPRODUCT ]
)
check_env() (
  cd "$T"; mkdir state2; WORK_DIR="$PWD/state2"; BASELINE_NOTICE="$WORK_DIR/baseline-notice.json"
  local ekey
  export MODE=ok
  if declare -F baseline_env_fingerprint >/dev/null; then ekey="$(baseline_env_fingerprint)"; else ekey="$(printf '%s' "$PATH" | sha256_stdin)"; fi
  jq -n --arg e "$ekey" '{env_key:$e,ignored_digest:"digest"}' > "$WORK_DIR/baseline-check.json"
  printf '%s\n' '{"applicable":true,"commands":{"test":{"status":"PASS"}}}' > "$BASELINE_NOTICE"
  printf '%s\n' 'exit test 1' > "$WORK_DIR/status"
  export MODE=bad
  baseline_attribution "$WORK_DIR/status" true digest | jq -e '.[0].result == "EXTERNAL_UNCERTAIN"' >/dev/null
)
unit_fixture() {
  cd "$T"; WORK_DIR="$T/$1"; mkdir -p "$WORK_DIR/u"
  ud="$WORK_DIR/u"; UNIT_DONE_VERSION=2; TARGETED_TEST_UNSET_ENV=""
  printf '%s\n' '{"version":2,"unit_contract_fingerprint":"B:G","target_fingerprint":"approved-B"}' > "$ud/reverify.json"
  printf '%s\n' '{"version":2,"unit_contract_fingerprint":"A:G"}' > "$ud/done.json"
  echo B > "$ud/current"
  unit_contract_current() { UC_LOCAL="$(cat "$ud/current")"; UC_GLOBAL=G; UC_DIR="$ud"; }
  unit_contract_fingerprint_of() { printf '%s:%s\n' "$1" "$2"; }
  unit_contract_text_only() { :; }
  # This fixture isolates reverify. Production handoff checkpoint semantics are
  # tested by smoke-unit-handoffs.sh; control only that boundary here.
  fixture_handoff_rc=0
  unit_handoff_checkpoint_valid() { [ "$1" = u ] || return 1; return "$fixture_handoff_rc"; }
  unit_check_run() { :; }
  unit_verify_last_n() { if [ -e "$ud/targeted-test-01.log" ]; then echo 1; else echo 0; fi; }
  unit_spec_hash() { echo spec; }
  unit_json() { printf '{"targeted_test":{"argv":["bash","-c","%s"]}}\n' "$action"; }
  unit_contract_dir() { echo "$ud"; }
  unit_contract_write_baseline() { jq -n --arg f "$UC_LOCAL:$UC_GLOBAL" '{fingerprint:$f}' > "$ud/contract.json"; }
  write_state() { :; }
}
check_reverify_no_handoff() (
  unit_fixture state-reverify-handoff-free
  action="printf checked > $ud/test-ran"
  unit_reverify_confirmed u "$ud" || return 1
  [ "$(cat "$ud/test-ran")" = checked ] && [ ! -e "$ud/reverify.json" ] &&
    [ -f "$ud/contract.json" ] && [ ! -e "$ud/worker-rerun-owed.json" ] &&
    jq -e '.fingerprint=="B:G"' "$ud/contract.json" >/dev/null &&
    jq -e '.unit_contract_fingerprint=="B:G" and .contract_determinations[0].decision=="unaffected_text_only"' "$ud/done.json" >/dev/null &&
    jq -se 'length==1 and .[0].status=="PASS" and (.[0].requires_worker|not)' "$ud/targeted-test.history.jsonl" >/dev/null &&
    compgen -G "$ud/reverify.used.*.json" >/dev/null
)
check_reverify_blocked_handoff() (
  unit_fixture state-reverify-handoff-blocked
  fixture_handoff_rc=1
  action="printf unexpected > $ud/test-ran"
  local before_done before_approval rc
  before_done="$(sha256_stdin < "$ud/done.json")"
  before_approval="$(sha256_stdin < "$ud/reverify.json")"
  set +e; (unit_reverify_confirmed u "$ud"); rc=$?; set -e
  [ "$rc" = 1 ] &&
    [ "$(sha256_stdin < "$ud/done.json")" = "$before_done" ] &&
    [ "$(sha256_stdin < "$ud/reverify.json")" = "$before_approval" ] &&
    [ ! -e "$ud/test-ran" ] && [ ! -e "$ud/targeted-test-01.log" ] &&
    [ ! -e "$ud/targeted-test.history.jsonl" ] && [ ! -e "$ud/contract.json" ] &&
    [ ! -e "$ud/worker-rerun-owed.json" ] && [ ! -e "$WORK_DIR/stop" ] &&
    ! compgen -G "$ud/reverify.used.*.json" >/dev/null
)
check_reverify_change() (
  unit_fixture state3
  action="echo C > $ud/current"
  set +e; (unit_reverify_confirmed u "$ud"); local rc=$?; set -e
  [ "$rc" = 92 ] && [ "$(cat "$WORK_DIR/stop")" = UNIT_CONTRACT_STALE ] &&
    [ -e "$ud/reverify.json" ] && [ ! -e "$ud/contract.json" ] &&
    jq -e '.unit_contract_fingerprint == "A:G"' "$ud/done.json" >/dev/null
)
check_reverify_write_failure() (
  unit_fixture state4
  action='exit 1'
  mv() { case "$1" in */worker-rerun-owed.json.tmp) return 1;; *) command mv "$@";; esac; }
  set +e; (unit_reverify_confirmed u "$ud"); local rc=$?; set -e
  [ "$rc" = 91 ] && [ -e "$ud/reverify.json" ] && [ ! -e "$ud/worker-rerun-owed.json" ]
)
check_gap() (
  WORK_DIR="$T"; doc_gap_resolved_current() { return 1; }
  doc_gap_pending() { return 0; }; consensus_stage_accepted() { return 0; }
  user_escalation_step() { echo NONE; }
  [ "$(consensus_next_action impl)" = GAP_PATH ] && [ "$(consensus_next_action impl gap-closed)" = ACCEPTED ] &&
    [ "$(consensus_next_action design)" = ACCEPTED ]
)
check_failed_resume() (
  unit_fixture state5
  action='exit 1'
  mv() { case "$1" in */worker-rerun-owed.json.tmp) return 1;; *) command mv "$@";; esac; }
  set +e; (unit_reverify_confirmed u "$ud"); local first=$?; set -e
  [ "$first" = 91 ] && [ -e "$ud/reverify.json" ] || return 1
  unset -f mv
  action='exit 0'
  set +e; (unit_reverify_confirmed u "$ud"); local second=$?; set -e
  [ "$second" = 1 ] && [ -f "$ud/worker-rerun-owed.json" ] && [ ! -e "$ud/reverify.json" ] &&
    jq -se 'length==1 and .[0].status=="FAIL"' "$ud/targeted-test.history.jsonl" >/dev/null &&
    jq -e '.unit_contract_fingerprint=="A:G"' "$ud/done.json" >/dev/null
)
check_affected_supersedes() (
  unit_fixture state6
  mkdir -p "$WORK_DIR/units"; ln -s "$ud" "$WORK_DIR/units/u"
  apply_unit_contract_impact u affected_text_only || return 1
  [ -f "$ud/worker-rerun-owed.json" ] && [ ! -e "$ud/reverify.json" ] &&
    jq -e '.unit_contract_fingerprint=="A:G"' "$ud/done.json" >/dev/null
)
check_continuation_env() (
  mkdir "$T/clean-repo"; cd "$T/clean-repo"; git init -q; mkdir state7; WORK_DIR="$PWD/state7"
  BASELINE_RECORD_VERSION="$(sed -n 's/^BASELINE_RECORD_VERSION=//p' "$S/baseline-check.sh")"
  export FEATURE_CONTINUATION_PARENT=A FEATURE_CONTINUATION_GENERATION=1
  TEST_CMD='test -z "${FEATURE_CONTINUATION_PARENT+x}" && test -z "${FEATURE_CONTINUATION_GENERATION+x}"'
  LINT_CMD=true
  set +e; (baseline_check_run EARLY same-worktree); local first=$?; set -e
  [ "$first" = 0 ] || return 1
  local old; old="$(jq -r .log "$WORK_DIR/baseline-check.json")"
  export FEATURE_CONTINUATION_PARENT=B FEATURE_CONTINUATION_GENERATION=2
  baseline_check_run EARLY same-worktree
  [ "$(jq -r .log "$WORK_DIR/baseline-check.json")" = "$old" ]
)
check_env_key_name() (
  export key=ok
  local old; old="$(baseline_env_fingerprint)"
  export key=bad
  [ "$old" != "$(baseline_env_fingerprint)" ]
)
check_resubmitted_approval() (
  unit_fixture state8
  action='exit 1'
  mv() { case "$1" in */worker-rerun-owed.json.tmp) return 1;; *) command mv "$@";; esac; }
  set +e; (unit_reverify_confirmed u "$ud"); local first=$?; set -e
  [ "$first" = 91 ] && [ -e "$ud/reverify.json" ] || return 1
  unset -f mv
  jq '.confirmed_at = "new-timestamp-for-the-same-approval"' "$ud/reverify.json" > "$ud/approval-new" &&
    mv "$ud/approval-new" "$ud/reverify.json" || return 1
  action='exit 0'
  set +e; (unit_reverify_confirmed u "$ud"); local second=$?; set -e
  [ "$second" = 1 ] && [ -f "$ud/worker-rerun-owed.json" ] &&
    jq -se 'length==1 and .[0].status=="FAIL"' "$ud/targeted-test.history.jsonl" >/dev/null
)
check_invalid_reverify_command() (
  unit_fixture state9
  printf '#!/bin/sh\nexit 0\n' > not-executable.sh
  chmod a-x not-executable.sh
  unit_json() { printf '%s\n' '{"targeted_test":{"argv":["./not-executable.sh"]}}'; }
  set +e; (unit_reverify_confirmed u "$ud"); local rc=$?; set -e
  [ "$rc" = 92 ] && [ "$(cat "$WORK_DIR/stop")" = UNIT_TEST_COMMAND_INVALID ] &&
    [ ! -e "$ud/targeted-test.history.jsonl" ] && [ -e "$ud/reverify.json" ]
)
check_nonidentifier_env() (
  work="$T/state10"; mkdir "$work"; local def h1 h2
  def="$(declare -f baseline_env_fingerprint sha256_stdin); $(declare -p BASELINE_ENV_UNSET_ARGS)"
  h1="$(env 'ORG_GRADLE_PROJECT_build.mode=ok' bash -c "$def; baseline_env_fingerprint")" || return 1
  h2="$(env 'ORG_GRADLE_PROJECT_build.mode=bad' bash -c "$def; baseline_env_fingerprint")" || return 1
  [ "${#h1}" = 64 ] && [ "${#h2}" = 64 ] && [ "$h1" != "$h2" ]
)
check_ignored_exec_bit() (
  mkdir "$T/state11" && cd "$T/state11" && git init -q
  printf 'helper\n' > .gitignore; printf '#!/bin/sh\nexit 0\n' > helper; chmod a+x helper
  WORK_DIR=.agent-work; mkdir -p "$WORK_DIR/baseline-check"
  eval "$(extract "$S/baseline-check.sh" baseline_ignored_digest)"
  local executable plain
  executable="$(baseline_ignored_digest)" || return 1
  chmod a-x helper
  plain="$(baseline_ignored_digest)" || return 1
  [ "${#executable}" = 64 ] && [ "${#plain}" = 64 ] && [ "$executable" != "$plain" ]
)
check_baseline_notice_shape() (
  WORK_DIR="$T/state12"; mkdir "$WORK_DIR"; BASELINE_NOTICE="$WORK_DIR/baseline-notice.json"
  eval "$(sed -n '/^BASELINE_RECORD_VERSION=/p' "$S/baseline-check.sh")"
  eval "$(extract "$S/baseline-check.sh" baseline_notice_write)"
  TEST_CMD=test-cmd; LINT_CMD=lint-cmd
  local configured commands
  for configured in 0 1; do
    for commands in '"broken"' '{"test":"broken","lint":{"command":"lint-cmd"}}' '{"test":{"command":"test-cmd"},"lint":7}'; do
      BASELINE_CHECK="$configured"
      jq -n --argjson v "$BASELINE_RECORD_VERSION" --argjson c "$commands" \
        '{version:$v, status:"PASS", phase:"WORKER_ENTRY", tree:"x", commands:$c}' > "$WORK_DIR/baseline-check.json"
      baseline_notice_write || return 1
      jq -e '.applicable == false and .commands == null and (.unchecked_reason | type) == "string"' "$BASELINE_NOTICE" >/dev/null || return 1
    done
  done
  baseline_env_fingerprint() { printf 'envkey'; }
  printf 'x' > "$WORK_DIR/worker-baseline.tree"
  local field
  for configured in 0 1; do
    for field in '{"env_key":7}' '{"phase":7}' '{"tree":7}' '{"checked_at":null}'; do
      BASELINE_CHECK="$configured"
      jq -n --argjson v "$BASELINE_RECORD_VERSION" --argjson f "$field" \
        '{version:$v, status:"PASS", phase:"WORKER_ENTRY", tree:"x", env_key:"other", checked_at:"t",
          commands:{test:{command:"test-cmd"}, lint:{command:"lint-cmd"}}} + $f' > "$WORK_DIR/baseline-check.json"
      baseline_notice_write || return 1
      jq -e '.applicable == false and .commands == null and (.unchecked_reason | type) == "string"' "$BASELINE_NOTICE" >/dev/null || return 1
    done
  done
)
check_usage_observed_counts() (
  WORK_DIR="$T/state13"; mkdir "$WORK_DIR"
  source "$S/lib/telemetry.sh"
  eval "$(extract "$S/run-control.sh" report_usage_on_exit)"
  usage_cost_report_line() { :; }
  summary() { report_usage_on_exit && jq -c "$1" "$WORK_DIR/usage-summary.json"; }
  # A reported 0 dollars is an observed amount
  printf '%s\n' '{"invocation_id":"a","success":true,"cost_usd":0,"usage_observation_status":"complete"}' > "$WORK_DIR/usage.jsonl"
  [ "$(summary '[.reported_cost_usd, .reported_observed_invocations, .estimated_observed_invocations]')" = '[0,1,0]' ] || return 1
  # Rows of one invocation counted once, as the amounts are; none with an amount is none observed
  printf '%s\n' '{"invocation_id":"b","success":true,"cost_usd":null,"usage_observation_status":"unobserved"}' \
    '{"invocation_id":"b","success":true,"cost_usd":null,"usage_observation_status":"unobserved"}' > "$WORK_DIR/usage.jsonl"
  [ "$(summary '[.invocations, .reported_cost_usd, .reported_observed_invocations, .estimated_observed_invocations]')" = '[1,0,0,0]' ] || return 1
  printf '%s\n' '{"invocation_id":"c","success":true,"estimated_cost_usd":0.25,"usage_observation_status":"transcript"}' >> "$WORK_DIR/usage.jsonl"
  [ "$(summary '[.invocations, .estimated_observed_invocations]')" = '[2,1]' ] || return 1
  # A summary larger than a command-line argument (many distinct units, labels, sessions) is still written
  jq -nc 'range(400) | {invocation_id:"big-\(.)", success:true, cost_usd:0.5, usage_observation_status:"complete",
    role:"worker", unit_id:"unit-\(.)", label:"label-\(.)-\("x" * 40)", session_id:"session-\(.)-\("y" * 40)"}' > "$WORK_DIR/usage.jsonl"
  [ "$(summary '[.invocations, .reported_cost_usd, .reported_observed_invocations]')" = '[400,200,400]' ] || return 1
  [ "$(wc -c < "$WORK_DIR/usage-summary.json")" -gt 131072 ]
)
check_write_state_large_history() (
  STATE="$T/state-large/run-state.json"; mkdir -p "$(dirname "$STATE")"
  eval "$(extract "$S/run-control.sh" write_state)"
  RUN_STATE_LOADED=1; STATE_WRITES_FROZEN=0
  local plan; plan="$(printf 'a%.0s' $(seq 64))"
  # 계획이 실린 멈춤 항목 420개 — 명령행 인자 한도(128KiB)를 넘는 history 에서도 상태 전이가 저장된다
  jq -n --arg p "$plan" '{version:1, stage:"worker", status:"NEED_USER", reason:"CONTRACT_CHANGE_APPROVAL_REQUIRED", history:[range(420) | {stage:"worker", status:"NEED_USER",
    reason:"CONTRACT_CHANGE_APPROVAL_REQUIRED", at:"2026-12-17 10:00:00", plan:{id:$p, candidate_canonical_sha256:$p, since:"2026-12-17 10:00:00"}}]}' > "$STATE"
  [ "$(wc -c < "$STATE")" -gt 131072 ] || return 1
  WAIT_PLAN_ID="$plan" WAIT_PLAN_CANDIDATE="$plan" write_state worker NEED_USER CONTRACT_CHANGE_APPROVAL_REQUIRED "again" || return 1
  jq -e --arg p "$plan" '(.history | length) == 421 and (.history | last | .plan.id == $p and .plan.since == "2026-12-17 10:00:00")' "$STATE" >/dev/null || return 1
  write_state worker RUNNING "" "" || return 1
  jq -e '(.history | length) == 422 and .status == "RUNNING" and (.history | last | has("plan") | not)' "$STATE" >/dev/null || return 1
  # run-state 가 없으면 빈 history 에서 시작한다
  STATE="$T/state-large/fresh.json"; write_state worker RUNNING "" "" && jq -e '(.history | length) == 1' "$STATE" >/dev/null
)
fail=0
cases="index env reverify_no_handoff reverify_blocked_handoff reverify_change reverify_write_failure gap failed_resume affected_supersedes continuation_env env_key_name resubmitted_approval invalid_reverify_command nonidentifier_env ignored_exec_bit baseline_notice_shape usage_observed_counts write_state_large_history"
for case_name in ${TEST_FEATURE008_CASES:-$cases}; do
  if "check_$case_name"; then printf 'PASS %s\n' "$case_name"; else printf 'FAIL %s\n' "$case_name"; fail=$((fail+1)); fi
done
[ "$fail" = 0 ]
