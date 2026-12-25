#!/usr/bin/env bash
# =============================================================
# 스모크: 결정론적 검증 게이트 — Unit 정적 검사(UNIT_CHECK_CMD)
# 실제 LLM 호출 없음 (공용 mock CLI: 역할은 스키마로 판별, 모델→CLI 매핑 무관), 임시 fixture 프로젝트
# 파일 경로: tests/smoke-verification-gates.sh
# 사용법: bash tests/smoke-verification-gates.sh   (어디서든 실행 가능)
#
# 공용 준비(fixture 프로젝트·mock·도우미): tests/verification-gates-fixture.sh
# Unit 정적 검사:
#   U1. 미설정(빈 값 / 설정 줄이 없는 기존 config.sh): 종전 흐름 그대로, "생략" 로그, 실행 기록 없음
#   U2. PASS → targeted test → unit DONE. 변경 파일 목록은 그 unit 이 바꾼 파일만(다른 unit 의 파일 없음)
#   U3. VIOLATION → 리뷰어 호출 없이 unit 수정 턴(기존 worker-unit-fix 경로) → 재검사 → 다음 unit
#   U4. 정적 검사 위반 + targeted test 실패가 함께 → 수정 턴은 1회(검사용·테스트용을 따로 부르지 않는다)
#   U5. ERROR → 워커·테스트 호출 없이 중단, 재실행도 모델 0회, 고친 뒤에는 워커 재호출 없이 검사부터
#   U6. 검사가 코드를 바꿈(WORKTREE_MODIFIED) / index 를 바꿈 → 중단, 변경 보존, 되돌리기 전의 재실행은 검사·모델 0회
#   U7. 수정 턴이 unit scope 밖을 고침 → UNIT_SCOPE_VIOLATION(다음 unit 으로 가지 않음)
#   U8. 이전 PASS 재사용 없음: 수정 턴이 위반을 새로 만들면 재검사가 잡는다 / 한도 소진 뒤 재실행은 모델 0회로 같은 사유
#   U9. 뒤 unit 에서 멈춰도 앞 unit 의 완료 체크포인트는 유지되고 재실행이 앞 unit 의 워커·검사를 다시 부르지 않는다
#   U10. 설정 변경: 완료 뒤 명령이 바뀌면 워커 재호출 없이 검사만 다시(위반이면 UNIT_CHECK_STALE_VIOLATION), 승인 뒤 새로 켜도 증거 없이 verify 로 가지 않는다
#   U11. 증거는 코드·정책 입력에 결속: 검사 PASS 뒤 그 unit 의 코드가 바뀌면(worker-fix · 수정자 · 겹치는 scope 의 뒤 unit · 사용자 수동 수정) 검사만 다시,
#        명령 문자열이 같아도 검사 스크립트가 바뀌면 다시 — 모델 호출 없이, 위반이면 리뷰어·TEST_CMD 전에 멈춘다. 다른 unit 만의 변경은 무효화하지 않는다
#   U12. 정책 입력이 다른 unit 의 scope 안에 있을 때: UNIT_CHECK_POLICY_PATHS 로 선언했거나 명령 문자열이 그 파일을 가리키면 그 파일이 바뀔 때 완료 unit 을 다시 검사한다.
#        선언도 없고 명령에도 없으면 재검사하지 않는다(문서화된 한계 — 하네스는 검사기가 무엇을 읽는지 모른다). 선언한 경로가 없으면(오타) 워커 호출 전에 ENV_ERROR —
#        첫 unit 이 만들 파일(그 unit 의 scope 안)만 유예하고, 만들어지지 않으면 그 unit 의 검사에서 멈춘다
#   (U11f 보강) 수정자가 검사한 코드를 고치면 다음 리뷰어 호출 **전에** 검사만 다시 — 위반이면 두 번째 리뷰어를 부르지 않는다
#   (U6 보강) 읽기 전용 위반 뒤 다른 파일을 더 고쳐도 차단 유지 / index 를 되돌리기 전의 재실행은 통과하지 못한다  (U8 보강) 재개가 앞선 targeted test 로그를 덮어쓰지 않는다
# 분할: 아래 묶음마다 run-smokes 의 작업 하나(tests/case-select.sh). 묶음마다 공용 준비를 다시 하고, 사례는 reset_tree 로 서로 독립이다.
# smoke-shards: flow | evidence
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/verification-gates-fixture.sh"
source "$PROJECT_SRC/tests/case-select.sh"

# ===================== Unit 정적 검사 =====================
if smoke_case flow; then
# ===== U1: 미설정 — 종전 흐름, 생략 명시, 실행·통과로 집계하지 않음 =====
reset_tree
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "U1: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "$BASE_SEQ" ] || fail "U1: 미설정 호출 순서가 종전과 다름: $(seq_all)"
grep -q '\[unit-check\] 생략(.*UNIT_CHECK_CMD 미설정' "$TMP/run.log" || fail "U1: Unit 정적 검사 생략 로그가 없음"
grep -q '\[risk-verify\] 생략(.*RISK_VERIFY_CMD 미설정' "$TMP/run.log" || fail "U1: 위험도별 검증 생략 로그가 없음"
grep -q '\[unit-check\] #[0-9]* 통과\|\[risk-verify\] #[0-9]* 통과' "$TMP/run.log" && fail "U1: 미설정인데 통과로 기록됨"
[ ! -e .agent-work/units/01-a/unit-check ] && [ ! -e .agent-work/risk-verify ] || fail "U1: 미설정인데 검사 실행 기록이 생김"
jq -e '.verification_summary.unit.unit_check.configured==false and .verification_summary.unit.unit_check.runs==0 and (.verification_summary.unit.unit_check.by_unit | all(.final_status=="SKIPPED"))
       and .verification_summary.feature.risk_verify.last==null' .agent-work/post-run-report.json >/dev/null || fail "U1: 보고서가 미설정 검사를 SKIPPED 가 아닌 값으로 기록함"
LLM_BASE="$(llm)"
reset_tree
cp "$CFG" "$TMP/config.keep"
grep -v '^UNIT_CHECK_\|^RISK_VERIFY_\|^FAST_CHECK_\|^REQUIRED_CHECKS=' "$TMP/config.keep" > "$CFG"   # UNIT_CHECK_POLICY_PATHS·REQUIRED_CHECKS 줄도 없는 config
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(seq_all)" = "$BASE_SEQ" ] || fail "U1: 설정 줄이 없는 기존 config.sh 에서 종전 흐름이 아님(exit $rc): $(seq_all)"
cp "$TMP/config.keep" "$CFG"
pass "U1: 미설정(빈 값·설정 줄 없는 기존 config) — 종전 흐름 그대로, '생략' 로그, 실행 기록 없음, 보고서는 SKIPPED"


# ===== U2: PASS → targeted test → unit DONE =====
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "U2: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "worker:01|ucheck:01|test-01|worker:02|ucheck:02|test-02|reviewer|full-test|full-lint" ] || fail "U2: 호출 순서 불일치: $(seq_all)"
[ "$(cat "$MOCK_STATE/ucheck-changed-01")" = "src/a.txt" ] && [ "$(cat "$MOCK_STATE/ucheck-changed-02")" = "src/b.txt" ] \
  || fail "U2: UNIT_CHECK_CHANGED_FILES 가 그 unit 이 바꾼 파일만이 아님: 01=[$(paste -sd, "$MOCK_STATE/ucheck-changed-01")] 02=[$(paste -sd, "$MOCK_STATE/ucheck-changed-02")]"
[ "$(cat "$MOCK_STATE/ucheck-cwd")" = "$TMP/repo" ] || fail "U2: 검사가 worktree 루트에서 실행되지 않음"
jq -e '.status=="PASS" and .unit_id=="02-b" and .cmd=="tools/unit-check.sh" and (.cmd_sha256|length)==64 and .tree_before==.tree_after and .index_modified==false' \
  .agent-work/units/02-b/unit-check/last.json >/dev/null || fail "U2: 실행 기록 계약 불일치: $(cat .agent-work/units/02-b/unit-check/last.json)"
[ -f .agent-work/units/01-a/done.json ] && [ -f .agent-work/units/02-b/done.json ] || fail "U2: done.json 이 없음"
[ "$(llm)" -eq "$LLM_BASE" ] || fail "U2: 검사가 통과했는데 LLM 호출 수가 미설정 때($LLM_BASE)와 다름: $(llm)"
jq -e '.failure_analysis==[] and .rule_candidates==[] and .verification_summary.unit.unit_check.pass==2' .agent-work/post-run-report.json >/dev/null \
  || fail "D5: 실패 이력이 없는데 보고서에 RCA·후보가 생김: $(jq -c '{failure_analysis, rule_candidates}' .agent-work/post-run-report.json)"
LLM_UNIT_CLEAN="$(llm)"
pass "U2: PASS → targeted test → unit DONE (unit 별 변경 파일만 전달, LLM 호출 수 불변) / D5: 실패 없으면 RCA·후보 없음"

# ===== U3: VIOLATION → 리뷰어 없이 unit 수정 턴 → 재검사 =====
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; flag worker-bad-01
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "U3: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "worker:01|ucheck:01|test-01|unit-fix:01:diag|ucheck:01|test-01|worker:02|ucheck:02|test-02|reviewer|full-test|full-lint" ] || fail "U3: 호출 순서 불일치: $(seq_all)"
[ "$(calls reviewer)" -eq 1 ] && [ "$(calls fixer)" -eq 0 ] || fail "U3: 위반 처리에 리뷰어·수정자가 쓰임"
diag="$(cat "$MOCK_STATE/unitfix-log-path")"
# 묶음은 원본 전체가 아니라 요약(색인)과 원본 경로를 싣는다 — 원본 로그는 그대로 남는다
u3_raw=".agent-work/units/01-a/unit-check/check-0001.log"
[ "$diag" = ".agent-work/units/01-a/unit-verify-01.diag.log" ] && grep -q 'L1: \[no-bad-token\] src/a.txt:3: 금지 토큰 — BAD token by worker' "$diag" \
  && grep -q "raw output: $u3_raw" "$diag" && grep -q "$u3_raw.digest.json" "$diag" && grep -q '^\[no-bad-token\] src/a.txt:3: 금지 토큰 — BAD token by worker$' "$u3_raw" \
  || fail "U3: 수정 턴이 검사 진단(요약 + 원본 경로)을 받지 못했거나 원본 로그가 보존되지 않음: $diag"
jq -e '.kind=="check-digest" and .status=="VIOLATION" and .exit_code==1 and .truncated==false and .matched_count==1 and .raw_log_path==$raw' --arg raw "$u3_raw" "$u3_raw.digest.json" >/dev/null \
  || fail "U3: 진단 요약의 상태·원본 경로·집계가 다름: $(cat "$u3_raw.digest.json" 2>/dev/null)"
grep -q 'targeted test(.*) = PASS' "$diag" || fail "U3: 진단 묶음에 targeted test 결과가 없음"
[ "$(jq -sr '[.[].status] | join(",")' .agent-work/units/01-a/unit-check/history.jsonl)" = "VIOLATION,PASS" ] || fail "U3: 검사 기록이 VIOLATION → PASS 가 아님"
grep -q 'BAD' src/a.txt && fail "U3: 완료된 unit 에 위반이 남아 있음"
jq -e '(.failure_analysis | map(select(.type=="UNIT_CHECK_VIOLATION")) | length)==1 and (.failure_analysis | all(.root_cause=="UNKNOWN" and .confirmed==false)) and .rule_candidates==[]' \
  .agent-work/post-run-report.json >/dev/null || fail "D7: 한 번뿐인 위반에 규칙 후보가 생겼거나 근본 원인을 단정함: $(jq -c '{failure_analysis, rule_candidates}' .agent-work/post-run-report.json)"
LLM_UNIT_VIOLATION="$(llm)"
pass "U3: VIOLATION — 리뷰어 호출 없이 unit 수정 턴 1회 → 재검사 통과 → 다음 unit / D7: 반복 근거 없는 위반은 후보로 승격하지 않음"

# ===== U4: 정적 검사 위반 + targeted test 실패 → 수정 턴 1회 =====
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; flag worker-bad-01; flag fail-test-01
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "U4: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "worker:01|ucheck:01|test-01|unit-fix:01:diag|ucheck:01|test-01|worker:02|ucheck:02|test-02|reviewer|full-test|full-lint" ] || fail "U4: 호출 순서 불일치: $(seq_all)"
[ "$(calls unit-fix)" -eq 1 ] || fail "U4: 두 검증이 함께 실패했는데 수정 턴이 1회가 아님: $(calls unit-fix)"
diag="$(cat "$MOCK_STATE/unitfix-log-path")"
grep -q 'no-bad-token' "$diag" && grep -q 'targeted test(.*) = FAIL' "$diag" && grep -q 'unit 01 test failed' "$diag" || fail "U4: 진단 묶음에 두 실패가 함께 들어 있지 않음"
# ② 절은 targeted test 요약(실패 위치 줄이 실렸다)과 원본 경로
grep -qF -- '----- ② targeted test -----' "$diag" && grep -qF -- "----- output digest (.agent-work/units/01-a/targeted-test-01.log.digest.json — raw .agent-work/units/01-a/targeted-test-01.log) -----" "$diag" \
  || fail "U4: 진단 묶음의 ② 절이 targeted test 요약 절이 아님: $(sed -n '/② targeted test -----/,$p' "$diag" | head -3)"
[ "$(llm)" -eq "$LLM_UNIT_VIOLATION" ] || fail "U4: 두 검증 실패의 LLM 호출 수($(llm))가 검사 위반 하나일 때($LLM_UNIT_VIOLATION)보다 많음"
LLM_UNIT_BOTH="$(llm)"
pass "U4: 정적 검사 위반 + targeted test 실패 — 진단을 묶어 수정 턴 1회(중복 워커 호출 없음)"

# ===== U5: ERROR → 워커·테스트 없이 중단 / 재실행 모델 0회 / 고친 뒤 워커 재호출 없이 검사부터 =====
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; umode error
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_ERROR ] || fail "U5: NEED_USER/UNIT_CHECK_ERROR 기대(exit $rc, $(reason))"
[ "$(seq_all)" = "worker:01|ucheck:01" ] || fail "U5: 실행 오류 뒤에 테스트·수정 턴이 호출됨: $(seq_all)"
[ "$(urec 01-a .kind)" = UNEXPECTED_EXIT ] && [ ! -f .agent-work/units/01-a/done.json ] || fail "U5: 기록 kind 또는 done.json 상태가 다름"
grep -q '\[SKILL REFERENCE\] NEED_USER(UNIT_CHECK_ERROR)' "$TMP/run.log" || fail "U5: 참조 문서 안내 줄이 없음"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_ERROR ] && [ "$(seq_all)" = "ucheck:01" ] || fail "U5: 재실행이 검사 1회·모델 0회가 아님(exit $rc, $(reason)): $(seq_all)"
umode default
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(seq_all)" = "ucheck:01|test-01|worker:02|ucheck:02|test-02|reviewer|full-test|full-lint" ] || fail "U5: 고친 뒤 재실행이 워커 재호출 없이 검사부터가 아님(exit $rc): $(seq_all)"
pass "U5: ERROR — 워커·테스트 0회로 중단, 재실행도 모델 0회, 검사기를 고친 뒤 워커 재호출 없이 검사부터 재개 → DONE"

# ===== U6: 검사가 코드·index 를 바꿈 → 차단, 변경 보존, 되돌리기 전 재실행은 검사·모델 0회 =====
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; umode mutate
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_ERROR ] && [ "$(urec 01-a .kind)" = WORKTREE_MODIFIED ] || fail "U6: UNIT_CHECK_ERROR/WORKTREE_MODIFIED 기대(exit $rc, $(reason), $(urec 01-a .kind))"
grep -q 'autofixed by unit checker' src/a.txt || fail "U6: 검사가 만든 변경이 자동 원복됨"
[ "$(seq_all)" = "worker:01|ucheck:01" ] && [ ! -f .agent-work/units/01-a/done.json ] || fail "U6: 읽기 전용 위반 뒤 진행됨: $(seq_all)"
umode default
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_ERROR ] && [ -z "$(seq_all)" ] || fail "U6: 변경을 되돌리지 않은 재실행이 검사·모델 0회로 멈추지 않음(exit $rc, $(reason)): $(seq_all)"
# 다른 파일을 더 고쳐 tree 가 '검사 직후'와 달라져도, 검사가 만든 변경(src/a.txt)이 남아 있으면 복구가 아니다
echo "unrelated manual edit" >> src/b.txt
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_ERROR ] && [ -z "$(seq_all)" ] || fail "U6: 다른 파일 수정으로 읽기 전용 위반 차단이 풀림(exit $rc, $(reason)): $(seq_all)"
jq -r '.detail' .agent-work/run-state.json | grep -q 'WORKTREE_MODIFIED.*src/a.txt' || fail "U6: 중단 사유에 해소되지 않은 경로가 없음: $(jq -r '.detail' .agent-work/run-state.json)"
grep -q 'autofixed by unit checker' src/a.txt && grep -q 'unrelated manual edit' src/b.txt || fail "U6: 차단 중 변경이 자동 원복됨"
[ ! -e .agent-work/units/01-a/unit-check/readonly-restored.json ] || fail "U6: 복구되지 않았는데 복구 표식이 생김"
git checkout -q -- src/b.txt   # 사용자가 무관한 수정을 거둠(테스트 환경 정리)
grep -v 'autofixed by unit checker' src/a.txt > "$TMP/a.restore" && cat "$TMP/a.restore" > src/a.txt   # 사용자가 검사 전 tree 로 되돌림
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(seq_all)" = "ucheck:01|test-01|worker:02|ucheck:02|test-02|reviewer|full-test|full-lint" ] || fail "U6: 되돌린 뒤 재실행이 검사부터가 아님(exit $rc): $(seq_all)"
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; umode index
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_ERROR ] && [ "$(urec 01-a .kind)" = INDEX_MODIFIED ] || fail "U6: INDEX_MODIFIED 기대(exit $rc, $(reason), $(urec 01-a .kind))"
[ "$(calls unit-fix)" -eq 0 ] && [ "$(calls test-01)" -eq 0 ] || fail "U6: index 변경 뒤 수정 턴·테스트가 호출됨"
[ "$(urec 01-a '.index_before|length')" -eq 64 ] && [ "$(urec 01-a .index_before)" != "$(urec 01-a .index_after)" ] || fail "U6: 기록에 검사 전후 index 지문이 없음"
# 검사기를 고쳐도(더는 index 를 안 건드려도) 바뀐 index 가 그대로면 재실행이 통과하지 못한다 — '이번 실행 전후가 같다'는 복구가 아니다
umode default
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_ERROR ] && [ -z "$(seq_all)" ] || fail "U6: index 를 되돌리지 않은 재실행이 검사·모델 0회로 멈추지 않음(exit $rc, $(reason)): $(seq_all)"
jq -r '.detail' .agent-work/run-state.json | grep -q 'INDEX_MODIFIED' || fail "U6: 중단 사유가 INDEX_MODIFIED 가 아님"
[ "$(git diff --cached --name-only)" = "src/a.txt" ] || fail "U6: 검사가 바꾼 index 를 자동 복구함"
[ "$(urec 01-a .kind)" = INDEX_MODIFIED ] || fail "U6: 차단된 재실행이 위반 기록을 덮어씀"
git reset -q   # 사용자가 index 를 검사 전 상태로 되돌림
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(seq_all)" = "ucheck:01|test-01|worker:02|ucheck:02|test-02|reviewer|full-test|full-lint" ] || fail "U6: index 를 되돌린 뒤 재실행이 검사부터가 아님(exit $rc): $(seq_all)"
pass "U6: 검사가 소스·index 를 바꾸면 읽기 전용 위반으로 중단 — 변경 보존, 되돌리기 전 재실행은 검사·모델 0회(다른 파일 수정·검사기 수정으로는 풀리지 않는다)"

# ===== U7: 수정 턴이 unit scope 밖을 고침 → UNIT_SCOPE_VIOLATION =====
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; flag worker-bad-01; flag unitfix-outside
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_SCOPE_VIOLATION ] || fail "U7: UNIT_SCOPE_VIOLATION 기대(exit $rc, $(reason))"
[ "$(calls worker:02)" -eq 0 ] && [ ! -f .agent-work/units/01-a/done.json ] || fail "U7: unit scope 위반 뒤 다음 unit 으로 진행됨"
grep -q 'leaked into the other unit' src/b.txt || fail "U7: 범위 밖 변경이 자동 원복됨"
pass "U7: 검사 위반 수정 턴도 기존 unit scope 게이트를 지난다 — scope 밖 수정은 UNIT_SCOPE_VIOLATION(보존, 다음 unit 차단)"

# ===== U8: 이전 PASS 재사용 없음 / 한도 소진 뒤 재실행은 모델 0회 =====
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; flag fail-test-01; flag unitfix-adds-bad
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_RETRIES_EXHAUSTED ] || fail "U8: UNIT_CHECK_RETRIES_EXHAUSTED 기대(exit $rc, $(reason))"
[ "$(seq_all)" = "worker:01|ucheck:01|test-01|unit-fix:01:test|ucheck:01|test-01" ] || fail "U8: 호출 순서 불일치: $(seq_all)"
# targeted test 만 실패한 수정 턴의 TEST_LOG = 요약 묶음(targeted-test-NN.diag.log) — 요약 절과 원본 경로
u8_diag="$(cat "$MOCK_STATE/unitfix-log-path")"
[ "$u8_diag" = .agent-work/units/01-a/targeted-test-01.diag.log ] && grep -q '^\[TARGETED TEST DIAGNOSTICS\]' "$u8_diag" \
  && grep -qF 'raw output: .agent-work/units/01-a/targeted-test-01.log' "$u8_diag" && grep -qF -- '----- output digest (.agent-work/units/01-a/targeted-test-01.log.digest.json' "$u8_diag" \
  && grep -qF 'unit 01 test failed' "$u8_diag" || fail "U8: targeted test 수정 턴의 TEST_LOG 가 요약 묶음이 아님: $u8_diag"
[ "$(jq -sr '[.[].status] | join(",")' .agent-work/units/01-a/unit-check/history.jsonl)" = "PASS,VIOLATION" ] || fail "U8: 수정 뒤 재검사가 앞선 PASS 를 재사용함"
[ ! -f .agent-work/units/01-a/done.json ] || fail "U8: 위반이 남았는데 done.json 이 확정됨"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_RETRIES_EXHAUSTED ] && [ "$(seq_all)" = "ucheck:01|test-01" ] || fail "U8: 한도 소진 뒤 재실행이 모델 0회가 아님(exit $rc, $(reason)): $(seq_all)"
# 재개한 실행은 앞선 실행의 targeted test 로그를 덮어쓰지 않는다 — append-only 기록의 각 행이 그 실행 당시의 로그를 계속 가리킨다
TH=.agent-work/units/01-a/targeted-test.history.jsonl
[ "$(jq -sr '[.[].status] | join(",")' "$TH")" = "FAIL,PASS,PASS" ] || fail "U8: targeted test 기록이 FAIL,PASS,PASS 가 아님: $(jq -sr '[.[].status] | join(",")' "$TH")"
[ "$(jq -sr '[.[].log] | unique | length' "$TH")" -eq 3 ] && [ "$(jq -sr '[.[].n] | join(",")' "$TH")" = "1,2,3" ] || fail "U8: 재개한 실행이 앞선 로그 경로를 다시 씀: $(jq -sc '[.[] | {n, log}]' "$TH")"
for f in $(jq -r '.log' "$TH"); do [ -f "$f" ] || fail "U8: 기록이 가리키는 로그가 없음: $f"; done
grep -q 'unit 01 test failed' "$(jq -sr '.[0].log' "$TH")" || fail "U8: 첫 실패 로그가 재개 뒤 덮어써짐: $(jq -sr '.[0].log' "$TH")"
[ "$(ls .agent-work/units/01-a/unit-check/check-*.log | wc -l | tr -d ' ')" -eq 3 ] || fail "U8: 검사 로그가 실행마다 따로 남지 않음"
pass "U8: 수정 턴 뒤에는 검사를 다시 실행한다(앞선 PASS 재사용 없음) — 한도 소진은 NEED_USER, 재실행도 모델 0회(무한 수정 없음), 재개가 앞선 실행 로그를 덮어쓰지 않는다"
# ===== LLM 호출 수 비교(mock 실측 — 워커·리뷰어·수정자 호출) =====
echo "[SMOKE INFO] LLM 호출 수(2 unit 피처, mock 실측): 미설정 기준 $LLM_BASE / Unit 검사 통과 $LLM_UNIT_CLEAN / Unit 검사 위반 1건 $LLM_UNIT_VIOLATION / 검사 위반+테스트 실패 동시 $LLM_UNIT_BOTH (수정 턴 1회)"
smoke_case_done flow; fi

if smoke_case evidence; then
# ===== U9: 뒤 unit 에서 멈춰도 앞 unit 의 완료 체크포인트 유지 =====
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; flag worker-bad-02; flag unitfix-noop
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_RETRIES_EXHAUSTED ] || fail "U9: UNIT_CHECK_RETRIES_EXHAUSTED 기대(exit $rc, $(reason))"
[ -f .agent-work/units/01-a/done.json ] && [ ! -f .agent-work/units/02-b/done.json ] || fail "U9: 체크포인트 상태가 01 완료·02 미완료가 아님"
cp .agent-work/units/01-a/done.json "$TMP/done-01.keep"
rc="$(run_runner)"
[ "$(seq_all)" = "ucheck:02|test-02" ] || fail "U9: 재실행이 앞 unit 의 워커·검사를 다시 부름: $(seq_all)"
cmp -s .agent-work/units/01-a/done.json "$TMP/done-01.keep" || fail "U9: 앞 unit 의 done.json 이 바뀜"
pass "U9: 앞 unit 의 유효한 완료 체크포인트는 그대로 — 재실행이 앞 unit 의 워커·검사를 다시 부르지 않는다"

# ===== U10: 설정 변경으로 검증을 우회할 수 없다 =====
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; umode error-02
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_ERROR ] && [ -f .agent-work/units/01-a/done.json ] || fail "U10: 픽스처 — 01 완료·02 실행 오류 상태가 아님(exit $rc, $(reason))"
umode default; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh --strict"   # 완료 뒤 더 엄격한 명령으로 변경
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_STALE_VIOLATION ] || fail "U10: UNIT_CHECK_STALE_VIOLATION 기대(exit $rc, $(reason))"
[ "$(seq_all)" = "ucheck:01" ] && [ "$(llm)" -eq 0 ] || fail "U10: 완료 unit 재검증이 검사 1회·모델 0회가 아님: $(seq_all)"
[ -f .agent-work/units/01-a/done.json ] || fail "U10: 재검증 위반이 완료 체크포인트를 지움"
set_cfg UNIT_CHECK_CMD "tools/unit-check.sh --v2"   # 통과하는 다른 명령(문자열이 다르면 다른 정책이다)
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "U10: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "ucheck:01|ucheck:02|test-02|reviewer|full-test|full-lint" ] || fail "U10: 명령 변경 뒤 재실행이 '완료 unit 은 검사만, 워커 재호출 없음'이 아님: $(seq_all)"
[ "$(urec 01-a .cmd)" = "tools/unit-check.sh --v2" ] || fail "U10: 완료 unit 의 증거가 현재 명령으로 갱신되지 않음"
# 승인까지 끝난 뒤(verify 에서 멈춘 상태) 검사를 새로 켜도, 완료 unit 의 증거 없이 verify 로 바로 가지 않는다
reset_tree; set_cfg RISK_VERIFY_CMD "tools/risk.sh"; rmode error
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = RISK_VERIFY_ERROR ] && [ -f .agent-work/approved.fingerprint ] || fail "U10: 픽스처 — 승인 뒤 verify 에서 멈춘 상태가 아님(exit $rc, $(reason))"
rmode low; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "U10: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "ucheck:01|ucheck:02|risk|full-test|full-lint" ] || fail "U10: 승인 뒤 새로 켠 검사가 완료 unit 에 적용되지 않았거나 모델을 다시 부름: $(seq_all)"
pass "U10: 설정 변경 — 완료 unit 은 워커 재호출 없이 새 명령으로 검사만 다시(위반이면 UNIT_CHECK_STALE_VIOLATION), 승인 뒤 새로 켠 검사도 증거 없이 통과하지 못함"

# ===== U11: 검사 증거는 검사 대상 코드·정책 입력에 결속된다 =====
UNIT_CLEAN_SEQ="worker:01|ucheck:01|test-01|worker:02|ucheck:02|test-02"
# (a) 최종 테스트 실패의 worker-fix 가 이미 검사한 unit 01 의 코드를 고침 → 리뷰어 전에 01 의 검사만 다시(02 는 그대로)
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; flag fail-full-test
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "U11a: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "$UNIT_CLEAN_SEQ|reviewer|full-test|verify-fix|ucheck:01|reviewer|full-test|full-lint" ] || fail "U11a: worker-fix 뒤 unit 01 재검증이 없거나 순서가 다름: $(seq_all)"
[ "$(urec 01-a .seq)" -eq 2 ] && [ "$(urec 02-b .seq)" -eq 1 ] || fail "U11a: 바뀌지 않은 unit 02 까지 다시 검사했거나 01 을 다시 검사하지 않음"
jq -e '.status=="PASS" and .evidence_version==2 and (.subject_fingerprint|length)==64 and (.policy_fingerprint|length)==64' .agent-work/units/01-a/unit-check/last.json >/dev/null \
  || fail "U11a: 검사 기록에 검사 대상·정책 지문이 없음: $(cat .agent-work/units/01-a/unit-check/last.json)"
[ "$(jq -sr '[.[].subject_fingerprint] | unique | length' .agent-work/units/01-a/unit-check/history.jsonl)" -eq 2 ] || fail "U11a: 두 검사의 검사 대상 지문이 같음(코드 변경이 지문에 없음)"
[ "$(jq -sr '[.[].policy_fingerprint] | unique | length' .agent-work/units/01-a/unit-check/history.jsonl)" -eq 1 ] || fail "U11a: 정책 입력이 그대로인데 정책 지문이 달라짐"
# (b) 그 worker-fix 가 위반을 새로 만들면 과거 PASS 로 넘어가지 않는다 — 리뷰어·TEST_CMD 전에 멈추고, 재실행도 모델 0회
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; flag fail-full-test; flag verifyfix-adds-bad
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_STALE_VIOLATION ] || fail "U11b: UNIT_CHECK_STALE_VIOLATION 기대(exit $rc, $(reason))"
[ "$(seq_all)" = "$UNIT_CLEAN_SEQ|reviewer|full-test|verify-fix|ucheck:01" ] || fail "U11b: 위반 코드가 리뷰어·TEST_CMD 로 넘어감: $(seq_all)"
[ -f .agent-work/units/01-a/done.json ] && [ -f .agent-work/units/02-b/done.json ] || fail "U11b: 재검증 위반이 완료 체크포인트를 지움"
grep -q '^\[no-bad-token\] src/a.txt' "$(urec 01-a .log)" || fail "U11b: 재검증 진단 원본이 없음"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_STALE_VIOLATION ] && [ "$(seq_all)" = "ucheck:01" ] && [ "$(llm)" -eq 0 ] || fail "U11b: 재실행이 검사 1회·모델 0회가 아님(exit $rc, $(reason)): $(seq_all)"
# (c) 사용자가 직접 고친 뒤 재개 — 그 코드도 검사부터 다시 지나고(워커 재호출 없음) 리뷰를 지난다
strip_bad() { grep -v 'BAD' "$1" > "$TMP/strip.user"; cat "$TMP/strip.user" > "$1"; }
strip_bad src/a.txt
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "U11c: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "ucheck:01|reviewer|full-test|full-lint" ] || fail "U11c: 수동 수정 뒤 재개가 '검사 → 리뷰 → 테스트'가 아님: $(seq_all)"
# (d) 완료된 unit 의 코드를 사용자가 고쳐 위반을 만들면 재개가 과거 PASS 로 건너뛰지 않는다(뒤 unit 진행 전, 모델 0회)
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; umode error-02
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_ERROR ] && [ -f .agent-work/units/01-a/done.json ] || fail "U11d: 픽스처 — 01 완료·02 실행 오류 상태가 아님(exit $rc, $(reason))"
umode default; echo "BAD token typed by user" >> src/a.txt
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_STALE_VIOLATION ] && [ "$(seq_all)" = "ucheck:01" ] || fail "U11d: 수동 수정된 완료 unit 이 재검증 없이 넘어감(exit $rc, $(reason)): $(seq_all)"
# (e) 명령 문자열은 같고 검사 스크립트만 바뀜 → 완료 unit 도 새 규칙으로 다시 검사한다(워커 재호출 없음). 독립 unit 변경만 있던 U9 와 달리 정책 입력은 전 unit 에 걸린다
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; umode error-02
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_ERROR ] && [ "$(urec 01-a .status)" = PASS ] || fail "U11e: 픽스처 — 01 완료·02 실행 오류 상태가 아님(exit $rc, $(reason))"
umode default; echo '# rule set revised (same command string)' >> tools/unit-check.sh
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "U11e: DONE 기대(exit $rc, $(status)/$(reason))"
# (미완료 unit 02 는 작업 트리가 직전 결과와 달라졌으므로 기존 재개 규칙대로 워커 턴부터 돈다 — 완료 unit 01 은 워커 없이 검사만)
[ "$(seq_all)" = "ucheck:01|worker:02|ucheck:02|test-02|reviewer|full-test|full-lint" ] && [ "$(calls worker:01)" -eq 0 ] || fail "U11e: 검사 스크립트가 바뀌었는데 완료 unit 을 다시 검사하지 않음(또는 완료 unit 의 워커를 다시 부름): $(seq_all)"
[ "$(jq -sr '[.[].cmd_sha256] | unique | length' .agent-work/units/01-a/unit-check/history.jsonl)" -eq 1 ] \
  && [ "$(jq -sr '[.[].policy_fingerprint] | unique | length' .agent-work/units/01-a/unit-check/history.jsonl)" -eq 2 ] || fail "U11e: 명령은 같고 정책 지문만 달라진 기록이 아님"
git checkout -q -- tools
# (f) 수정자가 이미 검사한 코드를 고침(리뷰 루프 안) → 다음 리뷰어 호출 전에 검사만 다시(리뷰 루프가 러너로 돌려보낸다). 위반이면 두 번째 리뷰어·TEST_CMD 로 가지 않는다
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; flag review-rc
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "U11f: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "$UNIT_CLEAN_SEQ|reviewer|fixer|ucheck:01|reviewer|full-test|full-lint" ] || fail "U11f: 수정자 변경 뒤·다음 리뷰어 전에 unit 01 재검증이 없거나 순서가 다름: $(seq_all)"
[ "$(jq -r '.next_step' .agent-work/review-impl.json)" = APPROVE ] && [ "$(ls -d .agent-work/reviews/impl-attempt-* | wc -l | tr -d ' ')" -eq 1 ] || fail "U11f: 재검증 뒤 같은 attempt 의 리뷰어로 이어지지 않음(새 attempt 가 생김)"
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; flag review-rc; flag fixer-adds-bad
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_STALE_VIOLATION ] || fail "U11f: 수정자가 만든 위반에 UNIT_CHECK_STALE_VIOLATION 기대(exit $rc, $(reason))"
[ "$(seq_all)" = "$UNIT_CLEAN_SEQ|reviewer|fixer|ucheck:01" ] && [ "$(calls reviewer)" -eq 1 ] && [ "$(calls full-test)" -eq 0 ] || fail "U11f: 수정자가 만든 위반에 두 번째 리뷰어를 불렀거나 TEST_CMD 로 넘어감: $(seq_all)"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_STALE_VIOLATION ] && [ "$(seq_all)" = "ucheck:01" ] || fail "U11f: 재실행이 검사 1회·모델 0회가 아님(exit $rc, $(reason)): $(seq_all)"
# (g) 뒤 unit 이 앞 unit 과 겹치는 scope 의 파일을 고침 → 리뷰 전에 앞 unit 의 검사를 다시(뒤 unit 은 방금 검사했으므로 그대로)
contract_files ".implementation.points[1].changes = $(ex src/a.txt src/b.txt)"
reset_tree; fake_pass impl
set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; flag worker-02-touches-a
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "U11g: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "$UNIT_CLEAN_SEQ|ucheck:01|reviewer|full-test|full-lint" ] || fail "U11g: 뒤 unit 이 같은 파일을 고쳤는데 앞 unit 을 다시 검사하지 않음: $(seq_all)"
grep -q 'shared line by unit 02' src/a.txt || fail "U11g: 픽스처 — 뒤 unit 이 앞 unit 의 파일을 고치지 않음"
contract_base
reset_tree; fake_pass impl
pass "U11: 검사 증거는 코드·정책 입력에 결속 — worker-fix·수정자·겹치는 뒤 unit·수동 수정·검사 스크립트 변경 뒤에는 모델 호출 없이 검사만 다시, 위반이면 리뷰어·TEST_CMD 전에 중단"

# ===== U12: 정책 입력이 다른 unit 의 scope 안에 있을 때 =====
# unit 02 의 scope 에 규칙 파일(tools/rules.txt)을 넣는다 — 'scope 밖 전부' 지문은 이 파일을 빼므로, unit 02 가 규칙을 고쳐도 unit 01 의 두 지문은 그대로다.
contract_files ".implementation.points[1].changes = $(ex src/b.txt tools/rules.txt)"
reset_tree; fake_pass impl
# (a) 선언 없음 + 명령 문자열에도 없음 → 재검사 없음(문서화된 한계: 하네스는 검사기가 그 파일을 읽는지 모른다)
set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; flag worker-02-touches-rules
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "U12a: DONE 기대(exit $rc, $(status)/$(reason))"
grep -q 'rule set revised by unit 02' tools/rules.txt || fail "U12a: 픽스처 — unit 02 가 규칙 파일을 고치지 않음"
[ "$(seq_all)" = "$UNIT_CLEAN_SEQ|reviewer|full-test|full-lint" ] || fail "U12a: 선언하지 않은 다른 unit 소유 파일의 변경이 재검사를 일으킴(범위가 문서와 다름): $(seq_all)"
# (b) UNIT_CHECK_POLICY_PATHS 로 선언 → 그 파일이 바뀌면 완료 unit 01 을 워커 없이 다시 검사한다(리뷰어 전)
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; set_cfg UNIT_CHECK_POLICY_PATHS "tools/rules.txt"; flag worker-02-touches-rules
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "U12b: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "$UNIT_CLEAN_SEQ|ucheck:01|reviewer|full-test|full-lint" ] || fail "U12b: 선언한 정책 파일(다른 unit 의 scope 안)이 바뀌었는데 완료 unit 을 다시 검사하지 않음: $(seq_all)"
[ "$(jq -sr '[.[].policy_fingerprint] | unique | length' .agent-work/units/01-a/unit-check/history.jsonl)" -eq 2 ] \
  && [ "$(jq -sr '[.[].subject_fingerprint] | unique | length' .agent-work/units/01-a/unit-check/history.jsonl)" -eq 1 ] || fail "U12b: 코드는 그대로이고 정책 지문만 달라진 기록이 아님"
# 선언은 재검사를 늘릴 뿐이다 — 규칙 파일이 바뀌지 않으면 독립 unit 의 변경은 여전히 재검사를 일으키지 않는다
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; set_cfg UNIT_CHECK_POLICY_PATHS "tools/rules.txt"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(seq_all)" = "$UNIT_CLEAN_SEQ|reviewer|full-test|full-lint" ] || fail "U12b: 선언한 파일이 그대로인데 완료 unit 을 다시 검사함(exit $rc): $(seq_all)"
# (c) 선언이 없어도 명령 문자열이 가리키는 파일은 정책 입력이다(어느 unit 의 scope 안에 있어도)
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh tools/rules.txt"; flag worker-02-touches-rules
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(seq_all)" = "$UNIT_CLEAN_SEQ|ucheck:01|reviewer|full-test|full-lint" ] || fail "U12c: 명령이 가리키는 파일(다른 unit 의 scope 안)이 바뀌었는데 완료 unit 을 다시 검사하지 않음(exit $rc): $(seq_all)"
# (d) 선언한 경로가 작업 트리에 없으면(오타) 빈 지문으로 넘어가지 않는다 — 검사 명령을 실행하지 않고 환경 오류
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; set_cfg UNIT_CHECK_POLICY_PATHS "tools/rulez.txt"
rc="$(run_runner)"
[ "$rc" -eq 1 ] && [ "$(status)" = ENV_ERROR ] && [ ! -s "$MOCK_LOG" ] || fail "U12d: 없는 정책 경로가 워커 호출 전의 ENV_ERROR(모델·검사 0회)가 아님(exit $rc, $(status)): $(seq_all)"
grep -q "UNIT_CHECK_POLICY_PATHS 의 경로 'tools/rulez.txt'" "$TMP/run.log" || fail "U12d: 어느 경로가 틀렸는지 로그에 없음"
[ ! -f .agent-work/units/01-a/done.json ] || fail "U12d: 정책 경로 오류인데 unit 이 완료됨"
set_cfg UNIT_CHECK_POLICY_PATHS "tools/rules.txt"   # 설정을 고치면 같은 명령으로 처음부터 정상 진행한다
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(seq_all)" = "$UNIT_CLEAN_SEQ|reviewer|full-test|full-lint" ] || fail "U12d: 정책 경로를 고친 뒤의 재실행이 정상 흐름이 아님(exit $rc): $(seq_all)"
# (e) 아직 없는 경로라도 첫 unit 이 만들 파일(그 unit 의 scope 안)이면 사전 검사를 통과한다 — 워커가 만들면 그 unit 의 검사부터 정책 입력에 들어간다
contract_base; contract_files ".implementation.points[0].changes = $(ex src/a.txt tools/new-rules.txt) | .implementation.points[1].changes = $(ex src/b.txt tools/later-rules.txt)"
reset_tree; fake_pass impl
set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; set_cfg UNIT_CHECK_POLICY_PATHS "tools/new-rules.txt"; flag worker-01-creates-rules
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(seq_all)" = "$UNIT_CLEAN_SEQ|reviewer|full-test|full-lint" ] || fail "U12e: 첫 unit 이 만들 정책 파일의 선언이 사전 검사에서 막힘(exit $rc, $(status)/$(reason)): $(seq_all)"
grep -q "UNIT_CHECK_POLICY_PATHS 의 경로 'tools/new-rules.txt' 는 아직 없지만 첫 unit(01-a)의 scope 안" "$TMP/run.log" || fail "U12e: 유예한 경로가 로그에 없음"
# 유예는 통과가 아니다 — 워커가 그 파일을 만들지 않으면 종전대로 그 unit 의 검사에서 멈춘다(실행 시점 규칙 그대로)
git clean -qfd tools; reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; set_cfg UNIT_CHECK_POLICY_PATHS "tools/new-rules.txt"
rc="$(run_runner)"
[ "$rc" -eq 1 ] && [ "$(status)" = ENV_ERROR ] && [ "$(seq_all)" = "worker:01" ] && [ ! -f .agent-work/units/01-a/done.json ] || fail "U12e: 워커가 만들지 않은 정책 파일이 그 unit 의 검사에서 잡히지 않음(exit $rc, $(status)): $(seq_all)"
# (f) 뒤 unit 만 만들 수 있는 경로는 첫 unit 의 검사 시점에 없다 → 워커 호출 전에 멈춘다
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; set_cfg UNIT_CHECK_POLICY_PATHS "tools/later-rules.txt"
rc="$(run_runner)"
[ "$rc" -eq 1 ] && [ "$(status)" = ENV_ERROR ] && [ ! -s "$MOCK_LOG" ] || fail "U12f: 뒤 unit 만 만들 수 있는 정책 경로가 워커 호출 전에 막히지 않음(exit $rc, $(status)): $(seq_all)"
grep -q "UNIT_CHECK_POLICY_PATHS 의 경로 'tools/later-rules.txt'" "$TMP/run.log" || fail "U12f: 어느 경로가 틀렸는지 로그에 없음"
# 검사를 끄면(미설정) 선언은 보지 않는다 — 설정하지 않은 프로젝트의 흐름은 그대로다
reset_tree; set_cfg UNIT_CHECK_POLICY_PATHS "tools/rulez.txt"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(seq_all)" = "$BASE_SEQ" ] || fail "U12f: UNIT_CHECK_CMD 미설정인데 정책 경로 선언이 흐름을 바꿈(exit $rc): $(seq_all)"
contract_base
reset_tree; fake_pass impl
pass "U12: 다른 unit 의 scope 안 정책 파일 — 선언(UNIT_CHECK_POLICY_PATHS)·명령 문자열에 있으면 변경 시 완료 unit 재검사, 없으면 재검사 없음(문서화된 한계), 없는 경로 선언은 워커 호출 전에 ENV_ERROR(첫 unit 이 만들 파일만 유예)"
smoke_case_done evidence; fi

echo "[SMOKE DONE] tests/smoke-verification-gates.sh — 임시 디렉터리: $TMP"
