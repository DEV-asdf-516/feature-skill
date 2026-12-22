#!/usr/bin/env bash
# =============================================================
# tests/smoke-contract-change.sh — 실행 중 계약 변경의 수용 전 게이트(scripts/contract-change.sh) 회귀. 모델·네트워크 호출 없음(역할 CLI 는 목).
#   G1. 구현 합의 확정·unit 01 완료 뒤 unit 01 closure 의 DEC 수정 초안 → 일반 실행이 수용 전에 CONTRACT_CHANGE_APPROVAL_REQUIRED(모델 0회, 정본·원장·완료 기록·작업 트리 불변)
#       계획: impl 재합의 + unit 01 재실행 + 사슬(뒤 완료 unit)
#   G2. 미리 보기(--contract-impact --json)가 같은 계획 ID 를 내고 반복해도 권위 상태가 그대로다. 계약과 무관한 파일(notes·live.log) 변경은 ID 를 바꾸지 않는다
#   G3. 표기만 다른 canonical no-op 초안 → NO_EFFECT
#   G4. 계획 뒤 작업 트리 변경 → 이전 계획 적용 거부(CONTRACT_CHANGE_PLAN_STALE, 정본 불변)
#   G5. 승인된 계획 적용 → 정본 = 후보, 모델 0회, 기록 보관. 같은 계획 재적용은 효과 없음. CONTRACT_PREFLIGHT_CMD 미설정 IMPL 수용은 SKIPPED(통과로 세지 않음)
#   G6. ledger 뒤에 직접 붙인 USER_DECISION(scope=impl) → 동기화 전에 같은 게이트(ledger 불변)
#   N1. native 요청 PREPARED + 충돌 변경 → 승인 계획에 DISCARD_PREPARED_REQUEST. 적용 → 요청 ABANDONED 보존·pending 치움
#   N2. native 요청 DISPATCHED·RESULT_READY + 변경 → BLOCKED, 적용 거부
#   T1. 적용 도중 중단(요청 보류 뒤 / 정본 수용 뒤) → 다음 실행이 되돌림·마저 적용(중복 효과 없음)
#   D1. 워커 진입 전(합의 전) 초안은 기존 흐름 그대로(게이트 판정 SAFE — 추가 승인 없음)
#   (AC-05 의 적용된 범위 확장 뒤 체크포인트 이동은 tests/smoke-doc-gap-scope-extension.sh S10 이 본다)
#   K1. 사슬: unit 01~03 완료 뒤 unit 01 변경 → 사슬 정지를 효과로만 안내. 적용 뒤 일반 실행도 같은 사유로 워커 호출·원복 없이 멈춘다.
#   G7·L1·L2·PF·AH·AP·A1. 바뀐 계획 파일 거부 · 러너 락·요청 락 경합 · 적용 직전 preflight 실패 · 끊긴 적용 이력·다른 파일을 가리키는 pending 위의 적용 거부(아무것도 바꾸지 않음) · 요청 ABANDONED 직후 중단의 멱등 복구
#   H1. --contract-change-hold 로 차단된 후보 보관 · H1b~g --contract-change-restore(성공·충돌 거부·중단 재실행·보관 종류와 무관한 충돌·보관본 무결성·중단 뒤 일반 실행의 G0 복구)
#   W1·D2. WORKER_PENDING gap 위의 DEC 수정은 SAFE 가 아님 · 거부되는 초안과 함께 온 새 결정도 승인 계획(DEFER 우회 없음)
#   C2. 정상 DOC_GAP 해결(gap 답 + 현재 gap key 에 결속된 최소 DEC) → 기존 재개 그대로(추가 승인·검증자 재호출 없음, 완료 unit·합의 유지)
#   C3. --supersede-doc-gap → 체크포인트를 옮기지 않고 SUPERSEDED 로 닫는다(파일·기록 보존)
# =============================================================
# 공유 상태가 필요한 절은 같은 묶음에서 실행한다: K2는 f1, P22는 P21의 피처를 이어 쓴다.
# J1(discard). 승인된 계약 변경이 폐기한 PREPARED 요청의 unit 은 사슬 복구 계획에 들어가고, 승인된 복구가 그 unit 을 새로 호출한다.
# smoke-shards: lifecycle | gap | safety | recovery | designer | discard
set -u
unset NTFY_TOPIC NTFY_TOKEN FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_LIVE_TEE CLAUDE_PID CLAUDE_CODE_SESSION_ID
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-contract-change-$$"
mkdir -p "$TMP/work" "$TMP/bin" "$TMP/mock"
TMP="$(cd "$TMP" && pwd -P)"; WORK="$TMP/work"
[ -n "${SMOKE_KEEP:-}" ] || trap 'rm -rf "$TMP"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
source "$PROJECT_SRC/tests/case-select.sh"
source "$PROJECT_SRC/tests/contract-fixture.sh"
source "$PROJECT_SRC/tests/config-fixture.sh"
FC_BIN="$SKILL_SRC/bin/feature-contract"
fc() { "$FC_BIN" "$@"; }
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | awk '{print $1}'; }

P="$WORK/p"; mkdir -p "$P/.claude/hooks" "$P/.claude/skills" "$P/src"
cp -R "$SKILL_SRC" "$P/.claude/skills/feature" && config_fixture_reset "$P/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$P/.claude/hooks/" 2>/dev/null || echo "core rules" > "$P/.claude/hooks/core_rules.md"
printf '{"hooks":{}}\n' > "$P/.claude/settings.json"
mkdir -p "$P/.codex/hooks" && printf '#!/bin/sh\nexit 0\n' > "$P/.codex/hooks/worker_guard.sh" && chmod +x "$P/.codex/hooks/worker_guard.sh"
CFG="$P/.claude/skills/feature/config.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s/^TEST_CMD=.*/TEST_CMD=\"true\"/; s/^LINT_CMD=.*/LINT_CMD=\"true\"/; \
  s|^DESIGNER_CLI=.*|DESIGNER_CLI=\"claude\"|; s|^VALIDATOR_CLI=.*|VALIDATOR_CLI=\"codex\"|; s|^WORKER_CLI=.*|WORKER_CLI=\"codex\"|; s|^REVIEWER_CLI=.*|REVIEWER_CLI=\"codex\"|; s|^FIXER_CLI=.*|FIXER_CLI=\"claude\"|" "$CFG" && rm -f "$CFG.bak"
sed -i.bak 's|^BASELINE_CHECK=.*|BASELINE_CHECK="0"|' "$CFG" && rm -f "$CFG.bak"
printf '.agent-work/\n.claude/\n.codex/\n' > "$P/.gitignore"
if [ "${RECOVERY_LATE_FIXTURE:-0}" = 1 ]; then
  printf '%s\n' '/검사 자료.txt' '/검사 보고.txt' >> "$P/.gitignore"
fi
for f in a b c d e; do echo "base $f" > "$P/src/$f.txt"; done
if [ "${RECOVERY_LATE_FIXTURE:-0}" = 1 ]; then
  mkdir -p "$P/tests"
  cat > "$P/tests/recovery-late.sh" <<'RECOVERY_LATE'
#!/usr/bin/env bash
set -eu
grep -qx ready "검사 자료.txt"
printf 'check ran\n' > "검사 보고.txt"
need=1
if grep -Fxq 'worker 05-next' src/e.txt; then need=3; fi
test "$(grep -Fxc 'worker 01-core' src/a.txt)" -ge "$need"
RECOVERY_LATE
  chmod +x "$P/tests/recovery-late.sh"
fi
( cd "$P" && git init -q -b main && git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline ) || fail "저장소 준비 실패"
export MOCK_LOG="$TMP/mock/calls.log" MOCK_STATE="$TMP/mock" MOCK_FC="$FC_BIN"; : > "$MOCK_LOG"
export MOCK_CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$P/.claude/skills/feature/scripts/lib/runtime.sh" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_REVIEW_CONTRACT="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$P/.claude/skills/feature/scripts/lib/runtime.sh" | cut -d= -f2 | cut -d' ' -f1)"
# codex: 검증자 PASS · 워커(범위 첫 파일에 한 줄 — $MOCK_STATE/fail-NN 이 있으면 아무것도 쓰지 않고 실패) · 리뷰어 APPROVE
cat > "$TMP/bin/codex" <<'EOM'
#!/usr/bin/env bash
out=""; schema=""; prompt=""; thread="mock-thread-$$"
case " $* " in *" --help "*) echo "usage: codex exec resume [--json] [--output-schema] [--output-last-message] [--sandbox]"; exit 0;; esac
while [ "$#" -gt 0 ]; do case "$1" in
  -o) out="$2"; shift 2;; --output-schema) schema="$(cat "$2")"; shift 2;; -m|-c|--sandbox) shift 2;; mock-thread-*) thread="$1"; shift;; *) prompt="$1"; shift;;
esac; done
printf '{"type":"thread.started","thread_id":"%s"}\n' "$thread"
case "$schema" in
  *'"blocking_issues"'*) echo validator >> "$MOCK_LOG"
    if [ -f "$MOCK_STATE/block" ]; then mv "$MOCK_STATE/block" "$MOCK_STATE/block.used"
      printf '{"schema_version":%s,"verdict":"BLOCK","blocking_issues":[{"id":"B-01","action":"REVISE_DOC","category":"REQUIREMENT_MISSING","change_relation":"INTRODUCED_BY_FEATURE","evidence_type":"DIRECT_MISMATCH","basis_refs":["contract:REQ-001"],"conflict_refs":["contract:DES-001"],"code_refs":[],"reachable_scenario":"","impact":"x","why_blocks_now":"y","minimum_contract_needed":"z","user_question":"","options":[],"origin":"ROUND_1","previous_issue_id":"","revision_ref":""}]}\n' "$MOCK_CONTRACT" > "$out"
    else printf '{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}\n' "$MOCK_CONTRACT" > "$out"; fi;;
  *'"context_updates"'*)
    unit="$(printf '%s' "$prompt" | sed -n '/^\[UNIT CONTRACT\]$/,/^\[\/UNIT CONTRACT\]$/p' | grep -m1 -oE '^  id: [0-9]+-[a-z0-9-]+' | sed 's/^  id: //')"; n="${unit%%-*}"
    file="$(printf '%s\n' "$prompt" | sed -n 's/^\[UNIT SCOPE\] \({.*}\).*$/\1/p' | head -1 | jq -r '.files[0]')"
    echo "worker $unit" >> "$MOCK_LOG"
    [ ! -f "$MOCK_STATE/fail-$n" ] || exit 9
    if [ "$unit" = 04-wip ] && [ -f "$MOCK_STATE/partial-04" ]; then
      grep -Fxq 'partial work' "$file" || echo 'partial work' >> "$file"
    elif [ "$unit" != 04-wip ] || [ ! -f "$MOCK_STATE/recovery-gap-04" ] || ! grep -Fxq "worker $unit" "$file"; then
      echo "worker $unit" >> "$file"
    fi
    if [ -f "$MOCK_STATE/undecided-$n" ]; then
      mv "$MOCK_STATE/undecided-$n" "$MOCK_STATE/undecided-$n.used"
      printf '{"status":"UNDECIDED","undecided":[{"kind":"DOC_GAP","location":"%s","paths":["%s"],"decision_needed":"Which state?","options":["A","B"]}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}\n' "$file" "$file" > "$out"; exit 0
    fi
    printf '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}\n' > "$out";;
  *'"issues"'*) echo reviewer >> "$MOCK_LOG"; [ ! -f "$MOCK_STATE/review-fail" ] || exit 9; printf '{"schema_version":%s,"verdict":"APPROVE","issues":[]}\n' "$MOCK_REVIEW_CONTRACT" > "$out";;
  *) echo unknown >> "$MOCK_LOG"; exit 1;;
esac
EOM
# claude: 디자이너 — $MOCK_STATE/designer.jq 가 있으면 최신 candidate 에 적용하고 B-01 disposition 을 쓴다. 없으면 실패(exit 9)
cat > "$TMP/bin/claude" <<'EOM'
#!/usr/bin/env bash
echo designer >> "$MOCK_LOG"
[ -f "$MOCK_STATE/designer.jq" ] || exit 9
cand="$(ls -t .agent-work/reviews/designer-candidate-*.toon | head -1)"
"$MOCK_FC" decode "$cand" | jq -f "$MOCK_STATE/designer.jq" > "$MOCK_STATE/cand.json" && "$MOCK_FC" encode "$MOCK_STATE/cand.json" > "$cand"
printf '{"issue_id":"B-01","disposition":"ACCEPT","reason":"fixed"}\n' > "$(dirname "$cand")/$(basename "$cand" .toon | sed 's/designer-candidate-/designer-dispositions-/').jsonl"
printf '{"type":"result","subtype":"success","is_error":false,"result":"ok","session_id":"smoke","usage":{}}\n'
EOM
chmod +x "$TMP/bin/codex" "$TMP/bin/claude"

ID=""; WT=""; AW=""
use() { ID="$1"; WT="$WORK/p-feature-$1"; AW="$WT/.agent-work"; : > "$MOCK_LOG"; }
run() { (cd "$P" && contract_fixture_approved_run "$P/.claude/skills/feature/scripts/feature-run.sh" --feature "$ID" "$@") > "$TMP/run.log" 2>&1; echo $?; }
calls() { paste -sd'|' "$MOCK_LOG"; }
reason() { grep -o '^\[FEATURE-RESULT v1\] exit=[0-9]* status=[A-Z_]* reason=[A-Z_]*' "$TMP/run.log" | tail -1 | sed 's/.*reason=//'; } # 마지막 결과 블록(적용·답 기록 모드는 run-state 를 쓰지 않는다)
put() { fc encode "$1" > "$AW/contract-draft.toon" || fail "초안 encode 실패"; sha < "$AW/feature-contract.json" > "$AW/contract-draft.base"; }
expect() { # 이름 기대-exit 기대-reason [옵션…]
  local name="$1" want="$2" why="$3" rc; shift 3
  rc="$(run "$@")"
  [ "$rc" = "$want" ] && { [ "$why" = - ] || [ "$(reason)" = "$why" ]; } || { tail -25 "$TMP/run.log" >&2; fail "$name: exit $want·$why 기대, 실제 ${rc}·$(reason)"; }
}
# 권위 상태 지문: 정본·state·원장·체크포인트·unit 기록·lock·요청·작업 트리
auth_sum() {
  ( cd "$AW" && for f in feature-contract.json contract-state.json decisions.jsonl consensus-design.json consensus-impl.json implementation-units.lock.json feature-scope.lock.json \
       units/*/done.json units/*/contract/contract.json native-agent/pending.json native-agent/requests/*.json; do [ -f "$f" ] && printf '%s %s\n' "$f" "$(sha < "$f")"; done
    cd "$WT" && git status --porcelain && find src -type f -exec shasum -a 256 {} + | LC_ALL=C sort ) 2>/dev/null
}
plan_json() { (cd "$P" && bash "$P/.claude/skills/feature/scripts/feature-run.sh" --feature "$ID" --contract-impact --json) 2> "$TMP/impact.err"; }
UNITS=("01-core:src/a.txt:tests/a.sh" "02-more:src/b.txt:tests/b.sh" "03-last:src/c.txt:tests/c.sh")
TRUE_TESTS='.units[].targeted_test.argv = ["true"]'

fake_request() { # state
  local tree; tree="$(cd "$WT" && source "$P/.claude/skills/feature/scripts/lib/bootstrap.sh" >/dev/null 2>&1 && snapshot_worktree_tree)"
  jq -n --arg r "$ND/requests/native-smoke.json" --arg st "$1" --arg pre "$tree" \
    '{version:1, request_id:"native-smoke", state:$st, role:"WORKER", backend:"claude_native", slot:"WORKER|unit|02-more", request_path:$r, pre_tree:$pre}' > "$ND/requests/native-smoke.json"
  jq -n --arg r "$ND/requests/native-smoke.json" '{version:1, request_id:"native-smoke", request_path:$r, slot:"WORKER|unit|02-more", role:"WORKER"}' > "$ND/pending.json"
}
GAP_DEC='.approach.decisions += [{id:"DEC-902", implementation_refs:["IMP-002"], mode:"DELEGATED", category:"LOCAL_EXPRESSION", contract:"Use state A.", basis_refs:[], evidence:[], resolved_gap_refs:["02-more#1"]}]'
prep_stopped() { # id — 설계·구현 합의, unit 01 완료, unit 02 워커 실패로 멈춤(피처는 DONE 이 아니다)
  use "$1"
  expect "$1 준비" 3 DESIGN_MISSING
  printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
  contract_fixture_design "$WT" "$1" "${UNITS[@]}" && expect "$1 설계" 3 IMPL_DOCS_MISSING
  contract_fixture_json "$1" IMPL "${UNITS[@]}" | jq "$TRUE_TESTS" > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
  : > "$MOCK_STATE/fail-02"; rc="$(run)"; rm -f "$MOCK_STATE/fail-02"
  [ -f "$AW/units/01-core/done.json" ] || fail "$1 준비: unit 01 미완료"
  ND="$AW/native-agent"; mkdir -p "$ND/requests"
}
stop_for_change() { # 이름 — 일반 실행이 승인 계획(APPROVAL_REQUIRED·UNKNOWN)으로 멈춘다
  local rc; rc="$(run)"
  case "$rc/$(reason)" in 2/CONTRACT_CHANGE_APPROVAL_REQUIRED|2/CONTRACT_CHANGE_UNKNOWN) ;; *) tail -20 "$TMP/run.log" >&2; fail "$1: 승인 계획으로 멈추지 않음 ($rc/$(reason))";; esac
}
latest_plan() { ls -t "$AW"/contract-change/plans/*.json | head -1; }

if smoke_case lifecycle; then
# ===== D1 + 준비: 설계·구현 초안(워커 진입 전 — 기존 흐름), unit 01 완료, unit 02 워커 실패로 멈춤 =====
use f1
expect "준비" 3 DESIGN_MISSING
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
contract_fixture_design "$WT" f1 "${UNITS[@]}" || fail "설계 fixture 실패"
expect "D1 설계 초안" 3 IMPL_DOCS_MISSING
[ "$(calls)" = validator ] || fail "D1: 설계 초안 수용 뒤 호출이 검증자 1회가 아님: $(calls)"
[ ! -d "$AW/contract-change/plans" ] || fail "D1: 워커 진입 전 초안에 변경 계획을 남겼다"
contract_fixture_json f1 IMPL "${UNITS[@]}" | jq "$TRUE_TESTS" > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
: > "$MOCK_LOG"; : > "$MOCK_STATE/fail-02"
rc="$(run)"; [ "$rc" != 0 ] || fail "준비: unit 02 실패가 멈추지 않음"
[ -f "$AW/units/01-core/done.json" ] && [ -f "$AW/implementation-units.lock.json" ] || { tail -20 "$TMP/run.log" >&2; fail "준비: unit 01 완료·lock 이 없음: $(calls)"; }
case "$(calls)" in validator\|worker\ 01-core\|worker\ 02-more*) ;; *) fail "준비: 호출이 다름: $(calls)";; esac
rm -f "$MOCK_STATE/fail-02"
pass "D1: 워커 진입 전 설계·구현 초안은 기존 흐름(추가 승인·계획 없음) — unit 01 완료, unit 02 진행 중으로 멈춤"

# ===== G1. unit 01 closure 의 DEC 수정 → 수용 전 차단 =====
DEC1="$(jq -r '[.approach.decisions[] | select(.implementation_refs | index("IMP-001"))][0].id' "$AW/feature-contract.json")"
[ -n "$DEC1" ] && [ "$DEC1" != null ] || fail "G1: unit 01 의 DEC 를 찾지 못함"
jq --arg d "$DEC1" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " Changed after implementation."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
before="$(auth_sum)"; : > "$MOCK_LOG"
expect "G1 차단" 2 CONTRACT_CHANGE_APPROVAL_REQUIRED
[ ! -s "$MOCK_LOG" ] || fail "G1: 모델 호출이 있었다: $(calls)"
[ "$(auth_sum)" = "$before" ] || fail "G1: 권위 상태가 바뀌었다"
PLAN="$(ls "$AW"/contract-change/plans/*.json)"; PID="$(jq -r .plan_id "$PLAN")"
# 승인 대기 계획: 이 멈춤의 run-state history 항목에 후보 정본 sha 와 함께 실린다. 같은 계획의 멈춤이 이어지면 처음 시각(since)을 잇는다
stop_plan() { jq -c '.history | last | .plan' "$AW/run-state.json"; }
jq -e --arg p "$PID" --arg c "$(jq -r .binding.candidate_canonical_sha256 "$PLAN")" \
  '.history | last | .status == "NEED_USER" and .reason == "CONTRACT_CHANGE_APPROVAL_REQUIRED" and .plan.id == $p and .plan.candidate_canonical_sha256 == $c and .plan.since == .at' \
  "$AW/run-state.json" >/dev/null || fail "G1: 멈춤 항목에 기다리는 계획이 없음: $(stop_plan)"
aw_first="$(stop_plan | jq -r .since)"; sleep 1
expect "G1 반복" 2 CONTRACT_CHANGE_APPROVAL_REQUIRED
jq -e --arg p "$PID" --arg at "$aw_first" '.history | last | .plan.id == $p and .plan.since == $at and .at != $at' "$AW/run-state.json" >/dev/null \
  || fail "G1: 같은 계획의 반복 멈춤이 대기 시작을 잇지 않음: $(stop_plan)"
[ ! -e "$AW/contract-change/awaiting.json" ] || fail "G1: 따로 쓰는 대기 기록이 남았다"
[ ! -s "$MOCK_LOG" ] && [ "$(auth_sum)" = "$before" ] || fail "G1 반복: 모델 호출 또는 권위 상태 변경"
jq -e '.verdict == "APPROVAL_REQUIRED" and (.effects.reconsensus | index("impl")) and (.effects.units_rerun == ["01-core"]) and (.effects.units_kept == [])
       and (.protected | index("WORKER_ENTERED")) and .binding.draft' "$PLAN" >/dev/null || fail "G1: 계획 내용이 다름: $(jq -c '{verdict,effects,protected}' "$PLAN")"
grep -qF -- "--contract-change-apply $PID" "$TMP/run.log" || fail "G1: 적용 명령 안내가 없음"
# 재실행 unit 의 바뀐 필드와 문구만 여부(DEC-011): DEC contract 문구 = 확정 가능 / 테스트 기대(observable_assertion) = 확정 대상 아님
jq -e --arg d "$DEC1" '.effects.units_rerun_fields == [{id:"01-core", changes:[{id:$d, path:"/contract", op:"MODIFY"}], text_only:true}]' "$PLAN" >/dev/null \
  || fail "G1: 계획에 재실행 unit 의 바뀐 필드·문구만 판정이 없음: $(jq -c '.effects.units_rerun_fields' "$PLAN")"
grep -qF "01-core 의 바뀐 필드: $DEC1/contract — 문구만(확정 가능)" "$TMP/run.log" || fail "G1: 계획 요약에 바뀐 필드·문구만 표시가 없음"
TST1="$(jq -r '[.implementation.tests[] | select(.implementation_refs | index("IMP-001"))][0].id' "$AW/feature-contract.json")"
jq --arg d "$DEC1" --arg t "$TST1" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " Changed after implementation."
  | (.implementation.tests[] | select(.id == $t) | .observable_assertion) |= . + " Also logs it."' "$AW/feature-contract.json" > "$TMP/edit-tst.json"; put "$TMP/edit-tst.json"
plan_json | jq -e --arg t "$TST1" '.effects.units_rerun_fields[0] | .id == "01-core" and .text_only == false and any(.changes[]; .id == $t and .path == "/observable_assertion")' >/dev/null \
  || fail "G1: 테스트 기대가 바뀐 unit 이 문구만으로 판정되거나 바뀐 필드가 없음: $(plan_json | jq -c '.effects.units_rerun_fields')"
put "$TMP/edit.json"
pass "G1: 구현 합의 확정·unit 01 완료 뒤 DEC 수정 → 수용 전 CONTRACT_CHANGE_APPROVAL_REQUIRED(impl 재합의·unit 01 재실행 표시, 모델 0회, 권위 상태 불변)"

# ===== G2. 미리 보기의 결정성 =====
j1="$(plan_json)"; j2="$(plan_json)"
[ "$(jq -r .plan_id <<< "$j1")" = "$PID" ] && [ "$(jq -r .plan_id <<< "$j2")" = "$PID" ] || fail "G2: 미리 보기 계획 ID 가 게이트와 다르거나 반복마다 다름: $(jq -r .plan_id <<< "$j1") / $(jq -r .plan_id <<< "$j2") / $PID"
echo "memo" >> "$AW/notes.md"; echo "x" >> "$AW/live.log"
[ "$(plan_json | jq -r .plan_id)" = "$PID" ] || fail "G2: 계약과 무관한 파일 변경이 계획 ID 를 바꿨다"
[ "$(auth_sum)" = "$before" ] && [ ! -s "$MOCK_LOG" ] || fail "G2: 미리 보기가 권위 상태를 바꾸거나 모델을 불렀다"
(cd "$P" && bash "$P/.claude/skills/feature/scripts/feature-run.sh" --feature "$ID" --contract-impact) > "$TMP/impact.txt" 2>&1
grep -qF "판정 APPROVAL_REQUIRED (계획 ID $PID)" "$TMP/impact.txt" || fail "G2: 사람용 미리 보기에 같은 계획이 없음"
pass "G2: --contract-impact(--json)는 같은 계획 ID — 반복·무관 파일 변경에 불변, 권위 상태·모델 0회"

# ===== G3. canonical no-op =====
mv "$AW/contract-draft.toon" "$TMP/held.toon"
fc encode "$AW/feature-contract.json" | sed 's/[[:space:]]*$//' > "$AW/contract-draft.toon"; sha < "$AW/feature-contract.json" > "$AW/contract-draft.base"
[ "$(plan_json | jq -r .verdict)" = NO_EFFECT ] || fail "G3: 같은 정본의 초안이 NO_EFFECT 가 아님: $(plan_json | jq -c '{verdict,effects}')"
mv "$TMP/held.toon" "$AW/contract-draft.toon"; sha < "$AW/feature-contract.json" > "$AW/contract-draft.base"
pass "G3: 같은 canonical 바이트의 초안 → NO_EFFECT"

# ===== G4. 계획 뒤 작업 트리 변경 → 이전 계획 적용 거부 =====
echo "user edit" >> "$WT/src/c.txt"
before2="$(auth_sum)"
expect "G4 노후 계획" 2 CONTRACT_CHANGE_PLAN_STALE --contract-change-apply "$PID"
[ "$(auth_sum)" = "$before2" ] && [ ! -s "$MOCK_LOG" ] || fail "G4: 노후 계획 거부가 상태를 바꾸거나 모델을 불렀다"
(cd "$WT" && git checkout -q -- src/c.txt) || fail "G4: 테스트 파일 복원 실패"
pass "G4: 계획 뒤 작업 트리가 바뀌면 이전 계획을 적용하지 않는다(정본 불변)"

# ===== G5. 승인된 계획 적용 · 중복 적용 =====
cand="$(jq -r .binding.candidate_canonical_sha256 "$PLAN")"
expect "G5 적용" 0 - --contract-change-apply "$PID"
[ "$(sha < "$AW/feature-contract.json")" = "$cand" ] && [ ! -s "$MOCK_LOG" ] && [ -f "$AW/contract-change/applied/$PID/txn.json" ] && [ ! -f "$AW/contract-change/txn.json" ] \
  && [ ! -f "$AW/contract-draft.toon" ] || fail "G5: 적용 결과가 다름(정본 $(sha < "$AW/feature-contract.json") / 후보 $cand / 호출 $(calls))"
grep -q 'CONTRACT_CHANGE_APPLIED' "$TMP/run.log" || fail "G5: 적용 결과 블록이 없음"
# IMPL 계약 수용인데 CONTRACT_PREFLIGHT_CMD 미설정 — preflight 는 SKIPPED 로 이름과 이유를 남기고 통과로 세지 않는다(기록·통과 줄 없음)
[ "$(jq -r .stage "$AW/feature-contract.json")" = IMPL ] \
  && grep -q '\[contract-preflight\] 생략(SKIPPED): CONTRACT_PREFLIGHT_CMD 미설정 — 실행하지 않았다(통과로 집계하지 않음)' "$TMP/run.log" \
  && ! grep -q '\[contract-preflight\] #[0-9]* 통과' "$TMP/run.log" && [ ! -e "$AW/contract-preflight" ] \
  || fail "G5: IMPL 수용의 미설정 preflight 가 SKIPPED(통과 아님)로 남지 않음: $(grep -F '[contract-preflight]' "$TMP/run.log")"
applied="$(auth_sum)"
rc="$(run --contract-change-apply "$PID")"; [ "$rc" = 2 ] && [ "$(auth_sum)" = "$applied" ] && [ ! -s "$MOCK_LOG" ] || fail "G5: 같은 계획 재적용이 거부되지 않음(rc $rc)"
pass "G5: 승인된 계획 적용 — 정본 = 후보, 모델 0회, 기록 보관. 같은 계획 재적용은 효과 없음"

# 적용 뒤 일반 실행: 기존 게이트로 impl 재합의 → unit 01 재실행(뒤 완료 unit 없음) → 나머지 → 리뷰
expect "G5 재개" 0 - ; [ "$(calls)" = 'validator|worker 01-core|worker 02-more|worker 03-last|reviewer' ] || fail "G5: 적용 뒤 재개 호출이 계획과 다름: $(calls)"
pass "G5: 적용 뒤 일반 실행은 계획대로 impl 재합의·unit 01 재실행으로 이어진다"

# ===== G6. ledger 뒤 직접 붙인 결정 =====
use f2
expect "f2 준비" 3 DESIGN_MISSING
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
contract_fixture_design "$WT" f2 "${UNITS[@]}" && expect "f2 설계" 3 IMPL_DOCS_MISSING
contract_fixture_json f2 IMPL "${UNITS[@]}" | jq "$TRUE_TESTS" > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
: > "$MOCK_STATE/fail-02"; rc="$(run)"; rm -f "$MOCK_STATE/fail-02"
[ -f "$AW/units/01-core/done.json" ] || fail "f2 준비: unit 01 미완료"
ledger="$(jq -c .journal "$AW/contract-state.json")"
CONTRACT_FIXTURE_QUESTION="Use cache?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl
before="$(auth_sum)"; : > "$MOCK_LOG"
expect "G6 직접 결정" 2 CONTRACT_CHANGE_UNKNOWN
[ "$(jq -c .journal "$AW/contract-state.json")" = "$ledger" ] && [ "$(auth_sum)" = "$before" ] && [ ! -s "$MOCK_LOG" ] || fail "G6: ledger·권위 상태가 바뀌거나 모델을 불렀다"
jq -e '(.binding.candidate_decisions | length) == 1 and (.effects.reconsensus | index("impl")) and (.binding.draft | not) and (.effects.units_unknown == [{"id":"01-core","status":"IMPACT_REQUIRED"}])' "$(ls -t "$AW"/contract-change/plans/*.json | head -1)" >/dev/null \
  || fail "G6: 계획이 새 결정을 후보로 다루지 않음"
# 이 대기 중의 답 기록(--record-decision)은 run-state 를 쓰지 않으므로 멈춤 항목에 실린 기다리는 계획도 그대로다
g6_state="$(sha < "$AW/run-state.json")"; g6_plan="$(jq -c '.history | last | .plan' "$AW/run-state.json")"
[ "$g6_plan" != null ] || fail "G6: 멈춤 항목에 기다리는 계획이 없음"
printf '%s\n' '{"version":1}' > "$TMP/g6-record.json"
run --record-decision "$TMP/g6-record.json" > /dev/null
[ "$(sha < "$AW/run-state.json")" = "$g6_state" ] && [ ! -e "$AW/contract-change/awaiting.json" ] \
  || fail "G6: --record-decision 이 run-state 의 대기 계획을 바꿨다: $g6_plan → $(jq -c '.history | last | .plan' "$AW/run-state.json")"
pass "G6: ledger 뒤 직접 붙인 USER_DECISION(어느 unit 에도 결속되지 않은 전역 결정) → 동기화 전에 CONTRACT_CHANGE_UNKNOWN(완료 unit 01 의 영향 판정 불가, ledger 불변, 모델 0회)"

# ===== N1. native PREPARED 요청 + 충돌 변경 =====
ND="$AW/native-agent"; mkdir -p "$ND/requests"
fake_request PREPARED
before="$(auth_sum)"; : > "$MOCK_LOG"
expect "N1 차단" 2 -
NPLAN="$(ls -t "$AW"/contract-change/plans/*.json | head -1)"; NPID="$(jq -r .plan_id "$NPLAN")"
jq -e 'any(.actions[]; .action == "DISCARD_PREPARED_REQUEST" and .request_id == "native-smoke") and (.protected | index("ACTIVE_NATIVE_REQUEST"))' "$NPLAN" >/dev/null || fail "N1: 계획에 요청 폐기 조치가 없음"
[ "$(auth_sum)" = "$before" ] && [ "$(jq -r .state "$ND/requests/native-smoke.json")" = PREPARED ] || fail "N1: 게이트가 요청·상태를 바꿨다"
expect "N1 적용" 0 - --contract-change-apply "$NPID"
[ "$(jq -r .state "$ND/requests/native-smoke.json")" = ABANDONED ] && [ ! -f "$ND/pending.json" ] && [ -f "$ND/abandoned/native-smoke.pending.json" ] \
  && [ "$(jq -r .superseded_by_plan "$ND/requests/native-smoke.json")" = "$NPID" ] && [ ! -s "$MOCK_LOG" ] || fail "N1: 요청이 보존·폐기되지 않음"
pass "N1: PREPARED 요청 + 충돌 변경 → 승인 계획에 요청 폐기, 적용 시 ABANDONED 로 보존(요청 파일 그대로)"

# ===== N2. 처리 중인 요청 → BLOCKED =====
for st in DISPATCHED RESULT_READY DISPATCHING; do
  rm -f "$ND/pending.json"; fake_request "$st"
  CONTRACT_FIXTURE_QUESTION="Q $st?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl
  before="$(auth_sum)"; : > "$MOCK_LOG"
  expect "N2 $st" 2 CONTRACT_CHANGE_BLOCKED
  BPLAN="$(ls -t "$AW"/contract-change/plans/*.json | head -1)"
  jq -e 'any(.blocked[]; .code == "NATIVE_REQUEST_ACTIVE")' "$BPLAN" >/dev/null && [ "$(auth_sum)" = "$before" ] && [ ! -s "$MOCK_LOG" ] || fail "N2 $st: 차단·불변이 아님"
  expect "N2 $st 적용 거부" 2 CONTRACT_CHANGE_NOT_APPLICABLE --contract-change-apply "$(jq -r .plan_id "$BPLAN")"
  [ "$(jq -r .state "$ND/requests/native-smoke.json")" = "$st" ] && [ "$(auth_sum)" = "$before" ] || fail "N2 $st: 적용 거부가 상태를 바꿨다"
  # 다음 반복을 위해 붙인 결정을 ledger 로 넘긴다(요청을 치운 상태의 적용)
  rm -f "$ND/pending.json"
  expect "N2 $st 정리" 2 -
  expect "N2 $st 정리 적용" 0 - --contract-change-apply "$(jq -r .plan_id "$(ls -t "$AW"/contract-change/plans/*.json | head -1)")"
done
pass "N2: DISPATCHING·DISPATCHED·RESULT_READY 요청 위의 변경 → CONTRACT_CHANGE_BLOCKED, 적용 거부(요청·상태 불변, 모델 0회)"

# ===== T1. 적용 도중 중단과 복구 =====
fake_request PREPARED
jq '.approach.decisions[0].contract |= . + " T1."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
expect "T1 계획" 2 -
TPID="$(jq -r .plan_id "$(ls -t "$AW"/contract-change/plans/*.json | head -1)")"; base_sha="$(sha < "$AW/feature-contract.json")"
FEATURE_CONTRACT_CHANGE_FAULT=after-hold expect "T1 요청 보류 뒤 중단" 97 - --contract-change-apply "$TPID"
[ -f "$AW/contract-change/txn.json" ] && [ "$(jq -r .state "$ND/requests/native-smoke.json")" = HELD_FOR_CONTRACT_CHANGE ] && [ "$(sha < "$AW/feature-contract.json")" = "$base_sha" ] \
  || fail "T1: 중단 지점 상태가 다름"
: > "$MOCK_LOG"; expect "T1 되돌림" 2 -
[ "$(jq -r .state "$ND/requests/native-smoke.json")" = PREPARED ] && [ ! -f "$AW/contract-change/txn.json" ] && ls "$AW"/contract-change/aborted-"$TPID"-*.json >/dev/null 2>&1 \
  && [ "$(sha < "$AW/feature-contract.json")" = "$base_sha" ] && [ ! -s "$MOCK_LOG" ] || fail "T1: 커밋 전 중단이 되돌려지지 않음"
TPID="$(jq -r .plan_id "$(ls -t "$AW"/contract-change/plans/*.json | head -1)")"
FEATURE_CONTRACT_CHANGE_FAULT=after-commit expect "T1 수용 뒤 중단" 97 - --contract-change-apply "$TPID"
[ -f "$AW/contract-change/txn.json" ] && [ "$(sha < "$AW/feature-contract.json")" != "$base_sha" ] || fail "T1: 수용 뒤 중단 지점 상태가 다름"
lines="$(wc -l < "$AW/decisions.jsonl")"
: > "$MOCK_LOG"; rc="$(run --contract-impact)"
[ -f "$AW/contract-change/txn.json" ] || fail "T1: 미리 보기가 복구를 실행했다(읽기 전용 위반)"
rc="$(run)"
[ ! -f "$AW/contract-change/txn.json" ] && [ -f "$AW/contract-change/applied/$TPID/txn.json" ] && [ "$(jq -r .state "$ND/requests/native-smoke.json")" = ABANDONED ] \
  && [ "$(grep -c '"type":"USER_DECISION"' "$AW/decisions.jsonl")" = "$(head -n "$lines" "$AW/decisions.jsonl" | grep -c '"type":"USER_DECISION"')" ] \
  && [ "$(grep -c "$TPID" "$AW/contract-change/applied.jsonl")" = 1 ] || { tail -20 "$TMP/run.log" >&2; fail "T1: 커밋 뒤 중단이 마저 적용되지 않음(또는 중복 효과)"; }
pass "T1: 적용 중단 — 커밋 전이면 요청·정본을 되돌리고, 커밋 뒤면 남은 단계를 한 번만 마저 한다(모델 0회)"

# ----- K2. DONE 피처의 계약 변경은 차단 -----
use f1
[ "$(jq -r .status "$AW/run-state.json")" = DONE ] || fail "K2 전제: f1 이 DONE 이 아님"
jq '.approach.decisions[0].contract |= . + " After done."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
before="$(auth_sum)"; : > "$MOCK_LOG"
expect "K2 DONE 차단" 2 CONTRACT_CHANGE_BLOCKED
jq -e 'any(.blocked[]; .code == "FEATURE_FINISHED")' "$(latest_plan)" >/dev/null && [ "$(auth_sum)" = "$before" ] && [ ! -s "$MOCK_LOG" ] || fail "K2: DONE 피처의 변경이 차단되지 않음"
expect "K2 적용 거부" 2 CONTRACT_CHANGE_NOT_APPLICABLE --contract-change-apply "$(jq -r .plan_id "$(latest_plan)")"
expect "K2 보관" 0 - --contract-change-hold
: > "$MOCK_LOG"; expect "K2 보관 뒤 일반 실행" 0 -
[ "$(jq -r .status "$AW/run-state.json")" = DONE ] && [ ! -s "$MOCK_LOG" ] || fail "K2: 보관 뒤 일반 실행이 DONE 그대로가 아니거나 모델을 불렀다($(jq -r .status "$AW/run-state.json") / $(calls))"
pass "K2: DONE 피처의 계약 변경 → CONTRACT_CHANGE_BLOCKED(FEATURE_FINISHED), 적용 거부(재개 경로가 없는 변경을 적용하지 않는다)"
smoke_case_done lifecycle; fi

if smoke_case gap; then
# ===== C1·C2·C3. DOC_GAP 체크포인트 =====
use f3
expect "f3 준비" 3 DESIGN_MISSING
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
contract_fixture_design "$WT" f3 "${UNITS[@]}" && expect "f3 설계" 3 IMPL_DOCS_MISSING
contract_fixture_json f3 IMPL "${UNITS[@]}" | jq "$TRUE_TESTS" > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
: > "$MOCK_STATE/undecided-02"; : > "$MOCK_LOG"
expect "f3 gap" 2 UNDECIDED
done_sha="$(sha < "$AW/units/01-core/done.json")"; consensus_sha="$(cat "$AW/consensus-design.json" "$AW/consensus-impl.json" | sha)"
CONTRACT_FIXTURE_QUESTION="Which state?" CONTRACT_FIXTURE_ANSWER=A contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl WORKER_GAP '02-more#1'
jq "$GAP_DEC" "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
: > "$MOCK_LOG"
expect "C2 gap 해결" 0 -
[ "$(calls)" = 'worker 02-more|worker 03-last|reviewer' ] && [ "$(sha < "$AW/units/01-core/done.json")" = "$done_sha" ] \
  && [ "$(cat "$AW/consensus-design.json" "$AW/consensus-impl.json" | sha)" = "$consensus_sha" ] && [ ! -d "$AW/contract-change/plans" ] \
  || { tail -20 "$TMP/run.log" >&2; fail "C2: 정상 gap 해결이 기존 흐름과 다름: $(calls)"; }
pass "C2: 정상 DOC_GAP 해결 — 추가 승인·계획·검증자 재호출 없이 기존 재개(완료 unit 01·합의 유지)"
use f4
expect "f4 준비" 3 DESIGN_MISSING
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
contract_fixture_design "$WT" f4 "${UNITS[@]}" && expect "f4 설계" 3 IMPL_DOCS_MISSING
contract_fixture_json f4 IMPL "${UNITS[@]}" | jq "$TRUE_TESTS" > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
: > "$MOCK_STATE/undecided-02"; expect "f4 gap" 2 UNDECIDED
gap_before="$(jq -c 'del(.updated_at, .next_step)' "$AW/doc-gap-resume.json")"; : > "$MOCK_LOG"
TOKEN="f4:$(jq -r .event_id "$AW/doc-gap-resume.json"):$(sha < "$AW/doc-gap-resume.json")"
(cd "$P" && bash "$P/.claude/skills/feature/scripts/feature-run.sh" --feature "$ID" --contract-impact) > "$TMP/impact.txt" 2>&1
grep -qF -- "--supersede-doc-gap $TOKEN" "$TMP/impact.txt" || fail "C3: 미리 보기에 닫을 체크포인트 대상이 없음"
rc="$(run --supersede-doc-gap "f3:$(jq -r .event_id "$AW/doc-gap-resume.json"):$(sha < "$AW/doc-gap-resume.json")")"
[ "$rc" = 1 ] && [ "$(jq -r .next_step "$AW/doc-gap-resume.json")" = WAITING_USER ] || fail "C3: 다른 피처의 대상으로 체크포인트를 닫았다(rc $rc)"
rc="$(run --supersede-doc-gap "f4:other-event:$(sha < "$AW/doc-gap-resume.json")")"
[ "$rc" = 1 ] && [ "$(jq -r .next_step "$AW/doc-gap-resume.json")" = WAITING_USER ] || fail "C3: 다른 gap 이벤트의 대상으로 체크포인트를 닫았다(rc $rc)"
expect "C3 supersede" 0 - --supersede-doc-gap "$TOKEN"
[ "$(jq -r .next_step "$AW/doc-gap-resume.json")" = SUPERSEDED ] && [ "$(jq -c 'del(.updated_at, .next_step, .superseded_from, .superseded_reason)' "$AW/doc-gap-resume.json")" = "$gap_before" ] \
  && [ ! -s "$MOCK_LOG" ] || fail "C3: supersede 가 체크포인트를 보존하지 않음"
rc="$(run --supersede-doc-gap "$TOKEN")"; [ "$rc" = 1 ] || fail "C3: 이미 닫힌 체크포인트를 다시 닫았다(rc $rc)"
pass "C3: --supersede-doc-gap — 파일을 옮기지 않고 SUPERSEDED 로 닫는다(기록 보존, 모델 0회, 두 번째는 거부)"

# ===== W1·D2. 고정된 gap 체크포인트(WORKER_PENDING) 위의 DEC 수정 · 거부된 초안과 함께 온 새 결정 =====
use f6
expect "f6 준비" 3 DESIGN_MISSING
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
contract_fixture_design "$WT" f6 "${UNITS[@]}" && expect "f6 설계" 3 IMPL_DOCS_MISSING
contract_fixture_json f6 IMPL "${UNITS[@]}" | jq "$TRUE_TESTS" > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
: > "$MOCK_STATE/undecided-02"; expect "f6 gap" 2 UNDECIDED
CONTRACT_FIXTURE_QUESTION="Which state?" CONTRACT_FIXTURE_ANSWER=A contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl WORKER_GAP '02-more#1'
jq "$GAP_DEC" "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
: > "$MOCK_STATE/fail-02"; rc="$(run)"; rm -f "$MOCK_STATE/fail-02"
[ "$(jq -r .next_step "$AW/doc-gap-resume.json")" = WORKER_PENDING ] || { tail -20 "$TMP/run.log" >&2; fail "W1 전제: gap 체크포인트가 WORKER_PENDING 이 아님($(jq -r .next_step "$AW/doc-gap-resume.json"))"; }
jq '(.approach.decisions[] | select(.id == "DEC-902") | .contract) = "Use state B after the fix was fixed."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
before="$(auth_sum)"; : > "$MOCK_LOG"
rc="$(run)"
case "$rc/$(reason)" in 2/CONTRACT_CHANGE_APPROVAL_REQUIRED|2/CONTRACT_CHANGE_UNKNOWN) ;; *) tail -20 "$TMP/run.log" >&2; fail "W1: 지문이 고정된 gap 체크포인트 위 DEC 수정이 승인 없이 지나갔다 ($rc/$(reason))";; esac
[ "$(auth_sum)" = "$before" ] && [ ! -s "$MOCK_LOG" ] || fail "W1: 상태·모델을 건드렸다"
pass "W1: WORKER_PENDING(지문 고정) gap 체크포인트 위의 gap DEC 수정 → SAFE 가 아니라 승인 계획($(reason))"
expect "W1 보관" 0 - --contract-change-hold
ledger_lines="$(jq -r .journal.lines "$AW/contract-state.json")"
CONTRACT_FIXTURE_QUESTION="Cache?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl
jq '.units[0].unexpected_field = 1' "$AW/feature-contract.json" > "$TMP/edit.json"; fc encode "$TMP/edit.json" > "$AW/contract-draft.toon" 2>/dev/null || jq . "$TMP/edit.json" > "$AW/contract-draft.toon"
sha < "$AW/feature-contract.json" > "$AW/contract-draft.base"
: > "$MOCK_LOG"; rc="$(run)"
case "$rc/$(reason)" in 2/CONTRACT_CHANGE_APPROVAL_REQUIRED|2/CONTRACT_CHANGE_UNKNOWN) ;; *) tail -20 "$TMP/run.log" >&2; fail "D2: 거부되는 초안과 함께 온 새 결정이 승인 없이 지나갔다 ($rc/$(reason))";; esac
[ "$(jq -r .journal.lines "$AW/contract-state.json")" = "$ledger_lines" ] && [ ! -s "$MOCK_LOG" ] || fail "D2: 새 결정이 ledger 에 들어갔거나 모델을 불렀다"
jq -e '.binding.draft == false and (.binding.candidate_decisions | length) == 1' "$(ls -t "$AW"/contract-change/plans/*.json | head -1)" >/dev/null || fail "D2: 결정만의 계획이 아님"
pass "D2: 초안이 거부돼도 함께 붙인 새 결정은 승인 계획으로 멈춘다(ledger 불변 — DEFER 우회 없음)"
smoke_case_done gap; fi

if smoke_case safety; then
# ===== K1. 사슬: unit 01~03 완료 뒤(리뷰 전 — 피처는 DONE 이 아니다) unit 01 의 계약 변경 =====
use f5
SAFETY_BASE_UNITS=("${UNITS[@]}")
UNITS+=("04-wip:src/d.txt:tests/d.sh" "05-next:src/e.txt:tests/e.sh")
expect "f5 준비" 3 DESIGN_MISSING
if [ "${RECOVERY_LATE_FIXTURE:-0}" = 1 ]; then
  printf 'ready\n' > "$WT/검사 자료.txt"
fi
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
contract_fixture_design "$WT" f5 "${UNITS[@]}" && expect "f5 설계" 3 IMPL_DOCS_MISSING
contract_fixture_json f5 IMPL "${UNITS[@]}" | jq --arg late "${RECOVERY_LATE_FIXTURE:-0}" '
 .units[0].targeted_test.argv = (if $late == "1" then ["tests/recovery-late.sh"] else ["grep","-qx","worker 01-core","src/a.txt"] end)
 | .units[1].targeted_test.argv = ["grep","-qx","worker 02-more","src/b.txt"]
 | .units[2].targeted_test.argv = ["grep","-qx","worker 03-last","src/c.txt"]
 | .units[3].targeted_test.argv = ["grep","-qx","worker 04-wip","src/d.txt"]
 | .units[4].targeted_test.argv = ["grep","-qx","worker 05-next","src/e.txt"]' > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
: > "$MOCK_STATE/partial-04"; rc="$(run)"; rm -f "$MOCK_STATE/partial-04"
[ "$rc" != 0 ] && [ "$(jq -r .status "$AW/run-state.json")" != DONE ] &&
  grep -Fxq 'partial work' "$WT/src/d.txt" || fail "f5: 04의 기록된 미완료 작업이 남은 채 멈추지 않음(rc $rc)"
for u in 01-core 02-more 03-last; do [ -f "$AW/units/$u/done.json" ] || fail "f5: unit $u 미완료"; done
DEC1="$(jq -r '[.approach.decisions[] | select(.implementation_refs | index("IMP-001"))][0].id' "$AW/feature-contract.json")"
jq --arg d "$DEC1" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " Chain change."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
before="$(auth_sum)"; : > "$MOCK_LOG"
expect "K1 차단" 2 CONTRACT_CHANGE_APPROVAL_REQUIRED
KPLAN="$(ls -t "$AW"/contract-change/plans/*.json | head -1)"
jq -e '.effects.units_rerun == ["01-core"] and .effects.units_chain_after_first_rerun == ["02-more","03-last"]
       and .effects.unit_checkpoint_chain_stop == {reason:"UNIT_CHECKPOINT_CHAIN_STALE", stale_unit:"01-core", chain_units:["02-more","03-last"], automatic_recovery:false}
       and (.actions | length) == 0
       and ([.cost.model_calls[] | select(. == "reviewer")] | length) == 1 and (.cost.model_calls | index("worker-unit:01-core")) != null
       and (.protected | index("WORKER_ENTERED"))' "$KPLAN" >/dev/null \
  || fail "K1: 사슬 계획이 다름: $(jq -c '{effects:(.effects|del(.native_request)), actions, cost}' "$KPLAN")"
[ "$(auth_sum)" = "$before" ] && [ ! -s "$MOCK_LOG" ] || fail "K1: 권위 상태가 바뀌거나 모델을 불렀다"
grep -q '\[재개 주의\].*UNIT_CHECKPOINT_CHAIN_STALE.*계약 변경만 승인.*별도 사슬 복구 계획' "$TMP/run.log" \
  && ! grep -q 'NON_DESTRUCTIVE_RECOVERY' "$TMP/run.log" || fail "K1: 사람용 계획도 사슬 정지와 승인 범위를 보여야 한다"
chain_state() {
  ( cd "$WT" && git status --porcelain && git ls-files --stage && \
    find src .agent-work/units -type f -exec shasum -a 256 {} + | LC_ALL=C sort ) 2>/dev/null
}
chain_before="$(chain_state)"
pass "K1: 사슬 정지는 적용 조치가 아니라 예상 효과(01/02·03)로 표시한다 — 승인 범위는 계약 변경만, 모델 0회·상태 불변"
# The pre-tool hook is not involved. An older/stale flag may not authorize
# a different plan through the official runner either.
printf '%064d\n' 1 > "$P/.claude/ALLOW_CONTRACT_CHANGE"
old_token="$(sha < "$P/.claude/ALLOW_CONTRACT_CHANGE")"
rc=0
(cd "$P" && bash "$P/.claude/skills/feature/scripts/feature-run.sh" --feature "$ID" --runner-approval --contract-change-apply "$(jq -r .plan_id "$KPLAN")") > "$TMP/run.log" 2>&1 || rc=$?
[ "$rc" = 2 ] && grep -q 'reason=CONTRACT_CHANGE_APPROVAL_REQUIRED' "$TMP/run.log" &&
  [ "$(auth_sum)" = "$before" ] && [ "$(chain_state)" = "$chain_before" ] &&
  [ "$(sha < "$P/.claude/ALLOW_CONTRACT_CHANGE")" = "$old_token" ] && [ ! -s "$MOCK_LOG" ] ||
  { tail -12 "$TMP/run.log" >&2; fail "K1 승인 결속: 다른 계획 표식이 정본·작업·원장에 영향을 줌"; }
pass "K1 승인 결속: 이전 승인 표식은 다른 계획을 적용하지 않으며 그대로 보존"

# ===== G7·L1·L2·PF·A1: 적용의 승인 결속·동시성·preflight·중단 =====
ND="$AW/native-agent"; mkdir -p "$ND/requests"; fake_request PREPARED
expect "f5 계획" 2 CONTRACT_CHANGE_APPROVAL_REQUIRED
FPLAN="$(ls -t "$AW"/contract-change/plans/*.json | head -1)"; FPID="$(jq -r .plan_id "$FPLAN")"
jq -e 'any(.actions[]; .action == "DISCARD_PREPARED_REQUEST")' "$FPLAN" >/dev/null || fail "f5: 요청 폐기 조치가 없음"
base_sha="$(sha < "$AW/feature-contract.json")"
cp "$FPLAN" "$TMP/plan.keep"; jq '.actions = [.actions[] | select(.action != "DISCARD_PREPARED_REQUEST")]' "$TMP/plan.keep" > "$FPLAN"
before="$(auth_sum)"
expect "G7 바뀐 계획 파일" 2 CONTRACT_CHANGE_PLAN_STALE --contract-change-apply "$FPID"
[ "$(auth_sum)" = "$before" ] && [ "$(jq -r .state "$ND/requests/native-smoke.json")" = PREPARED ] || fail "G7: 바뀐 계획 파일로 무언가 적용됐다"
cp "$TMP/plan.keep" "$FPLAN"
pass "G7: 보관된 계획 파일의 조치를 바꾸면 같은 ID 라도 적용하지 않는다"
sleep 120 & holder=$!
mkdir "$AW/.runner.lock" && echo "$holder" > "$AW/.runner.lock/pid"
rc="$(run --contract-change-apply "$FPID")"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
rm -rf "$AW/.runner.lock"
[ "$rc" = 1 ] && [ "$(auth_sum)" = "$before" ] && [ ! -f "$AW/contract-change/txn.json" ] || fail "L1: 러너 락을 다른 실행이 쥔 동안 적용이 진행됐다(rc $rc)"
pass "L1: 다른 러너가 같은 트리를 쥔 동안의 적용 → 진입 거부(상태 불변)"
mkdir "$ND/requests/native-smoke.json.lock"
expect "L2 요청 락 경합" 2 CONTRACT_CHANGE_PLAN_STALE --contract-change-apply "$FPID"
rmdir "$ND/requests/native-smoke.json.lock"
[ "$(jq -r .state "$ND/requests/native-smoke.json")" = PREPARED ] && [ "$(sha < "$AW/feature-contract.json")" = "$base_sha" ] && [ ! -f "$AW/contract-change/txn.json" ] \
  || fail "L2: dispatch 훅과 겹친 적용이 요청·정본을 바꿨다"
pass "L2: dispatch 훅이 요청 락을 쥔 동안의 적용 → 요청을 건드리지 않고 거부(정본 불변)"
# 검사 설정은 계획 ID 에 들어간다 — 실패하는 preflight 설정으로 다시 받은 계획을 적용한다(미리 보기·게이트는 preflight 를 실행하지 않는다)
sed -i.bak 's|^CONTRACT_PREFLIGHT_CMD=.*|CONTRACT_PREFLIGHT_CMD="exit 7"|' "$CFG" && rm -f "$CFG.bak"
expect "PF 계획" 2 CONTRACT_CHANGE_APPROVAL_REQUIRED
PFPID="$(jq -r .plan_id "$(ls -t "$AW"/contract-change/plans/*.json | head -1)")"; [ "$PFPID" != "$FPID" ] || fail "PF: 검사 설정이 바뀌었는데 계획 ID 가 같음"
rc="$(run --contract-change-apply "$PFPID")"; why="$(reason)"
sed -i.bak 's|^CONTRACT_PREFLIGHT_CMD=.*|CONTRACT_PREFLIGHT_CMD=""|' "$CFG" && rm -f "$CFG.bak"
case "$rc/$why" in 2/CONTRACT_PREFLIGHT_ERROR|2/CONTRACT_DRAFT_INVALID) ;; *) tail -20 "$TMP/run.log" >&2; fail "PF: 실패하는 preflight 가 적용을 막지 않음 ($rc/$why)";; esac
[ "$(sha < "$AW/feature-contract.json")" = "$base_sha" ] && [ "$(jq -r .state "$ND/requests/native-smoke.json")" = PREPARED ] && [ ! -f "$AW/contract-change/txn.json" ] \
  && [ -f "$AW/contract-draft.toon" ] || fail "PF: preflight 실패 뒤 정본·요청·초안이 그대로가 아님"
pass "PF: 적용 직전 프로젝트 preflight 실패 → 후보 미수용, 보류한 요청을 PREPARED 로 되돌림($why)"
# 적용 전 이력과 폐기할 요청의 고정 경로는 아무것도 바꾸기 전에 확정한다
hist="$AW/contract-change/applied.jsonl"; had=0; [ ! -f "$hist" ] || { had=1; cp "$hist" "$TMP/hist.keep"; }
printf '{"plan_id":"x","canonical_sha256":' >> "$hist"; h0="$(sha < "$hist")"; before="$(auth_sum)"
expect "AH 끊긴 적용 이력" 2 CONTRACT_CHANGE_INTERRUPTED --contract-change-apply "$FPID"
[ "$(auth_sum)" = "$before" ] && [ "$(sha < "$hist")" = "$h0" ] && [ ! -f "$AW/contract-change/txn.json" ] && [ ! -e "$AW/contract-change/txn-input" ] \
  && [ "$(jq -r .state "$ND/requests/native-smoke.json")" = PREPARED ] && [ -f "$AW/contract-draft.toon" ] || fail "AH: 끊긴 적용 이력 위에서 적용이 무언가 바꿨다"
if [ "$had" = 1 ]; then cp "$TMP/hist.keep" "$hist"; else rm -f "$hist"; fi
pass "AH: 적용 이력이 끊긴 줄로 끝나면 적용을 시작하지 않는다(CONTRACT_CHANGE_INTERRUPTED — ledger·정본·요청·초안·이력 불변)"
for how in copy trail; do
  cp "$ND/requests/native-smoke.json" "$ND/requests/native-smoke.json.copy"; cp "$ND/pending.json" "$TMP/pending.keep"
  case "$how" in
    copy) jq --arg p "$ND/requests/native-smoke.json.copy" '.request_path = $p' "$TMP/pending.keep" > "$ND/pending.json";;
    trail) printf 'not json\n' >> "$ND/pending.json";;
  esac
  before="$(auth_sum)"; r0="$(sha < "$ND/requests/native-smoke.json")"
  expect "AP pending $how" 2 CONTRACT_CHANGE_PLAN_STALE --contract-change-apply "$FPID"
  [ "$(auth_sum)" = "$before" ] && [ "$(sha < "$ND/requests/native-smoke.json")" = "$r0" ] && [ "$(sha < "$ND/requests/native-smoke.json.copy")" = "$r0" ] \
    && [ ! -f "$AW/contract-change/txn.json" ] && [ -f "$AW/contract-draft.toon" ] || fail "AP: pending($how)을 따라 요청·사본·상태를 바꿨다"
  cp "$TMP/pending.keep" "$ND/pending.json"; rm -f "$ND/requests/native-smoke.json.copy"
done
pass "AP: pending 이 같은 ID 의 다른 파일을 가리키거나 뒤에 쓰레기가 붙으면 적용을 시작하지 않는다(요청·사본·pending·정본 불변)"
FEATURE_CONTRACT_CHANGE_FAULT=after-abandon-state expect "A1 요청 폐기 도중 중단" 97 - --contract-change-apply "$FPID"
[ "$(jq -r .state "$ND/requests/native-smoke.json")" = ABANDONED ] && [ -f "$ND/pending.json" ] && [ -f "$AW/contract-change/txn.json" ] || fail "A1: 중단 지점 상태가 다름"
rc="$(run --supersede-doc-gap "f5:none:$(printf '0%.0s' $(seq 1 64))")"   # G0 복구만 일어나고(닫을 gap 이 없어) 모드는 거부된다
[ ! -f "$ND/pending.json" ] && [ -f "$ND/abandoned/native-smoke.pending.json" ] && [ ! -f "$AW/contract-change/txn.json" ] \
  && [ "$(grep -c "$FPID" "$AW/contract-change/applied.jsonl")" = 1 ] || fail "A1: ABANDONED 뒤 중단이 멱등으로 마저 끝나지 않음"
pass "A1: 요청을 ABANDONED 로 바꾼 직후 중단 → 다음 실행이 남은 보관만 한 번 마저 한다"
# A1이 완료한 K1 후보 적용은 계약만 바꾼다. 재합의는 기존대로, 워커·리뷰어 전에 사슬에서 멈춘다.
[ "$(chain_state)" = "$chain_before" ] && [ ! -e "$AW/recovery/active.json" ] || fail "K1: 적용이 코드·index·unit 기록을 바꾸거나 복구 마커를 만들었다"
: > "$MOCK_LOG"
expect "K1 적용 뒤 사슬 정지" 2 UNIT_CHECKPOINT_CHAIN_STALE
[ "$(calls)" = validator ] && [ "$(chain_state)" = "$chain_before" ] && [ ! -e "$AW/recovery/active.json" ] \
  && grep -q '자동 원복·자동 replay 없음' "$TMP/run.log" || fail "K1: 적용 뒤 일반 실행이 사슬 정책을 우회하거나 작업 상태를 바꿨다: $(calls)"
: > "$MOCK_LOG"
expect "K1 일반 실행 재시도" 2 UNIT_CHECKPOINT_CHAIN_STALE
[ ! -s "$MOCK_LOG" ] && [ "$(chain_state)" = "$chain_before" ] || fail "K1: 다음 실행이 모델을 호출하거나 작업 상태를 바꿨다"
pass "K1: 승인 적용 후 첫 실행은 재합의만, 다음 실행은 모델 0회. 둘 다 UNIT_CHECKPOINT_CHAIN_STALE, 작업 트리·index·unit 기록 보존"


# ===== H1. 차단된 후보 보관 =====
fake_request DISPATCHED
CONTRACT_FIXTURE_QUESTION="H1?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl
jq '.approach.decisions[0].contract |= . + " H1."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
expect "H1 차단" 2 CONTRACT_CHANGE_BLOCKED
ledger_lines="$(jq -r .journal.lines "$AW/contract-state.json")"; canon="$(sha < "$AW/feature-contract.json")"
expect "H1 보관" 0 - --contract-change-hold
held="$(ls -d "$AW"/contract-change/held/* | tail -1)"
[ ! -f "$AW/contract-draft.toon" ] && [ -f "$held/contract-draft.toon" ] && [ "$(wc -l < "$held/decisions.tail.jsonl" | tr -d ' ')" = 1 ] \
  && [ "$(awk 'END{print NR}' "$AW/decisions.jsonl")" = "$ledger_lines" ] && [ "$(sha < "$AW/feature-contract.json")" = "$canon" ] \
  && [ "$(plan_json | jq -r .verdict)" = NO_CANDIDATE ] && [ "$(jq -r .state "$ND/requests/native-smoke.json")" = DISPATCHED ] \
  || fail "H1: 보관 결과가 다름"
pass "H1: --contract-change-hold → 초안·ledger 뒤 원장 줄을 held/ 로 옮겨 후보가 없어진다(ledger 앞부분·정본·요청 불변)"
# H1b(4차 P2-2·5차 P1-1): 보관 결과가 보인 복원 명령(--contract-change-restore <보관본>)을 다른 디렉터리에서 실행하면 처음과 같은 계획이고, 같은 보관본은 한 번만 복원된다
restore_dir() { grep -o "\-\-contract-change-restore '[^']*'" "$TMP/run.log" | head -1 | sed "s/^--contract-change-restore '//; s/'\$//"; }
held_dir="$(restore_dir)"; [ "$held_dir" = "$(cd "$held" && pwd -P)" ] || fail "H1b: 보관 결과가 보관본 복원 명령을 보이지 않음: $(grep -o '되돌리려면.*' "$TMP/run.log" | head -1)"
H1_PID_BEFORE="$(ls -t "$AW"/contract-change/plans/*.json | head -1 | xargs jq -r .plan_id)"
rc="$(run --contract-change-restore "$held_dir")"   # run 은 메인 저장소($P)에서 실행한다 — 피처 worktree 밖의 디렉터리
[ "$rc" = 0 ] && grep -q "status=CONTRACT_CHANGE_RESTORED" "$TMP/run.log" || { tail -10 "$TMP/run.log" >&2; fail "H1b: 안내된 복원 실행 실패($rc)"; }
[ "$(plan_json | jq -r .plan_id)" = "$H1_PID_BEFORE" ] || fail "H1b: 안내대로 복원했는데 계획이 처음과 다름: $(plan_json | jq -c '{verdict, defer_reason}')"
jsum="$(sha < "$AW/decisions.jsonl")"
expect "H1b 같은 보관본 재복원" 1 - --contract-change-restore "$held_dir"
[ "$(sha < "$AW/decisions.jsonl")" = "$jsum" ] && grep -q '이미 복원한 보관본' "$TMP/run.log" || fail "H1b: 같은 보관본을 다시 복원하자 원장이 바뀌었거나 거부 사유가 다름"
pass "H1b(5차 P1-1): 보관본 복원(--contract-change-restore)을 다른 디렉터리에서 실행하면 처음과 같은 계획 ID, 같은 보관본 재실행은 거부(원장 줄 중복 없음)"
# H1c(5차 P1-1): 보관 뒤 다른 작업(새 결정·새 초안)이 있으면 어떤 파일도 바꾸지 않고 거부한다 — 새 초안·원장·보관본이 모두 남는다
expect "H1c 다시 보관" 0 - --contract-change-hold
held_dir="$(restore_dir)"; ledger_lines="$(jq -r .journal.lines "$AW/contract-state.json")"
h1c_state() { printf '%s|%s|%s|%s|%s\n' "$( [ -f "$AW/contract-draft.toon" ] && sha < "$AW/contract-draft.toon")" "$( [ -f "$AW/contract-draft.base" ] && sha < "$AW/contract-draft.base")" \
  "$(sha < "$AW/decisions.jsonl")" "$(cd "$held_dir" && ls | LC_ALL=C sort | paste -sd, -)" "$(cat "$held_dir"/* | sha)"; }
h1c_refused() { # 이름
  local before; before="$(h1c_state)"
  expect "$1" 1 - --contract-change-restore "$held_dir"
  [ "$(h1c_state)" = "$before" ] && [ ! -f "$held_dir/restored.json" ] || fail "$1: 충돌인데 복원이 파일을 바꿨다"
}
jq '.approach.decisions[0].contract |= . + " H1c-B."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
h1c_refused "H1c 새 초안만"; grep -q '활성 초안' "$TMP/run.log" || fail "H1c: 새 초안 충돌 사유가 없음"
rm -f "$AW/contract-draft.toon" "$AW/contract-draft.base"
CONTRACT_FIXTURE_QUESTION="H1c?" CONTRACT_FIXTURE_ANSWER=other contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl   # 활성 원장 기준 다음 번호 = 보관한 결정과 같은 ID
h1c_refused "H1c 새 결정만"; grep -q '원장.*보관 뒤 바뀌었다' "$TMP/run.log" && grep -q '보관한 결정 ID' "$TMP/run.log" || fail "H1c: 원장 변경·ID 중복 사유가 없음"
put "$TMP/edit.json"
h1c_refused "H1c 새 결정 + 새 초안"
[ "$(awk 'END{print NR}' "$AW/decisions.jsonl")" = "$((ledger_lines + 1))" ] || fail "H1c: 원장 줄 수가 다름"
pass "H1c(5차 P1-1): 보관 뒤 새 초안·새 결정(같은 UD ID)이 있으면 복원 거부 — 새 초안·원장·보관본 모두 그대로"
# H1d: 복원 도중(원장을 덧붙인 직후) 중단 → 재실행이 남은 단계만 마저 하고 결정은 한 번만 붙는다
rm -f "$AW/contract-draft.toon" "$AW/contract-draft.base"; awk -v n="$ledger_lines" 'NR <= n' "$AW/decisions.jsonl" > "$TMP/j" && mv "$TMP/j" "$AW/decisions.jsonl"   # BSD head 는 -n 0 을 거부한다
FEATURE_CONTRACT_CHANGE_FAULT=after-restore-journal expect "H1d 원장 덧붙인 직후 중단" 97 - --contract-change-restore "$held_dir"
[ ! -f "$AW/contract-draft.toon" ] && [ "$(awk 'END{print NR}' "$AW/decisions.jsonl")" = "$((ledger_lines + 1))" ] || fail "H1d: 중단 지점 상태가 다름"
expect "H1d 재실행" 0 - --contract-change-restore "$held_dir"
[ -f "$AW/contract-draft.toon" ] && [ -f "$AW/contract-draft.base" ] && [ "$(awk 'END{print NR}' "$AW/decisions.jsonl")" = "$((ledger_lines + 1))" ] \
  && [ "$(plan_json | jq -r .plan_id)" = "$H1_PID_BEFORE" ] || fail "H1d: 중단 뒤 재실행이 같은 복원으로 끝나지 않음"
expect "H1d 재복원" 1 - --contract-change-restore "$held_dir"
[ "$(awk 'END{print NR}' "$AW/decisions.jsonl")" = "$((ledger_lines + 1))" ] || fail "H1d: 재복원이 결정을 다시 붙였다"
expect "H1d 다시 보관" 0 - --contract-change-hold
pass "H1d(5차 P1-1): 복원 도중 중단 → 재실행이 초안만 마저 옮기고 원장 줄은 한 번(재복원 거부)"
# H1e(7차 P1-1): 보관한 것이 초안뿐이든 결정뿐이든 보관 뒤 생긴 원장 줄·초안·기준 sha 는 복원을 막는다
jq '.approach.decisions[0].contract |= . + " H1e."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
expect "H1e 초안만 보관" 0 - --contract-change-hold
held_dir="$(restore_dir)"; [ -f "$held_dir/contract-draft.toon" ] && [ ! -e "$held_dir/decisions.tail.jsonl" ] || fail "H1e: 초안만 보관되지 않음"
CONTRACT_FIXTURE_QUESTION="H1e?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl
h1c_refused "H1e 초안만 보관 뒤 새 결정"; grep -q '원장.*보관 뒤 바뀌었다' "$TMP/run.log" || fail "H1e: 초안만 보관한 뒤 생긴 원장 줄 충돌 사유가 없음"
awk -v n="$ledger_lines" 'NR <= n' "$AW/decisions.jsonl" > "$TMP/j" && mv "$TMP/j" "$AW/decisions.jsonl"
expect "H1e 초안만 복원" 0 - --contract-change-restore "$held_dir"
[ -f "$AW/contract-draft.toon" ] && [ -f "$AW/contract-draft.base" ] && [ "$(awk 'END{print NR}' "$AW/decisions.jsonl")" = "$ledger_lines" ] || fail "H1e: 충돌 없는 초안만 보관본이 복원되지 않음"
rm -f "$AW/contract-draft.toon" "$AW/contract-draft.base"
CONTRACT_FIXTURE_QUESTION="H1e-2?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl
expect "H1e 결정만 보관" 0 - --contract-change-hold
held_dir="$(restore_dir)"; [ ! -e "$held_dir/contract-draft.toon" ] && [ -s "$held_dir/decisions.tail.jsonl" ] || fail "H1e: 결정만 보관되지 않음"
put "$TMP/edit.json"
h1c_refused "H1e 결정만 보관 뒤 새 초안"; grep -q '활성 초안' "$TMP/run.log" || fail "H1e: 결정만 보관한 뒤 만든 초안 충돌 사유가 없음"
rm -f "$AW/contract-draft.toon"
h1c_refused "H1e 결정만 보관 뒤 기준 sha"; grep -q '활성 기준 sha' "$TMP/run.log" || fail "H1e: 결정만 보관한 뒤 남은 기준 sha 충돌 사유가 없음"
rm -f "$AW/contract-draft.base"
expect "H1e 결정만 복원" 0 - --contract-change-restore "$held_dir"
[ ! -f "$AW/contract-draft.toon" ] && [ "$(awk 'END{print NR}' "$AW/decisions.jsonl")" = "$((ledger_lines + 1))" ] || fail "H1e: 충돌 없는 결정만 보관본이 복원되지 않음"
pass "H1e(7차 P1-1): 초안만·결정만 보관해도 보관 뒤 새 결정·새 초안·기준 sha 가 있으면 복원 거부, 충돌이 없으면 복원"
# H1f(7차 P1-2): 보관본의 원장 줄·초안·기준 sha 가 보관 기록과 다르면(삭제·변조) 아무것도 바꾸지 않고 거부한다(restored.json 없음)
put "$TMP/edit.json"; h1f_journal="$(sha < "$AW/decisions.jsonl")"; h1f_draft="$(sha < "$AW/contract-draft.toon")"; h1f_base="$(sha < "$AW/contract-draft.base")"
expect "H1f 보관" 0 - --contract-change-hold
held_dir="$(restore_dir)"
h1f_refused() { # 이름 보관본-파일 사유-패턴 — 변조 전 파일은 $TMP/h1f.orig 에 있다
  h1c_refused "$1"; grep -q "$3" "$TMP/run.log" || fail "$1: 보관본 무결성 사유가 없음: $(grep -o '복원하지 않았다.*' "$TMP/run.log" | head -1)"
  mv "$TMP/h1f.orig" "$held_dir/$2"
}
cp -p "$held_dir/decisions.tail.jsonl" "$TMP/h1f.orig"; rm -f "$held_dir/decisions.tail.jsonl"; h1f_refused "H1f 원장 줄 삭제" decisions.tail.jsonl '보관한 원장 줄'
cp -p "$held_dir/decisions.tail.jsonl" "$TMP/h1f.orig"; jq -c '. + {tampered:true}' "$TMP/h1f.orig" > "$held_dir/decisions.tail.jsonl"; h1f_refused "H1f 결정 변조" decisions.tail.jsonl '보관한 원장 줄'
cp -p "$held_dir/contract-draft.toon" "$TMP/h1f.orig"; printf ' ' >> "$held_dir/contract-draft.toon"; h1f_refused "H1f 초안 변조" contract-draft.toon '보관한 초안.*다르다'
cp -p "$held_dir/contract-draft.base" "$TMP/h1f.orig"; printf '%064d\n' 0 > "$held_dir/contract-draft.base"; h1f_refused "H1f 기준 sha 변조" contract-draft.base '보관한 기준 sha'
cp -p "$held_dir/contract-draft.base" "$TMP/h1f.orig"; rm -f "$held_dir/contract-draft.base"; h1f_refused "H1f 기준 sha 삭제" contract-draft.base '보관한 기준 sha'
expect "H1f 복원" 0 - --contract-change-restore "$held_dir"
[ "$(sha < "$AW/decisions.jsonl")" = "$h1f_journal" ] && [ "$(sha < "$AW/contract-draft.toon")" = "$h1f_draft" ] && [ "$(sha < "$AW/contract-draft.base")" = "$h1f_base" ] \
  || fail "H1f: 되돌린 보관본의 복원 결과가 보관 전과 다름"
expect "H1f 다시 보관" 0 - --contract-change-hold
pass "H1f(7차 P1-2): 보관본의 원장 줄 삭제·결정 변조·초안 변조·기준 sha 변조·삭제는 복원 거부(파일 불변), 원래대로면 보관 전 그대로 복원"
# H1g(8차 P1-2): 복원이 원장을 덧붙인 직후 중단 → 복원 명령이 아닌 일반 실행의 G0 가 복원 기록대로 마저 끝낸 뒤 계획한다(초안 없는 결정 후보를 보지 않는다)
held_dir="$(restore_dir)"
FEATURE_CONTRACT_CHANGE_FAULT=after-restore-journal expect "H1g 원장 덧붙인 직후 중단" 97 - --contract-change-restore "$held_dir"
[ ! -f "$AW/contract-draft.toon" ] && [ "$(sha < "$AW/decisions.jsonl")" = "$h1f_journal" ] || fail "H1g: 중단 지점 상태가 다름"
# 9차 P2-1: 미리 보기는 G0 보다 앞이다 — 중단된 복원의 중간 상태를 계획으로 보이지 않고 복구도 하지 않는다(사람용·--json 모두)
h1g_auth="$(auth_sum)"
expect "H1g 미리 보기" 2 - --contract-impact
grep -q 'NEED_USER (CONTRACT_CHANGE_INTERRUPTED)' "$TMP/run.log" && ! grep -q '■■ 변경 계획' "$TMP/run.log" && [ -f "$AW/contract-change/restore.json" ] \
  && [ ! -f "$AW/contract-draft.toon" ] && [ "$(auth_sum)" = "$h1g_auth" ] || { tail -5 "$TMP/run.log" >&2; fail "H1g: 미리 보기가 중단된 복원의 중간 상태로 계획했거나 복구했다"; }
pv="$(plan_json)"; rc=$?
[ "$rc" = 2 ] && [ "$(jq -r .verdict <<< "$pv")" = INTERRUPTED ] && [ "$(jq -r .reason <<< "$pv")" = CONTRACT_CHANGE_INTERRUPTED ] \
  && [ -f "$AW/contract-change/restore.json" ] && [ "$(auth_sum)" = "$h1g_auth" ] || fail "H1g: --json 미리 보기 판정이 INTERRUPTED 가 아님(rc $rc, $pv)"
expect "H1g 일반 실행" 2 CONTRACT_CHANGE_BLOCKED
[ ! -f "$AW/contract-change/restore.json" ] && [ -f "$held_dir/restored.json" ] && [ "$(sha < "$AW/decisions.jsonl")" = "$h1f_journal" ] \
  && [ "$(sha < "$AW/contract-draft.toon")" = "$h1f_draft" ] && [ "$(sha < "$AW/contract-draft.base")" = "$h1f_base" ] \
  || fail "H1g: 일반 실행이 중단된 복원을 마저 끝내지 않고 진행했다"
expect "H1g 다시 보관" 0 - --contract-change-hold
pass "H1g(8차 P1-2·9차 P2-1): 복원 도중 중단 뒤 미리 보기는 계획·복구 없이 CONTRACT_CHANGE_INTERRUPTED, 일반 실행 → G0 가 복원 기록(restore.json)대로 초안·기준 sha 까지 마저 옮긴 뒤 계획(부분 상태 소비 없음)"
rm -f "$ND/pending.json"

# K2 extends the stopped K1 fixture; do not start a new feature or repeat its
# setup. A different plan ID cannot authorize effects, even with a flag file.
if [ "${RECOVERY_TEXT_ONLY_FIXTURE:-0}" = 1 ]; then
  dec2="$(jq -r '[.approach.decisions[] | select(.implementation_refs | index("IMP-002"))][0].id' "$AW/feature-contract.json")"
  jq --arg d "$dec2" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " Wording only."' "$AW/feature-contract.json" > "$TMP/wording.json"
  put "$TMP/wording.json"
  stop_for_change "K2 후속 문구 변경"
  expect "K2 문구 적용" 0 - --contract-change-apply "$(jq -r .plan_id "$(latest_plan)")"
  expect "K2 문구 영향 선택 전" 2 UNIT_CHECKPOINT_CHAIN_STALE
  jq -e 'any(.optional_units[]; .id=="02-more") | select(.)' "$AW/unit-contract-impact.request.json" >/dev/null || fail "K2: 02 문구 무영향 후보 없음"
  jq '{version:2,target_fingerprint,affected_units:[],unaffected_units:["02-more"]}' "$AW/unit-contract-impact.request.json" > "$AW/unit-contract-impact.json"
fi
: > "$MOCK_LOG"
expect "K2 이미 적용된 계약의 복구 계획" 2 UNIT_CHECKPOINT_CHAIN_STALE
kid="$(sed -nE 's/^.*사슬 복구 계획 ([0-9a-f]{64}):.*$/\1/p' "$TMP/run.log" | tail -1)"
[ "${#kid}" -eq 64 ] || fail "K2: 승인할 복구 계획 ID 없음"
pre_k2="$(chain_state)"
printf '%064d\n' 1 > "$P/.claude/ALLOW_CHAIN_RECOVERY"
expect "K2 다른 승인" 2 UNIT_CHECKPOINT_CHAIN_STALE
[ "$(chain_state)" = "$pre_k2" ] && [ ! -s "$MOCK_LOG" ] && [ ! -f "$AW/recovery/active.json" ] \
  || fail "K2: 다른 계획에 승인 효과가 있었다"
printf '%s\n' "$kid" > "$P/.claude/ALLOW_CHAIN_RECOVERY"
FEATURE_CHAIN_RECOVERY_FAULT=after-activate expect "K2 승인 확보 직후 중단" 97 -
[ ! -f "$P/.claude/ALLOW_CHAIN_RECOVERY" ] && [ -f "$AW/recovery/active.json" ] && [ ! -s "$MOCK_LOG" ] &&
  [ "$(chain_state)" = "$pre_k2" ] || fail "K2: 승인 중단 전에 승인 밖 효과가 있었다"
# The just-activated transaction may not use an approval whose saved
# restoration evidence is missing or damaged. The copy is fixture-local.
if [ "${RECOVERY_LATE_FIXTURE:-0}" = 1 ]; then
  jq -e 'any(.ignored_inputs[]; .path=="검사 자료.txt") and all(.ignored_inputs[]; .path!="검사 보고.txt")' \
    "$AW/recovery/approved/$kid/plan.json" >/dev/null || fail "K2: 실제 입력과 생성 보고서 구분 실패"
  printf 'drift\n' > "$WT/검사 자료.txt"
  expect "K2 승인한 ignored 입력 변경" 2 UNIT_CHECKPOINT_CHAIN_STALE
  [ ! -s "$MOCK_LOG" ] || fail "K2: ignored 입력이 바뀐 뒤 워커를 실행했다"
  printf 'ready\n' > "$WT/검사 자료.txt"
fi
saved="$AW/recovery/approved/$kid/unit-evidence.tar"
cp -p "$saved" "$TMP/unit-evidence.k2" || fail "K2: 보존본 사본을 만들지 못함"
printf 'corrupt' >> "$saved"
expect "K2 승인 뒤 보존 증거 손상" 2 UNIT_CHECKPOINT_CHAIN_STALE
[ "$(chain_state)" = "$pre_k2" ] && [ ! -s "$MOCK_LOG" ] || fail "K2: 손상된 보존본 위에서 코드/워커 진행"
cp -p "$TMP/unit-evidence.k2" "$saved" || fail "K2: 보존본 사본을 되돌리지 못함"
cp "$WT/src/c.txt" "$TMP/c.before"
printf '%s\n' 'outside edit after approval' >> "$WT/src/c.txt"
expect "K2 승인 뒤 외부 소스 변경" 2 UNIT_CHECKPOINT_CHAIN_STALE
[ ! -s "$MOCK_LOG" ] && grep -Fq 'outside edit after approval' "$WT/src/c.txt" ||
  fail "K2: 외부 변경을 덮었거나 워커를 실행했다"
cp "$TMP/c.before" "$WT/src/c.txt"
if [ "${RECOVERY_CANCEL_FIXTURE:-0}" = 1 ]; then
  printf '%s\n' "$kid" > "$P/.claude/ALLOW_CHAIN_RECOVERY_CANCEL"
  expect "K2 복구 취소" 2 UNIT_CHECKPOINT_CHAIN_STALE
  expect "K2 취소 뒤 자동 재개 금지" 2 UNIT_CHECKPOINT_CHAIN_STALE
  [ ! -s "$MOCK_LOG" ] && [ "$(chain_state)" = "$pre_k2" ] || fail "K2 취소가 코드를 덮거나 워커를 부름"
  resume_token="$(plan_json | jq -er 'select(.chain_recovery.status == "CANCELLED") | .chain_recovery.resume_approval_id | select(test("^[0-9a-f]{64}$"))')" ||
    fail "K2 취소 상태에 새 승인 ID가 없음"
  [ "$resume_token" != "$kid" ] || fail "K2 기존 승인 재사용"
  printf '%s\n' "$resume_token" > "$P/.claude/ALLOW_CHAIN_RECOVERY"
fi
if [ "${RECOVERY_WORKER_CRASH_FIXTURE:-0}" = 1 ]; then
  FEATURE_CHAIN_RECOVERY_FAULT=after-worker-accept expect "K2 복구 워커 수용 직후 중단" 97 -
  [ "$(calls)" = 'worker 01-core' ] && [ ! -f "$AW/units/01-core/done.json" ] &&
    [ -f "$AW/recovery/approved/$kid/results/01-core/accepted-worker" ] ||
    fail "K2: 워커 수용만 남아 있어야 함: $(calls)"
fi
k2_calls='worker 01-core|worker 04-wip|worker 05-next|reviewer'
if [ "${RECOVERY_GAP_FIXTURE:-0}" = 1 ]; then
  : > "$MOCK_STATE/recovery-gap-04"; : > "$MOCK_STATE/undecided-04"
  expect "K2 복구 중 DOC_GAP" 2 UNDECIDED
  [ "$(calls)" = 'worker 01-core|worker 04-wip' ] || fail "K2 gap 전 호출 횟수 불일치: $(calls)"
  key="$(jq -er '.gaps[0].key' "$AW/doc-gap-resume.json")"
  (cd "$WT" && source "$P/.claude/skills/feature/scripts/lib/bootstrap.sh" >/dev/null 2>&1 && decision_record_template DOC_GAP) |
    jq -e '.answers[].answer = "A"' > "$TMP/recovery-answer.json" || fail "K2 DOC_GAP 입력 템플릿 없음"
  if [ "${RECOVERY_SCOPE_FIXTURE:-0}" = 1 ]; then
    jq -n --arg key "$key" --arg impl "$(jq -r .gap_impl_fingerprint "$AW/doc-gap-resume.json")" \
      '{version:2,gap_tag:$key,gap_impl_fingerprint:$impl,unit_files:{"04-wip":["src/d-extra.txt"]}}' > "$AW/doc-gap-scope-extension.json"
    jq '.answers[].scope_extension = [{unit:"04-wip",paths:["src/d-extra.txt"]}]' "$TMP/recovery-answer.json" > "$TMP/recovery-scope-answer.json"
    mv "$TMP/recovery-scope-answer.json" "$TMP/recovery-answer.json"
  fi
  expect "K2 공식 사용자 답 기록" 0 - --record-decision "$TMP/recovery-answer.json"
  expect "K2 답과 같은 결정은 재질문하지 않음" 2 UNDECIDED
  [ "$(calls)" = 'worker 01-core|worker 04-wip' ] || fail "K2 답을 기록하며 모델을 호출함"
  jq --arg key "$key" '.approach.decisions += [{id:"DEC-903", implementation_refs:["IMP-004"], mode:"DELEGATED", category:"LOCAL_EXPRESSION", contract:"Use state A.", basis_refs:[], evidence:[], resolved_gap_refs:[$key]}]' "$AW/feature-contract.json" > "$TMP/recovery-gap-edit.json"
  put "$TMP/recovery-gap-edit.json"
  k2_calls='worker 01-core|worker 04-wip|worker 04-wip|worker 05-next|reviewer'
fi
k2_count=2
if [ "${RECOVERY_LATE_FIXTURE:-0}" = 1 ]; then
  k2_calls="${k2_calls%|reviewer}|worker 01-core|reviewer"
  k2_count=3
fi
rc="$(run)"
[ "$rc" = 0 ] && [ "$(jq -r .status "$AW/run-state.json")" = DONE ] \
  || { tail -45 "$TMP/run.log" >&2; fail "K2: 승인된 복구가 DONE으로 이어지지 않음 ($rc)"; }
if [ "${RECOVERY_SCOPE_FIXTURE:-0}" = 1 ]; then
  jq -e '.scope_extension.state == "APPLIED"' "$AW/doc-gap-resume.json" >/dev/null &&
    jq -e 'any(.units[]; .id=="04-wip" and (.scope.files|index("src/d-extra.txt")!=null))' "$AW/implementation-units.lock.json" >/dev/null ||
    fail "K2: 별도 승인한 현재 gap 경로가 lock에 결속되지 않았다"
fi
[ "$(calls)" = "$k2_calls" ] || fail "K2: 직접 영향·미완료·신규 유닛 이외의 워커 또는 불필요한 재합의: $(calls)"
# Only real worker completions carry the current recovery generation. The
# unchanged successors continue to use their historic DONE plus revalidation.
for u in 01-core 04-wip 05-next; do
  jq -e --arg g "$kid" '.recovery_id == $g' "$AW/units/$u/done.json" >/dev/null  || fail "K2: worker 완료가 현재 복구 세대에 결속되지 않음 ($u)"
done
[ ! -e "$P/.claude/ALLOW_CHAIN_RECOVERY" ] && [ ! -f "$AW/recovery/active.json" ] && [ -f "$AW/recovery/approved/$kid/finished" ] \
  || fail "K2: 승인 또는 활성 마커 처리 불일치"
if [ "${RECOVERY_TEXT_ONLY_FIXTURE:-0}" = 1 ]; then
  jq -e '(.contract_determinations | last).decision == "unaffected_text_only"' "$AW/units/02-more/done.json" >/dev/null ||
    fail "K2: 02의 기존 008 문구 무영향 결정이 유지되지 않았다"
fi
for item in '02-more:b' '03-last:c'; do
  u="${item%:*}"; f="${item#*:}"
  [ "$(grep -Fxc "worker $u" "$WT/src/$f.txt")" = 1 ] || fail "K2: 기존 코드를 덮거나 중복 작성"
  jq -e '.verdict == "PASS"' "$AW/recovery/approved/$kid/results/$u/revalidate.json" >/dev/null || fail "K2: 후속 재검증 증거 없음"
done
[ "$(grep -Fxc 'worker 01-core' "$WT/src/a.txt")" = "$k2_count" ] || fail "K2: 앞 유닛이 실제로 재실행되거나 기존 코드를 보존하지 않았다"
[ "$(grep -Fxc 'partial work' "$WT/src/d.txt")" = 1 ] &&
  [ "$(grep -Fxc 'worker 04-wip' "$WT/src/d.txt")" = 1 ] &&
  [ "$(grep -Fxc 'worker 05-next' "$WT/src/e.txt")" = 1 ] || fail "K2: 미완료 작업 유실, 중복 또는 다음 유닛 미진입"
if [ "${RECOVERY_LATE_FIXTURE:-0}" = 1 ]; then
  jq -e '.recovery_attempt==2' "$AW/units/01-core/done.json" >/dev/null &&
    [ -f "$AW/recovery/approved/$kid/results/01-core/late-retired/done.json" ] ||
    fail "K2: 마지막 실패를 재실행한 결과/보존본 없음"
  pass "K2: 뒤 unit 적용 후 확정 실패 → 같은 소스에서 01만 다시 실행, 이전 완료 보존"
fi
: > "$MOCK_LOG"
rc="$(run)"
[ "$rc" = 0 ] && [ ! -s "$MOCK_LOG" ] || fail "K2: DONE 재진입에서 복구가 중복됨"
pass "K2: 승인된 01 재실행, 02/03 무워커 재검증, 04 WIP 보존·05 진입, 리뷰·최종 DONE, 중복 실행 없음"
UNITS=("${SAFETY_BASE_UNITS[@]}")
smoke_case_done safety; fi

if smoke_case recovery; then
# ===== 2차 리뷰 재현: 승인 대상과 실제 적용 대상의 일치 · (정본, ledger) 쌍 복구 · DONE · 결속된 답 · 계획 지문 =====
# ----- R1. DOC_GAP 답 대기 중, 현재 gap 과 결속되지 않은 결정 줄 -----
use f7
expect "f7 준비" 3 DESIGN_MISSING
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
contract_fixture_design "$WT" f7 "${UNITS[@]}" && expect "f7 설계" 3 IMPL_DOCS_MISSING
contract_fixture_json f7 IMPL "${UNITS[@]}" | jq "$TRUE_TESTS" > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
: > "$MOCK_STATE/undecided-02"; expect "f7 gap" 2 UNDECIDED
ledger_lines="$(jq -r .journal.lines "$AW/contract-state.json")"
for bad in "WORKER_GAP 03-last#9" "REVIEW_ISSUE 02-more#1"; do
  CONTRACT_FIXTURE_QUESTION="Unrelated?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl ${bad% *} "${bad#* }"
  : > "$MOCK_LOG"; stop_for_change "R1 $bad"
  [ "$(jq -r .journal.lines "$AW/contract-state.json")" = "$ledger_lines" ] && [ ! -s "$MOCK_LOG" ] || fail "R1 $bad: 결속되지 않은 결정이 ledger 에 들어갔거나 모델을 불렀다"
  jq -e '.binding.pending_question_answers == 0' "$(latest_plan)" >/dev/null || fail "R1 $bad: 결속되지 않은 줄을 대기 질문의 답으로 뺐다"
  expect "R1 $bad 보관" 0 - --contract-change-hold
done
pass "R1: gap 답 대기 중이라도 현재 gap key·link kind 와 맞지 않는 결정 줄은 답이 아니다 — 승인 계획으로 멈춤(ledger 불변, 모델 0회)"
# R1b. 같은 대기 중 현재 gap 과 무관한 DEC 수정 초안(완료 unit 01 의 DEC) → 수용 함수의 gap ownership 이 거부한다(정본·완료 기록 불변, 모델 0회)
DEC1="$(jq -r '[.approach.decisions[] | select(.implementation_refs | index("IMP-001"))][0].id' "$AW/feature-contract.json")"
jq --arg d "$DEC1" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " Unrelated to the gap."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
before="$(auth_sum)"; : > "$MOCK_LOG"
expect "R1b 무관한 DEC" 3 CONTRACT_DRAFT_INVALID
jq -e 'any(.diagnostics[]; .rule == "OWNERSHIP_DOC_GAP")' "$AW/contract-draft.rejection.json" >/dev/null || fail "R1b: 거부 사유가 gap ownership(OWNERSHIP_DOC_GAP)이 아님: $(jq -c '[.diagnostics[].rule]' "$AW/contract-draft.rejection.json")"
[ "$(auth_sum)" = "$before" ] && [ ! -s "$MOCK_LOG" ] && [ "$(jq -r .next_step "$AW/doc-gap-resume.json")" = WAITING_USER ] || fail "R1b: 무관한 DEC 수정이 상태를 바꾸거나 모델을 불렀다"
expect "R1b 보관" 0 - --contract-change-hold
pass "R1b: gap 답 대기 중 현재 gap 과 무관한 DEC 수정 초안 → CONTRACT_DRAFT_INVALID(정본·완료 unit·체크포인트 불변, 모델 0회)"

# ----- R2. canonical no-op 초안 + 새 결정 적용이 ledger 갱신 직후 중단 → 커밋으로 복구(되돌리지 않는다) -----
prep_stopped f8
fake_request PREPARED
CONTRACT_FIXTURE_QUESTION="R2?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl
fc encode "$AW/feature-contract.json" > "$AW/contract-draft.toon"; sha < "$AW/feature-contract.json" > "$AW/contract-draft.base"
stop_for_change "R2 계획"
R2PLAN="$(latest_plan)"; R2PID="$(jq -r .plan_id "$R2PLAN")"
jq -e '.binding.draft and .binding.base_canonical_sha256 == .binding.candidate_canonical_sha256 and any(.actions[]; .action == "DISCARD_PREPARED_REQUEST")' "$R2PLAN" >/dev/null \
  || fail "R2 전제: no-op 초안 + 결정 + 요청 폐기 계획이 아님: $(jq -c '{binding:(.binding|del(.inputs)),actions}' "$R2PLAN")"
FEATURE_CONTRACT_CHANGE_FAULT=after-accept expect "R2 ledger 갱신 직후 중단" 97 - --contract-change-apply "$R2PID"
[ "$(jq -r .journal.lines "$AW/contract-state.json")" = "$(awk 'END{print NR}' "$AW/decisions.jsonl")" ] && [ -f "$AW/contract-change/txn.json" ] || fail "R2: 중단 지점 상태가 다름"
: > "$MOCK_STATE/fail-02"; rc="$(run)"; rm -f "$MOCK_STATE/fail-02"
[ -f "$AW/contract-change/applied/$R2PID/txn.json" ] && ! ls "$AW"/contract-change/aborted-"$R2PID"* >/dev/null 2>&1 \
  && [ "$(jq -r .state "$ND/requests/native-smoke.json")" = ABANDONED ] || { tail -20 "$TMP/run.log" >&2; fail "R2: ledger 까지 커밋된 적용을 되돌렸다(요청 $(jq -r .state "$ND/requests/native-smoke.json"))"; }
pass "R2: 정본이 그대로인 적용(no-op 초안 + 새 결정)이 ledger 갱신 뒤 중단 → (정본, ledger) 쌍으로 커밋을 확정하고 마저 끝낸다(요청을 PREPARED 로 되돌리지 않음)"

# ----- R3. 계획 재계산 뒤 초안이 바뀌면 승인한 후보만 수용하거나 거부한다 -----
DEC1="$(jq -r '[.approach.decisions[] | select(.implementation_refs | index("IMP-001"))][0].id' "$AW/feature-contract.json")"
jq --arg d "$DEC1" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " Approved."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
jq --arg d "$DEC1" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " Swapped."' "$AW/feature-contract.json" > "$TMP/alt.json"; fc encode "$TMP/alt.json" > "$TMP/alt.toon"
stop_for_change "R3 계획"
R3PLAN="$(latest_plan)"; R3PID="$(jq -r .plan_id "$R3PLAN")"; base_sha="$(sha < "$AW/feature-contract.json")"
swapped="$(fc decode "$TMP/alt.toon" | sha)"
r3="$(cd "$WT" && ALT="$TMP/alt.toon" PID="$R3PID" FID=f8 S="$P/.claude/skills/feature/scripts" bash -c '
  source "$S/lib/bootstrap.sh" >/dev/null 2>&1
  source "$S/contract-preflight.sh"; source "$S/contract-change.sh"
  CONTRACT_FEATURE_ID="$FID"
  eval "_orig_$(declare -f contract_change_plan)"
  contract_change_plan() { local r=0; _orig_contract_change_plan "$@" || r=$?; cp "$ALT" "$CONTRACT_DRAFT"; return "$r"; }
  type contract_change_apply >/dev/null 2>&1 || { echo harness; exit 0; }
  rc=0; contract_change_apply "$PID" >/dev/null 2>&1 || rc=$?; echo "$rc"' 2>/dev/null)"
[ "$r3" != harness ] && [ -n "$r3" ] || fail "R3: 모듈을 불러오지 못함(하네스)"
now="$(sha < "$AW/feature-contract.json")"
[ "$now" != "$swapped" ] || fail "R3: 승인 뒤 바뀐 초안이 수용됐다"
[ "$r3" != 0 ] || [ "$now" = "$(jq -r .binding.candidate_canonical_sha256 "$R3PLAN")" ] || fail "R3: 성공(0)인데 정본이 승인한 후보가 아니다"
[ "$r3" = 0 ] || [ "$now" = "$base_sha" ] || fail "R3: 거부(rc $r3)인데 정본이 바뀌었다"
pass "R3: 계획 재계산 뒤 초안이 바뀌어도 승인한 후보(sha 결속) 밖의 내용은 수용하지 않는다(rc $r3)"
[ ! -f "$AW/contract-draft.toon" ] || expect "R3 보관" 0 - --contract-change-hold

# ----- R6. 계획 뒤 실제 Git index·프로젝트 preflight 설정 변경 → 이전 계획 노후 -----
echo "untracked" > "$WT/src/new.txt"
jq --arg d "$DEC1" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " R6."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
stop_for_change "R6 계획"; R6PID="$(jq -r .plan_id "$(latest_plan)")"
(cd "$WT" && git add src/new.txt) || fail "R6: git add 실패"
expect "R6 index 변경" 2 CONTRACT_CHANGE_PLAN_STALE --contract-change-apply "$R6PID"
(cd "$WT" && git reset -q -- src/new.txt) || fail "R6: index 복원 실패"
[ "$(plan_json | jq -r .plan_id)" = "$R6PID" ] || fail "R6: index 를 되돌렸는데 계획 ID 가 다름"
sed -i.bak 's|^CONTRACT_PREFLIGHT_CMD=.*|CONTRACT_PREFLIGHT_CMD="true"|' "$CFG" && rm -f "$CFG.bak"
rc="$(run --contract-change-apply "$R6PID")"; why="$(reason)"
sed -i.bak 's|^CONTRACT_PREFLIGHT_CMD=.*|CONTRACT_PREFLIGHT_CMD=""|' "$CFG" && rm -f "$CFG.bak"
[ "$rc/$why" = 2/CONTRACT_CHANGE_PLAN_STALE ] || fail "R6: preflight 설정을 바꿨는데 이전 계획이 적용 대상($rc/$why)"
pass "R6: 계획 뒤 staged 상태(실제 index)·프로젝트 preflight 설정이 바뀌면 이전 계획을 적용하지 않는다"

# ----- T2. 정본 수용 뒤 ledger 갱신 전 중단(후보 정본 · 적용 전 ledger) → 고정한 원장 사본으로 ledger 를 마저 쓴다 -----
CONTRACT_FIXTURE_QUESTION="T2?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl
stop_for_change "T2 계획"; T2PLAN="$(latest_plan)"; T2PID="$(jq -r .plan_id "$T2PLAN")"
ledger_lines="$(jq -r .journal.lines "$AW/contract-state.json")"
jq -e '.binding.draft and .binding.base_canonical_sha256 != .binding.candidate_canonical_sha256 and (.binding.candidate_decisions | length) > 0' "$T2PLAN" >/dev/null || fail "T2 전제: 초안 + 새 결정 계획이 아님"
FEATURE_CONTRACT_CHANGE_FAULT=after-contract-accepted expect "T2 정본 수용 뒤 중단" 97 - --contract-change-apply "$T2PID"
[ "$(sha < "$AW/feature-contract.json")" = "$(jq -r .binding.candidate_canonical_sha256 "$T2PLAN")" ] && [ "$(jq -r .journal.lines "$AW/contract-state.json")" = "$ledger_lines" ] \
  && [ -f "$AW/contract-change/txn.json" ] || fail "T2: 중단 지점 상태가 (후보 정본, 적용 전 ledger)가 아님"
CONTRACT_FIXTURE_QUESTION="T2 late?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl   # 중단 뒤 붙인 줄은 승인 밖이다
: > "$MOCK_STATE/fail-02"; rc="$(run)"; rm -f "$MOCK_STATE/fail-02"
[ -f "$AW/contract-change/applied/$T2PID/txn.json" ] && [ ! -f "$AW/contract-change/txn.json" ] \
  && [ "$(jq -r .journal.lines "$AW/contract-state.json")" = "$(( $(awk 'END{print NR}' "$AW/decisions.jsonl") - 1 ))" ] || { tail -20 "$TMP/run.log" >&2; fail "T2: 정본만 바뀐 중단을 ledger 까지 마저 하지 않았거나 승인 밖의 줄까지 ledger 에 넣었다"; }
case "$(reason)" in CONTRACT_CHANGE_APPROVAL_REQUIRED|CONTRACT_CHANGE_UNKNOWN) ;; *) fail "T2: 승인 밖에 붙인 줄이 다음 게이트에서 후보로 멈추지 않음($(reason))";; esac
pass "T2: 정본 수용 뒤 ledger 갱신 전 중단 → 고정한 원장 사본까지만 ledger 를 마저 쓰고, 중단 뒤 붙인 줄은 새 후보로 남는다"

# ----- D3. 미리 보기와 일반 게이트가 같은 판정(거부되는 초안 + 새 결정 → DEFER 가 아니라 결정만의 계획) -----
expect "D3 정리" 0 - --contract-change-hold   # T2 뒤에 붙인 줄을 거둔다
CONTRACT_FIXTURE_QUESTION="D3?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl
jq '.units[0].unexpected_field = 1' "$AW/feature-contract.json" > "$TMP/edit.json"; fc encode "$TMP/edit.json" > "$AW/contract-draft.toon" 2>/dev/null || jq . "$TMP/edit.json" > "$AW/contract-draft.toon"
sha < "$AW/feature-contract.json" > "$AW/contract-draft.base"
pv="$(plan_json)"; stop_for_change "D3 게이트"
[ "$(jq -r .verdict <<< "$pv")" != DEFER ] && [ "$(jq -r .plan_id <<< "$pv")" = "$(jq -r .plan_id "$(latest_plan)")" ] \
  || fail "D3: 미리 보기($(jq -r .verdict <<< "$pv"))가 게이트 계획과 다름"
pass "D3: 거부되는 초안 + 새 결정 — 미리 보기도 게이트와 같은 결정만의 계획(DEFER 아님)"

# ----- H2. 보관(--contract-change-hold) 도중 중단 → 다음 실행이 같은 보관을 마저 한다 -----
h2_draft="$(sha < "$AW/contract-draft.toon")"; h2_base="$(sha < "$AW/contract-draft.base")"; h2_journal="$(sha < "$AW/decisions.jsonl")"
FEATURE_CONTRACT_CHANGE_FAULT=after-hold-truncate expect "H2 원장 절단 직후 중단" 97 - --contract-change-hold
[ -f "$AW/contract-draft.toon" ] && [ "$(awk 'END{print NR}' "$AW/decisions.jsonl")" = "$(jq -r .journal.lines "$AW/contract-state.json")" ] || fail "H2: 중단 지점 상태가 다름"
held="$AW/contract-change/held/$(basename "$(jq -r .dest "$AW/contract-change/hold.json")")"
FEATURE_CONTRACT_CHANGE_FAULT=after-hold-draft expect "H2 초안 이동 직후 중단" 97 - --contract-change-hold
[ ! -f "$AW/contract-draft.toon" ] && [ -f "$AW/contract-draft.base" ] && [ -f "$AW/contract-change/hold.json" ] || fail "H2: 초안 이동과 기준 파일 이동 사이에서 중단되지 않음"
rc="$(run --contract-change-hold)"
[ ! -f "$AW/contract-draft.toon" ] && [ ! -f "$AW/contract-draft.base" ] && [ -f "$held/contract-draft.toon" ] && [ "$(wc -l < "$held/decisions.tail.jsonl" | tr -d ' ')" = 1 ] \
  && [ ! -f "$AW/contract-change/hold.json" ] || fail "H2: 중단된 보관이 마저 끝나지 않음(rc $rc)"
expect "H2 중단 복구 뒤 복원" 0 - --contract-change-restore "$held"
[ "$(sha < "$AW/contract-draft.toon")" = "$h2_draft" ] && [ "$(sha < "$AW/contract-draft.base")" = "$h2_base" ] \
  && [ "$(sha < "$AW/decisions.jsonl")" = "$h2_journal" ] || fail "H2: 복원한 초안·기준 파일·원장이 보관 전과 다름"
pass "H2: 원장 절단과 초안 이동 직후 각각 중단돼도 보관을 마치고 원래 초안·기준 파일·원장을 복원한다"
# H2b(8차 P1-1): 보관 기록 직후 중단 + 보관본의 원장 줄 사본 유실 → 다음 실행(G0)은 원장을 자르기 전에 사본을 원장에서 다시 떠 대조한다.
#   원장을 자른 뒤 사본이 없어지면 보관을 마저 하지 않고 멈춘다(보관 기록·초안 유지)
h2_ledger="$(jq -r .journal.lines "$AW/contract-state.json")"
h2_held() { printf '%s' "$AW/contract-change/held/$(basename "$(jq -r .dest "$AW/contract-change/hold.json")")"; }
FEATURE_CONTRACT_CHANGE_FAULT=after-hold-record expect "H2b 보관 기록 직후 중단" 97 - --contract-change-hold
held="$(h2_held)"; rm -f "$held/decisions.tail.jsonl"
rc="$(run --contract-change-hold)"
[ ! -f "$AW/contract-change/hold.json" ] && [ -f "$held/decisions.tail.jsonl" ] \
  && [ "$( { awk -v n="$h2_ledger" 'NR <= n' "$AW/decisions.jsonl"; cat "$held/decisions.tail.jsonl"; } | sha)" = "$h2_journal" ] \
  || fail "H2b: 원장 줄 사본 없이 원장을 잘랐다(rc $rc)"
expect "H2b 사본 다시 뜬 보관본 복원" 0 - --contract-change-restore "$held"
[ "$(sha < "$AW/decisions.jsonl")" = "$h2_journal" ] && [ "$(sha < "$AW/contract-draft.toon")" = "$h2_draft" ] || fail "H2b: 다시 뜬 사본의 복원 결과가 보관 전과 다름"
FEATURE_CONTRACT_CHANGE_FAULT=after-hold-truncate expect "H2b 원장 절단 직후 중단" 97 - --contract-change-hold
held="$(h2_held)"; mv "$held/decisions.tail.jsonl" "$TMP/h2b.tail"
expect "H2b 절단 뒤 사본 유실" 2 CONTRACT_CHANGE_INTERRUPTED --contract-change-hold
[ -f "$AW/contract-change/hold.json" ] && [ -f "$AW/contract-draft.toon" ] && grep -q '원장 줄 사본' "$TMP/run.log" || fail "H2b: 절단 뒤 사본이 없는데 보관을 마쳤거나 사유가 다름"
mv "$TMP/h2b.tail" "$held/decisions.tail.jsonl"
rc="$(run --contract-change-hold)"; [ ! -f "$AW/contract-change/hold.json" ] || fail "H2b: 사본을 되돌린 뒤에도 보관이 끝나지 않음(rc $rc)"
expect "H2b 복원" 0 - --contract-change-restore "$held"
[ "$(sha < "$AW/decisions.jsonl")" = "$h2_journal" ] && [ "$(sha < "$AW/contract-draft.toon")" = "$h2_draft" ] && [ "$(sha < "$AW/contract-draft.base")" = "$h2_base" ] \
  || fail "H2b: 복원한 초안·기준 파일·원장이 보관 전과 다름"
pass "H2b(8차 P1-1): 보관 중단 뒤 사본 유실 — 절단 전이면 G0 가 원장에서 사본을 다시 떠 대조한 뒤 자르고, 절단 뒤면 멈춘다(결정 유실 없음)"
# H2c(9차 P1): 보관 완료 불변조건의 러너 경로 — 마저 할 수 없는 보관은 G0(보관 명령·일반 실행)가 기록을 남긴 채 CONTRACT_CHANGE_INTERRUPTED 로 멈추고
#   (적용 트랜잭션 안내 없이), 마저 할 수 있는 보관은 끝낸다. 되돌리고 재실행하면 보관을 마치고 복원 결과가 보관 전과 같다.
#   중단 지점·후보 모양·변조 전체 행렬은 함수 단위 tests/smoke-contract-change-txn.sh 가 본다(러너 호출 비용을 줄인다)
h2c_sealed() { # 보관본 — 끝난 보관의 기록($1/hold.json)과 보관본·잘린 원장이 같다(어긋난 항목은 H2C_BAD)
  local r="$1/hold.json" l; H2C_BAD=""
  [ -f "$r" ] || { H2C_BAD=" hold.json 없음"; return 1; }
  l="$(jq -r .ledger_lines "$r")"
  [ "$(awk 'END { print NR }' "$AW/decisions.jsonl" 2>/dev/null)" = "$l" ] || H2C_BAD="$H2C_BAD 원장 줄 수"
  [ "$( { awk -v n="$l" 'NR <= n' "$AW/decisions.jsonl"; cat "$1/decisions.tail.jsonl"; } 2>/dev/null | sha)" = "$(jq -r .journal_sha256 "$r")" ] || H2C_BAD="$H2C_BAD 원장 줄 사본"
  [ "$(sha < "$1/contract-draft.toon" 2>/dev/null)" = "$(jq -r .draft_sha256 "$r")" ] || H2C_BAD="$H2C_BAD 초안"
  [ "$(sha < "$1/contract-draft.base" 2>/dev/null)" = "$(jq -r .base_sha256 "$r")" ] || H2C_BAD="$H2C_BAD 기준 sha"
  [ ! -e "$AW/contract-draft.toon" ] && [ ! -e "$AW/contract-draft.base" ] || H2C_BAD="$H2C_BAD 활성 초안·기준 sha"
  [ -z "$H2C_BAD" ]
}
h2c_cell() { # 중단 지점(record|truncate|draft) 대상 del|tamper 파일(held:<이름> | aw:<이름>)… — H2C_PLAIN=1 이면 G0 를 플래그 없는 일반 실행으로 본다
  local fault="$1" name="$2/$3" op="$3" rc held p f n=0; shift 3
  FEATURE_CONTRACT_CHANGE_FAULT="after-hold-$fault" expect "H2c ${fault}·${name} 중단" 97 - --contract-change-hold
  held="$(h2_held)"; rm -rf "$TMP/h2c"; mkdir -p "$TMP/h2c"; : > "$TMP/h2c.list"
  for p in "$@"; do
    case "$p" in held:*) f="$held/${p#held:}";; aw:*) f="$AW/${p#aw:}";; esac
    n=$((n + 1)); cp -p "$f" "$TMP/h2c/$n" || fail "H2c ${fault}·${name}: 변조 전 파일($f)이 없음"; printf '%s\n' "$f" >> "$TMP/h2c.list"
    if [ "$op" = del ]; then rm -f "$f"; else printf ' ' >> "$f"; fi
  done
  if [ "${H2C_PLAIN:-0}" = 1 ]; then rc="$(run)"; else rc="$(run --contract-change-hold)"; fi
  if [ -f "$AW/contract-change/hold.json" ]; then
    [ "$rc" = 2 ] && [ "$(reason)" = CONTRACT_CHANGE_INTERRUPTED ] && [ ! -f "$held/hold.json" ] && grep -q '보관본·활성 경로가 기록과 다르다\|원장 줄 사본\|원장이 기록 때' "$TMP/run.log" \
      && ! grep -q '정본을 적용 전 또는 적용 후' "$TMP/run.log" \
      || { tail -8 "$TMP/run.log" >&2; fail "H2c ${fault}·${name}: 보관을 마치지 않았는데 멈춤 사유·안내가 다름(rc $rc·$(reason))"; }
  else
    h2c_sealed "$held" || fail "H2c ${fault}·${name}: 보관을 마쳤는데(rc $rc) 보관본이 기록의 지문과 다름 —$H2C_BAD"
  fi
  n=0; while IFS= read -r f; do n=$((n + 1)); cp -p "$TMP/h2c/$n" "$f"; done < "$TMP/h2c.list"
  rc="$(run --contract-change-hold)"
  [ ! -f "$AW/contract-change/hold.json" ] && h2c_sealed "$held" || fail "H2c ${fault}·${name}: 되돌린 뒤에도 보관을 마치지 못함(rc $rc)$H2C_BAD"
  expect "H2c ${fault}·${name} 복원" 0 - --contract-change-restore "$held"
  [ "$(sha < "$AW/decisions.jsonl")" = "$h2_journal" ] && [ "$(sha < "$AW/contract-draft.toon")" = "$h2_draft" ] && [ "$(sha < "$AW/contract-draft.base")" = "$h2_base" ] \
    || fail "H2c ${fault}·${name}: 복원한 초안·기준 파일·원장이 보관 전과 다름"
}
h2c_cell record 보관초안 tamper held:contract-draft.toon
H2C_PLAIN=1 h2c_cell draft 보관초안·일반실행 del held:contract-draft.toon
pass "H2c(9차 P1): 러너 G0 — 마저 할 수 있는 보관은 끝내고(보관본 지문 일치), 마저 할 수 없는 보관은 기록을 남긴 채 CONTRACT_CHANGE_INTERRUPTED(되돌리면 보관 전 그대로 복원)"
smoke_case_done recovery; fi

if smoke_case designer; then
# ----- D4·D5. 워커 진입 뒤(승인된 변경의 재합의) 디자이너 candidate -----
prep_stopped f9
DEC1="$(jq -r '[.approach.decisions[] | select(.implementation_refs | index("IMP-001"))][0].id' "$AW/feature-contract.json")"
DEC2="$(jq -r '[.approach.decisions[] | select(.implementation_refs | index("IMP-002") and (index("IMP-001") | not))][0].id' "$AW/feature-contract.json")"
[ -n "$DEC2" ] && [ "$DEC2" != null ] || fail "D4 전제: unit 02 만의 DEC 가 없음"
jq --arg d "$DEC2" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " Approved for unit 02."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
stop_for_change "D4 계획"; expect "D4 승인 적용" 0 - --contract-change-apply "$(jq -r .plan_id "$(latest_plan)")"
canon="$(sha < "$AW/feature-contract.json")"; done1="$(sha < "$AW/units/01-core/done.json")"
printf '(.approach.decisions[] | select(.id == "%s") | .contract) |= . + " Designer drift."\n' "$DEC1" > "$MOCK_STATE/designer.jq"
: > "$MOCK_STATE/block"; : > "$MOCK_LOG"
rc="$(run)"
[ "$rc/$(reason)" = 2/DESIGNER_CANDIDATE_APPROVAL_REQUIRED ] && [ "$(calls)" = 'validator|designer' ] && ! grep -q FINGERPRINT_INPUT_FAILED "$TMP/run.log" \
  || { tail -20 "$TMP/run.log" >&2; fail "D4: 완료 unit 01 을 새로 무효화하는 candidate 가 수용 전에 멈추지 않음 ($rc/$(reason) / $(calls))"; }
[ "$(sha < "$AW/feature-contract.json")" = "$canon" ] && [ "$(sha < "$AW/units/01-core/done.json")" = "$done1" ] && [ -f "$AW/contract-draft.toon" ] \
  && fc decode "$AW/contract-draft.toon" | jq -e --arg d "$DEC1" '.approach.decisions[] | select(.id == $d) | .contract | endswith("Designer drift.")' >/dev/null \
  || fail "D4: 정본·완료 기록이 바뀌었거나 candidate 가 초안으로 넘어가지 않음"
: > "$MOCK_LOG"; stop_for_change "D4 초안 게이트"
jq -e '.effects.units_rerun | index("01-core")' "$(latest_plan)" >/dev/null && [ ! -s "$MOCK_LOG" ] || fail "D4: 넘긴 초안의 계획이 unit 01 재실행을 보이지 않거나 모델을 불렀다"
expect "D4 거절(보관)" 0 - --contract-change-hold
pass "D4: 재합의 중 디자이너 candidate 가 유지되던 완료 unit 01 을 새로 무효화 → 수용 전 DESIGNER_CANDIDATE_APPROVAL_REQUIRED(정본·완료 기록 불변), 초안으로 넘겨 계약 변경 계획·승인 경로"
printf '(.approach.decisions[] | select(.id == "%s") | .contract) |= . + " Designer refine."\n' "$DEC2" > "$MOCK_STATE/designer.jq"
: > "$MOCK_LOG"; : > "$MOCK_STATE/fail-02"; rc="$(run)"; rm -f "$MOCK_STATE/fail-02"
! grep -q 'DESIGNER_CANDIDATE_APPROVAL_REQUIRED\|CONTRACT_CHANGE_APPROVAL_REQUIRED' "$TMP/run.log" && case "|$(calls)|" in *"|designer|"*"validator|"*) true;; *) false;; esac \
  && jq -e --arg d "$DEC2" '.approach.decisions[] | select(.id == $d) | .contract | endswith("Designer refine.")' "$AW/feature-contract.json" >/dev/null \
  || { tail -20 "$TMP/run.log" >&2; fail "D5: 이미 재실행 예정인 unit 02 의 DEC 만 고친 candidate 가 그대로 수용되지 않음($(calls))"; }
rm -f "$MOCK_STATE/designer.jq"
pass "D5: 이미 재실행 예정인 unit 02 의 DEC 만 고친 candidate → 추가 승인 없이 수용(디자이너 → 검증자, 계약 변경 게이트 없음)"

# ----- W2(3차 P1-1). WORKER_PENDING(지문 고정) 위의 gap DEC 수정을 승인 → 계획이 gap 닫기를 포함, 적용 뒤 옵션 없는 실행이 그대로 진행 -----
use f11
expect "f11 준비" 3 DESIGN_MISSING
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
contract_fixture_design "$WT" f11 "${UNITS[@]}" && expect "f11 설계" 3 IMPL_DOCS_MISSING
contract_fixture_json f11 IMPL "${UNITS[@]}" | jq "$TRUE_TESTS" > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
: > "$MOCK_STATE/undecided-02"; expect "f11 gap" 2 UNDECIDED
CONTRACT_FIXTURE_QUESTION="Which state?" CONTRACT_FIXTURE_ANSWER=A contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl WORKER_GAP '02-more#1'
jq "$GAP_DEC" "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
: > "$MOCK_STATE/fail-02"; rc="$(run)"; rm -f "$MOCK_STATE/fail-02"
[ "$(jq -r .next_step "$AW/doc-gap-resume.json")" = WORKER_PENDING ] || fail "W2 전제: WORKER_PENDING 이 아님"
jq '(.approach.decisions[] | select(.id == "DEC-902") | .contract) = "Use state B (approved)."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
stop_for_change "W2 계획"; W2PLAN="$(latest_plan)"
jq -e 'any(.actions[]; .action == "SUPERSEDE_DOC_GAP" and .step == "WORKER_PENDING")' "$W2PLAN" >/dev/null || fail "W2: 계획에 gap 닫기 조치가 없음: $(jq -c .actions "$W2PLAN")"
# gap 을 닫는 계획은 닫은 뒤의 impl 상태로 말한다 — 닫기 조치 문구·재합의·예정 호출이 모두 impl 검증자, gap 재개가 아니다
jq -e '(.actions[] | select(.action == "SUPERSEDE_DOC_GAP") | .impl_next) == "VALIDATOR" and (.cost.model_calls | index("validator-impl(+designer)"))
  and ((.effects.reconsensus + .effects.reconsensus_pending) | index("impl"))' "$W2PLAN" >/dev/null || fail "W2: gap 닫기 계획의 impl 다음 동작·예정 호출이 검증자가 아님: $(jq -c '{a:.actions, c:.cost.model_calls, r:.effects.reconsensus, p:.effects.reconsensus_pending}' "$W2PLAN")"
grep -q 'SUPERSEDE_DOC_GAP — .*닫은 뒤 impl 합의: 재합의 — 다음 실행은 impl 검증자부터다' "$TMP/run.log" && ! grep -q 'gap 재개' "$TMP/run.log" || { grep -n 'SUPERSEDE_DOC_GAP\|재합의' "$TMP/run.log" >&2; fail "W2: gap 닫기 조치 문구가 impl 검증자 재합의를 말하지 않음"; }
done1="$(sha < "$AW/units/01-core/done.json")"
expect "W2 적용" 0 - --contract-change-apply "$(jq -r .plan_id "$W2PLAN")"
[ "$(jq -r .next_step "$AW/doc-gap-resume.json")" = SUPERSEDED ] || fail "W2: 적용이 gap 을 닫지 않음"
grep -q '다음(지금 상태 기준): 옵션 없는 일반 실행은 impl 합의(재합의)부터 — 첫 역할은 impl 검증자' "$TMP/run.log" || { tail -12 "$TMP/run.log" >&2; fail "W2: 적용 결과의 다음 줄이 impl 검증자를 말하지 않음"; }
: > "$MOCK_LOG"; rc="$(run)"
[ "$rc" = 0 ] && case "|$(calls)|" in *"|validator|"*"worker 02-more"*) true;; *) false;; esac && [ "$(sha < "$AW/units/01-core/done.json")" = "$done1" ] \
  || { tail -20 "$TMP/run.log" >&2; fail "W2: 적용 뒤 일반 실행이 계획대로(impl 재합의 → unit 02 재실행 → DONE) 가지 않음 ($rc/$(reason) / $(calls))"; }
pass "W2(P1-1): WORKER_PENDING 위 변경 승인 → 계획이 gap 닫기(SUPERSEDE_DOC_GAP)를 보이고, 적용 뒤 재실행이 계획대로 진행(DOC_GAP_SCOPE_EXCEEDED 없음, unit 01 완료 유지)"

# ----- V11. 닫은 DOC_GAP 이 예약한 impl 재합의 + 그 자체로는 재합의가 없는 변경 → 계획·적용 결과·미리 보기가 실제 다음 실행과 같다 -----
use f14
expect "f14 준비" 3 DESIGN_MISSING
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
contract_fixture_design "$WT" f14 "${UNITS[@]}" && expect "f14 설계" 3 IMPL_DOCS_MISSING
contract_fixture_json f14 IMPL "${UNITS[@]}" | jq "$TRUE_TESTS" > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
: > "$MOCK_STATE/undecided-02"; expect "f14 gap" 2 UNDECIDED
CONTRACT_FIXTURE_QUESTION="Which state?" CONTRACT_FIXTURE_ANSWER=A contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl WORKER_GAP '02-more#1'
jq "$GAP_DEC" "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
: > "$MOCK_STATE/fail-02"; rc="$(run)"; rm -f "$MOCK_STATE/fail-02"
[ "$(jq -r .next_step "$AW/doc-gap-resume.json")" = WORKER_PENDING ] || fail "V11 전제: WORKER_PENDING 이 아님"
TOKEN="f14:$(jq -r .event_id "$AW/doc-gap-resume.json"):$(sha < "$AW/doc-gap-resume.json")"
: > "$MOCK_LOG"; expect "V11 gap 닫기" 0 - --supersede-doc-gap "$TOKEN"
grep -q '다음(지금 상태 기준): 옵션 없는 일반 실행은 impl 합의(재합의)부터 — 첫 역할은 impl 검증자' "$TMP/run.log" && [ ! -s "$MOCK_LOG" ] \
  || { tail -12 "$TMP/run.log" >&2; fail "V11: gap 닫기 결과의 다음 줄이 impl 재합의(검증자)를 말하지 않음"; }
jq '(.approach.decisions[] | select(.id == "DEC-902") | .contract) = "Use state A (wording)."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
stop_for_change "V11 계획"; V11PLAN="$(latest_plan)"
jq -e '.effects.reconsensus == [] and .effects.reconsensus_pending == ["impl"] and (.cost.model_calls | index("validator-impl(+designer)"))' "$V11PLAN" >/dev/null \
  || fail "V11: 계획이 이미 대기 중인 impl 재합의·impl 검증자 호출을 보이지 않음: $(jq -c '{r:.effects.reconsensus, p:.effects.reconsensus_pending, c:.cost.model_calls}' "$V11PLAN")"
grep -q '재합의: 이 변경으로 없음 / 이미 대기 중 impl' "$TMP/run.log" && ! grep -q '재합의: 없음' "$TMP/run.log" || { grep -n '재합의' "$TMP/run.log" >&2; fail "V11: 계획 문구가 대기 중인 impl 재합의를 말하지 않거나 재합의 없음이라고 함"; }
expect "V11 적용" 0 - --contract-change-apply "$(jq -r .plan_id "$V11PLAN")"
grep -q '다음(지금 상태 기준): 옵션 없는 일반 실행은 impl 합의(재합의)부터 — 첫 역할은 impl 검증자' "$TMP/run.log" || { tail -12 "$TMP/run.log" >&2; fail "V11: 적용 결과의 다음 줄이 impl 합의를 말하지 않음"; }
# 적용 뒤 일반 실행: 첫 호출이 impl 검증자. 검증자 BLOCK + 디자이너 실패로 DESIGNER_PENDING 체크포인트를 남긴다
: > "$MOCK_STATE/block"; : > "$MOCK_LOG"; rc="$(run)"; rm -f "$MOCK_STATE/block.used"
[ "$(head -1 "$MOCK_LOG")" = validator ] && [ "$(jq -r .next_step "$AW/consensus-impl.json")" = DESIGNER_PENDING ] \
  || { tail -12 "$TMP/run.log" >&2; fail "V11: 적용 뒤 일반 실행의 첫 호출이 impl 검증자가 아니거나 DESIGNER_PENDING 이 남지 않음 ($rc / $(calls) / $(jq -r .next_step "$AW/consensus-impl.json"))"; }
(cd "$P" && bash "$P/.claude/skills/feature/scripts/feature-run.sh" --feature "$ID" --contract-impact) > "$TMP/impact.txt" 2>&1
grep -q '^  impl: 합의 진행 중(디자이너 차례의 체크포인트) → 재실행하면 impl 합의를 이어 간다' "$TMP/impact.txt" && ! grep -q 'impl 검증자부터 다시 돈다' "$TMP/impact.txt" \
  || { grep -n 'impl' "$TMP/impact.txt" >&2; fail "V11: DESIGNER_PENDING 미리 보기가 impl 합의 계속(첫 역할 미정)이 아님"; }
jq '(.approach.decisions[] | select(.id == "DEC-902") | .contract) = "Use state A (wording 2)."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
: > "$MOCK_LOG"; stop_for_change "V11 계획(DESIGNER_PENDING)"; V11B="$(latest_plan)"
jq -e '.effects.reconsensus_pending == ["impl"] and (.cost.model_calls | index("consensus-impl(first role decided at next run)")) and (.cost.model_calls | index("validator-impl(+designer)") | not)' "$V11B" >/dev/null \
  || fail "V11: DESIGNER_PENDING 계획의 예정 호출이 첫 역할 미정 impl 합의가 아님: $(jq -c '{p:.effects.reconsensus_pending, c:.cost.model_calls}' "$V11B")"
expect "V11 적용(DESIGNER_PENDING)" 0 - --contract-change-apply "$(jq -r .plan_id "$V11B")"
grep -q '다음(지금 상태 기준): 옵션 없는 일반 실행은 진행 중인 impl 합의를 이어 간다 — 첫 역할(디자이너 또는 검증자)은 다음 실행이 정한다' "$TMP/run.log" && ! grep -q '첫 역할은 impl 검증자' "$TMP/run.log" && [ ! -s "$MOCK_LOG" ] \
  || { tail -12 "$TMP/run.log" >&2; fail "V11: DESIGNER_PENDING 적용 결과의 다음 줄이 첫 역할 미정 impl 합의 계속이 아님"; }
pass "V11: 닫은 gap 이 예약한 impl 재합의 — 계획은 '이 변경으로 없음 / 이미 대기 중 impl'·impl 검증자 호출, 닫기·적용 결과의 다음 줄은 impl 검증자, 실제 다음 실행도 impl 검증자부터; DESIGNER_PENDING 이면 미리 보기·계획·다음 줄이 첫 역할을 다음 실행에 맡긴다(모델 0회)"

# ----- P21(3차 P2-1). 승인 대기 멈춤·보관은 누적 재시도 한도와 stage 힌트를 그대로 둔다 -----
prep_stopped f12
jq '.test_retries = 2 | .fast_check_retries = 2 | .stale_count = 1 | .stage = "worker"' "$AW/run-state.json" > "$TMP/rs" && cp "$TMP/rs" "$AW/run-state.json"   # 사례 전제(앞 실행들이 한도를 썼다)
DEC1="$(jq -r '[.approach.decisions[] | select(.implementation_refs | index("IMP-001"))][0].id' "$AW/feature-contract.json")"
jq --arg d "$DEC1" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " P21."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
stop_for_change "P21 멈춤"
jq -e '.test_retries == 2 and .fast_check_retries == 2 and .stale_count == 1 and .stage == "worker"' "$AW/run-state.json" >/dev/null || fail "P21: 승인 대기 멈춤이 누적 값·stage 를 덮음: $(jq -c '{stage,test_retries,fast_check_retries,stale_count}' "$AW/run-state.json")"
expect "P21 보관" 0 - --contract-change-hold
: > "$MOCK_STATE/fail-02"; rc="$(run)"; rm -f "$MOCK_STATE/fail-02"
grep -q 'test_retries=2, fast_check_retries=2' "$TMP/run.log" || { grep '시작 stage' "$TMP/run.log" >&2; fail "P21: 거절(보관) 뒤 재개가 누적 재시도 횟수를 0 으로 읽음"; }
pass "P21(P2-1): 승인 대기 멈춤과 보관은 test_retries·fast_check_retries·stale_count·stage 힌트를 그대로 둔다(재개가 소진한 한도를 다시 쓰지 않는다)"

# ----- P22(3차 P2-2). 잘못된 초안만 있으면 JSON 미리보기가 '후보 없음'이 아니라 DEFER(초안 거부) — 새 결정이 함께면 결정만의 계획 + 초안 거부 표시 -----
jq '.units[0].unexpected_field = 1' "$AW/feature-contract.json" > "$TMP/edit.json"; fc encode "$TMP/edit.json" > "$AW/contract-draft.toon" 2>/dev/null || jq . "$TMP/edit.json" > "$AW/contract-draft.toon"
sha < "$AW/feature-contract.json" > "$AW/contract-draft.base"
pv="$(plan_json)"; [ "$(jq -r '.verdict + "/" + (.defer_reason // "")' <<< "$pv")" = DEFER/DRAFT_REJECTED ] || fail "P22: 잘못된 초안만 있는데 JSON 미리보기가 $(jq -c . <<< "$pv")"
CONTRACT_FIXTURE_QUESTION="P22?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl
pv="$(plan_json)"; jq -e '.binding.draft == false and (.binding.candidate_decisions | length) == 1 and .draft_rejected.reason == "DRAFT_REJECTED"' <<< "$pv" >/dev/null \
  || fail "P22: 잘못된 초안 + 새 결정의 JSON 이 결정만의 계획 + 초안 거부 표시가 아님: $(jq -c '{verdict, draft_rejected, b:.binding.draft}' <<< "$pv")"
stop_for_change "P22 게이트"; [ "$(jq -r .plan_id <<< "$pv")" = "$(jq -r .plan_id "$(latest_plan)")" ] || fail "P22: 미리보기와 게이트의 계획 ID 가 다름"
expect "P22 보관" 0 - --contract-change-hold
pass "P22(P2-2): 잘못된 초안만 → DEFER/DRAFT_REJECTED, 잘못된 초안 + 새 결정 → 결정만의 계획(같은 ID) + draft_rejected"

# ----- D6(3차 P1-3). 승인된 lock 재확정(RELOCK_PROJECTION) 뒤 새 lock 확정 전 — 디자이너가 유지되던 완료 unit 01 을 무효화하면 멈춘다 -----
prep_stopped f13
DEC2="$(jq -r '[.approach.decisions[] | select(.implementation_refs | index("IMP-002") and (index("IMP-001") | not))][0].id' "$AW/feature-contract.json")"
DEC1="$(jq -r '[.approach.decisions[] | select(.implementation_refs | index("IMP-001"))][0].id' "$AW/feature-contract.json")"
jq --arg d "$DEC2" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " Relocked." | (.implementation.points[] | select(.id == "IMP-002") | .changes) |= . + [(.[0] | .path = "src/b2.txt" | if has("operation") then .operation = "CREATE" else . end)]' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
stop_for_change "D6 계획"; D6PLAN="$(latest_plan)"
jq -e 'any(.actions[]; .action == "RELOCK_PROJECTION") and (.effects.units_kept | index("01-core"))' "$D6PLAN" >/dev/null || fail "D6 전제: 계획이 lock 재확정 + unit 01 유지가 아님: $(jq -c '{actions, kept:.effects.units_kept}' "$D6PLAN")"
expect "D6 승인 적용" 0 - --contract-change-apply "$(jq -r .plan_id "$D6PLAN")"
[ ! -f "$AW/implementation-units.lock.json" ] || fail "D6 전제: 적용 뒤 lock 이 보관되지 않음"
canon="$(sha < "$AW/feature-contract.json")"; done1="$(sha < "$AW/units/01-core/done.json")"
: > "$MOCK_LOG"; (cd "$P" && bash "$P/.claude/skills/feature/scripts/feature-run.sh" --feature "$ID" --contract-impact) > "$TMP/impact.txt" 2>&1
grep -q '■ 구현 단위 (implementation-units.json 순서 — lock 재확정 대기' "$TMP/impact.txt" && grep -q '01-core' "$TMP/impact.txt" && ! grep -q '워커 진입 전' "$TMP/impact.txt" \
  && [ ! -f "$AW/implementation-units.lock.json" ] && [ "$(sha < "$AW/units/01-core/done.json")" = "$done1" ] && [ ! -s "$MOCK_LOG" ] \
  || { cat "$TMP/impact.txt" >&2; fail "D6: lock 재확정 대기 중 --contract-impact 가 완료 unit 을 보이지 않고 워커 진입 전이라고 함"; }
printf '(.approach.decisions[] | select(.id == "%s") | .contract) |= . + " Designer drift after relock."\n' "$DEC1" > "$MOCK_STATE/designer.jq"
: > "$MOCK_STATE/block"; : > "$MOCK_LOG"; rc="$(run)"
[ "$rc/$(reason)" = 2/DESIGNER_CANDIDATE_APPROVAL_REQUIRED ] && [ "$(sha < "$AW/feature-contract.json")" = "$canon" ] && [ "$(sha < "$AW/units/01-core/done.json")" = "$done1" ] \
  || { tail -20 "$TMP/run.log" >&2; fail "D6: lock 보관 뒤 디자이너가 unit 01 을 무효화해도 멈추지 않음 ($rc/$(reason) / $(calls))"; }
: > "$MOCK_LOG"; stop_for_change "D6 초안 게이트"
jq -e '.effects.units_rerun | index("01-core")' "$(latest_plan)" >/dev/null && [ ! -s "$MOCK_LOG" ] || fail "D6: 넘긴 초안의 계획이 unit 01 재실행을 보이지 않음"
expect "D6 거절(보관)" 0 - --contract-change-hold
printf '(.approach.decisions[] | select(.id == "%s") | .contract) |= . + " Refine relocked."\n' "$DEC2" > "$MOCK_STATE/designer.jq"
: > "$MOCK_LOG"; : > "$MOCK_STATE/fail-02"; rc="$(run)"; rm -f "$MOCK_STATE/fail-02" "$MOCK_STATE/designer.jq"
! grep -q 'DESIGNER_CANDIDATE_APPROVAL_REQUIRED' "$TMP/run.log" && jq -e --arg d "$DEC2" '.approach.decisions[] | select(.id == $d) | .contract | endswith("Refine relocked.")' "$AW/feature-contract.json" >/dev/null \
  || { tail -20 "$TMP/run.log" >&2; fail "D6: 승인된 unit 02 만 다듬은 candidate 가 추가 승인 없이 수용되지 않음 ($(calls))"; }
pass "D6(P1-3): lock 재확정 적용 뒤 새 lock 전에도 디자이너 candidate 의 unit 01 무효화를 멈추고 초안 계획에 보이며, 승인된 unit 02 만 다듬으면 그대로 수용"
smoke_case_done designer; fi

if smoke_case discard; then
# ===== J1. 승인된 계약 변경이 폐기한 PREPARED 요청 =====
use f30
expect "J1 준비" 3 DESIGN_MISSING
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
contract_fixture_design "$WT" f30 "${UNITS[@]}" && expect "J1 설계" 3 IMPL_DOCS_MISSING
contract_fixture_json f30 IMPL "${UNITS[@]}" | jq '.units |= map(.targeted_test.argv = ["grep", "-q", "worker " + .id, {"01-core":"src/a.txt", "02-more":"src/b.txt", "03-last":"src/c.txt"}[.id]])' > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
: > "$MOCK_STATE/fail-03"; rc="$(run)"; mv "$MOCK_STATE/fail-03" "$MOCK_STATE/fail-03.used"
U3="$AW/units/03-last"; [ -f "$AW/units/02-more/done.json" ] && [ -f "$U3/worker-before.tree" ] || fail "J1 준비: unit 02 완료·unit 03 시도가 없음(rc $rc)"
# 그 호출을 '발행만 되고 보내지 않은 native 요청'으로 바꾼다: 호출 뒤 기록을 옮기고 같은 label·tree 의 요청을 쓴다
[ ! -f "$U3/worker-after.tree" ] || mv "$U3/worker-after.tree" "$TMP/j1-after.tree"
ND="$AW/native-agent"; mkdir -p "$ND/requests"; fake_request PREPARED
jq --arg l "$(jq -r '.calls | keys_unsorted | last' "$AW/worker-delivered.json")" --arg t "$(cat "$U3/worker-before.tree")" --arg w "$WT" \
  '.label = $l | .slot = "WORKER|03-last|worker" | .pre_state = {before_tree:$t} | .worktree_root = $w | .feature_id = "f30" | .session_key = "feature-worker"' \
  "$ND/requests/native-smoke.json" > "$TMP/j1.json" && cp "$TMP/j1.json" "$ND/requests/native-smoke.json" || fail "J1: 요청 준비 실패"
jq '.slot = "WORKER|03-last|worker"' "$ND/pending.json" > "$TMP/j1.json" && cp "$TMP/j1.json" "$ND/pending.json" || fail "J1: 포인터 준비 실패"
DEC1="$(jq -r '[.approach.decisions[] | select(.implementation_refs | index("IMP-001"))][0].id' "$AW/feature-contract.json")"
jq --arg d "$DEC1" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " J1."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
stop_for_change "J1 계획"
expect "J1 적용" 0 - --contract-change-apply "$(jq -r .plan_id "$(latest_plan)")"
[ "$(jq -r '.state + "/" + .abandoned_from_state' "$ND/requests/native-smoke.json")" = ABANDONED/PREPARED ] && [ ! -e "$ND/pending.json" ] || fail "J1: 요청이 폐기되지 않음"
expect "J1 사슬 정지" 2 UNIT_CHECKPOINT_CHAIN_STALE
pv="$(plan_json)"; kid="$(jq -r '.chain_recovery.plan_id // empty' <<< "$pv")"
[ "$(jq -r .verdict <<< "$pv")" = NO_CANDIDATE ] && grep -q "사슬 복구 계획 $kid" "$TMP/run.log" \
  && [ "$(jq -c '[.chain_recovery.plan.units[]? | [.id, .action]]' <<< "$pv")" = '[["01-core","rerun"],["02-more","revalidate"],["03-last","resume"]]' ] \
  || fail "J1: 폐기된 요청의 unit 이 복구 계획에 없음: $(jq -c .chain_recovery <<< "$pv")"
printf '%s\n' "$kid" > "$P/.claude/ALLOW_CHAIN_RECOVERY"; : > "$MOCK_LOG"
expect "J1 복구" 0 -
[ "$(calls)" = 'worker 01-core|worker 03-last|reviewer' ] && [ -f "$AW/recovery/approved/$kid/results/03-last/retired/worker-before.tree" ] || fail "J1: 승인된 복구의 호출이 다름: $(calls)"
pass "J1: 승인된 계약 변경이 폐기한 PREPARED 요청의 unit → 복구 계획에 포함, 승인 뒤 새 호출로 완료"
smoke_case_done discard; fi

echo "[SMOKE PASS] smoke-contract-change 전체 통과"
