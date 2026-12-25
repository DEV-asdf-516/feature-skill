#!/usr/bin/env bash
# =============================================================
# 스모크: Codex App Server backend — 단독 명령, thread 보관, 최종 메시지 퇴화 감시, 승인 거절 경쟁, reconcile, 역할별 서비스 등급
# 실제 LLM·codex 호출 없음(가짜 App Server), 임시 fixture 프로젝트
# 파일 경로: tests/smoke-codex-app-server-lifecycle.sh
# 사용법: bash tests/run-smokes.sh smoke-codex-app-server-lifecycle
# 공용 준비: tests/codex-app-server-fixture.sh
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/codex-app-server-fixture.sh"

# ===== X1: 단독 명령은 상대·절대·심볼릭 링크 경로 어느 것으로 불러도 끝난다(절대 경로의 config.sh 재진입 순환 회귀) =====
with_timeout() { # 초 명령... — 제한 시간을 넘기면 강제 종료하고 137 을 돌려준다(macOS 에는 timeout 이 없다)
  local secs="$1" pid watcher rc; shift
  "$@" & pid=$!
  ( sleep "$secs"; kill -9 "$pid" 2>/dev/null ) >/dev/null 2>&1 & watcher=$!
  wait "$pid" 2>/dev/null; rc=$?
  kill "$watcher" 2>/dev/null; wait "$watcher" 2>/dev/null
  return "$rc"
}
reset_case
CAS_REL=".claude/skills/feature/scripts/codex-app-server.sh"; CAS_ABS="$ROOT/$CAS_REL"; CAS_LINK="$TMP/cas-link.sh"
ln -s "$CAS_ABS" "$CAS_LINK" || fail "X1: 심볼릭 링크 생성 실패"
for form in rel abs link; do
  case "$form" in rel) cas="$CAS_REL";; abs) cas="$CAS_ABS";; link) cas="$CAS_LINK";; esac
  key="x1-$form"
  FAKE_SCENARIO=crash_before_turn_response ro_call "$key" "$TMP/side/$key.json" >/dev/null 2>&1 && fail "X1($form): 준비 실패"
  with_timeout 30 bash "$cas" status "$key" > "$TMP/x1.out" 2> "$TMP/x1.err"; rc=$?
  [ "$rc" -eq 0 ] && grep -q "^$key  state=UNKNOWN" "$TMP/x1.out" || { cat "$TMP/x1.err"; fail "X1($form): status 가 끝나지 않거나 기록을 보여 주지 않음(rc=$rc — 137 이면 제한 시간 초과)"; }
  with_timeout 30 bash "$cas" preflight > "$TMP/x1.out" 2> "$TMP/x1.err"; rc=$?
  [ "$rc" -eq 0 ] && jq -e '.ok==true' "$TMP/x1.out" >/dev/null || { cat "$TMP/x1.err"; fail "X1($form): preflight 가 끝나지 않음(rc=$rc)"; }
  with_timeout 30 bash "$cas" reconcile "$key" > "$TMP/x1.out" 2> "$TMP/x1.err"; rc=$?
  [ "$rc" -eq 0 ] && [ "$(jq -r .verdict "$TMP/x1.out")" = RECOVERED ] || { cat "$TMP/x1.err"; fail "X1($form): reconcile 이 끝나지 않거나 복구하지 못함(rc=$rc)"; }
  with_timeout 30 bash "$cas" discard "$key" > "$TMP/x1.out" 2> "$TMP/x1.err"; rc=$?
  [ "$rc" -eq 0 ] && [ ! -f "$(rec "$key")" ] && ls ".agent-work/codex-app-server/$key/"*.json >/dev/null 2>&1 || { cat "$TMP/x1.err"; fail "X1($form): discard 가 끝나지 않거나 기록을 보관하지 않음(rc=$rc)"; }
  with_timeout 30 bash "$cas" > "$TMP/x1.out" 2> "$TMP/x1.err"; rc=$?
  [ "$rc" -eq 2 ] && grep -q '사용:' "$TMP/x1.err" || fail "X1($form): 인자 없는 실행이 사용법(exit 2)으로 끝나지 않음(rc=$rc)"
done
[ "$(turns)" -eq 3 ] || fail "X1: 단독 명령이 새 turn 을 보냈다(turn $(turns))"
# 중단 메시지가 안내하는 복구 명령을 그대로(다른 디렉터리에서) 실행해도 끝나고, 같은 프로젝트의 기록을 본다
FAKE_SCENARIO=crash_before_turn_response ro_call x1-hint "$TMP/side/x1-hint.json" >/dev/null 2>&1 && fail "X1: 안내 명령 준비 실패"
ro_call x1-hint "$TMP/side/x1-hint.json" > "$TMP/x1.log" 2>&1 && fail "X1: 불명 상태 재실행이 진행됨"
hint="$(grep -o 'cd .* status x1-hint' "$TMP/x1.log" | head -1)"
[ -n "$hint" ] || { cat "$TMP/x1.log"; fail "X1: 중단 메시지에 'cd <루트> && bash <절대 경로> status <key>' 안내가 없음"; }
( cd / && with_timeout 30 bash -c "$hint" ) > "$TMP/x1.out" 2> "$TMP/x1.err"; rc=$?
[ "$rc" -eq 0 ] && grep -q '^x1-hint  state=UNKNOWN' "$TMP/x1.out" || { cat "$TMP/x1.err"; fail "X1: 안내된 복구 명령이 끝나지 않거나 기록을 찾지 못함(rc=$rc): $hint"; }
pass "X1: status·preflight·reconcile·discard × 상대·절대·심볼릭 링크 경로 모두 제한 시간 안에 종료, 안내된 복구 명령(cd + 절대 경로)도 그대로 동작"

# ===== X2: 단독 명령의 프로젝트 루트 — 현재 worktree 의 기록만 본다(설치 저장소의 기록으로 넘어가지 않는다) =====
reset_case
git worktree add -q "$TMP/wt2" -b smoke-wt2 >/dev/null 2>&1 || fail "X2: git worktree 생성 실패"
WT2="$(cd "$TMP/wt2" && pwd)"
mkdir -p "$WT2/.claude/hooks" "$WT2/.agent-work" && cp .claude/hooks/core_rules.md "$WT2/.claude/hooks/"
( cd "$WT2" && set -e && FEATURE_PROJECT_ROOT="$WT2" && export FEATURE_PROJECT_ROOT && source "$LOADER" && FAKE_SCENARIO=crash_before_turn_response run_readonly_json_role REVIEWER x2 smoke-x2 "$ROOT/$SCHEMA" "$TMP/side/x2.json" prompt "" ) >/dev/null 2>&1 && fail "X2: 준비 실패"
[ "$(jq -r .state "$WT2/.agent-work/.session-x2.codex-turn.json")" = UNKNOWN ] && [ ! -f "$(rec x2)" ] || fail "X2: 준비 상태 불일치"
( cd "$WT2" && with_timeout 30 bash "$CAS_ABS" status x2 ) > "$TMP/x2.out" 2> "$TMP/x2.err"; rc=$?
[ "$rc" -eq 0 ] && grep -q '^x2  state=UNKNOWN' "$TMP/x2.out" && grep -q "record=.agent-work/.session-x2.codex-turn.json" "$TMP/x2.out" || { cat "$TMP/x2.err" "$TMP/x2.out"; fail "X2: worktree 에서 실행한 status 가 그 worktree 의 기록을 보지 않음(rc=$rc)"; }
with_timeout 30 bash "$CAS_ABS" status x2 > "$TMP/x2.out" 2>&1
grep -q '호출 기록 없음' "$TMP/x2.out" || fail "X2: 설치 저장소에서 실행한 status 가 다른 worktree 의 기록을 보여 줬다"
( cd "$TMP/side" && with_timeout 30 bash "$CAS_ABS" status x2 ) > "$TMP/x2.out" 2>&1 && fail "X2: git 밖에서 실행했는데 설치 저장소의 기록으로 넘어갔다"
grep -q 'git working tree 안이 아니다' "$TMP/x2.out" || { cat "$TMP/x2.out"; fail "X2: git 밖 실행의 거부 사유가 없음"; }
mkdir -p "$TMP/other-repo" && git -C "$TMP/other-repo" init -q
( cd "$TMP/other-repo" && with_timeout 30 bash "$CAS_ABS" discard x2 ) > "$TMP/x2.out" 2>&1 && fail "X2: 무관한 저장소에서 discard 가 실행됨"
grep -q 'worktree 가 아니다' "$TMP/x2.out" && [ ! -d "$TMP/other-repo/.agent-work" ] || { cat "$TMP/x2.out"; fail "X2: 무관한 저장소 거부 사유가 없거나 그 저장소에 .agent-work 를 만들었다"; }
( cd "$TMP/side" && FEATURE_PROJECT_ROOT="$WT2" with_timeout 30 bash "$CAS_ABS" status x2 ) > "$TMP/x2.out" 2>&1 && grep -q '^x2  state=UNKNOWN' "$TMP/x2.out" || { cat "$TMP/x2.out"; fail "X2: FEATURE_PROJECT_ROOT 명시가 통하지 않음"; }
# 다른 루트의 기록이 이 루트에 놓여 있어도(복사·이동) 그 기록의 경로는 원래 루트 기준이다 — reconcile·discard 를 하지 않는다
cp "$WT2/.agent-work/.session-x2.codex-turn.json" "$(rec x2)"
for verb in reconcile discard; do
  with_timeout 30 bash "$CAS_ABS" "$verb" x2 > "$TMP/x2.out" 2>&1 && fail "X2: 다른 루트의 기록을 $verb 했다"
  grep -q 'project_root' "$TMP/x2.out" && [ "$(state_of x2)" = UNKNOWN ] || { cat "$TMP/x2.out"; fail "X2($verb): 루트 불일치 거부·기록 보존이 아님"; }
done
rm -f "$(rec x2)"
( cd "$WT2" && with_timeout 30 bash "$CAS_ABS" reconcile x2 ) > "$TMP/x2.out" 2> "$TMP/x2.err"; rc=$?
[ "$rc" -eq 0 ] && [ "$(jq -r .verdict "$TMP/x2.out")" = RECOVERED ] && [ "$(jq -r .state "$WT2/.agent-work/.session-x2.codex-turn.json")" = RESULT_READY ] && [ ! -f "$(rec x2)" ] \
  || { cat "$TMP/x2.err" "$TMP/x2.out"; fail "X2: worktree 에서 실행한 reconcile 이 그 worktree 의 기록을 복구하지 않음(rc=$rc)"; }
git worktree remove --force "$TMP/wt2" >/dev/null 2>&1; git branch -q -D smoke-wt2 >/dev/null 2>&1
pass "X2: 단독 명령은 현재 worktree(또는 FEATURE_PROJECT_ROOT)의 기록만 다룬다 — git 밖·무관한 저장소·다른 루트의 기록은 거부"

# ===== A1~A8: thread 보관(archive) — 호출이 연 thread 는 끝에 보관하고, 재개 전에 원장의 id 로 되살린다(판정·종료 코드 불변, 목록 조회 없음) =====
th_archived() { jq -r --arg t "$1" '.threads[$t].archived // false' "$FAKE_STATE/threads.json"; }
# A1: 신규 호출 — 결과를 받은 뒤 그 thread 를 보관하고 기록에 남긴다
reset_case
ro_call a1 "$TMP/side/a1.json" > "$TMP/a1.log" 2>&1 || { cat "$TMP/a1.log"; fail "A1: 호출 실패"; }
[ "$(th_archived thr-1)" = true ] || fail "A1: 호출이 연 thread 가 보관되지 않음"
jq -e '.thread_archive.status=="archived" and .thread_archive.thread_id=="thr-1"' "$(rec a1)" >/dev/null || fail "A1: 보관 기록 없음: $(jq -c .thread_archive "$(rec a1)")"
# A2: accept 뒤 같은 key — 원장의 thread id 로 되살림 → 재개 → turn → 다시 보관(이 순서만), 목록 조회 없음
accept REVIEWER a1 || fail "A2: accept 실패"
: > "$FAKE_LOG"
ro_call a1 "$TMP/side/a2.json" > "$TMP/a2.log" 2>&1 || { cat "$TMP/a2.log"; fail "A2: 보관된 thread 의 재개 호출 실패"; }
seq="$(grep '^rpc ' "$FAKE_LOG" | awk '{print $2}' | paste -sd' ' -)"
[ "$seq" = "initialize initialized thread/unarchive thread/resume turn/start thread/archive" ] || fail "A2: 되살림→재개→turn→보관 순서가 아님: $seq"
grep -q '^rpc thread/unarchive thread=thr-1$' "$FAKE_LOG" && grep -q '^rpc thread/resume thread=thr-1 ' "$FAKE_LOG" || fail "A2: 원장의 thread id 로 되살리거나 재개하지 않음"
[ "$(th_archived thr-1)" = true ] && jq -e '.thread_archive.unarchived_before_resume==true and .thread_archive.status=="archived"' "$(rec a1)" >/dev/null \
  || fail "A2: 재개 뒤 보관 상태·기록 불일치: $(jq -c .thread_archive "$(rec a1)")"
[ "$(jq -c . "$TMP/side/a2.json")" = '{"ok":true}' ] || fail "A2: 재개 결과 불일치"
! grep -Eq 'thread/list|thread/loaded/list' "$FAKE_LOG" || fail "A2: 목록 조회가 쓰였다"
# A3: 보관 실패 — 결과·상태·종료 코드는 그대로, WARN 과 기록만 남는다
reset_case
FAKE_SCENARIO=archive_error ro_call a3 "$TMP/side/a3.json" > "$TMP/a3.log" 2>&1 || { cat "$TMP/a3.log"; fail "A3: 보관 실패가 호출을 실패시킴"; }
[ "$(jq -c . "$TMP/side/a3.json")" = '{"ok":true}' ] && [ "$(state_of a3)" = CONSUMED ] || fail "A3: 보관 실패가 결과·상태를 바꿈: $(state_of a3)"
jq -e '.thread_archive.status=="failed"' "$(rec a3)" >/dev/null && grep -q 'thread/archive) 실패' "$TMP/a3.log" || { cat "$TMP/a3.log"; fail "A3: 보관 실패가 기록·WARN 으로 남지 않음"; }
# A4: 보관 기능이 없는 서버(구버전) — 신규·재개 모두 종전처럼 진행된다(되살림 실패는 기록만)
reset_case
FAKE_SCENARIO=archive_unsupported ro_call a4 "$TMP/side/a4.json" >/dev/null 2>&1 && accept REVIEWER a4 || fail "A4: 준비 실패"
FAKE_SCENARIO=archive_unsupported ro_call a4 "$TMP/side/a4b.json" > "$TMP/a4.log" 2>&1 || { cat "$TMP/a4.log"; fail "A4: 보관 기능이 없는 서버에서 재개 호출이 실패"; }
grep -q '^rpc thread/resume thread=thr-1 ' "$FAKE_LOG" && [ "$(turns)" -eq 2 ] || fail "A4: 되살림 실패(미지원) 뒤 재개·turn 이 이어지지 않음"
jq -e '.thread_archive.unarchived_before_resume==false and .thread_archive.status=="failed" and any(.notes[]; test("thread/unarchive"))' "$(rec a4)" >/dev/null \
  || fail "A4: 기록 불일치: $(jq -c '{thread_archive,notes}' "$(rec a4)")"
# A5: 보관된 thread 를 되살리지 못함 — 재개가 거부되어 모델 0회 전송 전 실패(새 thread 로 대체하지 않는다)
reset_case
ro_call a5 "$TMP/side/a5.json" >/dev/null 2>&1 && accept REVIEWER a5 || fail "A5: 준비 실패"
: > "$FAKE_LOG"
FAKE_SCENARIO=unarchive_error ro_call a5 "$TMP/side/a5b.json" > "$TMP/a5.log" 2>&1 && fail "A5: 되살리지 못한 보관 thread 의 재개가 성공"
[ "$(state_of a5)" = FAILED_BEFORE_SEND ] && [ "$(code_of a5)" = CODEX_APP_SERVER_THREAD_ERROR ] && [ "$(turns)" -eq 0 ] || fail "A5: 모델 0회 전송 전 실패가 아님: $(state_of a5) $(code_of a5) turns=$(turns)"
jq -e '.outcome.detail | test("archived")' "$(rec a5)" >/dev/null && ! grep -q '^rpc thread/start' "$FAKE_LOG" || fail "A5: 거부 사유(보관됨)가 기록에 없거나 새 thread 를 만들었다"
# A6: 되살림 요청에 응답이 없음 — 되살렸는지 알 수 없으므로 재개하지 않고 멈춘다
reset_case
ro_call a6 "$TMP/side/a6.json" >/dev/null 2>&1 && accept REVIEWER a6 || fail "A6: 준비 실패"
: > "$FAKE_LOG"
CODEX_APP_SERVER_RPC_TIMEOUT_SEC=1 FAKE_SCENARIO=unarchive_hang ro_call a6 "$TMP/side/a6b.json" > "$TMP/a6.log" 2>&1 && fail "A6: 응답 없는 되살림 뒤 진행됨"
[ "$(state_of a6)" = FAILED_BEFORE_SEND ] && [ "$(code_of a6)" = CODEX_APP_SERVER_RPC_TIMEOUT ] && ! grep -q '^rpc thread/resume' "$FAKE_LOG" && [ "$(turns)" -eq 0 ] \
  || fail "A6: 상태/코드/전송 불일치: $(state_of a6) $(code_of a6)"
# A7: 완료 불명(UNKNOWN) — 서버가 살아 있어도 보관하지 않는다(turn 이 아직 돌 수 있고 사용자가 확인·reconcile 해야 한다)
reset_case
CODEX_APP_SERVER_TURN_TIMEOUT_SEC=1 FAKE_SCENARIO=hang_turn ro_call a7 "$TMP/side/a7.json" > "$TMP/a7.log" 2>&1 && fail "A7: 끝나지 않는 turn 이 성공"
[ "$(state_of a7)" = UNKNOWN ] && ! grep -q '^rpc thread/archive' "$FAKE_LOG" && [ "$(th_archived thr-1)" = false ] && jq -e '.thread_archive == null' "$(rec a7)" >/dev/null \
  || fail "A7: 불명 호출의 thread 를 보관함: $(state_of a7) $(jq -c .thread_archive "$(rec a7)")"
# A8: thread 를 연 뒤의 전송 전 실패(설정 불일치) — turn 없이 멈추고 그 thread 는 보관한다
reset_case
FAKE_SCENARIO=settings_model ro_call a8 "$TMP/side/a8.json" > "$TMP/a8.log" 2>&1 && fail "A8: 설정 불일치가 성공"
[ "$(state_of a8)" = FAILED_BEFORE_SEND ] && [ "$(code_of a8)" = CODEX_APP_SERVER_SETTINGS_MISMATCH ] && [ "$(turns)" -eq 0 ] && [ "$(th_archived thr-1)" = true ] \
  || fail "A8: 상태/코드/보관 불일치: $(state_of a8) $(code_of a8) archived=$(th_archived thr-1)"
[ "$(execs)" -eq 0 ] || fail "A: codex exec 가 호출됨"
pass "A1~A8: 호출이 연 thread 는 끝에 보관(실패는 WARN·기록만, 판정 불변), 재개는 원장 id 로 되살린 뒤(목록 조회 없음), 되살리지 못하면 재개 거부로 모델 0회 실패, 응답 없음은 멈춤, 불명은 보관 안 함, 전송 전 실패도 보관"

# ===== W: 최종 메시지 공백 폭주 감시(출력 스키마 JSON 이 공백만 계속 내는 퇴화) — 감지하면 turn 을 중단하고 결과를 쓰지 않는다, 재전송 없음 =====
interrupts() { grep -c '^rpc turn/interrupt ' "$FAKE_LOG" || true; }
evlog() { jq -r '.events_log' "$(rec "$1")"; }
# W1: 여러 delta 에 걸쳐 공백이 누적돼 기본 한도(2000)를 넘음 → interrupt 1회 → interrupted 로 끝남 → TURN_FAILED, 결과·세션 없음
reset_case
CODEX_APP_SERVER_TURN_TIMEOUT_SEC=20 FAKE_SCENARIO=ws_flood ro_call w1 "$TMP/side/w1.json" > "$TMP/w1.log" 2>&1 && fail "W1: 공백 폭주 turn 이 성공"
[ "$(state_of w1)" = TURN_FAILED ] && [ "$(code_of w1)" = CODEX_APP_SERVER_OUTPUT_DEGENERATE ] || { cat "$TMP/w1.log"; fail "W1: 상태/코드 불일치: $(state_of w1) $(code_of w1)"; }
[ "$(turns)" -eq 1 ] && [ "$(interrupts)" -eq 1 ] || fail "W1: turn/start $(turns)회·turn/interrupt $(interrupts)회 — 각각 1회여야 한다"
[ ! -f "$TMP/side/w1.json" ] && [ ! -f .agent-work/.session-w1.codex.json.new ] || fail "W1: 결과·세션이 생김"
grep -q '^rpc initialize .* optOut=1 deltaOptOut=no$' "$FAKE_LOG" || fail "W1: 감시 중인데 delta 를 opt-out 했다: $(grep '^rpc initialize' "$FAKE_LOG")"
jq -e '.watchdog == {whitespace_run_chars:2000, grace_ms:30000, active:true} and .output_degenerate.whitespace_run_chars >= 2000 and .output_degenerate.item_id == "m-1"' "$(rec w1)" >/dev/null \
  || fail "W1: 기록의 감시 사양·감지 정보 불일치: $(jq -c '{watchdog, output_degenerate}' "$(rec w1)")"
grep -q '"feature_skill_note":{"output_degenerate"' "$(evlog w1)" && ! grep -q '"item/agentMessage/delta"' "$(evlog w1)" || fail "W1: 이벤트 로그에 감지 메모가 없거나 delta 원문이 남음"
[ "$(grep -c . .agent-work/usage.jsonl)" -eq 1 ] || fail "W1: usage 행이 1개가 아님"
# W2: 서버가 중단을 받아들이지 않음 → 유예 뒤 UNKNOWN(서버 종료로 생성도 끊는다), thread 보관 안 함, 재실행은 모델 0회
reset_case
CODEX_APP_SERVER_TURN_TIMEOUT_SEC=20 CODEX_APP_SERVER_WHITESPACE_GRACE_SEC=1 FAKE_SCENARIO=ws_flood,ws_ignore_interrupt ro_call w2 "$TMP/side/w2.json" > "$TMP/w2.log" 2>&1 && fail "W2: 중단되지 않은 폭주 turn 이 성공"
[ "$(state_of w2)" = UNKNOWN ] && [ "$(code_of w2)" = CODEX_APP_SERVER_OUTPUT_DEGENERATE ] && [ "$(interrupts)" -eq 1 ] && ! grep -q '^rpc thread/archive' "$FAKE_LOG" \
  || { cat "$TMP/w2.log"; fail "W2: 상태/코드/중단/보관 불일치: $(state_of w2) $(code_of w2) interrupts=$(interrupts)"; }
jq -e '.server.forced != null or .server.exit_code != null or .server.signal != null' "$(rec w2)" >/dev/null || fail "W2: 서버 종료 정보가 기록에 없음: $(jq -c .server "$(rec w2)")"
: > "$FAKE_LOG"
FAKE_SCENARIO=ws_flood ro_call w2 "$TMP/side/w2.json" > "$TMP/w2b.log" 2>&1 && fail "W2: 불명 기록 위 재실행이 성공"
[ "$(turns)" -eq 0 ] || fail "W2: 불명 기록 위 재실행이 새 turn 을 보냈다(자동 재전송)"
# W3: 감지 뒤 서버가 completed 로 끝냄 → 결과 거부(REJECTED), 결과 파일 없음
reset_case
FAKE_SCENARIO=ws_flood_complete ro_call w3 "$TMP/side/w3.json" > "$TMP/w3.log" 2>&1 && fail "W3: 감지된 turn 의 완료 결과를 썼다"
[ "$(state_of w3)" = REJECTED ] && [ "$(code_of w3)" = CODEX_APP_SERVER_OUTPUT_DEGENERATE ] && [ ! -f "$TMP/side/w3.json" ] || fail "W3: 상태/코드/결과 불일치: $(state_of w3) $(code_of w3)"
# W4: 한도보다 짧은 공백 덩어리(글자로 끊김)는 정상 완료
reset_case
FAKE_WS_CHARS=1500 FAKE_SCENARIO=ws_below ro_call w4 "$TMP/side/w4.json" > "$TMP/w4.log" 2>&1 || { cat "$TMP/w4.log"; fail "W4: 한도 미만 공백에서 실패"; }
[ "$(jq -c . "$TMP/side/w4.json")" = '{"ok":true}' ] && [ "$(interrupts)" -eq 0 ] && jq -e '.output_degenerate == null' "$(rec w4)" >/dev/null || fail "W4: 한도 미만 공백을 폭주로 봤다"
# W5: 한도 0 = 감시 끔 — delta 를 종전대로 opt-out 하고 폭주 뒤 완료도 결과로 쓴다(종전 동작)
reset_case
CODEX_APP_SERVER_WHITESPACE_RUN_LIMIT=0 FAKE_SCENARIO=ws_flood_complete ro_call w5 "$TMP/side/w5.json" > "$TMP/w5.log" 2>&1 || { cat "$TMP/w5.log"; fail "W5: 감시를 끈 호출이 실패"; }
grep -q '^rpc initialize .* optOut=2 deltaOptOut=yes$' "$FAKE_LOG" && jq -e '.watchdog.active == false and (.state == "CONSUMED" or .state == "RESULT_READY")' "$(rec w5)" >/dev/null && [ "$(interrupts)" -eq 0 ] \
  || fail "W5: 감시를 껐는데 delta 를 구독했거나 중단함: $(grep '^rpc initialize' "$FAKE_LOG") $(jq -c '{state, watchdog}' "$(rec w5)")"
# W6: 설정 값 오류 → 전송 전 실패(모델 0회)
reset_case
CODEX_APP_SERVER_WHITESPACE_RUN_LIMIT=abc ro_call w6 "$TMP/side/w6.json" > "$TMP/w6.log" 2>&1 && fail "W6: 잘못된 한도 값으로 실행됨"
expect_fail W6 "$TMP/w6.log" "CODEX_APP_SERVER_WHITESPACE_RUN_LIMIT='abc'"
[ "$(turns)" -eq 0 ] && [ "$(spawns)" -eq 0 ] || fail "W6: 설정 오류인데 서버를 띄웠다"
# W7: 설치된 codex 가 delta 알림을 내지 않음 → WARN, 감시 꺼짐(active:false), 호출은 종전대로
reset_case; rm -f .agent-work/.codex-app-server-preflight.json
FAKE_SCHEMA_DROP=item/agentMessage/delta ro_call w7 "$TMP/side/w7.json" > "$TMP/w7.log" 2>&1 || { cat "$TMP/w7.log"; fail "W7: delta 미지원 codex 에서 호출 실패"; }
grep -q 'item/agentMessage/delta 알림을 내지 않는다' "$TMP/w7.log" && jq -e '.watchdog.active == false' "$(rec w7)" >/dev/null || fail "W7: 미지원 경고 또는 active:false 기록 없음"
rm -f .agent-work/.codex-app-server-preflight.json
# W8: 설정한 한도가 실제 기준이다 — 폭주량(3000)보다 큰 한도(5000)면 감지하지 않고 turn 한도에서 멈춘다(감지 코드 아님)
reset_case
CODEX_APP_SERVER_WHITESPACE_RUN_LIMIT=5000 CODEX_APP_SERVER_TURN_TIMEOUT_SEC=2 FAKE_SCENARIO=ws_flood ro_call w8 "$TMP/side/w8.json" > "$TMP/w8.log" 2>&1 && fail "W8: 끝나지 않는 turn 이 성공"
[ "$(state_of w8)" = UNKNOWN ] && [ "$(code_of w8)" = CODEX_APP_SERVER_TURN_TIMEOUT ] && jq -e '.output_degenerate == null and .watchdog.whitespace_run_chars == 5000' "$(rec w8)" >/dev/null \
  || fail "W8: 한도 미만 폭주를 감지했거나 설정 한도가 기록되지 않음: $(state_of w8) $(code_of w8)"
# W9: 감지 뒤 유예 안에 turn/completed 가 오지 않아 UNKNOWN 이 됐지만 thread 기록에는 그 turn 이 completed 로 남은 경우 —
#     reconcile 은 결과로 복구하지 않는다(실행 경로의 W3 거부와 같은 뜻). 기록 그대로, 결과 없음, 재실행은 불명으로 멈추고 새 turn 없음
reset_case
CODEX_APP_SERVER_WHITESPACE_GRACE_SEC=1 FAKE_SCENARIO=ws_flood_complete,hang_turn ro_call w9 "$TMP/side/w9.json" > "$TMP/w9.log" 2>&1 && fail "W9: 완료 이벤트 없이 멈춘 폭주 turn 이 성공"
[ "$(state_of w9)" = UNKNOWN ] && [ "$(code_of w9)" = CODEX_APP_SERVER_OUTPUT_DEGENERATE ] && jq -e '.output_degenerate.whitespace_run_chars >= 2000' "$(rec w9)" >/dev/null \
  || { cat "$TMP/w9.log"; fail "W9: 상태/코드/감지 기록 불일치: $(state_of w9) $(code_of w9)"; }
cp "$(rec w9)" "$TMP/w9-record.json"
verdict="$(cli reconcile w9 2>"$TMP/w9r.err")" || { cat "$TMP/w9r.err"; fail "W9: reconcile 실행 실패"; }
[ "$(printf '%s' "$verdict" | jq -r '.verdict')" = OUTPUT_DEGENERATE ] && [ "$(printf '%s' "$verdict" | jq -r '.evidence.turn_status')" = completed ] \
  || fail "W9: 폭주를 감지한 호출의 완료 turn 을 reconcile 이 복구 대상으로 봤다: $verdict"
cmp -s "$(rec w9)" "$TMP/w9-record.json" && [ ! -f "$TMP/side/w9.json" ] && [ "$(turns)" -eq 1 ] || fail "W9: reconcile 이 기록을 바꿨거나 결과·새 turn 이 생김"
ro_call w9 "$TMP/side/w9.json" > "$TMP/w9b.log" 2>&1 && fail "W9: 불명 기록 위 재실행이 성공"
expect_fail W9 "$TMP/w9b.log" CODEX_TURN_UNCERTAIN
[ "$(turns)" -eq 1 ] && [ ! -f "$TMP/side/w9.json" ] || fail "W9: 재실행이 새 turn 을 보냈거나 결과를 썼다"
# W10: 감지 뒤 유예(기본 30초)보다 turn 시간 한도(1초)가 먼저 끝남 → TURN_TIMEOUT 으로 UNKNOWN 이어도 감지 정보는 기록에 남는다(감지 즉시 기록) —
#      thread 기록의 그 turn 이 completed 여도 reconcile 은 복구하지 않는다
reset_case
CODEX_APP_SERVER_TURN_TIMEOUT_SEC=1 FAKE_SCENARIO=ws_flood_complete,hang_turn ro_call w10 "$TMP/side/w10.json" > "$TMP/w10.log" 2>&1 && fail "W10: 완료 이벤트 없이 멈춘 폭주 turn 이 성공"
[ "$(state_of w10)" = UNKNOWN ] && [ "$(code_of w10)" = CODEX_APP_SERVER_TURN_TIMEOUT ] && jq -e '.output_degenerate.whitespace_run_chars >= 2000 and .output_degenerate.turn_id == .turn_id' "$(rec w10)" >/dev/null \
  || { cat "$TMP/w10.log"; fail "W10: 시간 초과로 끝난 폭주 호출의 상태/코드/감지 기록 불일치: $(state_of w10) $(code_of w10) $(jq -c '{turn_id, output_degenerate}' "$(rec w10)")"; }
cp "$(rec w10)" "$TMP/w10-record.json"
verdict="$(cli reconcile w10 2>"$TMP/w10r.err")" || { cat "$TMP/w10r.err"; fail "W10: reconcile 실행 실패"; }
[ "$(printf '%s' "$verdict" | jq -r '.verdict')" = OUTPUT_DEGENERATE ] || fail "W10: 시간 초과로 끝난 폭주 호출의 완료 turn 을 reconcile 이 복구 대상으로 봤다: $verdict"
cmp -s "$(rec w10)" "$TMP/w10-record.json" && [ ! -f "$TMP/side/w10.json" ] && [ "$(turns)" -eq 1 ] || fail "W10: reconcile 이 기록을 바꿨거나 결과·새 turn 이 생김"
# W11: turn/start 응답보다 delta 가 먼저 와서(turn id 확정 전) 감지한 뒤 서버가 죽음 → EXITED 로 UNKNOWN, 기록의 turn_id 는 비었지만
#      감지 정보에 그 turn id 가 남아 reconcile(clientId 로 turn 을 찾음)이 복구하지 않는다
reset_case
FAKE_SCENARIO=reorder,ws_flood_complete,crash_before_completed ro_call w11 "$TMP/side/w11.json" > "$TMP/w11.log" 2>&1 && fail "W11: 죽은 서버의 폭주 turn 이 성공"
[ "$(state_of w11)" = UNKNOWN ] && [ "$(code_of w11)" = CODEX_APP_SERVER_EXITED ] && jq -e '.turn_id == null and .output_degenerate.turn_id == "turn-1" and .output_degenerate.whitespace_run_chars >= 2000' "$(rec w11)" >/dev/null \
  || { cat "$TMP/w11.log"; fail "W11: turn id 확정 전 감지가 기록에 없음: $(state_of w11) $(code_of w11) $(jq -c '{turn_id, output_degenerate}' "$(rec w11)")"; }
verdict="$(cli reconcile w11 2>"$TMP/w11r.err")" || { cat "$TMP/w11r.err"; fail "W11: reconcile 실행 실패"; }
[ "$(printf '%s' "$verdict" | jq -r '.verdict')" = OUTPUT_DEGENERATE ] && [ "$(printf '%s' "$verdict" | jq -r '.evidence.turn_id')" = turn-1 ] && [ ! -f "$TMP/side/w11.json" ] \
  || fail "W11: turn id 확정 전에 감지한 폭주 turn 을 reconcile 이 복구 대상으로 봤다: $verdict"
# W12: 같은 thread 의 다른 turn(turn id 확정 전에 도착)이 공백 폭주여도 이 호출의 turn 은 정상 — 중단·감지 기록 없음, 결과 수용
reset_case
FAKE_SCENARIO=reorder,ws_other_turn ro_call w12 "$TMP/side/w12.json" > "$TMP/w12.log" 2>&1 || { cat "$TMP/w12.log"; fail "W12: 다른 turn 의 폭주 때문에 정상 호출이 실패"; }
[ "$(jq -c . "$TMP/side/w12.json")" = '{"ok":true}' ] && [ "$(interrupts)" -eq 0 ] && jq -e '.output_degenerate == null' "$(rec w12)" >/dev/null \
  || fail "W12: 다른 turn 의 폭주가 이 호출의 감지로 남음: interrupts=$(interrupts) $(jq -c '{state, output_degenerate}' "$(rec w12)")"
# W13: 한 delta 안쪽의 연속 공백(앞뒤가 글자)도 잰다 — 한도 이상이면 감지(완료로 끝나 결과 거부), 한도 미만 덩어리 둘이 글자 하나로 끊기면 정상
reset_case
FAKE_SCENARIO=ws_inner ro_call w13 "$TMP/side/w13.json" > "$TMP/w13.log" 2>&1 && fail "W13: 조각 안쪽 공백 폭주 turn 의 결과를 썼다"
[ "$(state_of w13)" = REJECTED ] && [ "$(code_of w13)" = CODEX_APP_SERVER_OUTPUT_DEGENERATE ] && jq -e '.output_degenerate.whitespace_run_chars == 3000' "$(rec w13)" >/dev/null && [ ! -f "$TMP/side/w13.json" ] \
  || { cat "$TMP/w13.log"; fail "W13: 조각 안쪽 공백 3000자를 놓쳤다: $(state_of w13) $(code_of w13) $(jq -c .output_degenerate "$(rec w13)")"; }
reset_case
FAKE_WS_CHARS=1500 FAKE_SCENARIO=ws_inner ro_call w13b "$TMP/side/w13b.json" > "$TMP/w13b.log" 2>&1 || { cat "$TMP/w13b.log"; fail "W13: 글자로 끊긴 한도 미만 공백에서 실패"; }
[ "$(jq -c . "$TMP/side/w13b.json")" = '{"ok":true}' ] && [ "$(interrupts)" -eq 0 ] && jq -e '.output_degenerate == null' "$(rec w13b)" >/dev/null || fail "W13: 글자로 끊긴 공백 덩어리를 합쳐 셌다"
# W14: 앞 조각 끝 공백과 다음 조각 앞머리 공백이 이어지면 합쳐 잰다(1500 + 1500 = 3000)
reset_case
FAKE_SCENARIO=ws_split ro_call w14 "$TMP/side/w14.json" > "$TMP/w14.log" 2>&1 && fail "W14: 조각 경계에 걸친 공백 폭주 turn 의 결과를 썼다"
[ "$(state_of w14)" = REJECTED ] && [ "$(code_of w14)" = CODEX_APP_SERVER_OUTPUT_DEGENERATE ] && jq -e '.output_degenerate.whitespace_run_chars == 3000' "$(rec w14)" >/dev/null && [ ! -f "$TMP/side/w14.json" ] \
  || { cat "$TMP/w14.log"; fail "W14: 조각 경계에 걸친 공백 3000자를 놓쳤다: $(state_of w14) $(code_of w14) $(jq -c .output_degenerate "$(rec w14)")"; }
# W15: turn id 확정 전에 이 호출의 turn(turn-1)과 같은 thread 의 다른 turn(turn-other)이 차례로 폭주한 뒤 서버가 죽음 —
#      뒤 감지가 앞 감지를 덮어쓰지 않고 turn 별로 남아, reconcile 이 clientId 로 찾은 turn-1 을 복구하지 않는다
reset_case
FAKE_SCENARIO=reorder,ws_flood_complete,ws_other_turn,crash_before_completed ro_call w15 "$TMP/side/w15.json" > "$TMP/w15.log" 2>&1 && fail "W15: 죽은 서버의 폭주 turn 이 성공"
[ "$(state_of w15)" = UNKNOWN ] && [ "$(code_of w15)" = CODEX_APP_SERVER_EXITED ] \
  && jq -e '.turn_id == null and (.output_degenerate_turns | keys) == ["turn-1","turn-other"] and .output_degenerate.turn_id == "turn-1"' "$(rec w15)" >/dev/null \
  || { cat "$TMP/w15.log"; fail "W15: turn 별 감지 기록이 남지 않음: $(state_of w15) $(code_of w15) $(jq -c '{turn_id, output_degenerate, output_degenerate_turns}' "$(rec w15)")"; }
verdict="$(cli reconcile w15 2>"$TMP/w15r.err")" || { cat "$TMP/w15r.err"; fail "W15: reconcile 실행 실패"; }
[ "$(printf '%s' "$verdict" | jq -r '.verdict')" = OUTPUT_DEGENERATE ] && [ "$(printf '%s' "$verdict" | jq -r '.evidence.turn_id')" = turn-1 ] && [ ! -f "$TMP/side/w15.json" ] \
  || fail "W15: 다른 turn 의 감지가 덮어써 이 호출의 폭주 turn 을 reconcile 이 복구 대상으로 봤다: $verdict"
# W15b: 순서를 뒤집어 다른 turn(turn-other)이 먼저 폭주 → 요약(output_degenerate)은 turn-other 를 가리킨다.
#       reconcile 이 요약이 아니라 turn 별 기록으로 turn-1 의 감지를 찾아야 복구하지 않는다(요약만 보면 RECOVERED)
reset_case
FAKE_SCENARIO=reorder,ws_other_turn_first,ws_flood_complete,crash_before_completed ro_call w15b "$TMP/side/w15b.json" > "$TMP/w15b.log" 2>&1 && fail "W15b: 죽은 서버의 폭주 turn 이 성공"
[ "$(state_of w15b)" = UNKNOWN ] && [ "$(code_of w15b)" = CODEX_APP_SERVER_EXITED ] \
  && jq -e '.turn_id == null and (.output_degenerate_turns | keys) == ["turn-1","turn-other"] and .output_degenerate.turn_id == "turn-other"' "$(rec w15b)" >/dev/null \
  || { cat "$TMP/w15b.log"; fail "W15b: 역순 감지 기록 불일치: $(state_of w15b) $(code_of w15b) $(jq -c '{turn_id, output_degenerate, output_degenerate_turns}' "$(rec w15b)")"; }
verdict="$(cli reconcile w15b 2>"$TMP/w15br.err")" || { cat "$TMP/w15br.err"; fail "W15b: reconcile 실행 실패"; }
[ "$(printf '%s' "$verdict" | jq -r '.verdict')" = OUTPUT_DEGENERATE ] && [ "$(printf '%s' "$verdict" | jq -r '.evidence.turn_id')" = turn-1 ] && [ ! -f "$TMP/side/w15b.json" ] \
  || fail "W15b: 요약이 다른 turn 을 가리킬 때 reconcile 이 turn 별 기록을 보지 않고 복구 대상으로 봤다: $verdict"
[ "$(execs)" -eq 0 ] || fail "W: codex exec 가 호출됨"
pass "W1~W15b: 공백 폭주(여러 delta 누적) 감지 → interrupt 1회·결과 없음(TURN_FAILED), 중단 불응은 유예 뒤 UNKNOWN·재실행 모델 0회, 감지 뒤 완료는 결과 거부, 한도 미만은 정상, 한도 0 은 종전 동작, 값 오류는 전송 전 실패, delta 미지원은 WARN·감시 꺼짐, 설정 한도가 실제 기준(W8), 불명 뒤 reconcile 은 완료 출력을 복구하지 않음(W9), 감지는 즉시 기록돼 시간 초과·서버 종료로 끝나도 reconcile 이 복구하지 않음(W10·W11 — turn id 확정 전 감지 포함), 다른 turn 의 폭주는 이 호출과 무관(W12), 조각 안쪽·조각 경계의 연속 공백도 잰다(W13·W14), turn id 확정 전 여러 turn 의 감지는 turn 별로 남아 서로 덮어쓰지 않고, 요약이 다른 turn 을 가리켜도 reconcile 은 turn 별 기록으로 판정한다(W15·W15b)"

# ===== R: 승인 거절과 turn ID 확정의 경쟁 조건 — 어느 시점의 거절이든 이 호출의 turn 에 interrupt 1회, 거절은 즉시 저널에, 중단되지 않으면 유예 뒤 UNKNOWN =====
APPROVAL_RACE_REPEAT="${APPROVAL_RACE_REPEAT:-3}"
declines() { grep -c '^approval-response {"decision":"decline"}' "$FAKE_LOG" || true; }
r_denied() { # 사례 key — 승인 거절로 중단된 호출의 공통 단언(REJECTED, 결과 없음, 이 호출 turn 에 interrupt 1회, 거절 기록이 turn 에 결속)
  local c="$1" k="$2"
  [ "$(state_of "$k")" = REJECTED ] && [ "$(code_of "$k")" = CODEX_APP_SERVER_REQUEST_DENIED ] || { cat "$TMP/$k.log"; fail "$c: 상태/코드 불일치: $(state_of "$k") $(code_of "$k")"; }
  [ ! -f "$TMP/side/$k.json" ] || fail "$c: 결과 파일이 생김"
  [ "$(interrupts)" -eq 1 ] && grep -q '^rpc turn/interrupt thread=thr-1 turn=turn-1$' "$FAKE_LOG" || fail "$c: turn/interrupt $(interrupts)회 또는 대상 불일치: $(grep '^rpc turn/interrupt' "$FAKE_LOG")"
  [ "$(declines)" -ge 1 ] && ! grep -q '^approval-response {"decision":"accept' "$FAKE_LOG" || fail "$c: decline 응답이 없거나 수락함"
  jq -e '(.server_requests | length) >= 1 and all(.server_requests[]; .after_send == true and .turn_id == "turn-1")
         and (.turn_interrupts | map(select(.sent)) | map(.reason)) == ["request_denied"]
         and .request_denial.thread_id == "thr-1" and .request_denial.turn_id == "turn-1" and .request_denial.grace_ms == 30000 and (.request_denial.interrupt_at | type) == "string"
         and .timeouts.deny_grace_ms == 30000' "$(rec "$k")" >/dev/null \
    || fail "$c: 기록 불일치: $(jq -c '{server_requests, turn_interrupts, request_denial, timeouts}' "$(rec "$k")")"
  [ "$(execs)" -eq 0 ] || fail "$c: codex exec 가 호출됨"
}
# R1~R3: 응답 전 승인 / 응답과 한 번의 write / 확정 뒤 승인(기존 approval) — 경쟁 사례는 반복한다
for sc in approval_early approval_same_write approval; do
  i=0
  while [ "$i" -lt "$APPROVAL_RACE_REPEAT" ]; do
    reset_case
    CODEX_APP_SERVER_TURN_TIMEOUT_SEC=20 FAKE_SCENARIO="$sc" ro_call r1 "$TMP/side/r1.json" > "$TMP/r1.log" 2>&1 && fail "R($sc): 승인 요청이 있었는데 성공"
    r_denied "R($sc #$i)" r1
    i=$((i + 1))
  done
done
# R4: 승인 요청 2개 → interrupt 1회, 거절 항목 2개
reset_case
CODEX_APP_SERVER_TURN_TIMEOUT_SEC=20 FAKE_SCENARIO=approval_twice ro_call r4 "$TMP/side/r4.json" > "$TMP/r4.log" 2>&1 && fail "R4: 승인 요청이 있었는데 성공"
r_denied R4 r4
[ "$(declines)" -eq 2 ] && jq -e '(.server_requests | length) == 2' "$(rec r4)" >/dev/null || fail "R4: 거절 응답 $(declines)개 / 기록 $(jq '.server_requests | length' "$(rec r4)")개 — 각각 2여야 한다"
# R5: 요청 파라미터의 thread/turn ID 가 달라도 대상은 이 호출의 turn
reset_case
CODEX_APP_SERVER_TURN_TIMEOUT_SEC=20 FAKE_SCENARIO=approval_foreign_ids ro_call r5 "$TMP/side/r5.json" > "$TMP/r5.log" 2>&1 && fail "R5: 승인 요청이 있었는데 성공"
r_denied R5 r5
! grep -q '^rpc turn/interrupt .*turn-x' "$FAKE_LOG" || fail "R5: 요청 파라미터의 turn ID 로 interrupt 했다"
# R6: 승인 요청 직후 turn 이 스스로 완료 → interrupt 0, REJECTED, 결과 없음
reset_case
CODEX_APP_SERVER_TURN_TIMEOUT_SEC=20 FAKE_SCENARIO=approval_self_complete ro_call r6 "$TMP/side/r6.json" > "$TMP/r6.log" 2>&1 && fail "R6: 승인 요청이 있었는데 성공"
[ "$(state_of r6)" = REJECTED ] && [ "$(code_of r6)" = CODEX_APP_SERVER_REQUEST_DENIED ] && [ ! -f "$TMP/side/r6.json" ] && [ "$(interrupts)" -eq 0 ] \
  && jq -e '.request_denial == null and .turn_interrupts == [] and (.server_requests | length) == 1' "$(rec r6)" >/dev/null \
  || { cat "$TMP/r6.log"; fail "R6: 완료된 turn 에 interrupt 했거나 판정 불일치: $(state_of r6) $(code_of r6) interrupts=$(interrupts) $(jq -c '{request_denial, turn_interrupts}' "$(rec r6)")"; }
# R7: interrupt 무시 / 오류 / 무응답 + 일반 turn 한도 0 → 승인 거절 유예 뒤 UNKNOWN, thread 보관 안 함, 재실행은 새 turn 0
for sc in approval_ignore_interrupt approval_interrupt_error approval_interrupt_hang; do
  reset_case
  CODEX_APP_SERVER_TURN_TIMEOUT_SEC=0 CODEX_APP_SERVER_DENY_GRACE_SEC=1 FAKE_SCENARIO="$sc" ro_call r7 "$TMP/side/r7.json" > "$TMP/r7.log" 2>&1 && fail "R7($sc): 끝나지 않은 turn 이 성공"
  [ "$(state_of r7)" = UNKNOWN ] && [ "$(code_of r7)" = CODEX_APP_SERVER_REQUEST_DENIED_TIMEOUT ] && [ "$(interrupts)" -eq 1 ] && ! grep -q '^rpc thread/archive' "$FAKE_LOG" && [ ! -f "$TMP/side/r7.json" ] \
    || { cat "$TMP/r7.log"; fail "R7($sc): 상태/코드/중단/보관 불일치: $(state_of r7) $(code_of r7) interrupts=$(interrupts)"; }
  jq -e '.request_denial.timed_out == true and (.request_denial.timed_out_at | type) == "string" and .request_denial.grace_ms == 1000
         and .request_denial.thread_id == "thr-1" and .request_denial.turn_id == "turn-1" and (.outcome.detail | contains("1000ms"))' "$(rec r7)" >/dev/null \
    || fail "R7($sc): 유예 초과 기록 불일치: $(jq -c '{request_denial, outcome}' "$(rec r7)")"
  : > "$FAKE_LOG"
  FAKE_SCENARIO=approval ro_call r7 "$TMP/side/r7.json" > "$TMP/r7b.log" 2>&1 && fail "R7($sc): 불명 기록 위 재실행이 성공"
  [ "$(turns)" -eq 0 ] || fail "R7($sc): 불명 기록 위 재실행이 새 turn 을 보냈다"
done
# R8: 유예 0 은 무제한이 아니다 → 모델 0회 실패
reset_case
CODEX_APP_SERVER_DENY_GRACE_SEC=0 ro_call r8 "$TMP/side/r8.json" > "$TMP/r8.log" 2>&1 && fail "R8: 유예 0 으로 실행됨"
expect_fail R8 "$TMP/r8.log" "CODEX_APP_SERVER_DENY_GRACE_SEC='0'"
[ "$(turns)" -eq 0 ] && [ "$(spawns)" -eq 0 ] || fail "R8: 설정 오류인데 서버를 띄웠다"
# R9: 일반 turn 한도가 먼저 끝남 → TURN_TIMEOUT, interrupt 는 여전히 1회(한도의 interrupt 는 이유만 남는다)
reset_case
CODEX_APP_SERVER_TURN_TIMEOUT_SEC=1 CODEX_APP_SERVER_DENY_GRACE_SEC=5 FAKE_SCENARIO=approval_ignore_interrupt ro_call r9 "$TMP/side/r9.json" > "$TMP/r9.log" 2>&1 && fail "R9: 끝나지 않은 turn 이 성공"
[ "$(state_of r9)" = UNKNOWN ] && [ "$(code_of r9)" = CODEX_APP_SERVER_TURN_TIMEOUT ] && [ "$(interrupts)" -eq 1 ] \
  && jq -e '(.turn_interrupts | map([.reason, .sent])) == [["request_denied", true], ["turn_timeout", false]] and (.request_denial.timed_out // false) == false' "$(rec r9)" >/dev/null \
  || { cat "$TMP/r9.log"; fail "R9: 상태/코드/interrupt 불일치: $(state_of r9) $(code_of r9) interrupts=$(interrupts) $(jq -c .turn_interrupts "$(rec r9)")"; }
# R10: 공백 폭주 + 승인 → 두 감시기가 겹쳐도 interrupt 1회, 판정은 기존 공백 폭주 판정
reset_case
CODEX_APP_SERVER_TURN_TIMEOUT_SEC=20 FAKE_SCENARIO=ws_flood,approval ro_call r10 "$TMP/side/r10.json" > "$TMP/r10.log" 2>&1 && fail "R10: 폭주·승인 turn 이 성공"
[ "$(state_of r10)" = TURN_FAILED ] && [ "$(code_of r10)" = CODEX_APP_SERVER_OUTPUT_DEGENERATE ] && [ "$(interrupts)" -eq 1 ] && [ ! -f "$TMP/side/r10.json" ] \
  && jq -e '(.turn_interrupts | map(.reason) | sort) == ["output_degenerate", "request_denied"] and (.turn_interrupts | map(select(.sent)) | length) == 1' "$(rec r10)" >/dev/null \
  || { cat "$TMP/r10.log"; fail "R10: 상태/코드/interrupt 불일치: $(state_of r10) $(code_of r10) interrupts=$(interrupts) $(jq -c .turn_interrupts "$(rec r10)")"; }
# R11: 런타임 강제 종료 — 거절은 응답 전에 저널에 남는다(turn ID 확정 전 / 확정 뒤)
r_kill() { # key 시나리오 기다릴-로그-패턴
  local k="$1" sc="$2" want="$3" bg pid srv n=0
  reset_case
  CODEX_APP_SERVER_TURN_TIMEOUT_SEC=20 FAKE_SCENARIO="$sc" ro_call "$k" "$TMP/side/$k.json" > "$TMP/$k.log" 2>&1 &
  bg=$!
  until grep -q "$want" "$FAKE_LOG" || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
  grep -q "$want" "$FAKE_LOG" || fail "R11($sc): '$want' 가 가짜 서버 로그에 찍히지 않음"
  pid="$(jq -r '.runtime_pid' "$(rec "$k")")"; srv="$(pgrep -P "$pid" | head -1)"
  kill -9 "$pid" || fail "R11($sc): 런타임($pid)을 죽이지 못함"
  wait "$bg"
  n=0; while [ -n "$srv" ] && kill -0 "$srv" 2>/dev/null && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
}
r_kill r11a approval_hold_response '^approval-response'
jq -e '(.server_requests | length) == 1 and .server_requests[0].after_send == true and .server_requests[0].turn_id == null
       and .server_requests[0].method == "item/commandExecution/requestApproval" and .request_denial == null' "$(rec r11a)" >/dev/null \
  || fail "R11a: turn ID 확정 전 거절이 저널에 없음: $(jq -c '{state, server_requests, request_denial}' "$(rec r11a)")"
r_kill r11b approval_ignore_interrupt '^rpc turn/interrupt '
grep -q '^approval-response' "$FAKE_LOG" || fail "R11b: 거절 응답이 없음"
jq -e '(.server_requests | length) == 1 and .server_requests[0].after_send == true and .server_requests[0].turn_id == "turn-1"
       and .request_denial.turn_id == "turn-1" and .request_denial.thread_id == "thr-1"' "$(rec r11b)" >/dev/null \
  || fail "R11b: turn ID 확정 뒤 거절·중단 기록이 저널에 없음: $(jq -c '{state, server_requests, request_denial}' "$(rec r11b)")"
# R12: 승인 없는 정상 호출 — server_requests 빈 배열, request_denial 없음
reset_case
ro_call r12 "$TMP/side/r12.json" > "$TMP/r12.log" 2>&1 || { cat "$TMP/r12.log"; fail "R12: 정상 호출 실패"; }
jq -e '.server_requests == [] and .request_denial == null and .turn_interrupts == []' "$(rec r12)" >/dev/null || fail "R12: 승인 없는 호출의 기록 불일치: $(jq -c '{server_requests, request_denial, turn_interrupts}' "$(rec r12)")"
[ "$(execs)" -eq 0 ] || fail "R: codex exec 가 호출됨"
pass "R1~R12: 응답 전·한 번의 write·확정 뒤 승인 모두 이 호출 turn 에 interrupt 1회·REJECTED(반복 ${APPROVAL_RACE_REPEAT}회), 승인 2개도 1회, 요청 ID 무시, 스스로 완료면 interrupt 0, 중단 불응은 유예 뒤 REQUEST_DENIED_TIMEOUT·재실행 새 turn 0, 유예 0 은 전송 전 실패, 일반 한도·공백 폭주와 겹쳐도 interrupt 1회, 강제 종료 뒤에도 거절이 저널에 남음, 승인 없는 호출은 빈 기록"

# ===== RC: reconcile 은 거절 증거(저널의 server_requests·request_denial·turn_interrupts·거절 종료 코드, 저널에 거절 항목이 없으면 이 호출의 이벤트 로그 — 열 수 없거나 비었거나 읽을 수 없는 줄이 실행 중 센 parse_errors 보다 많으면 증거 부족)가 있는 호출의 완료 turn 을 결과로 복구하지 않는다 =====
rc_verdict() { # 사례 key → reconcile 출력(기록 바이트 불변·결과 없음·새 turn 0 확인)
  local c="$1" k="$2" v
  cp "$(rec "$k")" "$TMP/$k-record.json"
  v="$(cli reconcile "$k" 2>"$TMP/${k}r.err")" || { cat "$TMP/${k}r.err"; fail "$c: reconcile 실행 실패"; }
  cmp -s "$(rec "$k")" "$TMP/$k-record.json" && [ ! -f "$TMP/side/$k.json" ] && [ "$(turns)" -eq 1 ] || fail "$c: reconcile 이 기록을 바꿨거나 결과·새 turn 이 생김: $v"
  printf '%s' "$v"
}
# RC1: 강제 종료 기록(turn ID 확정 전 / 확정 뒤) + thread 기록에는 그 turn 이 completed → REQUEST_DENIED(저널)
for sc in approval_hold_response approval_ignore_interrupt; do
  want='^approval-response'; [ "$sc" = approval_hold_response ] || want='^rpc turn/interrupt '
  r_kill rc1 "$sc,approval_record_completed" "$want"
  verdict="$(rc_verdict "RC1($sc)" rc1)"
  [ "$(printf '%s' "$verdict" | jq -r '.verdict')" = REQUEST_DENIED ] && [ "$(printf '%s' "$verdict" | jq -r '.evidence.denial_source')" = journal ] \
    && [ "$(printf '%s' "$verdict" | jq -r '.evidence.turn_status')" = completed ] || fail "RC1($sc): 거절한 호출의 완료 turn 을 복구 대상으로 봤다: $verdict"
done
# RC2: 유예 초과 UNKNOWN 기록을 옛 런타임 형식(server_requests·request_denial·turn_interrupts 없음, 거절 종료 코드 아님)으로 바꾼 기록 — 이벤트 로그의 서버 요청 줄로 REQUEST_DENIED
reset_case
CODEX_APP_SERVER_DENY_GRACE_SEC=1 FAKE_SCENARIO=approval_ignore_interrupt,approval_record_completed ro_call rc2 "$TMP/side/rc2.json" > "$TMP/rc2.log" 2>&1 && fail "RC2: 끝나지 않은 turn 이 성공"
[ "$(state_of rc2)" = UNKNOWN ] && [ "$(code_of rc2)" = CODEX_APP_SERVER_REQUEST_DENIED_TIMEOUT ] || { cat "$TMP/rc2.log"; fail "RC2: 상태/코드 불일치: $(state_of rc2) $(code_of rc2)"; }
cp "$(rec rc2)" "$TMP/rc2-full.json"
jq 'del(.server_requests, .request_denial, .turn_interrupts, .log_state) | .outcome.code = "CODEX_APP_SERVER_TURN_TIMEOUT"' "$TMP/rc2-full.json" > "$TMP/rc2-old.json" && cp "$TMP/rc2-old.json" "$(rec rc2)" || fail "RC2: 옛 기록 만들기 실패"
verdict="$(rc_verdict RC2 rc2)"
[ "$(printf '%s' "$verdict" | jq -r '.verdict')" = REQUEST_DENIED ] && [ "$(printf '%s' "$verdict" | jq -r '.evidence.denial_source')" = events_log ] \
  || fail "RC2: 저널 항목이 없는 기록에서 이벤트 로그의 서버 요청을 보지 않았다: $verdict"
grep -v '"method":"item/commandExecution/requestApproval"' "$(evlog rc2)" > "$TMP/rc3-events.jsonl"
grep -q . "$TMP/rc3-events.jsonl" && ! grep -q 'requestApproval' "$TMP/rc3-events.jsonl" || fail "RC3: 이벤트 로그 사본 만들기 실패"
# RC3: server_requests 만 빠지고 거절 중단 기록(request_denial·turn_interrupts)과 거절 종료 코드가 남은 기록 — 로그에 서버 요청 줄이 없어도 REQUEST_DENIED(저널)
jq --arg ev "$TMP/rc3-events.jsonl" 'del(.server_requests) | .events_log = $ev' "$TMP/rc2-full.json" > "$TMP/rc3.json" && cp "$TMP/rc3.json" "$(rec rc2)" || fail "RC3: 기록 사본 만들기 실패"
verdict="$(rc_verdict RC3 rc2)"
[ "$(printf '%s' "$verdict" | jq -r '.verdict')" = REQUEST_DENIED ] \
  && printf '%s' "$verdict" | jq -e '.evidence.denial_source == "journal" and .evidence.denial_fields == ["request_denial", "turn_interrupts", "outcome"]' >/dev/null \
  || fail "RC3: 거절 중단 기록·거절 종료 코드가 남은 호출을 복구 대상으로 봤다: $verdict"
# RC4: 옛 형식 기록의 이벤트 로그를 열 수 없으면 거절이 없었다고 보지 않는다 — INSUFFICIENT_EVIDENCE(기록·결과 불변)
jq --arg ev "$TMP/rc4-missing.jsonl" '.events_log = $ev' "$TMP/rc2-old.json" > "$TMP/rc4.json" && cp "$TMP/rc4.json" "$(rec rc2)" || fail "RC4: 기록 사본 만들기 실패"
verdict="$(rc_verdict RC4 rc2)"
[ "$(printf '%s' "$verdict" | jq -r '.verdict')" = INSUFFICIENT_EVIDENCE ] && printf '%s' "$verdict" | jq -e '.evidence.events_log_checked == false' >/dev/null \
  || fail "RC4: 이벤트 로그를 읽지 못한 기록을 거절 없음으로 봤다: $verdict"
# RC5: 옛 형식 기록의 이벤트 로그가 손상됐으면(빈 파일 · 실행 중 센 parse_errors(여기선 0)보다 많은 읽을 수 없는 줄 — 끝이 잘린 승인 요청 줄, 줄바꿈까지 있는 잘린 줄, JSON 객체가 아닌 줄)
#      거절이 없었다고 보지 않는다 — INSUFFICIENT_EVIDENCE(기록·결과 불변). 센 만큼의 읽을 수 없는 줄(서버가 끊은 마지막 줄)은 위 C3 이 복구하는 경로다
: > "$TMP/rc5-empty.jsonl"
{ cat "$TMP/rc3-events.jsonl"; printf '%s' '{"jsonrpc":"2.0","id":7,"method":"item/commandExecution/requestAppro'; } > "$TMP/rc5-trunc.jsonl"
{ cat "$TMP/rc3-events.jsonl"; echo '{"jsonrpc":"2.0","id":7,"method":"item/commandExecution/requestAppro'; } > "$TMP/rc5-trunc-nl.jsonl"
{ cat "$TMP/rc3-events.jsonl"; echo '[1]'; } > "$TMP/rc5-array.jsonl"
for v in empty trunc trunc-nl array; do
  jq --arg ev "$TMP/rc5-$v.jsonl" '.events_log = $ev | .events.parse_errors = 0' "$TMP/rc2-old.json" > "$TMP/rc5.json" && cp "$TMP/rc5.json" "$(rec rc2)" || fail "RC5($v): 기록 사본 만들기 실패"
  verdict="$(rc_verdict "RC5($v)" rc2)"
  [ "$(printf '%s' "$verdict" | jq -r '.verdict')" = INSUFFICIENT_EVIDENCE ] && printf '%s' "$verdict" | jq -e '.evidence.events_log_checked == false' >/dev/null \
    || fail "RC5($v): 손상된 이벤트 로그를 거절 없음으로 봤다: $verdict"
done
# RC6: 손상된 줄이 있어도 정상 서버 요청 줄을 찾으면 그것이 우선 — REQUEST_DENIED(이벤트 로그)
{ echo 'garbage{'; cat "$(jq -r '.events_log' "$TMP/rc2-full.json")"; } > "$TMP/rc6-events.jsonl"
grep -q 'requestApproval' "$TMP/rc6-events.jsonl" || fail "RC6: 이벤트 로그 사본 만들기 실패"
jq --arg ev "$TMP/rc6-events.jsonl" '.events_log = $ev' "$TMP/rc2-old.json" > "$TMP/rc6.json" && cp "$TMP/rc6.json" "$(rec rc2)" || fail "RC6: 기록 사본 만들기 실패"
verdict="$(rc_verdict RC6 rc2)"
[ "$(printf '%s' "$verdict" | jq -r '.verdict')" = REQUEST_DENIED ] && [ "$(printf '%s' "$verdict" | jq -r '.evidence.denial_source')" = events_log ] \
  || fail "RC6: 손상된 줄과 함께 있는 서버 요청 줄을 거절 증거로 보지 않았다: $verdict"
# RC8: RC7 과 같은 복구 가능 기록에 로그 무결성 실패(log_failure)가 있으면 서버 조회 없이 LOG_FAILED(기록·결과 불변, 새 turn 0)
jq --arg ev "$TMP/rc3-events.jsonl" '.events_log = $ev | .log_failure = {detail: "events log write failed: injected", at: "2026-01-01T00:00:00.000Z"}' "$TMP/rc2-old.json" > "$TMP/rc8.json" && cp "$TMP/rc8.json" "$(rec rc2)" || fail "RC8: 기록 사본 만들기 실패"
verdict="$(rc_verdict RC8 rc2)"
[ "$(printf '%s' "$verdict" | jq -r '.verdict')" = LOG_FAILED ] || fail "RC8: 로그 실패로 끝난 호출을 복구 대상으로 봤다: $verdict"
# RC9: log_state 를 쓰는 런타임의 기록은 저널이 서버 요청을 모두 담으므로(거절 응답 전에 기록) 이벤트 로그 누락·손상만으로는 복구를 막지 않는다 —
#      크래시로 로그가 마감되지 않은(log_state=open) 기록도 저널에 거절 흔적이 없으면 복구하고 log_state=recovered 로 남긴다(재사용 가능)
jq --arg ev "$TMP/rc4-missing.jsonl" '.events_log = $ev | .log_state = "open"' "$TMP/rc2-old.json" > "$TMP/rc9.json" && cp "$TMP/rc9.json" "$(rec rc2)" || fail "RC9: 기록 사본 만들기 실패"
verdict="$(cli reconcile rc2 2>"$TMP/rc9r.err")" || { cat "$TMP/rc9r.err"; fail "RC9: reconcile 실행 실패"; }
[ "$(printf '%s' "$verdict" | jq -r '.verdict')" = RECOVERED ] && [ "$(state_of rc2)" = RESULT_READY ] && [ "$(jq -r '.log_state' "$(rec rc2)")" = recovered ] && [ "$(turns)" -eq 1 ] \
  || fail "RC9: 저널 근거 복구가 아니다: $verdict $(state_of rc2) $(jq -r '.log_state' "$(rec rc2)")"
# RC10: 같은 새 형식 기록이라도 이벤트 로그에 서버 요청 줄(명시적 거절 증거)이 있으면 REQUEST_DENIED(이벤트 로그) — 로그 누락·손상만으로는 막지 않는다(RC9)
jq --arg ev "$(jq -r '.events_log' "$TMP/rc2-full.json")" '.events_log = $ev | .log_state = "open"' "$TMP/rc2-old.json" > "$TMP/rc10.json" && cp "$TMP/rc10.json" "$(rec rc2)" || fail "RC10: 기록 사본 만들기 실패"
verdict="$(rc_verdict RC10 rc2)"
[ "$(printf '%s' "$verdict" | jq -r '.verdict')" = REQUEST_DENIED ] && [ "$(printf '%s' "$verdict" | jq -r '.evidence.denial_source')" = events_log ] \
  || fail "RC10: 새 형식 기록의 이벤트 로그에 있는 거절 증거를 무시했다: $verdict"
# RC11: log_state=failed 자체가 로그 실패 증거 — log_failure 가 없어도 LOG_FAILED(기록·결과 불변)
jq --arg ev "$TMP/rc3-events.jsonl" '.events_log = $ev | .log_state = "failed"' "$TMP/rc2-old.json" > "$TMP/rc11.json" && cp "$TMP/rc11.json" "$(rec rc2)" || fail "RC11: 기록 사본 만들기 실패"
verdict="$(rc_verdict RC11 rc2)"
[ "$(printf '%s' "$verdict" | jq -r '.verdict')" = LOG_FAILED ] || fail "RC11: log_state=failed 기록을 복구 대상으로 봤다: $verdict"
# RC12: 종결 전이 뒤 로그 마감 전에 런타임·러너가 함께 죽은 기록(RESULT_READY + log_state=open — 재사용도 거부된다)도 reconcile 대상 — 결속 검증을 통과하면 RECOVERED·log_state=recovered
jq --arg ev "$TMP/rc3-events.jsonl" '.events_log = $ev | .state = "RESULT_READY" | .log_state = "open"' "$TMP/rc2-old.json" > "$TMP/rc12.json" && cp "$TMP/rc12.json" "$(rec rc2)" || fail "RC12: 기록 사본 만들기 실패"
verdict="$(cli reconcile rc2 2>"$TMP/rc12r.err")" || { cat "$TMP/rc12r.err"; fail "RC12: reconcile 실행 실패"; }
[ "$(printf '%s' "$verdict" | jq -r '.verdict')" = RECOVERED ] && [ "$(state_of rc2)" = RESULT_READY ] && [ "$(jq -r '.log_state' "$(rec rc2)")" = recovered ] && [ "$(turns)" -eq 1 ] \
  || fail "RC12: 로그를 마감하지 못한 RESULT_READY 기록을 복구하지 않았다: $verdict $(state_of rc2) $(jq -r '.log_state' "$(rec rc2)")"
# RC7: 옛 형식 기록 + 서버 요청 줄이 없는 온전한 이벤트 로그 = 거절 증거 없음 — 기존 정상 복구(RECOVERED)
jq --arg ev "$TMP/rc3-events.jsonl" '.events_log = $ev' "$TMP/rc2-old.json" > "$TMP/rc7.json" && cp "$TMP/rc7.json" "$(rec rc2)" || fail "RC7: 기록 사본 만들기 실패"
verdict="$(cli reconcile rc2 2>"$TMP/rc7r.err")" || { cat "$TMP/rc7r.err"; fail "RC7: reconcile 실행 실패"; }
[ "$(printf '%s' "$verdict" | jq -r '.verdict')" = RECOVERED ] && [ "$(state_of rc2)" = RESULT_READY ] && [ "$(turns)" -eq 1 ] \
  || fail "RC7: 거절 증거가 없는 기록의 정상 복구 경로가 바뀌었다: $verdict $(state_of rc2)"
[ "$(execs)" -eq 0 ] || fail "RC: codex exec 가 호출됨"
pass "RC1~RC12: 로그 무결성 실패(log_failure · log_state=failed) 기록은 LOG_FAILED(기록·결과 불변), log_state 를 쓰는 런타임의 기록은 저널을 우선하고 이벤트 로그 누락·손상만으로는 막지 않아 로그 미마감(크래시)이어도 RECOVERED·log_state=recovered(RESULT_READY+open 포함), 그 로그에 서버 요청 줄이 있으면 REQUEST_DENIED, 거절 기록(turn ID 확정 전·후 강제 종료)이 있는 호출의 완료 turn 은 reconcile 이 REQUEST_DENIED(기록·결과 불변, 새 turn 0), server_requests 가 빠져도 request_denial·turn_interrupts·거절 종료 코드로 같은 판정, 저널에 거절 흔적이 없으면 이벤트 로그의 서버 요청 줄로 같은 판정(손상된 줄이 섞여도 요청 줄 우선), 로그를 못 읽거나 손상(빈 파일·실행 중 센 parse_errors 보다 많은 읽을 수 없는 줄)이면 INSUFFICIENT_EVIDENCE, 온전한 로그에 요청이 없을 때만 종전 복구 — W9~W11 의 OUTPUT_DEGENERATE 판정은 위 W 절 그대로"
for d in "$TMP/repo/.agent-work"; do for f in request design implementation approach decisions; do [ ! -e "$d/$f.md" ] || fail "계약 Markdown 파일이 생김: $d/$f.md"; done; done   # 모든 사례에서 다섯 Markdown 계약 파일이 생기지 않는다

# ===== TR1~TR5: 역할별 서비스 등급 — 가짜 서버가 받은 argv·JSON-RPC 원문($FAKE_STATE/wire.jsonl)으로 본다. 키 부재는 has() 로 가른다(null 과 다르다) =====
WIRE="$FAKE_STATE/wire.jsonl"; TIER_ROLES="DESIGNER VALIDATOR WORKER REVIEWER FIXER"
cp "$CFG" "$TMP/tier-config.keep"
tier_model() { case "$1" in DESIGNER) echo gpt-tier-designer;; VALIDATOR) echo gpt-tier-validator;; WORKER) echo gpt-tier-worker;; REVIEWER) echo gpt-tier-reviewer;; FIXER) echo gpt-tier-fixer;; esac; }
tier_drop() { grep -vE '^(DESIGNER|VALIDATOR|WORKER|REVIEWER|FIXER)_SERVICE_TIER=' "$CFG" > "$TMP/tier-config" && cp "$TMP/tier-config" "$CFG" || fail "TR: 등급 줄 제거 실패"; }
tier_config() { # [NAME value]... — 다섯 역할 모두 App Server, 등급 줄은 준 것만 있다
  cp "$TMP/tier-config.keep" "$CFG"; tier_drop
  config_fixture_set "$CFG" DESIGN_REVISION_MODEL gpt-tier-designer VALIDATOR_MODEL gpt-tier-validator WORKER_MODEL gpt-tier-worker REVIEWER_MODEL gpt-tier-reviewer FIXER_MODEL gpt-tier-fixer \
    DESIGNER_CLI codex VALIDATOR_CLI codex WORKER_CLI codex REVIEWER_CLI codex FIXER_CLI codex
  [ "$#" -eq 0 ] || config_fixture_set "$CFG" "$@"
}
tier_call() { # ROLE key
  case "$1" in
    VALIDATOR|REVIEWER) ( set -e; source "$LOADER"; run_readonly_json_role "$1" "$2" "smoke-$2" "$SCHEMA" "$TMP/side/$2.json" prompt "" ) ;;
    *) edit_call "$1" "$2" "$TMP/side/$2.log" "$WORKER_SCHEMA_FILE" "$TMP/side/$2-result.json" ;;
  esac > "$TMP/tier.log" 2>&1
}
tier_accept() { ( set -e; source "$LOADER"; role_session_accept "$1" "$2" smoke-accept ) > "$TMP/tier.log" 2>&1; }
tier_query() { ( set -e; source "$LOADER"; role_service_tier "$1" ); }
# 모델의 서버 프로세스마다 한 줄: argv 의 등급 인자(없으면 -), 그리고 요청마다 method=값(키가 없으면 absent)
tier_wire() { # model
  jq -rs --arg m "$1" '
    def key($o; $k): if ($o | has($k)) then ($o[$k] | tojson) else "absent" end;
    (map(select(.argv != null and (.argv | index("--listen")) != null and (.argv | index("model=\"" + $m + "\"")) != null))) as $servers | . as $all
    | $servers[] | .pid as $p | .argv as $a
    | ([$a | to_entries[] | select(.value | startswith("service_tier=")) | (if $a[.key - 1] == "-c" then .value else "BAD" end)] | if length == 0 then "-" else join(",") end)
      + " " + ([$all[] | select(.pid == $p) | .request // empty | select(.method | IN("thread/start", "thread/resume", "turn/start")) | "\(.method)=\(key(.params; "serviceTier"))"] | join(" "))' "$WIRE"
}
TIER_OFF_NEW='- thread/start=absent turn/start=absent'; TIER_OFF_RESUME='- thread/resume=absent turn/start=absent'
TIER_ON_NEW='service_tier="priority" thread/start=absent turn/start="priority"'; TIER_ON_RESUME='service_tier="priority" thread/resume="priority" turn/start="priority"'

# TR1(AC-09): 다섯 역할이 App Server, 워커만 fast — 신규·재개 모두 워커에만 실린다
reset_case; tier_config WORKER_SERVICE_TIER fast
for role in $TIER_ROLES; do
  k="tier-$role"
  tier_call "$role" "$k" && tier_accept "$role" "$k" && tier_call "$role" "$k" || { cat "$TMP/tier.log"; fail "TR1: $role 신규·재개 호출 실패"; }
  want="$TIER_OFF_NEW"$'\n'"$TIER_OFF_RESUME"; [ "$role" != WORKER ] || want="$TIER_ON_NEW"$'\n'"$TIER_ON_RESUME"
  [ "$(tier_wire "$(tier_model "$role")")" = "$want" ] || fail "TR1: $role 이 보낸 등급이 다름: $(tier_wire "$(tier_model "$role")")"
done
jq -e '.service_tier == "priority" and .settings_echo.service_tier == "priority"' "$(rec tier-WORKER)" >/dev/null && jq -e '(has("service_tier") | not) and (.settings_echo | has("service_tier") | not)' "$(rec tier-REVIEWER)" >/dev/null \
  || fail "TR1: 호출 기록의 요청·응답 등급이 다름"
# 전송 로그는 실제로 받은 요청과 같다(재개 호출 — turn/start 는 프롬프트·스키마만 지문으로 바뀐다)
for role in WORKER REVIEWER; do
  sent="$(jq -c 'select(.method == "thread/resume" or .method == "turn/start") | [.method, (.params | has("serviceTier")), .params.serviceTier]' "$(jq -r .sent_log "$(rec "tier-$role")")")"
  got="$(jq -cs --arg m "$(tier_model "$role")" '(map(select(.argv != null and (.argv | index("model=\"" + $m + "\"")) != null)) | last | .pid) as $p | .[] | select(.pid == $p) | .request // empty
    | select(.method == "thread/resume" or .method == "turn/start") | [.method, (.params | has("serviceTier")), .params.serviceTier]' "$WIRE")"
  [ -n "$sent" ] && [ "$sent" = "$got" ] || fail "TR1: $role 의 전송 로그와 받은 요청이 다름: $sent / $got"
done
cli status tier-WORKER > "$TMP/tier.status"; grep -q 'requested_tier=priority  answered_tier=priority' "$TMP/tier.status" || fail "TR1: status 에 요청·응답 등급이 없음: $(cat "$TMP/tier.status")"
[ "$(execs)" -eq 0 ] || fail "TR1: codex exec 가 호출됨"
pass "TR1: 워커만 fast — 인자·재개 요청·turn/start 에 priority(thread/start 에는 없음), 나머지 네 역할은 인자·키 없음, 기록·전송 로그·status 일치"

# TR2(AC-10): 역할 하나씩만 켠다 — 다른 역할과 다음 호출로 새지 않는다
for on in $TIER_ROLES; do
  reset_case; tier_config "${on}_SERVICE_TIER" priority
  for role in $TIER_ROLES; do
    tier_call "$role" "one-$role" || { cat "$TMP/tier.log"; fail "TR2: $on 만 켠 $role 호출 실패"; }
    want="$TIER_OFF_NEW"; [ "$role" != "$on" ] || want="$TIER_ON_NEW"
    [ "$(tier_wire "$(tier_model "$role")")" = "$want" ] || fail "TR2: $on 만 켰는데 $role 이 보낸 등급이 다름: $(tier_wire "$(tier_model "$role")")"
  done
done
pass "TR2: 다섯 역할을 하나씩 켜면 그 역할만 등급을 보낸다"

# TR3(AC-10): 모두 빈 값 = 줄 없음 = 종전 인자·요청. 재개·완료 결과 재사용도 그대로다
tier_plain() { # → 신규·재개 호출이 보낸 것 전부(pid·호출 id 만 뺀다)
  reset_case
  tier_call REVIEWER plain && tier_accept REVIEWER plain && tier_call REVIEWER plain && tier_call WORKER plainw || { cat "$TMP/tier.log" >&2; return 1; }
  jq -c 'del(.pid) | if .request.params.clientUserMessageId? then .request.params.clientUserMessageId = "<id>" else . end' "$WIRE"
}
tier_config; missing="$(tier_plain)" || fail "TR3: 줄이 없는 설정의 호출 실패"
jq -e '(has("service_tier") | not)' "$(rec plain)" >/dev/null || fail "TR3: 등급이 없는데 기록에 키가 있음"
tier_config DESIGNER_SERVICE_TIER "" VALIDATOR_SERVICE_TIER "" WORKER_SERVICE_TIER "" REVIEWER_SERVICE_TIER "" FIXER_SERVICE_TIER ""
empty="$(tier_plain)" || fail "TR3: 빈 설정의 호출 실패"
[ -n "$missing" ] && [ "$missing" = "$empty" ] || fail "TR3: 빈 값과 줄 없음이 다른 것을 보냄: $(diff <(printf '%s' "$missing") <(printf '%s' "$empty"))"
[ "$(jq -c 'select(.argv != null and (.argv | index("--listen")) != null) | .argv' <<< "$missing" | sed -n 1p)" = \
  '["app-server","-c","sandbox_mode=\"read-only\"","-c","approval_policy=\"never\"","-c","model=\"gpt-tier-reviewer\"","-c","model_reasoning_effort=\"high\"","--listen","stdio://"]' ] \
  || fail "TR3: 등급 없는 인자가 종전과 다름: $(jq -c 'select(.argv != null) | .argv' <<< "$missing")"
[ "$(jq -r 'select(.request.method? | IN("thread/start", "thread/resume", "turn/start")) | "\(.request.method):\(.request.params | keys_unsorted | join(","))"' <<< "$missing" | sed -n 1,4p)" = \
  "$(printf '%s\n' thread/start:model,cwd,approvalPolicy,sandbox,ephemeral turn/start:threadId,input,cwd,approvalPolicy,model,effort,clientUserMessageId,outputSchema \
    thread/resume:threadId,model,cwd,approvalPolicy,sandbox,excludeTurns turn/start:threadId,input,cwd,approvalPolicy,model,effort,clientUserMessageId,outputSchema)" ] \
  || fail "TR3: 등급 없는 요청의 키가 종전과 다름: $(jq -r 'select(.request.method?) | "\(.request.method):\(.request.params | keys_unsorted | join(","))"' <<< "$missing")"
reset_case; tier_call REVIEWER again || fail "TR3: 재사용 준비 호출 실패"
jq '.state = "RESULT_READY"' "$(rec again)" > "$TMP/tier.rec" && cp "$TMP/tier.rec" "$(rec again)"
[ -f "$(jq -r .result_tmp "$(rec again)")" ] || cp "$TMP/side/again.json" "$(jq -r .result_tmp "$(rec again)")"
tier_call REVIEWER again && [ "$(turns)" -eq 1 ] || { cat "$TMP/tier.log"; fail "TR3: 등급이 없는 완료 결과가 재사용되지 않음(turn $(turns))"; }
pass "TR3: 빈 값·줄 없음은 같은 인자·요청(종전 모양)이고 재개·결과 재사용도 그대로다"

# TR4(AC-10): 유효값 — 별칭은 fast 하나, App Server 가 아닌 역할은 값이 있어도 없음과 같다(legacy 인자 불변). 줄이 없어도 set -u 로 읽힌다
for pair in fast=priority priority=priority flex=flex Fast=Fast; do
  tier_config WORKER_SERVICE_TIER "${pair%%=*}"; [ "$(tier_query WORKER)" = "${pair#*=}" ] || fail "TR4: ${pair%%=*} 의 유효값이 ${pair#*=} 가 아님: $(tier_query WORKER)"
done
tier_config DESIGNER_SERVICE_TIER fast; [ "$(tier_query DESIGNER)" = priority ] && [ -z "$(tier_query WORKER)" ] || fail "TR4: 디자이너 등급을 DESIGNER_SERVICE_TIER 에서 읽지 않음"
tier_config
for role in $TIER_ROLES; do out="$(bash -uc 'source "$1"; set -u; unset "${2}_SERVICE_TIER"; role_service_tier "$2"' _ "$LOADER" "$role" 2>&1)" && [ -z "$out" ] || fail "TR4: 줄이 없는 $role 의 조회가 실패하거나 값을 냄: $out"; done
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" >> "%s"\nprintf "%%s\\n" '"'"'{"type":"result","result":"ok","session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1}}'"'"'\n' "$TMP/legacy.args" > "$TMP/bin/legacy-cli"; chmod +x "$TMP/bin/legacy-cli"
legacy_args() { # ROLE — 그 역할이 legacy 실행 파일에 넘긴 인자(호출마다 다른 UUID 만 지운다)
  reset_case; : > "$TMP/legacy.args"; edit_call "$1" legacy "$TMP/side/legacy.log" > "$TMP/tier.log" 2>&1
  [ -s "$TMP/legacy.args" ] || { cat "$TMP/tier.log" >&2; return 1; }
  sed -E 's/[0-9a-fA-F]{8}-[0-9a-fA-F-]{27}/<uuid>/g' "$TMP/legacy.args"
}
for kind in legacy_exec claude_cli claude_native; do
  case "$kind" in
    legacy_exec) set -- CODEX_BACKEND legacy_exec CODEX_BIN "$TMP/bin/legacy-cli" ;;
    claude_cli) set -- FIXER_MODEL claude-sonnet-5-5 FIXER_CLI "" CLAUDE_BIN "$TMP/bin/legacy-cli" ;;
    claude_native) set -- CLAUDE_BACKEND native FIXER_MODEL claude-sonnet-5-5 FIXER_CLI "" ;;
  esac
  tier_config "$@"; [ "$kind" = claude_native ] || off="$(legacy_args FIXER)" || fail "TR4($kind): 등급 없는 호출 실패"
  tier_config "$@" FIXER_SERVICE_TIER fast
  out="$(tier_query FIXER)" && [ -z "$out" ] || fail "TR4($kind): App Server 가 아닌 역할에 유효 등급이 있음: $out"
  [ "$kind" != claude_native ] || continue
  on="$(legacy_args FIXER)" && [ "$on" = "$off" ] && ! grep -qi 'service.\{0,1\}tier' <<< "$on" || fail "TR4($kind): 등급이 인자를 바꿈: $(diff <(printf '%s' "$off") <(printf '%s' "$on"))"
done
pass "TR4: 별칭은 fast→priority 하나, legacy_exec·claude -p·native 역할은 등급이 있어도 인자·유효값이 그대로, 줄이 없어도 set -u 로 읽힌다"

# TR5(AC-12): 스키마에 필드 없음·예전 사전 검사 캐시·다른 응답·응답 없음은 원인을 구분해 turn 전에 멈춘다
tier_config WORKER_SERVICE_TIER fast REVIEWER_SERVICE_TIER fast
for cached in no yes; do
  reset_case; mv "$PREFLIGHT_CACHE" "$TMP/tier-cache" 2>/dev/null || true
  if [ "$cached" = yes ]; then
    cli preflight > "$TMP/tier.log" 2>&1 && jq '.preflight_version = 4' "$PREFLIGHT_CACHE" > "$TMP/tier-cache" && cp "$TMP/tier-cache" "$PREFLIGHT_CACHE" || fail "TR5: 예전 캐시 준비 실패"
  fi
  : > "$FAKE_LOG"
  FAKE_SCHEMA_DROP=serviceTier tier_call REVIEWER drop && fail "TR5(캐시 $cached): serviceTier 필드가 없는데 호출됨"
  expect_fail "TR5(캐시 $cached)" "$TMP/tier.log" CODEX_APP_SERVER_PROTOCOL_UNSUPPORTED 'field:v2/TurnStartParams.json#serviceTier'
  [ "$(turns)" -eq 0 ] && [ "$(spawns)" -eq 0 ] && [ "$(execs)" -eq 0 ] || fail "TR5(캐시 $cached): 서버·turn·exec 가 생김"
done
for role in REVIEWER WORKER; do
  for sc in settings_tier:flex settings_tier_none:null settings_tier_null:null; do
    reset_case; k="wrong-$role"
    for mode in new resume; do
      if [ "$mode" = resume ]; then tier_call "$role" "$k" && tier_accept "$role" "$k" || { cat "$TMP/tier.log"; fail "TR5: $role 재개 준비 실패"; }; fi
      t0="$(turns)"
      FAKE_SCENARIO="${sc%%:*}" tier_call "$role" "$k" && fail "TR5($role $mode ${sc%%:*}): 다른 등급 응답인데 성공"
      [ "$(jq -r .mode "$(rec "$k")")" = "$mode" ] && [ "$(state_of "$k")" = FAILED_BEFORE_SEND ] && [ "$(code_of "$k")" = CODEX_APP_SERVER_SETTINGS_MISMATCH ] \
        && [ "$(jq -r .outcome.detail "$(rec "$k")")" = "serviceTier ${sc#*:}≠priority" ] || fail "TR5($role $mode ${sc%%:*}): 상태·코드·사유가 다름: $(jq -c '[.mode,.state,.outcome]' "$(rec "$k")")"
      [ "$(turns)" -eq "$t0" ] && [ "$(execs)" -eq 0 ] || fail "TR5($role $mode ${sc%%:*}): turn 이나 codex exec 가 불림"
      jq -e --arg a "${sc#*:}" 'if $a == "null" then (.settings_echo | has("service_tier") | not) else .settings_echo.service_tier == $a end' "$(rec "$k")" >/dev/null || fail "TR5($role $mode ${sc%%:*}): 응답 등급 기록이 다름"
    done
  done
done
tier_config; reset_case
FAKE_SCENARIO=settings_tier tier_call REVIEWER unset && tier_accept REVIEWER unset && FAKE_SCENARIO=settings_tier tier_call REVIEWER unset || { cat "$TMP/tier.log"; fail "TR5: 등급을 정하지 않은 역할이 서버 기본 등급 때문에 멈춤"; }
cli status unset > "$TMP/tier.status"; grep -q 'requested_tier=-  answered_tier=flex' "$TMP/tier.status" || fail "TR5: status 가 요청하지 않은 등급과 응답 등급을 구분하지 않음: $(cat "$TMP/tier.status")"
cp "$TMP/tier-config.keep" "$CFG"
pass "TR5: 필드 없음(예전 캐시 포함)은 PROTOCOL_UNSUPPORTED, 다른·없는 응답은 신규·재개 모두 SETTINGS_MISMATCH(turn·exec 0회), 미설정 역할은 서버 기본 등급과 무관하게 완료"

# ===== TR6~TR8(AC-11): 세션 원장·완료 결과·워커 저널은 유효 등급이 같을 때만 이어 쓴다. 기록의 unset 은 키 없음(옛 기록과 같다), null·empty 는 키만 있는 기록이다 =====
TIER_SETTINGS="unset fast priority flex"
tier_eff() { case "$1" in unset|null|empty) ;; fast) printf priority ;; *) printf '%s' "$1" ;; esac; }
tier_text() { local v; v="$(tier_eff "$1")"; printf '%s' "${v:-미설정}"; }
tier_set() { if [ "$2" = unset ]; then tier_config; else tier_config "$1_SERVICE_TIER" "$2"; fi; }   # ROLE 등급
tier_made() { case "$1" in null|empty) echo unset ;; *) echo "$1" ;; esac; }
tier_age() { # record 등급 — null·empty 로 저장된 기록을 만든다. 그 밖에는 저장된 키의 유무와 값을 확인한다
  case "$2" in
    null) jq '.service_tier = null' "$1" > "$TMP/tier.age" && cp "$TMP/tier.age" "$1" ;;
    empty) jq '.service_tier = ""' "$1" > "$TMP/tier.age" && cp "$TMP/tier.age" "$1" ;;
    *) jq -e --arg t "$(tier_eff "$2")" 'if $t == "" then (has("service_tier") | not) else .service_tier == $t end' "$1" >/dev/null ;;
  esac
}

LEDGER=.agent-work/.session-sess.codex.json
for was in $TIER_SETTINGS null empty; do
  reset_case; tier_set REVIEWER "$(tier_made "$was")"
  tier_call REVIEWER sess && tier_accept REVIEWER sess || { cat "$TMP/tier.log"; fail "TR6($was): 준비 실패"; }
  tier_age "$LEDGER" "$was" || fail "TR6($was): 원장의 등급이 다름: $(cat "$LEDGER")"
  for now in $TIER_SETTINGS; do
    tier_set REVIEWER "$now"; t0="$(turns)"; s0="$(spawns)"; before="$(cat "$LEDGER" "$(rec sess)" "$TMP/side/sess.json")"
    if [ "$(tier_eff "$was")" = "$(tier_eff "$now")" ]; then
      tier_call REVIEWER sess && [ "$(turns)" -eq $((t0 + 1)) ] && [ "$(jq -r .mode "$(rec sess)")" = resume ] && tier_accept REVIEWER sess || { cat "$TMP/tier.log"; fail "TR6($was→$now): 같은 유효 등급의 세션을 재개하지 않음"; }
    else
      tier_call REVIEWER sess && fail "TR6($was→$now): 다른 등급의 세션을 재개함"
      expect_fail "TR6($was→$now)" "$TMP/tier.log" SESSION_LEDGER_MISMATCH "(service_tier $(tier_text "$was")→$(tier_text "$now"))"
      [ "$(turns)" -eq "$t0" ] && [ "$(spawns)" -eq "$s0" ] && [ "$(cat "$LEDGER" "$(rec sess)" "$TMP/side/sess.json")" = "$before" ] || fail "TR6($was→$now): 전송했거나 원장·기록·이전 결과가 바뀜"
    fi
  done
  [ "$(execs)" -eq 0 ] || fail "TR6($was): codex exec 가 호출됨"
done
pass "TR6: 세션 원장 — 유효 등급이 같으면 재개, 다르면 양방향 모두 SESSION_LEDGER_MISMATCH(서버·turn 0회), 필드 없음·null·빈 값은 미설정"

tier_result_call() { ( set -e; source "$LOADER"; run_readonly_json_role REVIEWER "$1" smoke-res "$SCHEMA" "$2" prompt "" ) > "$TMP/tier.log" 2>&1; }   # key out — label 은 고정
for was in $TIER_SETTINGS null empty; do
  reset_case; tier_set REVIEWER "$(tier_made "$was")"
  ( source "$LOADER"; codex_app_invoke REVIEWER readonly res smoke-res "$SCHEMA" "$TMP/side/res.json" prompt ) > "$TMP/tier.log" 2>&1 && [ "$(state_of res)" = RESULT_READY ] && tier_age "$(rec res)" "$was" || { cat "$TMP/tier.log"; fail "TR7($was): 준비 실패"; }
  result="$(jq -r .result_tmp "$(rec res)")"; cp "$(rec res)" "$TMP/tier-res.rec"; cp "$result" "$TMP/tier-res.out"
  for now in $TIER_SETTINGS; do
    tier_set REVIEWER "$now"
    for key in res res-other; do
      cp "$TMP/tier-res.rec" "$(rec res)"; cp "$TMP/tier-res.out" "$result"; out="$TMP/side/out-$now-$key.json"
      if [ "$(tier_eff "$was")" = "$(tier_eff "$now")" ]; then
        tier_result_call "$key" "$out" && [ "$(state_of res)" = CONSUMED ] && [ "$(jq -c . "$out")" = "$(jq -c . "$TMP/tier-res.out")" ] || { cat "$TMP/tier.log"; fail "TR7($was→$now, $key): 같은 유효 등급의 결과를 다시 쓰지 않음"; }
      else
        tier_result_call "$key" "$out" && fail "TR7($was→$now, $key): 다른 등급의 결과를 씀"
        expect_fail "TR7($was→$now, $key)" "$TMP/tier.log" CODEX_TURN_RESULT_UNCONSUMED "(service_tier $(tier_text "$was")→$(tier_text "$now"))"
        cmp -s "$(rec res)" "$TMP/tier-res.rec" && cmp -s "$result" "$TMP/tier-res.out" && [ ! -e "$out" ] || fail "TR7($was→$now, $key): 이전 결과·기록이 바뀌었거나 결과가 넘어감"
      fi
      [ "$(turns)" -eq 1 ] && [ "$(spawns)" -eq 1 ] && [ "$(execs)" -eq 0 ] && [ ! -e "$(rec res-other)" ] || fail "TR7($was→$now, $key): 새 호출이 생김"
    done
  done
done
pass "TR7: 소비되지 않은 완료 결과 — 같은 key·같은 역할과 label 의 다른 key 모두 유효 등급이 같을 때만 쓰고, 다르면 CODEX_TURN_RESULT_UNCONSUMED(기록·결과 불변, turn 0회)"

JOURNAL=.agent-work/worker-session.json
tier_journal() { # ensure_feature_worker_session 한 번 — 저널이 없으면 만들고 있으면 대조한다
  ( set -e
    source "$LOADER"
    SKILL_DIR="$TMP/repo/.claude/skills/feature"; WORKER_SCHEMA="$SKILL_DIR/schemas/worker-result.schema.json"
    log() { echo "$*"; }; env_error() { echo "[ENV] $*" >&2; exit 1; }
    stop_need_user() { echo "[STOP] $1 $2" >&2; exit 2; }; stop_need_docs() { exit 3; }
    source "$SKILL_DIR/scripts/worker-invoke.sh"
    ensure_feature_worker_session
  ) > "$TMP/tier.log" 2>&1
}
tier_journal_away() { [ ! -e "$JOURNAL" ] || mv "$JOURNAL" "$TMP/tier-journal.old"; }
reset_case
for was in $TIER_SETTINGS null empty; do
  tier_journal_away; tier_set WORKER "$(tier_made "$was")"
  tier_journal && tier_age "$JOURNAL" "$was" || { cat "$TMP/tier.log"; fail "TR8($was): 저널 준비 실패"; }
  before="$(cat "$JOURNAL")"
  for now in $TIER_SETTINGS; do
    tier_set WORKER "$now"; tier_journal; rc=$?
    if [ "$(tier_eff "$was")" = "$(tier_eff "$now")" ]; then
      [ "$rc" -eq 0 ] || { cat "$TMP/tier.log"; fail "TR8($was→$now): 같은 유효 등급의 저널에서 멈춤(rc=$rc)"; }
    else
      [ "$rc" -eq 2 ] || { cat "$TMP/tier.log"; fail "TR8($was→$now): 다른 등급의 저널로 이어 감(rc=$rc)"; }
      expect_fail "TR8($was→$now)" "$TMP/tier.log" WORKER_SESSION_MISMATCH "(service_tier $(tier_text "$was")→$(tier_text "$now"))"
    fi
    [ "$(cat "$JOURNAL")" = "$before" ] || fail "TR8($was→$now): 저널이 바뀜"
  done
done
for kind in legacy_exec claude_native; do
  case "$kind" in legacy_exec) set -- CODEX_BACKEND legacy_exec ;; claude_native) set -- CLAUDE_BACKEND native WORKER_MODEL claude-opus-5-5 WORKER_CLI "" ;; esac
  tier_journal_away; tier_config "$@" WORKER_SERVICE_TIER fast
  tier_journal && jq -e 'has("service_tier") | not' "$JOURNAL" >/dev/null || { cat "$TMP/tier.log"; fail "TR8($kind): App Server 가 아닌 워커의 저널에 등급이 있음"; }
  tier_config "$@"; tier_journal || { cat "$TMP/tier.log"; fail "TR8($kind): 쓰이지 않는 등급의 변경이 저널을 막음"; }
done
[ "$(turns)" -eq 0 ] && [ "$(execs)" -eq 0 ] || fail "TR8: 모델 호출이 생김"
tier_journal_away; cp "$TMP/tier-config.keep" "$CFG"
pass "TR8: 워커 저널 — 유효 등급이 같을 때만 이어 가고, 다르면 WORKER_SESSION_MISMATCH(저널 불변), App Server 가 아닌 워커의 저널에는 등급이 없다"

# ===== 종합: 이 스모크 전체에서 codex exec 는 한 번도 불리지 않았다(각 사례가 초기화하므로 사례별로 이미 확인) =====
rm -rf "$TMP"
echo "[SMOKE DONE] Codex App Server backend 수명 주기 스모크 통과"
