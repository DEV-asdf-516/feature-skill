#!/usr/bin/env bash
# =============================================================
# 검증 게이트 스모크의 공용 준비 — 임시 fixture 프로젝트·mock CLI·검사 스크립트·실행과 기록 조회 도우미
# 파일 경로: tests/verification-gates-fixture.sh
# tests/smoke-verification-gates.sh · smoke-baseline-check.sh · smoke-risk-verify.sh · smoke-post-run-report.sh 가 source 한다. 직접 실행하지 않는다.
# fixture 프로젝트는 자기 검사 스크립트(tools/unit-check.sh — 변경 파일의 금지 토큰, tools/risk.sh — 위험도 판정 + 추가 검증)를 갖는다. 하네스에는 그 규칙이 없다.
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
