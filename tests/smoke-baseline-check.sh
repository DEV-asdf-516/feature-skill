#!/usr/bin/env bash
# =============================================================
# 스모크: 기준선 사전 검사(BASELINE_CHECK)·검사 설정 요약과 필수 검사(REQUIRED_CHECKS)·최종 verify 의 기준선 귀속
# 실제 LLM 호출 없음 (공용 mock CLI: 역할은 스키마로 판별, 모델→CLI 매핑 무관), 임시 fixture 프로젝트
# 파일 경로: tests/smoke-baseline-check.sh
# 사용법: bash tests/smoke-baseline-check.sh   (어디서든 실행 가능)
#
# 공용 준비(fixture 프로젝트·mock·도우미): tests/verification-gates-fixture.sh
# 기준선 사전 검사(기본 켜짐 — 픽스처는 BASELINE_CHECK="0" 고정, 사례가 켠다):
#   B0. 줄 없음 = 켜짐(BASELINE=ENABLED, 첫 모델 호출 전 실행) / 0 = 이른 실행·워커 진입 모두 없음(BASELINE=OFF)
#   B1~B4. TEST_CMD·LINT_CMD 를 따로(TEST 실패 뒤에도 LINT) 명령별 기록. 실패·검사 불가(127·시간 초과)·부산물(파일·index) → 모델 0회 NEED_USER(보존), 통과 → 종전 흐름
#   B5~B6. 첫 유료 호출(검증자) 전 이른 실행 — LINT 만 실패(LINT_CMD 명시, tree·index 불변, 재실행도 같은 정지), 둘 다 실패면 두 명령 FAIL
#   B7. 재사용 신원 — 같은 tree·명령·PATH·ignored 내용의 version 2 PASS 만 이른 실행을 생략, 바뀌거나 digest 를 계산 못 하면 다시, 워커 진입은 늘 다시
#   B8. 깨끗한 기준선 뒤 범위 밖 변경 → 범위 위반(보존), 반복 verify 실패 → TEST_RETRIES_EXHAUSTED
#   V03. 최종 verify 실패의 명령별 기준선 귀속 — 워커 진입 PASS 뒤 그대로 = NEW / PATH 변경·역할 호출 밖 범위 안 편집 = EXTERNAL_UNCERTAIN /
#        ignored 파일 변경 = IGNORED_CHANGED_UNCERTAIN / 워커 진입 FAIL = PRE_EXISTING(면제 없음) / 적용할 기록 없음 = UNKNOWN. 재시도 수·다음 단계는 같고,
#        [BASELINE] 줄·사후 보고서가 미검사 이유(꺼짐·환경 키)를 적는다. 사용자 수용 최종 검사 실패 detail 에도 귀속 줄(수정 턴·재시도·verify 기록 없음)
#   V04. 검사 명령은 pipefail 로 돈다 — false | tail -1 은 기준선·최종 verify 에서 FAIL, UNIT_CHECK 에서 ERROR / 앞 단계의 SIGPIPE는 INCONCLUSIVE(수정 턴 없음)
#   C1~C5. 첫 모델 호출 전 [CHECKS] 요약 한 줄 / 필수 검사 미설정은 모델·검사 0회 ENV_ERROR / 알 수 없는 값 거부 / 설정돼 있으면 종전 흐름, DONE 재실행은 게이트 전에 끝남
# 분할: 아래 묶음마다 run-smokes 의 작업 하나(tests/case-select.sh). 묶음마다 공용 준비를 다시 하고, 사례는 reset_tree 로 서로 독립이다.
# smoke-shards: baseline | verify
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/verification-gates-fixture.sh"
source "$PROJECT_SRC/tests/case-select.sh"

# ===================== 기준선 사전 검사(기본 켜짐) =====================
set_cfg_pipe() { sed -i.bak "s#^$1=.*#$1=\"$2\"#" "$CFG" && rm -f "$CFG.bak"; }   # set_cfg 의 구분자(|)를 값에 쓰는 경우
BREC=.agent-work/baseline-check.json
brec() { jq -r "$1" "$BREC"; }
stage_impl() { printf '{"stage":"impl","test_retries":0,"stale_count":0,"history":[]}\n' > .agent-work/run-state.json; }   # 워커 기준선 없이 impl 부터 — 첫 유료 호출(검증자) 전 지점
pre_tests() { awk '$0 == "worker:01" { exit } $0 == "full-test" { n++ } END { print n + 0 }' "$MOCK_LOG"; }   # 첫 워커 호출 전 기준선 TEST_CMD 실행 수(이른 실행 + 워커 진입 실행)
index_sha() { git ls-files --stage -z | git hash-object --stdin; }
cp "$CFG" "$TMP/config.baseline"   # 픽스처 config(BASELINE_CHECK="0" 고정)

if smoke_case baseline; then
# ===== B0: 기본값 — BASELINE_CHECK 줄이 없으면 켜짐(첫 모델 호출 전 워커 진입 때 실행·BASELINE=ENABLED), 0 이면 아무 데서도 돌지 않고 BASELINE=OFF =====
reset_tree; rm -f "$BREC"; grep -v '^BASELINE_CHECK=' "$TMP/config.baseline" > "$CFG"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(seq_all)" = "full-test|full-lint|$BASE_SEQ" ] \
  || fail "B0: BASELINE_CHECK 줄 없는 config 에서 워커 전 기준선 1회 뒤 종전 흐름 기대(exit $rc, $(status), 호출 $(seq_all))"
grep -q '\[CHECKS\] .* TEST=ENABLED LINT=ENABLED BASELINE=ENABLED | ' "$TMP/run.log" || fail "B0: [CHECKS] 줄에 BASELINE=ENABLED 가 없음: $(grep -F '[CHECKS]' "$TMP/run.log")"
jq -e '.version==5 and .status=="PASS" and .phase=="WORKER_ENTRY" and .commands.test.status=="PASS" and .commands.lint.status=="PASS" and .commands.test.exit_code==0
       and (.env_key|length)==64 and (.ignored_digest|length)==64 and .index_before==.index_after and .tree==.tree_after and (.unverified|length)>0 and .runner_pid>0' "$BREC" >/dev/null \
  || fail "B0: 기준선 기록(version 5)이 계약과 다름: $(cat "$BREC")"
[ "$(cat .agent-work/worker-baseline.tree)" = "$(brec .tree)" ] || fail "B0: 워커 기준선 tree 가 기준선 검사한 tree 와 다름"
reset_tree; rm -f "$BREC"; cp "$TMP/config.baseline" "$CFG"; stage_impl
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(pre_tests)" = 0 ] && [ ! -e "$BREC" ] || fail "B0: BASELINE_CHECK=0 인데 기준선이 돌았음(exit $rc, 호출 $(seq_all))"
grep -q '\[CHECKS\] .* TEST=ENABLED LINT=ENABLED BASELINE=OFF | ' "$TMP/run.log" || fail "B0: [CHECKS] 줄에 BASELINE=OFF 가 없음: $(grep -F '[CHECKS]' "$TMP/run.log")"
grep -q '\[BASELINE\] 기존 실패(TEST_CMD·LINT_CMD)를 검사하지 않았다 — BASELINE_CHECK=0' "$TMP/run.log" || fail "B0: 꺼진 기준선의 verify [BASELINE] 줄이 미검사를 말하지 않음: $(grep -F '[BASELINE]' "$TMP/run.log")"
jq -e '.verification_summary.baseline | .configured == false and .applicable == false and (.unchecked_reason | startswith("BASELINE_CHECK=0"))' .agent-work/post-run-report.json >/dev/null \
  || fail "B0: 꺼진 기준선의 DONE 보고서가 기존 실패 미검사·이유를 적지 않음: $(jq -c '.verification_summary.baseline' .agent-work/post-run-report.json 2>/dev/null)"
pass "B0: 기본값(줄 없음)은 첫 모델 호출 전 기준선 실행·BASELINE=ENABLED, 0 은 이른 실행·워커 진입 모두 없음·BASELINE=OFF"

# ===== B1~B4: 실패·검사 불가·부산물은 모델 0회로 멈추고 아무것도 바꾸지 않는다. 명령마다 결과를 남기고 LINT_CMD 는 TEST_CMD 실패 뒤에도 돈다 =====
reset_tree; set_cfg BASELINE_CHECK 1; rm -f "$BREC"; flag fail-full-test
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = BASELINE_CHECK_FAILED ] && [ "$(llm)" -eq 0 ] && [ "$(seq_all)" = "full-test|full-lint" ] \
  || fail "B1: 기준선 실패에서 모델 0회 BASELINE_CHECK_FAILED·LINT 도 실행 기대(exit $rc, $(reason), 호출 $(seq_all))"
jq -e '.status=="FAIL" and .phase=="WORKER_ENTRY" and .commands.test.status=="FAIL" and .commands.test.exit_code==1 and .commands.lint.status=="PASS"' "$BREC" >/dev/null \
  || fail "B1: 기준선 기록이 TEST FAIL·LINT PASS 가 아님: $(cat "$BREC")"
[ ! -f .agent-work/worker-baseline.tree ] || fail "B1: 기준선 실패인데 워커 기준선 tree 를 기록함"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(seq_all)" = "full-test|full-lint|$BASE_SEQ" ] \
  || fail "B2: 기준선 통과 뒤 종전 흐름 기대(exit $rc, $(status), 호출 $(seq_all))"
[ "$(brec .status)" = PASS ] || fail "B2: 기준선 PASS 기록 없음"
reset_tree; rm -f "$BREC"
set_cfg LINT_CMD "echo generated > src/generated.txt"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = BASELINE_CHECK_BYPRODUCT ] && [ "$(llm)" -eq 0 ] && [ "$(cat src/generated.txt)" = generated ] && [ "$(brec .status)" = BYPRODUCT ] \
  || fail "B3: 검사 부산물에서 모델 0회 BASELINE_CHECK_BYPRODUCT·부산물 보존 기대(exit $rc, $(reason))"
rm -f src/generated.txt; cp "$TMP/config.baseline" "$CFG"; set_cfg BASELINE_CHECK 1; rm -f "$BREC"
reset_tree; set_cfg LINT_CMD "git update-index --chmod=+x src/a.txt"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = BASELINE_CHECK_BYPRODUCT ] && [ "$(llm)" -eq 0 ] && [ "$(git ls-files -s src/a.txt | cut -c1-6)" = 100755 ] \
  && [ "$(brec .status)" = BYPRODUCT ] && [ "$(brec '.index_before != .index_after')" = true ] && [ "$(brec '.tree == .tree_after')" = true ] \
  && jq -r '.detail' .agent-work/run-state.json | grep -q 'git index 변경' || fail "B3b: index 변경에서 BASELINE_CHECK_BYPRODUCT·index 보존 기대(exit $rc, $(reason))"
cp "$TMP/config.baseline" "$CFG"; set_cfg BASELINE_CHECK 1; rm -f "$BREC"
reset_tree; set_cfg TEST_CMD "exit 127"
b4_tree="$(source .claude/skills/feature/scripts/lib/bootstrap.sh && snapshot_worktree_tree)" || fail "B4: 전제 tree 계산 실패"
jq -n --arg t "$b4_tree" '{status:"PASS", tree:$t, test_cmd:"old-test", lint_cmd:"old-lint"}' > "$BREC"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = BASELINE_CHECK_INCONCLUSIVE ] && [ "$(llm)" -eq 0 ] && [ "$(brec .status)" = INCONCLUSIVE ] \
  && [ "$(brec '.commands.test.status + "/" + .commands.test.cause')" = INCONCLUSIVE/exit_127 ] && [ "$(brec .commands.lint.status)" = PASS ] \
  || fail "B4: 검사 불가(exit 127)에서 모델 0회 BASELINE_CHECK_INCONCLUSIVE 기대(exit $rc, $(reason)): $(cat "$BREC")"
cp "$TMP/config.baseline" "$CFG"; set_cfg BASELINE_CHECK 1; rm -f "$BREC"
reset_tree; set_cfg TEST_CMD "sleep 30"
t0=$SECONDS; rc="$(VERIFY_TIMEOUT_SEC=1 run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = BASELINE_CHECK_INCONCLUSIVE ] && [ "$(llm)" -eq 0 ] && [ $((SECONDS - t0)) -lt 25 ] && [ "$(brec .status)" = INCONCLUSIVE ] \
  && [ "$(brec '.commands.test.status + "/" + .commands.test.cause')" = TIMEOUT/watchdog ] && [ "$(brec .commands.lint.status)" = NOT_RUN ] && [ "$(brec .timed_out)" = true ] \
  || fail "B4b: 시간 한도 초과에서 BASELINE_CHECK_INCONCLUSIVE·TEST TIMEOUT·LINT NOT_RUN 기대(exit $rc, $(reason)): $(cat "$BREC" 2>/dev/null)"
cp "$TMP/config.baseline" "$CFG"; rm -f "$BREC" .agent-work/baseline-check/*
pass "B1~B4: 기준선 실패·검사 불가(127·시간 초과)·부산물(파일·index)은 워커 전에 모델 0회로 멈추고(부산물 보존), 명령별 기록, 통과하면 종전 흐름"

# ===== B5~B6: 첫 유료 호출(검증자) 전 이른 실행 — LINT 만 실패(기본 설정), 둘 다 실패, 그대로 재실행해도 같은 정지 =====
reset_tree; grep -v '^BASELINE_CHECK=' "$TMP/config.baseline" > "$CFG"; stage_impl
printf 'BADFMT outside every unit\n' > outside-fmt.txt
set_cfg LINT_CMD "! grep -q BADFMT outside-fmt.txt"
st_before="$(git status --porcelain)"; idx_before="$(index_sha)"
for b5 in 1 2; do
  rc="$(run_runner)"
  [ "$rc" -eq 2 ] && [ "$(reason)" = BASELINE_CHECK_FAILED ] && [ "$(seq_all)" = "full-test" ] && [ "$(llm)" -eq 0 ] && [ ! -e "$MOCK_STATE/validator-calls" ] \
    || fail "B5($b5): LINT 만 실패하는 기준선이 검증자 호출 전 BASELINE_CHECK_FAILED 가 아님(exit $rc, $(reason), 호출 $(seq_all))"
  jq -r '.detail' .agent-work/run-state.json | grep -q '실패하는 검사: LINT_CMD — ' || fail "B5($b5): 정지 사유가 LINT_CMD 를 가리키지 않음: $(jq -r .detail .agent-work/run-state.json)"
  jq -e '.status=="FAIL" and .phase=="EARLY" and .commands.test.status=="PASS" and .commands.lint.status=="FAIL" and .commands.lint.exit_code==1' "$BREC" >/dev/null \
    || fail "B5($b5): 이른 실행 기록이 다름: $(cat "$BREC")"
  [ "$(git status --porcelain)" = "$st_before" ] && [ "$(index_sha)" = "$idx_before" ] && grep -q BADFMT outside-fmt.txt || fail "B5($b5): 기준선 정지가 작업 트리·index 를 바꿈"
done
flag fail-full-test
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = BASELINE_CHECK_FAILED ] && [ "$(seq_all)" = "full-test" ] \
  && jq -e '.commands.test.status=="FAIL" and .commands.test.exit_code==1 and .commands.lint.status=="FAIL" and .commands.lint.exit_code==1' "$BREC" >/dev/null \
  && jq -r '.detail' .agent-work/run-state.json | grep -q '실패하는 검사: TEST_CMD LINT_CMD — ' || fail "B6: 둘 다 실패에서 두 명령 모두 FAIL 기록 기대(exit $rc, $(reason)): $(cat "$BREC")"
rm -f outside-fmt.txt; cp "$TMP/config.baseline" "$CFG"; rm -f "$BREC"
pass "B5~B6: 이른 실행 — LINT 만 실패해도 검증자 전 모델 0회 정지(LINT_CMD 명시, tree·index 불변, 재실행도 같은 정지), 둘 다 실패면 두 명령 모두 FAIL·exit 기록"

# ===== B7: 재사용 신원 — 같은 입력이면 이른 실행만 생략, 바뀐 tree·명령·PATH·ignored 내용·계산 못 한 digest 는 다시, 워커 진입은 늘 다시 =====
IGN=.claude/smoke-ignored-input.txt
reset_tree; set_cfg BASELINE_CHECK 1; rm -f "$BREC"; printf 'aaaa\n' > "$IGN"; stage_impl
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(pre_tests)" = 2 ] || fail "B7: 기록 없는 첫 실행이 이른 실행 + 워커 진입 실행이 아님(exit $rc, 호출 $(seq_all))"
reset_tree; stage_impl
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(pre_tests)" = 1 ] && grep -q '기준선 사전 검사 생략' "$TMP/run.log" && [ "$(brec .phase)" = WORKER_ENTRY ] && [ "$(brec .status)" = PASS ] \
  || fail "B7: 같은 입력에서 이른 실행만 생략하고 워커 진입은 다시 돌아 WORKER_ENTRY 로 기록돼야 함(exit $rc, 호출 $(seq_all), 단계 $(brec .phase))"
cp "$BREC" "$TMP/baseline.keep"
b7() { # 사례 — 직전 PASS 기록(같은 입력)을 되살린 뒤 한 입력만 바꾼 실행에서 이른 실행이 다시 돌아야 한다
  rc="$(run_runner)"
  [ "$rc" -eq 0 ] && [ "$(pre_tests)" = 2 ] || fail "B7 $1: 바뀐 입력에서 이른 실행이 다시 돌지 않음(exit $rc, 호출 $(seq_all))"
  reset_tree; stage_impl; cp "$TMP/baseline.keep" "$BREC"
}
reset_tree; stage_impl; cp "$TMP/baseline.keep" "$BREC"; printf 'pre-existing note\n' > notes-untracked.txt; b7 tree; rm -f notes-untracked.txt
jq '.commands.test.command = "old-test"' "$TMP/baseline.keep" > "$BREC"; b7 command
rc="$(PATH="$PATH:/nonexistent-baseline-smoke" run_runner)"
[ "$rc" -eq 0 ] && [ "$(pre_tests)" = 2 ] || fail "B7 PATH: 바뀐 PATH 에서 이른 실행이 다시 돌지 않음(exit $rc, 호출 $(seq_all))"
reset_tree; stage_impl; cp "$TMP/baseline.keep" "$BREC"
printf 'bbbb\n' > "$IGN"; b7 ignored-content; printf 'aaaa\n' > "$IGN"
chmod 000 "$IGN"
rc="$(run_runner)"; chmod 644 "$IGN"
[ "$rc" -eq 0 ] && [ "$(pre_tests)" = 2 ] && [ "$(brec .ignored_digest)" = null ] && [ "$(brec .ignored_digest_note)" != null ] \
  || fail "B7 digest 불가: 계산 못 한 digest 에서 이른 실행이 다시 돌고 null·사유가 기록돼야 함(exit $rc, 호출 $(seq_all)): $(cat "$BREC")"
reset_tree; stage_impl
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(pre_tests)" = 2 ] || fail "B7 null 기록: digest 가 null 인 PASS 기록을 재사용함(호출 $(seq_all))"
reset_tree; stage_impl; jq '.version = 1' "$TMP/baseline.keep" > "$BREC"; b7 old-version
jq '.status = "FAIL"' "$TMP/baseline.keep" > "$BREC"; b7 fail-record
rm -f "$IGN" "$BREC"; cp "$TMP/config.baseline" "$CFG"
pass "B7: 이른 실행은 tree·명령·PATH·ignored 내용 digest 가 모두 같은 version 2 PASS 만 재사용, 바뀌거나 계산 못 하면 다시, 워커 진입은 늘 다시(WORKER_ENTRY 기록)"

# ===== B8: 기준선 뒤의 기존 게이트 — 깨끗한 기준선 뒤 범위 밖 변경은 SCOPE_VIOLATION(보존), 워커가 만든 verify 실패가 남으면 TEST_RETRIES_EXHAUSTED(DONE 아님) =====
reset_tree; set_cfg BASELINE_CHECK 1; rm -f "$BREC"; flag worker-01-outside
rc="$(run_runner)"
case "$(reason)" in SCOPE_VIOLATION|UNIT_SCOPE_VIOLATION) ;; *) fail "B8: 범위 밖 변경에서 범위 위반 정지 기대(exit $rc, $(reason), 호출 $(seq_all))";; esac
[ "$rc" -eq 2 ] && [ "$(seq_all | cut -d'|' -f1-3)" = "full-test|full-lint|worker:01" ] && grep -q 'outside the feature scope' outside-scope.txt \
  || fail "B8: 기준선 PASS 뒤 범위 밖 변경이 보존된 채 멈추지 않음(exit $rc, 호출 $(seq_all))"
rm -f outside-scope.txt
reset_tree; set_cfg BASELINE_CHECK 1; rm -f "$BREC"; set_cfg TEST_CMD "! grep -q 'impl 01' src/a.txt"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = TEST_RETRIES_EXHAUSTED ] && [ "$(status)" != DONE ] && [ "$(seq_all | cut -d'|' -f1)" = full-lint ] && [ "$(calls verify-fix)" -ge 1 ] \
  || fail "B8: 워커가 만든 verify 실패가 남는데 TEST_RETRIES_EXHAUSTED 가 아님(exit $rc, $(status)/$(reason), 호출 $(seq_all))"
jq -r '.detail' .agent-work/run-state.json | grep -qF '[ATTRIBUTION] TEST_CMD FAIL → NEW:' \
  || fail "B8: TEST_RETRIES_EXHAUSTED detail 에 명령별 귀속(NEW)이 없음: $(jq -r '.detail' .agent-work/run-state.json)"
cp "$TMP/config.baseline" "$CFG"; rm -f "$BREC"
pass "B8: 깨끗한 기준선 뒤 범위 밖 변경은 보존된 채 범위 위반 정지, 반복되는 verify 실패는 TEST_RETRIES_EXHAUSTED(DONE 아님)"

# ===================== 검사 설정 요약 · 필수 검사 =====================
# ===== C1: 첫 모델 호출 전에 유효 설정 한 줄 — 미설정은 SKIPPED, 필수 없음 =====
grep -q '\[CHECKS\] UNIT_CHECK=SKIPPED FAST_CHECK=SKIPPED RISK_VERIFY=SKIPPED TEST=ENABLED LINT=ENABLED BASELINE=ENABLED | REQUIRED_CHECKS=(없음)' "$TMP/run.log" \
  || fail "C1: 설정 줄 없는 config 실행에 [CHECKS] 요약이 없거나 값이 다름: $(grep -F '[CHECKS]' "$TMP/run.log")"
[ "$(grep -cF '[CHECKS]' "$TMP/run.log")" -eq 1 ] || fail "C1: [CHECKS] 요약이 한 실행에 한 번이 아님"
pass "C1: [CHECKS] 요약 — 실행당 1회(첫 모델 호출 전인지는 C2 의 0회 정지가 보인다), 미설정은 SKIPPED, REQUIRED_CHECKS 없음 표시"
smoke_case_done baseline; fi

if smoke_case verify; then
# ===== V03: 최종 verify 실패의 명령별 기준선 귀속 — 기록된 상태·신원·역할 호출 tree 만 근거, 재시도 수·다음 단계는 귀속과 무관하게 같다 =====
# 픽스처: LINT 는 워커가 쓴 'impl 01' 이 있고 verify 수정('verify fix')이 없을 때만 실패 — 워커 진입 기준선은 PASS, 첫 최종 verify 는 LINT_CMD FAIL, 수정 턴 뒤 통과.
# 1차 실행은 위험도 검증 오류(RISK_VERIFY_ERROR)로 승인 뒤 verify 앞에서 멈추고, 그 사이에 한 입력만 바꾼 2차 실행이 최종 verify 를 돈다.
V03_LINT="echo full-lint >> $TMP/calls.log; ! grep -q 'impl 01' src/a.txt || grep -q 'verify fix' src/a.txt"
V03_SEQ="risk|full-test|full-lint|verify-fix|reviewer|risk|full-test|full-lint"
v03_stop() { # 워커 진입 기준선 PASS → 워커·리뷰 승인 → verify 앞에서 멈춤
  reset_tree; rm -f "$BREC"; set_cfg BASELINE_CHECK 1; set_cfg_pipe LINT_CMD "$V03_LINT"; set_cfg RISK_VERIFY_CMD "tools/risk.sh"; rmode error
  rc="$(run_runner)"
  [ "$rc" -eq 2 ] && [ "$(reason)" = RISK_VERIFY_ERROR ] && [ "$(seq_all)" = "full-test|full-lint|worker:01|test-01|worker:02|test-02|reviewer|risk" ] \
    && [ "$(brec .phase)" = WORKER_ENTRY ] && [ "$(brec .status)" = PASS ] || fail "V03 $1: 픽스처 — 워커 진입 PASS 뒤 verify 앞에서 멈추지 않음(exit $rc, $(reason), 호출 $(seq_all))"
  rmode low
}
v03_check() { # 사례 기대-귀속 기대-호출순서 — 2차 실행(rc 는 호출자가 받는다)의 귀속이 진단·기록에 실리고 재시도 수·다음 단계는 같다
  local vh=.agent-work/reviews/verify.history.jsonl diag
  [ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(seq_all)" = "$3" ] && [ "$(jq -r '.test_retries' .agent-work/run-state.json)" = 1 ] \
    || fail "V03 $1: 귀속과 무관하게 수정 턴 1회 → 재리뷰 → 재검증 → DONE 이어야 함(exit $rc, $(status)/$(reason), 호출 $(seq_all), 재시도 $(jq -r '.test_retries' .agent-work/run-state.json))"
  [ "$(jq -sr '[.[].status] | join(",")' "$vh")" = "FAIL,PASS" ] \
    && jq -se --arg r "$2" '.[0] | (.attribution | length) == 1 and .attribution[0].command == "LINT_CMD" and .attribution[0].result == $r
        and (.tree | length) > 0 and (.ownership_established | type) == "boolean" and (.baseline | has("unchecked_reason"))' "$vh" >/dev/null \
    && jq -se '.[1].attribution == []' "$vh" >/dev/null || fail "V03 $1: verify 기록의 귀속이 $2 가 아님: $(jq -sc '[.[] | {status, tree, ownership_established, attribution}]' "$vh")"
  diag="$(cat "$MOCK_STATE/verifyfix-log-path")"
  case "$diag" in *.diag.log) ;; *) fail "V03 $1: 수정 턴에 진단 묶음(.diag.log)이 아닌 $diag 를 넘김";; esac
  grep -qF "[ATTRIBUTION] LINT_CMD FAIL → $2:" "$diag" && grep -qF -- '----- raw output (' "$diag" && grep -qF "[ATTRIBUTION] LINT_CMD FAIL → $2:" "$TMP/run.log" \
    || fail "V03 $1: 수정 턴 진단 묶음·live 로그에 귀속 $2 가 없거나 원본 출력 절이 없음: $(grep -F '[ATTRIBUTION]' "$diag" "$TMP/run.log")"
}
v03_stop new; rc="$(run_runner)"; v03_check new NEW "$V03_SEQ"
jq -se '.[0].ownership_established == true' .agent-work/reviews/verify.history.jsonl >/dev/null || fail "V03 new: 역할 호출만으로 이어진 tree 인데 소유가 확인되지 않음"
grep -q '\[BASELINE\] 워커 진입 기준선 PASS(WORKER_ENTRY, ' "$TMP/run.log" || fail "V03 new: [BASELINE] 줄이 워커 진입 PASS 를 말하지 않음: $(grep -F '[BASELINE]' "$TMP/run.log")"
jq -e '.verification_summary.baseline | .applicable == true and .status == "PASS" and .unchecked_reason == null' .agent-work/post-run-report.json >/dev/null \
  && jq -e '[.failure_analysis[] | select(.type == "FINAL_VERIFY_FAILURE") | .attribution[0][0].result] == ["NEW"]' .agent-work/post-run-report.json >/dev/null \
  || fail "V03 new: 보고서의 기준선 고지·최종 verify 실패 귀속이 다름: $(jq -c '{b: .verification_summary.baseline, f: [.failure_analysis[] | select(.type == "FINAL_VERIFY_FAILURE")]}' .agent-work/post-run-report.json)"
v03_stop path; rc="$(PATH="$PATH:/nonexistent-v03-smoke" run_runner)"; v03_check path EXTERNAL_UNCERTAIN "$V03_SEQ"
grep -q '\[BASELINE\] 기존 실패(TEST_CMD·LINT_CMD)를 검사하지 않았다 — 환경 키(명령에 상속된 환경 변수의 sha256)가 기준선 기록과 다르다' "$TMP/run.log" \
  || fail "V03 path: 바뀐 PATH 에서 [BASELINE] 줄이 미검사·환경 키를 말하지 않음: $(grep -F '[BASELINE]' "$TMP/run.log")"
grep -qF '[ATTRIBUTION] LINT_CMD FAIL → EXTERNAL_UNCERTAIN: 외부 변경 — 환경 키' "$TMP/run.log" || fail "V03 path: 귀속 줄이 환경 키 변경을 말하지 않음"
jq -e '.verification_summary.baseline | .applicable == true and (.unchecked_reason | startswith("환경 키"))' .agent-work/post-run-report.json >/dev/null \
  || fail "V03 path: PATH 가 바뀐 DONE 보고서가 기존 실패 미검사·이유를 적지 않음: $(jq -c '.verification_summary.baseline' .agent-work/post-run-report.json)"
v03_stop edit; echo "edited while no role call ran" >> src/b.txt; rc="$(run_runner)"; v03_check edit EXTERNAL_UNCERTAIN "reviewer|$V03_SEQ"
jq -se '.[0].ownership_established == false' .agent-work/reviews/verify.history.jsonl >/dev/null \
  && grep -qF '기록된 역할 호출이 덮지 않은 변경' "$(cat "$MOCK_STATE/verifyfix-log-path")" || fail "V03 edit: 범위 안이지만 역할 호출 밖 편집이 소유 확인으로 처리됨"
v03_stop ignored; printf 'changed between runs\n' > .claude/v03-ignored-input.txt; rc="$(run_runner)"; rm -f .claude/v03-ignored-input.txt
v03_check ignored IGNORED_CHANGED_UNCERTAIN "$V03_SEQ"
v03_stop pre-existing; jq '.status = "FAIL" | .commands.lint.status = "FAIL" | .commands.lint.exit_code = 1' "$BREC" > "$BREC.tmp" && mv "$BREC.tmp" "$BREC"   # 워커 진입 FAIL 기록(실제 FAIL 은 워커 기준선을 남기지 않는다)
rc="$(run_runner)"; v03_check pre-existing PRE_EXISTING "$V03_SEQ"
grep -qF '면제하지 않는다' "$(cat "$MOCK_STATE/verifyfix-log-path")" && grep -qF '같은지·악화됐는지·추가로 새로 생겼는지는 기록으로 확인할 수 없다' "$TMP/run.log" \
  || fail "V03 pre-existing: 기존 실패 귀속이 관계 불확실·면제 없음을 말하지 않음"
v03_stop unknown; rm -f "$BREC"; rc="$(run_runner)"; v03_check unknown UNKNOWN "$V03_SEQ"
grep -q '\[BASELINE\] 기존 실패(TEST_CMD·LINT_CMD)를 검사하지 않았다 — 기준선 기록(baseline-check.json)이 없거나' "$TMP/run.log" || fail "V03 unknown: 기록 없음의 [BASELINE] 줄이 다름"
# 사용자 수용(ACCEPT_CURRENT) 최종 검사 실패 — detail 에 명령별 귀속, 수정 턴·재시도·verify 기록 없음
reset_tree; rm -f "$BREC"; set_cfg BASELINE_CHECK 1; set_cfg_pipe LINT_CMD "$V03_LINT"; flag review-rc-always
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_ESCALATION ] && [ "$(brec .phase)" = WORKER_ENTRY ] || fail "V03 수용: 픽스처 — 리뷰 교착 대기가 아님(exit $rc, $(reason), 호출 $(seq_all))"
jq -c '.resolutions |= map({issue_id, action: "ACCEPT_CURRENT"})' .agent-work/review-resolution.template.json > "$TMP/v03-accept.json"
rc="$(run_runner --review-resolution "$TMP/v03-accept.json")"
[ "$rc" -eq 2 ] && [ "$(reason)" = USER_ACCEPTANCE_VERIFY_FAILED ] && [ "$(seq_all)" = "full-test|full-lint" ] && [ "$(jq -r '.test_retries' .agent-work/run-state.json)" = 0 ] \
  && [ ! -e .agent-work/reviews/verify.history.jsonl ] || fail "V03 수용: 수정 턴·재시도·verify 기록 없는 USER_ACCEPTANCE_VERIFY_FAILED 가 아님(exit $rc, $(reason), 호출 $(seq_all))"
jq -r '.detail' .agent-work/run-state.json | grep -qF '[ATTRIBUTION] LINT_CMD FAIL → ' && grep -qF '[ATTRIBUTION] LINT_CMD FAIL → ' "$TMP/run.log" \
  || fail "V03 수용: USER_ACCEPTANCE_VERIFY_FAILED detail·live 로그에 명령별 귀속이 없음: $(jq -r '.detail' .agent-work/run-state.json)"
rm -f .agent-work/review-escalation-resume.json .agent-work/review-resolutions.jsonl .agent-work/review-resolution.template.json .agent-work/user-acceptance.json "$BREC"
rm -rf .agent-work/reviews/review-escalations; cp "$TMP/config.baseline" "$CFG"
pass "V03: 최종 verify 실패의 명령별 귀속 — NEW / 외부 변경(PATH·역할 호출 밖 편집) 불확실 / ignored 변경 불확실 / 기존 실패(관계 불확실·면제 없음) / 알 수 없음, 재시도 수·다음 단계 불변, [BASELINE]·보고서의 미검사 이유, 사용자 수용 검사 실패 detail 의 귀속"

# ===== V04: 검사 명령은 pipefail 로 돈다 — 뒤쪽 필터의 성공이 앞 단계 실패를 PASS 로 만들지 않고, SIGPIPE 로 끝난 단계는 실패가 아니라 검사 불가다 =====
reset_tree; set_cfg BASELINE_CHECK 1; set_cfg_pipe LINT_CMD "false | tail -1"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = BASELINE_CHECK_FAILED ] && [ "$(llm)" -eq 0 ] && [ "$(seq_all)" = "full-test" ] \
  || fail "V04a: 기준선 false | tail -1 에서 모델 0회 BASELINE_CHECK_FAILED 기대(exit $rc, $(reason), 호출 $(seq_all))"
jq -e '.status=="FAIL" and .commands.test.status=="PASS" and .commands.lint.status=="FAIL" and .commands.lint.exit_code==1' .agent-work/baseline-check.json >/dev/null \
  || fail "V04a: 기준선 기록이 LINT FAIL(exit 1)이 아님: $(cat .agent-work/baseline-check.json)"
# yes 는 실행 환경에 따라 끊긴 파이프를 exit 1로 보고하기도 한다.
# 앞 단계만 SIGPIPE로 종료하고 뒤 단계는 성공시켜 pipefail과 신호 분류를 함께 검증한다.
signal_pipe="python3 -c 'import signal; signal.signal(signal.SIGPIPE, signal.SIG_DFL); signal.raise_signal(signal.SIGPIPE)' | cat"
rm -f .agent-work/baseline-check.json; set_cfg_pipe LINT_CMD "$signal_pipe"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = BASELINE_CHECK_INCONCLUSIVE ] && [ "$(llm)" -eq 0 ] \
  || fail "V04b: 기준선 SIGPIPE에서 모델 0회 BASELINE_CHECK_INCONCLUSIVE 기대(exit $rc, $(reason))"
jq -e '.status=="INCONCLUSIVE" and .commands.lint.status=="INCONCLUSIVE" and .commands.lint.cause=="signal" and .commands.lint.exit_code==141' .agent-work/baseline-check.json >/dev/null \
  || fail "V04b: 기준선 기록이 LINT INCONCLUSIVE(signal, exit 141)가 아님: $(cat .agent-work/baseline-check.json)"
cp "$TMP/config.baseline" "$CFG"; rm -f .agent-work/baseline-check.json .agent-work/baseline-check/*
reset_tree; flag fail-lint
set_cfg_pipe LINT_CMD "echo full-lint >> $TMP/calls.log; if [ -f $MOCK_STATE/fail-lint ]; then rm -f $MOCK_STATE/fail-lint; false | tail -1; fi"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(seq_all)" = "$BASE_SEQ|verify-fix|reviewer|full-test|full-lint" ] \
  || fail "V04c: 최종 verify 의 false | tail -1 이 실패(worker-fix → 재리뷰 → 재검증)로 처리되지 않음(exit $rc, $(status), 호출 $(seq_all))"
[ "$(jq -sr '[.[] | "\(.status):\(.exit_code)"] | join(",")' .agent-work/reviews/verify.history.jsonl)" = "FAIL:1,PASS:0" ] \
  || fail "V04c: verify 기록이 FAIL(exit 1) → PASS 가 아님: $(jq -sc '.' .agent-work/reviews/verify.history.jsonl)"
reset_tree; set_cfg_pipe LINT_CMD "echo full-lint >> $TMP/calls.log; $signal_pipe"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = VERIFY_INCONCLUSIVE ] && [ "$(seq_all)" = "$BASE_SEQ" ] && [ "$(calls verify-fix)" -eq 0 ] \
  || fail "V04d: 최종 verify의 SIGPIPE가 worker-fix 없는 VERIFY_INCONCLUSIVE 가 아님(exit $rc, $(reason), 호출 $(seq_all))"
jq -e '.test_retries==0' .agent-work/run-state.json >/dev/null || fail "V04d: 검사 불가가 수정 한도를 소모함: $(jq -c '.test_retries' .agent-work/run-state.json)"
jq -se 'length==1 and (.[0] | .status=="INCONCLUSIVE" and .cause=="signal" and .exit_code==141)' .agent-work/reviews/verify.history.jsonl >/dev/null \
  || fail "V04d: verify 기록이 INCONCLUSIVE(signal, exit 141) 한 건이 아님: $(jq -sc '.' .agent-work/reviews/verify.history.jsonl)"
reset_tree; set_cfg_pipe UNIT_CHECK_CMD "false | tail -1"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECK_ERROR ] && [ "$(seq_all)" = "worker:01" ] || fail "V04e: UNIT_CHECK_CMD false | tail -1 이 UNIT_CHECK_ERROR 가 아님(exit $rc, $(reason), 호출 $(seq_all))"
[ "$(urec 01-a .status)" = ERROR ] && [ "$(urec 01-a .kind)" = NO_DIAGNOSTICS ] && [ "$(urec 01-a .exit_code)" = 1 ] && [ ! -f .agent-work/units/01-a/done.json ] \
  || fail "V04e: 엔진 기록이 ERROR/NO_DIAGNOSTICS(exit 1)가 아님: $(cat .agent-work/units/01-a/unit-check/last.json)"
cp "$TMP/config.baseline" "$CFG"
pass "V04: pipefail — 앞 단계 실패는 기준선·최종 verify 에서 FAIL(평범한 통과 명령은 그대로 통과), SIGPIPE 로 끝난 단계는 INCONCLUSIVE(수정 턴·한도 차감 없음), 검사 엔진은 PASS 가 아닌 ERROR"

# ===== C2: 필수 검사 미설정 → 모델·검사 명령 0회 ENV_ERROR =====
reset_tree; set_cfg REQUIRED_CHECKS "UNIT_CHECK RISK_VERIFY"; set_cfg RISK_VERIFY_CMD "tools/risk.sh"
rc="$(run_runner)"
[ "$rc" -eq 1 ] && [ "$(status)" = ENV_ERROR ] || fail "C2: ENV_ERROR(exit 1) 기대(exit $rc, $(status)/$(reason))"
[ -z "$(seq_all)" ] || fail "C2: 필수 검사 미설정인데 모델·검사 명령이 호출됨: $(seq_all)"
grep -q '필수 검사 미설정: UNIT_CHECK_CMD — ' "$TMP/run.log" || fail "C2: 미설정 필수 검사 이름이 안내되지 않음"
grep -q '필수 검사 미설정:.*RISK_VERIFY_CMD' "$TMP/run.log" && fail "C2: 설정된 RISK_VERIFY 를 미설정으로 보고함"
grep -q '\[CHECKS\] UNIT_CHECK=SKIPPED FAST_CHECK=SKIPPED RISK_VERIFY=ENABLED .*REQUIRED_CHECKS=UNIT_CHECK RISK_VERIFY' "$TMP/run.log" || fail "C2: 멈추기 전 [CHECKS] 요약이 없음"
pass "C2: 필수 검사(UNIT_CHECK) 미설정 → 모델·검사 명령 0회 ENV_ERROR, 빠진 명령 이름 안내"

# ===== C3: 알 수 없는 값은 무시하지 않는다 =====
reset_tree; set_cfg REQUIRED_CHECKS "UNIT_CHEK"
rc="$(run_runner)"
[ "$rc" -eq 1 ] && [ "$(status)" = ENV_ERROR ] && [ -z "$(seq_all)" ] || fail "C3: 오타 값에서 0회 ENV_ERROR 가 아님(exit $rc, $(status), 호출 $(seq_all))"
grep -q 'REQUIRED_CHECKS 에 알 수 없는 값: UNIT_CHEK' "$TMP/run.log" || fail "C3: 알 수 없는 값 안내가 없음"
pass "C3: REQUIRED_CHECKS 오타 → 0회 ENV_ERROR"

# ===== C4: 필수 검사가 설정돼 있으면 종전 흐름 / C5: DONE 재실행은 게이트 전에 끝난다 =====
reset_tree; set_cfg REQUIRED_CHECKS "UNIT_CHECK"; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "C4: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "worker:01|ucheck:01|test-01|worker:02|ucheck:02|test-02|reviewer|full-test|full-lint" ] || fail "C4: 호출 순서 불일치: $(seq_all)"
grep -q '\[CHECKS\] UNIT_CHECK=ENABLED FAST_CHECK=SKIPPED RISK_VERIFY=SKIPPED TEST=ENABLED LINT=ENABLED BASELINE=OFF | REQUIRED_CHECKS=UNIT_CHECK' "$TMP/run.log" || fail "C4: [CHECKS] 요약 값이 다름"
set_cfg UNIT_CHECK_CMD ""
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ -z "$(seq_all)" ] || fail "C5: DONE 재실행이 필수 검사 게이트에 걸림(exit $rc, $(status), 호출 $(seq_all))"
grep -qF '[CHECKS]' "$TMP/run.log" && fail "C5: DONE 재실행에서 [CHECKS] 요약이 출력됨(게이트 전에 끝나야 한다)"
pass "C4: 필수 검사 설정됨 → 종전 흐름·ENABLED 표시 / C5: DONE 재실행은 게이트 전에 모델 0회 종료"
smoke_case_done verify; fi

echo "[SMOKE DONE] tests/smoke-baseline-check.sh — 임시 디렉터리: $TMP"
