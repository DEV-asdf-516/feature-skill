#!/usr/bin/env bash
# =============================================================
# 스모크: 러너의 targeted test·최종 verify 제한 실행 — 시간 초과·불명 종료는 수정 턴 없이 NEED_USER(UNIT_TEST_* / VERIFY_TIMEOUT·VERIFY_INCONCLUSIVE)
# 실제 LLM 호출 없음 (공용 mock CLI: 역할은 스키마로 판별), 임시 fixture 프로젝트
# 파일 경로: tests/smoke-test-timeouts.sh
# 사용법: bash tests/smoke-test-timeouts.sh   (어디서든 실행 가능)
#
# 사례:
#   T1. targeted test 멈춤(TARGETED_TEST_TIMEOUT_SEC=2) → exit 2 UNIT_TEST_TIMEOUT, 워커·수정자 추가 호출 0, test_retries 불변, done.json 없음, history TIMEOUT·watchdog
#   T2. targeted test 가 exit 124(중첩 run-smokes 가 시간 초과로 끝남) → UNIT_TEST_TIMEOUT·exit_124
#   T3. exit 125 → UNIT_TEST_INCONCLUSIVE·exit_125 / T3b. 도구 미설치 exit 127 → UNIT_TEST_INCONCLUSIVE·exit_127(환경 문제 — 수정 턴 없음)
#   T4. 테스트가 자기 자신을 KILL(신호 종료) → UNIT_TEST_INCONCLUSIVE·signal
#   T5. 한도 초과 때 TERM 을 받고 exit 0 으로 끝나는 명령 → UNIT_TEST_TIMEOUT(PASS 아님)
#   T6. 바깥 한도 초과 때 중첩 run-smokes 의 TERM 무시 자식이 남지 않음
#   T6b. T6 을 셸 래퍼(`bash run-smokes.sh; exit $?`)로 — 리더가 먼저 죽어도 중첩 run-smokes 의 정리가 끝날 때까지 기다림
#   T7. targeted test 도중 러너에 TERM → 러너 종료 뒤 테스트 그룹·자식 잔존 없음
#   T7b. 셸 래퍼 아래 중첩 run-smokes 도중 러너에 TERM → 중첩 스모크의 TERM 무시 자식도 잔존 없음
#   T7c. 러너가 첫 TERM 으로 정리하는 도중 TERM 을 한 번 더 받음 → 정리를 끝내고 잔존 없음(bash 4 이상에서만 수정 전 실패가 드러난다)
#   T8. 일반 FAIL → 기존 수정 턴 1회
#   T9. config 에 줄이 없어도 기본값(1800s)으로 동작
#   T10. TARGETED_TEST_TIMEOUT_SEC=0 / 문자 → ENV_ERROR, 모델 0회
#   T11. T1 뒤 재실행 → 워커 재호출 없이 targeted test 부터(DONE 보고서의 targeted test 집계: timeouts 1, failures 0)
#   V1. TEST_CMD 멈춤(VERIFY_TIMEOUT_SEC=2) → VERIFY_TIMEOUT, 리뷰어·워커 추가 호출 0, test_retries 불변, stage 가 review 로 돌아가지 않음
#   V6. V1 뒤 재실행 → 모델 재호출 없이 verify 부터 / V7. DONE 보고서의 final verify 집계: timeouts 1, failures 0
#   V2. TEST_CMD 통과 뒤 LINT_CMD 멈춤 → VERIFY_TIMEOUT(합산 한도)
#   V3. TEST_CMD exit 125 → VERIFY_INCONCLUSIVE / V3b. 도구 미설치 exit 127 → VERIFY_INCONCLUSIVE(worker-fix 없음)
#   V4. 일반 FAIL → 기존 worker-fix 1회 → review
#   V5. VERIFY_TIMEOUT_SEC=0 → ENV_ERROR, 모델 0회
# =============================================================
set -u
unset NTFY_TOPIC NTFY_TOKEN TARGETED_TEST_TIMEOUT_SEC VERIFY_TIMEOUT_SEC SMOKE_TIMEOUT_SEC
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
# 중첩 run-smokes 사본(T2·T6)은 런타임을 빌드하지 않고 물려받는다 — 단독 실행도 run-smokes 아래와 같은 런타임을 쓴다
source "$PROJECT_SRC/tests/runtime-fixture.sh"
source "$PROJECT_SRC/tests/runner-copy-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-test-timeouts-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks"
TMP="$(cd "$TMP" && pwd -P)"
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/run.log" ] || tail -25 "$TMP/run.log" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

# --- fixture 프로젝트: 스킬 복사 + CHANGE_ME 채움 ---
mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" && config_fixture_reset "$TMP/repo/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
RUNTIME_LIB="$TMP/repo/.claude/skills/feature/scripts/lib/runtime.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^TEST_CMD=.*|TEST_CMD=\"$TMP/bin/full-test\"|; s|^LINT_CMD=.*|LINT_CMD=\"$TMP/bin/full-lint\"|" "$CFG" && rm -f "$CFG.bak"
config_fixture_set "$CFG" TEST_ENV_FAILURE_PATTERN "$(sed -n 's/^TEST_ENV_FAILURE_PATTERN="\([^"]*\)".*/\1/p' "$SKILL_SRC/config.sh")"
grep -q '^TARGETED_TEST_TIMEOUT_SEC="${TARGETED_TEST_TIMEOUT_SEC:-1800}"' "$CFG" || fail "픽스처: 소스 config.sh 에 TARGETED_TEST_TIMEOUT_SEC 템플릿 줄이 없음"
cd "$TMP/repo" || exit 1
git init -q
printf '.agent-work/\n.claude/\n' > .gitignore
mkdir -p src && echo "a base" > src/a.txt
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline

mkdir -p .agent-work/reviews
# 계약 정본: 공용 fixture 의 1-unit IMPL 계약(targeted test argv = ["bash", "$TMP/bin/test-01"]). projection 은 러너가 만든다
source "$PROJECT_SRC/tests/contract-fixture.sh"
FID=smoke-timeouts
printf '{"feature":"%s"}\n' "$FID" > .agent-work/feature.json
export CONTRACT_FEATURE_ID="$FID"
RUN=".claude/skills/feature/scripts/feature-run.sh"
CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
REVIEW_CONTRACT="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_LOG="$TMP/calls.log" MOCK_STATE="$TMP/mock-state" FEATURE_LIVE_TEE=1 MOCK_VALIDATOR_CONTRACT="$CONTRACT" MOCK_REVIEW_CONTRACT="$REVIEW_CONTRACT"
mkdir -p "$MOCK_STATE"

# --- 중첩 run-smokes(바깥 targeted test 가 무과금 스모크 실행기를 부르는 경우 — 러너 사본의 test-cmd.sh 처럼 exec 해 실행기가 그룹 리더가 된다) ---
#   nested-hang: 멈추는 스모크 하나(SMOKE_TIMEOUT_SEC=1 이면 실행기가 exit 124)
#   nested-ignore: TERM 을 무시하는 자식을 남기고 멈추는 스모크 하나(바깥 한도가 먼저 끝난다)
for d in nested-hang nested-ignore; do copy_smoke_runner "$PROJECT_SRC/tests" "$TMP/$d/tests" || fail "픽스처: run-smokes 사본 실패"; done
printf '%s\n' '#!/usr/bin/env bash' 'sleep 600' > "$TMP/nested-hang/tests/smoke-hang.sh"
printf '%s\n' '#!/usr/bin/env bash' 'trap "" TERM' '( trap "" TERM; exec sleep 600 ) & echo $! > "$MOCK_STATE/nested-child.pid"' 'sleep 600' > "$TMP/nested-ignore/tests/smoke-ignore.sh"

# --- unit targeted test: mode 파일로 동작을 고른다 ---
cat > "$TMP/bin/test-01" <<EOF
#!/usr/bin/env bash
echo test-01 >> "\$MOCK_LOG"
echo \$\$ > "\$MOCK_STATE/test.pid"
mode=pass; [ ! -f "\$MOCK_STATE/test-mode" ] || mode="\$(cat "\$MOCK_STATE/test-mode")"
case "\$mode" in
  pass) exit 0;;
  fail-once) rm -f "\$MOCK_STATE/test-mode"; echo "unit 01 test failed"; exit 1;;
  hang) sleep 600;;
  argv-env) printf '%s' "\$2" > "\$MOCK_STATE/argv-2"; env > "\$MOCK_STATE/test-env"; exit 0;;
  hang-ignore) trap '' TERM; ( trap '' TERM; exec sleep 600 ) & echo \$! > "\$MOCK_STATE/test-child.pid"; sleep 600;;
  exit124) exit 124;;
  exit125) exit 125;;
  notfound) exec feature-smoke-missing-tool --run;;
  daemon-stop) echo "Gradle build daemon has been stopped: stop command received"; exit 1;;
  selfkill) kill -KILL \$\$;;
  term-exit0) trap 'exit 0' TERM; sleep 600 & wait \$!;;
  nested124) SMOKE_TIMEOUT_SEC=1 exec bash "$TMP/nested-hang/tests/run-smokes.sh";;
  nested-ignore) SMOKE_TIMEOUT_SEC=60 exec bash "$TMP/nested-ignore/tests/run-smokes.sh";;
  nested-ignore-wrap) SMOKE_TIMEOUT_SEC=60 bash "$TMP/nested-ignore/tests/run-smokes.sh"; exit \$?;;
esac
EOF
chmod +x "$TMP/bin/test-01"
# --- 최종 verify 의 TEST_CMD·LINT_CMD: mode 파일로 동작을 고른다 ---
cat > "$TMP/bin/full-test" <<'EOF'
#!/usr/bin/env bash
echo full-test >> "$MOCK_LOG"
mode=pass; [ ! -f "$MOCK_STATE/verify-mode" ] || mode="$(cat "$MOCK_STATE/verify-mode")"
case "$mode" in
  hang) sleep 600;;
  exit125) exit 125;;
  notfound) exec feature-smoke-missing-tool --run;;
  fail-once) printf pass > "$MOCK_STATE/verify-mode"; echo "full test failed"; exit 1;;
esac
exit 0
EOF
cat > "$TMP/bin/full-lint" <<'EOF'
#!/usr/bin/env bash
echo full-lint >> "$MOCK_LOG"
[ ! -f "$MOCK_STATE/lint-hang" ] || sleep 600
exit 0
EOF
chmod +x "$TMP/bin/full-test" "$TMP/bin/full-lint"
contract_set() { # [jq-식] — 기본 1-unit 계약(+식)을 초안으로 쓰고 러너 없이 수용한다(오케스트레이터의 초안 수용과 같은 함수)
  contract_fixture_json "$FID" IMPL "01-a:src/a.txt:$TMP/bin/test-01" | jq "${1:-.}" > "$TMP/contract.json" \
    && contract_fixture_write "$TMP/repo" "$TMP/contract.json" && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "픽스처: 계약 수용 실패(${1:-기본})"
}
contract_set

# --- 공용 mock CLI (bin/claude 와 bin/codex 는 같은 스크립트) — 역할은 스키마 내용으로 판별한다 ---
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
  validator) emit "{\"schema_version\":$MOCK_VALIDATOR_CONTRACT,\"verdict\":\"PASS\",\"blocking_issues\":[]}"; exit 0;;
  reviewer) echo "reviewer" >> "$MOCK_LOG"; emit "{\"schema_version\":$MOCK_REVIEW_CONTRACT,\"verdict\":\"APPROVE\",\"issues\":[]}"; exit 0;;
  fixer) echo "fixer" >> "$MOCK_LOG"; echo "fixed by fixer" >> src/a.txt
    if [ "$cli" = codex ]; then echo ok; else printf '{"result":"ok",%s}\n' "$usage"; fi; exit 0;;
esac
if printf '%s' "$prompt" | grep -q 'reviews/verify-[0-9-]*\(\.diag\)\{0,1\}\.log'; then
  echo "verify-fix" >> "$MOCK_LOG"; echo "verify fix by worker" >> src/a.txt
  emit "$done_json"; exit 0
fi
if printf '%s' "$prompt" | grep -q 'units/[^ ]*/targeted-test-[0-9]*\(\.diag\)\{0,1\}\.log'; then
  echo "unit-fix" >> "$MOCK_LOG"; echo "fixed by unit fix" >> src/a.txt; printf '%s' "$prompt" > "$MOCK_STATE/unit-fix.prompt"
  emit "$done_json"; exit 0
fi
echo "worker" >> "$MOCK_LOG"
echo "impl 01" >> src/a.txt
emit "$done_json"
exit 0
EOF
chmod +x "$TMP/bin/mock-cli"
cp "$TMP/bin/mock-cli" "$TMP/bin/claude"; cp "$TMP/bin/mock-cli" "$TMP/bin/codex"

fake_pass() { bash .claude/skills/feature/scripts/consensus-loop.sh "$1" > "$TMP/consensus-$1.log" 2>&1 || { cat "$TMP/consensus-$1.log"; fail "픽스처: $1 합의 PASS 체크포인트 생성 실패"; }; }
fake_pass design; fake_pass impl
run_runner() { : > "$MOCK_LOG"; bash "$RUN" > "$TMP/run.log" 2>&1; echo $?; }
reason() { jq -r '.reason' .agent-work/run-state.json; }
status() { jq -r '.status' .agent-work/run-state.json; }
calls() { grep -c "^$1\$" "$MOCK_LOG" || true; }
llm() { grep -cE '^(worker|unit-fix|verify-fix|reviewer|fixer)$' "$MOCK_LOG" || true; }
seq_all() { paste -sd'|' "$MOCK_LOG"; }
tmode() { printf '%s' "$1" > "$MOCK_STATE/test-mode"; }
hist_last() { tail -1 .agent-work/units/01-a/targeted-test.history.jsonl | jq -r "$1"; }
group_gone() { ! kill -0 -- "-$1" 2>/dev/null; }
reset_tree() { # 소스·산출물·mock 상태를 처음 상태로 (테스트 환경 정리 — 파이프라인 동작 아님). 합의 PASS 체크포인트는 남긴다
  git reset -q; git checkout -q -- src
  rm -f "$MOCK_STATE"/*
  rm -rf .agent-work/units .agent-work/implementation-context.json .agent-work/implementation-units.lock.json .agent-work/feature-scope.lock.json .agent-work/worker-baseline.tree \
    .agent-work/worker-baseline.guard.json .agent-work/worker-result.json .agent-work/review-impl.json .agent-work/approved.fingerprint .agent-work/reviews/impl-attempt-* \
    .agent-work/.session-* .agent-work/worker-session.json .agent-work/usage.jsonl .agent-work/usage-summary.json .agent-work/doc-gap-resume.json .agent-work/fast-check \
    .agent-work/risk-verify .agent-work/state.json .agent-work/notify-done.sent .agent-work/live.log .agent-work/.runner.lock .agent-work/post-run-report.json.tmp
  rm -f .agent-work/reviews/verify-* .agent-work/reviews/verify.history.jsonl .agent-work/reviews/worker-* .agent-work/post-run-report.json .agent-work/post-run-report.error.log*
  printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' > .agent-work/run-state.json
}
stopped_at_test() { # 사례 reason cause — 테스트 회차에서 수정 턴 없이 멈췄다
  local c="$1" r="$2" cause="$3"
  [ "$rc" -eq 2 ] && [ "$(status)" = NEED_USER ] && [ "$(reason)" = "$r" ] || fail "$c: NEED_USER/$r 기대(exit $rc, $(status)/$(reason))"
  [ "$(seq_all)" = "worker|test-01" ] || fail "$c: 워커 1회·테스트 1회 뒤 멈춰야 한다: $(seq_all)"
  [ "$(jq -r '.test_retries' .agent-work/run-state.json)" = 0 ] || fail "$c: run-state test_retries 가 바뀜"
  [ ! -f .agent-work/units/01-a/done.json ] || fail "$c: done.json 이 생김"
  [ "$(hist_last .cause)" = "$cause" ] || fail "$c: 실행 기록 cause=$(hist_last .cause) ($cause 기대)"
  grep -q "수정 한도 차감 없음(test_retries=0)" "$TMP/run.log" || fail "$c: detail 에 수정 한도 차감 없음이 없음"
}

# ===== T1: 멈춘 targeted test → UNIT_TEST_TIMEOUT =====
reset_tree; tmode hang
rc="$(TARGETED_TEST_TIMEOUT_SEC=2 run_runner)"
stopped_at_test T1 UNIT_TEST_TIMEOUT watchdog
[ "$(hist_last .status)" = TIMEOUT ] && [ "$(hist_last .timeout_sec)" = 2 ] && [ "$(hist_last .group_cleanup)" = cleared ] || fail "T1: 실행 기록 불일치: $(tail -1 .agent-work/units/01-a/targeted-test.history.jsonl)"
grep -q "unit 01-a: targeted test #1 — 로그 .*targeted-test-01.log, 한도 2s, 원인 watchdog" "$TMP/run.log" || fail "T1: detail 에 로그·한도·원인이 없음"
group_gone "$(cat "$MOCK_STATE/test.pid")" || fail "T1: 테스트 그룹이 남음"
pass "T1: 멈춘 targeted test → UNIT_TEST_TIMEOUT, 수정 턴 0·test_retries 불변·done.json 없음, 기록 TIMEOUT/watchdog/cleared"

# ===== T11: T1 뒤 재실행 → 워커 재호출 없이 targeted test 부터 =====
tmode pass
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "T11: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "test-01|reviewer|full-test|full-lint" ] || fail "T11: 워커 재호출 없이 테스트부터가 아님: $(seq_all)"
jq -e '.verification_summary.unit.targeted_test | .timeouts==1 and .inconclusive==0 and .failures==0 and .runs==2' .agent-work/post-run-report.json >/dev/null \
  || fail "T11: 보고서의 targeted test 집계가 TIMEOUT 을 실패와 구분하지 않음: $(jq -c .verification_summary.unit.targeted_test .agent-work/post-run-report.json)"
pass "T11: 시간 초과 뒤 재실행 → 워커 재호출 없이 targeted test 부터 → DONE, 보고서 targeted test 집계 timeouts 1·failures 0"

# ===== T2: exit 124(중첩 run-smokes 시간 초과) → UNIT_TEST_TIMEOUT·exit_124 =====
reset_tree; tmode nested124
rc="$(TARGETED_TEST_TIMEOUT_SEC=60 run_runner)"
stopped_at_test T2 UNIT_TEST_TIMEOUT exit_124
[ "$(hist_last .exit_code)" = 124 ] && [ "$(hist_last .group_cleanup)" = not_applicable ] || fail "T2: 실행 기록 불일치: $(tail -1 .agent-work/units/01-a/targeted-test.history.jsonl)"
pass "T2: 중첩 실행기의 exit 124 → UNIT_TEST_TIMEOUT(exit_124)"

# ===== T3: exit 125 → UNIT_TEST_INCONCLUSIVE·exit_125 =====
reset_tree; tmode exit125
rc="$(run_runner)"
stopped_at_test T3 UNIT_TEST_INCONCLUSIVE exit_125
[ "$(hist_last .status)" = INCONCLUSIVE ] || fail "T3: 실행 기록 status 불일치"
pass "T3: exit 125 → UNIT_TEST_INCONCLUSIVE(exit_125)"

# ===== T3b(goal 71 R30): 테스트가 부르는 도구가 없음(exit 127) → 환경 문제 — 수정 턴 없이 UNIT_TEST_INCONCLUSIVE·exit_127 =====
reset_tree; tmode notfound
rc="$(run_runner)"
stopped_at_test T3b UNIT_TEST_INCONCLUSIVE exit_127
[ "$(hist_last .exit_code)" = 127 ] && [ "$(hist_last .status)" = INCONCLUSIVE ] || fail "T3b: 실행 기록 불일치: $(tail -1 .agent-work/units/01-a/targeted-test.history.jsonl)"
pass "T3b: 도구 미설치(exit 127) → UNIT_TEST_INCONCLUSIVE(exit_127), 수정 턴·한도 차감 없음"

# ===== T3c: 도구 실행 환경이 끊긴 흔적이 로그에 있는 exit 1 → 코드 실패가 아니다 =====
reset_tree; tmode daemon-stop
rc="$(run_runner)"
stopped_at_test T3c UNIT_TEST_INCONCLUSIVE "environment(Gradle build daemon has been stopped: stop command received)"
jq -r .detail .agent-work/run-state.json | grep -q 'Gradle build daemon has been stopped' || fail "T3c: 중단 사유에 로그의 마지막 줄이 없음"
pass "T3c: Gradle 데몬이 밖에서 멈춘 exit 1 → UNIT_TEST_INCONCLUSIVE(environment), 수정 턴·한도 차감 없음"

# ===== T4: 신호 종료 → UNIT_TEST_INCONCLUSIVE·signal =====
reset_tree; tmode selfkill
rc="$(run_runner)"
stopped_at_test T4 UNIT_TEST_INCONCLUSIVE signal
[ "$(hist_last .exit_code)" -ge 129 ] || fail "T4: 종료 코드가 신호 종료가 아님: $(hist_last .exit_code)"
pass "T4: 자기 KILL → UNIT_TEST_INCONCLUSIVE(signal)"

# ===== T5: 한도 초과 때 TERM 을 받고 exit 0 → PASS 아님 =====
reset_tree; tmode term-exit0
rc="$(TARGETED_TEST_TIMEOUT_SEC=2 run_runner)"
stopped_at_test T5 UNIT_TEST_TIMEOUT watchdog
[ "$(hist_last .exit_code)" = 0 ] || fail "T5: 명령이 exit 0 으로 끝나지 않음(사례 전제)"
pass "T5: 한도 초과 뒤 exit 0 → UNIT_TEST_TIMEOUT(PASS 아님)"

# ===== T6: 바깥 한도 초과 → 중첩 run-smokes 의 TERM 무시 자식도 남지 않음 =====
reset_tree; tmode nested-ignore
rc="$(TARGETED_TEST_TIMEOUT_SEC=2 run_runner)"
stopped_at_test T6 UNIT_TEST_TIMEOUT watchdog
p="$(cat "$MOCK_STATE/nested-child.pid" 2>/dev/null)"
[ -n "$p" ] && ! kill -0 "$p" 2>/dev/null || fail "T6: 중첩 스모크의 TERM 무시 자식($p)이 남음"
group_gone "$(cat "$MOCK_STATE/test.pid")" || fail "T6: 테스트 그룹이 남음"
pass "T6: 바깥 한도 초과 → 중첩 run-smokes 가 자기 스모크 그룹을 정리하고 TERM 무시 자식도 남지 않음"

# ===== T6b: T6 과 같되 테스트 명령이 셸 래퍼로 실행기를 부른다(그룹 리더가 TERM 에 먼저 죽는다) =====
reset_tree; tmode nested-ignore-wrap
rc="$(TARGETED_TEST_TIMEOUT_SEC=2 run_runner)"
stopped_at_test T6b UNIT_TEST_TIMEOUT watchdog
p="$(cat "$MOCK_STATE/nested-child.pid" 2>/dev/null)"
[ -n "$p" ] && ! kill -0 "$p" 2>/dev/null || { kill -KILL "$p" 2>/dev/null; fail "T6b: 래퍼 아래 중첩 스모크의 TERM 무시 자식($p)이 남음"; }
group_gone "$(cat "$MOCK_STATE/test.pid")" || fail "T6b: 테스트 그룹이 남음"
pass "T6b: 셸 래퍼 리더가 먼저 죽어도 바깥 그룹이 빠질 때까지 기다려 중첩 run-smokes 의 정리가 끝난다(TERM 무시 자식 잔존 없음)"

# ===== T7: 러너에 TERM → 테스트 그룹·자식 잔존 없음 =====
reset_tree; tmode hang-ignore; : > "$MOCK_LOG"
bash "$RUN" > "$TMP/run.log" 2>&1 &
runner=$!
n=0; until [ -s "$MOCK_STATE/test-child.pid" ] || [ "$n" -ge 300 ]; do sleep 0.1; n=$((n + 1)); done
[ -s "$MOCK_STATE/test-child.pid" ] || { kill -KILL "$runner" 2>/dev/null; fail "T7: targeted test 가 시작되지 않음"; }
sleep 0.5
kill -TERM "$runner"
wait "$runner"; rc=$?
[ "$rc" -eq 143 ] || fail "T7: 러너 종료 코드 $rc (143 기대)"
group_gone "$(cat "$MOCK_STATE/test.pid")" || fail "T7: 테스트 그룹이 남음"
p="$(cat "$MOCK_STATE/test-child.pid")"; ! kill -0 "$p" 2>/dev/null || fail "T7: TERM 무시 자식($p)이 남음"
pass "T7: targeted test 도중 러너 TERM → 러너 143 종료, 테스트 그룹·TERM 무시 자식 잔존 없음"

# ===== T7b: 셸 래퍼 아래 중첩 run-smokes 가 도는 중 러너에 TERM → 중첩 스모크의 TERM 무시 자식도 잔존 없음 =====
reset_tree; tmode nested-ignore-wrap; : > "$MOCK_LOG"
bash "$RUN" > "$TMP/run.log" 2>&1 &
runner=$!
n=0; until [ -s "$MOCK_STATE/nested-child.pid" ] || [ "$n" -ge 300 ]; do sleep 0.1; n=$((n + 1)); done
[ -s "$MOCK_STATE/nested-child.pid" ] || { kill -KILL "$runner" 2>/dev/null; fail "T7b: 중첩 스모크가 시작되지 않음"; }
sleep 0.5
kill -TERM "$runner"
wait "$runner"; rc=$?
[ "$rc" -eq 143 ] || fail "T7b: 러너 종료 코드 $rc (143 기대)"
group_gone "$(cat "$MOCK_STATE/test.pid")" || fail "T7b: 테스트 그룹이 남음"
p="$(cat "$MOCK_STATE/nested-child.pid")"; ! kill -0 "$p" 2>/dev/null || { kill -KILL "$p" 2>/dev/null; fail "T7b: 래퍼 아래 중첩 스모크의 TERM 무시 자식($p)이 남음"; }
pass "T7b: 셸 래퍼 아래 중첩 run-smokes 도중 러너 TERM → 러너 143 종료, 테스트 그룹·중첩 스모크의 TERM 무시 자식 잔존 없음"

# ===== T7c: 러너가 첫 TERM 으로 테스트 그룹을 정리하는 도중 TERM 을 한 번 더 받아도 정리를 끝낸다 =====
reset_tree; tmode hang-ignore; : > "$MOCK_LOG"
TARGETED_TEST_TIMEOUT_SEC=60 bash "$RUN" > "$TMP/run.log" 2>&1 &
runner=$!
n=0; until [ -s "$MOCK_STATE/test-child.pid" ] || [ "$n" -ge 300 ]; do sleep 0.1; n=$((n + 1)); done
[ -s "$MOCK_STATE/test-child.pid" ] || { kill -KILL "$runner" 2>/dev/null; fail "T7c: targeted test 가 시작되지 않음"; }
sleep 0.5
kill -TERM "$runner"; sleep 0.15; kill -TERM "$runner" 2>/dev/null
wait "$runner"; rc=$?
tp="$(cat "$MOCK_STATE/test.pid")"; p="$(cat "$MOCK_STATE/test-child.pid")"
[ "$rc" -eq 143 ] || { kill -KILL -- "-$tp" 2>/dev/null; fail "T7c: 러너 종료 코드 $rc (143 기대)"; }
group_gone "$tp" || { kill -KILL -- "-$tp" 2>/dev/null; fail "T7c: 두 번째 TERM 뒤 테스트 그룹($tp)이 남음"; }
! kill -0 "$p" 2>/dev/null || { kill -KILL "$p" 2>/dev/null; fail "T7c: 두 번째 TERM 뒤 TERM 무시 자식($p)이 남음"; }
pass "T7c: 정리 중 두 번째 TERM → 러너가 정리를 끝내고 143 종료, 테스트 그룹·TERM 무시 자식 잔존 없음"

# ===== T8: 일반 FAIL → 기존 수정 턴 1회 =====
reset_tree; tmode fail-once
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "T8: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "worker|test-01|unit-fix|test-01|reviewer|full-test|full-lint" ] || fail "T8: 일반 실패의 수정 턴 흐름이 아님: $(seq_all)"
[ "$(jq -sr '[.[].status] | join(",")' .agent-work/units/01-a/targeted-test.history.jsonl)" = "FAIL,PASS" ] || fail "T8: 실행 기록이 FAIL,PASS 가 아님"
grep -q 'Default: fix it and return without rerunning the targeted command' "$MOCK_STATE/unit-fix.prompt" && ! grep -q 'Rerun the failing tests' "$MOCK_STATE/unit-fix.prompt" || fail "T8: 수정 턴 규칙이 러너의 재검사를 알리지 않음"
pass "T8: 일반 FAIL → 기존 수정 턴 1회 → 재테스트 통과 → DONE, 수정 턴의 기본은 전체 재실행 없이 돌려주는 것이다"

# ===== T9: config 에 줄이 없어도 기본값으로 동작 =====
reset_tree
cp "$CFG" "$TMP/config.keep"
grep -v '^TARGETED_TEST_TIMEOUT_SEC=' "$TMP/config.keep" > "$CFG"
rc="$(run_runner)"
cp "$TMP/config.keep" "$CFG"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "T9: DONE 기대(exit $rc, $(status)/$(reason))"
grep -q "targeted test: .*(제한 1800s)" "$TMP/run.log" && [ "$(hist_last .timeout_sec)" = 1800 ] || fail "T9: 기본 한도 1800s 가 쓰이지 않음"
pass "T9: TARGETED_TEST_TIMEOUT_SEC 줄 없는 config → 기본 1800s 로 동작"

# ===== T10: 잘못된 한도 → ENV_ERROR, 모델 0회 =====
for v in 0 abc; do
  reset_tree
  rc="$(TARGETED_TEST_TIMEOUT_SEC="$v" run_runner)"
  [ "$rc" -eq 1 ] && [ "$(status)" = ENV_ERROR ] || fail "T10($v): ENV_ERROR(exit 1) 기대(exit $rc, $(status))"
  [ -z "$(seq_all)" ] || fail "T10($v): 모델·테스트가 호출됨: $(seq_all)"
  grep -q "TARGETED_TEST_TIMEOUT_SEC='$v' — 양의 정수(초)여야 한다" "$TMP/run.log" || fail "T10($v): 원인 안내가 없음"
done
pass "T10: TARGETED_TEST_TIMEOUT_SEC=0·문자 → 모델 0회 ENV_ERROR"

# ===================== targeted test argv 실행(design.md 4.9) =====================
# ===== A1: 공백·';' 가 든 argv 인자는 셸 해석 없이 그대로 전달되고, 하네스 내부 변수는 빠지고 PATH 는 남는다 =====
reset_tree; tmode argv-env
contract_set '.units[0].targeted_test.argv += ["--marker", "a b; echo injected"]'; fake_pass impl
rc="$(CLAUDE_PID=4242 run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "A1: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(cat "$MOCK_STATE/argv-2")" = "a b; echo injected" ] || fail "A1: argv 인자가 그대로 전달되지 않음: '$(cat "$MOCK_STATE/argv-2" 2>/dev/null)'"
grep -q '^injected' .agent-work/units/01-a/targeted-test.log && fail "A1: argv 가 셸로 재해석됨"
grep -qE '^(FEATURE_PROJECT_ROOT|CLAUDE_PID|FEATURE_LIVE_TEE|CONTRACT_FEATURE_ID)=' "$MOCK_STATE/test-env" && fail "A1: 하네스 내부 변수가 테스트 환경에 남음: $(grep -E '^(FEATURE_PROJECT_ROOT|CLAUDE_PID|FEATURE_LIVE_TEE|CONTRACT_FEATURE_ID)=' "$MOCK_STATE/test-env")"
grep -q '^PATH=' "$MOCK_STATE/test-env" || fail "A1: 테스트 환경에 PATH 가 없음"
grep -qx 'FEATURE_TEST_RUN=runner:.agent-work/units/01-a/targeted-test-01.log' "$MOCK_STATE/test-env" || fail "A1: 테스트를 부른 쪽(러너·로그 경로)이 전달되지 않음: $(grep '^FEATURE_TEST_RUN=' "$MOCK_STATE/test-env")"
jq -e --arg p "$TMP/bin/test-01" '.argv == ["bash", $p, "--marker", "a b; echo injected"]' <<< "$(tail -1 .agent-work/units/01-a/targeted-test.history.jsonl)" >/dev/null \
  || fail "A1: 실행 기록의 argv 표기가 argv JSON 이 아님: $(tail -1 .agent-work/units/01-a/targeted-test.history.jsonl)"
pass "A1: 공백·; 인자 그대로 전달(스크립트의 \$2), FEATURE_PROJECT_ROOT·CLAUDE_PID 등 제거·PATH 유지, history argv JSON"

# ===== A2: PATH 에 없는 argv[0] → UNIT_TEST_COMMAND_INVALID, 그 unit 의 워커 호출 0, test_retries 불변 =====
reset_tree
contract_set '.units[0].targeted_test.argv = ["no-such-test-command-xyz"]'; fake_pass impl
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_TEST_COMMAND_INVALID ] || fail "A2: exit 2/UNIT_TEST_COMMAND_INVALID 기대(exit $rc, $(status)/$(reason))"
[ -z "$(seq_all)" ] || fail "A2: 워커·테스트가 호출됨: $(seq_all)"
[ "$(jq -r '.test_retries' .agent-work/run-state.json)" = 0 ] || fail "A2: test_retries 가 바뀜"
pass "A2: PATH 에 없는 argv[0] → UNIT_TEST_COMMAND_INVALID(워커 0회, test_retries 불변)"

# ===== A2b: PATH 에 없는 이름이 worktree 루트의 실행 파일이면 그 파일을 실행한다(gradlew). 실행 권한이 없으면 고칠 argv 를 알려 준다 =====
printf '#!/bin/sh\nexec bash "%s"\n' "$TMP/bin/test-01" > feature-smoke-gradlew && chmod +x feature-smoke-gradlew
git add feature-smoke-gradlew && git -c user.email=smoke@test -c user.name=smoke commit -qm wrapper || fail "A2b: 픽스처 커밋 실패"
reset_tree
contract_set '.units[0].targeted_test.argv = ["feature-smoke-gradlew"]'; fake_pass impl
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(seq_all)" = "worker|test-01|reviewer|full-test|full-lint" ] || fail "A2b: worktree 루트의 실행 파일로 돌지 않음(exit $rc, $(status)/$(reason), $(seq_all))"
grep -q "worktree 루트의 실행 파일 ./feature-smoke-gradlew 를 실행한다" "$TMP/run.log" || fail "A2b: 바꿔 실행한 사실이 로그에 없음"
chmod -x feature-smoke-gradlew; git -c user.email=smoke@test -c user.name=smoke commit -qam "drop exec bit" || fail "A2b: 권한 픽스처 커밋 실패"
reset_tree
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_TEST_COMMAND_INVALID ] && [ -z "$(seq_all)" ] && grep -qF '["sh","feature-smoke-gradlew"' "$TMP/run.log" || fail "A2b: 실행 권한 없는 파일의 안내가 다름(exit $rc, $(reason), $(seq_all))"
pass "A2b: worktree 루트의 실행 파일은 ./이름 으로 실행, 실행 권한이 없으면 워커 0회로 멈추고 고칠 argv 를 알려 준다"

# ===== A3: 앞 unit 이 만들기로 한 '/' 포함 argv[0] 을 앞 unit 의 워커가 만들지 않았다 → 뒤 unit 진입에서 UNIT_TEST_COMMAND_INVALID =====
reset_tree
contract_fixture_json "$FID" IMPL "01-a:src/a.txt,tools/run-02.sh:$TMP/bin/test-01" "02-b:src/a.txt:$TMP/bin/test-01" \
  | jq '.units[1].targeted_test.argv = ["tools/run-02.sh"]' > "$TMP/contract.json" \
  && contract_fixture_write "$TMP/repo" "$TMP/contract.json" && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "A3: 계약 수용 실패"
fake_pass impl
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_TEST_COMMAND_INVALID ] || fail "A3: exit 2/UNIT_TEST_COMMAND_INVALID 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "worker|test-01" ] || fail "A3: 01 만 워커·테스트가 돌고 02 의 워커는 0회여야 한다: $(seq_all)"
[ -f .agent-work/units/01-a/done.json ] && [ ! -f .agent-work/units/02-b/worker-before.tree ] || fail "A3: 01 완료·02 워커 미호출 상태가 아님"
[ "$(jq -r '.test_retries' .agent-work/run-state.json)" = 0 ] || fail "A3: test_retries 가 바뀜"
grep -q "tools/run-02.sh" "$TMP/run.log" || fail "A3: detail 에 argv[0] 경로가 없음"
pass "A3: 앞 unit 이 만들지 않은 '/' 포함 argv[0] → 뒤 unit 진입에서 UNIT_TEST_COMMAND_INVALID(뒤 unit 워커 0회, test_retries 불변)"

# ===== A4: unit 의 timeout_sec 이 기본 한도(TARGETED_TEST_TIMEOUT_SEC)를 대신한다 =====
reset_tree; tmode hang
contract_set '.units[0].targeted_test.timeout_sec = 2'; fake_pass impl
rc="$(run_runner)"
stopped_at_test A4 UNIT_TEST_TIMEOUT watchdog
[ "$(hist_last .timeout_sec)" = 2 ] || fail "A4: 실행 기록 한도가 timeout_sec(2) 가 아님: $(hist_last .timeout_sec)"
contract_set; fake_pass impl
pass "A4: timeout_sec 2 → 기본 1800s 대신 2s 한도로 UNIT_TEST_TIMEOUT"

# ===================== 최종 verify =====================
vstop() { # 사례 reason cause 기대-호출순서 — verify 에서 수정 턴 없이 멈췄다
  local c="$1" r="$2" cause="$3" want="$4"
  [ "$rc" -eq 2 ] && [ "$(status)" = NEED_USER ] && [ "$(reason)" = "$r" ] || fail "$c: NEED_USER/$r 기대(exit $rc, $(status)/$(reason))"
  [ "$(seq_all)" = "$want" ] || fail "$c: 호출 순서 불일치(리뷰어·워커 추가 호출 없음이어야 한다): $(seq_all)"
  [ "$(jq -r '.test_retries' .agent-work/run-state.json)" = 0 ] && [ "$(jq -r '.stage' .agent-work/run-state.json)" = verify ] || fail "$c: test_retries 가 바뀌었거나 stage 가 verify 가 아님: $(jq -c '{stage, test_retries}' .agent-work/run-state.json)"
  [ "$(tail -1 .agent-work/reviews/verify.history.jsonl | jq -r .cause)" = "$cause" ] || fail "$c: verify 기록 cause 불일치: $(tail -1 .agent-work/reviews/verify.history.jsonl)"
  grep -q "수정 한도 차감 없음(test_retries=0)" "$TMP/run.log" || fail "$c: detail 에 수정 한도 차감 없음이 없음"
}
# ===== V1: TEST_CMD 멈춤 → VERIFY_TIMEOUT =====
reset_tree; printf hang > "$MOCK_STATE/verify-mode"
rc="$(VERIFY_TIMEOUT_SEC=2 run_runner)"
vstop V1 VERIFY_TIMEOUT watchdog "worker|test-01|reviewer|full-test"
[ "$(tail -1 .agent-work/reviews/verify.history.jsonl | jq -r '.status + " " + (.timeout_sec|tostring) + " " + .group_cleanup')" = "TIMEOUT 2 cleared" ] || fail "V1: verify 기록 불일치"
pass "V1: TEST_CMD 멈춤 → VERIFY_TIMEOUT, 리뷰어·워커 추가 호출 0·test_retries 불변·review 로 역행 없음"
# ===== V6: V1 뒤 재실행 → 모델 재호출 없이 verify 부터 / V7: 보고서 집계 =====
printf pass > "$MOCK_STATE/verify-mode"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "V6: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "full-test|full-lint" ] || fail "V6: 모델 재호출 없이 verify 부터가 아님: $(seq_all)"
jq -e '.verification_summary.feature.final_verify | .timeouts==1 and .inconclusive==0 and .failures==0 and .runs==2' .agent-work/post-run-report.json >/dev/null \
  || fail "V7: 보고서의 final verify 집계가 TIMEOUT 을 실패와 구분하지 않음: $(jq -c .verification_summary.feature.final_verify .agent-work/post-run-report.json)"
pass "V6: 시간 초과 뒤 재실행 → 모델 0회로 verify 부터 → DONE / V7: 보고서 final verify 집계 timeouts 1·failures 0"
# ===== V2: LINT_CMD 멈춤 → VERIFY_TIMEOUT(합산 한도) =====
reset_tree; : > "$MOCK_STATE/lint-hang"
rc="$(VERIFY_TIMEOUT_SEC=2 run_runner)"
vstop V2 VERIFY_TIMEOUT watchdog "worker|test-01|reviewer|full-test|full-lint"
grep -q '\[feature-run\] 린트: ' "$(tail -1 .agent-work/reviews/verify.history.jsonl | jq -r .log)" || fail "V2: verify 로그에 린트 안내 줄이 없음"
pass "V2: TEST_CMD 통과 뒤 LINT_CMD 멈춤 → VERIFY_TIMEOUT(합산 한도), 린트 안내 줄은 verify 로그에"
# ===== V3: TEST_CMD exit 125 → VERIFY_INCONCLUSIVE =====
reset_tree; printf exit125 > "$MOCK_STATE/verify-mode"
rc="$(run_runner)"
vstop V3 VERIFY_INCONCLUSIVE exit_125 "worker|test-01|reviewer|full-test"
pass "V3: TEST_CMD exit 125 → VERIFY_INCONCLUSIVE"
# ===== V3b(goal 71 R30): TEST_CMD 가 부르는 도구가 없음(exit 127) → worker-fix 없이 VERIFY_INCONCLUSIVE·exit_127 =====
reset_tree; printf notfound > "$MOCK_STATE/verify-mode"
rc="$(run_runner)"
vstop V3b VERIFY_INCONCLUSIVE exit_127 "worker|test-01|reviewer|full-test"
pass "V3b: TEST_CMD 도구 미설치(exit 127) → VERIFY_INCONCLUSIVE, worker-fix·재리뷰 없음"
# ===== V4: 일반 FAIL → 기존 worker-fix 1회 → review =====
reset_tree; printf fail-once > "$MOCK_STATE/verify-mode"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "V4: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(seq_all)" = "worker|test-01|reviewer|full-test|verify-fix|reviewer|full-test|full-lint" ] || fail "V4: 일반 실패의 worker-fix → review 흐름이 아님: $(seq_all)"
pass "V4: 일반 FAIL → 기존 worker-fix 1회 → 재리뷰 → verify 통과 → DONE"
# ===== V5: 잘못된 verify 한도 → ENV_ERROR, 모델 0회 =====
reset_tree
rc="$(VERIFY_TIMEOUT_SEC=0 run_runner)"
[ "$rc" -eq 1 ] && [ "$(status)" = ENV_ERROR ] && [ -z "$(seq_all)" ] || fail "V5: 모델 0회 ENV_ERROR 기대(exit $rc, $(status), 호출 $(seq_all))"
grep -q "VERIFY_TIMEOUT_SEC='0' — 양의 정수(초)여야 한다" "$TMP/run.log" || fail "V5: 원인 안내가 없음"
pass "V5: VERIFY_TIMEOUT_SEC=0 → 모델 0회 ENV_ERROR"

echo "[SMOKE DONE] tests/smoke-test-timeouts.sh — 임시 디렉터리: $TMP"
