#!/usr/bin/env bash
# =============================================================
# tests/smoke-contract-change-review-regressions.sh — 실행 중 계약 변경 게이트(scripts/contract-change.sh)의 리뷰 재현 사례. 모델·네트워크 호출 없음
#   recovery: 승인 대상과 실제 적용 대상의 일치 · (정본, ledger) 쌍 복구 · DONE · 결속된 답 · 계획 지문 · 보관 기록의 무결성
#   designer: 워커 진입 뒤 디자이너 candidate 의 수용 전 판정 · 잘못된 초안의 미리 보기
# 공유 상태가 필요한 절은 같은 묶음에서 실행한다: P22는 P21의 피처를 이어 쓴다.
# 공용 준비: tests/contract-change-fixture.sh. 게이트의 기본 흐름은 tests/smoke-contract-change.sh 에 있다.
# =============================================================
# smoke-shards: recovery | designer | designer-late
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/contract-change-fixture.sh"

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

smoke_case_done designer; fi

if smoke_case designer-late; then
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
smoke_case_done designer-late; fi

echo "[SMOKE PASS] smoke-contract-change-review-regressions 전체 통과"
