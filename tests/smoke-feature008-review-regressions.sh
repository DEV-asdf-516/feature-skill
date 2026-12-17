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
eval "$(sed -n '/^BASELINE_ENV_UNSET_ARGS=/p' "$S/feature-run.sh")"
eval "$(extract "$S/feature-run.sh" baseline_env_fingerprint)"
eval "$(extract "$S/feature-run.sh" baseline_check_run)"
eval "$(extract "$S/feature-run.sh" baseline_attribution)"
eval "$(extract "$S/unit-run.sh" unit_test_command_require)"
eval "$(extract "$S/unit-run.sh" unit_reverify_confirmed)"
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
  BASELINE_RECORD_VERSION="$(sed -n 's/^BASELINE_RECORD_VERSION=//p' "$S/feature-run.sh")"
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
  unit_check_run() { :; }
  unit_verify_last_n() { if [ -e "$ud/targeted-test-01.log" ]; then echo 1; else echo 0; fi; }
  unit_spec_hash() { echo spec; }
  unit_json() { printf '{"targeted_test":{"argv":["bash","-c","%s"]}}\n' "$action"; }
  unit_contract_dir() { echo "$ud"; }
  unit_contract_write_baseline() { jq -n --arg f "$UC_LOCAL:$UC_GLOBAL" '{fingerprint:$f}' > "$ud/contract.json"; }
  write_state() { :; }
}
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
  BASELINE_RECORD_VERSION="$(sed -n 's/^BASELINE_RECORD_VERSION=//p' "$S/feature-run.sh")"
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
fail=0
cases="index env reverify_change reverify_write_failure gap failed_resume affected_supersedes continuation_env env_key_name resubmitted_approval invalid_reverify_command nonidentifier_env"
for case_name in ${TEST_FEATURE008_CASES:-$cases}; do
  if "check_$case_name"; then printf 'PASS %s\n' "$case_name"; else printf 'FAIL %s\n' "$case_name"; fail=$((fail+1)); fi
done
[ "$fail" = 0 ]
