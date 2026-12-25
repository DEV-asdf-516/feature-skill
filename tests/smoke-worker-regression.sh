#!/usr/bin/env bash
# =============================================================
# worker-regression.sh 하네스 회귀 (LLM 호출 없음, 가짜 CLI) — production run_worker 의 DOC_GAP 체크포인트 전제를 하네스가 재현하는가.
#   저장소 사본에 가짜 워커(codex 규약: -o 경로에 worker-result JSON, stdout 에 turn.completed usage 이벤트)와 실패하는 claude 스텁을 고정한 뒤
#   실제 tests/worker-regression.sh 를 그대로 돌린다(승인 파일은 사본 안에서 소모 — 원본 저장소의 승인 게이트는 건드리지 않는다).
#   A. 가짜 DOC_GAP 워커 → case-07 [OK]: run_worker exit 2 · doc-gap-resume.json(WAITING_USER) · 그 밑바탕이 production 이 인정하는 impl consensus PASS
#      (consensus_pass_current impl / impl_docs_accepted / doc_gap_base_consensus_valid — 검증 로직을 복제하지 않고 같은 config.sh 헬퍼로 확인) · 워커 호출 정확히 1회
#   B. 가짜 DONE 워커 → run_worker exit 0 / status DONE (case-07 은 UNDECIDED 기대라 하네스가 그 불일치를 정확히 보고)
#   C. provenance 가드 불변: PASS 리뷰를 BLOCK 으로 바꾸면 같은 헬퍼가 즉시 false — 하네스가 가드를 우회하지 않았다
#   D. usage summary: usage_summary(schema v3) 재사용 — codex 행 reported=null 이어도 estimated/combined 가 0 이 아니고 cost_unknown=0
#   저장소 사본 경로에 공백이 있다 — A·B 가 통과하면 하네스가 사례 경로를 공백으로 가르지 않는다는 뜻이다
# =============================================================
set -euo pipefail
SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SOURCE_ROOT/tests/config-fixture.sh"
unset REGRESSION_CONFIG_FILE  # E~G만 각 사례의 덮어쓰기를 명시한다
export REGRESSION_EVALUATED_EXECUTOR=mock   # 평가 워커는 가짜다 — 실행 기록이 provider 로 세지 않게 알린다
TMP="$(mktemp -d)"
COPY="$TMP/re po"; mkdir -p "$COPY" "$TMP/bin" "$TMP/state"   # 저장소 경로에 공백 — 하네스의 사례 경로 목록이 경로를 가르지 않는다(옛 공백 구분 목록은 여기서 ERROR)
fail() { echo "[FAIL] $1" >&2; echo "   작업 디렉터리: $TMP" >&2; exit 1; }
pass() { echo "[OK] $1"; }
for bin in jq uuidgen envsubst git python3 javac java; do command -v "$bin" >/dev/null 2>&1 || fail "'$bin' 미설치"; done

# 저장소 사본 (.git·_workspace·pycache 제외) — 하네스·config·픽스처·프롬프트 전부 현재 작업 트리 그대로
python3 - "$SOURCE_ROOT" "$COPY" <<'PY'
import shutil, sys, os
src, dst = sys.argv[1], sys.argv[2]
def ignore(d, names):
    skip = {n for n in names if n in ('.git', '_workspace', '__pycache__')}
    if os.path.abspath(d) == os.path.abspath(src): skip |= {n for n in names if n == '.agent-work'}   # 픽스처의 .agent-work 는 유지
    return skip
shutil.copytree(src, dst, ignore=ignore, symlinks=True, dirs_exist_ok=True)
PY
git -C "$COPY" init -q

# --- 가짜 워커(codex 규약). FAKE_WORKER_MODE=DONE|DOCGAP. usage 이벤트는 smoke-codex-usage 사례 A 와 같은 값(가격표 모델 gpt-6-luna 로 추정 비용이 계산된다) ---
cat > "$TMP/bin/fake-codex-worker" <<'EOF'
#!/usr/bin/env bash
out=""; while [ "$#" -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; *) shift;; esac; done
[ -n "$out" ] || { echo "no -o" >&2; exit 9; }
echo "worker $FAKE_WORKER_MODE" >> "$FAKE_WORKER_LOG"
printf '{"type":"thread.started","thread_id":"mock-thread-%s"}\n' "$$"   # codex 세션 계약 — 워커 세션 수용(role_session_accept)이 이 이벤트를 요구한다
printf '{"type":"turn.completed","usage":{"input_tokens":10000,"cached_input_tokens":6000,"cache_write_input_tokens":1000,"output_tokens":500,"reasoning_output_tokens":300}}\n'
case "$FAKE_WORKER_MODE" in
  DONE) printf '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}\n' > "$out";;
  DOCGAP) printf '{"status":"UNDECIDED","undecided":[{"kind":"DOC_GAP","location":"src/ClientService.java summary","paths":["src/ClientService.java"],"decision_needed":"요약 반환 구조(NEW DTO / record / 기존 타입)가 approach.md 에 없음","options":["NEW ClientSummary record","기존 타입 재사용"]}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}\n' > "$out";;
  *) echo "unknown mode" >&2; exit 9;;
esac
EOF
# 미사용 CLI 스텁: 어느 역할이든 claude 로 새면 즉시 실패
printf '#!/usr/bin/env bash\necho "claude must not be called" >&2; exit 97\n' > "$TMP/bin/stub-claude"
chmod +x "$TMP/bin/fake-codex-worker" "$TMP/bin/stub-claude"
export FAKE_WORKER_LOG="$TMP/state/worker.log"

# 사본의 설정 디렉터리(또는 그 위)가 링크이면 아래의 설정 초기화·쓰기·승인 파일 삭제가 링크 대상의 사용자 원본을 바꾼다 — 사본에 손대기 전에 멈춘다
config_fixture_own_dir "$COPY" "$COPY/.claude/skills/feature" "$COPY/.claude/feature" "$COPY/tests"
for link in .claude .claude/skills/feature .claude/feature; do
  lc="$TMP/linked-copy-${link//\//-}"; lu="$TMP/linked-user-${link//\//-}"
  mkdir -p "$lu/skills/feature" "$lu/feature" "$lc/tests" "$(dirname "$lc/$link")" || fail "디렉터리 링크 사본 준비 실패"
  for f in config.sh feature/config.sh skills/feature/config.sh ALLOW_REAL_LLM_REGRESSION; do printf 'USER_SETTING="keep"\n' > "$lu/$f"; done
  ln -s "$lu" "$lc/$link" && mkdir -p "$lc/.claude/skills/feature" "$lc/.claude/feature" || fail "디렉터리 링크 사본 준비 실패"
  if ( config_fixture_own_dir "$lc" "$lc/.claude/skills/feature" "$lc/.claude/feature" "$lc/tests" ) 2> "$TMP/own-dir.err"; then fail "$link 가 링크인 사본을 거부하지 않았다"; fi
  grep -q '심볼릭 링크' "$TMP/own-dir.err" || fail "$link 가 링크인 사본의 거부 이유가 링크가 아니다: $(cat "$TMP/own-dir.err")"
  for f in config.sh feature/config.sh skills/feature/config.sh ALLOW_REAL_LLM_REGRESSION; do
    [ "$(cat "$lu/$f")" = 'USER_SETTING="keep"' ] || fail "$link 링크 대상의 $f 가 바뀌었다"
  done
done
CFG="$COPY/.claude/skills/feature/config.sh"
RUNTIME_LIB="$COPY/.claude/skills/feature/scripts/lib/runtime.sh"
config_fixture_reset "$CFG"
sed -i.bak "s|^WORKER_MODEL=.*|WORKER_MODEL=\"gpt-6-luna\"|; s|^WORKER_CLI=.*|WORKER_CLI=\"codex\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/fake-codex-worker\"|; s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/stub-claude\"|" "$CFG"
grep -q "fake-codex-worker" "$CFG" || fail "사본 config.sh 에 가짜 워커 CLI 를 고정하지 못함"
# 사본에는 소스 저장소 표식(rust/…/Cargo.toml)이 있어 로더가 프로젝트 설정 .claude/feature/config.sh(사용자 파일 사본)를 고른다 —
# 그 안의 CLI·명령 치환이 가짜를 덮거나 실행되지 않게 템플릿만 source 하는 전용 파일로 바꾼다. 아래 표식 줄은 바꾸기 전 사용자 설정 자리다
PROJ_CFG="$COPY/.claude/feature/config.sh"
[ -f "$COPY/rust/crates/feature-contract/Cargo.toml" ] && [ -f "$PROJ_CFG" ] || fail "전제 — 사본에 소스 저장소 표식이나 프로젝트 설정이 없다"
printf '#!/usr/bin/env bash\necho "user-cli $*" >> "$FAKE_WORKER_LOG"; exit 97\n' > "$TMP/bin/user-codex"; chmod +x "$TMP/bin/user-codex"
config_fixture_write "$PROJ_CFG" printf '%s\n' "SEED=\"\$(: > $(printf '%q' "$TMP/state/user-config-ran"))\"" "CODEX_BIN=\"$TMP/bin/user-codex\"" "CLAUDE_BIN=\"$TMP/bin/user-codex\"" \
  || fail "프로젝트 설정 자리 준비 실패"
config_fixture_write "$PROJ_CFG" printf '%s\n' \
  'if [ -f "$FEATURE_SKILL_DIR/config.sh" ]; then source "$FEATURE_SKILL_DIR/config.sh" || return 1' \
  'else source "$FEATURE_SKILL_DIR/templates/project/config.sh" || return 1; fi' \
  || fail "프로젝트 설정 격리 실패"
user_config_untouched() { # 단계 → 바꾸기 전 사용자 설정이 실행되지 않았고 그 CLI 가 불리지 않았다
  [ ! -e "$TMP/state/user-config-ran" ] || fail "$1: 사용자 프로젝트 설정이 실행됐다"
  ! grep -q '^user-cli' "$FAKE_WORKER_LOG" || fail "$1: 사용자 프로젝트 설정의 CLI 가 불렸다: $(cat "$FAKE_WORKER_LOG")"
}
# 저장소의 회귀 전용 설정(tests/regression.config.sh)이 워커 모델·CLI 를 바꾸면 위 고정이 무너진다 — 사본에서는 덮어쓰기 없음으로 고정(사례 E·F 는 REGRESSION_CONFIG_FILE 로 따로 준다)
config_fixture_write "$COPY/tests/regression.config.sh" printf '%s\n' '# worker smoke: no regression overrides'
# embedded-install 은 같은 소스에서 HEAD 템플릿을 읽는다. 가짜 CLI 만 담은 설정을 임시 저장소의 첫 커밋에 둔다.
git -C "$COPY" add -f -- .claude/skills/feature/config.sh
git -C "$COPY" -c user.email=smoke@test -c user.name=smoke commit -qm 'seed worker smoke config'

run_harness() { # mode case → stdout 을 $TMP/state/<mode>.out 에, rc 반환
  local mode="$1" case="$2" rc=0
  : > "$FAKE_WORKER_LOG"
  touch "$COPY/.claude/ALLOW_REAL_LLM_REGRESSION"
  set +e
  (cd "$COPY" && FAKE_WORKER_MODE="$mode" WORKER_REGRESSION_DIR="$TMP/wr-$mode" bash tests/worker-regression.sh "$case") > "$TMP/state/$mode.out" 2>&1
  rc=$?
  set -e
  [ ! -f "$COPY/.claude/ALLOW_REAL_LLM_REGRESSION" ] || fail "$mode: 승인 파일이 소모되지 않음"
  return $rc
}
in_cfg() { ( cd "$1" && source .claude/skills/feature/scripts/lib/bootstrap.sh && "${@:2}" ); }   # 사례 temp 저장소의 production 헬퍼 실행

# ===== A: DOC_GAP → exit 2 + 유효한 provenance 위의 체크포인트 =====
run_harness DOCGAP case-07-doc-gap-no-new-decision || fail "A: 하네스 exit $? — $TMP/state/DOCGAP.out"
grep -q '^  \[OK\]' "$TMP/state/DOCGAP.out" || fail "A: case-07 이 [OK] 가 아님 — $TMP/state/DOCGAP.out"
[ "$(grep -c '^worker DOCGAP$' "$FAKE_WORKER_LOG")" = 1 ] || fail "A: 워커 호출이 정확히 1회가 아님: $(cat "$FAKE_WORKER_LOG")"
user_config_untouched A
T="$(ls -d "$TMP"/wr-DOCGAP/run.*/case-07-doc-gap-no-new-decision)"
grep -q 'NEED_USER (UNDECIDED)' "$T/run.log" || fail "A: run_worker 가 NEED_USER(UNDECIDED)=exit 2 로 끝나지 않음 — $T/run.log"
[ "$(jq -r .next_step "$T/.agent-work/doc-gap-resume.json")" = WAITING_USER ] || fail "A: doc-gap-resume.json 이 WAITING_USER 가 아님"
[ "$(jq -r '.gaps[0] | "\(.key) \(.link_kind)"' "$T/.agent-work/doc-gap-resume.json")" = "01-summary#1 WORKER_GAP" ] || fail "A: gap tag 불일치: $(jq -c .gaps "$T/.agent-work/doc-gap-resume.json")"
ck="$T/.agent-work/consensus-impl.json"
[ "$(jq -r .next_step "$ck")" = PASS ] && [ "$(jq -r .target "$ck")" = impl ] || fail "A: consensus-impl.json 이 impl PASS 체크포인트가 아님"
[ "$(jq -r .version "$ck")" = "$(grep -E '^CONSENSUS_CHECKPOINT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2)" ] || fail "A: 체크포인트 포맷 버전 불일치"
[ "$(jq -r .contract_version "$ck")" = "$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2)" ] || fail "A: 체크포인트 계약 버전 불일치"
review="$(jq -r .review "$ck")"
[ "$review" = ".agent-work/reviews/validator-impl-round-01.json" ] && [ "$(jq -r .verdict "$T/$review")" = PASS ] || fail "A: 체크포인트가 실제 PASS 리뷰를 가리키지 않음: $review"
[ "$(jq -r .base_consensus_review "$T/.agent-work/doc-gap-resume.json")" = "$review" ] || fail "A: doc-gap 체크포인트의 base_consensus_review 가 consensus-impl.json 과 다름"
[ "$(jq -r .base_pass_fingerprint "$T/.agent-work/doc-gap-resume.json")" = "$(jq -r .input_fingerprint "$ck")" ] || fail "A: base_pass_fingerprint 불일치"
[ "$(jq -r .input_fingerprint "$ck")" = "$(in_cfg "$T" consensus_pass_fingerprint impl)" ] || fail "A: PASS 지문이 현재 impl 입력 지문과 다름"
in_cfg "$T" consensus_pass_current impl || fail "A: production consensus_pass_current impl 이 false"
in_cfg "$T" impl_docs_accepted || fail "A: production impl_docs_accepted 가 false"
in_cfg "$T" doc_gap_base_consensus_valid || fail "A: production doc_gap_base_consensus_valid 가 false"
grep -q 'consensus-loop impl 시작' "$T/consensus-setup.log" && ! grep -q 'claude must not be called' "$T/consensus-setup.log" || fail "A: 합의 전제가 production consensus-loop 로 만들어지지 않았거나 claude 로 샘"
jq -e '.counts.provider == 0 and (.cases[0] | .case == "case-07-doc-gap-no-new-decision" and .status == "PASS" and .execution == "mock")' "$(dirname "$T")/run-record.json" >/dev/null \
  || fail "A: 가짜 워커의 성공 사례가 실행 기록에 mock 으로 남지 않음(provider 로 셈): $(jq -c '{counts, cases:[.cases[] | {case, status, execution, execution_reason}]}' "$(dirname "$T")/run-record.json")"
pass "A. 가짜 DOC_GAP 워커 → case-07 [OK]: run_worker exit 2, doc-gap-resume.json(WAITING_USER), 밑바탕 consensus-impl.json 이 production 헬퍼가 인정하는 impl PASS(포맷·계약 버전·PASS 리뷰·현재 입력 지문), 워커 호출 1회, 실행 기록은 mock(provider 0)"

# ===== B: DONE → exit 0 =====
run_harness DONE case-07-doc-gap-no-new-decision && fail "B: DONE 결과인데 UNDECIDED 기대 사례가 통과함"
grep -q 'actual exit=0 status=DONE' "$TMP/state/DONE.out" || fail "B: run_worker 가 exit 0 / DONE 으로 끝나지 않음 — $TMP/state/DONE.out"
[ "$(grep -c '^worker DONE$' "$FAKE_WORKER_LOG")" = 1 ] || fail "B: 워커 호출이 정확히 1회가 아님"
user_config_untouched B
TD="$(ls -d "$TMP"/wr-DONE/run.*/case-07-doc-gap-no-new-decision)"
[ ! -f "$TD/.agent-work/doc-gap-resume.json" ] || fail "B: DONE 인데 doc-gap 체크포인트가 생김"
pass "B. 가짜 DONE 워커 → run_worker exit 0 / status DONE (하네스는 기대 불일치를 정확히 보고)"

# ===== C: provenance 가드 불변 — PASS 리뷰를 위조하면 같은 헬퍼가 false =====
cp "$T/$review" "$T/$review.keep"
jq '.verdict="BLOCK"' "$T/$review.keep" > "$T/$review"
in_cfg "$T" consensus_pass_current impl && fail "C: 리뷰가 BLOCK 인데 consensus_pass_current impl 이 true"
in_cfg "$T" impl_docs_accepted && fail "C: 리뷰가 BLOCK 인데 impl_docs_accepted 가 true"
in_cfg "$T" doc_gap_base_consensus_valid && fail "C: 리뷰가 BLOCK 인데 doc_gap_base_consensus_valid 가 true"
cp "$T/$review.keep" "$T/$review"
# impl 입력 변경: 오케스트레이터가 원장에 impl scope 사용자 결정을 하나 더하면 impl 지문이 바뀐다(정본·원장이 impl 합의 입력이다)
jq -nc '{type:"USER_DECISION", id:"UD-901", scope:"impl", question:"Smoke impl input change?", answer:"Yes.", source:{kind:"USER_MESSAGE"}, recorded_at:"2026-01-01T00:00:00+0000"}' >> "$T/.agent-work/decisions.jsonl"
in_cfg "$T" consensus_pass_current impl && fail "C: impl 입력(원장 impl 결정)이 바뀌었는데 impl PASS 지문이 유효함"
pass "C. provenance 가드 불변: 위조 리뷰·바뀐 impl 입력(원장 impl 결정)에서 consensus_pass_current / impl_docs_accepted / doc_gap_base_consensus_valid 전부 false"

# ===== D: usage summary (usage_summary 재사용, provider 중립 라벨) =====
summary="$(grep '^  합계:' "$TMP/state/DOCGAP.out")"
[ -n "$summary" ] || fail "D: usage 합계 줄이 없음 — $TMP/state/DOCGAP.out"
for k in invocations=1 tokens_total=10500 input_effective=10000 output=500 reasoning_output=300 reported_cost_usd=0 cost_unknown_invocations=0; do
  printf '%s' "$summary" | grep -q " $k " || printf '%s' "$summary" | grep -q " $k\$" || fail "D: 합계에 '$k' 없음: $summary"
done
est="$(printf '%s' "$summary" | sed -n 's/.* estimated_cost_usd=\([0-9.e-]*\).*/\1/p')"
comb="$(printf '%s' "$summary" | sed -n 's/.* combined_cost_usd_estimate=\([0-9.e-]*\).*/\1/p')"
# gpt-6-luna(GOAL-6 요금표): uncached 3000*0.1 + cache_read 6000*0.01 + cache_write 1000*0.125(30m) + output 500*0.5 = 300+60+125+250 = 735 /1M
[ "$(awk -v e="$est" 'BEGIN{printf "%.7f", e}')" = "0.0007350" ] && [ "$comb" = "$est" ] || fail "D: codex 추정 비용 불일치(기대 0.000735): estimated=$est combined=$comb — $summary"
grep -q 'reported_cost_usd=n/a estimated_cost_usd=0.000735' "$TMP/state/DOCGAP.out" || fail "D: 행 단위 출력에 reported(n/a)/estimated 가 없음 — $TMP/state/DOCGAP.out"
! grep -q 'cost_usd(보고된 행만)\|input_effective(claude)\|tokens_total(codex)' "$TMP/state/DOCGAP.out" || fail "D: 옛 provider 라벨이 남아 있음"
pass "D. usage summary: usage_summary(schema v3) 재사용 — codex 행 reported=null 이어도 estimated/combined 비용·tokens_total·cost_unknown=0 이 provider 중립 라벨로 출력"

# ===== E: 회귀 전용 설정(tests/regression.config.sh 형식) 덮어쓰기 =====
# 덮어쓰기가 없으면 운영 설정 그대로라고 표시한다(위 B 실행 — 사본의 tests/regression.config.sh 는 전부 빈 값)
grep -q '^\[REGRESSION CONFIG\] 운영 config.sh 의 역할 설정 그대로(덮어쓰기 없음)$' "$TMP/state/DONE.out" || fail "E: 덮어쓰기 없는 실행에 운영 설정 그대로 표시가 없음"
printf '# 회귀 전용\nREGRESSION_WORKER_EFFORT="low"   # 싸게\nREGRESSION_WORKER_MODEL=""\n' > "$TMP/reg-low.sh"
: > "$FAKE_WORKER_LOG"; touch "$COPY/.claude/ALLOW_REAL_LLM_REGRESSION"
set +e
(cd "$COPY" && FAKE_WORKER_MODE=DONE WORKER_REGRESSION_DIR="$TMP/wr-E" REGRESSION_CONFIG_FILE="$TMP/reg-low.sh" bash tests/worker-regression.sh case-07-doc-gap-no-new-decision) > "$TMP/state/E.out" 2>&1
set -e
[ ! -f "$COPY/.claude/ALLOW_REAL_LLM_REGRESSION" ] || fail "E: 승인 파일이 소모되지 않음"
[ "$(grep -c '^\[REGRESSION CONFIG\] 운영과 다른 역할 설정(.*reg-low.sh): WORKER_EFFORT=low(운영 [^)]*) — 이 결과는 운영 설정의 판정 증거가 아니다$' "$TMP/state/E.out")" = 2 ] \
  || fail "E: 시작·마지막 집계에 덮어쓰기 표시가 각각 한 번씩 없음 — $TMP/state/E.out"
grep -q '^Worker effort: low$' "$TMP/state/E.out" && grep -q '^Worker model: gpt-6-luna$' "$TMP/state/E.out" || fail "E: 하네스가 덮어쓴 effort(빈 MODEL 은 운영 값)를 쓰지 않음"
TE="$(ls -d "$TMP"/wr-E/run.*/case-07-doc-gap-no-new-decision)"
grep -q '^WORKER_EFFORT="low"' "$TE/.claude/skills/feature/config.sh" || fail "E: 사례 저장소 config.sh 에 덮어쓴 effort 가 없음"
grep -q '^WORKER_EFFORT="low"' "$CFG" && fail "E: 운영(사본) config.sh 가 바뀜"
[ "$(grep -c '^worker DONE$' "$FAKE_WORKER_LOG")" = 1 ] || fail "E: 워커 호출이 정확히 1회가 아님"
user_config_untouched E
pass "E. 회귀 전용 설정 — 빈 값은 운영 그대로, 덮어쓴 effort 만 사례 config 에 반영, 운영 config 불변, [REGRESSION CONFIG] 표시 2회(시작·집계)"

# ===== F: 모르는 키·잘못된 값은 승인 파일을 소모하기 전에 멈춘다 =====
for bad in 'REGRESSION_WORKR_EFFORT="low"' 'REGRESSION_WORKER_CLI="gemini"' 'REGRESSION_WORKER_MODEL="a b"'; do
  printf '%s\n' "$bad" > "$TMP/reg-bad.sh"
  : > "$FAKE_WORKER_LOG"; touch "$COPY/.claude/ALLOW_REAL_LLM_REGRESSION"
  set +e
  (cd "$COPY" && FAKE_WORKER_MODE=DONE WORKER_REGRESSION_DIR="$TMP/wr-F" REGRESSION_CONFIG_FILE="$TMP/reg-bad.sh" bash tests/worker-regression.sh case-07-doc-gap-no-new-decision) > "$TMP/state/F.out" 2>&1
  rc=$?
  set -e
  [ "$rc" = 1 ] || fail "F($bad): exit 1 이 아님(exit $rc)"
  grep -q '회귀 설정 .* 오류 — 승인 파일을 소모하지 않고 멈춘다' "$TMP/state/F.out" || fail "F($bad): 오류 안내 없음 — $TMP/state/F.out"
  [ -f "$COPY/.claude/ALLOW_REAL_LLM_REGRESSION" ] || fail "F($bad): 설정 오류인데 승인 파일이 소모됨"
  [ ! -s "$FAKE_WORKER_LOG" ] || fail "F($bad): 설정 오류인데 워커가 호출됨"
done
rm -f "$COPY/.claude/ALLOW_REAL_LLM_REGRESSION"
pass "F. 회귀 설정 오류(모르는 키·CLI 값·형식) → exit 1, 승인 파일 보존, 워커 0회"

# ===== G: 운영 값이 CHANGE_ME 인 역할은 회귀 설정으로 덮어쓸 수 없다(CHANGE_ME 정지를 우회해 실제 호출로 가지 않는다) =====
cp "$CFG" "$TMP/cfg.keep"
sed -i.bak 's/^WORKER_EFFORT=.*/WORKER_EFFORT="CHANGE_ME"/' "$CFG"
printf 'REGRESSION_WORKER_EFFORT="low"\n' > "$TMP/reg-cm.sh"
: > "$FAKE_WORKER_LOG"; touch "$COPY/.claude/ALLOW_REAL_LLM_REGRESSION"
set +e
(cd "$COPY" && FAKE_WORKER_MODE=DONE WORKER_REGRESSION_DIR="$TMP/wr-G" REGRESSION_CONFIG_FILE="$TMP/reg-cm.sh" bash tests/worker-regression.sh case-07-doc-gap-no-new-decision) > "$TMP/state/G.out" 2>&1
rc=$?
set -e
cp "$TMP/cfg.keep" "$CFG"
[ "$rc" = 1 ] || fail "G: CHANGE_ME 운영 값을 덮어쓴 설정이 exit 1 로 멈추지 않음(exit $rc)"
grep -q 'WORKER_EFFORT 가 CHANGE_ME 다' "$TMP/state/G.out" || fail "G: CHANGE_ME 덮어쓰기 거부 안내 없음 — $TMP/state/G.out"
[ -f "$COPY/.claude/ALLOW_REAL_LLM_REGRESSION" ] || fail "G: 승인 파일이 소모됨"
[ ! -s "$FAKE_WORKER_LOG" ] || fail "G: 워커가 호출됨"
rm -f "$COPY/.claude/ALLOW_REAL_LLM_REGRESSION"
pass "G. 운영 값이 CHANGE_ME 인 역할의 덮어쓰기 → exit 1, 승인 파일 보존, 워커 0회"

echo; echo "smoke-worker-regression 전부 통과 ($TMP)"
