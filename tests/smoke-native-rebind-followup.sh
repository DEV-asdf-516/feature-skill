#!/usr/bin/env bash
# Real feature-run + native Pre/PostToolUse/SubagentStop mock, no model calls.
# Authorized runtime-fingerprint exception is fixed; state/identity/tree gates are real.
# smoke-shards: review-gap | check-fix | discard
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/tests/case-select.sh"
# Each case has its own real repository and runner state.
if [ "${1:-}" != --single ]; then
  for c in review-gap check-fix discard; do
    if smoke_case "$c"; then bash "$0" --single "$c" || exit $?; smoke_case_done "$c"; fi
  done
  exit 0
fi
CASE="$2"
NATIVE_PIPELINE_FIXTURE_ONLY=1 source "$ROOT/tests/smoke-native-pipeline.sh"
# Optional independent baseline used for before/after reproduction. Only the
# fixture's implementation files differ; the same regression drives both.
if [ -n "${REBIND_BASELINE_DIR:-}" ]; then
  for p in .claude/hooks/feature_native_agent.sh .claude/skills/feature/scripts/worker-session.sh; do
    cp "$REBIND_BASELINE_DIR/$p" "$TMP/repo/$p" || fail 'baseline implementation copy'
  done
fi
STAGES="${RUN%/*}/run-stages.sh"
GAP_STAGE="${RUN%/*}/run-doc-gap.sh"
cp "$GAP_STAGE" "$TMP/gap-stage.original"
cp "$RUN" "$TMP/runner.original"; cp "$STAGES" "$TMP/stages.original"
sed -i.bak 's/^WORKER_SESSION_ROTATE_INPUT_TOKENS=.*/WORKER_SESSION_ROTATE_INPUT_TOKENS=0/; s/^MAX_TEST_RETRIES=.*/MAX_TEST_RETRIES=2/' "$CFG" && rm -f "$CFG.bak"
# Instrument only the disposable runner at real call boundaries, never skip a gate.
inject() { # literal line / line to append
  python3 - "$1" "$2" "$RUN" "$STAGES" "$GAP_STAGE" <<'PY'
import sys
from pathlib import Path
old=sys.argv[1]; hits=[p for p in map(Path,sys.argv[3:]) if old in p.read_text()]
assert len(hits)==1,(old,hits)
p=hits[0]; s=p.read_text()
assert s.count(old)==1,(old,s.count(old))
p.write_text(s.replace(old,old+'\n'+sys.argv[2]))
PY
}
restore_runner() { cp "$TMP/runner.original" "$RUN"; cp "$TMP/stages.original" "$STAGES"; cp "$TMP/gap-stage.original" "$GAP_STAGE"; }
rebind_fixture() {
  local old; old="$(jq -r '.contract_fingerprint' .agent-work/worker-session.json)"
  # Only the authorization lookup is fixed. The old accepted journal and native
  # session ledger are left untouched; prompt change produces a real new fp.
  printf '\nworker_session_rebind_only() { [ "$1" = "%s" ]; }\n' "$old" >> .claude/skills/feature/scripts/worker-session.sh
  printf '\nFixture runtime revision.\n' >> .claude/skills/feature/prompts/worker-unit.md
}
save_state() { cp -a .agent-work "$TMP/saved-state"; cp src/a.txt "$TMP/saved-src"; }
restore_state() { rm -rf .agent-work; cp -a "$TMP/saved-state" .agent-work; cp "$TMP/saved-src" src/a.txt; }
assert_fresh() {
  expect_req WORKER "$1|$2" NEW "$CASE fresh followup"
  jq -e --arg site "$1" '.version==2 and .generation==2 and .next_site==$site' .agent-work/worker-handoff.json >/dev/null || fail 'handoff mismatch'
  jq -e '.generation==2 and .session_bound==false' .agent-work/worker-session.json >/dev/null || fail 'generation not advanced exactly once'
  [ -f .agent-work/.session-feature-worker.native.json.gen1 ] || fail 'prior ledger not preserved'
  [ "$(jq -r '.fast_check_retries // 0' .agent-work/run-state.json)" = "$quota" ] || fail 'unsent request consumed retry'
  idle_rerun "$CASE unchanged pending"
}
run; expect_req VALIDATOR '|design-validator-round-01' NEW setup-design
sim_agent "$PASS_JSON" || fail setup-design-dispatch
run; expect_req VALIDATOR '|impl-validator-round-01' NEW setup-impl
sim_agent "$PASS_JSON" || fail setup-impl-dispatch
run; expect_req WORKER '01-core|worker' NEW setup-worker
if [ "$CASE" = discard ]; then
  req="$(req_file)"; rid="$(req_get '.request_id')"
  SIM_DEFER_STOP=1 sim_agent "$DONE_JSON" || fail 'dispatch without stop'
  bash .claude/skills/feature/scripts/native-agent-bridge.sh discard "$rid" > "$TMP/discard.log" 2>&1 || fail 'real discard command failed'
  [ ! -e "$ND/pending.json" ] && jq -e '.state=="ABANDONED" and .abandoned_from_state=="DISPATCHED"' "$req" >/dev/null || fail 'discard state'
  # The same shared predicate used by runtime-rebind must hold before stop.
  source .claude/skills/feature/scripts/lib/contract/chain-recovery.sh
  unfinished() { chain_recovery_native_unfinished "$TMP/repo/.agent-work" "$FID"; }
  [ -n "$(unfinished)" ] || fail 'in-flight discard not held'
  cap="$ND/results/$rid.capture.json"; tr="$TMP/transcripts/agent-$SIM_LAST_AGENT.jsonl"
  stop_event() { jq -n --arg a "${2:-$SIM_LAST_AGENT}" --arg t "$(jq -r '.agent_definition' "$req")" --arg tp "$tr" --arg sid "${1:-sess-main}" \
    '{hook_event_name:"SubagentStop",session_id:$sid,agent_id:$a,agent_type:$t,agent_transcript_path:$tp,stop_hook_active:false}'; }
  stop_event other-session | "$HOOK"
  [ ! -e "$cap" ] && [ -n "$(unfinished)" ] || fail 'foreign parent proved terminal'
  stop_event sess-main other-agent | "$HOOK"
  [ ! -e "$cap" ] && [ -n "$(unfinished)" ] || fail 'foreign Agent proved terminal'
  cp "$tr" "$TMP/transcript.original"
  python3 - "$tr" <<'PY'
import json,sys
p=sys.argv[1]; a=[json.loads(l) for l in open(p)]
a[0]['message']['content']+='\nnot the dispatched payload'
open(p,'w').write(''.join(json.dumps(r)+'\n' for r in a))
PY
  stop_event | "$HOOK"
  [ ! -e "$cap" ] && [ -n "$(unfinished)" ] || fail 'foreign payload proved terminal'
  cp "$TMP/transcript.original" "$tr"
  stop_event | "$HOOK"
  [ -f "$cap" ] || fail 'late stop did not capture discarded terminal request'
  jq -e '.report_status=="ABANDONED" and .message_path==null and .captured_from_state=="ABANDONED"' "$cap" >/dev/null || fail 'late stop produced acceptable result'
  jq -e '.state=="ABANDONED" and (has("acceptance")|not)' "$req" >/dev/null || fail 'discarded result reaccepted'
  [ ! -e "$ND/pending.json" ] && [ ! -e "$ND/results/$rid.message.txt" ] && [ -z "$(unfinished)" ] || fail 'terminal hold/pending/report mismatch'
  before="$(sha256sum "$cap")"; stop_event | "$HOOK"
  [ "$(sha256sum "$cap")" = "$before" ] || fail 'duplicate stop rewrote terminal capture'
  retry="$(jq -n --arg t "$(jq -r '.agent_definition' "$req")" --arg p "$(jq -r '.dispatch_line' "$req")" \
    '{hook_event_name:"PreToolUse",session_id:"sess-main",tool_name:"Agent",tool_use_id:"duplicate",tool_input:{subagent_type:$t,prompt:$p}}' | "$HOOK")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<< "$retry")" = deny ] || fail 'discarded request redispatched'
  [ ! -s "$CLI_LOG" ] || fail 'real CLI called'
  pass 'discard → late actual hook: exact terminal evidence clears hold, stays ABANDONED, no result/reissue; parent/payload mismatch and duplicates safe'
  exit 0
fi
if [ "$CASE" = review-gap ]; then
  SIM_SIDE='echo "worker line" >> src/a.txt' sim_agent "$DONE_JSON" || fail worker
  run; expect_req REVIEWER '|impl-review-a01-round-01' NEW reviewer
  sim_agent "$(issue DOC_GAP UNDECIDED_APPROACH 'Map 과 선형 탐색 중 무엇인가' '["Map","선형 탐색"]')" || fail reviewer-gap
  run; [ "$RC" = 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] || fail gap-stop
  tag="$(jq -r '.gaps[0].tag' .agent-work/doc-gap-resume.json)"
  CONTRACT_FIXTURE_QUESTION='Map 과 선형 탐색 중 무엇인가' CONTRACT_FIXTURE_ANSWER=Map contract_fixture_decision "$TMP/repo" "$(contract_fixture_next_ud "$TMP/repo")" impl REVIEW_ISSUE "$tag"
  contract_fixture_gap_dec "$TMP/repo" DEC-901 IMP-001 "$tag"
  quota=0; slot=review-gap
  crash_after='  doc_gap_worker_run_start "$gap_identity" "$cur_tree" "$WORK_DIR/review-gap-result.json" || env_error "doc-gap-resume.json 갱신 실패(review-gap 워커 시작 기록)"'
else
  SIM_SIDE='echo "BAD worker" >> src/a.txt' sim_agent "$DONE_JSON" || fail worker
  run; expect_req WORKER 'check-fix|check-fix-01' RESUME first-fix
  SIM_SIDE='echo "BAD first fix" >> src/a.txt' sim_agent "$DONE_JSON" || fail first-fix
  inject '      check_fix_turn_accept "$nw_tag"' '      exit 97 # fixture: crash after accepted first fix'
  run; [ "$RC" = 97 ] || fail "first fix not accepted rc=$RC"
  restore_runner
  jq -e '.active==false and .tag=="check-fix-01" and .outcome=="DONE"' .agent-work/check-fix.pending.json >/dev/null || fail 'prior fix proof not closed DONE'
  quota=1; slot=check-fix-02
  crash_after='            && mv "$CHECK_FIX_PENDING.tmp" "$CHECK_FIX_PENDING" || env_error "check-fix.pending.json 기록 실패"'
fi
rebind_fixture
save_state
# Normal sequence including real run_worker, not direct rebind helper invocation.
run; assert_fresh "$CASE" "$slot"
# Repeat the same source from before dispatch, but crash after real STARTED write.
restore_state; inject "$crash_after" '          exit 97 # fixture: crash after own start record'
run; [ "$RC" = 97 ] && [ ! -e "$ND/pending.json" ] || fail "start-record crash failed rc=$RC"
restore_runner
# Changed source after the crash cannot use the old handoff proof.
cp src/a.txt "$TMP/before-change"; echo 'unproved external change' >> src/a.txt
n="$(req_count)"; run
[ "$RC" = 2 ] && [ "$(req_count)" = "$n" ] && [ ! -e "$ND/pending.json" ] || fail 'changed source dispatched after start-record crash'
cp "$TMP/before-change" src/a.txt
if [ "$CASE" = review-gap ]; then
  # A new result without a proven completed turn is not an unsent restart.
  printf '%s\n' "$DONE_JSON" > .agent-work/review-gap-result.json
  run
  [ "$RC" = 2 ] && [ "$(reason)" = WORKER_OUTCOME_UNCERTAIN ] && [ "$(req_count)" = "$n" ] || fail 'unknown prior result reissued'
  rm .agent-work/review-gap-result.json
fi
run; assert_fresh "$CASE" "$slot"
SIM_SIDE="sed -i.bak 's/BAD/good/g' src/a.txt && rm -f src/a.txt.bak; echo 'followup implemented' >> src/a.txt" sim_agent "$DONE_JSON" || fail followup
run; attempt=01; [ "$CASE" != review-gap ] || attempt=02
expect_req REVIEWER "|impl-review-a${attempt}-round-01" NEW 'followup accepted → reviewer'
[ "$CASE" != check-fix ] || [ "$(jq -r '.fast_check_retries' .agent-work/run-state.json)" = 2 ] || fail 'fix retry not counted once after acceptance'
[ ! -s "$CLI_LOG" ] || fail 'real CLI called'
pass "$CASE actual ensure → boundary → start → run_worker; start-record crash resumes once, changed tree holds, unsent quota unchanged"
