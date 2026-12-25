#!/usr/bin/env bash
# =============================================================
# 스모크: 결정론적 검증 게이트 — 위험도별 추가 검증(RISK_VERIFY_CMD)
# 실제 LLM 호출 없음 (공용 mock CLI: 역할은 스키마로 판별, 모델→CLI 매핑 무관), 임시 fixture 프로젝트
# 파일 경로: tests/smoke-risk-verify.sh
# 사용법: bash tests/smoke-risk-verify.sh   (어디서든 실행 가능)
#
# 공용 준비(fixture 프로젝트·mock·도우미): tests/verification-gates-fixture.sh
# 위험도별 추가 검증:
#   R2. LOW → 추가 검사 없이 통과 / R3. HIGH → 프로젝트가 정한 추가 검사 실행 / R4. 위반이 남으면 TEST_CMD·DONE 차단, 재실행도 모델 0회(무한 재시도 없음)
#   R5. 위반 → 기존 worker-fix → 리뷰어 재승인 → 재검증 → DONE / R6. UNKNOWN·결과 없음·needs_human 은 LOW 로 간주하지 않는다
#   R7. 실행 오류는 위반과 다르다(워커 0회) / R8. 검증이 소스·index 를 바꾸면 차단, 바뀐 코드는 재리뷰를 지난다(index 는 되돌리기 전 재실행 차단) / R9. 코드가 바뀌어 재승인되면 검증도 다시 한다
#   R10. checks 에 FAIL 이 있는데 exit 0 → 통과도 코드 위반도 아닌 결과 계약 오류(RESULT_INCONSISTENT), checks·reasons 형식 오류 → RESULT_INVALID
#   R11. 같은 초에 verify 가 두 번 돌아도 최종 테스트 로그 경로가 겹치지 않는다(append-only 기록이 가리키는 앞선 로그 보존)
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/verification-gates-fixture.sh"

# ===================== 위험도별 추가 검증 =====================
# 미설정 기준 호출 수 — R2·R3 이 추가 검증만으로 LLM 호출이 늘지 않는지 이 값과 비교한다
reset_tree
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(seq_all)" = "$BASE_SEQ" ] || fail "R0: 미설정 기준 실행이 종전 흐름이 아님(exit $rc, $(status)/$(reason)): $(seq_all)"
LLM_BASE="$(llm)"

# ===== R2: LOW → 추가 검사 없음 =====
reset_tree; set_cfg RISK_VERIFY_CMD "tools/risk.sh"; rmode low
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "R2: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "worker:01|test-01|worker:02|test-02|reviewer|risk|full-test|full-lint" ] || fail "R2: 호출 순서 불일치(리뷰 승인 뒤·TEST_CMD 앞이어야 한다): $(seq_all)"
[ "$(calls risk-extra)" -eq 0 ] || fail "R2: LOW 변경에 추가 검사가 실행됨"
[ "$(rrec .status)" = PASS ] && [ "$(rrec .risk_level)" = LOW ] && [ "$(rrec '.checks|length')" -eq 0 ] || fail "R2: 기록 불일치: $(cat .agent-work/risk-verify/last.json)"
[ "$(paste -sd, "$MOCK_STATE/risk-changed")" = "src/a.txt,src/b.txt" ] || fail "R2: RISK_VERIFY_CHANGED_FILES 가 피처 변경 파일 목록이 아님"
[ "$(llm)" -eq "$LLM_BASE" ] || fail "R2: 위험도 검증 통과에 LLM 호출이 늘어남: $(llm) (기준 $LLM_BASE)"
LLM_RISK_LOW="$(llm)"
pass "R2: LOW — 리뷰 승인 뒤·TEST_CMD 앞에서 1회, 추가 검사 없음, LLM 호출 수 불변"

# ===== R3: HIGH → 프로젝트가 정한 추가 검사 실행 =====
reset_tree; set_cfg RISK_VERIFY_CMD "tools/risk.sh"; rmode auto
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(seq_all)" = "worker:01|test-01|worker:02|test-02|reviewer|risk|risk-extra|full-test|full-lint" ] || fail "R3: 호출 순서 불일치(exit $rc): $(seq_all)"
jq -e '.status=="PASS" and .risk_level=="HIGH" and .checks==[{"name":"authz-bypass","status":"PASS"}] and .result_valid==true' .agent-work/risk-verify/last.json >/dev/null \
  || fail "R3: 위험도·실행한 검증이 기록되지 않음: $(cat .agent-work/risk-verify/last.json)"
[ "$(llm)" -eq "$LLM_BASE" ] || fail "R3: 위험도가 높다는 이유만으로 LLM 호출이 늘어남: $(llm)"
pass "R3: HIGH — 프로젝트 명령이 추가 검사를 실행, 위험도·검증 결과 기록, 추가 LLM 호출 없음"

# ===== R4: 위반이 남으면 TEST_CMD·DONE 차단 / 재실행도 모델 0회 =====
reset_tree; set_cfg RISK_VERIFY_CMD "tools/risk.sh"; rmode auto; flag worker-risky; flag riskfix-noop
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = RISK_VERIFY_RETRIES_EXHAUSTED ] || fail "R4: RISK_VERIFY_RETRIES_EXHAUSTED 기대(exit $rc, $(reason))"
[ "$(seq_all)" = "worker:01|test-01|worker:02|test-02|reviewer|risk|risk-fix|risk" ] || fail "R4: 호출 순서 불일치: $(seq_all)"
[ "$(calls full-test)" -eq 0 ] && [ "$(status)" != DONE ] || fail "R4: 위험도 검증 실패 상태에서 TEST_CMD·DONE 으로 감"
[ "$(rrec .status)" = VIOLATION ] && [ "$(rrec .risk_level)" = HIGH ] || fail "R4: 위반 기록에 위험도가 없음"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = RISK_VERIFY_RETRIES_EXHAUSTED ] && [ "$(seq_all)" = "risk" ] || fail "R4: 재실행이 검증 1회·모델 0회가 아님(exit $rc, $(reason)): $(seq_all)"
pass "R4: 위반이 남으면 TEST_CMD·DONE 차단 — 기존 한도(MAX_TEST_RETRIES) 공유, 재실행은 검증 1회·모델 0회(무한 재시도·추가 에이전트 없음)"

# ===== R5: 위반 → 기존 worker-fix → 리뷰어 재승인 → 재검증 → DONE =====
reset_tree; set_cfg RISK_VERIFY_CMD "tools/risk.sh"; rmode auto; flag worker-risky
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "R5: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "worker:01|test-01|worker:02|test-02|reviewer|risk|risk-fix|reviewer|risk|risk-extra|full-test|full-lint" ] || fail "R5: 수정 → 재승인 → 재검증 순서가 아님: $(seq_all)"
[ "$(calls fixer)" -eq 0 ] || fail "R5: 새 수정 경로(수정자)가 쓰임"
# 이 fixture 의 검증 출력에는 실패 위치 줄(error·fail·fatal 또는 파일:줄)이 없어 요약 대신 원본 절이 실린다 — 원본 경로는 늘 함께
grep -qF 'Raw verification output: .agent-work/risk-verify/check-0001.log' .agent-work/risk-verify/check-0001.diag.log && [ -f .agent-work/risk-verify/check-0001.log.digest.json ] \
  && grep -qF -- '----- raw output (.agent-work/risk-verify/check-0001.log) -----' .agent-work/risk-verify/check-0001.diag.log \
  && grep -q '^\[authz-bypass\]' .agent-work/risk-verify/check-0001.diag.log || fail "R5: 수정 턴 진단 묶음에 원본 경로·출력 절(실패 위치 없는 요약 → 원본)이 없음"
[ "$(jq -sr '[.[].status] | join(",")' .agent-work/risk-verify/history.jsonl)" = "VIOLATION,PASS" ] || fail "R5: 검증 기록이 VIOLATION → PASS 가 아님"
[ "$(cat .agent-work/approved.fingerprint)" = "$(cat .agent-work/reviews/impl-attempt-02/approved.fingerprint)" ] || fail "R5: 최종 승인 지문이 수정 뒤 재승인(attempt 02)의 것이 아님"
grep -q 'RISKY' src/a.txt && fail "R5: DONE 인데 위반 코드가 남아 있음"
LLM_RISK_FIX="$(llm)"
pass "R5: 위반 — 기존 worker-fix 1회 → 리뷰어 재승인(승인 없이 수정된 코드가 통과하지 않음) → 재검증 → TEST → DONE"

# ===== R6: 판정 불명확은 LOW 가 아니다 =====
for m in unknown human; do
  reset_tree; set_cfg RISK_VERIFY_CMD "tools/risk.sh"; rmode "$m"
  rc="$(run_runner)"
  [ "$rc" -eq 2 ] && [ "$(reason)" = RISK_VERIFY_NEEDS_USER ] || fail "R6($m): RISK_VERIFY_NEEDS_USER 기대(exit $rc, $(reason))"
  [ "$(calls full-test)" -eq 0 ] && [ "$(calls risk-fix)" -eq 0 ] && [ "$(status)" != DONE ] || fail "R6($m): 사용자 판단 없이 진행되거나 자동 수정이 호출됨: $(seq_all)"
done
[ "$(rrec .kind)" = HUMAN_REVIEW_REQUIRED ] && [ "$(rrec .risk_level)" = CRITICAL ] || fail "R6: needs_human 기록 불일치"
reset_tree; set_cfg RISK_VERIFY_CMD "tools/risk.sh"; rmode noresult
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = RISK_VERIFY_ERROR ] && [ "$(rrec .kind)" = RESULT_INVALID ] || fail "R6: 결과 없는 exit 0 이 RISK_VERIFY_ERROR/RESULT_INVALID 가 아님(exit $rc, $(reason), $(rrec .kind))"
[ "$(rrec .risk_level)" = UNKNOWN ] && [ "$(calls full-test)" -eq 0 ] || fail "R6: 결과가 없는데 위험도를 UNKNOWN 이 아닌 값으로 기록했거나 TEST_CMD 로 감"
pass "R6: 위험도 UNKNOWN·needs_human·결과 없음 — LOW 로 간주하지 않고 사용자에게(자동 수정·TEST_CMD 없음)"

# ===== R7: 실행 오류는 위반과 다르다 =====
reset_tree; set_cfg RISK_VERIFY_CMD "tools/risk.sh"; rmode error
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = RISK_VERIFY_ERROR ] && [ "$(rrec .kind)" = UNEXPECTED_EXIT ] || fail "R7: RISK_VERIFY_ERROR/UNEXPECTED_EXIT 기대(exit $rc, $(reason))"
[ "$(calls risk-fix)" -eq 0 ] && [ "$(calls full-test)" -eq 0 ] || fail "R7: 실행 오류에 워커 수정·TEST_CMD 가 호출됨"
jq -e '.test_retries==0' .agent-work/run-state.json >/dev/null || fail "R7: 실행 오류가 수정 한도를 소모함"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(seq_all)" = "risk" ] || fail "R7: 재실행이 검증 1회·모델 0회가 아님: $(seq_all)"
pass "R7: 실행 오류 — 코드 위반으로 처리하지 않는다(워커 0회, 한도 미소모), 재실행도 모델 0회"

# ===== R8: 검증이 소스·index 를 바꾸면 차단 =====
reset_tree; set_cfg RISK_VERIFY_CMD "tools/risk.sh"; rmode mutate
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = RISK_VERIFY_ERROR ] && [ "$(rrec .kind)" = WORKTREE_MODIFIED ] || fail "R8: WORKTREE_MODIFIED 기대(exit $rc, $(reason), $(rrec .kind))"
grep -q 'written by risk tool' src/a.txt && [ "$(calls full-test)" -eq 0 ] || fail "R8: 변경이 원복됐거나 TEST_CMD 로 감"
rmode low
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(seq_all)" = "reviewer|risk|full-test|full-lint" ] || fail "R8: 검증이 바꾼 코드가 재리뷰 없이 통과함(exit $rc): $(seq_all)"
reset_tree; set_cfg RISK_VERIFY_CMD "tools/risk.sh"; rmode index
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = RISK_VERIFY_ERROR ] && [ "$(rrec .kind)" = INDEX_MODIFIED ] || fail "R8: INDEX_MODIFIED 기대(exit $rc, $(reason), $(rrec .kind))"
# 검증 명령을 고쳐도 바뀐 index 가 그대로면 재실행이 통과하지 못한다(검증 명령·리뷰어·TEST_CMD 0회)
rmode low
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = RISK_VERIFY_ERROR ] && [ -z "$(seq_all)" ] || fail "R8: index 를 되돌리지 않은 재실행이 검증·모델 0회로 멈추지 않음(exit $rc, $(reason)): $(seq_all)"
[ "$(git diff --cached --name-only)" = "src/a.txt" ] && [ "$(rrec .kind)" = INDEX_MODIFIED ] && [ "$(status)" != DONE ] || fail "R8: index 를 자동 복구했거나 위반 기록을 덮어씀"
git reset -q   # 사용자가 index 를 검증 전 상태로 되돌림
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(seq_all)" = "risk|full-test|full-lint" ] || fail "R8: index 를 되돌린 뒤 재실행이 검증부터가 아님(exit $rc, $(reason)): $(seq_all)"
[ "$(jq -sr '[.[].status] | join(",")' .agent-work/risk-verify/history.jsonl)" = "ERROR,PASS" ] || fail "R8: 차단된 재실행이 검증 기록을 남김"
pass "R8: 검증이 소스·index 를 바꾸면 읽기 전용 위반으로 차단 — 남은 코드 변경은 재리뷰를 지나야 하고, index 는 되돌리기 전 재실행이 통과하지 못한다"

# ===== R9: 코드가 바뀌어 재승인되면 검증도 다시 =====
reset_tree; set_cfg RISK_VERIFY_CMD "tools/risk.sh"; rmode low; flag fail-full-test
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(seq_all)" = "worker:01|test-01|worker:02|test-02|reviewer|risk|full-test|verify-fix|reviewer|risk|full-test|full-lint" ] || fail "R9: 수정 뒤 재검증이 없음(exit $rc): $(seq_all)"
[ "$(jq -sr '[.[].tree_before] | unique | length' .agent-work/risk-verify/history.jsonl)" -eq 2 ] || fail "R9: 두 검증이 서로 다른 코드에 대한 것이 아님"
pass "R9: 승인 뒤 코드가 바뀌면 이전 검증 PASS 를 재사용하지 않는다 — 재승인 뒤 검증부터 다시"

# ===== R10: 종료 코드와 개별 검증 결과의 모순·형식 오류는 통과가 아니다 =====
reset_tree; set_cfg RISK_VERIFY_CMD "tools/risk.sh"; rmode fail-exit0
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = RISK_VERIFY_ERROR ] && [ "$(rrec .kind)" = RESULT_INCONSISTENT ] || fail "R10: checks FAIL + exit 0 이 RISK_VERIFY_ERROR/RESULT_INCONSISTENT 가 아님(exit $rc, $(status)/$(reason), $(rrec .kind))"
[ "$(calls full-test)" -eq 0 ] && [ "$(calls risk-fix)" -eq 0 ] && [ "$(status)" != DONE ] || fail "R10: 실패한 검증이 있는 결과가 통과했거나 코드 위반(워커 수정)으로 처리됨: $(seq_all)"
jq -e '.status=="ERROR" and .exit_code==0 and .risk_level=="HIGH" and .result_valid==true and .checks==[{"name":"authz-bypass","status":"FAIL"}]' .agent-work/risk-verify/last.json >/dev/null \
  || fail "R10: 모순된 결과의 기록 불일치: $(cat .agent-work/risk-verify/last.json)"
jq -e '.test_retries==0' .agent-work/run-state.json >/dev/null || fail "R10: 결과 계약 오류가 수정 한도를 소모함"
jq -r '.detail' .agent-work/run-state.json | grep -q 'authz-bypass' || fail "R10: 중단 사유에 실패한 검증 이름이 없음"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = RISK_VERIFY_ERROR ] && [ "$(seq_all)" = "risk" ] || fail "R10: 재실행이 검증 1회·모델 0회가 아님(exit $rc): $(seq_all)"
for m in bad-status bad-check bad-reason; do
  reset_tree; set_cfg RISK_VERIFY_CMD "tools/risk.sh"; rmode "$m"
  rc="$(run_runner)"
  [ "$rc" -eq 2 ] && [ "$(reason)" = RISK_VERIFY_ERROR ] && [ "$(rrec .kind)" = RESULT_INVALID ] || fail "R10($m): 형식이 틀린 결과가 RESULT_INVALID 가 아님(exit $rc, $(status)/$(reason), $(rrec .kind))"
  [ "$(rrec .risk_level)" = UNKNOWN ] && [ "$(calls full-test)" -eq 0 ] && [ "$(calls risk-fix)" -eq 0 ] || fail "R10($m): 형식이 틀린 결과의 위험도를 받아들였거나 진행함"
done
pass "R10: checks 에 FAIL 이 있는데 exit 0 → RESULT_INCONSISTENT(통과·코드 위반 아님, 워커 0회, 한도 미소모) / checks·reasons 형식 오류 → RESULT_INVALID"

# ===== R11: 같은 초에 verify 가 두 번 돌아도 로그 경로가 겹치지 않는다 =====
# 초 단위 타임스탬프가 항상 같은 값이 되게 date 를 감싼다(그 형식만 고정, 나머지는 실제 date).
mkdir -p "$TMP/datebin"
printf '%s\n' '#!/usr/bin/env bash' 'for a in "$@"; do [ "$a" != "+%Y%m%d-%H%M%S" ] || { echo 20260101-000000; exit 0; }; done' 'exec /bin/date "$@"' > "$TMP/datebin/date"
chmod +x "$TMP/datebin/date"
reset_tree; flag fail-full-test
: > "$MOCK_LOG"; PATH="$TMP/datebin:$PATH" bash "$RUN" > "$TMP/run.log" 2>&1; rc=$?
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "R11: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "worker:01|test-01|worker:02|test-02|reviewer|full-test|verify-fix|reviewer|full-test|full-lint" ] || fail "R11: 호출 순서 불일치: $(seq_all)"
VH=.agent-work/reviews/verify.history.jsonl
[ "$(jq -sr '[.[].status] | join(",")' "$VH")" = "FAIL,PASS" ] && [ "$(jq -sr '[.[].log] | unique | length' "$VH")" -eq 2 ] || fail "R11: 두 verify 실행의 로그 경로가 같음: $(jq -sc '[.[] | {status, log}]' "$VH")"
[ "$(jq -sr '.[0].log' "$VH")" = ".agent-work/reviews/verify-20260101-000000.log" ] && [ "$(jq -sr '.[1].log' "$VH")" = ".agent-work/reviews/verify-20260101-000000-2.log" ] \
  || fail "R11: 로그 이름이 기대와 다름: $(jq -sc '[.[].log]' "$VH")"
grep -q 'full test failed' "$(jq -sr '.[0].log' "$VH")" || fail "R11: 실패한 첫 실행의 로그가 두 번째 실행에 덮어써짐"
grep -q 'full test failed' "$(jq -sr '.[1].log' "$VH")" && fail "R11: 두 번째 실행의 로그에 첫 실행의 출력이 섞임"
# 최종 테스트 실패의 worker-fix TEST_LOG = 요약 묶음(verify-….diag.log), 기록의 log 는 원본 그대로
r11_diag="$(cat "$MOCK_STATE/verifyfix-log-path")"
[ "$r11_diag" = .agent-work/reviews/verify-20260101-000000.diag.log ] && grep -q '^\[VERIFY DIAGNOSTICS\]' "$r11_diag" \
  && grep -qF 'raw output: .agent-work/reviews/verify-20260101-000000.log' "$r11_diag" && grep -qF -- '----- output digest (' "$r11_diag" && grep -qF 'full test failed' "$r11_diag" \
  || fail "R11: 최종 테스트 실패 수정 턴의 TEST_LOG 가 요약 묶음이 아님: $r11_diag"
pass "R11: 같은 초의 verify 재실행 — 로그 경로가 실행마다 고유(-2 …), 기록이 가리키는 앞선 실패 로그 보존"

# ===== LLM 호출 수 비교(mock 실측 — 워커·리뷰어·수정자 호출) =====
echo "[SMOKE INFO] LLM 호출 수(2 unit 피처, mock 실측): 미설정 기준 $LLM_BASE / 위험도 LOW 통과 $LLM_RISK_LOW / 위험도 검증 위반 수정 $LLM_RISK_FIX (worker-fix 1 + 재승인 리뷰 1)"
echo "[SMOKE DONE] tests/smoke-risk-verify.sh — 임시 디렉터리: $TMP"
