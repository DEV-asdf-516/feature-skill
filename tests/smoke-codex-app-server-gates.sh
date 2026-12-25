#!/usr/bin/env bash
# =============================================================
# 스모크: Codex App Server backend — 리뷰·합의 루프 통합, 하위 Agent 금지, 읽기 전용 스냅샷, 편집 역할의 필수 훅 게이트
# 실제 LLM·codex 호출 없음(가짜 App Server), 임시 fixture 프로젝트
# 파일 경로: tests/smoke-codex-app-server-gates.sh
# 사용법: bash tests/run-smokes.sh smoke-codex-app-server-gates
# 공용 준비: tests/codex-app-server-fixture.sh
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/codex-app-server-fixture.sh"

# ===== L1: 리뷰 루프 통합 — 리뷰어(App Server) Round 1 → 수정자(claude) → Round 2 같은 thread 재개 → APPROVE =====
reset_case
rm -rf .agent-work/reviews/impl-attempt-* .agent-work/review-escalation-resume.json .agent-work/review-resolutions.jsonl .agent-work/reviews/review-escalations .agent-work/review-impl.json .agent-work/approved.fingerprint .agent-work/feature-scope.lock.json
git checkout -q -- src/u01.txt
( source "$LOADER"; snapshot_worktree_tree ) > .agent-work/worker-baseline.tree
echo "worker edit" >> src/u01.txt
cp .agent-work/feature-scope.json .agent-work/feature-scope.lock.json
printf '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}\n' > .agent-work/worker-result.json
review_issue='{"id":"R-01","action":"FIX_CODE","category":"CONTRACT_VIOLATION","evidence_type":"DIRECT_MISMATCH","basis_refs":["contract:IMP-001"],"code_refs":["src/u01.txt:L1-L1"],"reachable_scenario":"","impact":"","why_blocks_now":"x","required_outcome":"y","origin":"ROUND_1","previous_issue_id":"","fix_ref":"","user_question":"","options":[]}'
printf '%s' "$review_issue" | jq -c --argjson v "$REVIEW_CONTRACT" '{schema_version:$v,verdict:"REQUEST_CHANGES",issues:[.]}' > "$FAKE_STATE/reply-1.txt"
printf '{"schema_version":%s,"verdict":"APPROVE","issues":[]}\n' "$REVIEW_CONTRACT" > "$FAKE_STATE/reply-2.txt"
FAKE_EDIT_CMD="echo fixed >> src/u01.txt; $(fix_disp 01)" bash "$REVIEW_LOOP" > "$TMP/l1.log" 2>&1; rc=$?
[ "$rc" -eq 0 ] || { tail -30 "$TMP/l1.log"; fail "L1: 루프 exit 0 기대, 실제 $rc"; }
[ "$(grep -c '^rpc thread/start ' "$FAKE_LOG")" -eq 1 ] && grep -q '^rpc thread/resume thread=thr-1 ' "$FAKE_LOG" || fail "L1: Round 2 가 Round 1 의 thread 를 재개하지 않음: $(grep '^rpc thread/' "$FAKE_LOG")"
[ "$(turns)" -eq 2 ] && [ "$(grep -c '^claude editor' "$FAKE_LOG")" -eq 1 ] || fail "L1: 리뷰어 turn 2회 + 수정자 1회가 아님"
jq -e '.backend=="app_server" and .key=="reviewer-a01" and .thread_id=="thr-1" and .last_accepted_label=="impl-review-a01-round-02" and .last_accepted_turn_id=="turn-2"' .agent-work/.session-reviewer-a01.codex.json >/dev/null \
  || fail "L1: 리뷰어 원장 불일치: $(cat .agent-work/.session-reviewer-a01.codex.json)"
[ "$(state_of reviewer-a01)" = ACCEPTED ] || fail "L1: 리뷰어 호출 기록이 ACCEPTED 가 아님"
jq -e '.next_step=="APPROVE" and .round==2 and .attempt==1' .agent-work/review-impl.json >/dev/null || fail "L1: 체크포인트가 APPROVE 가 아님"
[ "$(jq -r 'select(.role=="REVIEWER") | .source' .agent-work/usage.jsonl | paste -sd, -)" = "codex-app-server,codex-app-server" ] || fail "L1: 리뷰어 usage 행 2개(App Server)가 아님"
[ "$(execs)" -eq 0 ] || fail "L1: codex exec 가 호출됨"
pass "L1: 리뷰 루프 — Round 1 thread/start → 수정자 → Round 2 같은 thread 재개 → APPROVE, 원장·기록 수용, exec 0회"

WORKER_DONE='{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'

# ===== P4: 워커의 하위 Agent 금지 — 전달이 아니라 '그 프로세스의 유효 설정'으로 확인하고, 확인하지 못하면 turn/start 전에 멈춘다 =====
# 사용자 설정이 multi_agent_v2 를 켠 상태: 워커 프로세스 인자가 그 프로세스에서만 끄고, 런타임이 유효 값을 읽어 확인한 뒤에 turn 을 보낸다.
reset_case; printf '%s' "$WORKER_DONE" > "$FAKE_STATE/reply-default.txt"
FAKE_USER_MULTI_AGENT_V2=1 edit_call WORKER p4 "$TMP/side/p4.log" "$WORKER_SCHEMA_FILE" "$TMP/side/p4-result.json" > "$TMP/p4.log" 2>&1 || { cat "$TMP/p4.log"; fail "P4: multi_agent_v2 를 켠 사용자 설정에서 워커 호출 실패"; }
[ "$(grep '^rpc ' "$FAKE_LOG" | awk '{print $2}' | paste -sd' ' -)" = "initialize initialized config/read experimentalFeature/list experimentalFeature/list hooks/list thread/start config/read experimentalFeature/list experimentalFeature/list hooks/list turn/start thread/archive" ] \
  || fail "P4: 금지 확인이 thread 생성 전·turn 전송 전에 끝 페이지까지 돌지 않음: $(grep '^rpc ' "$FAKE_LOG" | awk '{print $2}' | paste -sd' ' -)"
grep -q "^rpc config/read cwd=$ROOT\$" "$FAKE_LOG" && grep -q '^rpc experimentalFeature/list thread=thr-1 cursor=page-2' "$FAKE_LOG" || fail "P4: 유효 설정 조회의 cwd·thread 기준 조회·페이지 이어 읽기 불일치"
jq -e '.agents_policy.ok==true and .agents_policy.observed.config["agents.enabled"]==false and .agents_policy.observed.config["features.multi_agent_v2"]==false
  and .agents_policy.observed.config["features.multi_agent"]==false and .agents_policy.observed.features.multi_agent_v2==false and .agents_policy.observed.thread_id=="thr-1"' "$(rec p4)" >/dev/null \
  || fail "P4: 확인 결과가 호출 기록에 없음: $(jq -c '.agents_policy' "$(rec p4)")"
# 덮어쓰기가 먹지 않는 경우·값이 null 인 경우·조회 실패·끝나지 않는 목록 — 어느 것도 turn 을 보내지 않는다(thread 도 만들지 않는다)
for sc in "policy_override_ignored:CODEX_APP_SERVER_AGENTS_POLICY_NOT_ENFORCED" "policy_agents_null:CODEX_APP_SERVER_AGENTS_POLICY_NOT_ENFORCED" \
          "policy_config_error:CODEX_APP_SERVER_AGENTS_POLICY_UNVERIFIED" "policy_list_endless:CODEX_APP_SERVER_AGENTS_POLICY_UNVERIFIED"; do
  reset_case; printf '%s' "$WORKER_DONE" > "$FAKE_STATE/reply-default.txt"
  FAKE_SCENARIO="${sc%%:*}" edit_call WORKER p4 "$TMP/side/p4.log" "$WORKER_SCHEMA_FILE" "$TMP/side/p4-result.json" > "$TMP/p4.log" 2>&1; rc=$?
  [ "$rc" -eq 10 ] && [ "$(state_of p4)" = FAILED_BEFORE_SEND ] && [ "$(code_of p4)" = "${sc#*:}" ] || { cat "$TMP/p4.log"; fail "P4(${sc%%:*}): 금지를 확인하지 못했는데 멈추지 않음(rc=$rc, $(state_of p4) $(code_of p4))"; }
  [ "$(turns)" -eq 0 ] && [ "$(grep -c '^rpc thread/start ' "$FAKE_LOG")" -eq 0 ] && [ ! -f "$TMP/side/p4-result.json" ] && [ ! -f .agent-work/usage.jsonl ] || fail "P4(${sc%%:*}): turn·thread·결과·usage 행이 생김"
done
# 설정은 꺼져 있는데 thread 기준 기능 상태가 켜진 경우 — thread 는 만들어졌지만 turn 은 보내지 않는다
reset_case; printf '%s' "$WORKER_DONE" > "$FAKE_STATE/reply-default.txt"
FAKE_SCENARIO=policy_thread_v2_on edit_call WORKER p4 "$TMP/side/p4.log" "$WORKER_SCHEMA_FILE" "$TMP/side/p4-result.json" > "$TMP/p4.log" 2>&1; rc=$?
[ "$rc" -eq 10 ] && [ "$(code_of p4)" = CODEX_APP_SERVER_AGENTS_POLICY_NOT_ENFORCED ] && [ "$(turns)" -eq 0 ] || { cat "$TMP/p4.log"; fail "P4(policy_thread_v2_on): thread 기준 확인이 turn 을 막지 못함(rc=$rc, $(code_of p4), turn $(turns))"; }
# 설치된 codex 에 조회 수단이 없으면 확인 자체가 불가능하다 — 서버를 띄우지 않는다
reset_case; rm -f "$PREFLIGHT_CACHE"
FAKE_SCHEMA_DROP=config/read edit_call WORKER p4 "$TMP/side/p4.log" "$WORKER_SCHEMA_FILE" "$TMP/side/p4-result.json" > "$TMP/p4.log" 2>&1 && fail "P4: 유효 설정 조회가 없는 codex 에서 워커가 실행됨"
expect_fail P4 "$TMP/p4.log" CODEX_APP_SERVER_AGENTS_POLICY_UNVERIFIABLE
[ "$(spawns)" -eq 0 ] && [ ! -f "$(rec p4)" ] || fail "P4: 확인 수단이 없는데 서버·기록을 만들었다"
# 같은 codex 에서 워커가 아닌 역할은 영향을 받지 않는다
FAKE_SCHEMA_DROP=config/read ro_call p4ro "$TMP/side/p4ro.json" > "$TMP/p4.log" 2>&1 || { cat "$TMP/p4.log"; fail "P4: 조회 수단이 없다는 이유로 읽기 전용 역할까지 막혔다"; }
# 사용자 설정이 strict 검사에 걸려 키만 따로 가릴 수 없는 경우: 경고하고 실행하던 경로가 아니라, 런타임 확인이 판정한다(통과면 실행, 아니면 중단)
reset_case; rm -f "$PREFLIGHT_CACHE"; printf '%s' "$WORKER_DONE" > "$FAKE_STATE/reply-default.txt"
FAKE_STRICT_BASE_FAIL=1 FAKE_SCENARIO=policy_override_ignored edit_call WORKER p4 "$TMP/side/p4.log" "$WORKER_SCHEMA_FILE" "$TMP/side/p4-result.json" > "$TMP/p4.log" 2>&1; rc=$?
[ "$rc" -eq 10 ] && [ "$(code_of p4)" = CODEX_APP_SERVER_AGENTS_POLICY_NOT_ENFORCED ] && [ "$(turns)" -eq 0 ] || { cat "$TMP/p4.log"; fail "P4: 사전 확인을 미룬 경우에 런타임 확인이 워커를 막지 못함(rc=$rc)"; }
FAKE_STRICT_BASE_FAIL=1 edit_call WORKER p4 "$TMP/side/p4.log" "$WORKER_SCHEMA_FILE" "$TMP/side/p4-result.json" > "$TMP/p4.log" 2>&1 || { cat "$TMP/p4.log"; fail "P4: 사전 확인을 미뤘고 런타임 확인이 통과했는데 워커가 실행되지 않음"; }
jq -e '.agents_policy.ok==true' "$(rec p4)" >/dev/null && ! grep -q '설정 값은 그대로 전달한다' "$TMP/p4.log" || fail "P4: 확인 없이 전달만 하는 종전 경로가 남아 있다"
rm -f "$PREFLIGHT_CACHE"
# 사후 탐지: 확인을 지나고도 turn 중 하위 Agent 활동이 관측되면 turn 을 중단하고 결과를 쓰지 않는다
for sc in subagent_item subagent_thread; do
  reset_case; printf '%s' "$WORKER_DONE" > "$FAKE_STATE/reply-default.txt"
  FAKE_SCENARIO="$sc" edit_call WORKER p4 "$TMP/side/p4.log" "$WORKER_SCHEMA_FILE" "$TMP/side/p4-result.json" > "$TMP/p4.log" 2>&1; rc=$?
  [ "$rc" -eq 20 ] && [ "$(state_of p4)" = REJECTED ] && [ "$(code_of p4)" = CODEX_APP_SERVER_SUBAGENT_OBSERVED ] && [ ! -f "$TMP/side/p4-result.json" ] \
    || { cat "$TMP/p4.log"; fail "P4($sc): 하위 Agent 활동이 관측됐는데 결과가 쓰였다(rc=$rc, $(state_of p4) $(code_of p4))"; }
  grep -q '^rpc turn/interrupt thread=thr-1 turn=turn-1' "$FAKE_LOG" && jq -e '.subagent_activity | length >= 1' "$(rec p4)" >/dev/null || fail "P4($sc): turn 중단·관측 기록이 없음"
done
# 읽기 전용 역할은 이 탐지의 대상이 아니다(금지 정책은 워커 전용)
reset_case
FAKE_SCENARIO=subagent_thread ro_call p4ro "$TMP/side/p4ro.json" > "$TMP/p4.log" 2>&1 || { cat "$TMP/p4.log"; fail "P4: 워커가 아닌 역할에 하위 Agent 탐지가 적용됨"; }
pass "P4: 워커 하위 Agent 금지 — 프로세스 한정 덮어쓰기(multi_agent_v2 포함) + 유효 설정·기능 상태 확인(끝 페이지·thread 기준), 미확인·미적용·조회 불가는 turn 0회, turn 중 관측은 중단·불수용"

# ===== P5: 읽기 전용 역할의 스냅샷 실패는 '바뀌지 않았다'가 아니다 — 호출 전 실패는 실행 전에, 호출 뒤 실패는 결과 불수용으로 =====
snap_fail_pre_tree() { snapshot_worktree_tree() { return 1; }; }
snap_fail_pre_index() { compute_index_fingerprint() { return 1; }; }
snap_fail_post_tree() {
  eval "orig_$(declare -f snapshot_worktree_tree)"
  snapshot_worktree_tree() { echo x >> "$TMP/side/snapcount"; [ "$(grep -c . "$TMP/side/snapcount")" -le 1 ] || return 1; orig_snapshot_worktree_tree; }
}
snap_fail_post_index() {
  eval "orig_$(declare -f compute_index_fingerprint)"
  compute_index_fingerprint() { echo x >> "$TMP/side/snapcount"; [ "$(grep -c . "$TMP/side/snapcount")" -le 1 ] || return 1; orig_compute_index_fingerprint; }
}
ro_call_hooked() { # hook key out
  ( set -e; source "$LOADER"; "$1"; run_readonly_json_role REVIEWER "$2" "smoke-$2" "$SCHEMA" "$3" "prompt" "" )
}
for hook in snap_fail_pre_tree snap_fail_pre_index; do
  reset_case
  ro_call_hooked "$hook" p5 "$TMP/side/p5.json" > "$TMP/p5.log" 2>&1 && fail "P5($hook): 호출 전 스냅샷이 실패했는데 실행됨"
  expect_fail "P5($hook)" "$TMP/p5.log" CODEX_APP_SERVER_READONLY_SNAPSHOT_FAILED
  [ "$(spawns)" -eq 0 ] && [ "$(turns)" -eq 0 ] && [ ! -f "$(rec p5)" ] && [ ! -f "$TMP/side/p5.json" ] || fail "P5($hook): 스냅샷 없이 서버·turn·기록·결과가 만들어짐"
done
for hook in snap_fail_post_tree snap_fail_post_index; do
  reset_case
  ro_call_hooked "$hook" p5 "$TMP/side/p5.json" > "$TMP/p5.log" 2>&1 && fail "P5($hook): 호출 뒤 스냅샷이 실패했는데 결과가 수용됨"
  expect_fail "P5($hook)" "$TMP/p5.log" CODEX_APP_SERVER_READONLY_SNAPSHOT_FAILED
  [ "$(turns)" -eq 1 ] && [ "$(state_of p5)" = REJECTED ] && [ "$(code_of p5)" = CODEX_APP_SERVER_READONLY_SNAPSHOT_FAILED ] && [ ! -f "$TMP/side/p5.json" ] && [ ! -f .agent-work/.session-p5.codex.json.new ] \
    || fail "P5($hook): 대조하지 못한 결과가 넘어갔거나 세션이 스테이징됨($(state_of p5) $(code_of p5))"
done
# 호출 전 값이 없는 기록(예전 기록·손상)의 완료 결과를 재사용할 때도 검사를 건너뛰지 않는다
reset_case
( source "$LOADER"; codex_app_invoke REVIEWER readonly p5r smoke-p5r "$SCHEMA" "$TMP/side/p5r.json" "prompt" ) >/dev/null 2>&1 || fail "P5: 준비 실패"
jq 'del(.pre_index)' "$(rec p5r)" > "$TMP/side/p5r.rec" && cp "$TMP/side/p5r.rec" "$(rec p5r)"
ro_call p5r "$TMP/side/p5r.json" > "$TMP/p5.log" 2>&1 && fail "P5: index 기준이 없는 기록의 결과가 수용됨"
expect_fail P5 "$TMP/p5.log" CODEX_APP_SERVER_READONLY_SNAPSHOT_FAILED
[ "$(turns)" -eq 1 ] && [ ! -f "$TMP/side/p5r.json" ] && [ "$(state_of p5r)" = REJECTED ] || fail "P5: 기준 없는 기록이 CONSUMED 까지 갔다($(state_of p5r))"
pass "P5: 읽기 전용 스냅샷 — 호출 전 tree·index 실패는 서버 미기동, 호출 뒤 실패·기준 없는 기록은 REJECTED(결과·세션 불수용)"

# ===== C8: 완료 여부 불명인 편집 호출은 세션으로 확정되지 않는다(스테이징 없음, accept 거부·원장 불변). 완료가 확인된 실패는 종전대로 수용된다 =====
reset_case; printf '%s' "$WORKER_DONE" > "$FAKE_STATE/reply-default.txt"
FAKE_SCENARIO=crash_before_turn_response FAKE_APP_EDIT_CMD='echo "partial edit" >> src/u01.txt' edit_call WORKER c8 "$TMP/side/c8.log" "$WORKER_SCHEMA_FILE" "$TMP/side/c8-result.json" > "$TMP/c8.log" 2>&1; rc=$?
[ "$rc" -eq 30 ] && [ "$(state_of c8)" = UNKNOWN ] && grep -q 'partial edit' src/u01.txt || { cat "$TMP/c8.log"; fail "C8: 준비 상태 불일치(rc=$rc, $(state_of c8))"; }
[ ! -f .agent-work/.session-c8.codex.json.new ] && [ ! -f .agent-work/.session-c8.codex.json ] || fail "C8: 불명 호출이 세션 원장을 스테이징했다"
accept WORKER c8 > "$TMP/c8.log" 2>&1 && fail "C8: 불명 상태인데 세션 수용이 성공(exit 0)했다"
expect_fail C8 "$TMP/c8.log" CODEX_TURN_UNCERTAIN
[ ! -f .agent-work/.session-c8.codex.json ] && [ "$(state_of c8)" = UNKNOWN ] || fail "C8: 거부된 수용이 원장·기록을 바꿨다"
( source "$LOADER"; codex_app_stop_if_uncertain c8 "smoke" ) > "$TMP/c8.log" 2>&1 && fail "C8: 불명 편집 기록이 있는데 다음 단계로 가는 판정이 통과됨"
expect_fail C8 "$TMP/c8.log" CODEX_TURN_UNCERTAIN "status c8"
git checkout -q -- src/u01.txt
# 이미 확정된 세션 위의 재개 호출이 불명으로 끝난 경우: 원장은 직전 수용 그대로다
reset_case; printf '%s' "$WORKER_DONE" > "$FAKE_STATE/reply-default.txt"
edit_call WORKER c8 "$TMP/side/c8.log" "$WORKER_SCHEMA_FILE" "$TMP/side/c8-result.json" >/dev/null 2>&1 && accept WORKER c8 || fail "C8: 재개 준비 실패"
cp .agent-work/.session-c8.codex.json "$TMP/side/c8-ledger.keep"
FAKE_SCENARIO=crash_before_turn_response edit_call WORKER c8 "$TMP/side/c8.log" "$WORKER_SCHEMA_FILE" "$TMP/side/c8-result.json" > "$TMP/c8.log" 2>&1; rc=$?
[ "$rc" -eq 30 ] && [ "$(jq -r .mode "$(rec c8)")" = resume ] || fail "C8: 재개 호출이 불명으로 끝나지 않음(rc=$rc)"
accept WORKER c8 > "$TMP/c8.log" 2>&1 && fail "C8: 불명 재개 호출의 수용이 성공했다"
cmp -s .agent-work/.session-c8.codex.json "$TMP/side/c8-ledger.keep" && [ ! -f .agent-work/.session-c8.codex.json.new ] || fail "C8: 거부된 수용이 확정 원장을 바꿨다"
# turn 이 끝난 것이 확인된 실패(TURN_FAILED)는 호출자가 넘기기로 하면 수용된다 — 이 경로는 막지 않는다
reset_case; printf '%s' "$WORKER_DONE" > "$FAKE_STATE/reply-default.txt"
FAKE_SCENARIO=turn_failed edit_call WORKER c8f "$TMP/side/c8f.log" "$WORKER_SCHEMA_FILE" "$TMP/side/c8f-result.json" > "$TMP/c8.log" 2>&1; rc=$?
[ "$rc" -eq 20 ] && [ "$(state_of c8f)" = TURN_FAILED ] && [ -f .agent-work/.session-c8f.codex.json.new ] || { cat "$TMP/c8.log"; fail "C8: 확인된 실패의 준비 상태 불일치(rc=$rc)"; }
( source "$LOADER"; codex_app_stop_if_uncertain c8f "smoke" ) || fail "C8: 완료가 확인된 실패를 불명으로 판정했다"
accept WORKER c8f > "$TMP/c8.log" 2>&1 || { cat "$TMP/c8.log"; fail "C8: 완료가 확인된 실패의 수용이 거부됨"; }
[ -f .agent-work/.session-c8f.codex.json ] && jq -e '.accepted_by_caller==true and .state=="TURN_FAILED"' "$(rec c8f)" >/dev/null || fail "C8: 확인된 실패의 수용 기록 불일치"
pass "C8: 불명(UNKNOWN) 편집 호출 — 원장 스테이징 없음·수용 거부(exit≠0)·확정 원장 불변, 완료가 확인된 실패(TURN_FAILED)의 수용은 그대로"

# ===== L2: 리뷰 루프 — Codex 수정자가 불명으로 끝나면 범위 안 변경이 있어도 리뷰어로 넘기지 않는다(재실행도 모델 0회). 조회로 완료가 확인된 뒤에만 리뷰어가 본다 =====
review_fixture() {
  reset_case
  rm -rf .agent-work/reviews/impl-attempt-* .agent-work/review-escalation-resume.json .agent-work/review-resolutions.jsonl .agent-work/reviews/review-escalations .agent-work/review-impl.json .agent-work/approved.fingerprint .agent-work/feature-scope.lock.json
  contract_seed
  git checkout -q -- src/u01.txt
  ( source "$LOADER"; snapshot_worktree_tree ) > .agent-work/worker-baseline.tree
  echo "worker edit" >> src/u01.txt
  cp .agent-work/feature-scope.json .agent-work/feature-scope.lock.json
  printf '%s\n' "$WORKER_DONE" > .agent-work/worker-result.json
  printf '%s' "$review_issue" | jq -c --argjson v "$REVIEW_CONTRACT" '{schema_version:$v,verdict:"REQUEST_CHANGES",issues:[.]}' > "$FAKE_STATE/reply-1.txt"   # turn 1: 리뷰어 Round 1
  printf '%s\n' 'echo fixed >> src/u01.txt' "$(fix_disp 01)" > "$FAKE_STATE/edit-2.sh"                      # turn 2: 수정자
  printf '{"schema_version":%s,"verdict":"APPROVE","issues":[]}\n' "$REVIEW_CONTRACT" > "$FAKE_STATE/reply-3.txt"                                           # turn 3: 리뷰어 Round 2
}
sed -i.bak 's/^FIXER_CLI=.*/FIXER_CLI="codex"/; s/^FIXER_MODEL=.*/FIXER_MODEL="gpt-6-sol"/' "$CFG" && rm -f "$CFG.bak"
review_fixture
printf 'crash_before_turn_response' > "$FAKE_STATE/scenario-2.txt"
bash "$REVIEW_LOOP" > "$TMP/l2.log" 2>&1; rc=$?
[ "$rc" -eq 1 ] && grep -q 'CODEX_TURN_UNCERTAIN' "$TMP/l2.log" || { tail -30 "$TMP/l2.log"; fail "L2: 불명 수정자 뒤 exit 1(CODEX_TURN_UNCERTAIN) 기대, 실제 $rc"; }
grep -q 'fixed' src/u01.txt || fail "L2: 사례 전제 불일치 — 수정자의 범위 안 변경이 없다"
! grep -q 'WARN\] CLI_EXIT_STATUS_MISMATCH' "$TMP/l2.log" && ! grep -q 'FORWARD_TO_REVIEWER' .agent-work/cli-anomalies.jsonl 2>/dev/null || fail "L2: 불명 호출을 '종료 코드만 비정상'으로 보고 리뷰어에게 넘겼다"
[ "$(turns)" -eq 2 ] && [ "$(jq -r .next_step .agent-work/review-impl.json)" = FIXER_PENDING ] || fail "L2: 리뷰어가 호출됐거나 체크포인트가 넘어갔다(turn $(turns), $(jq -r .next_step .agent-work/review-impl.json))"
[ ! -f .agent-work/.session-fixer-a01.codex.json ] && [ ! -f .agent-work/.session-fixer-a01.codex.json.new ] && [ "$(state_of fixer-a01)" = UNKNOWN ] || fail "L2: 불명 수정자의 세션이 확정·스테이징됐다"
l2_spawns="$(spawns)"
bash "$REVIEW_LOOP" > "$TMP/l2.log" 2>&1; rc=$?
[ "$rc" -eq 1 ] && grep -q 'CODEX_TURN_UNCERTAIN' "$TMP/l2.log" && [ "$(turns)" -eq 2 ] && [ "$(spawns)" -eq "$l2_spawns" ] && [ "$(jq -r .next_step .agent-work/review-impl.json)" = FIXER_PENDING ] \
  || { tail -30 "$TMP/l2.log"; fail "L2: 재실행이 '수정자가 고치다 죽음' 경로로 리뷰어에게 넘어갔다(rc=$rc, turn $(turns), spawn $(spawns), $(jq -r .next_step .agent-work/review-impl.json))"; }
[ "$(cli reconcile fixer-a01 2>/dev/null | jq -r .verdict)" = RECOVERED ] && [ "$(turns)" -eq 2 ] || fail "L2: 조회 복구 실패 또는 새 turn 발생"
bash "$REVIEW_LOOP" > "$TMP/l2.log" 2>&1; rc=$?
[ "$rc" -eq 0 ] && [ "$(turns)" -eq 3 ] && jq -e '.next_step=="APPROVE" and .round==2' .agent-work/review-impl.json >/dev/null && [ "$(grep -c '^rpc turn/start .*thread=thr-2 ' "$FAKE_LOG")" -eq 1 ] \
  || { tail -30 "$TMP/l2.log"; fail "L2: 완료가 확인된 뒤의 재실행이 수정자 재호출 없이 리뷰어 Round 2 로 가지 않음(rc=$rc, turn $(turns))"; }
pass "L2: Codex 수정자 UNKNOWN + 범위 안 변경 → 리뷰어 0회·세션 미확정·FIXER_PENDING 유지(재실행도 모델 0회), reconcile 로 완료 확인 뒤에만 리뷰어 Round 2"

# ===== L3: 리뷰 루프 — turn 이 끝난 것이 확인된 실패(TURN_FAILED) + 범위 안 변경은 종전대로 리뷰어가 독립 판정한다 =====
review_fixture
printf 'turn_failed' > "$FAKE_STATE/scenario-2.txt"
bash "$REVIEW_LOOP" > "$TMP/l3.log" 2>&1; rc=$?
[ "$rc" -eq 0 ] && grep -q 'WARN\] CLI_EXIT_STATUS_MISMATCH' "$TMP/l3.log" && [ "$(turns)" -eq 3 ] && jq -e '.next_step=="APPROVE" and .round==2' .agent-work/review-impl.json >/dev/null \
  || { tail -30 "$TMP/l3.log"; fail "L3: 확인된 실패 + 변경이 리뷰어에게 전달되지 않음(rc=$rc, turn $(turns))"; }
jq -e '.recovery=="FORWARD_TO_REVIEWER"' .agent-work/cli-anomalies.jsonl >/dev/null && [ -f .agent-work/.session-fixer-a01.codex.json ] && jq -e '.accepted_by_caller==true' "$(rec fixer-a01)" >/dev/null \
  || fail "L3: 전달 기록·수정자 세션 수용 불일치"
sed -i.bak 's/^FIXER_CLI=.*/FIXER_CLI="claude"/; s/^FIXER_MODEL=.*/FIXER_MODEL="claude-sonnet-5-5"/' "$CFG" && rm -f "$CFG.bak"
git checkout -q -- src/u01.txt
pass "L3: Codex 수정자 TURN_FAILED + 범위 안 변경 → CLI_EXIT_STATUS_MISMATCH 로 리뷰어 전달·세션 수용(종전 경로 유지)"

# ===== L4: 리뷰 결정 연계 — App Server 리뷰어 교착 → 사용자 FIX → App Server 수정자가 결정 원장을 변조하면 세션 미수용·리뷰어 0회,
#            원장을 되돌리면 수정자 재호출 없이 이 attempt 의 수정자 기록을 시작점에서 다시 떼어 내고 새 thread 의 리뷰어가 APPROVE =====
sed -i.bak 's/^FIXER_CLI=.*/FIXER_CLI="codex"/; s/^FIXER_MODEL=.*/FIXER_MODEL="gpt-6-sol"/' "$CFG" && rm -f "$CFG.bak"
review_fixture
rm -f .agent-work/review-resolution.guard.json .agent-work/review-resolution.template.json
printf '%s' "$review_issue" | jq -c --argjson v "$REVIEW_CONTRACT" '{schema_version:$v,verdict:"REQUEST_CHANGES",issues:[. + {origin:"UNRESOLVED_PREVIOUS", previous_issue_id:"R-01"}]}' > "$FAKE_STATE/reply-3.txt"   # turn 3: 같은 이슈 → 교착
bash "$REVIEW_LOOP" > "$TMP/l4.log" 2>&1; rc=$?
[ "$rc" -eq 2 ] && [ "$(jq -r .status .agent-work/state.json)" = DEADLOCK ] && [ "$(jq -r .next_step .agent-work/review-escalation-resume.json)" = WAITING_USER ] && [ "$(turns)" -eq 3 ] \
  || { tail -20 "$TMP/l4.log"; fail "L4: 리뷰어 교착 → 결정 대기 기대(rc=$rc, turn $(turns))"; }
l4_spawns="$(spawns)"
bash "$REVIEW_LOOP" > "$TMP/l4.log" 2>&1; rc=$?
[ "$rc" -eq 2 ] && [ "$(jq -r .status .agent-work/state.json)" = REVIEW_ESCALATION ] && [ "$(turns)" -eq 3 ] && [ "$(spawns)" -eq "$l4_spawns" ] || fail "L4: 답 없는 재실행이 모델·App Server 를 불렀다(rc=$rc, turn $(turns), spawn $(spawns))"
jq '.resolutions |= map(.action="FIX")' .agent-work/review-resolution.template.json > "$TMP/side/l4-answer.json"
( source "$LOADER"; review_resolution_accept "$TMP/side/l4-answer.json" && [ "$REVIEW_RESOLUTION_OUTCOME" = FIX ] ) || fail "L4: FIX 결정 수용 실패"
printf '%s\n' 'echo fixed-again >> src/u01.txt' "$(fix_disp 02)" "echo '{\"forged\":true}' >> .agent-work/review-resolutions.jsonl" > "$FAKE_STATE/edit-4.sh"   # turn 4: 수정자(원장 변조)
bash "$REVIEW_LOOP" > "$TMP/l4.log" 2>&1; rc=$?
[ "$rc" -ne 0 ] && grep -q 'REVIEW_RESOLUTION_TAMPERED' "$TMP/l4.log" && [ "$(turns)" -eq 4 ] || { tail -20 "$TMP/l4.log"; fail "L4: 수정자의 원장 변조가 막히지 않음(rc=$rc, turn $(turns))"; }
[ ! -f .agent-work/.session-fixer-a02.codex.json ] && [ "$(state_of fixer-a02)" != ACCEPTED ] || fail "L4: 원장을 변조한 수정자 호출의 세션이 수용됨"
fixer_disp_a02() { [ -f .agent-work/decisions.jsonl ] && jq -e 'select(.type=="DISPOSITION" and .role=="FIXER" and .attempt=="2" and .issue_id=="R-01" and .disposition=="ACCEPT")' .agent-work/decisions.jsonl >/dev/null; }
[ "$(jq -r .next_step .agent-work/review-impl.json)" = FIXER_PENDING ] && [ -f .agent-work/reviews/impl-attempt-02/fixer-dispositions-round-01.jsonl ] && ! fixer_disp_a02 \
  || fail "L4: 변조 중단 뒤 체크포인트·수정자 판정 파일 불일치(판정이 원장에 붙었거나 판정 파일이 준비되지 않음)"
sed -i.bak '/forged/d' .agent-work/review-resolutions.jsonl && rm -f .agent-work/review-resolutions.jsonl.bak
printf '{"schema_version":%s,"verdict":"APPROVE","issues":[]}\n' "$REVIEW_CONTRACT" > "$FAKE_STATE/reply-5.txt"   # turn 5: 새 attempt 리뷰어
bash "$REVIEW_LOOP" > "$TMP/l4.log" 2>&1; rc=$?
[ "$rc" -eq 0 ] && [ "$(turns)" -eq 5 ] && jq -e '.next_step=="APPROVE" and .attempt==2 and .round==2' .agent-work/review-impl.json >/dev/null \
  || { tail -20 "$TMP/l4.log"; fail "L4: 원장 복구 뒤 수정자 재호출 없이 리뷰어 Round 2 → APPROVE 기대(rc=$rc, turn $(turns))"; }
[ "$(jq -r .thread_id .agent-work/.session-reviewer-a02.codex.json)" != "$(jq -r .thread_id .agent-work/.session-reviewer-a01.codex.json)" ] || fail "L4: 연결 attempt 리뷰어가 이전 attempt 의 thread 를 이었다"
jq -e '.issue_id=="R-01" and .disposition=="ACCEPT"' .agent-work/reviews/impl-attempt-02/fixer-dispositions-round-01.jsonl >/dev/null \
  && grep -q 'impl-attempt-02/fixer-dispositions-round-01.jsonl (the Round 1 fixer dispositions of this attempt' .agent-work/reviews/impl-attempt-02/reviewer-round-02.json.invocation-*.prompt.txt \
  && [ "$(jq -r .next_step .agent-work/review-escalation-resume.json)" = CONSUMED ] \
  && [ "$(wc -l < .agent-work/review-resolutions.jsonl | tr -d ' ')" = 1 ] || fail "L4: 수정자 기록 재추출·결정 1회 소비 불일치"
[ "$(execs)" -eq 0 ] || fail "L4: codex exec 가 호출됨"
sed -i.bak 's/^FIXER_CLI=.*/FIXER_CLI="claude"/; s/^FIXER_MODEL=.*/FIXER_MODEL="claude-sonnet-5-5"/' "$CFG" && rm -f "$CFG.bak"
git checkout -q -- src/u01.txt
pass "L4: App Server 리뷰 결정 연계 — 교착 → 답 없는 재실행 0회 → FIX → 수정자 원장 변조는 세션 미수용·리뷰어 0회 → 복구 뒤 기록 재추출·새 thread 리뷰 APPROVE, 결정 1회 소비"

# ===== D1: 합의 루프 — Codex 디자이너가 불명으로 끝나면 문서가 바뀌었어도 검증자로 넘기지 않는다(재실행도 모델 0회) =====
reset_case; contract_seed
VALIDATOR_CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
cp "$CFG" "$TMP/side-config.keep"
sed -i.bak 's/^DESIGNER_CLI=.*/DESIGNER_CLI="codex"/; s/^DESIGN_REVISION_MODEL=.*/DESIGN_REVISION_MODEL="gpt-6-astra"/; s/^VALIDATOR_PROFILE=.*/VALIDATOR_PROFILE="none"/' "$CFG" && rm -f "$CFG.bak"
rm -f .agent-work/consensus-design.json .agent-work/reviews/validator-design-*
printf '{"schema_version":%s,"verdict":"BLOCK","blocking_issues":[{"id":"B-01","action":"REVISE_DOC","category":"REQUIREMENT_MISSING","change_relation":"INTRODUCED_BY_FEATURE","evidence_type":"DIRECT_MISMATCH","basis_refs":["contract:REQ-001"],"conflict_refs":["contract:DES-001"],"code_refs":[],"reachable_scenario":"","impact":"x","why_blocks_now":"y","minimum_contract_needed":"z","user_question":"","options":[],"origin":"ROUND_1","previous_issue_id":"","revision_ref":""}]}\n' "$VALIDATOR_CONTRACT" > "$FAKE_STATE/reply-1.txt"   # turn 1: 검증자 Round 1
printf '%s\n' "$DESIGNER_EDIT" > "$FAKE_STATE/edit-2.sh"   # turn 2: 디자이너(candidate + disposition)
printf 'crash_before_turn_response' > "$FAKE_STATE/scenario-2.txt"
bash .claude/skills/feature/scripts/consensus-loop.sh design > "$TMP/d1.log" 2>&1; rc=$?
[ "$rc" -eq 1 ] && grep -q 'CODEX_TURN_UNCERTAIN' "$TMP/d1.log" && grep -q 'revised by designer' .agent-work/reviews/designer-candidate-design-round-01.toon || { tail -30 "$TMP/d1.log"; fail "D1: 불명 디자이너 뒤 exit 1(CODEX_TURN_UNCERTAIN) 기대, 실제 $rc"; }
cmp -s .agent-work/feature-contract.json "$TMP/seed/feature-contract.json" && [ ! -f .agent-work/decisions.jsonl ] || fail "D1: 불명 디자이너의 candidate·disposition 이 정본·원장에 수용됨"
! grep -q 'WARN\] CLI_EXIT_STATUS_MISMATCH' "$TMP/d1.log" && [ "$(turns)" -eq 2 ] && [ "$(jq -r .next_step .agent-work/consensus-design.json)" = DESIGNER_PENDING ] \
  || fail "D1: 불명 디자이너의 문서 변경이 검증자에게 넘어갔다(turn $(turns), $(jq -r .next_step .agent-work/consensus-design.json))"
[ ! -f .agent-work/.session-designer-design.codex.json ] && [ ! -f .agent-work/.session-designer-design.codex.json.new ] || fail "D1: 불명 디자이너의 세션이 확정·스테이징됐다"
d1_spawns="$(spawns)"
bash .claude/skills/feature/scripts/consensus-loop.sh design > "$TMP/d1.log" 2>&1; rc=$?
[ "$rc" -eq 1 ] && grep -q 'CODEX_TURN_UNCERTAIN' "$TMP/d1.log" && [ "$(turns)" -eq 2 ] && [ "$(spawns)" -eq "$d1_spawns" ] && [ "$(jq -r .next_step .agent-work/consensus-design.json)" = DESIGNER_PENDING ] \
  || { tail -30 "$TMP/d1.log"; fail "D1: 재실행이 '디자이너가 고치다 죽음' 경로로 검증자에게 넘어갔다(rc=$rc, turn $(turns), $(jq -r .next_step .agent-work/consensus-design.json))"; }
cp "$TMP/side-config.keep" "$CFG"
contract_seed
rm -f .agent-work/consensus-design.json
pass "D1: Codex 디자이너 UNKNOWN + 문서 변경 → 검증자 0회·세션 미확정·DESIGNER_PENDING 유지(재실행도 모델 0회)"

# ===== G1: 편집 역할의 필수 훅 게이트 — 워커·수정자·디자이너 모두 hooks/list 로 등록·활성·신뢰를 확인한 뒤에만 turn 을 보낸다(읽기 전용 역할은 대상이 아니다) =====
cp "$CFG" "$TMP/g-config.keep"
sed -i.bak 's/^FIXER_CLI=.*/FIXER_CLI="codex"/; s/^FIXER_MODEL=.*/FIXER_MODEL="gpt-6-sol"/; s/^DESIGNER_CLI=.*/DESIGNER_CLI="codex"/; s/^DESIGN_REVISION_MODEL=.*/DESIGN_REVISION_MODEL="gpt-6-astra"/' "$CFG" && rm -f "$CFG.bak"
g_call() { # ROLE key → run_edit_role 의 반환값 (워커만 결과 스키마를 쓴다)
  if [ "$1" = WORKER ]; then edit_call WORKER "$2" "$TMP/side/$2.log" "$WORKER_SCHEMA_FILE" "$TMP/side/$2-result.json"; else edit_call "$1" "$2" "$TMP/side/$2.log"; fi
}
g_untouched() { # key 사례 — 모델 호출·결과·사용량·세션이 하나도 생기지 않았다
  [ "$(turns)" -eq 0 ] && [ ! -f .agent-work/usage.jsonl ] && [ ! -f "$TMP/side/$1-result.json" ] && [ ! -f ".agent-work/.session-$1.codex.json" ] && [ ! -f ".agent-work/.session-$1.codex.json.new" ] \
    || fail "$2: turn·결과·usage 행·세션 원장이 생겼다(turn $(turns))"
}
for role in WORKER FIXER DESIGNER; do
  reset_case; printf '%s' "$WORKER_DONE" > "$FAKE_STATE/reply-default.txt"
  g_call "$role" "g1$role" > "$TMP/g1.log" 2>&1 || { cat "$TMP/g1.log"; fail "G1($role): 훅이 건강한데 호출 실패"; }
  seq="$(grep '^rpc ' "$FAKE_LOG" | awk '{print $2}' | grep -v 'config/read\|experimentalFeature/list' | paste -sd' ' -)"
  [ "$seq" = "initialize initialized hooks/list thread/start hooks/list turn/start thread/archive" ] || fail "G1($role): 훅 확인이 thread 생성 전·turn 전송 직전에 돌지 않음: $seq"
  grep -q "^rpc hooks/list thread=- cwds=$ROOT\$" "$FAKE_LOG" && grep -q '^rpc hooks/list thread=thr-1 cwds=-$' "$FAKE_LOG" || fail "G1($role): cwd 기준·thread 기준 조회 인자 불일치"
  jq -e --arg root "$ROOT" '.role_kind=="edit" and .required_hook.event=="preToolUse" and .required_hook.script==".codex/hooks/worker_guard.sh" and .required_hook.script_contract=="WORKER_GUARD_CONTRACT=3" and .required_hook.command=="bash .codex/hooks/worker_guard.sh" and .required_hook.list_supported==true and (.required_hook.reviewed_sha256 | length)==1 and (.required_hook.reviewed_sha256[0] | test("^[0-9a-f]{64}$"))
    and (.required_hook.source_paths | index($root + "/.codex/hooks.json") != null)
    and .hook_gate.ok==true and .hook_gate.reason=="ok" and .hook_gate.observed.mode=="thread" and .hook_gate.observed.thread_id=="thr-1"
    and (.hook_gate.observed.candidates | length)==1 and .hook_gate.observed.candidates[0].trust_status=="trusted" and .hook_gate.observed.candidates[0].enabled==true' "$(rec "g1$role")" >/dev/null \
    || fail "G1($role): 사양·확인 결과가 호출 기록에 없음: $(jq -c '{required_hook, hook_gate}' "$(rec "g1$role")")"
done
# 관리 정책(managed)으로 신뢰된 훅도 통과다
reset_case; printf '%s' "$WORKER_DONE" > "$FAKE_STATE/reply-default.txt"
FAKE_SCENARIO=hook_managed g_call WORKER g1m > "$TMP/g1.log" 2>&1 || { cat "$TMP/g1.log"; fail "G1: managed 훅에서 워커 호출 실패"; }
# 읽기 전용 역할은 hooks/list 를 보내지 않고, 훅 상태와 무관하게 돈다
reset_case
FAKE_SCENARIO=hook_missing ro_call g1ro "$TMP/side/g1ro.json" > "$TMP/g1.log" 2>&1 || { cat "$TMP/g1.log"; fail "G1: 읽기 전용 역할이 훅 게이트에 막혔다"; }
[ "$(grep -c '^rpc hooks/list ' "$FAKE_LOG")" -eq 0 ] && jq -e '.required_hook==null and (has("hook_gate")|not)' "$(rec g1ro)" >/dev/null || fail "G1: 읽기 전용 역할이 hooks/list 를 보냈거나 기록에 게이트가 남음"
pass "G1: 워커·수정자·디자이너는 hooks/list(cwd 기준 → thread 기준) 통과 뒤에만 turn/start, managed 통과, 읽기 전용 역할은 대상 아님"

# ===== G2: 훅 누락·비활성·미신뢰·변경됨·조회 실패·형식 불일치·출처 불일치 → FAILED_BEFORE_SEND, 모델 0회(thread 도 만들지 않는다) =====
for sc in "hook_missing:NOT_ACTIVE:missing" "hook_wrong_event:NOT_ACTIVE:missing" "hook_wrong_source:NOT_ACTIVE:source_mismatch" "hook_disabled:NOT_ACTIVE:disabled" \
          "hook_wrong_command:NOT_ACTIVE:command_mismatch" "hook_matcher:NOT_ACTIVE:matcher_scoped" "hook_async:NOT_ACTIVE:async" "hook_untrusted:NOT_ACTIVE:untrusted" "hook_modified:NOT_ACTIVE:modified" "hook_trust_weird:NOT_ACTIVE:trust_unknown" \
          "hook_list_error:UNVERIFIED:query_failed" "hook_bad_shape:UNVERIFIED:bad_shape" "hook_wrong_cwd:UNVERIFIED:bad_shape"; do
  name="${sc%%:*}"; rest="${sc#*:}"; code="CODEX_APP_SERVER_HOOK_GATE_${rest%%:*}"; reason="${rest#*:}"
  for role in WORKER FIXER DESIGNER; do
    reset_case; printf '%s' "$WORKER_DONE" > "$FAKE_STATE/reply-default.txt"
    FAKE_SCENARIO="$name" g_call "$role" g2 > "$TMP/g2.log" 2>&1; rc=$?
    [ "$rc" -eq 10 ] && [ "$(state_of g2)" = FAILED_BEFORE_SEND ] && [ "$(code_of g2)" = "$code" ] && [ "$(jq -r '.hook_gate.reason' "$(rec g2)")" = "$reason" ] && [ "$(jq -r '.hook_gate.ok' "$(rec g2)")" = false ] \
      || { cat "$TMP/g2.log"; fail "G2($name/$role): 멈추지 않았거나 판정이 다름(rc=$rc, $(state_of g2) $(code_of g2) $(jq -r '.hook_gate.reason' "$(rec g2)"))"; }
    [ "$(grep -c '^rpc thread/start ' "$FAKE_LOG")" -eq 0 ] || fail "G2($name/$role): 훅이 확인되지 않았는데 thread 를 만들었다"
    g_untouched g2 "G2($name/$role)"
    grep -q "$code" "$TMP/g2.log" && grep -q 'trust 를 대신 승인하지 않고' "$TMP/g2.log" || { cat "$TMP/g2.log"; fail "G2($name/$role): 사유·안내가 출력되지 않음"; }
  done
done
# 미전송 실패는 모델 0회가 확정된 상태다 — 훅이 건강해진 뒤의 재실행은 같은 key 로 그대로 이어 간다
reset_case; printf '%s' "$WORKER_DONE" > "$FAKE_STATE/reply-default.txt"
FAKE_SCENARIO=hook_untrusted g_call WORKER g2r > /dev/null 2>&1; [ "$(state_of g2r)" = FAILED_BEFORE_SEND ] || fail "G2: 재실행 사례 준비 실패"
g_call WORKER g2r > "$TMP/g2.log" 2>&1 || { cat "$TMP/g2.log"; fail "G2: 훅이 신뢰된 뒤의 재실행이 막힘"; }
[ "$(turns)" -eq 1 ] && [ "$(jq -r '.hook_gate.ok' "$(rec g2r)")" = true ] || fail "G2: 재실행이 turn 1회로 이어지지 않음(turn $(turns))"
pass "G2: 누락·다른 이벤트·출처 불일치·비활성·async·미신뢰·변경됨·모르는 신뢰 값·조회 실패·형식 불일치 × 워커·수정자·디자이너 → FAILED_BEFORE_SEND, thread·turn·usage·세션 0, 재실행은 이어 감"

# ===== G3: thread 기준 재확인 · 서버를 띄우기 전의 정적 조건(스크립트 없음·조회 수단 없음·사양 없음·게이트 없는 런타임) =====
reset_case; printf '%s' "$WORKER_DONE" > "$FAKE_STATE/reply-default.txt"
FAKE_SCENARIO=hook_thread_untrusted g_call WORKER g3 > "$TMP/g3.log" 2>&1; rc=$?
[ "$rc" -eq 10 ] && [ "$(state_of g3)" = FAILED_BEFORE_SEND ] && [ "$(code_of g3)" = CODEX_APP_SERVER_HOOK_GATE_NOT_ACTIVE ] && [ "$(jq -r '.hook_gate.observed.mode' "$(rec g3)")" = thread ] \
  && [ "$(grep -c '^rpc thread/start ' "$FAKE_LOG")" -eq 1 ] || { cat "$TMP/g3.log"; fail "G3: thread 기준 확인이 turn 을 막지 못함(rc=$rc, $(state_of g3) $(code_of g3))"; }
g_untouched g3 "G3(thread 기준)"
# 훅이 부를 스크립트가 작업 루트에 없다 — hooks/list 가 건강하다고 해도 서버를 띄우지 않는다
reset_case; mv .codex/hooks/worker_guard.sh "$TMP/worker_guard.keep"
g_call FIXER g3 > "$TMP/g3.log" 2>&1; rc=$?
mv "$TMP/worker_guard.keep" .codex/hooks/worker_guard.sh
[ "$rc" -eq 10 ] && [ "$(state_of g3)" = FAILED_BEFORE_SEND ] && [ "$(jq -r '.hook_gate.reason' "$(rec g3)")" = script_missing ] && [ "$(spawns)" -eq 0 ] || { cat "$TMP/g3.log"; fail "G3: 스크립트가 없는데 멈추지 않음(rc=$rc, spawn $(spawns))"; }
# 가드 스크립트가 옛 세대다(계약 세대 줄 없음 · 낮은 세대 · 주석으로만 적힘) — 훅이 신뢰돼 있어도 서버를 띄우지 않는다
for body in '#!/bin/sh\nexit 0\n' '#!/bin/sh\nWORKER_GUARD_CONTRACT=1\nexit 0\n' '#!/bin/sh\nWORKER_GUARD_CONTRACT=2\nexit 0\n' '#!/bin/sh\n# WORKER_GUARD_CONTRACT=3\nexit 0\n'; do
  reset_case; cp .codex/hooks/worker_guard.sh "$TMP/worker_guard.keep"; printf "$body" > .codex/hooks/worker_guard.sh
  g_call WORKER g3 > "$TMP/g3.log" 2>&1; rc=$?
  cp "$TMP/worker_guard.keep" .codex/hooks/worker_guard.sh
  [ "$rc" -eq 10 ] && [ "$(state_of g3)" = FAILED_BEFORE_SEND ] && [ "$(jq -r '.hook_gate.reason' "$(rec g3)")" = script_outdated ] && [ "$(spawns)" -eq 0 ] || { cat "$TMP/g3.log"; fail "G3: 옛 세대 가드인데 멈추지 않음(rc=$rc, $(jq -r '.hook_gate.reason' "$(rec g3)"), spawn $(spawns))"; }
  grep -q 'worker_guard.sh 가 옛 세대다' "$TMP/g3.log" || { cat "$TMP/g3.log"; fail "G3: 옛 세대 가드 안내가 없음"; }
done
# 계약 세대 줄은 선언일 뿐이다 — 줄은 맞지만 본문이 배포본과 다른 가드(아무것도 막지 않는 가드 · 모든 호출을 막는 가드)는 지문 대조로 걸러진다.
# 게이트는 그 가드를 실행하지 않는다: 실행되면 표식 파일을 남기는 가드를 놓고, 편집 호출과 단독 hooks 명령 뒤에 표식이 없는지 본다
# (신뢰가 확인되기 전에 sandbox 밖에서 작업 루트의 스크립트를 실행하던 결함의 회귀).
GUARD_MARK="$TMP/guard-was-executed.marker"
for body in "#!/bin/sh\nWORKER_GUARD_CONTRACT=3\ntouch $GUARD_MARK\nexit 0\n" "#!/bin/sh\nWORKER_GUARD_CONTRACT=3\ntouch $GUARD_MARK\ncat >/dev/null\nexit 2\n"; do
  reset_case; cp .codex/hooks/worker_guard.sh "$TMP/worker_guard.keep"; printf "$body" > .codex/hooks/worker_guard.sh; rm -f "$GUARD_MARK"
  g_call FIXER g3 > "$TMP/g3.log" 2>&1; rc=$?
  cli hooks > "$TMP/g3h.out" 2>&1; hrc=$?
  FAKE_SCENARIO=hook_untrusted cli hooks > "$TMP/g3h2.out" 2>&1
  cp "$TMP/worker_guard.keep" .codex/hooks/worker_guard.sh
  [ "$rc" -eq 10 ] && [ "$(state_of g3)" = FAILED_BEFORE_SEND ] && [ "$(code_of g3)" = CODEX_APP_SERVER_HOOK_GATE_NOT_ACTIVE ] && [ "$(jq -r '.hook_gate.reason' "$(rec g3)")" = script_unreviewed ] && [ "$(spawns)" -eq 0 ] \
    || { cat "$TMP/g3.log"; fail "G3: 세대 줄만 붙인 가드인데 멈추지 않음(rc=$rc, $(jq -r '.hook_gate.reason' "$(rec g3)"), spawn $(spawns))"; }
  grep -q 'CODEX_APP_GUARD_REVIEWED_SHA256' "$TMP/g3.log" && grep -q '현재 지문: [0-9a-f]\{64\}' "$TMP/g3.log" || { cat "$TMP/g3.log"; fail "G3: 지문 불일치 안내(현재 지문 · 등록 방법)가 없음"; }
  [ "$hrc" -ne 0 ] && grep -q '^판정: FAIL CODEX_APP_SERVER_HOOK_GATE_NOT_ACTIVE \[script_unreviewed\]' "$TMP/g3h.out" || { cat "$TMP/g3h.out"; fail "G3: hooks 명령이 검토되지 않은 가드를 통과시켰다(rc=$hrc)"; }
  [ ! -e "$GUARD_MARK" ] || fail "G3: 게이트가 작업 루트의 가드 스크립트를 실행했다(편집 호출 또는 hooks 명령) — 신뢰 확인 전에 sandbox 밖에서 실행하면 안 된다"
done
# 실제 가드의 본문에서 차단 한 줄만 무력화해도(삭제 판정을 건너뜀) 걸린다 — 지문이 달라진다
reset_case; cp .codex/hooks/worker_guard.sh "$TMP/worker_guard.keep"
sed -i.bak 's/^VERDICT=\$(printf .*$/VERDICT=$(printf "" | awk -v cwd="$CWD" '"'"'/' .codex/hooks/worker_guard.sh && rm -f .codex/hooks/worker_guard.sh.bak
cmp -s .codex/hooks/worker_guard.sh "$TMP/worker_guard.keep" && fail "G3: 사례 전제 불일치 — 가드 본문이 바뀌지 않았다"
g_call WORKER g3 > "$TMP/g3.log" 2>&1; rc=$?
cp "$TMP/worker_guard.keep" .codex/hooks/worker_guard.sh
[ "$rc" -eq 10 ] && [ "$(jq -r '.hook_gate.reason' "$(rec g3)")" = script_unreviewed ] && [ "$(spawns)" -eq 0 ] || { cat "$TMP/g3.log"; fail "G3: 삭제 판정을 건너뛰게 고친 가드가 통과됨(rc=$rc, $(jq -r '.hook_gate.reason' "$(rec g3)"))"; }
# 프로젝트에 맞게 고쳐 쓴 가드: 사용자가 그 지문을 등록하면 통과하고, 등록하지 않으면(또는 다른 지문을 등록하면) 통과하지 못한다
reset_case; printf '%s' "$WORKER_DONE" > "$FAKE_STATE/reply-default.txt"
printf '\n# project-specific rule placeholder\n' >> .codex/hooks/worker_guard.sh
custom_sha="$( source "$LOADER"; sha256_stdin < .codex/hooks/worker_guard.sh )"
CODEX_APP_GUARD_REVIEWED_SHA256="0000000000000000000000000000000000000000000000000000000000000000 not-a-hash" g_call WORKER g3 > "$TMP/g3.log" 2>&1; rc=$?
[ "$rc" -eq 10 ] && [ "$(jq -r '.hook_gate.reason' "$(rec g3)")" = script_unreviewed ] || { cat "$TMP/g3.log"; cp "$TMP/worker_guard.keep" .codex/hooks/worker_guard.sh; fail "G3: 다른 지문을 등록했는데 고쳐 쓴 가드가 통과됨(rc=$rc)"; }
CODEX_APP_GUARD_REVIEWED_SHA256="$custom_sha" g_call WORKER g3 > "$TMP/g3.log" 2>&1; rc=$?
cp "$TMP/worker_guard.keep" .codex/hooks/worker_guard.sh
[ "$rc" -eq 0 ] && [ "$(turns)" -eq 1 ] && jq -e --arg h "$custom_sha" '.hook_gate.ok==true and (.required_hook.reviewed_sha256 | index($h) != null) and (.required_hook.reviewed_sha256 | length)==2' "$(rec g3)" >/dev/null \
  || { cat "$TMP/g3.log"; fail "G3: 사용자가 지문을 등록한 가드인데 실행되지 않음(rc=$rc, $(jq -c '.required_hook.reviewed_sha256' "$(rec g3)"))"; }
# 저장소가 배포하는 실제 가드의 지문은 게이트의 상수와 같다(가드를 고치고 상수를 안 고치면 새 설치의 편집 역할이 전부 멈춘다)
shipped_sha="$(grep -E '^CODEX_APP_REQUIRED_HOOK_SHA256=' .claude/skills/feature/scripts/codex-app-server.sh | cut -d'"' -f2)"
[ -n "$shipped_sha" ] && [ "$shipped_sha" = "$( source "$LOADER"; sha256_stdin < "$PROJECT_SRC/.codex/hooks/worker_guard.sh" )" ] \
  || fail "G3: 배포 가드(.codex/hooks/worker_guard.sh)의 sha256 이 codex-app-server.sh 의 CODEX_APP_REQUIRED_HOOK_SHA256($shipped_sha)과 다르다 — 가드를 고쳤으면 상수도 고친다"
# 저장소가 배포하는 실제 가드는 요구 세대를 선언한다(게이트의 상수와 가드 파일이 어긋나지 않는다)
grep -qx "$(grep -E '^CODEX_APP_REQUIRED_HOOK_CONTRACT=' .claude/skills/feature/scripts/codex-app-server.sh | cut -d'"' -f2)" "$PROJECT_SRC/.codex/hooks/worker_guard.sh" || fail "G3: 배포 가드(.codex/hooks/worker_guard.sh)가 게이트가 요구하는 계약 세대 줄을 선언하지 않는다"
# 설치된 codex 에 hooks/list 가 없다 — 확인할 수단이 없으면 편집 역할은 실행하지 않고, 읽기 전용 역할은 그대로 돈다
reset_case; rm -f "$PREFLIGHT_CACHE"
FAKE_SCHEMA_DROP=hooks/list g_call DESIGNER g3 > "$TMP/g3.log" 2>&1; rc=$?
[ "$rc" -eq 10 ] && [ "$(state_of g3)" = FAILED_BEFORE_SEND ] && [ "$(code_of g3)" = CODEX_APP_SERVER_HOOK_GATE_UNVERIFIABLE ] && [ "$(spawns)" -eq 0 ] || { cat "$TMP/g3.log"; fail "G3: hooks/list 없는 codex 에서 편집 역할이 멈추지 않음(rc=$rc, $(code_of g3), spawn $(spawns))"; }
FAKE_SCHEMA_DROP=hooks/list ro_call g3ro "$TMP/side/g3ro.json" > "$TMP/g3.log" 2>&1 || { cat "$TMP/g3.log"; fail "G3: hooks/list 가 없다는 이유로 읽기 전용 역할까지 막혔다"; }
rm -f "$PREFLIGHT_CACHE"
# 기록에 사양이 없다(사양을 만들지 못한 Shell) — 건너뛰지 않고 멈춘다
reset_case
( source "$LOADER"; codex_app_required_hook_json() { return 1; }; run_edit_role WORKER g3 smoke-g3 "$TMP/side/g3.log" prompt "" "$WORKER_SCHEMA_FILE" "$TMP/side/g3-result.json" ) > "$TMP/g3.log" 2>&1; rc=$?
[ "$rc" -eq 10 ] && [ "$(state_of g3)" = FAILED_BEFORE_SEND ] && [ "$(jq -r '.hook_gate.reason' "$(rec g3)")" = spec_missing ] && [ "$(spawns)" -eq 0 ] || { cat "$TMP/g3.log"; fail "G3: 사양 없는 기록이 게이트를 건너뛰었다(rc=$rc, spawn $(spawns))"; }
# 게이트 없는 런타임과 섞인 설치 — 실행 파일 검증(manifest·SHA-256·kind·ABI·세대)은 통과하지만 --runtime-info 의 hook_gate 가 다르거나 없다. 기록도 서버도 만들지 않는다
for variant in other:'.hook_gate = 2' missing:'del(.hook_gate)'; do
  reset_case; rt_stub "$(rt_info | jq -c "${variant#*:}")"
  g_call WORKER g3 > "$TMP/g3.log" 2>&1; g3rc=$?; g3rpc="$(grep -c '^rpc ' "$FAKE_LOG")"
  ro_call g3ro2 "$TMP/side/g3ro2.json" > "$TMP/g3b.log" 2>&1; rorc=$?
  rt_restore
  [ "$g3rc" -ne 0 ] || fail "G3(${variant%%:*}): 게이트 세대가 다른 런타임으로 편집 역할이 실행됨"
  expect_fail "G3(${variant%%:*})" "$TMP/g3.log" CODEX_APP_SERVER_HOOK_GATE_UNVERIFIABLE '혼합 설치'
  ! grep -q RUNTIME_ARTIFACT_INVALID "$TMP/g3.log" || fail "G3(${variant%%:*}): 훅 게이트 세대 불일치가 실행 파일 검증 실패로 보고됨"
  [ ! -f "$(rec g3)" ] && [ "$g3rpc" -eq 0 ] && [ "$rorc" -eq 0 ] || { cat "$TMP/g3b.log"; fail "G3(${variant%%:*}): 편집 기록·RPC 가 생겼거나 읽기 전용 역할까지 막혔다(edit rpc $g3rpc, ro rc=$rorc)"; }
done
# manifest 와 SHA-256 이 다른 실행 파일 — 역할과 무관하게 사전 검사에서 RUNTIME_ARTIFACT_INVALID(sha256)로 멈춘다. 훅 게이트 판정까지 가지 않는다
reset_case; jq '.binaries["feature-codex-app-server"].sha256 = ("0" * 64)' "$TMP/rt-manifest.keep" > "$RTBIN/runtime-manifest.json"
g_call WORKER g3 > "$TMP/g3.log" 2>&1; g3rc=$?
rt_restore
[ "$g3rc" -ne 0 ] || fail "G3: manifest 와 SHA-256 이 다른 런타임으로 편집 역할이 실행됨"
expect_fail G3 "$TMP/g3.log" 'ENV_ERROR: RUNTIME_ARTIFACT_INVALID' 'sha256:' 'install.sh'
! grep -q CODEX_APP_SERVER_HOOK_GATE_UNVERIFIABLE "$TMP/g3.log" && [ ! -f "$(rec g3)" ] && [ "$(grep -c '^rpc ' "$FAKE_LOG")" -eq 0 ] || { cat "$TMP/g3.log"; fail "G3: SHA-256 불일치가 훅 게이트로 보고됐거나 기록·RPC 가 생겼다"; }
pass "G3: thread 기준 미신뢰는 thread 뒤·turn 전에 중단, 스크립트 없음·옛 세대 가드·검토되지 않은 지문·hooks/list 없음·사양 없음은 서버 미기동(가드 스크립트 실행 0회), 등록한 지문의 가드는 통과, 게이트 없는 런타임은 호출 전 거부"

# ===== V1: 사전 검사 캐시는 설치된 App Server 실행 파일(SHA-256·ABI)에 묶인다 — JS 런타임 시절 캐시·다른 실행 파일의 캐시는 다시 만들고, 같으면 재사용한다(모델 0회) =====
reset_case
jq -n --arg b "$TMP/bin/codex" '{record_version:1, preflight_version:3, ok:true, codex_bin:$b, codex_version:"codex-cli 9.9.9-fake", node_version:"v22.0.0", opt_out_notifications:[],
  capabilities:{reconcile:true, token_usage:true, agents_policy_verify:true, hooks_list:true, compaction_notify:false}, agents_policy:null, checked_at:"2026-01-01T00:00:00+0000"}' > "$PREFLIGHT_CACHE"
cli preflight > "$TMP/v1.out" 2> "$TMP/v1.err" || { cat "$TMP/v1.err"; fail "V1: JS 시절 캐시 위의 preflight 실패"; }
real_sha="$(rt_sha)"
jq -e --arg s "$real_sha" '.preflight_version == 5 and .runtime_sha256 == $s and .runtime_abi == 1 and (has("node_version") | not)' "$PREFLIGHT_CACHE" >/dev/null \
  || fail "V1: JS 시절 캐시(preflight_version 3, node_version)가 다시 만들어지지 않음: $(cat "$PREFLIGHT_CACHE")"
jq '.smoke_mark = 1' "$PREFLIGHT_CACHE" > "$TMP/v1.cache" && cp "$TMP/v1.cache" "$PREFLIGHT_CACHE"
cli preflight > "$TMP/v1.out" 2> "$TMP/v1.err" || { cat "$TMP/v1.err"; fail "V1: 같은 실행 파일의 preflight 실패"; }
jq -e '.smoke_mark == 1' "$PREFLIGHT_CACHE" >/dev/null || fail "V1: 같은 실행 파일(SHA-256·ABI 일치)의 캐시가 재사용되지 않음"
rt_stub "$(rt_info)"; stub_sha="$(rt_sha)"
cli preflight > "$TMP/v1.out" 2> "$TMP/v1.err"; rc=$?
rt_restore
[ "$rc" -eq 0 ] && [ "$stub_sha" != "$real_sha" ] && jq -e --arg s "$stub_sha" '.runtime_sha256 == $s and (has("smoke_mark") | not)' "$PREFLIGHT_CACHE" >/dev/null \
  || { cat "$TMP/v1.err"; fail "V1: SHA-256 이 다른 실행 파일로 바뀌었는데 캐시가 다시 만들어지지 않음(rc=$rc): $(cat "$PREFLIGHT_CACHE")"; }
[ "$(turns)" -eq 0 ] && [ "$(execs)" -eq 0 ] || fail "V1: preflight 가 turn 이나 codex exec 를 만들었다"
pass "V1: 사전 검사 캐시 — JS 시절(node_version) 캐시와 다른 SHA-256 의 실행 파일 캐시는 다시 만들고, 같은 실행 파일이면 재사용(모델 0회)"

# ===== G4: linked worktree — codex 는 훅 정의를 원본 저장소의 hooks.json 으로 돌려준다(그 경로는 허용), 무관한 hooks.json 은 불일치다 =====
reset_case
git worktree add -q "$TMP/wt-g4" -b smoke-wt-g4 >/dev/null 2>&1 || fail "G4: git worktree 생성 실패"
WTG="$(cd "$TMP/wt-g4" && pwd)"
mkdir -p "$WTG/.claude/hooks" "$WTG/.agent-work" "$WTG/.codex/hooks" && cp .claude/hooks/core_rules.md "$WTG/.claude/hooks/" && cp .codex/hooks.json "$WTG/.codex/" && cp .codex/hooks/worker_guard.sh "$WTG/.codex/hooks/"
wt_call() { ( cd "$WTG" && FEATURE_PROJECT_ROOT="$WTG" && export FEATURE_PROJECT_ROOT && source "$LOADER" && run_edit_role WORKER "$1" "smoke-$1" "$TMP/side/$1.log" prompt "" "$ROOT/$WORKER_SCHEMA_FILE" "$TMP/side/$1-result.json" ); }
printf '%s' "$WORKER_DONE" > "$FAKE_STATE/reply-default.txt"
FAKE_HOOK_SOURCE="$ROOT/.codex/hooks.json" wt_call g4 > "$TMP/g4.log" 2>&1 || { cat "$TMP/g4.log"; fail "G4: 원본 저장소의 hooks.json 에서 온 신뢰된 훅인데 worktree 의 워커가 막혔다"; }
jq -e '.hook_gate.ok==true and (.required_hook.source_paths | length)==2' "$WTG/.agent-work/.session-g4.codex-turn.json" >/dev/null || fail "G4: worktree 의 사양에 원본 저장소 경로가 없음: $(jq -c '.required_hook' "$WTG/.agent-work/.session-g4.codex-turn.json")"
mkdir -p "$TMP/elsewhere/.codex" && cp .codex/hooks.json "$TMP/elsewhere/.codex/"
FAKE_HOOK_SOURCE="$TMP/elsewhere/.codex/hooks.json" wt_call g4b > "$TMP/g4.log" 2>&1; rc=$?
[ "$rc" -eq 10 ] && [ "$(jq -r '.hook_gate.reason' "$WTG/.agent-work/.session-g4b.codex-turn.json")" = source_mismatch ] || { cat "$TMP/g4.log"; fail "G4: 무관한 hooks.json 의 훅이 통과됨(rc=$rc)"; }
git worktree remove --force "$TMP/wt-g4" >/dev/null 2>&1; git branch -q -D smoke-wt-g4 >/dev/null 2>&1
pass "G4: linked worktree 는 원본 저장소의 hooks.json 을 출처로 허용, 무관한 경로는 source_mismatch"

# ===== G5: 단독 판정 명령(hooks) — thread·turn 없이 판정만 하고 종료 코드로 알린다 =====
reset_case
cli hooks > "$TMP/g5.out" 2>&1 || { cat "$TMP/g5.out"; fail "G5: 건강한 훅에서 hooks 명령이 실패"; }
grep -q '^판정: PASS' "$TMP/g5.out" && grep -q 'trustStatus=trusted' "$TMP/g5.out" || { cat "$TMP/g5.out"; fail "G5: PASS 출력 불일치"; }
FAKE_SCENARIO=hook_untrusted cli hooks > "$TMP/g5.out" 2>&1 && fail "G5: 미신뢰 훅인데 hooks 명령이 성공(exit 0)"
grep -q '^판정: FAIL CODEX_APP_SERVER_HOOK_GATE_NOT_ACTIVE \[untrusted\]' "$TMP/g5.out" || { cat "$TMP/g5.out"; fail "G5: FAIL 출력 불일치"; }
FAKE_SCENARIO=hook_missing cli hooks > "$TMP/g5.out" 2>&1 && fail "G5: 훅이 없는데 hooks 명령이 성공"
[ "$(turns)" -eq 0 ] && [ "$(grep -c '^rpc thread/' "$FAKE_LOG")" -eq 0 ] && [ "$(grep -c '^rpc hooks/list thread=- ' "$FAKE_LOG")" -eq 3 ] || fail "G5: 판정 명령이 thread·turn 을 만들었다"
pass "G5: hooks 명령은 hooks/list(cwd 기준)만 보내고 PASS/FAIL 을 종료 코드와 함께 출력"

# ===== G5b: 프로젝트 명령이 아직 CHANGE_ME 인 config.sh(설치 직후) — 조회 전용 단독 명령만 가드를 지난다 =====
reset_case
cp "$CFG" "$TMP/cfg-g5b.keep"
sed -i.bak 's|^TEST_CMD=.*|TEST_CMD="CHANGE_ME"|; s|^LINT_CMD=.*|LINT_CMD="CHANGE_ME"|' "$CFG"
cli hooks > "$TMP/g5b.out" 2>&1 || { cat "$TMP/g5b.out"; fail "G5b: TEST_CMD/LINT_CMD 가 CHANGE_ME 인 config 에서 hooks 명령이 막혔다"; }
grep -q '^판정: PASS' "$TMP/g5b.out" || { cat "$TMP/g5b.out"; fail "G5b: hooks 판정 출력 없음"; }
cli status > "$TMP/g5b.out" 2>&1 || { cat "$TMP/g5b.out"; fail "G5b: status 명령이 막혔다"; }
cli preflight > "$TMP/g5b.out" 2>&1 || { cat "$TMP/g5b.out"; fail "G5b: preflight 명령이 막혔다"; }
for verb in reconcile discard; do
  cli "$verb" g5b > "$TMP/g5b.out" 2>&1 && fail "G5b: 호출 기록을 바꾸는 $verb 가 CHANGE_ME config 에서 실행됐다"
  grep -q 'CHANGE_ME 항목을 먼저' "$TMP/g5b.out" || { cat "$TMP/g5b.out"; fail "G5b: $verb 가 가드가 아닌 다른 이유로 멈췄다"; }
done
# 표식을 환경으로 넘겨도(부모 pid 든 임의 값이든) 하위 루프·config.sh 를 source 하는 다른 프로세스는 예외를 얻지 못한다
for leaked in "$$" 1; do
  FEATURE_CONFIG_QUERY_ONLY_PID="$leaked" bash "$REVIEW_LOOP" > "$TMP/g5b.out" 2>&1 && fail "G5b: 환경의 표식($leaked)으로 리뷰 루프가 가드를 지났다"
  grep -q 'CHANGE_ME 항목을 먼저' "$TMP/g5b.out" || { cat "$TMP/g5b.out"; fail "G5b: 리뷰 루프가 가드가 아닌 다른 이유로 멈췄다(표식 $leaked)"; }
  FEATURE_CONFIG_QUERY_ONLY_PID="$leaked" bash -c 'source "$1"' _ "$LOADER" > "$TMP/g5b.out" 2>&1 && fail "G5b: 환경의 표식($leaked)으로 config.sh source 가 가드를 지났다"
done
# 표식을 자기 pid 로 심어도(BASH_ENV — bash 가 스크립트를 시작할 때 읽는 파일) 실행 중인 스크립트가 조회 명령이 아니면 예외를 얻지 못한다
printf 'FEATURE_CONFIG_QUERY_ONLY_PID=$$\n' > "$TMP/g5b-bashenv.sh"
BASH_ENV="$TMP/g5b-bashenv.sh" bash -c '[ "$FEATURE_CONFIG_QUERY_ONLY_PID" = "$$" ]' || fail "G5b: BASH_ENV 사례가 표식을 심지 못했다(사례가 아무것도 검증하지 않는다)"
for target in "$REVIEW_LOOP" ".claude/skills/feature/scripts/consensus-loop.sh" ".claude/skills/feature/scripts/feature-run.sh"; do
  BASH_ENV="$TMP/g5b-bashenv.sh" bash "$target" > "$TMP/g5b.out" 2>&1 && fail "G5b: BASH_ENV 로 심은 표식으로 $target 가 가드를 지났다"
  grep -q 'CHANGE_ME 항목을 먼저' "$TMP/g5b.out" || { cat "$TMP/g5b.out"; fail "G5b: $target 가 가드가 아닌 다른 이유로 멈췄다(BASH_ENV)"; }
done
BASH_ENV="$TMP/g5b-bashenv.sh" bash -c 'source "$1"' _ "$LOADER" > "$TMP/g5b.out" 2>&1 && fail "G5b: BASH_ENV 로 심은 표식으로 config.sh source 가 가드를 지났다"
for verb in reconcile discard; do
  BASH_ENV="$TMP/g5b-bashenv.sh" bash "$ROOT/.claude/skills/feature/scripts/codex-app-server.sh" "$verb" g5b > "$TMP/g5b.out" 2>&1 && fail "G5b: BASH_ENV 로 심은 표식으로 $verb 가 실행됐다"
  grep -q 'CHANGE_ME 항목을 먼저' "$TMP/g5b.out" || { cat "$TMP/g5b.out"; fail "G5b: $verb 가 가드가 아닌 다른 이유로 멈췄다(BASH_ENV)"; }
done
# 조회 명령은 절대 경로·심볼릭 링크·하위 디렉터리에서의 상대 경로로 불러도 예외를 얻는다(실행 경로를 절대 경로로 고정한 뒤 판정한다)
ln -s "$ROOT/.claude/skills/feature/scripts/codex-app-server.sh" "$TMP/g5b-link" || fail "G5b: 심볼릭 링크 생성 실패"
bash "$ROOT/.claude/skills/feature/scripts/codex-app-server.sh" hooks > "$TMP/g5b.out" 2>&1 && grep -q '^판정: PASS' "$TMP/g5b.out" || { cat "$TMP/g5b.out"; fail "G5b: 절대 경로 hooks 가 막혔다"; }
bash "$TMP/g5b-link" hooks > "$TMP/g5b.out" 2>&1 && grep -q '^판정: PASS' "$TMP/g5b.out" || { cat "$TMP/g5b.out"; fail "G5b: 심볼릭 링크 hooks 가 막혔다"; }
( cd src && bash ../.claude/skills/feature/scripts/codex-app-server.sh hooks ) > "$TMP/g5b.out" 2>&1 && grep -q '^판정: PASS' "$TMP/g5b.out" || { cat "$TMP/g5b.out"; fail "G5b: 하위 디렉터리의 상대 경로 hooks 가 막혔다"; }
# 모델 자리의 CHANGE_ME 는 조회 명령에서도 거부한다(예외는 프로젝트 명령 두 값뿐이다)
cp "$TMP/cfg-g5b.keep" "$CFG"
sed -i.bak 's|^WORKER_MODEL=.*|WORKER_MODEL="CHANGE_ME"|' "$CFG"
cli hooks > "$TMP/g5b.out" 2>&1 && fail "G5b: WORKER_MODEL 이 CHANGE_ME 인데 hooks 명령이 실행됐다"
grep -q 'CHANGE_ME 항목을 먼저' "$TMP/g5b.out" || { cat "$TMP/g5b.out"; fail "G5b: 모델 CHANGE_ME 가 가드가 아닌 다른 이유로 멈췄다"; }
cp "$TMP/cfg-g5b.keep" "$CFG"
[ "$(turns)" -eq 0 ] && [ "$(grep -c '^rpc thread/' "$FAKE_LOG")" -eq 0 ] || fail "G5b: 조회 명령이 thread·turn 을 만들었다"
pass "G5b: TEST_CMD/LINT_CMD 가 CHANGE_ME 여도 status·preflight·hooks 는 실행, reconcile·discard·하위 루프·모델 CHANGE_ME 는 종전대로 거부(환경·BASH_ENV 로 심은 표식 무효 — 실행 스크립트가 조회 명령일 때만)"

# ===== G6: 리뷰 루프·합의 루프 — 훅이 신뢰되지 않으면 Codex 수정자·디자이너는 0회 실행되고 다음 리뷰어·검증자로 넘어가지 않는다 =====
review_fixture
FAKE_SCENARIO=hook_untrusted bash "$REVIEW_LOOP" > "$TMP/g6.log" 2>&1; rc=$?
[ "$rc" -ne 0 ] && grep -q 'CODEX_APP_SERVER_HOOK_GATE_NOT_ACTIVE' "$TMP/g6.log" && [ "$(turns)" -eq 1 ] && ! grep -q 'fixed' src/u01.txt \
  || { tail -30 "$TMP/g6.log"; fail "G6: 미신뢰 훅에서 수정자가 실행됐거나 리뷰어 Round 2 로 넘어갔다(rc=$rc, turn $(turns))"; }
[ "$(state_of fixer-a01)" = FAILED_BEFORE_SEND ] && [ ! -f .agent-work/.session-fixer-a01.codex.json ] && [ "$(jq -r .next_step .agent-work/review-impl.json)" != APPROVE ] || fail "G6: 수정자 기록·세션·체크포인트 불일치($(state_of fixer-a01), $(jq -r .next_step .agent-work/review-impl.json))"
bash "$REVIEW_LOOP" > "$TMP/g6.log" 2>&1; rc=$?
[ "$rc" -eq 0 ] && [ "$(turns)" -eq 3 ] && jq -e '.next_step=="APPROVE" and .round==2' .agent-work/review-impl.json >/dev/null || { tail -30 "$TMP/g6.log"; fail "G6: 훅이 신뢰된 뒤의 재실행이 수정자 → 리뷰어 Round 2 로 끝나지 않음(rc=$rc, turn $(turns))"; }
git checkout -q -- src/u01.txt
reset_case; contract_seed
sed -i.bak 's/^VALIDATOR_PROFILE=.*/VALIDATOR_PROFILE="none"/' "$CFG" && rm -f "$CFG.bak"
rm -f .agent-work/consensus-design.json .agent-work/reviews/validator-design-*
printf '{"schema_version":%s,"verdict":"BLOCK","blocking_issues":[{"id":"B-01","action":"REVISE_DOC","category":"REQUIREMENT_MISSING","change_relation":"INTRODUCED_BY_FEATURE","evidence_type":"DIRECT_MISMATCH","basis_refs":["contract:REQ-001"],"conflict_refs":["contract:DES-001"],"code_refs":[],"reachable_scenario":"","impact":"x","why_blocks_now":"y","minimum_contract_needed":"z","user_question":"","options":[],"origin":"ROUND_1","previous_issue_id":"","revision_ref":""}]}\n' "$VALIDATOR_CONTRACT" > "$FAKE_STATE/reply-1.txt"
printf '%s\n' "$DESIGNER_EDIT" > "$FAKE_STATE/edit-2.sh"
FAKE_SCENARIO=hook_untrusted bash .claude/skills/feature/scripts/consensus-loop.sh design > "$TMP/g6.log" 2>&1; rc=$?
[ "$rc" -ne 0 ] && grep -q 'CODEX_APP_SERVER_HOOK_GATE_NOT_ACTIVE' "$TMP/g6.log" && [ "$(turns)" -eq 1 ] && ! grep -q 'revised by designer' .agent-work/reviews/designer-candidate-design-round-01.toon \
  && cmp -s .agent-work/feature-contract.json "$TMP/seed/feature-contract.json" \
  || { tail -30 "$TMP/g6.log"; fail "G6: 미신뢰 훅에서 디자이너가 실행됐거나 검증자가 다시 불렸다(rc=$rc, turn $(turns))"; }
[ "$(state_of designer-design)" = FAILED_BEFORE_SEND ] && [ ! -f .agent-work/.session-designer-design.codex.json ] || fail "G6: 디자이너 기록·세션 불일치($(state_of designer-design))"
cp "$TMP/g-config.keep" "$CFG"
contract_seed
rm -f .agent-work/consensus-design.json
pass "G6: 미신뢰 훅 → Codex 수정자·디자이너 0회(FAILED_BEFORE_SEND), 리뷰어 Round 2·검증자 재호출 없음, 신뢰된 뒤 재실행은 정상 진행"

# ===== G7: turn 이 가드 스크립트·훅 정의를 바꾸면 그 결과를 쓰지 않고, 다음 리뷰어 전달·세션 확정도 막는다(사후 탐지) =====
cp .codex/hooks/worker_guard.sh "$TMP/worker_guard.keep"; cp .codex/hooks.json "$TMP/hooks.json.keep"
for target in .codex/hooks/worker_guard.sh .codex/hooks.json; do
  reset_case; printf '%s' "$WORKER_DONE" > "$FAKE_STATE/reply-default.txt"
  FAKE_APP_EDIT_CMD="echo ' ' >> $target" edit_call WORKER g7 "$TMP/side/g7.log" "$WORKER_SCHEMA_FILE" "$TMP/side/g7-result.json" > "$TMP/g7.log" 2>&1; rc=$?
  cp "$TMP/worker_guard.keep" .codex/hooks/worker_guard.sh; cp "$TMP/hooks.json.keep" .codex/hooks.json
  [ "$rc" -eq 20 ] && [ "$(state_of g7)" = REJECTED ] && [ "$(code_of g7)" = CODEX_APP_SERVER_HOOK_FILES_CHANGED ] && [ ! -f "$TMP/side/g7-result.json" ] \
    || { cat "$TMP/g7.log"; fail "G7($target): turn 이 가드 파일을 바꿨는데 결과가 쓰였다(rc=$rc, $(state_of g7) $(code_of g7))"; }
  # 훅 정의는 작업 루트 표기와 원본 저장소(물리 경로) 표기로 두 번 잡힐 수 있다 — 바뀐 것이 그 파일뿐인지만 본다
  jq -e --arg t "/$target" '(.hook_files.changed | length) >= 1 and all(.hook_files.changed[]; endswith($t))' "$(rec g7)" >/dev/null || fail "G7($target): 바뀐 파일 기록 불일치: $(jq -c '.hook_files.changed' "$(rec g7)")"
  ( source "$LOADER"; codex_app_stop_if_uncertain g7 "smoke" ) > "$TMP/g7.log" 2>&1 && fail "G7($target): 가드가 바뀐 호출인데 다음 단계로 가는 판정이 통과됨"
  expect_fail "G7($target)" "$TMP/g7.log" CODEX_APP_SERVER_HOOK_FILES_CHANGED "discard g7"
  accept WORKER g7 > "$TMP/g7.log" 2>&1 && fail "G7($target): 가드가 바뀐 호출의 세션 수용이 성공했다"
  expect_fail "G7($target)" "$TMP/g7.log" CODEX_APP_SERVER_HOOK_FILES_CHANGED
  [ ! -f .agent-work/.session-g7.codex.json ] || fail "G7($target): 거부된 수용이 원장을 확정했다"
  # 같은 key 의 재실행(워커는 루프의 중단 판정을 거치지 않는다): 가드를 되돌려 놓았어도 새 turn 을 보내지 않고 기록도 보관하지 않는다
  cp "$(rec g7)" "$TMP/g7-record.keep"; g7_turns="$(turns)"
  edit_call WORKER g7 "$TMP/side/g7.log" "$WORKER_SCHEMA_FILE" "$TMP/side/g7-result.json" > "$TMP/g7.log" 2>&1 && fail "G7($target): 가드가 바뀐 호출 위에서 재실행이 진행됨"
  expect_fail "G7($target)" "$TMP/g7.log" CODEX_APP_SERVER_HOOK_FILES_CHANGED "discard g7"
  [ "$(turns)" -eq "$g7_turns" ] && cmp -s "$(rec g7)" "$TMP/g7-record.keep" && [ ! -d .agent-work/codex-app-server/g7 ] || fail "G7($target): 재실행이 turn 을 보냈거나 기록을 바꿨다(turn $(turns))"
  # 사용자가 확인하고 discard 한 뒤에만 새 turn
  cli discard g7 > "$TMP/g7.log" 2>&1 || { cat "$TMP/g7.log"; fail "G7($target): discard 실패"; }
  edit_call WORKER g7 "$TMP/side/g7.log" "$WORKER_SCHEMA_FILE" "$TMP/side/g7-result.json" > "$TMP/g7.log" 2>&1 || { cat "$TMP/g7.log"; fail "G7($target): discard 뒤 재실행 실패"; }
  [ "$(turns)" -eq $((g7_turns + 1)) ] || fail "G7($target): discard 뒤 새 turn 이 1회가 아님"
done
# 가드 파일을 건드리지 않은 turn 은 기록에 '바뀐 파일 없음'만 남고 그대로 수용된다
reset_case; printf '%s' "$WORKER_DONE" > "$FAKE_STATE/reply-default.txt"
edit_call WORKER g7 "$TMP/side/g7.log" "$WORKER_SCHEMA_FILE" "$TMP/side/g7-result.json" > "$TMP/g7.log" 2>&1 && accept WORKER g7 || { cat "$TMP/g7.log"; fail "G7: 가드를 건드리지 않은 호출이 막힘"; }
jq -e '.hook_files.changed == [] and (.hook_files.before | length) >= 2' "$(rec g7)" >/dev/null || fail "G7: 호출 전후 지문 기록 없음: $(jq -c '.hook_files' "$(rec g7)")"
# 리뷰 루프: Codex 수정자가 범위 안 변경과 함께 가드를 바꿨다 — 리뷰어 Round 2 로 넘기지 않는다(재실행도 모델 0회)
sed -i.bak 's/^FIXER_CLI=.*/FIXER_CLI="codex"/; s/^FIXER_MODEL=.*/FIXER_MODEL="gpt-6-sol"/' "$CFG" && rm -f "$CFG.bak"
review_fixture
printf '%s\n' "echo ' ' >> .codex/hooks/worker_guard.sh" >> "$FAKE_STATE/edit-2.sh"
bash "$REVIEW_LOOP" > "$TMP/g7.log" 2>&1; rc=$?
[ "$rc" -eq 1 ] && grep -q 'CODEX_APP_SERVER_HOOK_FILES_CHANGED' "$TMP/g7.log" && grep -q 'fixed' src/u01.txt && [ "$(turns)" -eq 2 ] && [ "$(jq -r .next_step .agent-work/review-impl.json)" = FIXER_PENDING ] \
  || { tail -30 "$TMP/g7.log"; fail "G7: 가드를 바꾼 수정자의 변경이 리뷰어에게 넘어갔다(rc=$rc, turn $(turns), $(jq -r .next_step .agent-work/review-impl.json))"; }
! grep -q 'FORWARD_TO_REVIEWER' .agent-work/cli-anomalies.jsonl 2>/dev/null && [ ! -f .agent-work/.session-fixer-a01.codex.json ] || fail "G7: 리뷰어 전달 기록 또는 수정자 세션 확정이 생김"
cp "$TMP/worker_guard.keep" .codex/hooks/worker_guard.sh
g7_spawns="$(spawns)"
bash "$REVIEW_LOOP" > "$TMP/g7.log" 2>&1; rc=$?
[ "$rc" -eq 1 ] && grep -q 'CODEX_APP_SERVER_HOOK_FILES_CHANGED' "$TMP/g7.log" && [ "$(turns)" -eq 2 ] && [ "$(spawns)" -eq "$g7_spawns" ] || { tail -30 "$TMP/g7.log"; fail "G7: 가드를 되돌린 것만으로 재실행이 진행됨(rc=$rc, turn $(turns))"; }
cp "$TMP/g-config.keep" "$CFG"
git checkout -q -- src/u01.txt
pass "G7: turn 전후 가드·훅 정의 지문 대조 — 바뀌면 REJECTED(CODEX_APP_SERVER_HOOK_FILES_CHANGED), 세션 수용 거부, 리뷰 루프는 리뷰어 0회·FIXER_PENDING 유지(재실행도 모델 0회)"

# ===== 종합: 이 스모크 전체에서 codex exec 는 한 번도 불리지 않았다(각 사례가 초기화하므로 사례별로 이미 확인) =====
rm -rf "$TMP"
echo "[SMOKE DONE] Codex App Server backend 게이트 스모크 통과"
