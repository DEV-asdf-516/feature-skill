#!/usr/bin/env bash
# =============================================================
# 스모크: unit 유효 계약(closure) 스냅샷과 재개·완료 게이트 — 실제 LLM 호출 없음
# 파일 경로: tests/smoke-unit-contract.sh   (mock claude 하나로 모든 역할, 임시 저장소)
# 사용법: bash tests/smoke-unit-contract.sh
#
# 불변식(design.md 4.10 unit 지문):
#   - unit 완료는 projection(unit JSON) 해시만이 아니라 그 unit 의 계약 closure(local)와 전역 입력(global) 지문으로 판정한다.
#   - 계약이 바뀐 unit 은 과거 DONE 결과로 테스트만 다시 돌려 완료시키지 않는다 — [UNIT TURN]/[CHANGED CONTRACT](closure ID diff)를 받은 워커 턴 뒤에만 새 done.json.
#   - 다른 unit 의 closure 밖 레코드 변경은 앞 unit 의 완료를 깨지 않는다. 공용 레코드(DES·DEC)는 그것을 closure 에 넣은 모든 unit 에 전파된다.
#   - 전역 입력(미결속 USER_DECISION·conventions) 변경·스냅샷 없는 과거 산출물은 모델 0회로 멈추고 명시적 영향 확정을 요구한다.
#   - TOON 표현·key 순서만 다른 초안은 canonical 정본이 같아 지문을 바꾸지 않는다.
# 사례:
#   B.      기준선: 4 unit 완료 — closure 스냅샷(local.json·global.json), FIRST 턴, 다른 unit 레코드 미포함
#   R11/R7. unit 04 UNDECIDED → gap 체크포인트 archive + 결속 결정·DEC 수정 → kind=RESUME, [CHANGED CONTRACT] 에 ID diff, 01~03 완료 재사용
#   R7b.    워커 DONE 뒤(테스트 재시도 소진) 계약 변경 → 테스트-only 재개 금지(변경 없으면 테스트부터)
#   RV.     리뷰어 출력 계약 위반 → REVIEW_OUTPUT_INVALID(이후 사례의 복원 지점)
#   C1.     unit 02 의 DEC 문장 변경 → 02 만 STALE(01·03·04 CURRENT) → 완료된 뒤 unit 이 있어 UNIT_CHECKPOINT_CHAIN_STALE(워커 0회), 원복 → CURRENT
#   C2.     01·02 공유 DES 변경 → 01·02 STALE, 03·04 CURRENT
#   R8/R9.  이미 DONE 인 unit 04 의 DES 변경 → 04 만 재실행(새 done 지문, history 보존), [CHANGED CONTRACT] 에 DES ID diff
#   V09.    문구 필드만 바뀐 완료 unit — 영향 없음 확정이면 워커 없이 targeted test 재검증으로 유지(판정 기록), 테스트 기대 변경·확정 없음은 종전대로 워커,
#           확정한 재검증 실패는 다음 호출이 변경 계약 diff 를 받은 워커 턴(A→B→A 로 워커 지문이 다시 맞아도 test-only 재개 아님)
#   C3.     TOON 표현·key 순서만 다른 초안 수용 → 정본 바이트 불변, 모든 unit CURRENT
#   R18.    --contract-impact: 바뀐 레코드 ID/필드·되돌릴 원문(local.json)·사슬 보고, 원복 시 비용 없음(모델 0회·상태 불변)
#   R18d/e. 미수용 초안 미리 보기 — 정본/초안 기준 분리, 초안 기준 = 실제 수용 뒤 판정(unit 고유 DEC, 공유 DES 의 간접 영향)
#   R18f/g/h. 결정의 참조 확산(직접·전이 unit 과 경로), 거부된 초안의 진단 전체·확산·closure 가 바뀌는 완료 unit(잠정), 형식이 깨진 초안은 계산할 수 없음 — 모델 0회·상태 불변
#   R10.    미결속 USER_DECISION 추가 → UNIT_CONTRACT_IMPACT_REQUIRED(모델 0회), 부분 확정 거부, R10e 지문 불일치·version 1 거부, 명시 확정 뒤 affected unit 만 재실행(그 [UNIT CONTRACT] 에 미결속 결정)
#   R16.    done.json v1·위조 → 재사용 안 함, 명시 baseline 확정 뒤에만 진행. 검증·리뷰 계약 버전 변경 → 이전 PASS·APPROVE 무효
# 리뷰 DOC_GAP·review-gap 워커와 unit drift 덮음(gap key 를 resolved_gap_refs 에 가진 DEC)의 종단 사례는 DOC_GAP 경로의 journal 전환(U05)과 함께 되살린다.
# 분할: 아래 묶음마다 run-smokes 의 작업 하나(tests/case-select.sh). 묶음마다 공용 준비를 다시 하고, 묶음 사이에는 상태를 넘기지 않는다.
# smoke-shards: flow | stale | impact
# =============================================================
set -u
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-unit-contract-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks" "$TMP/side"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" && config_fixture_reset "$TMP/repo/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
LOADER="$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh"
RUNTIME_LIB="$TMP/repo/.claude/skills/feature/scripts/lib/runtime.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex-must-not-run\"|; s|^TEST_CMD=.*|TEST_CMD=\"echo full-test >> $TMP/calls.log\"|; s|^LINT_CMD=.*|LINT_CMD=\"true\"|" "$CFG" && rm -f "$CFG.bak"
# 역할별 CLI 고정: 이 스모크는 CLI 규약이 아니라 상태 전이를 보므로 모든 역할을 mock claude 로 고정한다(쓰지 않는 codex 는 호출되면 실패하는 스텁)
sed -i.bak 's/^REVIEWER_CLI=.*/REVIEWER_CLI="claude"/; s/^VALIDATOR_CLI=.*/VALIDATOR_CLI="claude"/; s/^FIXER_CLI=.*/FIXER_CLI="claude"/; s/^DESIGNER_CLI=.*/DESIGNER_CLI="claude"/; s/^WORKER_CLI=.*/WORKER_CLI="claude"/' "$CFG" && rm -f "$CFG.bak"
printf '#!/usr/bin/env bash\necho "CODEX-CALLED $*" >> "%s/calls.log"; exit 9\n' "$TMP" > "$TMP/bin/codex-must-not-run"; chmod +x "$TMP/bin/codex-must-not-run"
cp "$CFG" "$TMP/side/config.good.sh"
cp "$RUNTIME_LIB" "$TMP/side/runtime.good.sh"   # 이 스모크가 바꾸는 런타임 모듈(버전 상수) — config.good.sh 원복 지점마다 같이 되돌린다
cd "$TMP/repo" || exit 1
git init -q
printf '.agent-work/\n.claude/\n' > .gitignore
mkdir -p src && for u in 01 02 03 04; do echo "base $u" > "src/u$u.txt"; done
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
RUN=".claude/skills/feature/scripts/feature-run.sh"
VC="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
RC="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_LOG="$TMP/calls.log" MOCK_STATE="$TMP/mock-state" FEATURE_LIVE_TEE=1 MOCK_VC="$VC" MOCK_RC="$RC"
mkdir -p "$MOCK_STATE"

# --- 계약 픽스처: unit NN 은 IMP-00N·TST-00N·DEC-00N·DES-00N·AC-00N 을 갖고, 01·02 는 공용 DES-005 를 함께 쓴다 ---
source "$PROJECT_SRC/tests/contract-fixture.sh"
source "$PROJECT_SRC/tests/case-select.sh"
FID=smoke-unit-contract
export CONTRACT_FEATURE_ID="$FID"
FC_BIN="$TMP/repo/.claude/skills/feature/bin/feature-contract"
contract_json() {
  contract_fixture_json "$FID" IMPL "01-unit:src/u01.txt:$TMP/bin/test-unit" "02-unit:src/u02.txt:$TMP/bin/test-unit" "03-unit:src/u03.txt:$TMP/bin/test-unit" "04-unit:src/u04.txt:$TMP/bin/test-unit" \
    | jq '.design.contracts += [{id:"DES-005", kind:"INVARIANT", requirement_refs:["REQ-001"], statement:"Units 01 and 02 share the request envelope.", basis_refs:["REQ-001"], evidence:[]}]
          | .implementation.points[0].design_refs += ["DES-005"] | .implementation.points[1].design_refs += ["DES-005"]
          | .units |= [to_entries[] | .value.targeted_test.argv += [(.key + 1 | tostring | "0" + .)] | .value]'
}
contract_accept() { # contract-json-file — 초안(base 포함)을 쓰고 러너 없이 수용한다(오케스트레이터의 초안 수용과 같은 함수)
  contract_fixture_write "$TMP/repo" "$1" && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "픽스처: 계약 수용 실패"
}
contract_edit() { jq "$1" .agent-work/feature-contract.json > "$TMP/edit.json" && contract_accept "$TMP/edit.json"; }   # jq-식
write_contract() {
  mkdir -p .agent-work/reviews && printf '{"feature":"%s"}\n' "$FID" > .agent-work/feature.json
  contract_json > "$TMP/contract.json" && contract_accept "$TMP/contract.json"
}
printf '%s\n' '#!/usr/bin/env bash' 'echo "test-$1" >> "$MOCK_LOG"' '[ ! -f "$MOCK_STATE/fail-test-$1" ] || { echo "unit $1 test failed"; exit 1; }' \
  '[ ! -f "$MOCK_STATE/fail-once-test-$1" ] || { rm -f "$MOCK_STATE/fail-once-test-$1"; echo "unit $1 test failed once"; exit 1; }' > "$TMP/bin/test-unit"; chmod +x "$TMP/bin/test-unit"

# --- mock claude: 역할은 스키마 내용으로 판별(검증자 = blocking_issues, 리뷰어 = issues, 워커 = context_updates, 스키마 없는 편집 = 수정자) ---
cat > "$TMP/bin/claude" <<'EOF'
#!/usr/bin/env bash
schema=""; prompt=""; editing=0; sysprompt=""
while [ "$#" -gt 0 ]; do case "$1" in
  -p|--verbose) shift;;
  --json-schema) schema="$2"; shift 2;;
  --permission-mode) editing=1; shift 2;;
  --append-system-prompt) sysprompt="$2"; shift 2;;
  --session-id|--resume|--output-format|--model|--effort|--tools|--allowedTools|--disallowedTools) shift 2;;
  *) prompt="$1"; shift;;
esac; done
usage='"session_id":"fake","total_cost_usd":0,"num_turns":1,"usage":{"input_tokens":10,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}'
emit() { printf '{"structured_output":%s,%s}\n' "$1" "$usage"; }
case "$schema" in
  *'"blocking_issues"'*)
    target=impl; printf '%s' "$prompt" | grep -q 'You are the design validator' && target=design
    echo "validator $target" >> "$MOCK_LOG"
    emit "{\"schema_version\":$MOCK_VC,\"verdict\":\"PASS\",\"blocking_issues\":[]}"; exit 0;;
  *'"issues"'*)
    echo "reviewer" >> "$MOCK_LOG"
    if [ -f "$MOCK_STATE/review-invalid" ]; then emit "{\"schema_version\":1,\"verdict\":\"APPROVE\",\"issues\":[]}"; exit 0; fi
    emit "{\"schema_version\":$MOCK_RC,\"verdict\":\"APPROVE\",\"issues\":[]}"; exit 0;;
  *'"context_updates"'*) ;;
  *) echo "fixer" >> "$MOCK_LOG"; printf '{"result":"ok",%s}\n' "$usage"; exit 0;;
esac
unit="$(printf '%s' "$prompt" | sed -n '/^\[UNIT CONTRACT\]$/,/^\[\/UNIT CONTRACT\]$/p' | grep -m1 -oE '^  id: [0-9]+-[a-z0-9-]+' | sed 's/^  id: //')"   # [UNIT CONTRACT] TOON 의 unit 레코드 id
n="${unit%%-*}"
if printf '%s' "$prompt" | grep -qE 'targeted-test-[0-9]+(\.diag)?\.log'; then
  echo "test-fix $unit" >> "$MOCK_LOG"; echo "test-fix $unit" >> "src/u$n.txt"
  emit '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'; exit 0
fi
echo "worker $unit" >> "$MOCK_LOG"
printf '%s' "$prompt" > "$MOCK_STATE/prompt-$n.txt"
echo "worker $unit" >> "src/u$n.txt"
if [ -f "$MOCK_STATE/undecided-$n" ]; then
  rm -f "$MOCK_STATE/undecided-$n"
  emit "$(printf '{"status":"UNDECIDED","undecided":[{"kind":"USER_DECISION","location":"src/u%s.txt","paths":["src/u%s.txt"],"decision_needed":"policy","options":["a","b"]}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}' "$n" "$n")"; exit 0
fi
emit '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'
EOF
chmod +x "$TMP/bin/claude"

run_runner() { : > "$MOCK_LOG"; bash "$RUN" "$@" > "$TMP/run.log" 2>&1; echo $?; }
reason() { jq -r '.reason' .agent-work/run-state.json; }
status() { jq -r '.status' .agent-work/run-state.json; }
calls() { grep -c "^$1" "$MOCK_LOG" || true; }
workers() { grep -E '^worker ' "$MOCK_LOG" | paste -sd' ' -; }
block() { sed -n "/^\[$2\]\$/,/^\[\/$2\]\$/p" "$MOCK_STATE/prompt-$1.txt"; }   # unit-번호 블록-이름
done_fp() { jq -r '.unit_contract_fingerprint' ".agent-work/units/$1-unit/done.json"; }
ustatus() { ( source "$LOADER"; unit_contract_status "$1-unit" ); }
statuses() { local u out=""; for u in 01 02 03 04; do out="$out$u=$(ustatus "$u") "; done; printf '%s' "${out% }"; }
fresh() { # 테스트 환경 초기화(파이프라인 동작 아님)
  git checkout -q -- src; rm -rf .agent-work "$MOCK_STATE"/prompt-*.txt "$MOCK_STATE"/undecided-* "$MOCK_STATE"/fail-test-* "$MOCK_STATE"/fail-once-test-* "$MOCK_STATE"/review-invalid
  cp "$TMP/side/config.good.sh" "$CFG"; cp "$TMP/side/runtime.good.sh" "$RUNTIME_LIB"; write_contract
}
tree_now() { ( source "$LOADER"; snapshot_worktree_tree ); }
# 사용자 역할: 러너가 내준 현재 확정 대상 지문(unit-contract-impact.request.json)을 그대로 적어 영향을 확정한다
impact() { # affected-json unaffected-json
  jq -n --arg fp "$(jq -r .target_fingerprint .agent-work/unit-contract-impact.request.json)" --argjson a "$1" --argjson u "$2" \
    '{version:2, target_fingerprint:$fp, affected_units:$a, unaffected_units:$u}' > .agent-work/unit-contract-impact.json
}
# 워커 진입 뒤 원장 끝에 붙인 결정은 수용 전 게이트(feature_007)가 먼저 계획으로 멈춘다 — 사용자 승인 뒤 적용하면 기존 경로(영향 확정 등)가 이어진다
gate_apply() { # 이름
  local rc plan
  rc="$(run_runner)"
  case "$rc/$(reason)" in 2/CONTRACT_CHANGE_UNKNOWN|2/CONTRACT_CHANGE_APPROVAL_REQUIRED) ;; *) tail -20 "$TMP/run.log"; fail "$1: 원장 끝 결정이 수용 전 게이트에서 멈추지 않음 (rc $rc/$(reason))";; esac
  [ ! -s "$MOCK_LOG" ] || fail "$1: 수용 전 게이트가 모델을 불렀다"
  plan="$(ls -t .agent-work/contract-change/plans/*.json | head -1)"
  contract_fixture_approved_run "$RUN" --contract-change-apply "$(jq -r .plan_id "$plan")" > "$TMP/apply.log" 2>&1 || { tail -20 "$TMP/apply.log"; fail "$1: 승인 계획 적용 실패"; }
}
decision() { # UD-id question answer [link-kind link-key] — 사용자 결정 원장에 한 줄
  CONTRACT_FIXTURE_QUESTION="$2" CONTRACT_FIXTURE_ANSWER="$3" contract_fixture_decision "$TMP/repo" "$1" impl ${4:+"$4"} ${5:+"$5"}
}

if smoke_case flow; then
# ===== B: 4 unit 정상 완료 — closure 스냅샷·FIRST 턴 =====
fresh
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "B: 정상 실행이 DONE 이 아님 (rc $rc)"; }
[ "$(workers)" = "worker 01-unit worker 02-unit worker 03-unit worker 04-unit" ] || fail "B: 워커 순서 불일치: $(workers)"
block 01 'UNIT TURN' | grep -qx 'kind=FIRST' && [ "$(block 01 'CHANGED CONTRACT' | sed -n 2p)" = none ] || fail "B: 최초 턴이 kind=FIRST / 변경 계약 none 이 아님: $(block 01 'UNIT TURN')"
for u in 01 02 03 04; do
  d=".agent-work/units/$u-unit"; n="${u#0}"
  jq -e '.version==2 and (.unit_contract_fingerprint|length)==64' "$d/done.json" >/dev/null && [ "$(done_fp "$u")" = "$(jq -r .fingerprint "$d/contract/contract.json")" ] || fail "B: unit $u done.json 에 계약 지문이 없음"
  jq -e --arg u "$u-unit" --arg n "$n" '.unit.id==$u and ([.records[].id] | index("IMP-00" + $n) != null and index("DEC-00" + $n) != null and index("DES-00" + $n) != null and index("TST-00" + $n) != null and index("AC-00" + $n) != null and index("REQ-001") != null)' \
    "$d/contract/baseline/local.json" >/dev/null || fail "B: unit $u 스냅샷(local.json)에 closure 레코드가 없음: $(jq -c '[.records[].id]' "$d/contract/baseline/local.json")"
  [ "$(jq '[.records[].id | select(test("^(IMP|DEC|TST)-"))] | length' "$d/contract/baseline/local.json")" -eq 3 ] || fail "B: unit $u 스냅샷에 다른 unit 의 IMP·DEC·TST 가 섞임"
  jq -e '.baseline_source=="unit-done" and (.source_tree|length)>=40 and .consensus_provenance.design=="PASS" and .consensus_provenance.impl=="PASS"' "$d/contract/contract.json" >/dev/null || fail "B: unit $u contract.json 메타데이터 불일치"
  [ -f "$d/contract/first/local.json" ] && [ -f "$d/contract/first/global.json" ] || fail "B: unit $u 최초 스냅샷(first/)이 없음"
done
jq -e '.versions.schema_version==1 and .unbound_decisions==[]' .agent-work/units/01-unit/contract/baseline/global.json >/dev/null || fail "B: 전역 스냅샷(global.json)에 버전 묶음·미결속 결정이 없음"
jq -e '[.records[].id] | index("DES-005") != null' .agent-work/units/02-unit/contract/baseline/local.json >/dev/null \
  && ! jq -e '[.records[].id] | index("DES-005") != null' .agent-work/units/03-unit/contract/baseline/local.json >/dev/null || fail "B: 공용 DES-005 가 01·02 closure 에만 있지 않음"
# 이 실행에서 만든 네 체크포인트의 일괄 판정과 순차 판정을 대조한다.
(
  source "$LOADER"
  [ "$(unit_checkpoint_batch all)" = "$(unit_ids)" ] && [ "$(unit_checkpoint_batch prefix 03-unit)" = $'01-unit\n02-unit' ] || exit 1
  last=.agent-work/units/04-unit
  cp .agent-work/implementation-units.lock.json "$TMP/lock.keep"
  jq '.units[-1].goal="Changed"' "$TMP/lock.keep" > .agent-work/implementation-units.lock.json
  ! all_units_done || exit 1
  cp "$TMP/lock.keep" .agent-work/implementation-units.lock.json
  cp "$last/done.json" "$TMP/done.keep"
  echo '{}' >> "$last/done.json"
  ! unit_checkpoint_batch all >/dev/null || exit 1
  cp "$TMP/done.keep" "$last/done.json"
  cp "$last/contract/contract.json" "$TMP/contract.keep"
  jq '.local_fingerprint="stale"' "$TMP/contract.keep" > "$last/contract/contract.json"
  ! unit_checkpoint_batch preflight >/dev/null || exit 1
  ! all_units_done || exit 1
  cp "$TMP/contract.keep" "$last/contract/contract.json"
  all_units_done || exit 1
  cp -R .agent-work "$TMP/owed"
  WORK_DIR="$TMP/owed"
  echo '{}' > "$WORK_DIR/units/04-unit/worker-rerun-owed.json"
  ! all_units_done || exit 1
) || fail "B: 일괄 판정이 순차 판정과 다르거나 변조·재실행 의무를 누락함"
pass "B: unit 마다 closure 스냅샷(local·global) + done.json 계약 지문, 최초 턴 kind=FIRST, 다른 unit 레코드 미포함"

# ===== R11/R7/R9: UNDECIDED → gap 체크포인트 archive + 결속 결정·DEC 수정 → RESUME + ID diff =====
fresh; touch "$MOCK_STATE/undecided-04"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] || { tail -20 "$TMP/run.log"; fail "R11: 전제(unit 04 UNDECIDED) 실패 (rc $rc/$(reason))"; }
fp03="$(done_fp 03)"
mkdir -p .agent-work/archive && mv .agent-work/doc-gap-resume.json .agent-work/archive/doc-gap-resume.archived.json   # scope 변경 등으로 체크포인트를 치운 상황
decision UD-001 policy 'a 로 한다' WORKER_GAP '04-unit#1'
contract_edit '.approach.decisions[3].contract = "Local naming; user decided policy a." | .approach.decisions[3].resolved_gap_refs = ["04-unit#1"]'
# 워커 진입 뒤 원장에 붙인 결정(gap 체크포인트를 치웠으므로 대기 중 질문의 답이 아니다)은 수용 전 게이트가 계획으로 멈춘다(feature_007 AC-01) — 사용자 승인 뒤 적용하고 재개한다
rc="$(run_runner)"
case "$rc/$(reason)" in 2/CONTRACT_CHANGE_APPROVAL_REQUIRED|2/CONTRACT_CHANGE_UNKNOWN) ;; *) tail -20 "$TMP/run.log"; fail "R11: 원장 끝 결정이 수용 전 게이트에서 멈추지 않음 (rc $rc/$(reason))";; esac
[ ! -s "$MOCK_LOG" ] || fail "R11: 게이트가 모델을 불렀다: $(paste -sd'|' "$MOCK_LOG")"
r11_plan="$(ls -t .agent-work/contract-change/plans/*.json | head -1)"
contract_fixture_approved_run "$RUN" --contract-change-apply "$(jq -r .plan_id "$r11_plan")" > "$TMP/apply.log" 2>&1 || { tail -20 "$TMP/apply.log"; fail "R11: 승인 계획 적용 실패"; }
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "R11: 재개 실행이 DONE 이 아님 (rc $rc/$(reason))"; }
[ "$(workers)" = "worker 04-unit" ] || fail "R9: unit 04 의 레코드만 바뀌었는데 다른 unit 워커가 다시 호출됨: $(workers)"
[ "$(done_fp 03)" = "$fp03" ] || fail "R9: unit 03 완료 체크포인트가 다시 쓰임"
[ "$(calls 'validator design')" -eq 0 ] && [ "$(calls 'validator impl')" -eq 1 ] || fail "R11: 검증자 호출 불일치(design 0·impl 1 기대): $(paste -sd'|' "$MOCK_LOG")"
block 04 'UNIT TURN' | grep -qx 'kind=RESUME' || fail "R11: archive 뒤 재개 턴이 kind=RESUME 이 아님: $(block 04 'UNIT TURN')"
grep -q 'block being empty only means' "$MOCK_STATE/prompt-04.txt" || fail "R11: 프롬프트가 빈 [RESOLVED GAPS] 의 의미를 설명하지 않음"
cc="$(block 04 'CHANGED CONTRACT' | sed -n 2p)"
jq -e '(.local | index({id:"DEC-004", op:"MODIFY", path:"/contract"}) != null) and (.local | index({id:"DEC-004", op:"MODIFY", path:"/resolved_gap_refs"}) != null)
  and (.local | index({id:"UD-001", op:"ADD", path:""}) != null) and .global == []' <<< "$cc" >/dev/null || fail "R7: [CHANGED CONTRACT] 에 DEC·결속 결정의 ID diff 가 없음: $cc"
[ -z "$(block 04 'CHANGED CONTRACT' | perl -CSD -ne 'print if /\p{Hangul}/')" ] && block 04 'CHANGED CONTRACT' | grep -q '^(The above is the whole diff' || fail "R7: [CHANGED CONTRACT] 안내에 한글이 남거나 diff 안내 줄이 없음: $(block 04 'CHANGED CONTRACT')"
grep -qE '"(DEC|IMP|DES)-00[123]"' <<< "$cc" && fail "R7: 변경 계약에 다른 unit 의 레코드가 섞임: $cc"
cmp -s <(printf '%s\n' "$cc") .agent-work/units/04-unit/changed-contract.diff || fail "R7: changed-contract.diff 파일이 프롬프트의 diff 와 다름"
p="$(block 04 'UNIT TURN' | sed -n 's/^previous_contract_fingerprint=//p')"; c="$(block 04 'UNIT TURN' | sed -n 's/^current_contract_fingerprint=//p')"
[ -n "$p" ] && [ -n "$c" ] && [ "$p" != "$c" ] || fail "R11: [UNIT TURN] 의 이전·현재 계약 지문이 없거나 같음"
grep -q 'UD-001' <<< "$(block 04 'UNIT CONTRACT')" && grep -q 'a 로 한다' <<< "$(block 04 'UNIT CONTRACT')" || fail "R11: [UNIT CONTRACT] 에 결속된 사용자 결정(원문 답)이 없음"
pass "R11/R7/R9: gap 체크포인트 archive 뒤에도 kind=RESUME + closure ID diff(DEC 필드·결속 결정), 다른 unit 완료는 그대로"

# ===== R7b: 워커 DONE 뒤 계약 변경 → 과거 worker-result 의 테스트-only 재개 금지 =====
fresh; touch "$MOCK_STATE/fail-test-04"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_TEST_RETRIES_EXHAUSTED ] || { tail -20 "$TMP/run.log"; fail "R7b: 전제(unit 04 테스트 재시도 소진) 실패 (rc $rc/$(reason))"; }
rm -f "$MOCK_STATE/fail-test-04"
cp -R .agent-work "$TMP/side/agent-work.r7b"; cp src/u04.txt "$TMP/side/u04.r7b"
rc="$(run_runner)"   # 계약 변경 없음 → 유효 결과 + tree 일치 + 계약 일치 → 테스트부터
[ "$rc" -eq 0 ] && [ -z "$(workers)" ] && [ "$(calls 'test-04')" -eq 1 ] || { tail -20 "$TMP/run.log"; fail "R7b: 계약이 그대로인데 테스트-only 재개가 아님 (rc $rc, workers: $(workers))"; }
rm -rf .agent-work; cp -R "$TMP/side/agent-work.r7b" .agent-work; cp "$TMP/side/u04.r7b" src/u04.txt   # 같은 중단 시점으로 되돌린 뒤 이번엔 계약을 바꾼다
contract_edit '.implementation.points[3].behavior = "Answers within one second; requirement changed."'
rc="$(run_runner)"
[ "$rc" -eq 0 ] || { tail -30 "$TMP/run.log"; fail "R7b: 계약 변경 뒤 재실행 실패 (rc $rc/$(reason))"; }
[ "$(workers)" = "worker 04-unit" ] || fail "R7b: 계약이 바뀌었는데 워커 없이 테스트만 재개됨: $(paste -sd'|' "$MOCK_LOG")"
grep -q '테스트-only 재개 금지' "$TMP/run.log" || fail "R7b: 테스트-only 재개 차단 사유가 로그에 없음"
block 04 'UNIT TURN' | grep -qx 'kind=RESUME' && block 04 'CHANGED CONTRACT' | sed -n 2p | jq -e '.local == [{id:"IMP-004", op:"MODIFY", path:"/behavior"}]' >/dev/null \
  || fail "R7b: 재개 턴에 RESUME·변경 diff 가 전달되지 않음: $(block 04 'CHANGED CONTRACT')"
grep -q 'entire existing implementation' "$MOCK_STATE/prompt-04.txt" || fail "R7b: 프롬프트가 기존 구현의 계약 대조를 요구하지 않음"
pass "R7b: 계약이 같으면 테스트부터, 바뀌었으면 과거 DONE 결과로 테스트만 돌리지 않고 워커 턴(RESUME + diff)"
smoke_case_done flow; fi

# RV 는 뒤 묶음들이 되돌려 쓰는 상태(모든 unit 완료 뒤 review 에서 멈춤)를 만든다 — stale·impact 묶음에서 함께 돈다
if smoke_case stale || smoke_case impact; then
# ===== RV: 러너 — 리뷰어 출력 계약 위반은 REVIEW_OUTPUT_INVALID (모든 unit 완료 뒤 review 에서 멈춘 상태를 이후 사례가 이어 쓴다) =====
fresh; touch "$MOCK_STATE/review-invalid"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(status)" = NEED_USER ] && [ "$(reason)" = REVIEW_OUTPUT_INVALID ] || { tail -20 "$TMP/run.log"; fail "RV: 무효 리뷰 출력이 NEED_USER/REVIEW_OUTPUT_INVALID 가 아님 (rc $rc/$(status)/$(reason))"; }
rm -f "$MOCK_STATE/review-invalid"
cp -R .agent-work "$TMP/side/agent-work.rv"; for u in 01 02 03 04; do cp "src/u$u.txt" "$TMP/side/u$u.rv"; done
pass "RV: 리뷰어 출력 계약 위반 → NEED_USER/REVIEW_OUTPUT_INVALID"
restore_rv() { rm -rf .agent-work; cp -R "$TMP/side/agent-work.rv" .agent-work; for u in 01 02 03 04; do cp "$TMP/side/u$u.rv" "src/u$u.txt"; done; cp "$TMP/side/config.good.sh" "$CFG"; cp "$TMP/side/runtime.good.sh" "$RUNTIME_LIB"; }
fi

if smoke_case stale; then
# ===== C1/R12: unit 02 의 DEC 문장 변경 → 02 만 STALE → 완료된 뒤 unit 때문에 UNIT_CHECKPOINT_CHAIN_STALE, 원복하면 CURRENT =====
restore_rv
contract_edit '.approach.decisions[1].contract = "Local naming inside unit 02, reworded."'
[ "$(statuses)" = "01=CURRENT 02=STALE 03=CURRENT 04=CURRENT" ] || fail "C1: unit 02 의 DEC 문장 변경이 02 만 STALE 로 만들지 않음: $(statuses)"
tree_before="$(tree_now)"
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECKPOINT_CHAIN_STALE ] || { tail -20 "$TMP/run.log"; fail "R12: UNIT_CHECKPOINT_CHAIN_STALE 이 아님 (rc $rc/$(reason))"; }
[ -z "$(workers)" ] && [ "$(tree_now)" = "$tree_before" ] || fail "R12: 워커가 호출됐거나 source 가 자동 원복·변경됨"
[ -f .agent-work/units/03-unit/done.json ] && [ -f .agent-work/units/04-unit/done.json ] || fail "R12: 뒤 unit 체크포인트를 러너가 지움"
( source "$LOADER"; impl_context_write && jq -e '.completed_units==["01-unit"]' "$IMPL_CONTEXT_FILE" >/dev/null ) || fail "R12: implementation-context 가 유효한 완료 prefix(01)로만 재구성되지 않음"
# R12b: 의도하지 않은 레코드 수정은 원래 내용으로 되돌리면 풀린다 — 지문이 다시 맞아 완료 체크포인트가 그대로 쓰이고 워커는 0회
contract_edit '.approach.decisions[1].contract = "Local naming inside the unit files."'
[ "$(statuses)" = "01=CURRENT 02=CURRENT 03=CURRENT 04=CURRENT" ] && ( source "$LOADER"; all_units_done ) || fail "R12b: 레코드를 원래 내용으로 되돌렸는데 완료 체크포인트가 다시 유효해지지 않음: $(statuses)"
pass "C1/R12: unit 02 DEC 문장 변경 → 02 만 STALE → UNIT_CHECKPOINT_CHAIN_STALE(워커 0회, 자동 restore 없음) / 원복 → 전부 CURRENT"

# ===== C2: 01·02 공유 DES 변경 → 둘 다 STALE, 03·04 는 CURRENT =====
restore_rv
contract_edit '.design.contracts[4].statement = "Units 01 and 02 share the request envelope and its version."'
[ "$(statuses)" = "01=STALE 02=STALE 03=CURRENT 04=CURRENT" ] || fail "C2: 공유 DES 변경이 01·02 만 STALE 로 만들지 않음: $(statuses)"
pass "C2: 01·02 공유 DES 변경 → 01·02 STALE, 무관한 03·04 CURRENT"

# ===== R8/R9: 이미 DONE 인 unit 04 의 DES 변경 → 04 만 재실행, 새 done.json =====
restore_rv
fp04="$(done_fp 04)"; fp01="$(done_fp 01)"
contract_edit '.design.contracts[3].statement = "Unit 04-unit also shows the reason on refund approvals."'
( source "$LOADER"; unit_done_valid 04-unit ) && fail "R8: 계약이 바뀌었는데 unit 04 완료 체크포인트가 유효로 판정됨(projection 은 그대로)"
( source "$LOADER"; unit_done_valid 03-unit ) || fail "R9: unit 04 의 레코드만 바뀌었는데 unit 03 완료가 무효가 됨"
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "R8: stale unit 재실행이 DONE 이 아님 (rc $rc/$(reason))"; }
[ "$(workers)" = "worker 04-unit" ] && [ "$(calls 'test-04')" -eq 1 ] || fail "R8: stale unit 04 가 워커 재대조 + targeted test 를 거치지 않음: $(paste -sd'|' "$MOCK_LOG")"
[ "$(done_fp 04)" != "$fp04" ] && [ "$(done_fp 01)" = "$fp01" ] || fail "R8: unit 04 의 done 지문이 갱신되지 않았거나 unit 01 이 다시 쓰임"
[ -f .agent-work/units/04-unit/contract/history/01/local.json ] && grep -q 'Unit 04-unit makes the widget' .agent-work/units/04-unit/contract/history/01/local.json || fail "R8: 이전 기준 계약이 history 에 보존되지 않음"
block 04 'UNIT TURN' | grep -qx 'kind=RESUME' && block 04 'CHANGED CONTRACT' | sed -n 2p | jq -e '.local == [{id:"DES-004", op:"MODIFY", path:"/statement"}]' >/dev/null \
  || fail "R8: 재대조 턴에 DES ID diff 가 전달되지 않음: $(block 04 'CHANGED CONTRACT')"
[ "$(calls 'validator design')" -eq 1 ] && [ "$(calls 'validator impl')" -eq 1 ] || fail "R8: design 절 변경 뒤 정상 재합의(design 1·impl 1)가 아님: $(paste -sd'|' "$MOCK_LOG")"
pass "R8/R9: DONE 이던 unit 04 만 stale → 워커 재대조·테스트 뒤 새 done.json, 01~03 은 건너뜀"

# ===== V09: 문구만 바뀐 완료 unit — 사용자 확정 + 워커 없는 재검증이면 유지, 테스트 기대 변경·확정 없음·재검증 실패는 종전대로 워커 =====
v09_answer() { # unaffected-json — 사용자 역할: --contract-impact 가 보여 준 답 템플릿(target_fingerprint)을 그대로 써서 확정한다
  local t
  bash "$RUN" --contract-impact > "$TMP/v09-impact.log" 2>&1 || { cat "$TMP/v09-impact.log"; fail "V09: --contract-impact 실패"; }
  t="$(sed -n 's/^  unit-contract-impact.json 템플릿: //p' "$TMP/v09-impact.log")"
  [ -n "$t" ] || { cat "$TMP/v09-impact.log"; fail "V09: --contract-impact 에 답 템플릿이 없음"; }
  jq --argjson u "$1" '.unaffected_units = $u' <<< "$t" > .agent-work/unit-contract-impact.json
}
v09_seq() { grep -E '^(test-04|worker |test-fix )' "$MOCK_LOG" | paste -sd'|' -; }   # unit 04 의 테스트·워커·수정 턴 순서
V09_TEXT='.approach.decisions[3].contract = "Local naming inside unit 04, reworded for clarity."'
W04=.agent-work/units/04-unit
# (a) DEC contract 문구만 + 영향 없음 확정 → 워커 0회, targeted test 재검증 1회, 완료 유지(판정 기록), worker-contract.json 불변
restore_rv; fp04="$(done_fp 04)"; wc04="$(cat "$W04/worker-contract.json")"
contract_edit "$V09_TEXT"
( source "$LOADER"; unit_contract_text_only 04-unit >/dev/null ) || fail "V09a: DEC contract 문구만 바뀐 unit 04 가 문구만으로 판정되지 않음"
v09_answer '["04-unit"]'
grep -q '04-unit: 완료였지만 계약이 바뀌었다' "$TMP/v09-impact.log" && grep -q '바뀐 부분: DEC-004/contract' "$TMP/v09-impact.log" && grep -q '문구 필드만 바뀌었다(텍스트만 — 확정 가능)' "$TMP/v09-impact.log" \
  || { cat "$TMP/v09-impact.log"; fail "V09a: --contract-impact 가 바뀐 필드·문구만 확정 가능 표시를 하지 않음"; }
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "V09a: 문구만 확정 뒤 실행이 DONE 이 아님 (rc $rc/$(reason))"; }
[ -z "$(workers)" ] && [ "$(v09_seq)" = "test-04" ] || fail "V09a: 확정한 문구만 unit 이 워커 없이 targeted test 1회로 재검증되지 않음: $(paste -sd'|' "$MOCK_LOG")"
jq -e '.contract_determinations[-1] | .decision == "unaffected_text_only" and .by == "unit-contract-impact.json" and (.target_fingerprint | length) == 64 and (.reverified_at | type) == "string"' "$W04/done.json" >/dev/null \
  || fail "V09a: done.json 에 사용자 확정 판정 기록이 없음: $(cat "$W04/done.json")"
[ "$(done_fp 04)" != "$fp04" ] && ( source "$LOADER"; unit_done_valid 04-unit ) && [ "$(ustatus 04)" = CURRENT ] || fail "V09a: 재검증 통과 뒤 unit 04 완료가 현재 계약에 대해 유효하지 않음($(ustatus 04))"
[ "$(cat "$W04/worker-contract.json")" = "$wc04" ] || fail "V09a: 재검증이 worker-contract.json(워커가 받은 계약 기록)을 바꿈"
[ ! -e "$W04/reverify.json" ] && ls "$W04"/reverify.used.*.json >/dev/null 2>&1 || fail "V09a: 재검증 표식이 소비되지 않음"
pass "V09a: 문구만 바뀐 완료 unit + 영향 없음 확정 → 워커 0회, targeted test 재검증 통과, 완료 유지(contract_determinations), worker-contract.json 불변"
# (b) TST observable_assertion 변경 → 문구만이 아니다(확정 대상 아님) → 워커로 재실행
restore_rv
contract_edit '.implementation.tests[3].observable_assertion = "The widget also logs every refund."'
( source "$LOADER"; unit_contract_text_only 04-unit >/dev/null ) && fail "V09b: 테스트 기대(observable_assertion) 변경이 문구만으로 판정됨"
bash "$RUN" --contract-impact > "$TMP/v09-impact.log" 2>&1
grep -q '문구 필드만의 변경이 아니다' "$TMP/v09-impact.log" && ! grep -q '^  unit-contract-impact.json 템플릿: ' "$TMP/v09-impact.log" || { cat "$TMP/v09-impact.log"; fail "V09b: 테스트 기대 변경 unit 이 확정 가능으로 보고됨"; }
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 0 ] && [ "$(v09_seq)" = "worker 04-unit|test-04" ] || { tail -20 "$TMP/run.log"; fail "V09b: 테스트 기대가 바뀐 unit 04 가 종전대로 워커로 다시 돌지 않음 (rc $rc): $(paste -sd'|' "$MOCK_LOG")"; }
pass "V09b: TST observable_assertion 변경 → 확정 대상 아님, 종전대로 워커 재실행"
# (c) 문구만이지만 확정 없음 → 멈추지 않고 종전대로 워커 재실행
restore_rv
contract_edit "$V09_TEXT"
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 0 ] && [ "$(v09_seq)" = "worker 04-unit|test-04" ] && [ ! -e "$W04/reverify.json" ] || { tail -20 "$TMP/run.log"; fail "V09c: 확정 없는 문구만 unit 이 종전대로 워커로 다시 돌지 않음 (rc $rc): $(paste -sd'|' "$MOCK_LOG")"; }
jq -e '.optional_units[0].id == "04-unit" and .optional_units[0].changes == [{id:"DEC-004", path:"/contract"}] and .units == []' .agent-work/unit-contract-impact.request.json >/dev/null 2>&1 \
  || fail "V09c: 확정 요청 기록에 선택 대상(optional_units)·바뀐 필드가 없음: $(cat .agent-work/unit-contract-impact.request.json 2>/dev/null)"
pass "V09c: 문구만이어도 확정이 없으면 멈추지 않고 종전대로 워커 재실행"
# (d) 확정했지만 재검증 targeted test 가 실패 → 다음 호출은 변경 계약 diff 를 받은 unit 04 워커 턴(두 번째 테스트·수정 턴이 먼저 오지 않는다)
restore_rv
contract_edit "$V09_TEXT"
v09_answer '["04-unit"]'
touch "$MOCK_STATE/fail-once-test-04"
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 0 ] && [ "$(v09_seq)" = "test-04|worker 04-unit|test-04" ] || { tail -20 "$TMP/run.log"; fail "V09d: 실패한 재검증 뒤 다음 호출이 워커 턴이 아님 (rc $rc): $(paste -sd'|' "$MOCK_LOG")"; }
block 04 'CHANGED CONTRACT' | sed -n 2p | jq -e '.local == [{id:"DEC-004", op:"MODIFY", path:"/contract"}]' >/dev/null || fail "V09d: 재실행 워커 턴이 변경 계약 diff 를 받지 않음: $(block 04 'CHANGED CONTRACT')"
[ ! -e "$W04/worker-rerun-owed.json" ] || fail "V09d: 워커 턴 뒤에도 워커 재실행 의무가 남음"
pass "V09d: 확정한 재검증이 실패하면 다음 호출은 변경 계약 diff 를 받은 워커 턴(테스트 반복·수정 턴 없음)"
# (e) A → B(확정 재검증 통과) → A: 마지막 워커 지문(A)이 다시 맞아도 실패한 재검증 뒤에는 test-only 재개가 아니라 워커 재실행 턴
restore_rv; cp .agent-work/feature-contract.json "$TMP/v09-contract-a.json"
contract_edit "$V09_TEXT"
v09_answer '["04-unit"]'
touch "$MOCK_STATE/review-invalid"
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_OUTPUT_INVALID ] && [ "$(v09_seq)" = "test-04" ] || { tail -20 "$TMP/run.log"; fail "V09e: 전제(B 재검증 통과 뒤 리뷰 정지) 실패 (rc $rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
rm -f "$MOCK_STATE/review-invalid"
[ "$(jq -r .fingerprint "$W04/worker-contract.json")" != "$(jq -r .fingerprint "$W04/contract/contract.json")" ] || fail "V09e: 전제 — B 재검증 뒤 워커 지문(A)과 기준(B)이 같음"
jq '.' "$TMP/v09-contract-a.json" > "$TMP/v09-a.json" && contract_accept "$TMP/v09-a.json"
( source "$LOADER"; unit_worker_contract_current 04-unit "$PWD/$W04" ) || fail "V09e: 전제 — A 로 되돌린 뒤 마지막 워커 지문이 현재 계약과 같지 않음"
v09_answer '["04-unit"]'
touch "$MOCK_STATE/fail-once-test-04"
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 0 ] && [ "$(v09_seq)" = "test-04|worker 04-unit|test-04" ] && ! grep -q '워커 재호출 없이 targeted test 부터 재개' "$TMP/run.log" \
  || { tail -20 "$TMP/run.log"; fail "V09e: B→A 뒤 실패한 재검증 다음이 워커 재실행 턴이 아님 (rc $rc): $(paste -sd'|' "$MOCK_LOG")"; }
grep -q '확정 재검증이 실패해 워커 재실행이 남아 있다' "$TMP/run.log" || fail "V09e: test-only 재개 차단 사유(워커 재실행 의무)가 로그에 없음"
pass "V09e: A→B(재검증 통과)→A 에서 재검증이 실패하면 워커 지문이 다시 맞아도 test-only 재개·수정 턴이 아니라 워커 재실행 턴"
smoke_case_done stale; fi

if smoke_case impact; then
# ===== C3: TOON 표현·key 순서만 다른 초안 → 정본 바이트 불변, 모든 unit CURRENT =====
restore_rv
cp .agent-work/feature-contract.json "$TMP/contract.before"
jq '{units, approach, implementation, design, request, stage, feature_id, schema_version} | .units |= map({targeted_test, test_refs, implementation_refs, goal, title, id})' .agent-work/feature-contract.json > "$TMP/reordered.json"
contract_fixture_write "$TMP/repo" "$TMP/reordered.json"
"$FC_BIN" encode .agent-work/feature-contract.json | cmp -s - .agent-work/contract-draft.toon && fail "C3: 전제 — 초안 TOON 이 정본 encode 와 같은 표현임"
contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "C3: 표현만 다른 초안 수용 실패"
cmp -s "$TMP/contract.before" .agent-work/feature-contract.json || fail "C3: 표현만 다른 초안이 정본 바이트를 바꿈"
[ "$(statuses)" = "01=CURRENT 02=CURRENT 03=CURRENT 04=CURRENT" ] && ( source "$LOADER"; all_units_done ) || fail "C3: 표현만 다른 초안 뒤 unit 이 CURRENT 가 아님: $(statuses)"
pass "C3: TOON 표현·key 순서만 다른 초안 → canonical 정본 불변, 모든 unit CURRENT"

# ===== R18: --contract-impact — 계약 변경의 영향 미리 보기(읽기 전용: 모델 0회, run-state·체크포인트 불변) =====
state_sum() { find .agent-work -type f ! -name live.log ! -path '.agent-work/.unit-contract/*' ! -path '.agent-work/.projection/*' ! -path '.agent-work/contract-change/plans/*' ! -path '.agent-work/contract-evidence.json' | sort | xargs shasum | shasum | cut -d' ' -f1; }
preview() { : > "$MOCK_LOG"; bash "$RUN" --contract-impact "$@" > "$TMP/impact.log" 2>&1; echo $?; }
preview_has() { grep -q -- "$1" "$TMP/impact.log"; }
accepted_preview() { # 수용 뒤 미리 보기에서 첫 줄과 사슬 복구 계획 두 줄(제목·계획)만 뺀 나머지. 제목이 정확히 한 번이 아니거나 바로 다음 줄이 그 제목의 계획이 아니면 1
  local n heading plan
  [ "$(grep -c '^■■ 사슬 복구 계획 ' "$TMP/impact.log")" -eq 1 ] || return 1
  n="$(grep -n '^■■ 사슬 복구 계획 ' "$TMP/impact.log" | cut -d: -f1)"
  heading="$(sed -n "${n}p" "$TMP/impact.log")"; plan="$(sed -n "$((n + 1))p" "$TMP/impact.log")"
  case "$plan" in '{'*'}') ;; *) return 1;; esac
  case "$heading" in "■■ 사슬 복구 계획 $(printf '%s\n' "$plan" | shasum -a 256 | cut -d' ' -f1) "*) ;; *) return 1;; esac
  sed -e '1d' -e "${n},$((n + 1))d" "$TMP/impact.log"
}
restore_rv; sum0="$(state_sum)"
rc="$(preview)"
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ "$(state_sum)" = "$sum0" ] || { cat "$TMP/impact.log"; fail "R18a: 미리 보기가 exit 0·모델 0회·상태 불변이 아님(rc $rc): $(paste -sd'|' "$MOCK_LOG")"; }
preview_has 'design: 유효' && preview_has 'impl: 유효' && preview_has '02-unit: 완료 유지' && preview_has '다시 드는 모델 호출은 없다' || { cat "$TMP/impact.log"; fail "R18a: 변경 없는 상태의 보고가 '재실행 비용 없음'이 아님"; }
preview_has 'DEC-002 .*← 02-unit' || { cat "$TMP/impact.log"; fail "R18a: 진행된 unit 의 closure 레코드 목록이 없음"; }
cp .agent-work/feature-contract.json "$TMP/contract.orig"
contract_edit '.approach.decisions[1].contract = "Local naming inside unit 02, reworded."'
sum1="$(state_sum)"; rc="$(preview)"
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ "$(state_sum)" = "$sum1" ] || fail "R18b: 미리 보기가 모델을 호출했거나 상태를 바꿈(rc $rc): $(paste -sd'|' "$MOCK_LOG")"
preview_has 'design: 유효' && preview_has 'impl: 무효' || { cat "$TMP/impact.log"; fail "R18b: approach 결정 변경이 impl 재합의로 보고되지 않음"; }
preview_has '02-unit: 완료였지만 계약이 바뀌었다' && preview_has '바뀐 부분: DEC-002/contract' && preview_has 'units/02-unit/contract/baseline/local.json' \
  || { cat "$TMP/impact.log"; fail "R18b: stale unit·바뀐 레코드 ID/필드·되돌릴 원문이 보고되지 않음"; }
preview_has '01-unit: 완료 유지' && preview_has '\[사슬\] 02-unit 뒤에 완료된 unit(03-unit 04-unit)' && preview_has '워커 재실행 unit 02-unit' || { cat "$TMP/impact.log"; fail "R18b: 독립 unit 유지·뒤 unit 사슬·요약이 보고되지 않음"; }
jq '.' "$TMP/contract.orig" > "$TMP/orig.json" && contract_accept "$TMP/orig.json"
rc="$(preview)"; [ "$rc" -eq 0 ] && preview_has '다시 드는 모델 호출은 없다' || { cat "$TMP/impact.log"; fail "R18c: 계약을 원래대로 되돌렸는데 미리 보기가 비용 없음으로 돌아오지 않음"; }
pass "R18: --contract-impact — 모델 0회·상태 불변으로 재합의 대상·재실행 unit·바뀐 레코드 ID/필드·사슬·closure 목록을 보고, 원복 시 비용 없음"

preflight_on() { sed -i.bak "s|^CONTRACT_PREFLIGHT_CMD=.*|CONTRACT_PREFLIGHT_CMD=\"echo run >> $TMP/preflight.calls; exit 2\"|" "$CFG" && mv "$CFG.bak" "$TMP/side/config.bak"; }   # 실행되면 흔적을 남기고 오류로 끝나는 명령
preflight_not_run() { # 이름 — 미리 보기가 NOT RUN 으로 표시하고 명령을 실행하지 않았다
  preview_has '^  프로젝트 계약 preflight: NOT RUN' && ! preview_has 'preflight: \(PASS\|SKIPPED\)' && [ ! -e "$TMP/preflight.calls" ] && [ ! -e .agent-work/contract-preflight ] || { cat "$TMP/impact.log"; fail "$1: 설정된 preflight 가 NOT RUN 이 아니거나 미리 보기에서 실행됨"; }
}

# ===== R18d(goal 71 R24): 미수용 초안 — 정본 기준과 초안 기준을 나눠 보고하고, 초안 기준은 실제 수용과 같은 함수로 계산(정본·초안·상태 불변) =====
jq '.approach.decisions[1].contract = "Local naming inside unit 02, reworded."' .agent-work/feature-contract.json > "$TMP/draft-only.json" \
  && contract_fixture_write "$TMP/repo" "$TMP/draft-only.json" || fail "R18d: 픽스처 — 초안 쓰기 실패"
cp .agent-work/contract-draft.toon "$TMP/draft.before"; cp .agent-work/feature-contract.json "$TMP/canon.before"; sum2="$(state_sum)"
rc="$(preview)"
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ "$(state_sum)" = "$sum2" ] && cmp -s "$TMP/draft.before" .agent-work/contract-draft.toon && cmp -s "$TMP/canon.before" .agent-work/feature-contract.json \
  && [ ! -e .agent-work/contract-draft.rejection.json ] || { cat "$TMP/impact.log"; fail "R18d: 초안 미리 보기가 모델을 부르거나 정본·초안·상태를 바꿈(rc $rc)"; }
canon_part="$(sed -n '1,/^■■ 미수용 초안 기준/p' "$TMP/impact.log")"; draft_part="$(sed -n '/^■■ 미수용 초안 기준/,$p' "$TMP/impact.log")"
printf '%s\n' "$canon_part" | grep -q '\[초안 있음\]' && printf '%s\n' "$canon_part" | grep -q 'impl: 유효' \
  || { cat "$TMP/impact.log"; fail "R18d: 정본 기준 판정이 초안을 섞거나 초안 존재를 알리지 않음"; }
printf '%s\n' "$draft_part" | grep -q 'impl: 무효' && printf '%s\n' "$draft_part" | grep -q '02-unit: 완료였지만 계약이 바뀌었다' && printf '%s\n' "$draft_part" | grep -q '바뀐 부분: DEC-002/contract' \
  || { cat "$TMP/impact.log"; fail "R18d: 초안 기준 판정이 실제 수용 뒤의 영향(impl 재합의·02 stale)을 보고하지 않음"; }
[ "$(sed -n 2p <<< "$draft_part")" = '  프로젝트 계약 preflight: SKIPPED — CONTRACT_PREFLIGHT_CMD 미설정(통과가 아니다)' ] || fail "R18d: 미설정 preflight 가 초안 기준 절의 둘째 줄에 SKIPPED 로 나오지 않음"
# 실제 수용 뒤 일반 미리 보기와 같은 판정이어야 한다(미리 보기와 수용이 같은 함수 — 초안 기준 절의 제목과 preflight 줄은 뺀다)
contract_fixture_accept "$TMP/repo" "$FID" 1 > /dev/null 2>&1 || fail "R18d: 초안 수용 실패"
rc="$(preview)"; after_accept="$(accepted_preview)" || { cat "$TMP/impact.log"; fail "R18d: 수용 뒤 미리 보기에 사슬 복구 계획이 정확히 한 번 나오지 않음"; }
[ "$(printf '%s\n' "$draft_part" | sed '1,2d')" = "$after_accept" ] || { printf '초안 기준:\n%s\n수용 뒤:\n%s\n' "$draft_part" "$after_accept"; fail "R18d: 초안 기준 미리 보기와 실제 수용 뒤 판정이 다름"; }
pass "R18d(R24): 미수용 초안 — 정본 기준(유효·[초안 있음])과 초안 기준(impl 무효·02 stale·바뀐 DEC)을 분리, 초안 기준 = 실제 수용 뒤 판정, 정본·초안·상태·모델 불변"

# ===== R18e(goal 71 R24): 여러 unit 이 공유하는 레코드를 바꾸는 미수용 초안 — 간접 영향 unit 만 stale, 무관 unit 은 완료 유지, 수용 뒤 판정과 같다 =====
restore_rv
jq '.design.contracts[4].statement = "Units 01 and 02 share the request envelope and its version."' .agent-work/feature-contract.json > "$TMP/draft-shared.json" \
  && contract_fixture_write "$TMP/repo" "$TMP/draft-shared.json" || fail "R18e: 픽스처 — 초안 쓰기 실패"
preflight_on; sum3="$(state_sum)"; rc="$(preview)"; preflight_not_run R18e
cp "$TMP/side/config.good.sh" "$CFG"
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ "$(state_sum)" = "$sum3" ] || { cat "$TMP/impact.log"; fail "R18e: 초안 미리 보기가 모델을 부르거나 상태를 바꿈(rc $rc)"; }
draft_part="$(sed -n '/^■■ 미수용 초안 기준/,$p' "$TMP/impact.log")"
printf '%s\n' "$draft_part" | grep -q '01-unit: 완료였지만 계약이 바뀌었다' && printf '%s\n' "$draft_part" | grep -q '02-unit: 완료였지만 계약이 바뀌었다' \
  && printf '%s\n' "$draft_part" | grep -q '03-unit: 완료 유지' && printf '%s\n' "$draft_part" | grep -q '04-unit: 완료 유지' \
  || { cat "$TMP/impact.log"; fail "R18e: 공유 레코드 초안의 간접 영향(01·02 stale, 03·04 유지)이 보고되지 않음"; }
contract_fixture_accept "$TMP/repo" "$FID" 1 > /dev/null 2>&1 || fail "R18e: 초안 수용 실패"
[ "$(statuses)" = "01=STALE 02=STALE 03=CURRENT 04=CURRENT" ] || fail "R18e: 수용 뒤 상태가 미리 보기와 다름: $(statuses)"
rc="$(preview)"; after_accept="$(accepted_preview)" || { cat "$TMP/impact.log"; fail "R18e: 수용 뒤 미리 보기에 사슬 복구 계획이 정확히 한 번 나오지 않음"; }
[ "$(printf '%s\n' "$draft_part" | sed '1,2d')" = "$after_accept" ] || { printf '초안 기준:\n%s\n수용 뒤:\n%s\n' "$draft_part" "$after_accept"; fail "R18e: 초안 기준 미리 보기와 실제 수용 뒤 판정이 다름"; }
pass "R18e(R24): 공유 레코드 초안 — 간접 영향 unit(01·02)만 stale, 무관 unit(03·04) 완료 유지, 초안 기준 = 수용 뒤 판정, 모델·상태 불변"

# ===== R18f: 여러 unit 에 걸친 결정이 있는 초안 — 직접·전이 unit 과 참조 경로, 초안 기준 = 수용 뒤 판정 =====
restore_rv
rc="$(preview)"; [ "$rc" -eq 0 ] && [ "$(grep -c '^■ 결정의 참조 확산' "$TMP/impact.log")" -eq 1 ] && preview_has '없음 — 모든 결정이 한 unit 안에 있다' || { cat "$TMP/impact.log"; fail "R18f: 한 unit 안의 결정만 있는 정본의 확산 절이 '없음'이 아님"; }
SHARED='.approach.decisions += [{id:"DEC-005", implementation_refs:["IMP-001","IMP-002"], mode:"REQUIRED", category:"CONCURRENCY", contract:"Both units keep one lock order.", basis_refs:["DES-005"], evidence:[], change_refs:[]}]
  | .units[2].dependency_refs = ["DEC-005"]'
SPREAD_LINE='  DEC-005 (REQUIRED): 직접 01-unit, 02-unit / 전이 03-unit (경로 03-unit → DEC-005) / 연결된 다른 unit 의 IMP 01-unit ← IMP-002, 02-unit ← IMP-001'
jq "$SHARED" .agent-work/feature-contract.json > "$TMP/draft-spread.json" && contract_fixture_write "$TMP/repo" "$TMP/draft-spread.json" || fail "R18f: 픽스처 — 초안 쓰기 실패"
sum4="$(state_sum)"; rc="$(preview)"
draft_part="$(sed -n '/^■■ 미수용 초안 기준/,$p' "$TMP/impact.log")"
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ "$(state_sum)" = "$sum4" ] && [ "$(grep -cxF -- "$SPREAD_LINE" "$TMP/impact.log")" -eq 1 ] && grep -qxF -- "$SPREAD_LINE" <<< "$draft_part" && ! grep -qE 'DEC-00[1-4] \(' <<< "$draft_part" \
  || { cat "$TMP/impact.log"; fail "R18f: 초안의 확산(DEC-005 만, 직접·전이·경로)이 초안 기준 절에만 보고되지 않거나 모델·상태가 바뀜(rc $rc)"; }
contract_fixture_accept "$TMP/repo" "$FID" 1 > /dev/null 2>&1 || fail "R18f: 초안 수용 실패"
rc="$(preview)"; after_accept="$(accepted_preview)" || { cat "$TMP/impact.log"; fail "R18f: 수용 뒤 미리 보기에 사슬 복구 계획이 정확히 한 번 나오지 않음"; }
[ "$(sed '1,2d' <<< "$draft_part")" = "$after_accept" ] || { printf '초안 기준:\n%s\n수용 뒤:\n%s\n' "$draft_part" "$after_accept"; fail "R18f: 초안 기준 미리 보기와 실제 수용 뒤 판정이 다름"; }
pass "R18f: 여러 unit 에 걸친 결정만 직접·전이 unit·참조 경로와 함께 보고, 초안 기준 = 수용 뒤 판정, 모델·상태 불변"

# ===== R18g: 완료 unit 하나(01)의 closure 를 바꾸면서 구조 오류가 있는 초안 — 진단 전체와 잠정 영향을 함께 보인다 =====
fresh; touch "$MOCK_STATE/undecided-02"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] && [ -f .agent-work/units/01-unit/done.json ] && [ ! -f .agent-work/units/02-unit/done.json ] || { tail -20 "$TMP/run.log"; fail "R18g: 전제(01 완료·02 진행 중) 실패 (rc $rc/$(reason))"; }
mv .agent-work/doc-gap-resume.json "$TMP/side/doc-gap.r18g.json"   # gap 대기의 소유권 규칙이 아니라 구조 규칙만 보게 한다
jq "$SHARED"' | .approach.decisions[0].contract = "Local naming inside unit 01, reworded."
  | .implementation.points[3].changes = [range(25) | {kind:"EXACT_FILE", path:"src/gone\(.).txt", operation:"DELETE", purpose:"Drop."}]' .agent-work/feature-contract.json > "$TMP/draft-bad.json" \
  && contract_fixture_write "$TMP/repo" "$TMP/draft-bad.json" || fail "R18g: 픽스처 — 초안 쓰기 실패"
preflight_on; sum5="$(state_sum)"; tree5="$(tree_now)"; rc="$(preview)"; preflight_not_run R18g
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ "$(state_sum)" = "$sum5" ] && [ "$(tree_now)" = "$tree5" ] || { cat "$TMP/impact.log"; fail "R18g: 거부된 초안의 미리 보기가 모델을 부르거나 상태를 바꿈(rc $rc)"; }
draft_part="$(sed -n '/^■■ 미수용 초안 기준/,$p' "$TMP/impact.log")"; provisional="$(sed -n '/^■ 잠정/,$p' <<< "$draft_part")"
[ "$(grep -c '^    {"rule":"CHANGE_DELETE_DENIED".*"path":"src/gone' <<< "$draft_part")" -eq 25 ] || { cat "$TMP/impact.log"; fail "R18g: 구조 진단 25건이 모두 보고되지 않음"; }
grep -qxF -- "$SPREAD_LINE" <<< "$provisional" && grep -q '^  01-unit: 완료 — 바뀐 부분: .*DEC-001/contract' <<< "$provisional" && grep -q '^  02-unit: 진행 중 — 바뀐 부분: .*DEC-005' <<< "$provisional" \
  && ! grep -qE '^  0[34]-unit:' <<< "$provisional" || { cat "$TMP/impact.log"; fail "R18g: 확산·closure 가 바뀌는 시작·완료 unit 이 잠정으로 보고되지 않음"; }
pass "R18g: 거부된 초안 — 진단 전체(25건)·참조 확산·closure 가 바뀌는 완료·진행 unit 을 잠정으로 함께 보고, 모델 0회·상태 불변"

# ===== R18h: 형식이 깨진 초안 — 확산·unit 영향은 계산할 수 없음 =====
shape_broken() { # 이름 기대-규칙
  local sum; sum="$(state_sum)"; rc="$(preview)"
  [ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ "$(state_sum)" = "$sum" ] && preview_has "\"rule\":\"$2\"" && preview_has '확산·unit 영향: 계산할 수 없음' && ! preview_has '^■ 잠정' \
    || { cat "$TMP/impact.log"; fail "R18h($1): 진단과 '계산할 수 없음'이 보고되지 않거나 모델·상태가 바뀜(rc $rc)"; }
}
jq 'del(.approach.decisions[0].contract)' .agent-work/feature-contract.json > "$TMP/draft-shape.json" && contract_fixture_write "$TMP/repo" "$TMP/draft-shape.json" || fail "R18h: 픽스처 — 초안 쓰기 실패"
shape_broken '필수 필드 누락' SHAPE_SCHEMA
printf 'units[2]{id\n  broken' > .agent-work/contract-draft.toon
shape_broken 'TOON 해석 불가' '[A-Z_]*'
pass "R18h: 형식이 깨진 초안 — 진단을 보이고 확산·unit 영향은 계산할 수 없음, 모델 0회·상태 불변"

# ===== R10: 미결속 USER_DECISION(전역 입력) 추가 → 영향 없음으로 넘어가지 않고 모델 0회 =====
restore_rv
decision UD-001 '공통 오류 응답 형식은?' '기존 형식 유지'
gate_apply R10
[ "$(statuses)" = "01=IMPACT_REQUIRED 02=IMPACT_REQUIRED 03=IMPACT_REQUIRED 04=IMPACT_REQUIRED" ] || fail "R10: 미결속 USER_DECISION 이 완료 unit 을 IMPACT_REQUIRED 로 만들지 않음: $(statuses)"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CONTRACT_IMPACT_REQUIRED ] && [ ! -s "$MOCK_LOG" ] || { tail -20 "$TMP/run.log"; fail "R10: 전역 결정 변경이 0회 중단이 아님 (rc $rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
jq -e '.global == ["unbound_decisions"] and .local == []' .agent-work/units/01-unit/global-impact.diff >/dev/null || fail "R10: 전역 변경 diff(global-impact.diff)가 바뀐 전역 키를 담지 않음: $(cat .agent-work/units/01-unit/global-impact.diff)"
fp_req="$(jq -r .target_fingerprint .agent-work/unit-contract-impact.request.json)"
[ "${#fp_req}" -eq 64 ] && jq -r '.detail' .agent-work/run-state.json | grep -q "$fp_req" && jq -e '.version==2 and ([.units[].id]==["01-unit","02-unit","03-unit","04-unit"]) and all(.units[]; .status=="IMPACT_REQUIRED")' .agent-work/unit-contract-impact.request.json >/dev/null \
  || fail "R10: 확정 대상 지문이 request 파일·detail 에 없음: $(cat .agent-work/unit-contract-impact.request.json)"
impact '["04-unit"]' '["01-unit"]'   # 일부만 적은 확정 파일은 적용되지 않는다(모델 0회)
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CONTRACT_IMPACT_REQUIRED ] && [ -f .agent-work/unit-contract-impact.json ] && [ ! -s "$MOCK_LOG" ] || fail "R10: 대상 unit 을 빠뜨린 확정 파일이 적용됐거나 모델이 호출됨 (rc $rc/$(reason))"
# R10e: 확정(판단) 뒤 계약이 한 번 더 바뀌면 같은 확정 파일을 적용하지 않는다(모델 0회, 파일 미소비, 완료 체크포인트 불변)
impact '["04-unit"]' '["01-unit","02-unit","03-unit"]'
fp01="$(done_fp 01)"
decision UD-002 '공통 로그 형식은?' 'JSON 한 줄'
gate_apply R10e
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CONTRACT_IMPACT_REQUIRED ] && [ ! -s "$MOCK_LOG" ] || { tail -20 "$TMP/run.log"; fail "R10e: 확정 뒤 계약이 바뀌었는데 옛 확정이 적용됐거나 모델이 호출됨 (rc $rc/$(reason))"; }
[ -f .agent-work/unit-contract-impact.json ] && ! ls .agent-work/unit-contract-impact.used.*.json >/dev/null 2>&1 && [ "$(done_fp 01)" = "$fp01" ] || fail "R10e: 지문이 다른 확정 파일이 소비됐거나 완료 체크포인트가 갱신됨"
jq -r '.detail' .agent-work/run-state.json | grep -q '계약 지문' || fail "R10e: 지문 불일치 사유가 detail 에 없음"
fp_req2="$(jq -r .target_fingerprint .agent-work/unit-contract-impact.request.json)"
[ "$fp_req2" != "$fp_req" ] || fail "R10e: 현재 확정 대상 지문이 갱신되지 않음"
printf '{"version":1,"affected_units":["04-unit"],"unaffected_units":["01-unit","02-unit","03-unit"]}\n' > .agent-work/unit-contract-impact.json
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CONTRACT_IMPACT_REQUIRED ] && [ ! -s "$MOCK_LOG" ] && jq -r '.detail' .agent-work/run-state.json | grep -q 'version 1' || fail "R10e: 지문 없는 version 1 확정 파일이 적용됨 (rc $rc/$(reason))"
one="$(jq -nc --arg fp "$fp_req2" '{version:2, target_fingerprint:$fp, affected_units:["04-unit"], unaffected_units:["01-unit","02-unit","03-unit"]}')"
for body in '' "$one$one"; do
  printf '%s' "$body" > .agent-work/unit-contract-impact.json
  rc="$(run_runner --new-review-attempt)"
  [ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CONTRACT_IMPACT_REQUIRED ] && [ ! -s "$MOCK_LOG" ] && jq -r '.detail' .agent-work/run-state.json | grep -q '정확히 하나가 아님' \
    && [ "$(cat .agent-work/unit-contract-impact.json)" = "$body" ] && ! ls .agent-work/unit-contract-impact.used.*.json >/dev/null 2>&1 \
    || fail "R10e: JSON 값이 하나가 아닌 확정 파일(${#body}바이트)이 적용·소비됐거나 모델이 호출됨 (rc $rc/$(reason))"
done
# 명시 확정(현재 지문으로 다시): 01~03 영향 없음, 04 영향 있음 → 04 만 변경 계약으로 다시 돈다
impact '["04-unit"]' '["01-unit","02-unit","03-unit"]'
fp01="$(done_fp 01)"
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "R10: 영향 확정 뒤 실행이 DONE 이 아님 (rc $rc/$(reason))"; }
[ "$(workers)" = "worker 04-unit" ] || fail "R10: affected 로 확정한 unit 04 만 다시 돌지 않음: $(workers)"
[ ! -f .agent-work/unit-contract-impact.json ] && ls .agent-work/unit-contract-impact.used.*.json >/dev/null 2>&1 || fail "R10: 확정 파일이 소비(.used)되지 않음"
jq -e --arg fp "$fp_req2" '.version==2 and .contract_determinations[0].decision=="unaffected" and .contract_determinations[0].target_fingerprint==$fp' .agent-work/units/01-unit/done.json >/dev/null && [ "$(done_fp 01)" != "$fp01" ] \
  || fail "R10: unaffected unit 의 완료 체크포인트에 확정 기록(대상 지문 포함)·전역 지문 갱신이 없음"
block 04 'CHANGED CONTRACT' | sed -n 2p | jq -e '.global == ["unbound_decisions"]' >/dev/null || fail "R10: affected unit 의 변경 계약에 전역 키 diff 가 없음: $(block 04 'CHANGED CONTRACT')"
uc04="$(block 04 'UNIT CONTRACT')"
grep -q 'UD-001' <<< "$uc04" && grep -q '기존 형식 유지' <<< "$uc04" && grep -q 'UD-002' <<< "$uc04" && grep -q 'JSON 한 줄' <<< "$uc04" \
  || fail "R10: 전역 키 diff 를 받은 unit 의 [UNIT CONTRACT] 에 미결속 사용자 결정(원문 답)이 없음"
[ "$(calls 'validator design')" -eq 0 ] && [ "$(calls 'validator impl')" -eq 1 ] || fail "R10: scope=impl 결정이 design 검증자를 다시 부름: $(paste -sd'|' "$MOCK_LOG")"
pass "R10/R10e: 미결속 USER_DECISION → UNIT_CONTRACT_IMPACT_REQUIRED(모델 0회), 부분·지문 불일치·version 1 확정 거부, 명시 확정 뒤 affected unit 만 재실행([UNIT CONTRACT] 에 미결속 결정)"

# ===== R16: 포맷·계약 버전이 다른 과거 DONE / PASS / APPROVE 를 재사용하지 않는다 =====
restore_rv   # done.json v1 + 스냅샷 없음(이 기능 이전의 산출물)
for u in 01 02 03 04; do
  jq '.version=1 | del(.unit_contract_fingerprint, .contract_local_fingerprint, .contract_global_fingerprint)' ".agent-work/units/$u-unit/done.json" > "$TMP/d.tmp" && cp "$TMP/d.tmp" ".agent-work/units/$u-unit/done.json"
  rm -rf ".agent-work/units/$u-unit/contract" ".agent-work/units/$u-unit/worker-contract.json"
done
( source "$LOADER"; unit_done_valid 01-unit ) && fail "R16: 계약 지문 없는 done.json v1 이 유효로 판정됨"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CONTRACT_IMPACT_REQUIRED ] && [ ! -s "$MOCK_LOG" ] || { tail -20 "$TMP/run.log"; fail "R16: 스냅샷 없는 과거 unit 이 0회 중단이 아님 (rc $rc/$(reason))"; }
jq '.version=2 | .unit_contract_fingerprint="forged"' .agent-work/units/01-unit/done.json > "$TMP/d.tmp" && cp "$TMP/d.tmp" .agent-work/units/01-unit/done.json
( source "$LOADER"; unit_done_valid 01-unit ) && fail "R16: done.json 포맷만 맞춘 위조가 유효로 판정됨"
impact '[]' '["01-unit","02-unit","03-unit","04-unit"]'
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 0 ] && [ -z "$(workers)" ] || { tail -20 "$TMP/run.log"; fail "R16: 사용자가 baseline 을 확정했는데 진행되지 않거나 워커가 재호출됨 (rc $rc/$(reason))"; }
jq -e '.baseline_source=="user-confirmed-unaffected"' .agent-work/units/02-unit/contract/contract.json >/dev/null || fail "R16: 사용자 확정 baseline 의 출처가 기록되지 않음"
( source "$LOADER"; consensus_pass_current design && consensus_pass_current impl && impl_approval_current && all_units_done ) || fail "R16: 전제(현재 계약에서 PASS·APPROVE·DONE 유효) 실패"
sed -i.bak "s/^VALIDATOR_CONTRACT_VERSION=.*/VALIDATOR_CONTRACT_VERSION=$((VC + 1))/" "$RUNTIME_LIB" && rm -f "$RUNTIME_LIB.bak"
( source "$LOADER"; consensus_pass_current design || consensus_pass_current impl || consensus_stage_accepted impl ) && fail "R16: 검증 계약 버전이 바뀌었는데 이전 PASS 가 유효로 판정됨"
cp "$TMP/side/config.good.sh" "$CFG"; cp "$TMP/side/runtime.good.sh" "$RUNTIME_LIB"
sed -i.bak "s/^REVIEWER_CONTRACT_VERSION=.*/REVIEWER_CONTRACT_VERSION=$((RC + 1))/" "$RUNTIME_LIB" && rm -f "$RUNTIME_LIB.bak"
( source "$LOADER"; impl_approval_current ) && fail "R16: 리뷰어 계약 버전이 바뀌었는데 이전 APPROVE 가 유효로 판정됨"
cp "$TMP/side/config.good.sh" "$CFG"; cp "$TMP/side/runtime.good.sh" "$RUNTIME_LIB"
pass "R16: done.json v1·포맷만 맞춘 위조·계약 버전이 다른 PASS/APPROVE 는 재사용되지 않고, 과거 unit 은 명시적 baseline 확정 뒤에만 이어진다"
smoke_case_done impact; fi

grep -q 'CODEX-CALLED' "$MOCK_LOG" && fail "역할 CLI 고정 위반: codex 가 호출됨"
echo "[SMOKE OK] unit 계약 스모크 전체 통과"
rm -rf "$TMP"
