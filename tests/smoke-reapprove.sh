#!/usr/bin/env bash
# =============================================================
# 스모크: DONE 이후 재승인 경로 (--feature <id> --reapprove) — 실제 LLM 호출 없음 (공용 mock CLI), 임시 저장소
# 파일 경로: tests/smoke-reapprove.sh
# 사용법: bash tests/smoke-reapprove.sh   (어디서든 실행 가능)
#
# DONE 은 파일로 위조하지 않는다 — 합의 PASS 는 consensus-loop.sh(mock 검증자)로, DONE 은 러너가 워커 mock → 리뷰어 mock APPROVE → verify 로 만든다.
# 사례:
#   A. DONE + 지문 유효: 옵션 없는 재실행·--reapprove 모두 exit 0·mock 0회, 재승인은 '승인 지문 유효' 만 출력, run-state 불변, 재승인 기록 없음
#   B. DONE + 범위 안 변경: 옵션 없는 재실행이 --feature <id> --reapprove 를 안내, --finalize 거부 문구에서 꺼낸 인자 그대로 재승인 →
#      리뷰어 1회(수정자·워커·검증자 0회) 뒤 DONE, 승인 지문 = 현재 지문, 기록 1줄·patch, stale_count 0, history 에 review/RUNNING,
#      보고서 source_fingerprint = 새 승인 지문·reapprovals 1건(사례 A 는 []), 이어서 --finalize 성공
#   C. 범위 안 + 범위 밖 변경: 범위 밖 경로 [WARN], 리뷰어 1회 뒤 DONE, 범위 밖 파일 그대로, 기록의 out_of_scope_changes
#   D. finalize 기록: (1) FINALIZED 로 정리된 피처 → exit 1, worktree·브랜치 재생성 없음 (2) 같은 lifecycle APPLIED_CLEANUP_INCOMPLETE → exit 1, run-state 불변
#      (3) 같은 lifecycle CONFLICT → 거부하지 않음(리뷰어 1회 뒤 DONE)
#   E. 재승인 중 REQUEST_CHANGES → 수정자 1회 → 리뷰어 APPROVE → DONE
#   F. 거부: --feature 없음·조합(--new/--finalize/--contract-impact/--new-review-attempt) → exit 1·mock 0·run-state 불변,
#      범위 안 변경 + 계약 정본 변경(DEC 문장) → exit 1·mock 0·run-state 불변, 사유에 판정 이름
#   G. status ≠ DONE 에서 --reapprove → '효과 없음' 경고, 종료 코드가 옵션 없는 실행과 같다
#   H. 사전 판정 앞의 기존 중단점(DECISION_JOURNAL_INVALID — 원장 새 줄의 스키마 위반)에 걸린 --reapprove → 그 종료 코드(3)지만 run-state·usage-summary 불변, mock 0, 기록 없음
# 계약 fixture: unit 01-a(IMP-001, src/a.txt, targeted test argv ["true"]) — tests/contract-fixture.sh
#   H 는 옵션 없는 DONE 재실행에도 같다(--new 만 상태를 새로 시작한다)
#   J. 사전 판정 통과 뒤 재승인 기록 저장 실패 → exit 1, run-state DONE·usage-summary 불변, 다음 옵션 없는 재실행은 DONE 조기 종료
#   I. 재승인 중 수정자가 코드를 첫 승인 상태로 되돌려 승인 지문이 옛 값과 같아짐 → 보고서를 재사용하지 않고 다시 만든다(reapprovals 1건, source_reapprovals = 기록 지문)
# =============================================================
set -u
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-reapprove-$$"
mkdir -p "$TMP/bin" "$TMP/work/proj/.claude/hooks" "$TMP/work/proj/.claude/skills"
TMP="$(cd "$TMP" && pwd -P)"; WORK="$TMP/work"; SRC="$WORK/proj"   # macOS /var → /private/var: 러너가 출력하는 물리 경로와 맞춘다
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

# --- 임시 저장소: 스킬 복사 + mock CLI·검사 명령 치환 (tests/smoke-feature-worktree.sh 와 같은 형태) ---
cp -R "$SKILL_SRC" "$SRC/.claude/skills/feature" && config_fixture_reset "$SRC/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$SRC/.claude/hooks/" 2>/dev/null || echo "core rules" > "$SRC/.claude/hooks/core_rules.md"
printf '{"hooks":{}}\n' > "$SRC/.claude/settings.json"
mkdir -p "$SRC/.codex/hooks" && printf '#!/bin/sh\nexit 0\n' > "$SRC/.codex/hooks/worker_guard.sh"
CFG="$SRC/.claude/skills/feature/config.sh"
RUNTIME_LIB="$SRC/.claude/skills/feature/scripts/lib/runtime.sh"
LOADER="$SRC/.claude/skills/feature/scripts/lib/bootstrap.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^TEST_CMD=.*|TEST_CMD=\"true\"|; s|^LINT_CMD=.*|LINT_CMD=\"true\"|" "$CFG" && rm -f "$CFG.bak"
RUN="$SRC/.claude/skills/feature/scripts/feature-run.sh"
CONSENSUS="$SRC/.claude/skills/feature/scripts/consensus-loop.sh"
GIT="git -c user.email=smoke@test -c user.name=smoke"

cd "$SRC" || exit 1
git init -q -b main
printf '.agent-work/\n.claude/\n.codex/\n' > .gitignore
mkdir -p src && echo "a base" > src/a.txt && echo "other base" > src/other.txt
git add -A && $GIT commit -qm baseline

CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
REVIEW_CONTRACT="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_LOG="$TMP/calls.log" MOCK_STATE="$TMP/mock-state" MOCK_VALIDATOR_CONTRACT="$CONTRACT" MOCK_REVIEW_CONTRACT="$REVIEW_CONTRACT"
mkdir -p "$MOCK_STATE"; : > "$MOCK_LOG"

# --- 공용 mock CLI (bin/claude 와 bin/codex 는 같은 스크립트) — 역할은 스키마로 판별하고 모든 역할 호출을 기록한다 ---
cat > "$TMP/bin/mock-cli" <<'EOF'
#!/usr/bin/env bash
cli="$(basename "$0")"
out=""; schema=""; editing=0; resume_tid=""; want_help=0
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
  *) shift;;
esac; done
[ "$want_help" = 1 ] && { echo "usage: codex exec resume [--json] [--output-schema] [--output-last-message] [--sandbox]"; exit 0; }
usage='"session_id":"fake","total_cost_usd":0,"num_turns":1,"usage":{"input_tokens":0,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}'
[ "$cli" = codex ] && printf '{"type":"thread.started","thread_id":"%s"}\n' "${resume_tid:-mock-thread-$$}"
emit() {
  if [ "$cli" = codex ]; then
    if [ -n "$out" ]; then printf '%s\n' "$1" > "$out"; else printf '%s\n' "$1"; fi
    printf '{"type":"turn.completed","usage":{"input_tokens":0,"cached_input_tokens":0,"cache_write_input_tokens":0,"output_tokens":0}}\n'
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
echo "$role" >> "$MOCK_LOG"
case "$role" in
  validator) emit "{\"schema_version\":$MOCK_VALIDATOR_CONTRACT,\"verdict\":\"PASS\",\"blocking_issues\":[]}"; exit 0;;
  reviewer)
    if [ -f "$MOCK_STATE/review-rc" ]; then   # 1회만 수정 요청 → 기존 수정자 경로
      mv "$MOCK_STATE/review-rc" "$MOCK_STATE/review-rc.used"
      emit "{\"schema_version\":$MOCK_REVIEW_CONTRACT,\"verdict\":\"REQUEST_CHANGES\",\"issues\":[{\"id\":\"R-01\",\"action\":\"FIX_CODE\",\"category\":\"CONTRACT_VIOLATION\",\"evidence_type\":\"DIRECT_MISMATCH\",\"basis_refs\":[\"contract:IMP-001\"],\"code_refs\":[\"src/a.txt:L1-L1\"],\"reachable_scenario\":\"\",\"impact\":\"\",\"why_blocks_now\":\"x\",\"required_outcome\":\"y\",\"origin\":\"ROUND_1\",\"previous_issue_id\":\"\",\"fix_ref\":\"\",\"user_question\":\"\",\"options\":[]}]}"
      exit 0
    fi
    emit "{\"schema_version\":$MOCK_REVIEW_CONTRACT,\"verdict\":\"APPROVE\",\"issues\":[]}"; exit 0;;
  fixer)
    if [ -f "$MOCK_STATE/fixer-restore" ]; then   # 1회만: 지정된 내용으로 되돌린다(첫 승인 상태 복원)
      cp "$MOCK_STATE/fixer-restore" src/a.txt; rm -f "$MOCK_STATE/fixer-restore"
    else
      echo "fixed by fixer" >> src/a.txt
    fi
    if [ "$cli" = codex ]; then echo ok; else printf '{"result":"ok",%s}\n' "$usage"; fi; exit 0;;
  worker)
    if [ -f "$MOCK_STATE/worker-undecided" ]; then
      emit '{"status":"UNDECIDED","undecided":[{"kind":"USER_DECISION","location":"src/a.txt","paths":["src/a.txt"],"decision_needed":"policy","options":["a","b"]}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'
      exit 0
    fi
    echo "impl by worker" >> src/a.txt
    emit '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'
    exit 0;;
esac
EOF
chmod +x "$TMP/bin/mock-cli"
cp "$TMP/bin/mock-cli" "$TMP/bin/claude"; cp "$TMP/bin/mock-cli" "$TMP/bin/codex"

# --- 헬퍼 ---
# 러너는 원본에서 부른다. 호출자 셸의 러너 환경·NTFY_* 가 새어 들지 않게 밀폐한다(tests/run-smokes.sh 와 같다).
runner_env() { env -u FEATURE_PROJECT_ROOT -u CLAUDE_PID -u FEATURE_LIVE_TEE -u FEATURE_ORIGIN_ROOT PATH="$TMP/bin:$PATH" NTFY_TOPIC= NTFY_TOKEN= "$@"; }
run_raw() { # log-name args... → exit, 로그 $TMP/<log-name>.log. 호출 전 mock 기록을 비운다
  local name="$1"; shift
  : > "$MOCK_LOG"
  (cd "$SRC" && runner_env bash "$RUN" "$@") > "$TMP/$name.log" 2>&1; echo $?
}
calls() { wc -l < "$MOCK_LOG" | tr -d ' '; }
role_calls() { grep -cx "$1" "$MOCK_LOG"; }
wt() { printf '%s/proj-feature-%s' "$WORK" "$1"; }
fp_now() { (cd "$1" && source "$LOADER" && compute_approval_fingerprint); }
source "$PROJECT_SRC/tests/contract-fixture.sh"
contract_accept_in() { # worktree feature-id — 러너 없이 러너의 수용 함수로 초안을 정본으로(design-accepted 1)
  (cd "$1" && runner_env FEATURE_PROJECT_ROOT="$1" bash -c "source '$LOADER' && contract_draft_accept '$2' 1") \
    || { echo "[contract] 초안 수용 실패: $1 $(cat "$1/.agent-work/contract-draft.rejection.json" 2>/dev/null)" >&2; return 1; }
}
state_of() { jq -r '.status' "$(wt "$1")/.agent-work/run-state.json"; }
setup_feature() { # id — worktree 생성(exit 3) → 합의 문서·범위·unit 픽스처(worktree .agent-work) → consensus-loop.sh 로 합의 PASS
  local id="$1" w rc phase
  rc="$(run_raw "boot-$id" --feature "$id")"
  [ "$rc" = 3 ] || { cat "$TMP/boot-$id.log"; fail "전제($id): 부트스트랩 exit 3(DESIGN_MISSING) 기대, 실제 $rc"; }
  w="$(wt "$id")"
  contract_fixture_json "$id" IMPL "01-a:src/a.txt:tests/a-test.sh" | jq '.units[0].targeted_test.argv = ["true"]' > "$TMP/contract-$id.json" \
    && contract_fixture_write "$w" "$TMP/contract-$id.json" && contract_accept_in "$w" "$id" || fail "전제($id): 계약 초안 수용 실패"
  for phase in design impl; do
    (cd "$w" && runner_env FEATURE_PROJECT_ROOT="$w" CONTRACT_FEATURE_ID="$id" bash "$CONSENSUS" "$phase") > "$TMP/consensus-$id-$phase.log" 2>&1 \
      || { cat "$TMP/consensus-$id-$phase.log"; fail "전제($id): $phase 합의 PASS 생성 실패"; }
  done
}
done_feature() { # id — 실제 러너로 DONE 까지
  local rc
  setup_feature "$1"
  rc="$(run_raw "done-$1" --feature "$1")"
  [ "$rc" = 0 ] && [ "$(state_of "$1")" = DONE ] || { tail -40 "$TMP/done-$1.log"; fail "전제($1): DONE 기대, 실제 exit $rc / $(state_of "$1")"; }
  [ "$(jq -r '.next_step' "$(wt "$1")/.agent-work/review-impl.json")" = APPROVE ] || fail "전제($1): review-impl.json 이 APPROVE 가 아님"
}
reapprove_ok() { # case id — 재승인 뒤 DONE·지문·기록 공통 단언
  local w; w="$(wt "$2")"
  [ "$(state_of "$2")" = DONE ] || fail "$1: 재승인 뒤 run-state DONE 이 아님($(state_of "$2"))"
  [ "$(cat "$w/.agent-work/approved.fingerprint")" = "$(fp_now "$w")" ] || fail "$1: approved.fingerprint 가 현재 지문과 다름"
  [ "$(wc -l < "$w/.agent-work/reapprovals.jsonl" | tr -d ' ')" = 1 ] || fail "$1: reapprovals.jsonl 이 1줄이 아님"
}

# ===== 사례 A: DONE + 지문 유효 =====
done_feature fa
WA="$(wt fa)"
cp "$WA/.agent-work/run-state.json" "$TMP/fa-state.before"
rc="$(run_raw a-plain --feature fa)"
[ "$rc" = 0 ] && [ "$(calls)" = 0 ] || { cat "$TMP/a-plain.log"; fail "A: 옵션 없는 재실행 exit 0·mock 0 기대, 실제 $rc/$(calls)"; }
grep -q -- '--reapprove' "$TMP/a-plain.log" && fail "A: 지문이 유효한데 --reapprove 경고가 나옴"
grep -q '승인 지문을 확인할 수 없다' "$TMP/a-plain.log" && fail "A: 지문이 유효한데 확인 불가 경고가 나옴"
rc="$(run_raw a-reapprove --feature fa --reapprove)"
[ "$rc" = 0 ] && [ "$(calls)" = 0 ] || { cat "$TMP/a-reapprove.log"; fail "A: --reapprove exit 0·mock 0 기대, 실제 $rc/$(calls)"; }
grep -q '\[reapprove\] 승인 지문 유효' "$TMP/a-reapprove.log" || fail "A: '승인 지문 유효' 출력 없음"
cmp -s "$WA/.agent-work/run-state.json" "$TMP/fa-state.before" || fail "A: run-state 가 바뀜"
[ ! -e "$WA/.agent-work/reapprovals.jsonl" ] || fail "A: 지문 유효인데 재승인 기록이 생김"
jq -e '.reapprovals == []' "$WA/.agent-work/post-run-report.json" >/dev/null || fail "A: 재승인 없는 보고서의 reapprovals 가 [] 가 아님"
pass "A: DONE + 지문 유효 → 옵션 없는 재실행 무경고, --reapprove 는 '승인 지문 유효'(mock 0회·run-state 불변·기록 없음), 보고서 reapprovals []"

# ===== 사례 F(인자): --feature 없음·조합 거부 — 아무것도 만들거나 바꾸지 않음 =====
rc="$(run_raw f-nofeature --reapprove)"
[ "$rc" = 1 ] && [ "$(calls)" = 0 ] && grep -q -- '--reapprove 는 --feature <id> 와 함께 쓴다' "$TMP/f-nofeature.log" \
  || { cat "$TMP/f-nofeature.log"; fail "F: --feature 없는 --reapprove 는 exit 1 + 사유 기대, 실제 $rc"; }
[ ! -e "$SRC/.agent-work/run-state.json" ] && [ ! -e "$SRC/.agent-work/live.log" ] || fail "F: 거부됐는데 원본에 run-state/live.log 가 생김"
for combo in --new --finalize --contract-impact --new-review-attempt; do
  rc="$(run_raw f-combo --feature fa --reapprove "$combo")"
  [ "$rc" = 1 ] && [ "$(calls)" = 0 ] && grep -q -- '--reapprove 는 --new / --finalize / --contract-impact / --new-review-attempt 와 함께 쓸 수 없다' "$TMP/f-combo.log" \
    || { cat "$TMP/f-combo.log"; fail "F: --reapprove $combo 는 exit 1 + 사유 기대, 실제 $rc"; }
  cmp -s "$WA/.agent-work/run-state.json" "$TMP/fa-state.before" || fail "F: --reapprove $combo 거부인데 run-state 가 바뀜"
done
[ ! -e "$SRC/.agent-work/run-state.json" ] && [ ! -e "$SRC/.agent-work/live.log" ] || fail "F: 조합 거부인데 원본에 run-state/live.log 가 생김"
pass "F(인자): --feature 없음·--new/--finalize/--contract-impact/--new-review-attempt 조합 → exit 1, mock 0, run-state 불변"

# ===== 사례 H: 사전 판정 앞의 기존 중단점(DECISION_JOURNAL_INVALID) → 그 종료 코드지만 run-state·usage-summary 불변 =====
echo "post-done edit" >> "$WA/src/a.txt"
[ ! -f "$WA/.agent-work/decisions.jsonl" ] || cp "$WA/.agent-work/decisions.jsonl" "$TMP/fa-decisions.before"
echo '{"type":"USER_DECISION","id":"UD-001","question":"scope 없는 질문","answer":"답","source":{"kind":"USER_MESSAGE"},"recorded_at":"t"}' >> "$WA/.agent-work/decisions.jsonl"
[ -f "$WA/.agent-work/usage-summary.json" ] || fail "H: 전제 usage-summary.json 없음"
touch -t 200001010000 "$WA/.agent-work/usage-summary.json"; touch -t 200001010001 "$TMP/h-usage-ref"
rc="$(run_raw h-reapprove --feature fa --reapprove)"
[ "$rc" = 3 ] && [ "$(calls)" = 0 ] && grep -q 'DECISION_JOURNAL_INVALID' "$TMP/h-reapprove.log" \
  || { cat "$TMP/h-reapprove.log"; fail "H: scope 없는 결정이면 DECISION_JOURNAL_INVALID(exit 3)·mock 0 기대, 실제 $rc/$(calls)"; }
cmp -s "$WA/.agent-work/run-state.json" "$TMP/fa-state.before" || fail "H: 기존 중단점에서 멈췄는데 run-state 가 바뀜(DONE 이 덮임)"
[ "$WA/.agent-work/usage-summary.json" -nt "$TMP/h-usage-ref" ] && fail "H: 기존 중단점에서 멈췄는데 usage-summary.json 이 다시 쓰임"
[ ! -e "$WA/.agent-work/reapprovals.jsonl" ] || fail "H: 사전 판정 전 중단인데 재승인 기록이 생김"
rc="$(run_raw h-plain --feature fa)"
[ "$rc" = 3 ] && [ "$(calls)" = 0 ] && grep -q 'DECISION_JOURNAL_INVALID' "$TMP/h-plain.log" \
  || { cat "$TMP/h-plain.log"; fail "H: 옵션 없는 DONE 재실행도 DECISION_JOURNAL_INVALID(exit 3)·mock 0 기대, 실제 $rc/$(calls)"; }
cmp -s "$WA/.agent-work/run-state.json" "$TMP/fa-state.before" || fail "H: 옵션 없는 DONE 재실행이 기존 중단점에서 run-state 를 바꿈(DONE 이 덮임)"
[ "$WA/.agent-work/usage-summary.json" -nt "$TMP/h-usage-ref" ] && fail "H: 옵션 없는 DONE 재실행이 기존 중단점에서 usage-summary.json 을 다시 씀"
if [ -f "$TMP/fa-decisions.before" ]; then cp "$TMP/fa-decisions.before" "$WA/.agent-work/decisions.jsonl"; else mv "$WA/.agent-work/decisions.jsonl" "$TMP/fa-decisions.spent"; fi   # 픽스처 복원
pass "H: DECISION_JOURNAL_INVALID 에 걸린 --reapprove·옵션 없는 재실행 → exit 3, mock 0, run-state DONE·usage-summary 불변, 기록 없음"

# ===== 사례 J: 사전 판정 통과 뒤 재승인 기록 저장 실패 → exit 1, run-state DONE 불변, 다음 옵션 없는 재실행은 DONE 조기 종료 =====
mkdir "$WA/.agent-work/reapprovals.jsonl"   # 디렉터리라 >> 가 실패한다
rc="$(run_raw j-reapprove --feature fa --reapprove)"
[ "$rc" = 1 ] && [ "$(calls)" = 0 ] && grep -q '재승인 기록 저장 실패' "$TMP/j-reapprove.log" \
  || { cat "$TMP/j-reapprove.log"; fail "J: 기록 저장 실패면 exit 1·mock 0·사유 기대, 실제 $rc/$(calls)"; }
cmp -s "$WA/.agent-work/run-state.json" "$TMP/fa-state.before" || fail "J: 기록 저장 실패인데 run-state 가 바뀜($(jq -c '{stage,status,reason}' "$WA/.agent-work/run-state.json"))"
[ "$WA/.agent-work/usage-summary.json" -nt "$TMP/h-usage-ref" ] && fail "J: 기록 저장 실패인데 usage-summary.json 이 다시 쓰임"
mv "$WA/.agent-work/reapprovals.jsonl" "$TMP/j-reapprovals-dir"   # 픽스처 복원(사례 A 의 '기록 없음' 전제)
mkdir -p "$TMP/j-patches"; mv "$WA/.agent-work/reviews"/reapprove-*.patch "$TMP/j-patches/" 2>/dev/null || true
rc="$(run_raw j-after --feature fa)"
[ "$rc" = 0 ] && [ "$(calls)" = 0 ] && [ "$(state_of fa)" = DONE ] || { cat "$TMP/j-after.log"; fail "J: 실패 뒤 옵션 없는 재실행은 DONE 조기 종료(exit 0·mock 0) 기대, 실제 $rc/$(calls)/$(state_of fa)"; }
pass "J: 재승인 기록 저장 실패 → exit 1, mock 0, run-state DONE·usage-summary 불변, 다음 옵션 없는 재실행은 DONE 조기 종료"

# ===== 사례 B: DONE + 범위 안 변경 → finalize 거부 문구의 명령 그대로 재승인 → finalize =====
done_feature fb
WB="$(wt fb)"
echo "post-done edit" >> "$WB/src/a.txt"
rc="$(run_raw b-plain --feature fb)"
[ "$rc" = 0 ] && [ "$(calls)" = 0 ] || { cat "$TMP/b-plain.log"; fail "B: 옵션 없는 재실행 exit 0·mock 0 기대, 실제 $rc/$(calls)"; }
grep '\[WARN\]' "$TMP/b-plain.log" | grep -q -- '--feature fb --reapprove' || { cat "$TMP/b-plain.log"; fail "B: 옵션 없는 재실행 경고에 --feature fb --reapprove 가 없음"; }
[ "$(state_of fb)" = DONE ] || fail "B: 옵션 없는 재실행이 run-state 를 바꿈"
rc="$(run_raw b-fin1 --feature fb --finalize)"
[ "$rc" = 1 ] || { cat "$TMP/b-fin1.log"; fail "B: 지문 stale 인 --finalize 는 exit 1 기대, 실제 $rc"; }
args="$(grep '승인 지문이 유효하지 않음' "$TMP/b-fin1.log" | grep -o -- '--feature [^ ]* --reapprove')"
[ -n "$args" ] || { cat "$TMP/b-fin1.log"; fail "B: finalize 거부 문구에서 --feature … --reapprove 를 꺼내지 못함"; }
# shellcheck disable=SC2086 # 안내 문구의 인자를 단어 그대로 넘긴다
rc="$(run_raw b-reapprove $args)"
[ "$rc" = 0 ] || { tail -40 "$TMP/b-reapprove.log"; fail "B: 재승인 exit 0 기대, 실제 $rc"; }
[ "$(role_calls reviewer)" = 1 ] && [ "$(calls)" = 1 ] || fail "B: 리뷰어 정확히 1회·다른 역할 0회 기대, 실제 $(tr '\n' ' ' < "$MOCK_LOG")"
reapprove_ok B fb
jq -e '.changed_in_scope == ["src/a.txt"] and .out_of_scope_changes == [] and (.approved_tree|type=="string") and (.since_approval_patch|type=="string")' \
  "$WB/.agent-work/reapprovals.jsonl" >/dev/null || fail "B: 재승인 기록 형식·변경 목록 불일치: $(cat "$WB/.agent-work/reapprovals.jsonl")"
[ -s "$WB/.agent-work/$(jq -r '.since_approval_patch' "$WB/.agent-work/reapprovals.jsonl")" ] || fail "B: 승인 이후 patch 파일 없음"
grep -q 'post-done edit' "$WB/.agent-work/$(jq -r '.since_approval_patch' "$WB/.agent-work/reapprovals.jsonl")" || fail "B: patch 에 승인 이후 변경이 없음"
[ "$(jq -r '.stale_count' "$WB/.agent-work/run-state.json")" = 0 ] || fail "B: stale_count 가 0 이 아님"
jq -e 'any(.history[]; .stage=="review" and .status=="RUNNING")' "$WB/.agent-work/run-state.json" >/dev/null || fail "B: run-state history 에 review/RUNNING 항목 없음"
jq -e --arg fp "$(cat "$WB/.agent-work/approved.fingerprint")" '.source_fingerprint == $fp and (.reapprovals | length) == 1' "$WB/.agent-work/post-run-report.json" >/dev/null \
  || fail "B: 재승인 DONE 뒤 보고서의 source_fingerprint 가 새 승인 지문이 아니거나 reapprovals 길이가 1 이 아님"
rc="$(run_raw b-fin2 --feature fb --finalize)"
[ "$rc" = 0 ] || { cat "$TMP/b-fin2.log"; fail "B: 재승인 뒤 --finalize exit 0 기대, 실제 $rc"; }
grep -q 'post-done edit' "$SRC/src/a.txt" || fail "B: finalize 뒤 원본에 재승인된 변경이 없음"
git -C "$SRC" checkout -q -- src/a.txt
pass "B: 범위 안 변경 → 옵션 없는 재실행 안내, finalize 거부 문구의 인자 그대로 재승인(리뷰어 1회) → DONE·지문 갱신·기록·patch → finalize 성공"

# ===== 사례 C: 범위 안 + 범위 밖 변경 → 범위 밖 경고 후 진행 =====
done_feature fc
WC="$(wt fc)"
echo "post-done edit" >> "$WC/src/a.txt"
echo "outside edit" >> "$WC/src/other.txt"
rc="$(run_raw c-reapprove --feature fc --reapprove)"
[ "$rc" = 0 ] || { tail -40 "$TMP/c-reapprove.log"; fail "C: 재승인 exit 0 기대, 실제 $rc"; }
grep '\[WARN\]' "$TMP/c-reapprove.log" | grep -q 'src/other.txt' || { cat "$TMP/c-reapprove.log"; fail "C: 범위 밖 경로 [WARN] 없음"; }
[ "$(role_calls reviewer)" = 1 ] && [ "$(calls)" = 1 ] || fail "C: 리뷰어 1회만 기대, 실제 $(tr '\n' ' ' < "$MOCK_LOG")"
reapprove_ok C fc
[ "$(tail -1 "$WC/src/other.txt")" = "outside edit" ] || fail "C: 범위 밖 파일 내용이 바뀜"
jq -e '.out_of_scope_changes == ["src/other.txt"]' "$WC/.agent-work/reapprovals.jsonl" >/dev/null || fail "C: 기록의 out_of_scope_changes 에 src/other.txt 없음"
pass "C: 범위 밖 변경 → [WARN] 나열 뒤 진행, 리뷰어 1회 → DONE, 범위 밖 파일 그대로, 기록에 out_of_scope_changes"

# ===== 사례 F(입력): 범위 안 변경 + 계약 정본 변경 → 판정 이름과 함께 거부, 상태 불변 =====
echo "another edit" >> "$WC/src/a.txt"
contract_fixture_edit "$WC" '.approach.decisions[0].contract = "post-done contract change"' && contract_accept_in "$WC" fc || fail "F: 픽스처 정본 변경 실패"
cp "$WC/.agent-work/run-state.json" "$TMP/fc-state.before"
cp "$WC/.agent-work/reapprovals.jsonl" "$TMP/fc-reapprovals.before"
rc="$(run_raw f-input --feature fc --reapprove)"
[ "$rc" = 1 ] && [ "$(calls)" = 0 ] || { cat "$TMP/f-input.log"; fail "F: 정본 변경 뒤 --reapprove 는 exit 1·mock 0 기대, 실제 $rc/$(calls)"; }
grep -q '\[FAIL\] 재승인 거부 — .*impl_docs_accepted' "$TMP/f-input.log" || { cat "$TMP/f-input.log"; fail "F: 거부 사유에 판정 이름(impl_docs_accepted)이 없음"; }
cmp -s "$WC/.agent-work/run-state.json" "$TMP/fc-state.before" || fail "F: 거부인데 run-state 가 바뀜(종료 처리 포함)"
cmp -s "$WC/.agent-work/reapprovals.jsonl" "$TMP/fc-reapprovals.before" || fail "F: 거부인데 재승인 기록이 바뀜"
pass "F(입력): 범위 안 변경 + 계약 정본 변경 → exit 1, mock 0, run-state DONE 불변, 사유에 impl_docs_accepted"

# ===== 사례 D(1): FINALIZED 로 정리된 피처 → worktree·브랜치를 다시 만들지 않고 거부 =====
done_feature fd1
rc="$(run_raw d1-fin --feature fd1 --finalize)"
[ "$rc" = 0 ] && [ ! -e "$(wt fd1)" ] || { cat "$TMP/d1-fin.log"; fail "D1: 전제 finalize 실패 (exit $rc)"; }
rc="$(run_raw d1-reapprove --feature fd1 --reapprove)"
[ "$rc" = 1 ] && [ "$(calls)" = 0 ] || { cat "$TMP/d1-reapprove.log"; fail "D1: 정리된 피처의 --reapprove 는 exit 1·mock 0 기대, 실제 $rc"; }
grep -q '재승인 거부 — 피처 worktree 가 없다' "$TMP/d1-reapprove.log" || fail "D1: worktree 없음 사유가 보고되지 않음"
[ ! -e "$(wt fd1)" ] || fail "D1: 거부됐는데 worktree 디렉터리가 다시 생김"
git -C "$SRC" rev-parse --verify -q refs/heads/feature/fd1 >/dev/null && fail "D1: 거부됐는데 feature/fd1 브랜치가 다시 생김"
git -C "$SRC" checkout -q -- src/a.txt
pass "D1: FINALIZED 로 정리된 피처 → exit 1, worktree·브랜치 재생성 없음"

# ===== 사례 D(2)·D(3): 같은 lifecycle 의 finalize 기록 — 반영된 기록만 거부 =====
done_feature fd2
WD="$(wt fd2)"
echo "post-done edit" >> "$WD/src/a.txt"
rec_dir="$SRC/.agent-work/archive/worktree/fd2/20990101-000000"; mkdir -p "$rec_dir"
jq -n --arg c "$(jq -r .created_at "$WD/.agent-work/feature.json")" '{status:"APPLIED_CLEANUP_INCOMPLETE", bootstrap_created_at:$c}' > "$rec_dir/finalize.json"
cp "$WD/.agent-work/run-state.json" "$TMP/fd2-state.before"
[ -f "$WD/.agent-work/usage-summary.json" ] || fail "D2: 전제 usage-summary.json 없음"
touch -t 200001010000 "$WD/.agent-work/usage-summary.json"; touch -t 200001010001 "$TMP/usage-ref"
rc="$(run_raw d2-reapprove --feature fd2 --reapprove)"
[ "$rc" = 1 ] && [ "$(calls)" = 0 ] || { cat "$TMP/d2-reapprove.log"; fail "D2: APPLIED_CLEANUP_INCOMPLETE 기록이면 exit 1·mock 0 기대, 실제 $rc"; }
grep -q '재승인 거부 — .*APPLIED_CLEANUP_INCOMPLETE' "$TMP/d2-reapprove.log" || { cat "$TMP/d2-reapprove.log"; fail "D2: 거부 사유에 기록 status 가 없음"; }
cmp -s "$WD/.agent-work/run-state.json" "$TMP/fd2-state.before" || fail "D2: 거부인데 run-state 가 바뀜(status·history·updated_at)"
[ "$WD/.agent-work/usage-summary.json" -nt "$TMP/usage-ref" ] && fail "D2: 거부인데 usage-summary.json 이 다시 쓰임"
[ ! -e "$WD/.agent-work/reapprovals.jsonl" ] || fail "D2: 거부인데 재승인 기록이 생김"
pass "D2: 같은 lifecycle APPLIED_CLEANUP_INCOMPLETE 기록 → exit 1, mock 0, run-state·usage-summary 불변"
jq '.status="CONFLICT"' "$rec_dir/finalize.json" > "$rec_dir/finalize.json.tmp" && mv "$rec_dir/finalize.json.tmp" "$rec_dir/finalize.json"
rc="$(run_raw d3-reapprove --feature fd2 --reapprove)"
[ "$rc" = 0 ] || { tail -40 "$TMP/d3-reapprove.log"; fail "D3: CONFLICT 기록은 거부하지 않아야 함, 실제 exit $rc"; }
[ "$(role_calls reviewer)" = 1 ] && [ "$(calls)" = 1 ] || fail "D3: 리뷰어 1회만 기대, 실제 $(tr '\n' ' ' < "$MOCK_LOG")"
reapprove_ok D3 fd2
pass "D3: 같은 lifecycle CONFLICT 기록 → 거부 없이 리뷰어 1회 뒤 DONE"

# ===== 사례 E: 재승인 중 REQUEST_CHANGES → 기존 수정자 경로 =====
done_feature fe
echo "post-done edit" >> "$(wt fe)/src/a.txt"
touch "$MOCK_STATE/review-rc"
rc="$(run_raw e-reapprove --feature fe --reapprove)"
[ "$rc" = 0 ] || { tail -40 "$TMP/e-reapprove.log"; fail "E: 재승인 exit 0 기대, 실제 $rc"; }
[ "$(tr '\n' ' ' < "$MOCK_LOG")" = "reviewer fixer reviewer " ] || fail "E: 리뷰어 → 수정자 → 리뷰어 기대, 실제 $(tr '\n' ' ' < "$MOCK_LOG")"
reapprove_ok E fe
pass "E: 재승인 중 REQUEST_CHANGES → 수정자 1회 → 리뷰어 APPROVE → DONE"

# ===== 사례 I: 수정자가 첫 승인 상태로 되돌려 승인 지문이 옛 값과 같아짐 → 보고서 재생성 =====
done_feature fi
WI="$(wt fi)"
fp_first="$(cat "$WI/.agent-work/approved.fingerprint")"
jq -e '.reapprovals == []' "$WI/.agent-work/post-run-report.json" >/dev/null || fail "I: 전제 첫 보고서의 reapprovals 가 [] 가 아님"
cp "$WI/src/a.txt" "$MOCK_STATE/fixer-restore"
echo "post-done edit" >> "$WI/src/a.txt"
touch "$MOCK_STATE/review-rc"
rc="$(run_raw i-reapprove --feature fi --reapprove)"
rm -f "$MOCK_STATE/fixer-restore"
[ "$rc" = 0 ] || { tail -40 "$TMP/i-reapprove.log"; fail "I: 재승인 exit 0 기대, 실제 $rc"; }
[ "$(tr '\n' ' ' < "$MOCK_LOG")" = "reviewer fixer reviewer " ] || fail "I: 리뷰어 → 수정자 → 리뷰어 기대, 실제 $(tr '\n' ' ' < "$MOCK_LOG")"
reapprove_ok I fi
[ "$(cat "$WI/.agent-work/approved.fingerprint")" = "$fp_first" ] || fail "I: 전제 — 수정자가 되돌렸는데 새 승인 지문이 첫 승인 지문과 다름"
jq -e --arg rs "$(shasum -a 256 < "$WI/.agent-work/reapprovals.jsonl" | awk '{print $1}')" '(.reapprovals | length) == 1 and .source_reapprovals == $rs' \
  "$WI/.agent-work/post-run-report.json" >/dev/null \
  || fail "I: 승인 지문이 같아진 재승인 DONE 뒤 보고서가 재사용됨(reapprovals 길이 $(jq '.reapprovals|length' "$WI/.agent-work/post-run-report.json"), source_reapprovals $(jq -r '.source_reapprovals' "$WI/.agent-work/post-run-report.json"))"
pass "I: 수정자가 첫 승인 상태로 되돌려 승인 지문이 같아져도 보고서를 다시 만든다(reapprovals 1건·source_reapprovals = 기록 지문)"

# ===== 사례 G: status ≠ DONE 에서 --reapprove → 효과 없음 경고, 종료 코드 동일 =====
setup_feature fg
touch "$MOCK_STATE/worker-undecided"
rc="$(run_raw g-first --feature fg)"
[ "$rc" = 2 ] && [ "$(state_of fg)" = NEED_USER ] || { tail -30 "$TMP/g-first.log"; fail "G: 전제 워커 UNDECIDED(exit 2) 기대, 실제 $rc/$(state_of fg)"; }
rc_plain="$(run_raw g-plain --feature fg)"
rc_re="$(run_raw g-reapprove --feature fg --reapprove)"
rm -f "$MOCK_STATE/worker-undecided"
[ "$rc_plain" = "$rc_re" ] || { tail -20 "$TMP/g-plain.log" "$TMP/g-reapprove.log"; fail "G: 종료 코드가 옵션 없는 실행($rc_plain)과 다름($rc_re)"; }
grep -q '\[WARN\] --reapprove: run-state 가 DONE 이 아니다(status NEED_USER) — 효과 없음' "$TMP/g-reapprove.log" || { cat "$TMP/g-reapprove.log"; fail "G: '효과 없음' 경고 없음"; }
[ ! -e "$(wt fg)/.agent-work/reapprovals.jsonl" ] || fail "G: DONE 이 아닌데 재승인 기록이 생김"
pass "G: status NEED_USER 에서 --reapprove → '효과 없음' 경고, 종료 코드 $rc_re 로 옵션 없는 실행과 같음"

echo "[SMOKE OK] smoke-reapprove 전 사례 통과 — 임시 저장소: $TMP (필요 없으면 직접 정리)"
