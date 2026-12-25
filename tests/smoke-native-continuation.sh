#!/usr/bin/env bash
# =============================================================
# native 자동 재개(continuation) 스모크 (모델 호출 0회 — 실제 feature-run.sh + 훅 + scripts/native-continuation.sh, 훅 입력·Agent 전사 fixture)
# 파일 경로: tests/smoke-native-continuation.sh
# 사용법: bash tests/run-smokes.sh smoke-native-continuation
#
# 불변식: 결과가 준비된(RESULT_READY) 요청은 완료 알림·추가 사용자 입력·테스트의 러너 재실행 없이 런타임 감시자가 같은 피처의 일반 재개 명령으로 한 번 이어 간다.
#         알림·감시자·상태 기록이 실패하면 조용히 기다리지 않고 유한 시간 안에 원인과 함께 멈추며, 요청·결과를 재전송·원복하지 않는다.
# "메인 세션 + Claude Code" 는 sim_agent 가 흉내 낸다(tests/smoke-native-pipeline.sh 와 같은 fixture). 시간 설정은 짧게 줄인다(FEATURE_CONTINUATION_POLL_SEC=0.2 등).
# 사례
#   C1. R01·R02·R15·R16 — 첫 실행 한 번 뒤 검증자×2·워커·리뷰어 R1·수정자·리뷰어 R2(SendMessage 재개) → DONE. 테스트 재실행 0회, 요청·소비 각 1회, 깨우기 훅 exit 2.
#   C2. 대조군 — manual 이면 같은 결과가 소비되지 않는다(C1 의 진행이 감시자 덕임을 확인).
#   C3. R03·R04 — RESULT_READY 뒤 시작한 감시자, 늦은·중복 이벤트.
#   C4. R17·R05 — 캡처 전 재실행(같은 요청·같은 감시자), 늦은 캡처 뒤 자동 재개, 수동 재실행과의 경쟁.
#   C5. R08 — 캡처 뒤 요청 state 기록 실패 → 거짓 CAPTURED 없음, CAPTURE_STATE_INCONSISTENT 로 유한 중단.
#   C6. R06·R09·R11·R12·R13·R14 — 대기 상한·미dispatch 진단·다음 입력 알림·취소·세션 종료·감시자 상실·교차 세션·기록 없는 dispatch.
#   C7. 감시자 시작 실패 → dispatch 안내 없이 NATIVE_CONTINUATION_UNAVAILABLE.
#   C8. R05 — 결과 준비 때 다른 러너가 락을 쥐면 재개 없이 기다렸다가 락이 풀리면 1회 재개(경합을 횟수로 포기하지 않는다).
#   C9. R27 — 재개 러너의 환경은 처음 실행이 받은 값(러너가 export 로 바꾼 FEATURE_PROJECT_ROOT 등을 물려받지 않는다).
#   C10. 깨우기 exit 2 는 전달 확인이 아니다 — 다음 입력 알림이 한 번 더 보여 주고, 다음 요청이 dispatch 됐으면(전달 확인) 건너뛴다.
#   C11. 훅은 감시 기록을 쓰지 않는다(전달 흔적은 .wake.json/.notice.json) — 감시자 기록과 읽기-수정-쓰기 경쟁이 없다.
#   C12. 락 대기(RESUMING) 중 취소 → 락이 풀려도 재개하지 않는다(CANCELLED, 요청 RESULT_READY 보존).
#   C13. 원본 색인 실패 → 감시자를 띄우지 않고 실패, 재시도·감시자 재사용(REUSED) 때 색인이 생긴다.
#   C14. --worktree(상대 경로)로 띄운 실행의 자동 재개는 같은 worktree 에서 뜬다(재개 인자 결속), 재개 러너는 락 뒤 요청을 대조한다.
#   C15. 재개 직전 확인을 통과한 뒤·러너를 띄우기 전 취소 → 실행 직전 재검사로 러너를 띄우지 않는다(CANCELLED), cancel 은 보장 불가를 안내한다.
#   C16~C23(전달 envelope·깨우기 대기 예산·재개 러너의 락)은 tests/smoke-native-continuation-delivery.sh 에 있다.
# 실제 Claude Code 의 asyncRewake 유휴 세션 깨우기는 이 fixture 로 증명하지 않는다(훅의 exit 2·stderr 계약까지만 본다).
# 분할: 아래 묶음마다 run-smokes 의 작업 하나(tests/case-select.sh). 앞 사례의 요청·기록을 읽는 C2→C3·C8→C9·C15→C13 은 같은 묶음이다.
#   C10·C11 은 한 본문이 함께 검사하므로 같은 묶음이고, 둘 중 하나만 골라도 그 본문이 돌며 고른 사례를 기록한다.
#   사례 사이에 쓰는 함수·변수 정의는 묶음 밖(공용 준비)에 둔다. R29(승인 플래그 무변경)와 고아 감시자 검사는 어느 묶음이든 끝에 돈다.
#   묶음마다 준비(스킬 복사·계약 수용·합의)를 다시 하므로 파일 순서대로 둘~넷씩 묶는다(각 사례는 혼자서도 통과한다 — 2026-12-15 확인).
# 공용 준비: tests/native-continuation-fixture.sh
# smoke-shards: C1 | C2 C3 C4 | C5 C6 C7 | C8 C9 C10 C11 | C12 C15 C13 C14
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/native-continuation-fixture.sh"

if smoke_case C1; then
# ================= C1. R01·R02·R16 — 첫 실행 한 번 뒤 검증자×2 → 워커 → 리뷰어 R1 → 수정자 → 리뷰어 R2(SendMessage 재개) → DONE 까지 테스트의 재실행 0회 =================
RUN_MODE=auto run; expect_req VALIDATOR "|design-validator-round-01" NEW "C1/design 검증자"
r1="$(rid_now)"; wait_phase "$r1" WAIT_NATIVE "C1/감시 시작"; note_supervisor "$r1"
grep -q 'STARTED request=' "$TMP/run.log" || fail "C1: 러너 출력에 감시자 시작 기록이 없음"
grep -q '자동으로 재개한다' "$TMP/run.log" && ! grep -q '완료 알림(또는 foreground 완료)을 받은 뒤 같은 feature-run 명령을 재실행' "$TMP/run.log" \
  || fail "C1: dispatch 안내가 자동 재개 대신 완료 알림 뒤 재실행을 요구함"
[ "$(grep -n 'STARTED request=' "$TMP/run.log" | head -1 | cut -d: -f1)" -lt "$(grep -n 'FEATURE-NATIVE-DISPATCH' "$TMP/run.log" | head -1 | cut -d: -f1)" ] \
  || fail "C1: 감시자 시작 확인보다 dispatch 한 줄이 먼저 출력됨"
"$WAKE" < <(post_payload "$r1") 2> "$TMP/wake1.err" & wake_pid=$!
sim_agent "$PASS_JSON" || fail "C1: design 검증자 dispatch 실패"
wait_phase "$r1" "TERMINAL|STOPPED" "C1/design 검증자 결과 뒤 자동 재개"
[ "$(outcome_of "$r1")" = NEXT_NATIVE ] || fail "C1: design 검증자 뒤 자동 재개 결과가 NEXT_NATIVE 가 아님: $(jq -c '.outcome' "$(rec_of "$r1")")"
jq -e '(.resume.started_epoch - .resume.observed_ready_epoch) <= 10 and .resume.attempt == 1 and .resume.argv == []' "$(rec_of "$r1")" >/dev/null \
  || fail "C1: RESULT_READY → 재개 시작이 10s 를 넘거나 재개가 두 번 / 인자 변경: $(jq -c '.resume' "$(rec_of "$r1")")"
wait "$wake_pid"; wrc=$?
[ "$wrc" = 2 ] && grep -q 'NEXT_NATIVE' "$TMP/wake1.err" && grep -q 'FEATURE-NATIVE-DISPATCH .*impl\|FEATURE-NATIVE-DISPATCH' "$TMP/wake1.err" \
  || fail "C1: 깨우기 훅이 exit 2 + 다음 dispatch 를 전달하지 않음 (rc $wrc): $(head -5 "$TMP/wake1.err")"
check_next_envelope "$r1" "$(cat "$TMP/wake1.err")" "C1(C07/NEW 깨우기)" Agent
notice_out="$(jq -n '{hook_event_name:"UserPromptSubmit", session_id:"sess-main"}' | CLAUDE_PROJECT_DIR="$TMP/repo" "$NOTICE")"
[ "$(printf '%s\n' "$notice_out" | sed -n '/^\[FEATURE-ENVELOPE v1\]/,/^  기록:/p')" = "$(cat "$TMP/wake1.err")" ] && printf '%s' "$notice_out" | grep -q '깨우기 전달 시도됨' \
  || fail "C1(C07/알림): 다음 입력 알림이 깨우기와 같은 envelope(시도 표시)이 아님: $notice_out // $(cat "$TMP/wake1.err")"
check_next_envelope "$r1" "$notice_out" "C1(C07/NEW 알림)" Agent
expect_req_auto VALIDATOR "|impl-validator-round-01" NEW "C1/impl 검증자"
r2="$(rid_now)"; wait_phase "$r2" WAIT_NATIVE "C1/impl 감시"; note_supervisor "$r2"
sim_agent "$PASS_JSON" || fail "C1: impl 검증자 dispatch 실패"
wait_phase "$r2" "TERMINAL|STOPPED" "C1/impl 검증자 뒤"; [ "$(outcome_of "$r2")" = NEXT_NATIVE ] || fail "C1: impl 뒤 NEXT_NATIVE 아님: $(outcome_of "$r2")"
expect_req_auto WORKER "01-core|worker" NEW "C1/워커"
r3="$(rid_now)"; wait_phase "$r3" WAIT_NATIVE "C1/워커 감시"; note_supervisor "$r3"
SIM_SIDE='echo "worker line" >> src/a.txt' sim_agent "$DONE_JSON" || fail "C1: 워커 dispatch 실패"
wait_phase "$r3" "TERMINAL|STOPPED" "C1/워커 뒤"; [ "$(outcome_of "$r3")" = NEXT_NATIVE ] || fail "C1: 워커 뒤 NEXT_NATIVE 아님: $(jq -c '.outcome' "$(rec_of "$r3")")"
expect_req_auto REVIEWER "|impl-review-a01-round-01" NEW "C1/리뷰어 R1"
r4="$(rid_now)"; wait_phase "$r4" WAIT_NATIVE "C1/리뷰어 감시"; note_supervisor "$r4"
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C1: 리뷰어 R1 dispatch 실패"; reviewer_agent="$SIM_LAST_AGENT"
wait_phase "$r4" "TERMINAL|STOPPED" "C1/리뷰어 R1 뒤"; expect_req_auto FIXER "|impl-fix-a01-round-01" NEW "C1/수정자"
# R15: 수정자 → 리뷰어 전환에서 완료 알림 영구 누락(테스트는 알림도 재실행도 보내지 않는다)
r5="$(rid_now)"; wait_phase "$r5" WAIT_NATIVE "C1/수정자 감시"; note_supervisor "$r5"
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C1: 수정자 dispatch 실패"
wait_phase "$r5" "TERMINAL|STOPPED" "C1/수정자 뒤"; [ "$(outcome_of "$r5")" = NEXT_NATIVE ] || fail "C1(R15): 수정자 뒤 다음 리뷰 요청이 자동으로 발행되지 않음: $(jq -c '.outcome' "$(rec_of "$r5")")"
expect_req_auto REVIEWER "|impl-review-a01-round-02" RESUME "C1/리뷰어 R2"
[ "$(req_get '.resume_agent_id')" = "$reviewer_agent" ] || fail "C1: 리뷰어 R2 가 같은 Agent 재개가 아님"
"$WAKE" < <(post_payload "$r5") 2> "$TMP/wake5.err"; wrc=$?
[ "$wrc" = 2 ] || fail "C1(C07/RESUME): 끝난 감시의 깨우기가 exit 2 가 아님 ($wrc)"
check_next_envelope "$r5" "$(cat "$TMP/wake5.err")" "C1(C07/RESUME 깨우기)" SendMessage
printf '%s' "$(cat "$TMP/wake5.err")" | grep -qF "to: $reviewer_agent " || fail "C1(C07/RESUME): SendMessage 대상이 결속된 리뷰어가 아님"
# R16: SendMessage 재개 → hand-back 캡처 → 사용자 입력 0회로 결과 소비
r6="$(rid_now)"; wait_phase "$r6" WAIT_NATIVE "C1/리뷰어 R2 감시"; note_supervisor "$r6"
sim_agent "$APPROVE_JSON" || fail "C1: 리뷰어 R2 dispatch 실패"
wait_phase "$r6" "TERMINAL|STOPPED" "C1/리뷰어 R2 뒤"
[ "$(outcome_of "$r6")" = RUNNER_EXIT_0 ] && [ "$(status)" = DONE ] || fail "C1(R16): 리뷰어 R2 결과가 자동 소비돼 DONE 이 되지 않음: $(jq -c '.outcome' "$(rec_of "$r6")") / $(status)"
roles="$(jq -sr '[.[] | .role] | group_by(.) | map("\(.[0])=\(length)") | join(",")' .agent-work/usage.jsonl)"
[ "$roles" = "FIXER=1,REVIEWER=2,VALIDATOR=2,WORKER=1" ] || fail "C1: 역할별 소비 수가 다름(중복 소비·누락): $roles"
[ "$(find "$ND/requests" -name "*.json" | wc -l | tr -d ' ')" = 6 ] || fail "C1: 요청 수가 6 이 아님(중복 요청): $(ls "$ND"/requests/)"
for r in "$r1" "$r2" "$r3" "$r4" "$r5" "$r6"; do [ "$(jq -r '.resume.attempt' "$(rec_of "$r")")" = 1 ] || fail "C1: $r 가 두 번 이상 재개됨"; done
[ ! -s "$CLI_LOG" ] || fail "C1: CLI 가 불림: $(cat "$CLI_LOG")"
sleep 0.5; [ "$(supervisors_alive)" = 0 ] || fail "C1: 끝난 감시자가 남아 있음"
pass "C1. R01·R02·R15·R16 — 테스트 재실행 0회(첫 실행 1회)로 6개 요청이 각 1회 dispatch·1회 자동 재개, 다음 요청 발행·DONE, 깨우기 훅 exit 2 로 다음 dispatch 전달, 고아 감시자 없음"
smoke_case_done C1; fi

if smoke_case C2; then
# ================= C2. 대조군 — 자동 재개를 끄면(manual) 같은 결과가 소비되지 않는다 =================
to_reviewer_r1 C2
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C2: 리뷰어 R1 dispatch 실패"
run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C2/수정자"
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C2: 수정자 dispatch 실패"
sleep 2
[ "$(req_get '.slot')" = "FIXER||impl-fix-a01-round-01" ] && [ "$(req_get '.state')" = RESULT_READY ] && [ ! -e "$(rec_of "$(rid_now)")" ] \
  || fail "C2: manual 인데 결과가 소비됨 — C1 의 진행이 감시자 덕인지 가릴 수 없다"
pass "C2. 대조군 — FEATURE_NATIVE_CONTINUATION=manual 이면 RESULT_READY 가 2s 동안 그대로(감시 기록 없음)"
smoke_case_done C2; fi

if smoke_case C3; then
# ================= C3. R03·R04 — 감시자가 RESULT_READY 뒤에 시작 / 중복·늦은 이벤트 =================
fixer_req="$(req_file)"; r="$(rid_now)"
bash .claude/skills/feature/scripts/native-continuation.sh start --dir "$ND" --request "$fixer_req" --launch-root "$TMP/repo" --runner "$TMP/repo/$RUN" > "$TMP/start.log" 2>&1 || fail "C3: 늦은 감시자 시작 실패: $(cat "$TMP/start.log")"
note_supervisor "$r"
wait_phase "$r" "TERMINAL|STOPPED" "C3/늦은 감시자"; [ "$(outcome_of "$r")" = NEXT_NATIVE ] || fail "C3(R03): 시작 전에 기록된 RESULT_READY 를 재개하지 않음: $(outcome_of "$r")"
n="$(ls "$ND"/requests/*.json | wc -l | tr -d ' ')"
sim_stop   # 같은 Agent 의 늦은·중복 SubagentStop
jq -n --arg tu "$SIM_TU" --arg a "$SIM_LAST_AGENT" '{hook_event_name:"PostToolUse", session_id:"sess-main", tool_name:"Agent", tool_use_id:$tu, tool_input:{prompt:("FEATURE-NATIVE-REQUEST " + $ARGS.named.req)}, tool_response:{isAsync:true, status:"async_launched", agentId:$a}}' --arg req "$fixer_req" | "$HOOK" >/dev/null
[ "$(jq -r '.state' "$fixer_req")" = CONSUMED ] && [ "$(ls "$ND"/requests/*.json | wc -l | tr -d ' ')" = "$n" ] || fail "C3(R04): 늦은 이벤트가 소비된 요청을 바꾸거나 요청을 늘림"
bash .claude/skills/feature/scripts/native-continuation.sh start --dir "$ND" --request "$fixer_req" --launch-root "$TMP/repo" --runner "$TMP/repo/$RUN" > "$TMP/start.log" 2>&1 \
  && fail "C3(R04): 소비된 요청에 감시자가 다시 시작됨"
[ "$(jq -r '.resume.attempt' "$(rec_of "$r")")" = 1 ] || fail "C3: 같은 결과가 두 번 재개됨"
pass "C3. R03·R04 — RESULT_READY 뒤에 시작한 감시자도 영속 state 로 재개, 늦은 SubagentStop·PostToolUse 는 소비된 요청·요청 수를 바꾸지 않고 재감시도 거부"
smoke_case_done C3; fi

if smoke_case C4; then
# ================= C4. R17·R05 — hand-back 전 재실행(같은 요청 42, 감시자 재사용) → 늦은 캡처 → 자동 재개, 수동 재실행과의 경쟁 =================
to_reviewer_r1 C4
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C4: 리뷰어 R1 dispatch 실패"
RUN_MODE=auto run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C4/수정자"
r="$(rid_now)"; wait_phase "$r" WAIT_NATIVE "C4/감시"; note_supervisor "$r"; sup1="$(jq -r '.supervisor.pid' "$(rec_of "$r")")"
SIM_NO_STOP=1 SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C4: 수정자 dispatch 실패"
[ "$(req_get '.state')" = DISPATCHED ] || fail "C4: 전제 — SubagentStop 전 state 가 DISPATCHED 가 아님"
RUN_MODE=auto run   # hand-back 을 보고 캡처 전에 재실행
[ "$RC" = 42 ] && [ "$(rid_now)" = "$r" ] && grep -q 'REUSED request=' "$TMP/run.log" && [ "$(jq -r '.supervisor.pid' "$(rec_of "$r")")" = "$sup1" ] \
  || fail "C4(R17): 캡처 전 재실행이 같은 요청·같은 감시자를 유지하지 않음 (rc $RC): $(grep CONTINUATION "$TMP/run.log")"
# 이 사례는 깨우기 훅을 띄우지 않았다 — 이미 dispatch 된 요청이면 러너가 후속 대기 명령을 안내와 결과 블록(detail) 양쪽에 낸다
grep -qF '[후속 대기 필요]' "$TMP/run.log" && grep -q "feature_native_wake.sh --wait [^ ]*/$r\.json $(jq -r .generation "$(rec_of "$r")")\$" "$TMP/run.log" \
  && sed -n '/^\[FEATURE-RESULT v1\]/,$p' "$TMP/run.log" | grep '^  detail: ' | grep -qF -- '--wait' || fail "C4: 깨우기가 없는 dispatch 된 요청에 후속 대기 안내가 없음: $(tail -20 "$TMP/run.log")"
sim_stop
( run ) & manual_pid=$!   # R05: 결과 준비 직후 수동 재실행이 감시자와 경쟁한다
wait "$manual_pid"
wait_phase "$r" "TERMINAL|STOPPED" "C4/경쟁 뒤"
case "$(outcome_of "$r")" in NEXT_NATIVE|CONSUMED_ELSEWHERE) ;; *) fail "C4(R05): 경쟁 뒤 감시 결과가 다름: $(jq -c '.outcome' "$(rec_of "$r")")";; esac
[ "$(reqs_of_role FIXER)" = 1 ] && [ "$(cat "$ND"/requests/*.json | jq -r 'select(.role=="REVIEWER") | .slot' | grep -c 'round-02')" = 1 ] \
  && [ "$(jq -sr '[.[] | select(.role=="FIXER")] | length' .agent-work/usage.jsonl)" = 1 ] \
  || fail "C4(R05): 수동 재실행과 감시자가 같은 결과를 두 번 소비하거나 다음 요청을 두 번 만듦"
expect_req_auto REVIEWER "|impl-review-a01-round-02" RESUME "C4/리뷰어 R2"
pass "C4. R17·R05 — 캡처 전 재실행은 같은 요청 42 + 같은 감시자(REUSED), 늦은 캡처 뒤 자동 재개; 수동 재실행과 경쟁해도 소비·다음 요청 각 1회"
smoke_case_done C4; fi

if smoke_case C5; then
# ================= C5. R08 — 캡처 파일은 쓰였는데 요청 state 기록 실패 =================
to_reviewer_r1 C5
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C5: 리뷰어 R1 dispatch 실패"
FEATURE_CONTINUATION_CAPTURE_DIAG_SEC=1 RUN_MODE=auto run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C5/수정자"
r="$(rid_now)"; wait_phase "$r" WAIT_NATIVE "C5/감시"; note_supervisor "$r"
SIM_NO_STOP=1 SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C5: 수정자 dispatch 실패"
mkdir -p "$TMP/failjq"   # 훅이 RESULT_READY 를 쓰는 jq 호출만 실패시키는 shim(디스크 포화·권한 오류 대역)
printf '%s\n' '#!/usr/bin/env bash' 'for a in "$@"; do case "$a" in *RESULT_READY*) exit 1;; esac; done' "exec $(command -v jq) \"\$@\"" > "$TMP/failjq/jq"; chmod +x "$TMP/failjq/jq"
PATH="$TMP/failjq:$PATH" sim_stop
[ -f "$ND/results/$r.capture.json" ] && [ "$(req_get '.state')" = DISPATCHED ] || fail "C5: 전제 — 캡처만 있고 state 가 DISPATCHED 여야 함($(req_get '.state'))"
grep -q '"reason":"CAPTURE_STATE_WRITE_FAILED"' "$ND/hook-trace.jsonl" && ! jq -se --arg r "${fixer_req:-}" 'any(.[]; .reason=="CAPTURED" and (.request|endswith("'"$r"'.json")))' "$ND/hook-trace.jsonl" >/dev/null \
  || fail "C5(R08): 상태 기록 실패가 CAPTURED 로 기록되거나 흔적이 없음"
wait_phase "$r" STOPPED "C5/불일치 진단" 10
[ "$(outcome_of "$r")" = CAPTURE_STATE_INCONSISTENT ] && [ "$(req_get '.state')" = DISPATCHED ] && [ "$(reqs_of_role FIXER)" = 1 ] \
  || fail "C5(R08): 캡처·state 불일치가 유한 중단되지 않거나 자동 수용됨: $(outcome_of "$r") / $(req_get '.state')"
pass "C5. R08 — 캡처 뒤 state 기록 실패: 훅은 CAPTURED 대신 CAPTURE_STATE_WRITE_FAILED, 감시자는 CAPTURE_DIAG 안에 CAPTURE_STATE_INCONSISTENT 로 멈춤(자동 수용·재호출 없음)"
smoke_case_done C5; fi

if smoke_case C6; then
# ================= C6. R06·R09·R11·R12·R13·R14 — 대기 상한·진단·취소·세션 종료·감시자 상실·전달 경로 =================
to_reviewer_r1 C6
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C6: 리뷰어 R1 dispatch 실패"
FEATURE_NATIVE_WAIT_MAX_SEC=3 FEATURE_CONTINUATION_DISPATCH_DIAG_SEC=1 RUN_MODE=auto run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C6/수정자"
r="$(rid_now)"; note_supervisor "$r"
wait_phase "$r" STOPPED "C6/대기 상한" 15
[ "$(outcome_of "$r")" = NATIVE_WAIT_TIMEOUT ] && jq -e 'any(.diagnostics[]; .code=="DISPATCH_NOT_STARTED")' "$(rec_of "$r")" >/dev/null && [ "$(req_get '.state')" = PREPARED ] \
  || fail "C6(R12): 대기 상한·미dispatch 진단이 다르거나 요청이 바뀜: $(jq -c '{outcome, diagnostics}' "$(rec_of "$r")")"
notice_out="$(jq -n '{hook_event_name:"UserPromptSubmit", session_id:"sess-main", prompt:"x"}' | CLAUDE_PROJECT_DIR="$TMP/repo" "$NOTICE")"
printf '%s' "$notice_out" | grep -q "$r" && printf '%s' "$notice_out" | grep -q NATIVE_WAIT_TIMEOUT || fail "C6(R11): 다음 입력 알림에 대기 상한 결과가 없음: $notice_out"
[ -z "$(jq -n '{hook_event_name:"UserPromptSubmit", session_id:"sess-main"}' | CLAUDE_PROJECT_DIR="$TMP/repo" "$NOTICE")" ] || fail "C6: 같은 결과를 두 번 알림"
[ -z "$(jq -n '{hook_event_name:"SessionStart", session_id:"sess-other"}' | CLAUDE_PROJECT_DIR="$TMP/repo" "$NOTICE")" ] || fail "C6: 이미 알린 결과를 다른 세션 시작에 다시 알림"
# R14 취소: 같은 요청을 다시 감시(새 세대) → cancel
RUN_MODE=auto run; [ "$RC" = 42 ] && [ "$(rid_now)" = "$r" ] || fail "C6: 재실행이 같은 요청 42 가 아님"
wait_phase "$r" WAIT_NATIVE "C6/새 세대"; note_supervisor "$r"
bash .claude/skills/feature/scripts/native-continuation.sh cancel --dir "$ND" "$r" >/dev/null || fail "C6: cancel 실패"
wait_phase "$r" STOPPED "C6/취소" 10; [ "$(outcome_of "$r")" = CANCELLED ] && [ "$(req_get '.state')" = PREPARED ] || fail "C6(R14): 취소가 CANCELLED 로 끝나지 않음: $(outcome_of "$r")"
# R14 세션 종료: 메인 Claude Code 프로세스(CLAUDE_PID)가 끝나면 진행 의사로 보지 않는다
sleep 600 & fake_claude=$!
CLAUDE_PID="$fake_claude" RUN_MODE=auto run; [ "$RC" = 42 ] || fail "C6: CLAUDE_PID 재실행이 42 가 아님 (rc $RC, $(reason))"
wait_phase "$r" WAIT_NATIVE "C6/세션 감시"; note_supervisor "$r"
kill "$fake_claude"; wait "$fake_claude" 2>/dev/null
wait_phase "$r" STOPPED "C6/세션 종료" 10; [ "$(outcome_of "$r")" = OWNER_SESSION_GONE ] || fail "C6(R14): 세션 종료 뒤 감시가 OWNER_SESSION_GONE 이 아님: $(outcome_of "$r")"
# R09 감시자 상실: SIGKILL(정리 기회 없음) → 깨우기 훅·다음 입력 알림이 SUPERVISOR_LOST 를 알린다
RUN_MODE=auto run; wait_phase "$r" WAIT_NATIVE "C6/상실 전"; note_supervisor "$r"
read -r sup_pid sup_lstart <<< "$(tail -n 1 "$SUP_PIDS_FILE")"
[ "$sup_pid" = "$(jq -r '.supervisor.pid' "$(rec_of "$r")")" ] && same_supervisor "$sup_pid" "$sup_lstart" || fail "C6/상실 전: 끝낼 프로세스(pid $sup_pid)가 기록된 감시자가 아님"
kill -9 "$sup_pid"
sleep 2.2
FEATURE_WAKE_STALE_SEC=1 "$WAKE" < <(post_payload "$r") 2> "$TMP/wake-lost.err"; wrc=$?
[ "$wrc" = 2 ] && grep -q '사라졌다' "$TMP/wake-lost.err" || fail "C6(R09): 깨우기 훅이 감시자 상실을 알리지 않음 (rc $wrc): $(cat "$TMP/wake-lost.err")"
lost_id="id=$r:$(jq -r .generation "$(rec_of "$r")"):SUPERVISOR_LOST feature=$FID "
head -1 "$TMP/wake-lost.err" | grep -qF "[FEATURE-ENVELOPE v1] $lost_id" && grep -qF '요청 state PREPARED' "$TMP/wake-lost.err" \
  || fail "C6(R09): 깨우기의 감시자 상실이 SUPERVISOR_LOST envelope 이 아님: $(cat "$TMP/wake-lost.err")"
notice_out="$(jq -n '{hook_event_name:"UserPromptSubmit", session_id:"sess-main"}' | FEATURE_CONTINUATION_STALE_SEC=1 CLAUDE_PROJECT_DIR="$TMP/repo" "$NOTICE")"
printf '%s' "$notice_out" | grep -q '감시자가 사라졌다' && printf '%s' "$notice_out" | grep -qF "$lost_id" || fail "C6(R09): 다음 입력 알림에 감시자 상실 envelope 이 없음: $notice_out"
[ "$(req_get '.state')" = PREPARED ] || fail "C6: 감시자 상실 뒤 요청이 바뀜"
# R13 교차 세션·일반 Agent: 깨우지 않는다(무출력 exit 0)
"$WAKE" < <(post_payload "$r" sess-other) > "$TMP/w.out" 2>&1; wrc=$?
[ "$wrc" = 0 ] && [ ! -s "$TMP/w.out" ] || fail "C6(R13): 다른 세션의 dispatch 이벤트가 깨우기를 만듦 (rc $wrc)"
jq -n '{hook_event_name:"PostToolUse", session_id:"sess-main", tool_name:"Agent", tool_use_id:"t", tool_input:{prompt:"general task"}, tool_response:{}}' | "$WAKE" > "$TMP/w.out" 2>&1; wrc=$?
[ "$wrc" = 0 ] && [ ! -s "$TMP/w.out" ] || fail "C6(R13): 일반 Agent 호출이 깨우기 훅에 걸림 (rc $wrc)"
# R11 감시 기록 없음: 이 요청은 자동 재개되지 않는다는 사실을 깨워서 알린다
mv "$(rec_of "$r")" "$TMP/rec.moved"
"$WAKE" < <(post_payload "$r") 2> "$TMP/w.err"; wrc=$?
[ "$wrc" = 2 ] && grep -q '감시 기록이 없다' "$TMP/w.err" || fail "C6(R11): 감시 기록 없는 dispatch 에 깨우기 경고가 없음 (rc $wrc)"
mv "$TMP/rec.moved" "$(rec_of "$r")"
pass "C6. R06·R09·R11·R12·R13·R14 — 대기 상한(요청 보존·미dispatch 진단)·다음 입력 알림 1회·취소·세션 종료·SIGKILL 감시자 상실(깨우기·알림)·교차 세션/일반 Agent 무간섭·기록 없는 dispatch 경고"
smoke_case_done C6; fi

if smoke_case C7; then
# ================= C7. 감시자를 띄우지 못하면 dispatch 안내 없이 멈춘다 =================
to_reviewer_r1 C7
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C7: 리뷰어 R1 dispatch 실패"
FEATURE_CONTINUATION_POLL_SEC=9 RUN_MODE=auto run
[ "$RC" = 2 ] && [ "$(reason)" = NATIVE_CONTINUATION_UNAVAILABLE ] && ! grep -q 'FEATURE-NATIVE-DISPATCH' "$TMP/run.log" && [ "$(req_get '.state')" = PREPARED ] \
  || fail "C7: 감시 준비 실패가 dispatch 전 NATIVE_CONTINUATION_UNAVAILABLE 이 아님 (rc $RC, $(reason))"
pass "C7. 감시자 시작 실패(잘못된 설정) → NEED_USER(NATIVE_CONTINUATION_UNAVAILABLE), dispatch 한 줄 미출력, 요청 PREPARED 보존"
smoke_case_done C7; fi

if smoke_case C8; then
# ================= C8. R05 — 결과 준비 때 다른 러너가 락을 쥐고 있으면 재개하지 않고 기다렸다가, 락이 풀리면 한 번 재개 =================
to_reviewer_r1 C8
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C8: 리뷰어 R1 dispatch 실패"
RUN_MODE=auto run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C8/수정자"
r="$(rid_now)"; wait_phase "$r" WAIT_NATIVE "C8/감시"; note_supervisor "$r"
mkdir .agent-work/.runner.lock; sleep 4 & holder=$!; printf '%s\n' "$holder" > .agent-work/.runner.lock/pid
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C8: 수정자 dispatch 실패"
sleep 1.5
[ "$(phase_of "$r")" = RESUMING ] && [ "$(jq -r '.observed.waiting // ""' "$(rec_of "$r")")" = runner_lock ] && [ "$(req_get '.state')" = RESULT_READY ] && [ "$(jq -r '.resume.attempt // 0' "$(rec_of "$r")")" = 0 ] \
  || fail "C8: 락을 쥔 러너가 있는데 감시자가 기다리지 않음: $(jq -c '{phase, observed, resume}' "$(rec_of "$r")")"
wait "$holder"
wait_phase "$r" "TERMINAL|STOPPED" "C8/락 해제 뒤" 30
[ "$(outcome_of "$r")" = NEXT_NATIVE ] && [ "$(jq -r '.resume.attempt' "$(rec_of "$r")")" = 1 ] || fail "C8: 락 해제 뒤 한 번 재개되지 않음: $(jq -c '.outcome' "$(rec_of "$r")")"
expect_req_auto REVIEWER "|impl-review-a01-round-02" RESUME "C8/리뷰어 R2"
pass "C8. R05 — 결과 준비 때 다른 러너가 락을 쥐면 재개 없이 대기(RESUMING/runner_lock), 락이 풀리면 1회 재개해 다음 요청 발행"
smoke_case_done C8; fi

if smoke_case C9; then
# ================= C9. R27 — 재개 러너의 환경은 처음 실행이 받은 값이다(감시자를 띄운 러너가 export 로 바꾼 값이 아니다) =================
jq -e --arg fid "$FID" '(.launch_env | has("FEATURE_PROJECT_ROOT") and .FEATURE_PROJECT_ROOT == null and .CONTRACT_FEATURE_ID == $fid and .FEATURE_NATIVE_DEFER_PRINT == null)
    and (.launch_env_names | type == "array" and any(. == "PATH") and (any(. == "RUN_TAG" or . == "NATIVE_WORKER_SITE") | not))' "$(rec_of "$r")" >/dev/null \
  || fail "C9: 러너가 처음 받은 환경(FEATURE_PROJECT_ROOT 없음, 이 스모크가 export 한 CONTRACT_FEATURE_ID, 호출 스택 임시 대입이 빠진 이름 목록)을 기록하지 않음(C8 기록): $(jq -c '{launch_env, names: (.launch_env_names | if type == "array" then map(select(test("^(PATH|RUN_TAG|NATIVE_WORKER_SITE)$"))) else . end)}' "$(rec_of "$r")" 2>&1)"
to_reviewer_r1 C9
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C9: 리뷰어 R1 dispatch 실패"
run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C9/수정자"
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C9: 수정자 dispatch 실패"
r="$(rid_now)"
printf '%s\n' '#!/usr/bin/env bash' "env > \"$TMP/probe.env\"" 'exit 0' > "$TMP/probe-runner.sh"
names9="$(compgen -e | jq -Rsc 'split("\n") | map(select(. != ""))')"
RUN_TAG=leaked-tag FEATURE_PROJECT_ROOT=/decoy/repo CONTRACT_FEATURE_ID=wrong-feature bash .claude/skills/feature/scripts/native-continuation.sh start --dir "$ND" --request "$(req_file)" \
  --launch-root "$TMP/repo" --runner "$TMP/probe-runner.sh" --launch-env '{"FEATURE_PROJECT_ROOT":null,"CONTRACT_FEATURE_ID":"orig-feature"}' --launch-env-names "$names9" > "$TMP/start9.log" 2>&1 \
  || fail "C9: 감시자 시작 실패: $(cat "$TMP/start9.log")"
note_supervisor "$r"
wait_phase "$r" "TERMINAL|STOPPED" "C9/탐침 재개"
! grep -q '^FEATURE_PROJECT_ROOT=' "$TMP/probe.env" && ! grep -q '^RUN_TAG=' "$TMP/probe.env" && grep -qx 'CONTRACT_FEATURE_ID=orig-feature' "$TMP/probe.env" && grep -qx "FEATURE_CONTINUATION_PARENT=$r" "$TMP/probe.env" \
  || fail "C9: 재개 러너가 처음 실행의 환경이 아니라 감시자를 띄운 프로세스의 값을 받음: $(grep -E '^(FEATURE_PROJECT_ROOT|RUN_TAG|CONTRACT_FEATURE_ID|FEATURE_CONTINUATION_PARENT)=' "$TMP/probe.env")"
pass "C9. R27 — 재개 러너 환경 = 처음 실행이 받은 값(없던 FEATURE_PROJECT_ROOT·감시자 호출 스택의 RUN_TAG 는 제거, 바뀐 CONTRACT_FEATURE_ID 는 원래 값), 미끼 루트 상속 없음"
smoke_case_done C9; fi

if smoke_case C10 || smoke_case C11; then
# ================= C10·C11. 깨우기 시도 ≠ 전달 확인, 훅은 감시 기록을 쓰지 않는다 =================
to_reviewer_r1 C10
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C10: 리뷰어 R1 dispatch 실패"
RUN_MODE=auto run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C10/수정자"
r="$(rid_now)"; wait_phase "$r" WAIT_NATIVE "C10/감시"; note_supervisor "$r"
"$WAKE" < <(post_payload "$r") 2> "$TMP/wake10.err" & wake_pid=$!
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C10: 수정자 dispatch 실패"
wait_phase "$r" "TERMINAL|STOPPED" "C10/재개"; wait "$wake_pid"; wrc=$?
[ "$wrc" = 2 ] && [ "$(outcome_of "$r")" = NEXT_NATIVE ] || fail "C10: 전제 — 깨우기 exit 2 + NEXT_NATIVE 가 아님 (rc $wrc, $(outcome_of "$r"))"
jq -e --arg g "$(jq -r '.generation' "$(rec_of "$r")")" '.generation == $g and .kind == "TERMINAL" and .delivered == "unconfirmed"' "$ND/continuation/$r.wake.json" >/dev/null \
  || fail "C11: 깨우기 시도가 세대별 .wake.json 에 남지 않음: $(cat "$ND/continuation/$r.wake.json" 2>&1)"
jq -e 'has("wake") or has("notice") | not' "$(rec_of "$r")" >/dev/null || fail "C11: 감시 기록에 훅 필드가 있음(훅이 감시 기록을 쓴다)"
sum_before="$(cksum < "$(rec_of "$r")")"
notice_out="$(jq -n '{hook_event_name:"UserPromptSubmit", session_id:"sess-main"}' | CLAUDE_PROJECT_DIR="$TMP/repo" "$NOTICE")"
printf '%s' "$notice_out" | grep -q "$r" && printf '%s' "$notice_out" | grep -q '깨우기 전달 시도됨' \
  || fail "C10: 깨우기 전달이 확인되지 않았는데(다음 요청 PREPARED) 다음 입력 알림이 없음: $notice_out"
[ "$(cksum < "$(rec_of "$r")")" = "$sum_before" ] || fail "C11: 알림 훅이 감시 기록을 바꿈"
printf '%s' "$(jq -n '{hook_event_name:"UserPromptSubmit", session_id:"sess-main"}' | CLAUDE_PROJECT_DIR="$TMP/repo" "$NOTICE")" | grep -q "$r" && fail "C10: 같은 세대 결과를 두 번 알림"
# 전달 확인: 알림 흔적을 이전 세대로 돌려도 다음 요청이 dispatch 됐으면 알리지 않는다
printf '{"generation":"older","kind":"TERMINAL"}\n' > "$ND/continuation/$r.notice.json"
r2="$(rid_now)"; wait_phase "$r2" WAIT_NATIVE "C10/리뷰어 R2 감시"; note_supervisor "$r2"
sim_agent "$APPROVE_JSON" || fail "C10: 리뷰어 R2 dispatch 실패"
wait_phase "$r2" "TERMINAL|STOPPED" "C10/리뷰어 R2 뒤"
printf '%s' "$(jq -n '{hook_event_name:"UserPromptSubmit", session_id:"sess-main"}' | CLAUDE_PROJECT_DIR="$TMP/repo" "$NOTICE")" | grep -q "request $r " \
  && fail "C10: 다음 요청이 dispatch 돼 전달이 확인됐는데 다시 알림"
pass "C10·C11. 깨우기 exit 2 뒤에도 다음 요청이 PREPARED 면 다음 입력에 1회 알림(시도 표시), dispatch 됐으면 건너뜀; 훅 흔적은 세대별 .wake.json/.notice.json, 감시 기록 불변"
! smoke_case C10 || smoke_case_done C10
! smoke_case C11 || smoke_case_done C11; fi

if smoke_case C12; then
# ================= C12. 락 대기 중 취소 =================
to_reviewer_r1 C12
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C12: 리뷰어 R1 dispatch 실패"
RUN_MODE=auto run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C12/수정자"
r="$(rid_now)"; wait_phase "$r" WAIT_NATIVE "C12/감시"; note_supervisor "$r"
mkdir .agent-work/.runner.lock; sleep 30 & holder=$!; printf '%s\n' "$holder" > .agent-work/.runner.lock/pid
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C12: 수정자 dispatch 실패"
wait_phase "$r" RESUMING "C12/락 대기"
bash .claude/skills/feature/scripts/native-continuation.sh cancel --dir "$ND" "$r" >/dev/null || fail "C12: cancel 실패"
wait_phase "$r" STOPPED "C12/락 대기 중 취소" 10
kill "$holder"; wait "$holder" 2>/dev/null; rm -rf .agent-work/.runner.lock
sleep 1
[ "$(outcome_of "$r")" = CANCELLED ] && [ "$(jq -r '.resume.attempt // 0' "$(rec_of "$r")")" = 0 ] && [ "$(req_get '.state')" = RESULT_READY ] && [ ! -s "$ND/continuation/$r.runner.log" ] \
  || fail "C12: 락 대기 중 취소 뒤 러너가 실행되거나 요청이 바뀜: $(jq -c '{outcome, resume}' "$(rec_of "$r")") / $(req_get '.state')"
pass "C12. 락 대기(RESUMING) 중 cancel → CANCELLED, 락이 풀려도 재개 러너 0회, 요청 RESULT_READY 보존"
smoke_case_done C12; fi

if smoke_case C15; then
# ================= C15. 재개 직전 확인 뒤·실행 전 취소 =================
# 감시자가 재개 환경(launch_env)을 읽는 순간 cancel 을 끼워 넣는다 — abort_check 는 이미 통과했고 러너 pid 는 아직 없다.
to_reviewer_r1 C15
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C15: 리뷰어 R1 dispatch 실패"
mkdir -p "$TMP/jqtrap"; REAL_JQ="$(command -v jq)"
cat > "$TMP/jqtrap/jq" <<EOS
#!/usr/bin/env bash
case "\$*" in *'(.launch_env // {})'*)
  if mkdir "$TMP/jqtrap/fired" 2>/dev/null; then rec="\${@: -1}"
    bash "$TMP/repo/.claude/skills/feature/scripts/native-continuation.sh" cancel --dir "\$(dirname "\$(dirname "\$rec")")" "\$(basename "\$rec" .json)" > "$TMP/jqtrap/cancel.out" 2>&1
  fi;;
esac
exec "$REAL_JQ" "\$@"
EOS
chmod +x "$TMP/jqtrap/jq"
PATH="$TMP/jqtrap:$PATH" RUN_MODE=auto run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C15/수정자"
r="$(rid_now)"; wait_phase "$r" WAIT_NATIVE "C15/감시"; note_supervisor "$r"
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C15: 수정자 dispatch 실패"
wait_phase "$r" "TERMINAL|STOPPED" "C15/실행 전 취소" 10
[ -d "$TMP/jqtrap/fired" ] || fail "C15: 전제 — 재개 환경을 읽는 시점에 cancel 이 끼어들지 않음"
[ "$(outcome_of "$r")" = CANCELLED ] && [ "$(req_get '.state')" = RESULT_READY ] && ! grep -qv '^===== resume attempt' "$ND/continuation/$r.runner.log" \
  || fail "C15: 재개 직전 확인 뒤 취소했는데 러너가 실행됨: $(jq -c '.outcome' "$(rec_of "$r")") / $(req_get '.state') / $(head -5 "$ND/continuation/$r.runner.log")"
grep -q '취소가 보장되지 않는다' "$TMP/jqtrap/cancel.out" || fail "C15: 재개 시작 뒤 pid 없는 구간의 cancel 이 보장 불가를 안내하지 않음: $(cat "$TMP/jqtrap/cancel.out")"
pass "C15. 재개 직전 확인 통과 뒤·러너 pid 전 cancel → 실행 직전 재검사로 CANCELLED(러너 미실행, 요청 RESULT_READY 보존), cancel 은 보장 불가를 안내"
smoke_case_done C15; fi

if smoke_case C13; then
# ================= C13. 원본 색인 실패와 재시도 =================
# 요청은 C15 가 남긴 RESULT_READY 다 — 감시자는 그것을 보자마자 재개 러너를 띄우고, 띄운 뒤의 취소는 보장되지 않는다(C15). 그래서 끝의 정리 대기(10s)가
# 러너 완주와 경쟁해 부하가 크면 실패했다(나누기 전 순서에서도 재현, 2026-12-15). 이 사례는 색인 실패·재시도·REUSED 와 정리를 보므로, 사례 동안 다른 러너가
# 잠금을 쥔 상태(RESUMING 의 잠금 대기 — C12 가 취소를 보장함을 확인한 구간)를 명시적으로 만든다.
mkdir .agent-work/.runner.lock || fail "C13: 전제 — 러너 잠금이 이미 있음"; sleep 120 & holder13=$!; printf '%s\n' "$holder13" > .agent-work/.runner.lock/pid
r="$(rid_now)"; mk_origin "$TMP/badorigin"; : > "$TMP/badorigin/.agent-work"   # .agent-work 가 파일이라 색인 디렉터리를 만들 수 없다
gen_before="$(jq -r '.generation' "$(rec_of "$r")")"
bash "$CONT" start --dir "$ND" --request "$(req_file)" --launch-root "$TMP/repo" --runner "$TMP/repo/$RUN" --origin "$TMP/badorigin" > "$TMP/start13.log" 2>&1 \
  && fail "C13: 색인 실패인데 start 가 성공"
grep -q '원본 색인' "$TMP/start13.log" || fail "C13: 색인 실패가 아닌 다른 이유로 실패함: $(cat "$TMP/start13.log")"
[ "$(jq -r '.generation' "$(rec_of "$r")")" = "$gen_before" ] || fail "C13: 색인 실패인데 새 세대 감시자가 떴다(색인 없는 감시자)"
mk_origin "$TMP/origin2"
bash "$CONT" start --dir "$ND" --request "$(req_file)" --launch-root "$TMP/repo" --runner "$TMP/repo/$RUN" --origin "$TMP/origin2" > "$TMP/start13.log" 2>&1 \
  || fail "C13: 색인 해소 뒤 재시도 실패: $(cat "$TMP/start13.log")"
note_supervisor "$r"; grep -q 'STARTED' "$TMP/start13.log" && [ "$(cat "$TMP/origin2/.agent-work/native-continuations/$r.path")" = "$(rec_of "$r")" ] \
  || fail "C13: 재시도 뒤 색인이 없음: $(cat "$TMP/start13.log")"
gen13="$(jq -r '.generation' "$(rec_of "$r")")"
wait_phase "$r" RESUMING "C13/락 대기"
mk_origin "$TMP/origin3"
bash "$CONT" start --dir "$ND" --request "$(req_file)" --launch-root "$TMP/repo" --runner "$TMP/repo/$RUN" --origin "$TMP/origin3" > "$TMP/start13.log" 2>&1 \
  && grep -q REUSED "$TMP/start13.log" && [ -f "$TMP/origin3/.agent-work/native-continuations/$r.path" ] || fail "C13: 감시자 재사용(REUSED) 때 색인을 확인·작성하지 않음: $(cat "$TMP/start13.log")"
bash "$CONT" cancel --dir "$ND" "$r" >/dev/null || fail "C13: cancel 실패"
wait_phase "$r" STOPPED "C13/정리" 10
[ "$(jq -r '.generation' "$(rec_of "$r")")" = "$gen13" ] && [ "$(outcome_of "$r")" = CANCELLED ] && [ "$(jq -r '.resume.attempt // 0' "$(rec_of "$r")")" = 0 ] && [ "$(req_get '.state')" = RESULT_READY ] \
   || fail "C13: 락 대기 중 취소가 이 세대를 러너 없이 멈추지 않음(세대 $gen13): $(jq -c '{generation, outcome, resume}' "$(rec_of "$r")") / $(req_get '.state')"
kill "$holder13"; wait "$holder13" 2>/dev/null; rm -rf .agent-work/.runner.lock
pass "C13. 색인 실패 → 감시자 없이 start 실패, 재시도 STARTED·REUSED 모두 색인 작성, 락 대기 중 취소는 그 세대만 멈춤"
smoke_case_done C13; fi

if smoke_case C14; then
# ================= C14. --worktree 로 띄운 실행의 자동 재개 인자 =================
reset_pipeline_state
git worktree add -q -b smoke-wt "$TMP/wt" HEAD || fail "C14: worktree 생성 실패"
cp -R .agent-work "$TMP/wt/" || fail "C14: 산출물 복사 실패"
RC=0; FEATURE_NATIVE_CONTINUATION=auto bash "$RUN" --worktree ../wt > "$TMP/run.log" 2>&1 || RC=$?
ND_MAIN="$ND"; ND="$TMP/wt/.agent-work/native-agent"; cd "$TMP/wt" || exit 1
expect_req WORKER "01-core|worker" NEW "C14/워커"
r="$(rid_now)"; wait_phase "$r" WAIT_NATIVE "C14/감시"; note_supervisor "$r"
argv_wt="$(jq -r 'if (.argv | length) == 2 and .argv[0] == "--worktree" and (.argv[1] | startswith("/")) then .argv[1] else "" end' "$(rec_of "$r")")"
[ -n "$argv_wt" ] && [ "$(cd "$argv_wt" && pwd -P)" = "$(pwd -P)" ] || fail "C14: 재개 인자에 --worktree 가 결속되지 않음: $(jq -c '.argv' "$(rec_of "$r")")"
idx_rec="$(cat "$TMP/repo/.agent-work/native-continuations/$r.path")"
[ "$(cd "$(dirname "$idx_rec")" && pwd -P)/$(basename "$idx_rec")" = "$(cd "$ND/continuation" && pwd -P)/$r.json" ] || fail "C14: 원본 색인이 worktree 기록을 가리키지 않음: $idx_rec"
SIM_SIDE='echo "worker line" >> src/a.txt' sim_agent "$DONE_JSON" || fail "C14: 워커 dispatch 실패"
wait_phase "$r" "TERMINAL|STOPPED" "C14/재개"
[ "$(outcome_of "$r")" = NEXT_NATIVE ] || fail "C14: 재개 러너가 같은 worktree 에서 이어 가지 않음: $(jq -c '.outcome' "$(rec_of "$r")") — $(tail -5 "$ND/continuation/$r.runner.log")"
expect_req_auto REVIEWER "|impl-review-a01-round-01" NEW "C14/리뷰어 R1"
r2="$(rid_now)"; wait_phase "$r2" WAIT_NATIVE "C14/리뷰어 감시"; note_supervisor "$r2"
bash "$TMP/repo/$CONT" cancel --dir "$ND" "$r2" >/dev/null; wait_phase "$r2" STOPPED "C14/정리" 10
# 락 직후 대조: 재개 대상이 아닌 요청 id 로 뜬 재개 러너는 아무것도 하지 않고 75
RC=0; FEATURE_CONTINUATION_PARENT=native-not-this bash "$TMP/repo/$RUN" --worktree "$TMP/wt" > "$TMP/run.log" 2>&1 || RC=$?
[ "$RC" = 75 ] && grep -q '락 획득 뒤 확인' "$TMP/run.log" && [ ! -d .agent-work/.runner.lock ] && [ "$(rid_now)" = "$r2" ] && [ "$(req_get '.state')" = PREPARED ] \
  || fail "C14: 재개 대상이 아닌데 재개 러너가 진행함 (rc $RC): $(tail -3 "$TMP/run.log")"
cd "$TMP/repo" || exit 1; ND="$ND_MAIN"
pass "C14. 상대 --worktree 실행의 재개 인자 = 절대 --worktree, 재개가 같은 worktree 에서 다음 요청 발행; 재개 대상이 아닌 PARENT 는 락 뒤 75(무변경·락 해제)"
smoke_case_done C14; fi

sleep 0.5; [ "$(supervisors_alive)" = 0 ] || fail "끝난 사례의 감시자가 남아 있음(고아)"
[ "$(cd "$TMP/repo/.claude" && ls ALLOW_* | tr '\n' ' ')" = "ALLOW_COMMIT ALLOW_RESTORE " ] && [ "$(cat "$TMP/repo/.claude/ALLOW_COMMIT" "$TMP/repo/.claude/ALLOW_RESTORE")" = "$(printf 'decoy\ndecoy')" ] \
  || fail "R29: 자동 재개 경로가 승인 플래그를 만들거나 소모함: $(cd "$TMP/repo/.claude" && ls ALLOW_* 2>/dev/null | tr '\n' ' ')"
pass "R29. 자동 재개 전 구간에서 1회용 승인 플래그 무변경(생성·소모 0)"
echo "[SMOKE OK] native continuation"
