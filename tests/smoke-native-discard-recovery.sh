#!/usr/bin/env bash
# =============================================================
# 버린 native 워커 요청이 있는 사슬 복구 스모크 — 모델 호출 0회(실제 feature-run.sh·브리지·훅 + Agent 흉내 + mock codex). fixture 는 tests/native-worker-common.sh
# 사용법: bash tests/run-smokes.sh smoke-native-discard-recovery
#
# 기준 상태: unit 01~04 완료, 05 의 요청을 실제 discard 명령으로 버림, 그 뒤 02 의 계약이 바뀜
#   R1. 미리 보기 두 번이 같은 계획 ID(모델 0회·원장 불변), 승인 → 활성화 직후 중단 → 재실행: 02 재실행, 03·04 재검증, 05 는 새 요청으로 완료. 옛 시도는 복구 보관본에, 01 의 완료 기록·코드·index 는 그대로
#   R2. 활성화한 뒤 05 차례 전에 버린 요청의 증거가 바뀌면 새 요청 없이 멈춤
#   R3. 활성 복구 중에 버린 요청: 증거가 온전하면 옛 시도를 보관하고 새 요청으로 완료. 발행 기록이 없거나 수용한 결과·답한 질문·추가 시도면 WORKER_OUTCOME_UNCERTAIN(판정 기록 verdict.json 은 BLOCKED_UNSAFE, 나머지 파일은 그대로)
#   R4. 증명되지 않는 시도마다 blocked(unit·시도·사유·근거)를 --json·일반 미리 보기·정지 사유가 같이 내고, 앞서 승인한 계획 ID 는 효과가 없다(새 요청·결과 재사용 0회)
#   R5. 거부가 확인된 요청·결과가 캡처된 요청·발행 횟수와 unit 이 없는 이전 형식의 기록은 계획에 들어간다
#   R6. 끝난 시도 쌍의 증거 지문은 종전 그대로이고, 복구할 것이 없으면 chain_recovery 가 없다
# =============================================================
# smoke-shards: R1 | R4 | R4b | R5
NATIVE_WORKER_UNITS="01-one 02-two 03-three 04-four 05-five"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/native-worker-common.sh"
source "$PROJECT_SRC/tests/case-select.sh"

AW=.agent-work; U5="$AW/units/05-five"; DELIVERED="$AW/worker-delivered.json"; FLAG="$TMP/repo/.claude/ALLOW_CHAIN_RECOVERY"
keep() { mkdir -p "$TMP/states/$1" && cp -Rp "$AW" "$TMP/states/$1/aw" && cp -Rp src "$TMP/states/$1/src" || fail "상태 보관 실패: $1"; }
restore() { rm -rf "$AW" src "$FLAG"; cp -Rp "$TMP/states/$1/aw" "$AW" && cp -Rp "$TMP/states/$1/src" src || fail "상태 복원 실패: $1"; : > "$MOCK_LOG"; : > "$CLI_LOG"; }
sha() { shasum -a 256 "$@" | cut -c1-64; }
preview() { bash "$RUN" --contract-impact --json 2> "$TMP/preview.err"; }
edit() { jq "$2" "$1" > "$TMP/edit.json" && cat "$TMP/edit.json" > "$1" || fail "기록 수정 실패: $1"; }
staged() { git ls-files --stage -v | shasum; }   # 내용만 본다 — index 파일의 stat 정보는 git status 가 새로 고친다
journals() { sha "$AW/feature-contract.json" "$AW/contract-state.json" "$DELIVERED" "$AW"/units/*/done.json "$AW"/native-agent/requests/*.json; ls "$AW/native-agent/abandoned"; staged; GIT_OPTIONAL_LOCKS=0 git status --porcelain; }
quiet() { [ ! -s "$CLI_LOG" ] && [ ! -s "$MOCK_LOG" ] || fail "$1: 모델이나 테스트가 불림: $(cat "$CLI_LOG" "$MOCK_LOG")"; }

# ---- 기준 상태 ----
run
for n in 01 02 03 04; do
  [ "$RC" = 42 ] && [ "$(req_get '.slot')" = "WORKER|$(tr ' ' '\n' <<< "$NATIVE_WORKER_UNITS" | grep "^$n-")|worker" ] || fail "준비: unit $n 요청이 아님(rc $RC)"
  SIM_SIDE="echo 'worker $n' >> src/u$n.txt" sim_agent "$DONE_JSON" || fail "준비: unit $n dispatch 실패"
  run
done
expect_req 05-five worker RESUME "준비/unit05"
ID5="$(req_get '.request_id')"; REQ5="$AW/native-agent/requests/$ID5.json"; PTR5="$AW/native-agent/abandoned/$ID5.pending.json"; LABEL5="$(jq -r .label "$REQ5")"
discard
jq -e --arg l "$LABEL5" '.calls[$l] | .unit == "05-five" and .issued == 1' "$DELIVERED" >/dev/null || fail "준비: 발행 기록에 unit·발행 횟수가 없음: $(jq -c --arg l "$LABEL5" '.calls[$l]' "$DELIVERED")"
keep clean
DEC2="$(jq -r '[.approach.decisions[] | select(.implementation_refs | index("IMP-002"))][0].id' "$AW/feature-contract.json")"
jq --arg d "$DEC2" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " Changed after implementation."' "$AW/feature-contract.json" > "$TMP/changed.json"
contract_accept_file "$TMP/changed.json"; consensus_pass
keep base
p1="$(preview)"; KID="$(jq -r '.chain_recovery.plan_id // empty' <<< "$p1")"; [ "${#KID}" = 64 ] || fail "준비: 복구 계획이 없음: $p1 / $(cat "$TMP/preview.err")"

if smoke_case R1; then   # R1·R2·R3 은 R1 이 만든 상태를 이어 쓴다
# ---- R1 ----
restore base; before="$(journals)"
p1="$(preview)"; p2="$(preview)"
[ "$(jq -r '.chain_recovery.plan_id' <<< "$p1")" = "$KID" ] && [ "$(jq -r '.chain_recovery.plan_id' <<< "$p2")" = "$KID" ] && [ "$(jq -r .verdict <<< "$p1")" = NO_CANDIDATE ] || fail "R1: 같은 계획 ID 두 번이 아님: $p1 / $p2 / $(cat "$TMP/preview.err")"
[ "$(jq -c '[.chain_recovery.plan.units[].action]' <<< "$p1")" = '["preserve","rerun","revalidate","revalidate","resume"]' ] || fail "R1: 계획이 다름: $(jq -c '.chain_recovery.plan.units' <<< "$p1")"
bash "$RUN" --contract-impact > "$TMP/preview.txt" 2>&1; grep -qF "사슬 복구 계획 $KID" "$TMP/preview.txt" || fail "R1: 일반 미리 보기에 같은 계획이 없음"
[ "$(journals)" = "$before" ] || fail "R1: 미리 보기가 기록을 바꿈"; quiet "R1 미리 보기"
index_before="$(staged)"; done1="$(sha "$AW/units/01-one/done.json")"; code_before="$(sha src/u01.txt src/u03.txt src/u04.txt)"; retired="$(sha "$U5/worker-before.tree")"
printf '%s\n' "$KID" > "$FLAG"
export FEATURE_CHAIN_RECOVERY_FAULT=after-activate; run; unset FEATURE_CHAIN_RECOVERY_FAULT
[ "$RC" = 97 ] && [ -f "$AW/recovery/active.json" ] && [ ! -e "$FLAG" ] || fail "R1: 활성화 직후 중단이 아님(rc $RC)"
quiet "R1 활성화"
run; expect_req 02-two worker RESUME "R1/unit02"
SIM_SIDE="echo 'worker 02 again' >> src/u02.txt" sim_agent "$DONE_JSON" || fail "R1: unit02 dispatch 실패"
keep two-ready
run; expect_req 05-five worker RESUME "R1/unit05"
ID5B="$(req_get '.request_id')"; [ "$ID5B" != "$ID5" ] || fail "R1: unit05 가 새 요청이 아님"
[ "$(sort "$MOCK_LOG" | paste -sd'|' -)" = 'test-02|test-03|test-04' ] || fail "R1: 02 의 테스트와 03·04 의 재검증이 한 번씩이 아님: $(cat "$MOCK_LOG")"
DIR5="$AW/recovery/approved/$KID/results/05-five"
[ "$(sha "$DIR5/retired/worker-before.tree")" = "$retired" ] || fail "R1: 버린 시도가 복구 보관본에 없음"
keep five-pending
SIM_SIDE="echo 'worker 05' >> src/u05.txt" sim_agent "$DONE_JSON" || fail "R1: unit05 dispatch 실패"
run; [ "$RC" = 0 ] && [ "$(status)" = DONE ] && [ -f "$AW/recovery/approved/$KID/finished" ] || fail "R1: 복구가 DONE 으로 끝나지 않음(rc $RC, $(status)/$(reason))"
[ "$(staged)" = "$index_before" ] && [ "$(sha "$AW/units/01-one/done.json")" = "$done1" ] && [ "$(sha src/u01.txt src/u03.txt src/u04.txt)" = "$code_before" ] || fail "R1: 보존 대상의 코드·index·완료 기록이 바뀜"
[ "$(jq -r '.state' "$REQ5")" = ABANDONED ] && [ "$(req_count)" = 7 ] || fail "R1: 요청 수가 다름(5 + 02 재실행 + 05 새 요청 = 7, 실제 $(req_count))"
! grep -q '^claude\|codex WORKER\|validator' "$CLI_LOG" || fail "R1: 예정에 없는 모델 호출: $(cat "$CLI_LOG")"
pass "R1. 버린 시도가 있는 복구 계획 → 승인·중단·재실행 → 05 는 새 요청으로 완료, 보존 대상 불변"

# ---- R2 ----
restore two-ready; edit "$REQ5" '.note = "changed after approval"'; n="$(req_count)"
run; [ "$RC" = 2 ] && [ "$(reason)" = UNIT_CHECKPOINT_CHAIN_STALE ] && [ "$(req_count)" = "$n" ] && [ ! -e "$ND/pending.json" ] || fail "R2: 바뀐 증거로 멈추지 않음(rc $RC, $(reason), 요청 $(req_count)/$n)"
restore two-ready; edit "$REQ5" '.state = "PREPARED"'
run; [ "$RC" = 2 ] && [ "$(reason)" = UNIT_CHECKPOINT_CHAIN_STALE ] && grep -q DISCARD_RECORD_ "$AW/run-state.json" && [ "$(req_count)" = "$n" ] || fail "R2: 무효가 된 증거의 사유가 없음(rc $RC, $(jq -r .detail "$AW/run-state.json"))"
pass "R2. 활성화 뒤 바뀐 증거 → 05 차례에 새 요청 없이 정지"

# ---- R3 ----
restore five-pending; discard; keep five-discarded; n="$(req_count)"; REQ5B="$AW/native-agent/requests/$ID5B.json"; before5="$(sha "$U5/worker-before.tree")"
run; expect_req 05-five worker RESUME "R3/증명된 discard"
[ "$(req_get '.request_id')" != "$ID5B" ] && [ "$(req_count)" = "$((n + 1))" ] || fail "R3: 새 요청이 아님"
[ "$(sha "$DIR5/discarded/$ID5B/worker-before.tree")" = "$before5" ] || fail "R3: 버린 시도가 요청 ID 로 보관되지 않음"
quiet "R3 새 요청"
SIM_SIDE="echo 'worker 05' >> src/u05.txt" sim_agent "$DONE_JSON" || fail "R3: unit05 dispatch 실패"
run; [ "$RC" = 0 ] && [ "$(status)" = DONE ] && [ -f "$AW/recovery/approved/$KID/finished" ] && [ "$(req_count)" = "$((n + 1))" ] || fail "R3: 복구가 DONE 으로 끝나지 않음(rc $RC, $(status)/$(reason), 요청 $(req_count))"
listing5() { find "$DIR5" ! -path "$DIR5/verdict.json" | LC_ALL=C sort; }   # 정지가 남기는 판정 기록 한 파일만 빼고 본다
uncertain() { # 이름 변경-명령 [detail 사유]
  local before; restore five-discarded; eval "$2"; before="$(journals; sha "$U5/before.tree" "$U5/worker-before.tree" src/*.txt; listing5)"
  run; [ "$RC" = 2 ] && [ "$(reason)" = WORKER_OUTCOME_UNCERTAIN ] && [ "$(req_count)" = "$n" ] && [ ! -e "$ND/pending.json" ] || fail "R3 $1: 멈추지 않음(rc $RC, $(reason))"
  [ -z "${3:-}" ] || grep -q "$3" "$AW/run-state.json" || fail "R3 $1: 사유 $3 가 없음: $(jq -r .detail "$AW/run-state.json")"
  [ "$(journals; sha "$U5/before.tree" "$U5/worker-before.tree" src/*.txt; listing5)" = "$before" ] || fail "R3 $1: 정지가 파일을 바꿈"
  jq -e '.verdict == "BLOCKED_UNSAFE" and .unit == "05-five" and .model_call_allowed == false' "$DIR5/verdict.json" >/dev/null || fail "R3 $1: 판정 기록이 BLOCKED_UNSAFE 가 아님: $(cat "$DIR5/verdict.json" 2>&1)"
  quiet "R3 $1"
}
uncertain "발행 기록 없음" 'edit "$DELIVERED" "del(.calls[\"$(jq -r .label "$REQ5B")\"])"' CALL_RECORD_MISSING
uncertain "수용한 결과" 'echo receipt > "$DIR5/accepted-worker"'
uncertain "답한 질문" 'edit "$REQ5B" ".pre_state.answered_gap_binding = \"event:binding:worker\""'
uncertain "마지막 실패 뒤의 추가 시도" 'echo "$KID" > "$DIR5/late.ready"'
pass "R3. 활성 복구 중 버린 요청: 증명되면 보관하고 새 요청으로 완료, 아니거나 첫 워커 요청이 아니면 WORKER_OUTCOME_UNCERTAIN"

smoke_case_done R1; fi

reissue() { # label unit
  ( source "$LOADER" && delivery_record_issue "$DELIVERED" "$1" feature-worker '{"base":null,"omit":[],"changed":[],"withdrawn":[],"extras":null}' '[]' "$2" ) || fail "발행 기록 실패: $1"
}

# ---- R4 ----
# R4 는 두 묶음으로 돈다(한 묶음의 CPU 시간을 한도 안에 두려는 것) — 사례마다 기준 상태로 되돌리므로 서로 독립이다
blocked() { # 이름 사유 unit 시도 [preview] — 지금 상태(restore base 뒤 변경)의 판정
  local out before n; before="$(journals)"; n="$(req_count)"
  out="$(preview)"
  jq -e --arg r "$2" --arg u "$3" --arg a "$4" '.verdict == "NO_CANDIDATE" and (.chain_recovery | keys) == ["blocked"] and (.chain_recovery.blocked
      | keys == ["attempt","evidence","reason","unit"] and .reason == $r and (.unit // "") == $u and (.attempt // "") == $a
        and (.evidence | length > 0 and all(.[]; type == "string" and startswith(".agent-work/"))))' <<< "$out" >/dev/null || fail "R4 $1: blocked 가 다름: $out $(cat "$TMP/preview.err")"
  bash "$RUN" --contract-impact > "$TMP/preview.txt" 2>&1; grep -qF "만들 수 없음: $2 " "$TMP/preview.txt" || fail "R4 $1: 일반 미리 보기에 $2 가 없음: $(tail -5 "$TMP/preview.txt")"
  [ "$(journals)" = "$before" ] || fail "R4 $1: 미리 보기가 기록을 바꿈"
  if [ "${5:-}" != preview ]; then
    printf '%s\n' "$KID" > "$FLAG"; run
    [ "$RC" = 2 ] && [ "$(reason)" = UNIT_CHECKPOINT_CHAIN_STALE ] && jq -r .detail "$AW/run-state.json" | grep -qF "만들 수 없음: $2 " || fail "R4 $1: 정지 사유에 $2 가 없음(rc $RC, $(reason)): $(jq -r .detail "$AW/run-state.json")"
    [ -f "$FLAG" ] && [ ! -e "$AW/recovery/active.json" ] || fail "R4 $1: 앞서 승인한 계획이 적용됨"
  fi
  [ "$(req_count)" = "$n" ] && [ ! -e "$U5/worker-result.json" ] && [ ! -e "$U5/done.json" ] || fail "R4 $1: 새 요청을 내거나 결과를 재사용함"
  quiet "R4 $1"
}
case_of() { restore base; eval "$3"; blocked "$1" "$2" 05-five worker; }   # 이름 사유 변경-명령
slot_to() { edit "$REQ5" ".slot = \"$1\""; edit "$PTR5" ".slot = \"$1\""; }
if smoke_case R4; then
case_of "before 단독" DISCARD_RECORD_MISSING 'mv "$PTR5" "$TMP/ptr"; mv "$REQ5" "$TMP/req"'
case_of "보관 포인터 없음" DISCARD_RECORD_MISSING 'mv "$PTR5" "$TMP/ptr"'
case_of "요청 없음" DISCARD_RECORD_MISSING 'mv "$REQ5" "$TMP/req"'
case_of "다른 unit" DISCARD_RECORD_MISSING 'slot_to "WORKER|04-four|worker"'
case_of "다른 태그" DISCARD_RECORD_MISSING 'slot_to "WORKER|05-five|test-fix-01"'
case_of "포인터의 요청 ID" DISCARD_RECORD_MISMATCH 'edit "$PTR5" ".request_id = \"native-other\""'
case_of "포인터의 경로" DISCARD_RECORD_MISMATCH 'edit "$PTR5" ".request_path = \"/elsewhere/$ID5.json\""'
case_of "버리지 않은 요청" DISCARD_RECORD_MISMATCH 'edit "$REQ5" ".state = \"DISPATCHED\""'
case_of "다른 역할" DISCARD_RECORD_MISMATCH 'edit "$REQ5" ".role = \"FIXER\""'
case_of "다른 worktree" DISCARD_RECORD_MISMATCH 'edit "$REQ5" ".worktree_root = \"$TMP\""'
case_of "다른 피처" DISCARD_RECORD_MISMATCH 'edit "$REQ5" ".feature_id = \"other\""'
case_of "읽을 수 없는 포인터" STATE_UNREADABLE 'echo "{" > "$PTR5"'
case_of "링크된 요청" STATE_UNREADABLE 'mv "$REQ5" "$TMP/req"; ln -s "$TMP/req" "$REQ5"'
case_of "다른 호출 전 tree" TREE_MISMATCH 'cat "$AW/units/01-one/before.tree" > "$U5/worker-before.tree"'
case_of "저장된 호출 전 상태" TREE_MISMATCH 'edit "$REQ5" ".pre_state.before_tree = \"$(cat "$AW/units/01-one/before.tree")\""'
pass "R4. 기록·요청·호출 전 상태가 어긋난 시도는 같은 사유로 막히고 승인·새 요청·결과 재사용 없음"
smoke_case_done R4; fi

if smoke_case R4b; then
case_of "unit 범위 밖 차이" TREE_MISMATCH 'cat "$AW/units/04-four/before.tree" > "$U5/before.tree"'
case_of "잔여 변경" WORKTREE_CHANGED 'echo leftover >> src/u05.txt'
case_of "아직 돌 수 있는 요청" REQUEST_MAY_BE_RUNNING 'edit "$REQ5" ".abandoned_from_state = \"DISPATCHED\" | .abandoned_dispatch_evidence = {verdict:\"UNKNOWN\", detail:\"d\"}"'
case_of "판정 없는 이전 요청" REQUEST_MAY_BE_RUNNING 'edit "$REQ5" ".abandoned_from_state = \"DISPATCHING\""'
case_of "발행 기록에 없는 label" CALL_RECORD_MISSING 'edit "$DELIVERED" "del(.calls[\"$LABEL5\"])"'
case_of "발행 기록에 없는 더 새 요청" REQUEST_MAY_BE_RUNNING 'for d in requests:json abandoned:pending.json; do cp "$ND/${d%:*}/$ID5.${d#*:}" "$ND/${d%:*}/native-newer.${d#*:}"; edit "$ND/${d%:*}/native-newer.${d#*:}" ".request_id = \"native-newer\" | .request_path |= sub(\"[^/]+$\"; \"native-newer.json\")"; done
  edit "$ND/requests/native-newer.json" ".label = \"worker-20991231-235959\" | .abandoned_from_state = \"DISPATCHED\""'
case_of "발행 기록에 없고 label 이 더 앞선 새 요청" CALL_RECORD_MISSING 'for d in requests:json abandoned:pending.json; do cp "$ND/${d%:*}/$ID5.${d#*:}" "$ND/${d%:*}/native-newer.${d#*:}"; edit "$ND/${d%:*}/native-newer.${d#*:}" ".request_id = \"native-newer\" | .request_path |= sub(\"[^/]+$\"; \"native-newer.json\")"; done
  edit "$ND/requests/native-newer.json" ".label = \"worker-19990101-000000\""'
case_of "발행 기록 없음" CALL_RECORD_MISSING 'mv "$DELIVERED" "$TMP/delivered"; echo "{}" > "$DELIVERED"'
case_of "같은 tree 의 새 시도" LATER_ATTEMPT 'reissue worker-20991231-235959 05-five'
case_of "같은 tree·같은 label 의 새 시도" LATER_ATTEMPT 'reissue "$LABEL5" 05-five'
case_of "unit 을 모르는 뒤 호출" LATER_ATTEMPT 'reissue worker-20991231-235959 ""'
restore base; cat "$U5/worker-before.tree" > "$U5/test-fix-01-before.tree"; blocked "끝나지 않은 test-fix" TEST_FIX_UNFINISHED 05-five test-fix-01
restore base; mv "$U5/worker-before.tree" "$TMP/wb"; blocked "호출 기록 없는 시작 tree" DISCARD_RECORD_MISSING 05-five ""
restore base; mv "$AW/units/03-three/done-tree.json" "$TMP/dt"; ln -s "$TMP/dt" "$AW/units/03-three/done-tree.json"; blocked "링크된 완료 증거" COMPLETION_EVIDENCE_INVALID 03-three ""
restore base; edit "$REQ5" '.state = "PREPARED"'; mv "$PTR5" "$ND/pending.json"; blocked "살아 있는 요청" REQUEST_PENDING 05-five worker preview
restore base; jq -n '{version:2, next_step:"WAITING_USER", unit_id:"05-five", origin:"worker", gaps:[]}' > "$AW/doc-gap-resume.json"; blocked "열린 질문" QUESTION_PENDING 05-five "" preview
pass "R4b. 잔여 변경·살아 있을 수 있는 요청·발행 기록·뒤 시도·열린 질문도 같은 사유로 막히고 승인·새 요청·결과 재사용 없음"
smoke_case_done R4b; fi

if smoke_case R5; then   # R6 까지
# ---- R5 ----
planned() { # 이름
  local out; out="$(preview)"
  jq -e '.chain_recovery.plan.units[4] | .action == "resume" and (.prior_evidence | test("^[0-9a-f]{64}$"))' <<< "$out" >/dev/null || fail "$1: 계획에 들어가지 않음: $out"
  quiet "$1"
}
restore base; edit "$REQ5" '.abandoned_from_state = "DISPATCHING" | .abandoned_dispatch_evidence = {verdict:"DENIED", detail:"d"}'; planned "R5 거부 확인"
# 캡처의 존재만으로 종료를 증명하지 않는다. 요청에 결속된 실제 훅의 필드를 갖춘 모의 기록을 사용한다.
restore base; edit "$REQ5" '.abandoned_from_state = "RESULT_READY"'
CAP5="$AW/native-agent/results/$ID5.capture.json"
echo '{}' > "$CAP5"
out="$(preview)"
jq -e '.verdict == "NO_CANDIDATE" and .chain_recovery.blocked.reason == "STATE_UNREADABLE" and .chain_recovery.blocked.unit == "05-five"' <<< "$out" >/dev/null || fail "R5: 빈 캡처를 종료 근거로 수용: $out"
quiet "R5 빈 캡처"
jq '{version:1, request_id:.request_id, agent_id:(.post_tool.agent_id // .resume_agent_id), session_id:.owner_session_id, dispatch_sha256_observed:.dispatch_sha256}' "$REQ5" > "$CAP5"
jq -e '.agent_id | type == "string" and length > 0' "$CAP5" >/dev/null || fail "R5: 캡처 fixture 에 agent 식별자 없음"
planned "R5 결속된 결과 캡처"
restore base; edit "$DELIVERED" 'del(.calls[].unit, .calls[].issued)'; planned "R5 이전 형식"
restore base; reissue worker-20991231-235959 02-two; planned "R5 다른 unit 의 뒤 호출"
pass "R5. 끝났음이 확인된 요청과 이전 형식의 기록은 계획에 들어간다"

# ---- R6 ----
restore base; cat "$U5/worker-before.tree" > "$U5/worker-after.tree"
h() { sha "$1" | tr -d '\n'; }
want="$({ h "$U5/before.tree"; printf '\0worker\0'; h "$U5/worker-before.tree"; printf '\0'; h "$U5/worker-after.tree"; printf '\0missing\0'; } | shasum -a 256 | cut -c1-64)"
[ "$(preview | jq -r '.chain_recovery.plan.units[4].prior_evidence')" = "$want" ] || fail "R6: 끝난 쌍의 증거 지문이 종전과 다름"
restore clean; [ "$(preview | jq -c 'keys, .verdict' | paste -sd' ' -)" = '["verdict","version"] "NO_CANDIDATE"' ] || fail "R6: 복구할 것이 없는데 chain_recovery 가 있음: $(preview)"
mv "$PTR5" "$TMP/ptr"; [ "$(preview | jq -c 'has("chain_recovery")')" = false ] || fail "R6: 사슬이 낡지 않았는데 증명 없는 시도를 복구 사유로 냄"
bash "$RUN" --contract-impact > "$TMP/preview.txt" 2>&1; ! grep -q '사슬 복구 계획' "$TMP/preview.txt" || fail "R6: 일반 미리 보기에 복구 안내가 나옴"
pass "R6. 끝난 쌍의 지문 유지, 복구할 것이 없으면 chain_recovery 없음"
smoke_case_done R5; fi
