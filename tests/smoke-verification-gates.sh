#!/usr/bin/env bash
# =============================================================
# 스모크: 결정론적 검증 게이트 — Unit 정적 검사(UNIT_CHECK_CMD) · 위험도별 추가 검증(RISK_VERIFY_CMD) · DONE 뒤 사후 분석 보고서(post-run-report.json)
# 실제 LLM 호출 없음 (공용 mock CLI: 역할은 스키마로 판별, 모델→CLI 매핑 무관), 임시 fixture 프로젝트
# 파일 경로: tests/smoke-verification-gates.sh
# 사용법: bash tests/smoke-verification-gates.sh   (어디서든 실행 가능)
#
# fixture 프로젝트는 자기 검사 스크립트(tools/unit-check.sh — 변경 파일의 금지 토큰, tools/risk.sh — 위험도 판정 + 추가 검증)를 갖는다. 하네스에는 그 규칙이 없다.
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
# 기준선 사전 검사(기본 켜짐 — 픽스처는 BASELINE_CHECK="0" 고정, 사례가 켠다):
#   B0. 줄 없음 = 켜짐(BASELINE=ENABLED, 첫 모델 호출 전 실행) / 0 = 이른 실행·워커 진입 모두 없음(BASELINE=OFF)
#   B1~B4. TEST_CMD·LINT_CMD 를 따로(TEST 실패 뒤에도 LINT) 명령별 기록. 실패·검사 불가(127·시간 초과)·부산물(파일·index) → 모델 0회 NEED_USER(보존), 통과 → 종전 흐름
#   B5~B6. 첫 유료 호출(검증자) 전 이른 실행 — LINT 만 실패(LINT_CMD 명시, tree·index 불변, 재실행도 같은 정지), 둘 다 실패면 두 명령 FAIL
#   B7. 재사용 신원 — 같은 tree·명령·PATH·ignored 내용의 version 2 PASS 만 이른 실행을 생략, 바뀌거나 digest 를 계산 못 하면 다시, 워커 진입은 늘 다시
#   B8. 깨끗한 기준선 뒤 범위 밖 변경 → 범위 위반(보존), 반복 verify 실패 → TEST_RETRIES_EXHAUSTED
#   V03. 최종 verify 실패의 명령별 기준선 귀속 — 워커 진입 PASS 뒤 그대로 = NEW / PATH 변경·역할 호출 밖 범위 안 편집 = EXTERNAL_UNCERTAIN /
#        ignored 파일 변경 = IGNORED_CHANGED_UNCERTAIN / 워커 진입 FAIL = PRE_EXISTING(면제 없음) / 적용할 기록 없음 = UNKNOWN. 재시도 수·다음 단계는 같고,
#        [BASELINE] 줄·사후 보고서가 미검사 이유(꺼짐·환경 키)를 적는다. 사용자 수용 최종 검사 실패 detail 에도 귀속 줄(수정 턴·재시도·verify 기록 없음)
#   V04. 검사 명령은 pipefail 로 돈다 — false | tail -1 은 기준선·최종 verify 에서 FAIL, UNIT_CHECK 에서 ERROR / yes | head -1(SIGPIPE)은 INCONCLUSIVE(수정 턴 없음)
# 위험도별 추가 검증:
#   R2. LOW → 추가 검사 없이 통과 / R3. HIGH → 프로젝트가 정한 추가 검사 실행 / R4. 위반이 남으면 TEST_CMD·DONE 차단, 재실행도 모델 0회(무한 재시도 없음)
#   R5. 위반 → 기존 worker-fix → 리뷰어 재승인 → 재검증 → DONE / R6. UNKNOWN·결과 없음·needs_human 은 LOW 로 간주하지 않는다
#   R7. 실행 오류는 위반과 다르다(워커 0회) / R8. 검증이 소스·index 를 바꾸면 차단, 바뀐 코드는 재리뷰를 지난다(index 는 되돌리기 전 재실행 차단) / R9. 코드가 바뀌어 재승인되면 검증도 다시 한다
#   R10. checks 에 FAIL 이 있는데 exit 0 → 통과도 코드 위반도 아닌 결과 계약 오류(RESULT_INCONSISTENT), checks·reasons 형식 오류 → RESULT_INVALID
#   R11. 같은 초에 verify 가 두 번 돌아도 최종 테스트 로그 경로가 겹치지 않는다(append-only 기록이 가리키는 앞선 로그 보존)
# DONE 뒤 분석:
#   D1~D12. 보고서 생성 · usage 집계와 숫자 일치 · reported/estimated 구분 · 미관측 ≠ 0 · 실패 없으면 RCA 없음 · 반복 오류 후보에 근거 · 근거 없으면 후보 없음 ·
#           재생성해도 같은 내용 · 생성 실패해도 DONE · 프로덕션 파일·승인 지문 불변 · DONE 재실행 = 모델·검증 명령 0회 · 완료 알림 중복 없음
#   D13. 손상된 실행 기록(JSONL)은 조용히 빠지지 않는다 — record_integrity 와 해당 집계의 corrupt_records 로 드러난다(미관측과 구분)
#   D14. usage.jsonl 이 손상돼도 보고서는 생성된다 — 읽힌 줄만의 하한값임을 밝히고(unreadable_usage_records·totals_are_lower_bound), 빠진 줄을 0 달러로 세지 않는다
#   D15. native 요청 중 원본 저장소 변경 경고(native-agent/origin-changes.jsonl)는 failure_analysis 의 NATIVE_ORIGIN_CHANGED 로 집계된다
#   D16. 부모 오케스트레이터 원장(parent-usage.jsonl) 없음 → main_orchestrator·기존 cost_summary 값 불변 + parent·optimization_settings·role_prompt_delivery / 있음 → 부모 블록, 자식 합계 불변
# =============================================================
set -u
export FEATURE_NATIVE_CONTINUATION=manual   # 이 파일은 결과 뒤 재실행을 직접 몬다 — 자동 재개 감시자(native-continuation.sh)는 tests/smoke-native-continuation.sh 가 본다
unset NTFY_TOPIC NTFY_TOKEN   # 사용자 셸의 알림 설정이 DONE 사례에서 실제 발송으로 이어지지 않게 한다(D 사례만 mock curl 로 명시 설정)
unset CLAUDE_CODE_SESSION_ID CLAUDE_CONFIG_DIR   # 직접 실행해도 실제 Claude Code 세션을 결속하거나 그 전사를 읽지 않게 한다(D16 은 결속 없음이 전제)
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-verification-gates-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks"
TMP="$(cd "$TMP" && pwd -P)"
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/run.log" ] || tail -25 "$TMP/run.log" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

# --- fixture 프로젝트: 스킬 복사 + CHANGE_ME 채움 ---
mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" && config_fixture_reset "$TMP/repo/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
RUNTIME_LIB="$TMP/repo/.claude/skills/feature/scripts/lib/runtime.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^TEST_CMD=.*|TEST_CMD=\"$TMP/bin/full-test\"|; s|^LINT_CMD=.*|LINT_CMD=\"echo full-lint >> $TMP/calls.log\"|" "$CFG" && rm -f "$CFG.bak"
printf '%s\n' '#!/usr/bin/env bash' 'echo full-test >> "$MOCK_LOG"' '[ ! -f "$MOCK_STATE/fail-full-test" ] || { rm -f "$MOCK_STATE/fail-full-test"; echo "full test failed"; exit 1; }' > "$TMP/bin/full-test"
printf '%s\n' '#!/usr/bin/env bash' 'echo ntfy >> "$MOCK_LOG"' 'cat > /dev/null' 'printf 200' > "$TMP/bin/curl-mock"
chmod +x "$TMP/bin/full-test" "$TMP/bin/curl-mock"
for v in FAST_CHECK_CMD UNIT_CHECK_CMD RISK_VERIFY_CMD UNIT_CHECK_POLICY_PATHS; do
  grep -q "^$v=\"\"\$" "$CFG" || fail "픽스처: 소스 config.sh 의 $v 기본값이 빈 값(미설정)이 아님"
done
set_cfg() { sed -i.bak "s|^$1=.*|$1=\"$2\"|" "$CFG" && rm -f "$CFG.bak"; }   # VAR value
cd "$TMP/repo" || exit 1
git init -q
printf '.agent-work/\n.claude/\n' > .gitignore
mkdir -p src tools && echo "a base" > src/a.txt && echo "b base" > src/b.txt && echo "rule set v1" > tools/rules.txt

# fixture 프로젝트의 Unit 정적 검사: 변경 파일 목록(UNIT_CHECK_CHANGED_FILES)의 파일에서 금지 토큰을 찾는다. 계약(0 정상 / 1 위반 + 진단 / 그 외 오류)만 지킨다.
cat > tools/unit-check.sh <<'EOF'
#!/usr/bin/env bash
n="${UNIT_CHECK_UNIT_ID%%-*}"
echo "ucheck:$n" >> "$MOCK_LOG"
cat "${UNIT_CHECK_CHANGED_FILES:-/dev/null}" > "$MOCK_STATE/ucheck-changed-$n" 2>/dev/null
pwd -P > "$MOCK_STATE/ucheck-cwd"
mode=default; [ ! -f "$MOCK_STATE/ucheck-mode" ] || mode="$(cat "$MOCK_STATE/ucheck-mode")"
pattern='BAD'; [ "${1:-}" != "--strict" ] || pattern='BAD|impl'
case "$mode" in
  error) echo "unit checker crashed" >&2; exit 2;;
  error-02) [ "$n" != 02 ] || { echo "unit checker crashed on 02" >&2; exit 2; };;
  mutate) echo "autofixed by unit checker" >> src/a.txt; exit 0;;
  index) git add src/a.txt; exit 0;;
esac
found=0
while IFS= read -r f; do
  [ -f "$f" ] || continue
  if grep -nE "$pattern" "$f" > "$MOCK_STATE/ucheck-hits"; then
    found=1
    while IFS=: read -r line content; do echo "[no-bad-token] $f:$line: 금지 토큰 — $content"; done < "$MOCK_STATE/ucheck-hits"
  fi
done < "$UNIT_CHECK_CHANGED_FILES"
[ "$found" -eq 1 ] || echo "0 violations"
exit "$found"
EOF
# fixture 프로젝트의 위험도별 검증: 위험도 판정과 추가 검증을 명령 하나가 한다. mode 파일로 판정 결과를 흉내 낸다.
cat > tools/risk.sh <<'EOF'
#!/usr/bin/env bash
echo "risk" >> "$MOCK_LOG"
cat "${RISK_VERIFY_CHANGED_FILES:-/dev/null}" > "$MOCK_STATE/risk-changed" 2>/dev/null
mode=low; [ ! -f "$MOCK_STATE/risk-mode" ] || mode="$(cat "$MOCK_STATE/risk-mode")"
result() { printf '%s\n' "$1" > "$RISK_VERIFY_RESULT"; }
case "$mode" in
  low) result '{"risk_level":"LOW","checks":[],"reasons":["local change"]}'; exit 0;;
  auto)   # 인가 관련 변경으로 판정 → 권한 우회 검사를 추가로 실행
    if grep -q 'RISKY' src/a.txt; then
      echo "[authz-bypass] src/a.txt: 권한 우회 검사 실패 — RISKY call"
      result '{"risk_level":"HIGH","checks":[{"name":"authz-bypass","status":"FAIL"}],"reasons":["auth path changed"]}'; exit 1
    fi
    echo "risk-extra" >> "$MOCK_LOG"
    result '{"risk_level":"HIGH","checks":[{"name":"authz-bypass","status":"PASS"}],"reasons":["auth path changed"]}'; exit 0;;
  unknown) result '{"risk_level":"UNKNOWN","reasons":["no rule matched"]}'; exit 0;;
  noresult) exit 0;;
  human) result '{"risk_level":"CRITICAL","checks":[{"name":"migration-dry-run","status":"PASS"}],"needs_human":true}'; exit 0;;
  error) echo "risk tool crashed" >&2; exit 3;;
  fail-exit0) result '{"risk_level":"HIGH","checks":[{"name":"authz-bypass","status":"FAIL"}],"needs_human":false}'; exit 0;;   # 실패한 검증 + 정상 종료(모순)
  bad-status) result '{"risk_level":"LOW","checks":[{"name":"authz-bypass","status":"BROKEN"}]}'; exit 0;;
  bad-check) result '{"risk_level":"LOW","checks":[{"status":"PASS"}]}'; exit 0;;
  bad-reason) result '{"risk_level":"LOW","checks":[],"reasons":[{"why":"x"}]}'; exit 0;;
  mutate) echo "written by risk tool" >> src/a.txt; result '{"risk_level":"LOW"}'; exit 0;;
  index) git add src/a.txt; result '{"risk_level":"LOW"}'; exit 0;;
esac
EOF
chmod +x tools/unit-check.sh tools/risk.sh
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline

mkdir -p .agent-work/reviews
RUN=".claude/skills/feature/scripts/feature-run.sh"
CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
REVIEW_CONTRACT="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_LOG="$TMP/calls.log" MOCK_STATE="$TMP/mock-state" FEATURE_LIVE_TEE=1 MOCK_VALIDATOR_CONTRACT="$CONTRACT" MOCK_REVIEW_CONTRACT="$REVIEW_CONTRACT"
mkdir -p "$MOCK_STATE"
for u in 01 02; do
  printf '%s\n' '#!/usr/bin/env bash' "echo test-$u >> \"\$MOCK_LOG\"" "[ ! -f \"\$MOCK_STATE/fail-test-$u\" ] || { rm -f \"\$MOCK_STATE/fail-test-$u\"; echo \"unit $u test failed\"; exit 1; }" > "$TMP/bin/test-$u"
  chmod +x "$TMP/bin/test-$u"
done
# 계약 fixture: unit 01-a(IMP-001, src/a.txt) · 02-b(IMP-002, src/b.txt), targeted test argv ["bash", $TMP/bin/test-NN] — tests/contract-fixture.sh
source "$PROJECT_SRC/tests/contract-fixture.sh"
FID=smoke-verification-gates
export CONTRACT_FEATURE_ID="$FID"
printf '{"feature":"%s"}\n' "$FID" > .agent-work/feature.json
contract_fixture_json "$FID" IMPL "01-a:src/a.txt:$TMP/bin/test-01" "02-b:src/b.txt:$TMP/bin/test-02" > "$TMP/contract.json" \
  && contract_fixture_write "$TMP/repo" "$TMP/contract.json" && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "픽스처: 계약 수용 실패"
cp .agent-work/feature-contract.json .agent-work/contract-state.json "$TMP/"
contract_files() { # jq-식(.implementation.points 의 changes 를 바꾼다) — 픽스처: 범위를 바꾼 계약을 수용(원본 projection 은 워커 진입이 다시 만든다)
  contract_fixture_edit "$TMP/repo" "$1" && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "픽스처: 범위 변경 계약 수용 실패"
}
contract_base() { cp "$TMP/feature-contract.json" "$TMP/contract-state.json" .agent-work/; }   # 픽스처 원복(파이프라인 동작 아님)
ex() { jq -nc '[$ARGS.positional[] | {kind:"EXACT_FILE", path:., purpose:"Implement the widget behavior."}]' --args "$@"; }

# --- 공용 mock CLI (bin/claude 와 bin/codex 는 같은 스크립트) — 역할은 스키마 내용으로 판별한다 ---
#   워커 호출의 종류는 프롬프트의 진단 로그 경로로 구분한다: unit-verify-NN.diag.log(검사 위반 묶음) / targeted-test-NN.log(테스트 실패) /
#   risk-verify/check-NNNN.diag.log(위험도 검증 위반) / reviews/verify-*.log(최종 테스트 실패) / 그 밖 = unit 워커 턴
cat > "$TMP/bin/mock-cli" <<'EOF'
#!/usr/bin/env bash
cli="$(basename "$0")"
out=""; schema=""; prompt=""; editing=0; resume_tid=""; want_help=0
while [ "$#" -gt 0 ]; do case "$1" in
  exec|-p) shift;;
  resume) if [ "$2" = "--help" ]; then want_help=1; else resume_tid="$2"; fi; shift 2;;
  --help) want_help=1; shift;;
  -o) out="$2"; shift 2;;
  --output-schema) schema="$(cat "$2")"; shift 2;;
  --json-schema) schema="$2"; shift 2;;
  --sandbox) [ "$2" = workspace-write ] && editing=1; shift 2;;
  --permission-mode) editing=1; shift 2;;
  --session-id|--resume|--output-format) shift 2;;
  --verbose) shift;;
  -m|-c|--model|--effort|--tools|--allowedTools|--disallowedTools|--append-system-prompt) shift 2;;
  *) prompt="$1"; shift;;
esac; done
[ "$want_help" = 1 ] && { echo "usage: codex exec resume [--json] [--output-schema] [--output-last-message] [--sandbox]"; exit 0; }
usage='"session_id":"fake","total_cost_usd":0.25,"num_turns":1,"duration_ms":1200,"usage":{"input_tokens":10,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}'
[ ! -f "$MOCK_STATE/claude-no-usage" ] || usage='"session_id":"fake","num_turns":1'
[ "$cli" = codex ] && printf '{"type":"thread.started","thread_id":"%s"}\n' "${resume_tid:-mock-thread-$$}"
emit() {
  if [ "$cli" = codex ]; then
    if [ -n "$out" ]; then printf '%s\n' "$1" > "$out"; else printf '%s\n' "$1"; fi
    printf '{"type":"turn.completed","usage":{"input_tokens":1000,"cached_input_tokens":0,"cache_write_input_tokens":0,"output_tokens":100}}\n'
  else
    printf '{"structured_output":%s,%s}\n' "$1" "$usage"
  fi
}
role=""
case "$schema" in
  *'"blocking_issues"'*) role=validator;;
  *'"issues"'*) role=reviewer;;
  *'"context_updates"'*) role=worker;;
  "") [ "$editing" = 1 ] && role=fixer;;
esac
[ -n "$role" ] || { echo "UNKNOWN-ROLE cli=$cli editing=$editing" >> "$MOCK_LOG"; exit 1; }
done_json='{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'
case "$role" in
  validator) [ ! -d "$MOCK_STATE" ] || echo validator >> "$MOCK_STATE/validator-calls"   # 호출 순서(MOCK_LOG)는 그대로 두고 호출 여부만 센다
    emit "{\"schema_version\":$MOCK_VALIDATOR_CONTRACT,\"verdict\":\"PASS\",\"blocking_issues\":[]}"; exit 0;;
  reviewer) echo "reviewer" >> "$MOCK_LOG"
    if [ -f "$MOCK_STATE/review-rc-always" ]; then   # 매 라운드 같은 수정 요청 → 리뷰 교착(사용자 리뷰 결정 대기)
      o=ROUND_1; p=""; printf '%s' "$prompt" | grep -q 'This is Round 1\.' || { o=UNRESOLVED_PREVIOUS; p=R-01; }
      emit "{\"schema_version\":$MOCK_REVIEW_CONTRACT,\"verdict\":\"REQUEST_CHANGES\",\"issues\":[{\"id\":\"R-01\",\"action\":\"FIX_CODE\",\"category\":\"CONTRACT_VIOLATION\",\"evidence_type\":\"DIRECT_MISMATCH\",\"basis_refs\":[\"contract:IMP-001\"],\"code_refs\":[\"src/a.txt:L1-L1\"],\"reachable_scenario\":\"\",\"impact\":\"\",\"why_blocks_now\":\"x\",\"required_outcome\":\"y\",\"origin\":\"$o\",\"previous_issue_id\":\"$p\",\"fix_ref\":\"\",\"user_question\":\"\",\"options\":[]}]}"
      exit 0
    fi
    if [ -f "$MOCK_STATE/review-rc" ]; then   # 1회만 수정 요청 → 기존 수정자 경로
      mv "$MOCK_STATE/review-rc" "$MOCK_STATE/review-rc.used"
      emit "{\"schema_version\":$MOCK_REVIEW_CONTRACT,\"verdict\":\"REQUEST_CHANGES\",\"issues\":[{\"id\":\"R-01\",\"action\":\"FIX_CODE\",\"category\":\"CONTRACT_VIOLATION\",\"evidence_type\":\"DIRECT_MISMATCH\",\"basis_refs\":[\"contract:IMP-001\"],\"code_refs\":[\"src/a.txt:L1-L1\"],\"reachable_scenario\":\"\",\"impact\":\"\",\"why_blocks_now\":\"x\",\"required_outcome\":\"y\",\"origin\":\"ROUND_1\",\"previous_issue_id\":\"\",\"fix_ref\":\"\",\"user_question\":\"\",\"options\":[]}]}"
      exit 0
    fi
    emit "{\"schema_version\":$MOCK_REVIEW_CONTRACT,\"verdict\":\"APPROVE\",\"issues\":[]}"; exit 0;;
  fixer) echo "fixer" >> "$MOCK_LOG"
    echo "fixed by fixer" >> src/a.txt
    [ ! -f "$MOCK_STATE/fixer-adds-bad" ] || echo "BAD token by fixer" >> src/a.txt
    if [ "$cli" = codex ]; then echo ok; else printf '{"result":"ok",%s}\n' "$usage"; fi; exit 0;;
esac
uid="$(printf '%s' "$prompt" | sed -n '/^\[UNIT CONTRACT\]$/,/^\[\/UNIT CONTRACT\]$/p' | grep -m1 -oE '^  id: [0-9]+-[a-z0-9-]+' | sed 's/^  id: //')"
n="${uid%%-*}"
ufile=src/a.txt; other=src/b.txt; [ "$n" != 02 ] || { ufile=src/b.txt; other=src/a.txt; }
strip() { grep -v "$1" "$2" > "$MOCK_STATE/strip.tmp"; cat "$MOCK_STATE/strip.tmp" > "$2"; }
if printf '%s' "$prompt" | grep -q 'unit-verify-[0-9]*\.diag\.log\|units/[^ ]*/targeted-test-[0-9]*\(\.diag\)\{0,1\}\.log'; then
  kind=test; ! printf '%s' "$prompt" | grep -q 'unit-verify-[0-9]*\.diag\.log' || kind=diag
  echo "unit-fix:$n:$kind" >> "$MOCK_LOG"
  printf '%s' "$prompt" | grep -o '[^ ]*\(unit-verify\|targeted-test\)-[0-9]*\.diag\.log' | head -1 > "$MOCK_STATE/unitfix-log-path"
  [ -f "$MOCK_STATE/unitfix-noop" ] || strip 'BAD' "$ufile"
  [ ! -f "$MOCK_STATE/unitfix-outside" ] || echo "unit fix leaked into the other unit" >> "$other"
  [ ! -f "$MOCK_STATE/unitfix-adds-bad" ] || echo "BAD token by unit fix" >> "$ufile"
  emit "$done_json"; exit 0
fi
if printf '%s' "$prompt" | grep -q 'risk-verify/check-[0-9]*\.diag\.log'; then
  echo "risk-fix" >> "$MOCK_LOG"
  [ -f "$MOCK_STATE/riskfix-noop" ] || strip 'RISKY' src/a.txt
  emit "$done_json"; exit 0
fi
if printf '%s' "$prompt" | grep -q 'reviews/verify-[0-9-]*\(\.diag\)\{0,1\}\.log'; then
  echo "verify-fix" >> "$MOCK_LOG"; echo "verify fix by worker" >> src/a.txt
  printf '%s' "$prompt" | grep -o '[^ ]*reviews/verify-[0-9-]*\(\.diag\)\{0,1\}\.log' | head -1 > "$MOCK_STATE/verifyfix-log-path"
  [ ! -f "$MOCK_STATE/verifyfix-adds-bad" ] || echo "BAD token by verify fix" >> src/a.txt
  emit "$done_json"; exit 0
fi
echo "worker:$n" >> "$MOCK_LOG"
echo "impl $n" >> "$ufile"
[ ! -f "$MOCK_STATE/worker-bad-$n" ] || echo "BAD token by worker" >> "$ufile"
{ [ "$n" != 01 ] || [ ! -f "$MOCK_STATE/worker-risky" ]; } || echo "RISKY call by worker" >> src/a.txt
{ [ "$n" != 02 ] || [ ! -f "$MOCK_STATE/worker-02-touches-a" ]; } || echo "shared line by unit 02" >> src/a.txt
{ [ "$n" != 02 ] || [ ! -f "$MOCK_STATE/worker-02-touches-rules" ]; } || echo "rule set revised by unit 02" >> tools/rules.txt
{ [ "$n" != 01 ] || [ ! -f "$MOCK_STATE/worker-01-creates-rules" ]; } || echo "rule set created by unit 01" > tools/new-rules.txt
{ [ "$n" != 01 ] || [ ! -f "$MOCK_STATE/worker-01-outside" ]; } || echo "written outside the feature scope" > outside-scope.txt
emit "$done_json"
exit 0
EOF
chmod +x "$TMP/bin/mock-cli"
cp "$TMP/bin/mock-cli" "$TMP/bin/claude"; cp "$TMP/bin/mock-cli" "$TMP/bin/codex"

fake_pass() { bash .claude/skills/feature/scripts/consensus-loop.sh "$1" > "$TMP/consensus-$1.log" 2>&1 || { cat "$TMP/consensus-$1.log"; fail "픽스처: $1 합의 PASS 체크포인트 생성 실패"; }; }
fake_pass design; fake_pass impl
run_runner() { : > "$MOCK_LOG"; bash "$RUN" "$@" > "$TMP/run.log" 2>&1; echo $?; }
reason() { jq -r '.reason' .agent-work/run-state.json; }
status() { jq -r '.status' .agent-work/run-state.json; }
calls() { grep -c "^$1" "$MOCK_LOG" || true; }
llm() { grep -cE '^(worker|unit-fix|risk-fix|verify-fix|reviewer|fixer)' "$MOCK_LOG" || true; }   # 워커·리뷰어·수정자 호출 수(검증자는 픽스처 준비 때만 돈다)
seq_all() { paste -sd'|' "$MOCK_LOG"; }
flag() { : > "$MOCK_STATE/$1"; }
umode() { printf '%s' "$1" > "$MOCK_STATE/ucheck-mode"; }
rmode() { printf '%s' "$1" > "$MOCK_STATE/risk-mode"; }
urec() { jq -r "$2" ".agent-work/units/$1/unit-check/last.json"; }
rrec() { jq -r "$1" .agent-work/risk-verify/last.json; }
reset_tree() { # 소스·산출물·mock 플래그·검사 설정을 처음 상태로 (테스트 환경 정리 — 파이프라인 동작 아님). 합의 PASS 체크포인트는 남긴다
  git reset -q; git checkout -q -- src tools
  rm -f "$MOCK_STATE"/*
  rm -rf .agent-work/units .agent-work/implementation-context.json .agent-work/implementation-units.lock.json .agent-work/feature-scope.lock.json .agent-work/worker-baseline.tree \
    .agent-work/worker-baseline.guard.json .agent-work/worker-result.json .agent-work/review-impl.json .agent-work/approved.fingerprint .agent-work/reviews/impl-attempt-* \
    .agent-work/.session-* .agent-work/worker-session.json .agent-work/usage.jsonl .agent-work/usage-summary.json .agent-work/doc-gap-resume.json .agent-work/fast-check \
    .agent-work/risk-verify .agent-work/state.json .agent-work/notify-done.sent .agent-work/live.log .agent-work/.runner.lock .agent-work/post-run-report.json.tmp
  rm -f .agent-work/reviews/verify-* .agent-work/reviews/verify.history.jsonl .agent-work/reviews/worker-* .agent-work/post-run-report.json .agent-work/post-run-report.error.log*
  printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' > .agent-work/run-state.json
  set_cfg UNIT_CHECK_CMD ""; set_cfg RISK_VERIFY_CMD ""; set_cfg UNIT_CHECK_POLICY_PATHS ""; set_cfg REQUIRED_CHECKS ""
}
BASE_SEQ="worker:01|test-01|worker:02|test-02|reviewer|full-test|full-lint"

# ===================== Unit 정적 검사 =====================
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

# ===================== 기준선 사전 검사(기본 켜짐) =====================
set_cfg_pipe() { sed -i.bak "s#^$1=.*#$1=\"$2\"#" "$CFG" && rm -f "$CFG.bak"; }   # set_cfg 의 구분자(|)를 값에 쓰는 경우
BREC=.agent-work/baseline-check.json
brec() { jq -r "$1" "$BREC"; }
stage_impl() { printf '{"stage":"impl","test_retries":0,"stale_count":0,"history":[]}\n' > .agent-work/run-state.json; }   # 워커 기준선 없이 impl 부터 — 첫 유료 호출(검증자) 전 지점
pre_tests() { awk '$0 == "worker:01" { exit } $0 == "full-test" { n++ } END { print n + 0 }' "$MOCK_LOG"; }   # 첫 워커 호출 전 기준선 TEST_CMD 실행 수(이른 실행 + 워커 진입 실행)
index_sha() { git ls-files --stage -z | git hash-object --stdin; }
cp "$CFG" "$TMP/config.baseline"   # 픽스처 config(BASELINE_CHECK="0" 고정)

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
rm -f .agent-work/baseline-check.json; set_cfg_pipe LINT_CMD "yes | head -1"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = BASELINE_CHECK_INCONCLUSIVE ] && [ "$(llm)" -eq 0 ] \
  || fail "V04b: 기준선 yes | head -1 에서 모델 0회 BASELINE_CHECK_INCONCLUSIVE 기대(exit $rc, $(reason))"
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
reset_tree; set_cfg_pipe LINT_CMD "echo full-lint >> $TMP/calls.log; yes | head -1"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = VERIFY_INCONCLUSIVE ] && [ "$(seq_all)" = "$BASE_SEQ" ] && [ "$(calls verify-fix)" -eq 0 ] \
  || fail "V04d: 최종 verify 의 yes | head -1 이 worker-fix 없는 VERIFY_INCONCLUSIVE 가 아님(exit $rc, $(reason), 호출 $(seq_all))"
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

# ===================== 위험도별 추가 검증 =====================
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

# ===================== DONE 뒤 사후 분석 =====================
# 실패 이력이 있는 실행: unit 01·02 가 같은 규칙을 위반(서로 다른 검사 실행 2회) + 위험도 검증 위반 1회 + usage 미관측 행 1건
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; set_cfg RISK_VERIFY_CMD "tools/risk.sh"; rmode auto
flag worker-bad-01; flag worker-bad-02; flag worker-risky
: > "$MOCK_LOG"
NTFY_TOPIC=smoke-topic NTFY_CURL_BIN="$TMP/bin/curl-mock" bash "$RUN" > "$TMP/run.log" 2>&1; rc=$?
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "D: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(calls ntfy)" -eq 1 ] || fail "D12: 완료 알림이 1회가 아님: $(calls ntfy)"
REPORT=.agent-work/post-run-report.json
[ -f "$REPORT" ] || fail "D1: DONE 뒤 보고서가 없음"
jq -e --arg fp "$(cat .agent-work/approved.fingerprint)" '.version==4 and .status=="DONE" and .source_fingerprint==$fp and (.generated_at|type)=="string"
  and .outcome.review_status=="APPROVED" and .outcome.user_acceptance=="NOT_APPLICABLE" and .source_acceptance=="ABSENT"
  and (.cost_summary|type)=="object" and (.verification_summary|type)=="object" and (.failure_analysis|type)=="array" and (.rule_candidates|type)=="array"' "$REPORT" >/dev/null \
  || fail "D1: 보고서 구조 불일치: $(jq -c 'keys' "$REPORT")"
grep -q '사후 분석 보고서: .agent-work/post-run-report.json' "$TMP/run.log" || fail "D1: 로그에 보고서 경로가 없음"
# D2/D3: 기존 usage 집계(usage-summary.json = usage_summary)와 같은 숫자, reported / estimated 분리
jq -e --slurpfile s .agent-work/usage-summary.json '.cost_summary.observed as $o | $s[0] as $u
  | $o.invocations==$u.invocations and $o.reported_cost_usd==$u.reported_cost_usd and $o.estimated_cost_usd==$u.estimated_cost_usd
    and $o.combined_cost_usd_estimate==$u.combined_cost_usd_estimate and $o.cost_unknown_invocations==$u.cost_unknown_invocations
    and .cost_summary.by_role.WORKER.reported_cost_usd==$u.by_role.WORKER.reported_cost_usd and .cost_summary.by_role.REVIEWER.estimated_cost_usd==$u.by_role.REVIEWER.estimated_cost_usd' "$REPORT" >/dev/null \
  || fail "D2: 보고서 비용이 usage-summary.json 과 다름: $(jq -c '.cost_summary.observed' "$REPORT") vs $(jq -c '{invocations, reported_cost_usd, estimated_cost_usd}' .agent-work/usage-summary.json)"
# 자식 호출 범위·메인 미관측·중복 묶음·실패·가격 가정·backend 별 num_turns 는 usage_summary 값을 그대로 옮긴다(native 행이 없으면 수용 분류는 모두 0)
jq -e --slurpfile s .agent-work/usage-summary.json '.cost_summary as $c | $s[0] as $u
  | $c.scope == "child_invocations" and $c.main_orchestrator.status == "unobserved" and $c.duplicate_usage_rows == $u.duplicate_usage_rows
    and $c.failed_invocations == $u.failed_invocations and $c.pricing_assumptions == $u.pricing_assumptions and $c.num_turns_by_backend == $u.num_turns_by_backend
    and ($c.num_turns_by_backend | length) > 0 and ($c.native_acceptance | .accepted == 0 and .rejected == 0 and .rejected_unbound_requests.requests == 0)' "$REPORT" >/dev/null \
  || fail "D2: 보고서의 범위·중복·실패·backend 별 num_turns 가 usage-summary.json 과 다름: $(jq -c '.cost_summary | {scope, duplicate_usage_rows, failed_invocations, num_turns_by_backend, native_acceptance}' "$REPORT")"
jq -e '.cost_summary.observed.reported_cost_usd > 0 and .cost_summary.observed.estimated_cost_usd > 0 and .cost_summary.by_role.REVIEWER.reported_cost_usd == 0
  and .cost_summary.by_role.WORKER.estimated_cost_usd == 0 and (.cost_summary.cost_note | test("추정"))' "$REPORT" >/dev/null || fail "D3: 보고 비용과 추정 비용이 구분되지 않음: $(jq -c '.cost_summary.by_role' "$REPORT")"
jq -e '.cost_summary.worker_fix_turns.unit_fix.invocations==2 and .cost_summary.worker_fix_turns.verify_fix.invocations==1 and .cost_summary.worker_fix_turns.total.invocations==3
  and .cost_summary.reviewer.invocations==2 and .cost_summary.reviewer.re_invocations==1 and .cost_summary.counterfactual_savings.usd==null and .cost_summary.counterfactual_savings.status=="unknown"
  and .cost_summary.counterfactual_savings.blocked_before_llm_review.unit_check_violations==2 and .cost_summary.model_invocations_total==(.cost_summary.observed.invocations)' "$REPORT" >/dev/null \
  || fail "D: 수정 턴·리뷰어 재호출 집계 또는 반사실적 절감(unknown) 표기가 다름: $(jq -c '.cost_summary | {worker_fix_turns, reviewer, counterfactual_savings}' "$REPORT")"
# unit 검사 5회 = unit 마다 위반 1 + 통과 1, 그리고 위험도 검증의 worker-fix 가 unit 01 의 코드(src/a.txt)를 고친 뒤 리뷰 전에 돈 01 재검증 1회(U11)
case "$(seq_all)" in *"|reviewer|risk|risk-fix|ucheck:01|reviewer|risk|risk-extra|full-test|"*) ;; *) false;; esac \
  || fail "D: 위험도 수정 턴 뒤·재리뷰 전에 unit 01 재검증이 없음: $(seq_all)"
jq -e '.verification_summary.unit.unit_check | .configured and .runs==5 and .violation==2 and .pass==3 and .corrupt_records==0' "$REPORT" >/dev/null || fail "D: unit 검사 집계 불일치: $(jq -c '.verification_summary.unit.unit_check' "$REPORT")"
jq -e '.record_integrity.complete==true and .record_integrity.corrupt==[]' "$REPORT" >/dev/null || fail "D13: 온전한 기록인데 record_integrity 가 complete 가 아님: $(jq -c '.record_integrity' "$REPORT")"
jq -e '.verification_summary.unit.targeted_test | .observed and .runs==4 and .failures==0' "$REPORT" >/dev/null || fail "D: targeted test 집계 불일치: $(jq -c '.verification_summary.unit.targeted_test' "$REPORT")"
jq -e '.verification_summary.feature | .risk_verify.runs==2 and .risk_verify.violation==1 and .risk_verify.last.risk_level=="HIGH" and .final_verify.observed and .final_verify.runs==1 and .final_verify.failures==0
  and .review.reviewer_outputs==2 and .fast_check.configured==false' "$REPORT" >/dev/null || fail "D: feature 단계 검증 집계 불일치: $(jq -c '.verification_summary.feature' "$REPORT")"
# D6: 반복 오류 후보에는 실제 근거가 붙고 자동 승격은 없다
jq -e '(.rule_candidates | length)==1 and (.rule_candidates[0] | .recommended_type=="CODEBASE_CONSTRAINT" and .auto_promote==false and (.observed_error | test("no-bad-token"))
  and .repetition_evidence.occurrences==2 and (.related | length)==2 and (.cross_feature_repetition | test("unverified")) and (.automatable|type)=="string" and (.false_positive_risk|type)=="string")' "$REPORT" >/dev/null \
  || fail "D6: 반복 오류 후보·근거가 기대와 다름: $(jq -c '.rule_candidates' "$REPORT")"
for f in $(jq -r '.rule_candidates[0].related[]' "$REPORT"); do grep -q 'no-bad-token' "$f" || fail "D6: 후보의 근거 로그에 그 규칙이 없음: $f"; done
jq -e '[.failure_analysis[].type] | index("UNIT_CHECK_VIOLATION") != null and index("RISK_VERIFY_VIOLATION") != null and index("UNIT_TEST_FAILURE") == null' "$REPORT" >/dev/null \
  || fail "D: failure_analysis 가 관측된 실패만 담지 않음: $(jq -c '[.failure_analysis[].type]' "$REPORT")"
pass "D1·D2·D3·D6: DONE 뒤 보고서 생성 — 비용은 usage 집계와 일치(reported/estimated 분리, 절감액 unknown), 반복 오류 후보에 근거 로그·자동 승격 false"

# D10/D11/D12: DONE 재실행 = 모델·검증 명령·알림 0회, 프로덕션 파일·승인 지문·기록 불변
cp "$REPORT" "$TMP/report.keep"
before_state="$(git status --porcelain; cat .agent-work/approved.fingerprint; cat .agent-work/usage.jsonl .agent-work/risk-verify/history.jsonl .agent-work/units/*/unit-check/history.jsonl | shasum)"
: > "$MOCK_LOG"
NTFY_TOPIC=smoke-topic NTFY_CURL_BIN="$TMP/bin/curl-mock" bash "$RUN" > "$TMP/run.log" 2>&1; rc=$?
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] || fail "D11/D12: DONE 재실행이 모델·검증 명령·알림을 다시 부름(exit $rc): $(seq_all)"
cmp -s "$REPORT" "$TMP/report.keep" || fail "D8: 보고서가 있는 DONE 재실행이 보고서를 다시 씀"
# D8: 보고서가 없을 때만 모델 호출 없이 다시 만들고, 같은 입력이면 같은 내용이다(중복 집계 없음)
mv "$REPORT" "$TMP/report.moved"
: > "$MOCK_LOG"
NTFY_TOPIC=smoke-topic NTFY_CURL_BIN="$TMP/bin/curl-mock" bash "$RUN" > "$TMP/run.log" 2>&1; rc=$?
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ -f "$REPORT" ] || fail "D8: 누락된 보고서를 모델 호출 없이 다시 만들지 못함(exit $rc): $(seq_all)"
cmp -s "$REPORT" "$TMP/report.keep" || fail "D8: 다시 만든 보고서가 처음과 다름(중복 집계·비결정): $(diff <(jq -S . "$TMP/report.keep") <(jq -S . "$REPORT") | head -5)"
after_state="$(git status --porcelain; cat .agent-work/approved.fingerprint; cat .agent-work/usage.jsonl .agent-work/risk-verify/history.jsonl .agent-work/units/*/unit-check/history.jsonl | shasum)"
[ "$before_state" = "$after_state" ] && [ "$(status)" = DONE ] || fail "D10: 보고서 생성이 프로덕션 파일·승인 지문·기존 기록을 바꿈"
pass "D8·D10·D11·D12: DONE 재실행은 모델·검증 명령·알림 0회 — 누락된 보고서만 같은 내용으로 재생성, 코드·승인 지문·기록 불변"

# D4: 미관측 비용은 0 이 아니다
reset_tree; flag claude-no-usage
rc="$(run_runner)"
[ "$rc" -eq 0 ] || fail "D4: DONE 기대(exit $rc, $(reason))"
jq -e --slurpfile s .agent-work/usage-summary.json '.cost_summary.observed.cost_unknown_invocations > 0 and .cost_summary.observed.cost_unknown_invocations==$s[0].cost_unknown_invocations
  and .cost_summary.by_role.WORKER.cost_unknown_invocations==2 and .cost_summary.by_role.WORKER.reported_cost_usd==0' "$REPORT" >/dev/null \
  || fail "D4: 미관측 비용 호출 수가 보고서에 없음: $(jq -c '.cost_summary | {observed, worker:.by_role.WORKER}' "$REPORT")"
pass "D4: 비용을 관측하지 못한 호출은 cost_unknown_invocations 로 센다(0 달러로 합산하지 않음)"

# D9: 분석 실패는 DONE 을 바꾸지 않는다
reset_tree
mkdir .agent-work/post-run-report.json.tmp   # 보고서 임시 파일을 쓸 수 없게 한다
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "D9: 분석 실패가 DONE·exit 0 을 바꿈(exit $rc, $(status))"
[ ! -f "$REPORT" ] && grep -q '\[WARN\] 사후 분석 보고서 생성 실패' "$TMP/run.log" && [ -s .agent-work/post-run-report.error.log ] || fail "D9: 실패 경고·진단이 남지 않음"
grep -q '^\[.*DONE$' "$TMP/run.log" || fail "D9: DONE 로그가 없음"
rmdir .agent-work/post-run-report.json.tmp
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ -f "$REPORT" ] && [ ! -s "$MOCK_LOG" ] || fail "D9: 원인 해소 뒤 재실행이 모델 호출 없이 보고서를 만들지 못함(exit $rc): $(seq_all)"
pass "D9: 분석 실패는 경고·진단만 남기고 DONE(exit 0) 유지 — 원인 해소 뒤 재실행이 모델 호출 없이 보고서를 만든다"

# D15: native 요청 중 원본 저장소 변경 경고(native-agent/origin-changes.jsonl)는 failure_analysis 의 NATIVE_ORIGIN_CHANGED 로 집계된다(근본 원인 단정 없음, 손상 줄은 record_integrity)
mkdir -p .agent-work/native-agent
{ printf '%s\n' '{"kind":"NATIVE_ORIGIN_CHANGED","stage":"redispatch","request_id":"native-x","comparable":true,"paths":[{"status":"M","path":"o.txt"}]}' \
                '{"kind":"NATIVE_ORIGIN_CHANGED","stage":"accept","request_id":"native-x","comparable":true,"paths":[{"status":"M","path":"o.txt"},{"status":"A","path":"n.txt"}]}' \
                '{"kind":"NATIVE_ORIGIN_CHANGED","stage":"accept","request_id":"native-y","comparable":false,"reason":"r","paths":[]}' 'not json'; } > .agent-work/native-agent/origin-changes.jsonl
mv "$REPORT" "$TMP/report.d14"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ -f "$REPORT" ] && [ ! -s "$MOCK_LOG" ] || fail "D15: 보고서 재생성 실패 또는 모델 호출(exit $rc): $(seq_all)"
jq -e '[.failure_analysis[] | select(.type=="NATIVE_ORIGIN_CHANGED")] | length==1 and (.[0] | .count==2 and .detail.records==3 and .detail.not_comparable==1
  and .detail.paths==["n.txt","o.txt"] and .detail.corrupt_records==1 and .root_cause=="UNKNOWN" and .confirmed==false and .evidence==["native-agent/origin-changes.jsonl"])' "$REPORT" >/dev/null \
  || fail "D15: 원본 변경 경고 집계 불일치: $(jq -c '.failure_analysis' "$REPORT")"
jq -e '.record_integrity.complete==false and (.record_integrity.corrupt | map(select(.source=="native_origin")) | .[0].corrupt_lines)==1' "$REPORT" >/dev/null \
  || fail "D15: 손상된 원본 변경 기록이 record_integrity 에 없음: $(jq -c '.record_integrity' "$REPORT")"
rm -f .agent-work/native-agent/origin-changes.jsonl
pass "D15: native 원본 변경 경고는 NATIVE_ORIGIN_CHANGED(요청 수·기록 수·비교 불가·경로)로 집계 — 근본 원인 UNKNOWN, 손상 줄은 record_integrity"

# D13: 손상된 실행 기록은 조용히 빠지지 않는다 — 읽힌 줄만 센 집계라는 사실이 보고서에 남는다
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; flag fail-test-01
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "D13: DONE 기대(exit $rc, $(status)/$(reason))"
jq -e '.record_integrity.complete==true and .verification_summary.unit.targeted_test.runs==3 and .verification_summary.unit.targeted_test.failures==1' "$REPORT" >/dev/null \
  || fail "D13: 픽스처 — 온전한 기록의 집계가 다름: $(jq -c '{record_integrity, t:.verification_summary.unit.targeted_test}' "$REPORT")"
TH=.agent-work/units/01-a/targeted-test.history.jsonl
{ printf '{"unit_id":"01-a","n":1,"status":"FA\n'; sed -n '2,$p' "$TH"; } > "$TMP/th.corrupt" && cat "$TMP/th.corrupt" > "$TH"   # 실패 행이 잘린 기록(디스크 오류·중단된 쓰기 흉내)
printf 'not json at all\n' >> .agent-work/units/02-b/unit-check/history.jsonl
mv "$REPORT" "$TMP/report.intact"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ -f "$REPORT" ] && [ ! -s "$MOCK_LOG" ] || fail "D13: 보고서를 모델 호출 없이 다시 만들지 못함(exit $rc): $(seq_all)"
jq -e --arg th "$TH" '.record_integrity.complete==false and (.record_integrity.corrupt | length)==2
  and (.record_integrity.corrupt | map(select(.source=="targeted_test" and (.file | endswith($th)) and .corrupt_lines==1)) | length)==1
  and (.record_integrity.corrupt | map(select(.source=="unit_check" and .corrupt_lines==1)) | length)==1
  and .verification_summary.unit.targeted_test.corrupt_records==1 and .verification_summary.unit.targeted_test.runs==2 and .verification_summary.unit.targeted_test.failures==0
  and .verification_summary.unit.unit_check.corrupt_records==1 and .verification_summary.feature.final_verify.corrupt_records==0' "$REPORT" >/dev/null \
  || fail "D13: 손상된 기록이 보고서에 드러나지 않음: $(jq -c '{record_integrity, t:.verification_summary.unit.targeted_test, u:.verification_summary.unit.unit_check.corrupt_records}' "$REPORT")"
grep -q '읽을 수 없는 실행 기록 2줄' "$TMP/run.log" || fail "D13: 로그에 손상 기록 경고가 없음"
# 기록이 통째로 읽히지 않으면 '미관측'이 아니라 '손상'이다
printf 'garbage\n' > .agent-work/reviews/verify.history.jsonl
mv "$REPORT" "$TMP/report.partial"
rc="$(run_runner)"
jq -e '.verification_summary.feature.final_verify | .observed==false and .corrupt_records==1 and (.note | test("손상"))' "$REPORT" >/dev/null \
  || fail "D13: 전부 손상된 기록이 미관측으로 보고됨: $(jq -c '.verification_summary.feature.final_verify' "$REPORT")"
pass "D13: 손상된 JSONL 기록 — record_integrity.complete=false, 파일·줄 수와 항목별 corrupt_records 로 구분(미관측과 다름), 읽힌 줄만 센 집계임을 명시"

# D14: usage.jsonl 이 손상돼도 보고서는 생성된다 — 읽힌 줄만의 하한값임을 밝히고 빠진 줄을 0 달러로 세지 않는다
reset_tree
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "D14: DONE 기대(exit $rc, $(status)/$(reason))"
jq -e '.cost_summary.unreadable_usage_records==0 and .cost_summary.totals_are_lower_bound==false and .cost_summary.corrupt_records==0' "$REPORT" >/dev/null \
  || fail "D14: 온전한 usage 기록인데 하한값으로 표시됨: $(jq -c '.cost_summary | {unreadable_usage_records, totals_are_lower_bound}' "$REPORT")"
cp "$REPORT" "$TMP/report.usage-intact"
printf '{"role":"WORKER","label":"worker-xx","cost_usd":0.\n' >> .agent-work/usage.jsonl   # 잘린 행(중단된 쓰기 흉내) — 이 호출의 비용은 읽을 수 없다
mv "$REPORT" "$TMP/report.before-usage-corrupt"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ -f "$REPORT" ] && [ ! -s "$MOCK_LOG" ] || fail "D14: 손상된 usage.jsonl 에서 보고서가 생성되지 않음(exit $rc): $(tail -3 .agent-work/post-run-report.error.log 2>/dev/null)"
jq -e --slurpfile a "$TMP/report.usage-intact" '.record_integrity.complete==false
  and (.record_integrity.corrupt | map(select(.source=="usage" and .corrupt_lines==1)) | length)==1
  and .cost_summary.unreadable_usage_records==1 and .cost_summary.totals_are_lower_bound==true and .cost_summary.corrupt_records==1
  and .cost_summary.observed==$a[0].cost_summary.observed and .cost_summary.model_invocations_total==$a[0].cost_summary.model_invocations_total
  and (.cost_summary.cost_note | test("하한값"))' "$REPORT" >/dev/null \
  || fail "D14: 손상된 usage 줄이 보고서에 드러나지 않거나 합계가 달라짐: $(jq -c '{ri:.record_integrity, c:(.cost_summary | {observed, unreadable_usage_records, totals_are_lower_bound, cost_note})}' "$REPORT")"
[ ! -e "$REPORT.usage.tmp" ] || fail "D14: 임시 사본이 남음"
# 전부 읽을 수 없으면 비용은 0 이 아니라 미관측이다
printf 'garbage one\ngarbage two\n' > .agent-work/usage.jsonl
mv "$REPORT" "$TMP/report.usage-partial"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ -f "$REPORT" ] || fail "D14: 전부 손상된 usage.jsonl 에서 보고서가 생성되지 않음(exit $rc)"
jq -e '.cost_summary.observed==null and .cost_summary.unreadable_usage_records==2 and .cost_summary.totals_are_lower_bound==true and (.cost_summary.cost_note | test("읽을 수 있는 줄이 없음"))' "$REPORT" >/dev/null \
  || fail "D14: 전부 손상된 usage 가 0 달러·기록 없음으로 보고됨: $(jq -c '.cost_summary | {observed, unreadable_usage_records, cost_note}' "$REPORT")"
pass "D14: 손상된 usage.jsonl — 보고서 생성, 읽힌 줄만의 하한값 표시(unreadable_usage_records·totals_are_lower_bound), 전부 손상이면 비용 미관측(0 달러 아님)"

# D16: 부모 오케스트레이터 블록(scripts/lib/parent-usage.sh) — 결속 세션·원장이 없으면 main_orchestrator 는 지금의 unobserved 객체 그대로이고
#      기존 cost_summary 값은 변하지 않으며 parent(미관측)·optimization_settings·role_prompt_delivery 만 더해진다.
#      원장(parent-usage.jsonl)에 이 피처의 행이 있으면 부모 블록이 채워지고 자식 합계는 그대로다(부모 비용을 자식 합계에 더하지 않는다).
#      부모 귀속 요청의 보조 비용 일부가 미관측이면 partial 이고, 확인된 보조 비용만 부모의 알려진 합계에 들어간다.
reset_tree
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "D16: DONE 기대(exit $rc, $(status)/$(reason))"
[ ! -e .agent-work/parent-usage.jsonl ] && [ ! -e .agent-work/parent-sessions.jsonl ] || fail "D16: 결속 세션이 없는데 부모 원장·결속 기록이 생김"
jq -e --slurpfile s .agent-work/usage-summary.json '.cost_summary as $c | $s[0] as $u
  | $u.main_orchestrator == {status: "unobserved", reason: "대화형 메인 세션 전사는 다른 작업과 섞여 러너가 귀속할 수 없다 — 이 합계는 러너가 띄운 자식 호출만이다"}
  and $c.main_orchestrator == $u.main_orchestrator and $c.scope == "child_invocations"
  and $c.parent.status == "unobserved" and $c.combined_known_cost_usd_estimate == $c.observed.combined_cost_usd_estimate
  and (.optimization_settings | type) == "object" and (.optimization_settings | has("FEATURE_DELIVERY_MODE") and has("budget") and has("compaction"))
  and $c.role_prompt_delivery.WORKER.invocations == $c.by_role.WORKER.invocations and ($c.role_prompt_delivery.WORKER.prompt_bytes_total > 0)
  and ($c.role_prompt_delivery.REVIEWER | has("prompt_bytes_mean"))
  and ($c.role_prompt_delivery.WORKER | has("blocks_by_kind")) and ($c.role_prompt_delivery.REVIEWER | has("blocks_by_kind")) and ($c.tool_output | type) == "object"' "$REPORT" >/dev/null \
  || fail "D16: 원장 없는 보고서의 부모·설정·프롬프트 전달 블록 불일치: $(jq -c '.cost_summary | {main_orchestrator, parent, combined_known_cost_usd_estimate, role_prompt_delivery}' "$REPORT")"
grep -q '자식 호출 [0-9]*건 — 메인 오케스트레이터 미관측' "$TMP/run.log" || fail "D16: 원장이 없는데 비용 줄의 메인 미관측 문구가 바뀜"
cp "$REPORT" "$TMP/report.no-parent"
reset_tree
{ jq -nc --arg f "$FID" '{schema_version: 1, request_key: "sess-fixture:m1", session_id: "sess-fixture", message_id: "m1", request_index: 0, request_at: "2026-01-01T00:00:00Z",
    observed_at: "2026-01-01T00:10:00Z", model: "claude-opus-5-5", input_uncached: 10, cache_read: 1000, cache_write: 0, output: 20, context_calls: [1010], context: 1010,
    side_iterations: {count: 2, estimated_cost_usd: 0.00005, cost_unknown_iterations: 1}, cost_usd: null, estimated_cost_usd: 0.00064, cost_kind: "estimated",
    usage_observation_status: "transcript", usage_error: null, attribution: {kind: "feature", feature_ids: [$f]}, purpose: "dispatch", stage: null, tool_calls: 1,
    tool_counts: {dispatch: 1}, emitted_tool_use_ids: [], consumed_tool_use_ids: [], envelope_ids: [], large_context_short_output: false, compactions: [], reference_reads: [], usage_sha: "a"}'
  jq -nc --arg f "$FID" '{schema_version: 1, request_key: "sess-fixture:m2", session_id: "sess-fixture", message_id: "m2", request_index: 1, request_at: "2026-01-01T00:01:00Z",
    observed_at: "2026-01-01T00:10:00Z", model: "claude-opus-5-5", input_uncached: 10, cache_read: 1000, cache_write: 0, output: 20, context_calls: [1010], context: 1010,
    side_iterations: {count: 0, estimated_cost_usd: 0, cost_unknown_iterations: 0}, cost_usd: null, estimated_cost_usd: 0.00064, cost_kind: "estimated",
    usage_observation_status: "transcript", usage_error: null, attribution: {kind: "shared", feature_ids: [$f, "other-feature"]}, purpose: "exploration", stage: null, tool_calls: 1,
    tool_counts: {exploration: 1}, emitted_tool_use_ids: [], consumed_tool_use_ids: [], envelope_ids: [], large_context_short_output: false, compactions: [], reference_reads: [], usage_sha: "b"}'
} > .agent-work/parent-usage.jsonl
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "D16: 원장 있는 실행이 DONE 이 아님(exit $rc, $(status)/$(reason))"
[ "$(grep -c . .agent-work/parent-usage.jsonl)" -eq 2 ] || fail "D16: 결속 세션이 없는데 수집이 원장에 행을 더함"
jq -e --slurpfile n "$TMP/report.no-parent" --slurpfile s .agent-work/usage-summary.json '.cost_summary as $c | $n[0].cost_summary as $o
  | $c.main_orchestrator.status == "partial" and $c.main_orchestrator == $s[0].main_orchestrator
  and $c.main_orchestrator.attributed.requests == 1 and ($c.main_orchestrator.attributed.estimated_cost_usd * 1000000 | round) == 640
  and ($c.main_orchestrator.attributed.total_estimated_cost_usd * 1000000 | round) == 690
  and $c.main_orchestrator.attributed.cost_unknown_requests == 0
  and $c.main_orchestrator.attributed.cost_unknown_requests_including_auxiliary == 1
  and ($c.main_orchestrator.attributed.auxiliary | .iterations == 2 and (.estimated_cost_usd * 1000000 | round) == 50 and .cost_unknown_iterations == 1)
  and $c.main_orchestrator.shared.requests == 1 and ($c.main_orchestrator.shared.total_estimated_cost_usd * 1000000 | round) == 640
  and $c.main_orchestrator.unobserved_sessions.sessions == 0
  and $c.parent.status == "partial" and $c.parent.metrics.requests == 2 and $c.parent.metrics.dispatches == 1
  and $c.observed == $o.observed and $c.by_role == $o.by_role and $c.model_invocations_total == $o.model_invocations_total
  and $s[0].invocations == $o.observed.invocations
  and (($c.combined_known_cost_usd_estimate - $c.observed.combined_cost_usd_estimate) * 1000000 | round) == 690
  and $c.not_included.parent_shared.requests == 1 and $c.not_included.parent_auxiliary_cost_unknown_iterations == 1
  and (.optimization_settings.compaction.policy_status | type) == "object" and (.optimization_settings.compaction.policy_status | has("claude_version") and has("status_lines") and (.claude_version == "unobserved") and (.status_lines | length) > 0)
  and (.source_parent_usage | test("^[0-9a-f]{64}$"))' "$REPORT" >/dev/null \
  || fail "D16: 원장 있는 보고서의 부모 블록·자식 합계 불일치: $(jq -c '.cost_summary | {main_orchestrator, parent: (.parent | {status, metrics: (.metrics | {requests, dispatches})}), combined_known_cost_usd_estimate, observed}' "$REPORT")"
grep -qF '메인 오케스트레이터 귀속 추정 $0.0007(요청 1건, partial · 부분 집계' "$TMP/run.log" || fail "D16: 비용 줄에 부모 귀속 추정이 없음: $(grep '비용(usage_summary' "$TMP/run.log")"
# 이미 만든 보고서를 재사용해도 부모 관측은 현재 원장 기준이다 — 원장이 그대로면 보고서를 다시 쓰지 않고, 늦게 관측된 부모 요청(새 행)이 생기면 다시 만든다
cp "$REPORT" "$TMP/report.parent-1"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && cmp -s "$REPORT" "$TMP/report.parent-1" || fail "D16: 원장이 그대로인데 보고서가 다시 만들어짐(exit $rc)"
jq -nc --arg f "$FID" '{schema_version: 1, request_key: "sess-fixture:m3", session_id: "sess-fixture", message_id: "m3", request_index: 2, request_at: "2026-01-01T00:02:00Z",
    observed_at: "2026-01-01T00:20:00Z", model: "claude-opus-5-5", input_uncached: 10, cache_read: 1000, cache_write: 0, output: 20, context_calls: [1010], context: 1010,
    side_iterations: {count: 0, estimated_cost_usd: 0, cost_unknown_iterations: 0}, cost_usd: null, estimated_cost_usd: 0.00064, cost_kind: "estimated",
    usage_observation_status: "transcript", usage_error: null, attribution: {kind: "feature", feature_ids: [$f]}, purpose: "dispatch", stage: null, tool_calls: 1,
    tool_counts: {dispatch: 1}, emitted_tool_use_ids: [], consumed_tool_use_ids: [], envelope_ids: [], large_context_short_output: false, compactions: [], reference_reads: [], usage_sha: "c"}' >> .agent-work/parent-usage.jsonl
rc="$(run_runner)"
[ "$rc" -eq 0 ] && jq -e '.cost_summary.main_orchestrator.attributed.requests == 2 and .source_parent_usage != null' "$REPORT" >/dev/null \
  && [ "$(jq -r '.source_parent_usage' "$REPORT")" != "$(jq -r '.source_parent_usage' "$TMP/report.parent-1")" ] \
  || fail "D16: 늦게 관측된 부모 요청이 이미 만든 보고서에 반영되지 않음(exit $rc): $(jq -c '.cost_summary.main_orchestrator.attributed' "$REPORT")"
# 원장 행이 늘지 않아도 결속 세션이 바뀌면(전사 없는 새 세션이 결속됨 → 미관측) 재사용하지 않고 현재 부모 요약으로 다시 만든다
cp "$REPORT" "$TMP/report.parent-2"
jq -nc '{session_id: "sess-unseen-d16", claude_pid: 1, kind: "run", started_at: "2026-01-01T00:30:00Z"}' >> .agent-work/parent-sessions.jsonl
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(grep -c . .agent-work/parent-usage.jsonl)" -eq 3 ] \
  && jq -e '.cost_summary.parent.unobserved_sessions | map(.session_id) | index("sess-unseen-d16") != null' "$REPORT" >/dev/null \
  && [ "$(jq -r '.source_parent_usage' "$REPORT")" != "$(jq -r '.source_parent_usage' "$TMP/report.parent-2")" ] \
  || fail "D16: 행이 늘지 않는 결속 세션 변화(미관측 세션 추가)가 이미 만든 보고서에 반영되지 않음(exit $rc): $(jq -c '.cost_summary.parent.unobserved_sessions' "$REPORT")"
# 원장 행과 전사 경로가 그대로여도, 이전에 관측한 결속 전사를 지금 읽지(파싱하지) 못하면 재사용하지 않고 보고서에 재관측 못 한 세션으로 남긴다
mkdir -p "$TMP/cc-d16/projects/p"
jq -nc '{type: "assistant", isSidechain: false, timestamp: "2026-01-01T00:40:00Z", requestId: "r-t1", version: "9.9.9",
  message: {id: "m-t1", model: "claude-opus-5-5", role: "assistant", content: [{type: "text", text: "x"}],
  usage: {input_tokens: 1, cache_read_input_tokens: 10, cache_creation_input_tokens: 0, output_tokens: 2}}}' > "$TMP/cc-d16/projects/p/sess-d16-t.jsonl"
jq -nc '{session_id: "sess-d16-t", claude_pid: 1, kind: "run", started_at: "2026-01-01T00:40:00Z"}' >> .agent-work/parent-sessions.jsonl
export CLAUDE_CONFIG_DIR="$TMP/cc-d16"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && jq -e '.cost_summary.parent.collection.sessions | map(select(.session_id == "sess-d16-t" and .status == "observed" and .not_reobserved == 0)) | length == 1' "$REPORT" >/dev/null \
  || { unset CLAUDE_CONFIG_DIR; fail "D16: 읽을 수 있는 결속 전사가 보고서 parent.collection 에 관측으로 남지 않음(exit $rc)"; }
cp "$REPORT" "$TMP/report.parent-3"; ledger_sum="$(shasum -a 256 < .agent-work/parent-usage.jsonl)"
printf 'not json at all\n{"truncated":\n' > "$TMP/cc-d16/projects/p/sess-d16-t.jsonl"
rc="$(run_runner)"
unset CLAUDE_CONFIG_DIR
[ "$rc" -eq 0 ] && [ "$(shasum -a 256 < .agent-work/parent-usage.jsonl)" = "$ledger_sum" ] \
  && jq -e '.cost_summary.parent.collection.sessions | map(select(.session_id == "sess-d16-t" and .not_reobserved == 1)) | length == 1' "$REPORT" >/dev/null \
  && [ "$(jq -r '.source_parent_usage' "$REPORT")" != "$(jq -r '.source_parent_usage' "$TMP/report.parent-3")" ] \
  || fail "D16: 원장이 그대로인 채 결속 전사를 읽지 못하게 된 변화가 이미 만든 보고서에 반영되지 않음(exit $rc): $(jq -c '.cost_summary.parent.collection' "$REPORT")"
rm -f .agent-work/parent-usage.jsonl .agent-work/parent-sessions.jsonl
pass "D16: 부모 원장 없음 → main_orchestrator 는 기존 unobserved 객체·기존 cost_summary 값 그대로 + parent·optimization_settings·role_prompt_delivery / 원장 있음 → 귀속·공유 분리, 자식 합계 불변, combined_known = 자식 + 부모 귀속"

# ===== LLM 호출 수 비교(mock 실측 — 워커·리뷰어·수정자 호출) =====
echo "[SMOKE INFO] LLM 호출 수(2 unit 피처, mock 실측): 미설정 기준 $LLM_BASE / Unit 검사 통과 $LLM_UNIT_CLEAN / Unit 검사 위반 1건 $LLM_UNIT_VIOLATION / 검사 위반+테스트 실패 동시 $LLM_UNIT_BOTH (수정 턴 1회) / 위험도 LOW 통과 $LLM_RISK_LOW / 위험도 검증 위반 수정 $LLM_RISK_FIX (worker-fix 1 + 재승인 리뷰 1)"
echo "[SMOKE DONE] tests/smoke-verification-gates.sh — 임시 디렉터리: $TMP"
