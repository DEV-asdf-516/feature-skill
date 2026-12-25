#!/usr/bin/env bash
# =============================================================
# 스모크: Codex App Server backend — 하네스가 직접 띄운 `codex app-server`(stdio JSON-RPC)로 Codex 역할을 실행한다
# 파일 경로: tests/smoke-codex-app-server.sh   (실제 LLM 호출 없음 — 런타임은 스테이징된 Rust 실행 파일, 독립 프로세스 가짜 서버 tests/fake-codex-app-server.mjs, 임시 저장소)
# 사용법: bash tests/smoke-codex-app-server.sh
#
# 불변식:
#   - 기본 backend(app_server)에서 codex exec / exec resume 호출은 0회다. 실패해도 exec 로 대체하지 않는다.
#   - thread id 는 이 호출의 thread/start 응답에서만 얻고, 수용된 key 는 그 id 로만 thread/resume 한다(자동 검색 없음).
#   - turn/start 전에 전송 의도를 기록한다. 전송 뒤 불명은 재실행이 모델 0회로 멈추고, 조회(reconcile)는 새 turn 을 만들지 않는다.
#   - 결과는 이 호출의 thread/turn 에 결속된 완료 agentMessage 뿐이다(델타·다른 turn·다른 thread·과거 파일 아님).
#   - 사용량은 thread 누적값의 차이로만 내고, 근거가 없으면 unknown(null)이다.
# 사례:
#   H 핸드셰이크 / N 신규·재개 / S 스키마·결과 / P 역할 정책(읽기 전용 사후 대조·스냅샷 실패·하위 Agent 금지의 유효 적용 확인 포함) / C 재개 안전성(고유 key 역할·불명 호출의 세션 확정 거부 포함)
#   G 편집 역할의 필수 훅 게이트(hooks/list 로 등록·활성·신뢰 확인 — 워커·수정자·디자이너, 실패는 FAILED_BEFORE_SEND, linked worktree, 단독 판정 명령, 리뷰 루프·합의 루프)
#   T 완료 분기 / B 세션·backend 변경 / I 격리·설치 / U 사용량 / L 리뷰 루프·합의 루프 통합(불명 편집 결과는 다음 리뷰어·검증자로 가지 않는다) / X 단독 명령(상대·절대·심볼릭 링크 경로, worktree 루트)
#   A thread 보관(호출 끝 archive·재개 전 unarchive — 표시 정리라 판정 불변, 불명은 보관하지 않음)
#   W 최종 메시지 공백 폭주 감시(감지 → turn/interrupt, 결과 불수용, 재전송 없음)
#   TR 역할별 서비스 등급(인자·재개·turn 요청, 역할 격리, 미설정 불변, 필드 없음·응답 불일치 중단, 등급이 다른 세션 원장·완료 결과·워커 저널)
#   V 사전 검사 캐시와 런타임 실행 파일의 결속(SHA-256·ABI — JS 시절·다른 실행 파일의 캐시는 다시 만든다)
# 공용 준비: tests/codex-app-server-fixture.sh. 리뷰·합의 루프 통합과 훅 게이트는 tests/smoke-codex-app-server-gates.sh,
#   단독 명령·thread 보관·퇴화 감시·거절 경쟁·reconcile·서비스 등급은 tests/smoke-codex-app-server-lifecycle.sh 에 있다.
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/codex-app-server-fixture.sh"

# ===== H1: 핸드셰이크 — initialize → initialized → thread/start → turn/start, 결과 수신 =====
reset_case
ro_call h1 "$TMP/side/h1.json" > "$TMP/h1.log" 2>&1 || { cat "$TMP/h1.log"; fail "H1: 정상 호출 실패"; }
[ "$(jq -c . "$TMP/side/h1.json")" = '{"ok":true}' ] || fail "H1: 결과 JSON 불일치: $(cat "$TMP/side/h1.json")"
[ "$(grep '^rpc ' "$FAKE_LOG" | awk '{print $2}' | paste -sd' ' -)" = "initialize initialized thread/start turn/start thread/archive" ] \
  || fail "H1: 프로토콜 순서 불일치: $(grep '^rpc ' "$FAKE_LOG" | awk '{print $2}' | paste -sd' ' -)"
# 기본 설정은 최종 메시지 공백 폭주 감시(CODEX_APP_SERVER_WHITESPACE_RUN_LIMIT=2000)가 켜져 있어 agentMessage delta 만 구독한다(한도 0 의 종전 opt-out 은 W5)
grep -q '^rpc initialize client=feature-skill optOut=1 deltaOptOut=no$' "$FAKE_LOG" || fail "H1: 기본 감시 설정에서 agentMessage delta 만 구독하고 나머지 후보(reasoning delta)는 opt-out 해야 한다: $(grep '^rpc initialize' "$FAKE_LOG")"
[ "$(state_of h1)" = CONSUMED ] || fail "H1: 기록 상태가 CONSUMED 가 아님: $(state_of h1)"
[ "$(jq -r '[.history[].state] | join(">")' "$(rec h1)")" = "PREPARED>THREAD_READY>SEND_UNCONFIRMED>RUNNING>RESULT_READY>CONSUMED" ] \
  || fail "H1: 상태 전이 기록 불일치: $(jq -c '.history' "$(rec h1)")"
jq -e '.thread_id=="thr-1" and .turn_id=="turn-1" and .turn_status=="completed" and .final_message.item_id=="m-1"' "$(rec h1)" >/dev/null || fail "H1: thread/turn 결속 기록 없음"
[ -s "$TMP/side/h1.json.appserver.jsonl" ] && [ -f "$TMP/side/h1.json.stderr.log" ] && [ -s "$TMP/side/h1.json.appserver.sent.jsonl" ] || fail "H1: 원본 로그(appserver.jsonl / sent / stderr) 없음"
[ ! -f "$TMP/side/h1.json.events.jsonl" ] || fail "H1: codex exec 형식 이름(events.jsonl)으로 로그가 남음"
grep -q '"text_sha256"' "$TMP/side/h1.json.appserver.sent.jsonl" && ! grep -q '"text":"prompt"' "$TMP/side/h1.json.appserver.sent.jsonl" || fail "H1: 전송 로그에 프롬프트 원문이 남음"
[ "$(execs)" -eq 0 ] || fail "H1: codex exec 가 호출됨"
pass "H1: initialize → initialized → thread/start → turn/start, 결과 수신·상태 전이·원본 로그 분리"

# ===== H2~H5: 핸드셰이크 실패는 turn/start 전 실패(모델 0회)이고 서로 다른 오류 코드다 =====
for sc in "init_error:CODEX_APP_SERVER_INIT_FAILED" "exit_before_init:CODEX_APP_SERVER_EXITED" "garbage_before_init:CODEX_APP_SERVER_EVENT_PARSE"; do
  reset_case
  FAKE_SCENARIO="${sc%%:*}" ro_call h2 "$TMP/side/h2.json" > "$TMP/h2.log" 2>&1 && fail "H2(${sc%%:*}): 실패해야 하는데 성공"
  [ "$(state_of h2)" = FAILED_BEFORE_SEND ] && [ "$(code_of h2)" = "${sc#*:}" ] || { cat "$TMP/h2.log"; fail "H2(${sc%%:*}): 상태/코드 불일치: $(state_of h2) $(code_of h2)"; }
  [ "$(turns)" -eq 0 ] && [ ! -f "$TMP/side/h2.json" ] || fail "H2(${sc%%:*}): turn 이 전송됐거나 결과가 생김"
  [ ! -f .agent-work/usage.jsonl ] || fail "H2(${sc%%:*}): 모델 호출이 없는데 usage 행이 생김"
  # turn/start 미전송이 기록으로 확정됐으므로 재실행은 새 호출로 이어 간다
  ro_call h2 "$TMP/side/h2.json" > "$TMP/h2b.log" 2>&1 || { cat "$TMP/h2b.log"; fail "H2(${sc%%:*}): 미전송 실패 뒤 재실행이 막힘"; }
done
reset_case
CODEX_APP_SERVER_RPC_TIMEOUT_SEC=1 FAKE_SCENARIO=init_hang ro_call h3 "$TMP/side/h3.json" > "$TMP/h3.log" 2>&1 && fail "H3: 응답 없는 initialize 가 성공"
[ "$(code_of h3)" = CODEX_APP_SERVER_RPC_TIMEOUT ] && [ "$(state_of h3)" = FAILED_BEFORE_SEND ] || fail "H3: RPC timeout 코드 불일치: $(state_of h3) $(code_of h3)"
reset_case
FAKE_SCENARIO=reorder ro_call h4 "$TMP/side/h4.json" > "$TMP/h4.log" 2>&1 || { cat "$TMP/h4.log"; fail "H4: 응답보다 알림이 먼저 온 호출이 실패"; }
[ "$(jq -c . "$TMP/side/h4.json")" = '{"ok":true}' ] && [ "$(jq -r .turn_id "$(rec h4)")" = turn-1 ] || fail "H4: 순서가 바뀐 응답에서 turn 결속 실패"
[ "$(execs)" -eq 0 ] || fail "H: codex exec 가 호출됨"
pass "H2~H5: initialize 오류·조기 종료·깨진 출력·RPC timeout 은 각자 다른 코드의 '전송 전 실패'(모델 0회), 응답/알림 순서 뒤바뀜은 정상 수신"

# ===== N1: 같은 key 두 번, accept 없음 → 둘 다 thread/start (스테이징만으로는 resume 하지 않는다) =====
reset_case
ro_call n1 "$TMP/side/n1a.json" >/dev/null 2>&1 || fail "N1: 1차 호출 실패"
ro_call n1 "$TMP/side/n1b.json" >/dev/null 2>&1 || fail "N1: 2차 호출 실패"
[ "$(grep -c '^rpc thread/start ' "$FAKE_LOG")" -eq 2 ] && [ "$(grep -c '^rpc thread/resume ' "$FAKE_LOG")" -eq 0 ] || fail "N1: accept 없이 resume 이 일어남: $(grep '^rpc thread/' "$FAKE_LOG")"
[ -f .agent-work/.session-n1.codex.json.new ] && [ ! -f .agent-work/.session-n1.codex.json ] || fail "N1: 원장 스테이징/확정 상태 불일치"
pass "N1: 스테이징만으로는 resume 하지 않음"

# ===== N2: accept 후 같은 key → 원장의 thread id 로만 thread/resume, 다른 key 는 새 thread =====
reset_case
ro_call n2 "$TMP/side/n2a.json" >/dev/null 2>&1 && accept REVIEWER n2 || fail "N2: 준비 실패"
jq -e --argjson cv "$REVIEW_CONTRACT" --arg root "$ROOT" '.version==2 and .backend=="app_server" and .key=="n2" and .role=="REVIEWER" and .cli=="codex" and .thread_id=="thr-1"
  and .sandbox=="read-only" and (.contract_version|tonumber)==$cv and .project_root==$root and (.schema_sha256|length)==64 and .last_accepted_turn_id=="turn-1"' .agent-work/.session-n2.codex.json >/dev/null \
  || fail "N2: 원장 내용 불일치: $(cat .agent-work/.session-n2.codex.json)"
[ "$(state_of n2)" = ACCEPTED ] || fail "N2: accept 뒤 기록 상태가 ACCEPTED 가 아님"
ro_call n2 "$TMP/side/n2b.json" > "$TMP/n2.log" 2>&1 || { cat "$TMP/n2.log"; fail "N2: 재개 호출 실패"; }
grep -q '^rpc thread/resume thread=thr-1 .*sandbox=read-only approval=never excludeTurns=true' "$FAKE_LOG" || fail "N2: 저장된 thread 로 resume 하지 않음: $(grep '^rpc thread/' "$FAKE_LOG")"
[ "$(grep -c '^rpc thread/start ' "$FAKE_LOG")" -eq 1 ] || fail "N2: 재개인데 새 thread 를 만들었다"
grep '^rpc turn/start ' "$FAKE_LOG" | tail -1 | grep -q 'thread=thr-1 turn=turn-2 .*schema=yes approval=never' || fail "N2: 재개 turn 이 같은 thread·스키마·승인 정책이 아님: $(grep '^rpc turn/start' "$FAKE_LOG" | tail -1)"
grep '^rpc turn/start ' "$FAKE_LOG" | grep -vq 'effort=high' && fail "N2: 신규/재개 turn 의 effort 가 설정값(high)이 아님"
! grep -Eq 'thread/list|thread/loaded/list|--last' "$FAKE_LOG" || fail "N2: thread 자동 검색(list/--last)이 쓰였다"
ro_call n2other "$TMP/side/n2c.json" >/dev/null 2>&1 || fail "N2: 다른 key 호출 실패"
[ "$(jq -r .thread_id "$(rec n2other)")" = thr-2 ] || fail "N2: 다른 key 가 새 thread 를 쓰지 않음"
pass "N2: accept 된 key 는 원장 thread id 로만 thread/resume(모델·effort·sandbox·승인·스키마 유지), 다른 key 는 새 thread, 자동 검색 없음"

# ===== S1: 결과가 JSON 객체가 아니면 수용하지 않는다 / 과거 파일을 이번 결과로 쓰지 않는다 =====
reset_case
printf '{"stale":"previous-run"}' > "$TMP/side/s1.json"
printf 'sorry, not json' > "$FAKE_STATE/reply-1.txt"
ro_call s1 "$TMP/side/s1.json" > "$TMP/s1.log" 2>&1 && fail "S1: JSON 이 아닌 최종 메시지가 수용됨"
[ "$(state_of s1)" = REJECTED ] && [ "$(code_of s1)" = CODEX_APP_SERVER_RESULT_NOT_JSON ] || fail "S1: 상태/코드 불일치: $(state_of s1) $(code_of s1)"
[ ! -f .agent-work/.session-s1.codex.json.new ] || fail "S1: 결과 없는 호출이 세션을 스테이징함"
pass "S1: 최종 메시지가 JSON 객체가 아니면 REJECTED — 과거 \$out 을 이번 결과로 돌려주지 않는다(반환 실패)"

# ===== S2: outputSchema 미지원 서버 → 실행 전 오류, 무스키마·exec 대체 없음 =====
reset_case
rm -f .agent-work/.codex-app-server-preflight.json
FAKE_SCHEMA_DROP=outputSchema ro_call s2 "$TMP/side/s2.json" > "$TMP/s2.log" 2>&1 && fail "S2: outputSchema 미지원인데 성공"
expect_fail S2 "$TMP/s2.log" CODEX_APP_SERVER_PROTOCOL_UNSUPPORTED 'TurnStartParams.json#outputSchema'
[ "$(spawns)" -eq 0 ] && [ "$(execs)" -eq 0 ] && [ ! -f "$(rec s2)" ] || fail "S2: 서버를 띄웠거나 exec 로 대체했다"
rm -f .agent-work/.codex-app-server-preflight.json
pass "S2: outputSchema 미지원은 사전 오류(서버 미기동, exec 대체 없음)"

# ===== S3: 워커 결과(스키마 편집 역할) — 유효 JSON 은 \$out 으로, 무효는 불수용 =====
reset_case
printf '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}' > "$FAKE_STATE/reply-1.txt"
FAKE_APP_EDIT_CMD='echo "worker edit" >> src/u01.txt' edit_call WORKER w3 "$TMP/side/w3.log" "$WORKER_SCHEMA_FILE" "$TMP/side/w3-result.json" > "$TMP/s3.log" 2>&1 || { cat "$TMP/s3.log"; fail "S3: 워커 호출 실패"; }
[ "$(jq -r .status "$TMP/side/w3-result.json")" = DONE ] && grep -q 'worker edit' src/u01.txt || fail "S3: 워커 결과/편집이 반영되지 않음"
printf 'I finished everything!' > "$FAKE_STATE/reply-2.txt"
edit_call WORKER w3b "$TMP/side/w3b.log" "$WORKER_SCHEMA_FILE" "$TMP/side/w3b-result.json" > "$TMP/s3b.log" 2>&1; rc=$?
[ "$rc" -eq 20 ] && [ ! -f "$TMP/side/w3b-result.json" ] && [ "$(code_of w3b)" = CODEX_APP_SERVER_RESULT_NOT_JSON ] || { cat "$TMP/s3b.log"; fail "S3: 무효 워커 결과가 불수용되지 않음(rc=$rc)"; }
git checkout -q -- src/u01.txt
pass "S3: 워커 유효 결과는 \$out, 무효 결과는 rc 20 + 결과 파일 없음"

# ===== P1: 역할 정책 — sandbox·승인·모델·effort 는 프로세스 인자와 요청 양쪽에, 워커의 agents.enabled=false 는 워커 프로세스에만 =====
grep -q '^spawn app-server -c sandbox_mode="workspace-write" -c approval_policy="never" -c model="gpt-6-luna" -c model_reasoning_effort="medium" -c agents.enabled=false -c features.multi_agent_v2=false -c features.multi_agent=false --listen stdio://$' "$FAKE_LOG" \
  || fail "P1: 워커 프로세스 인자 불일치: $(grep '^spawn' "$FAKE_LOG" | head -1)"
grep -q '^rpc thread/start .*model=gpt-6-luna sandbox=workspace-write approval=never ephemeral=false' "$FAKE_LOG" || fail "P1: 워커 thread/start 설정 불일치"
grep '^rpc turn/start ' "$FAKE_LOG" | grep -q 'sandboxPolicy=yes' && fail "P1: turn 단위 sandboxPolicy 로 사용자 설정을 덮어썼다"
reset_case
ro_call p1 "$TMP/side/p1.json" >/dev/null 2>&1 || fail "P1: 리뷰어 호출 실패"
sed -i.bak 's/^FIXER_CLI=.*/FIXER_CLI="codex"/; s/^FIXER_MODEL=.*/FIXER_MODEL="gpt-6-sol"/' "$CFG" && rm -f "$CFG.bak"
edit_call FIXER p1fix "$TMP/side/p1fix.log" > "$TMP/p1.log" 2>&1 || { cat "$TMP/p1.log"; fail "P1: 수정자(codex) 호출 실패"; }
sed -i.bak 's/^FIXER_CLI=.*/FIXER_CLI="claude"/; s/^FIXER_MODEL=.*/FIXER_MODEL="claude-sonnet-5-5"/' "$CFG" && rm -f "$CFG.bak"
sed -i.bak 's/^DESIGNER_CLI=.*/DESIGNER_CLI="codex"/; s/^DESIGN_REVISION_MODEL=.*/DESIGN_REVISION_MODEL="gpt-6-astra"/' "$CFG" && rm -f "$CFG.bak"
edit_call DESIGNER designer-impl "$TMP/side/p1des.log" > "$TMP/p1d.log" 2>&1; drc=$?
sed -i.bak 's/^DESIGNER_CLI=.*/DESIGNER_CLI="claude"/; s/^DESIGN_REVISION_MODEL=.*/DESIGN_REVISION_MODEL="claude-fable-5-2"/' "$CFG" && rm -f "$CFG.bak"
[ "$drc" -eq 0 ] && grep -q '^spawn app-server -c sandbox_mode="workspace-write" .*model="gpt-6-astra"' "$FAKE_LOG" || { cat "$TMP/p1d.log"; fail "P1: 디자이너(codex) 편집 호출 실패(rc=$drc)"; }
grep '^spawn ' "$FAKE_LOG" | grep -Eq 'agents.enabled|features.multi_agent' && fail "P1: 워커가 아닌 역할의 프로세스에 하위 Agent 금지 설정이 새어 나감: $(grep '^spawn' "$FAKE_LOG")"
grep -Eq '^rpc (config/read|experimentalFeature/list)' "$FAKE_LOG" && fail "P1: 워커가 아닌 역할이 하위 Agent 금지 확인을 탔다"
grep -q '^spawn app-server -c sandbox_mode="read-only" ' "$FAKE_LOG" && grep -q '^spawn app-server -c sandbox_mode="workspace-write" .*model="gpt-6-sol"' "$FAKE_LOG" || fail "P1: 읽기 전용/편집 역할의 sandbox 인자 불일치"
[ -f "$TMP/side/p1fix.log.last-message.txt" ] || fail "P1: 스키마 없는 편집 역할의 최종 메시지 파일 없음"
pass "P1: 읽기 전용=read-only · 편집=workspace-write · 승인 never, agents.enabled=false 는 워커 프로세스에만(누출 없음)"

# ===== P2: 설치된 codex 가 agents.enabled 키를 받지 않으면 워커를 띄우지 않는다 / 서버가 다른 설정을 돌려주면 turn 전에 멈춘다 =====
reset_case
rm -f .agent-work/.codex-app-server-preflight.json
FAKE_AGENTS_KEY_UNSUPPORTED=1 edit_call WORKER p2 "$TMP/side/p2.log" "$WORKER_SCHEMA_FILE" "$TMP/side/p2-result.json" > "$TMP/p2.log" 2>&1 && fail "P2: agents 정책 미지원인데 성공"
expect_fail P2 "$TMP/p2.log" CODEX_APP_SERVER_AGENTS_POLICY_UNSUPPORTED
[ "$(spawns)" -eq 0 ] || fail "P2: 정책 미지원인데 서버를 띄웠다"
rm -f .agent-work/.codex-app-server-preflight.json
for sc in settings_model settings_sandbox settings_approval ephemeral_true resume_wrong_thread extra_thread_started; do
  reset_case
  if [ "$sc" = resume_wrong_thread ]; then ro_call p2s "$TMP/side/p2s.json" >/dev/null 2>&1 && accept REVIEWER p2s || fail "P2($sc): 준비 실패"; fi
  before="$(turns)"
  FAKE_SCENARIO="$sc" ro_call p2s "$TMP/side/p2s-b.json" > "$TMP/p2s.log" 2>&1 && fail "P2($sc): 설정·thread 불일치인데 성공"
  [ "$(state_of p2s)" = FAILED_BEFORE_SEND ] && [ "$(turns)" -eq "$before" ] || { cat "$TMP/p2s.log"; fail "P2($sc): turn 전송 전에 멈추지 않음: $(state_of p2s) $(code_of p2s)"; }
done
[ "$(code_of p2s)" = CODEX_APP_SERVER_THREAD_NOT_UNIQUE ] || fail "P2: thread 유일성 위반 코드 불일치: $(code_of p2s)"
pass "P2: agents 정책 미지원 → 서버 미기동 / 모델·sandbox·승인·ephemeral·thread id 불일치·thread 중복 → turn 전송 전 중단"

# ===== P3: 읽기 전용 역할이 작업 트리·index 를 바꾸면 판정을 수용하지 않는다(자동 원복 없음) =====
reset_case
FAKE_APP_EDIT_CMD='echo "reviewer touched source" >> src/u01.txt' ro_call p3 "$TMP/side/p3.json" > "$TMP/p3.log" 2>&1 && fail "P3: 읽기 전용 역할이 소스를 바꿨는데 결과가 수용됨"
expect_fail P3 "$TMP/p3.log" CODEX_APP_SERVER_READONLY_VIOLATION
[ ! -f "$TMP/side/p3.json" ] && [ "$(state_of p3)" = REJECTED ] && [ ! -f .agent-work/.session-p3.codex.json.new ] || fail "P3: 위반 결과가 넘어갔거나 세션이 스테이징됨"
grep -q 'reviewer touched source' src/u01.txt || fail "P3: 변경이 자동 원복됨"
git checkout -q -- src/u01.txt
reset_case
FAKE_APP_EDIT_CMD='echo staged > src/new.txt && git add src/new.txt' ro_call p3 "$TMP/side/p3.json" > "$TMP/p3.log" 2>&1 && fail "P3: 읽기 전용 역할이 index 를 바꿨는데 결과가 수용됨"
expect_fail P3 "$TMP/p3.log" CODEX_APP_SERVER_READONLY_VIOLATION
git reset -q -- src/new.txt; rm -f src/new.txt
pass "P3: 읽기 전용 역할의 작업 트리·index 변경 → CODEX_APP_SERVER_READONLY_VIOLATION(결과 불수용, 변경 보존)"

# ===== C1: turn/start 응답 전 서버 종료 → UNKNOWN, 재실행은 모델 0회, 조회로 복구 뒤 새 turn 없이 결과 수용 =====
reset_case
FAKE_SCENARIO=crash_before_turn_response ro_call c1 "$TMP/side/c1.json" > "$TMP/c1.log" 2>&1 && fail "C1: 응답 없이 죽은 호출이 성공"
[ "$(state_of c1)" = UNKNOWN ] && [ "$(code_of c1)" = CODEX_APP_SERVER_EXITED ] && [ "$(jq -r '.turn_id // "none"' "$(rec c1)")" = none ] || fail "C1: 상태 불일치: $(state_of c1) $(code_of c1)"
cp "$(rec c1)" "$TMP/c1-record.json"
for i in 1 2; do
  ro_call c1 "$TMP/side/c1.json" > "$TMP/c1b.log" 2>&1 && fail "C1: 불명 상태에서 재실행이 진행됨"
  expect_fail C1 "$TMP/c1b.log" CODEX_TURN_UNCERTAIN 'reconcile c1'
done
[ "$(turns)" -eq 1 ] && [ "$(spawns)" -eq 1 ] || fail "C1: 불명 상태 재실행이 서버·turn 을 다시 만들었다(turn $(turns), spawn $(spawns))"
cmp -s "$(rec c1)" "$TMP/c1-record.json" || fail "C1: 재실행이 불명 기록을 바꿨다"
[ ! -f .agent-work/.session-c1.codex.json ] && [ ! -f .agent-work/.session-c1.codex.json.new ] || fail "C1: 불명 호출이 세션을 만들었다"
verdict="$(cli reconcile c1 2>"$TMP/c1r.err")" || { cat "$TMP/c1r.err"; fail "C1: reconcile 실행 실패"; }
[ "$(printf '%s' "$verdict" | jq -r '.verdict')" = RECOVERED ] && [ "$(printf '%s' "$verdict" | jq -r '.evidence.client_id_match')" = true ] || fail "C1: reconcile 판정 불일치: $verdict"
[ "$(turns)" -eq 1 ] || fail "C1: reconcile 이 새 turn 을 보냈다"
grep -q '^rpc thread/turns/list thread=thr-1' "$FAKE_LOG" && grep -q '^rpc thread/items/list thread=thr-1 turn=turn-1' "$FAKE_LOG" || fail "C1: 조회가 paginated history 를 쓰지 않음"
[ "$(state_of c1)" = RESULT_READY ] && jq -e '.recovered==true and .turn_id=="turn-1"' "$(rec c1)" >/dev/null || fail "C1: 복구 뒤 기록 불일치"
ro_call c1 "$TMP/side/c1.json" > "$TMP/c1c.log" 2>&1 || { cat "$TMP/c1c.log"; fail "C1: 복구된 결과의 수용 실패"; }
[ "$(turns)" -eq 1 ] && [ "$(jq -c . "$TMP/side/c1.json")" = '{"ok":true}' ] && [ "$(state_of c1)" = CONSUMED ] || fail "C1: 복구 결과를 새 turn 없이 쓰지 않음"
[ "$(grep -c . .agent-work/usage.jsonl)" -eq 1 ] && jq -e '.usage_observation_status!="complete" and .input_uncached==null and .estimated_cost_usd==null' .agent-work/usage.jsonl >/dev/null || fail "C1: 사용량 행이 1개(unknown)가 아님: $(cat .agent-work/usage.jsonl)"
pass "C1: 전송 뒤 응답 소실 → UNKNOWN, 재실행 모델 0회·기록 보존, reconcile(clientId 증거)로 복구 뒤 새 turn 없이 수용, usage 1행(unknown)"

# ===== C2: thread 기록에도 없는 turn → 조회는 '미실행'으로 단정하지 않는다, 사용자가 discard 한 뒤에만 새 turn =====
reset_case
FAKE_SCENARIO=crash_before_turn_response,crash_unrecorded ro_call c2 "$TMP/side/c2.json" >/dev/null 2>&1 && fail "C2: 죽은 호출이 성공"
verdict="$(cli reconcile c2 2>/dev/null)"
[ "$(printf '%s' "$verdict" | jq -r '.verdict')" = NOT_FOUND ] && [ "$(state_of c2)" = UNKNOWN ] || fail "C2: 증거 없음이 NOT_FOUND/기록 유지가 아님: $verdict / $(state_of c2)"
ro_call c2 "$TMP/side/c2.json" > "$TMP/c2.log" 2>&1 && fail "C2: 조회만으로 불명이 풀렸다"
[ "$(turns)" -eq 1 ] || fail "C2: 재실행이 turn 을 보냈다"
cli discard c2 > "$TMP/c2d.log" 2>&1 || { cat "$TMP/c2d.log"; fail "C2: discard 실패"; }
[ ! -f "$(rec c2)" ] && ls .agent-work/codex-app-server/c2/*.json >/dev/null 2>&1 || fail "C2: discard 가 기록을 보관 위치로 옮기지 않음"
ro_call c2 "$TMP/side/c2.json" > "$TMP/c2e.log" 2>&1 || { cat "$TMP/c2e.log"; fail "C2: discard 뒤 재실행 실패"; }
[ "$(turns)" -eq 2 ] || fail "C2: discard 뒤 새 turn 이 1회가 아님"
pass "C2: 증거 없는 불명은 조회로 풀리지 않는다 — 사용자의 discard 뒤에만 새 turn"

# ===== C3: turn id 확정 뒤·완료 이벤트 전 종료, 끊긴 마지막 줄 → UNKNOWN + turn id 로 복구 =====
for sc in crash_after_turn_started crash_before_completed partial_line_exit; do
  reset_case
  FAKE_SCENARIO="$sc" ro_call c3 "$TMP/side/c3.json" > "$TMP/c3.log" 2>&1 && fail "C3($sc): 완료 전 종료가 성공으로 처리됨"
  [ "$(state_of c3)" = UNKNOWN ] && [ "$(jq -r .turn_id "$(rec c3)")" = turn-1 ] || { cat "$TMP/c3.log"; fail "C3($sc): UNKNOWN + turn id 기록이 아님: $(state_of c3) $(code_of c3)"; }
  ro_call c3 "$TMP/side/c3.json" >/dev/null 2>&1 && fail "C3($sc): 불명 재실행이 진행됨"
  [ "$(turns)" -eq 1 ] || fail "C3($sc): 중복 turn"
  [ "$(cli reconcile c3 2>/dev/null | jq -r .verdict)" = RECOVERED ] || fail "C3($sc): turn id 로 복구하지 못함"
done
pass "C3: turn 시작 뒤 종료·완료 이벤트 전 종료·끊긴 줄 → UNKNOWN, 중복 turn 0회, turn id 증거로 복구"

# ===== C4: 기록으로 판정 — 전송 전 상태는 이어 가고, 전송 뒤 상태는 멈춘다 / 다른 실행이 준비 중이면 끼어들지 않는다 =====
reset_case
ro_call c4 "$TMP/side/c4a.json" >/dev/null 2>&1 || fail "C4: 준비 실패"
for st in PREPARED THREAD_READY; do
  jq --arg s "$st" '.state=$s | .runner_pid=999999' "$(rec c4)" > t && mv t "$(rec c4)"
  before="$(turns)"
  ro_call c4 "$TMP/side/c4b.json" > "$TMP/c4.log" 2>&1 || { cat "$TMP/c4.log"; fail "C4($st): 전송 전 상태에서 이어 가지 못함"; }
  [ "$(turns)" -eq $((before + 1)) ] || fail "C4($st): 새 호출이 1회가 아님"
done
for st in SEND_UNCONFIRMED RUNNING; do
  jq --arg s "$st" '.state=$s' "$(rec c4)" > t && mv t "$(rec c4)"
  before="$(turns)"
  ro_call c4 "$TMP/side/c4c.json" > "$TMP/c4.log" 2>&1 && fail "C4($st): 전송 뒤 상태에서 재실행이 진행됨"
  expect_fail "C4($st)" "$TMP/c4.log" CODEX_TURN_UNCERTAIN
  [ "$(turns)" -eq "$before" ] || fail "C4($st): turn 이 전송됨"
done
sleep 30 & other_pid=$!
jq --argjson p "$other_pid" '.state="PREPARED" | .runner_pid=$p' "$(rec c4)" > t && mv t "$(rec c4)"
ro_call c4 "$TMP/side/c4d.json" > "$TMP/c4.log" 2>&1 && { kill "$other_pid" 2>/dev/null; fail "C4: 다른 실행이 준비 중인데 끼어들었다"; }
kill "$other_pid" 2>/dev/null; wait "$other_pid" 2>/dev/null
expect_fail C4 "$TMP/c4.log" CODEX_TURN_IN_PROGRESS
pass "C4: PREPARED/THREAD_READY(모델 0회 확정)는 이어 가고 SEND_UNCONFIRMED/RUNNING 은 멈춘다, 살아 있는 다른 실행의 준비 기록 위에는 끼어들지 않는다"

# ===== C5: 결과를 남기고 Shell 이 죽은 경우 — 읽기 전용은 입력 지문이 같을 때만 새 turn 없이 수용, 편집 역할·다른 입력은 멈춘다 =====
reset_case
( source "$LOADER"; codex_app_invoke REVIEWER readonly c5 smoke-c5 "$SCHEMA" "$TMP/side/c5.json" "prompt" ) >/dev/null 2>&1 || fail "C5: 준비 실패"
[ "$(state_of c5)" = RESULT_READY ] && [ ! -f "$TMP/side/c5.json" ] || fail "C5: 준비 상태 불일치"
ro_call c5 "$TMP/side/c5.json" "another prompt" > "$TMP/c5.log" 2>&1 && fail "C5: 다른 프롬프트인데 저장된 결과를 썼다"
expect_fail C5 "$TMP/c5.log" CODEX_TURN_RESULT_UNCONSUMED
ro_call c5 "$TMP/side/c5.json" > "$TMP/c5b.log" 2>&1 || { cat "$TMP/c5b.log"; fail "C5: 같은 입력의 결과 재사용 실패"; }
[ "$(turns)" -eq 1 ] && [ "$(grep -c . .agent-work/usage.jsonl)" -eq 1 ] && [ "$(state_of c5)" = CONSUMED ] || fail "C5: 재사용이 새 turn·중복 usage 행을 만들었다"
( source "$LOADER"; codex_app_invoke WORKER edit c5w smoke-c5w "$WORKER_SCHEMA_FILE" "$TMP/side/c5w.log" "prompt" ) >/dev/null 2>&1 || fail "C5: 편집 준비 실패"
edit_call WORKER c5w "$TMP/side/c5w.log" "$WORKER_SCHEMA_FILE" "$TMP/side/c5w-result.json" > "$TMP/c5w.log" 2>&1 && fail "C5: 편집 역할의 미소비 결과 위에서 진행됨"
expect_fail C5 "$TMP/c5w.log" CODEX_TURN_RESULT_UNCONSUMED
[ "$(turns)" -eq 2 ] || fail "C5: 편집 역할 재실행이 turn 을 보냈다"
pass "C5: 미소비 완료 결과 — 읽기 전용+같은 입력만 새 turn 없이 수용(usage 1행), 다른 입력·편집 역할은 CODEX_TURN_RESULT_UNCONSUMED"

# ===== C5L: 로그를 마감하지 못한 완료 결과(log_state≠closed·log_failure)는 같은 입력이어도 재사용하지 않는다 — 정상 종결 기록은 log_state=closed =====
for v in open failed; do
  reset_case
  ( source "$LOADER"; codex_app_invoke REVIEWER readonly c5l smoke-c5l "$SCHEMA" "$TMP/side/c5l.json" "prompt" ) >/dev/null 2>&1 || fail "C5L($v): 준비 실패"
  [ "$(state_of c5l)" = RESULT_READY ] && [ "$(jq -r '.log_state' "$(rec c5l)")" = closed ] || fail "C5L($v): 정상 종결 기록의 log_state 가 closed 가 아님: $(jq -c '{state, log_state}' "$(rec c5l)")"
  if [ "$v" = open ]; then jq '.log_state = "open"' "$(rec c5l)" > t; else jq '.log_failure = {detail: "events log write failed: injected", at: "2026-01-01T00:00:00.000Z"}' "$(rec c5l)" > t; fi && mv t "$(rec c5l)"
  ro_call c5l "$TMP/side/c5l.json" > "$TMP/c5l.log" 2>&1 && fail "C5L($v): 로그가 마감되지 않은 결과를 재사용했다"
  expect_fail "C5L($v)" "$TMP/c5l.log" CODEX_TURN_RESULT_UNCONSUMED
  [ "$(turns)" -eq 1 ] && [ ! -f "$TMP/side/c5l.json" ] || fail "C5L($v): 새 turn 을 보냈거나 결과를 넘겼다"
done
pass "C5L: 정상 종결 기록은 log_state=closed, 로그 미마감(open)·로그 실패(log_failure) 기록의 완료 결과는 같은 입력이어도 재사용하지 않고 CODEX_TURN_RESULT_UNCONSUMED(새 turn 0)"

# ===== C6: 수용되지 않은 재개 응답 위에 같은 thread 로 다시 보내지 않는다(읽기 전용) =====
reset_case
ro_call c6 "$TMP/side/c6a.json" >/dev/null 2>&1 && accept REVIEWER c6 || fail "C6: 준비 실패"
ro_call c6 "$TMP/side/c6b.json" >/dev/null 2>&1 || fail "C6: 재개 호출 실패"
ro_call c6 "$TMP/side/c6c.json" > "$TMP/c6.log" 2>&1 && fail "C6: 수용되지 않은 재개 응답 뒤에 다시 보냈다"
expect_fail C6 "$TMP/c6.log" SESSION_RESUME_UNCERTAIN
[ "$(turns)" -eq 2 ] || fail "C6: turn 이 추가로 전송됨"
accept REVIEWER c6 || fail "C6: accept 실패"
ro_call c6 "$TMP/side/c6c.json" >/dev/null 2>&1 || fail "C6: 수용 뒤 다음 재개 실패"
pass "C6: 미수용 재개 응답 → SESSION_RESUME_UNCERTAIN, 호출자가 수용한 뒤에만 같은 thread 로 다음 turn"

# ===== C7: 호출마다 key 가 바뀌는 역할(합의 루프의 검증자)도 같은 호출 지점의 불명 기록 위에서는 다시 보내지 않는다 =====
reset_case
val_call() { # key out [prompt] — consensus-loop 과 같이 key 는 호출마다 고유, label 은 호출 지점마다 고정
  ( set -e; source "$LOADER"; run_readonly_json_role VALIDATOR "$1" "design-validator-round-01" "$SCHEMA" "$2" "${3:-prompt}" "" )
}
FAKE_SCENARIO=crash_before_turn_response val_call validator-design-round-01-aaaa "$TMP/side/c7.json" >/dev/null 2>&1 && fail "C7: 죽은 호출이 성공"
[ "$(state_of validator-design-round-01-aaaa)" = UNKNOWN ] || fail "C7: 준비 상태 불일치"
val_call validator-design-round-01-bbbb "$TMP/side/c7.json" > "$TMP/c7.log" 2>&1 && fail "C7: key 만 바뀐 재실행이 같은 프롬프트를 다시 보냈다"
expect_fail C7 "$TMP/c7.log" CODEX_TURN_UNCERTAIN 'reconcile validator-design-round-01-aaaa'
[ "$(turns)" -eq 1 ] && [ ! -f "$(rec validator-design-round-01-bbbb)" ] || fail "C7: 새 key 로 turn·기록이 만들어짐"
[ "$(cli reconcile validator-design-round-01-aaaa 2>/dev/null | jq -r .verdict)" = RECOVERED ] || fail "C7: 조회 복구 실패"
val_call validator-design-round-01-cccc "$TMP/side/c7.json" "changed docs" > "$TMP/c7b.log" 2>&1 && fail "C7: 입력이 바뀌었는데 복구된 결과를 썼다"
expect_fail C7 "$TMP/c7b.log" CODEX_TURN_RESULT_UNCONSUMED
val_call validator-design-round-01-dddd "$TMP/side/c7.json" > "$TMP/c7c.log" 2>&1 || { cat "$TMP/c7c.log"; fail "C7: 복구된 결과의 수용 실패"; }
[ "$(turns)" -eq 1 ] && [ "$(jq -c . "$TMP/side/c7.json")" = '{"ok":true}' ] && [ "$(state_of validator-design-round-01-aaaa)" = CONSUMED ] || fail "C7: 복구 결과를 새 turn 없이 쓰지 않음"
val_call validator-design-round-01-eeee "$TMP/side/c7b.json" >/dev/null 2>&1 || fail "C7: 정리된 뒤의 다음 검증 호출이 막힘"
[ "$(turns)" -eq 2 ] || fail "C7: 다음 검증 호출이 새 turn 1회가 아님"
pass "C7: 고유 key 역할(검증자)도 같은 호출 지점(역할+label)의 불명 기록 위에서는 모델 0회, 복구 결과는 입력 지문이 같을 때만 새 turn 없이 수용"

# ===== T1: 완료 분기 — failed / interrupted / 델타만 / 메시지+실패 / 최종 단계 아님 / 스트림 손상 / turn timeout =====
for sc in "turn_failed:TURN_FAILED:CODEX_APP_SERVER_TURN_FAILED" "turn_interrupted:TURN_FAILED:CODEX_APP_SERVER_TURN_INTERRUPTED" "delta_only:REJECTED:CODEX_APP_SERVER_RESULT_MISSING" \
          "failed_with_message:TURN_FAILED:CODEX_APP_SERVER_TURN_FAILED" "no_final_phase:REJECTED:CODEX_APP_SERVER_RESULT_MISSING" "rerouted:REJECTED:CODEX_APP_SERVER_MODEL_REROUTED" \
          "garbage_mid_turn:UNKNOWN:CODEX_APP_SERVER_EVENT_PARSE"; do
  reset_case; name="${sc%%:*}"; rest="${sc#*:}"
  FAKE_SCENARIO="$name" ro_call t1 "$TMP/side/t1.json" > "$TMP/t1.log" 2>&1 && fail "T1($name): 성공으로 처리됨"
  [ "$(state_of t1)" = "${rest%%:*}" ] && [ "$(code_of t1)" = "${rest#*:}" ] || { cat "$TMP/t1.log"; fail "T1($name): 상태/코드 불일치: $(state_of t1) $(code_of t1)"; }
  [ ! -f "$TMP/side/t1.json" ] && [ ! -f .agent-work/.session-t1.codex.json.new ] || fail "T1($name): 결과·세션이 생김"
  [ "$(grep -c . .agent-work/usage.jsonl)" -eq 1 ] || fail "T1($name): usage 행이 1개가 아님"
done
reset_case
CODEX_APP_SERVER_TURN_TIMEOUT_SEC=1 FAKE_SCENARIO=hang_turn ro_call t1 "$TMP/side/t1.json" > "$TMP/t1.log" 2>&1 && fail "T1(hang): 끝나지 않는 turn 이 성공"
[ "$(state_of t1)" = UNKNOWN ] && [ "$(code_of t1)" = CODEX_APP_SERVER_TURN_TIMEOUT ] || fail "T1(hang): timeout 상태 불일치: $(state_of t1) $(code_of t1)"
[ "$(execs)" -eq 0 ] || fail "T1: 실패를 codex exec 로 복구했다"
pass "T1: failed·interrupted·델타만·메시지 있는 실패 turn·비최종 메시지·모델 reroute·스트림 손상·timeout 은 어느 것도 완료로 승격되지 않는다(exec 대체 0회)"

# ===== T2: 다른 thread/turn 의 이벤트·늦게 온 완료·중복 item 은 결과에 섞이지 않는다 =====
reset_case
printf '{"mine":true}' > "$FAKE_STATE/reply-1.txt"
FAKE_SCENARIO=foreign_events,late_completed,dup_items ro_call t2 "$TMP/side/t2.json" > "$TMP/t2.log" 2>&1 || { cat "$TMP/t2.log"; fail "T2: 호출 실패"; }
[ "$(jq -c . "$TMP/side/t2.json")" = '{"mine":true}' ] || fail "T2: 다른 thread/turn 의 메시지가 결과가 됨: $(cat "$TMP/side/t2.json")"
jq -e '.final_message.agent_messages==1 and .foreign_events>=3' "$(rec t2)" >/dev/null || fail "T2: 중복 item·외부 이벤트 집계 불일치: $(jq -c '{final_message,foreign_events}' "$(rec t2)")"
jq -e '.input_effective==1000' .agent-work/usage.jsonl >/dev/null || fail "T2: 다른 turn 의 사용량이 섞였다: $(cat .agent-work/usage.jsonl)"
pass "T2: 이 호출의 thread/turn 에 결속된 완료 메시지만 결과다(외부 이벤트·늦은 완료·중복 item 무시)"

# ===== T3: 서버의 승인 요청은 자동 수락하지 않는다 =====
reset_case
FAKE_SCENARIO=approval ro_call t3 "$TMP/side/t3.json" > "$TMP/t3.log" 2>&1 && fail "T3: 승인 요청이 있었는데 성공"
grep -q '^approval-response {"decision":"decline"}' "$FAKE_LOG" || fail "T3: 승인 요청에 decline 으로 응답하지 않음: $(grep approval-response "$FAKE_LOG")"
! grep -q '^approval-response {"decision":"accept' "$FAKE_LOG" || fail "T3: 승인 요청을 수락했다"
[ "$(code_of t3)" = CODEX_APP_SERVER_REQUEST_DENIED ] && jq -e '.server_requests[0].method=="item/commandExecution/requestApproval"' "$(rec t3)" >/dev/null || fail "T3: 승인 요청 기록 불일치: $(state_of t3) $(code_of t3)"
grep -q '^rpc turn/interrupt thread=thr-1 turn=turn-1' "$FAKE_LOG" || fail "T3: 승인 요청 뒤 turn 을 중단하지 않음"
pass "T3: 서버 승인 요청 → decline 응답 + turn 중단 + 호출 불수용(무응답·자동 수락 없음)"

# ===== T4: 정상 완료 뒤 서버 프로세스의 비정상 종료 — turn 결과는 쓰되 숨기지 않는다 =====
reset_case
FAKE_SCENARIO=exit_nonzero_after_complete ro_call t4 "$TMP/side/t4.json" > "$TMP/t4.log" 2>&1 || { cat "$TMP/t4.log"; fail "T4: 완료한 turn 이 프로세스 종료 코드 때문에 실패 처리됨"; }
grep -q 'CLI_EXIT_STATUS_MISMATCH' "$TMP/t4.log" && jq -e '.cli=="codex_app_server" and .raw_exit_code==1 and .recovery=="STRUCTURED_RESULT"' .agent-work/cli-anomalies.jsonl >/dev/null \
  || fail "T4: 종료 코드 불일치가 기록되지 않음"
pass "T4: turn 완료 + 프로세스 exit 1 → 결과는 호출자 검사로, 불일치는 WARN + cli-anomalies.jsonl"

# ===== B1: 다른 backend 의 세션 위에서 자동 이관하지 않는다 =====
reset_case
jq -n --arg root "$TMP/repo" '{version:1, key:"b1", role:"REVIEWER", cli:"codex", model:"gpt-5.6-sol", effort:"high", contract_version:"17", project_root:$root, thread_id:"tid-legacy", created_at:"t", last_accepted_label:"", last_accepted_at:""}' > .agent-work/.session-b1.codex.json
ro_call b1 "$TMP/side/b1.json" > "$TMP/b1.log" 2>&1 && fail "B1: legacy_exec 원장 위에서 App Server 로 진행됨"
expect_fail B1 "$TMP/b1.log" SESSION_BACKEND_MISMATCH legacy_exec
printf '{"key":"b1m","invocation_id":"x","label":"y","recorded_at":"z"}\n' > .agent-work/.session-b1m.resume-pending.json
ro_call b1m "$TMP/side/b1m.json" > "$TMP/b1.log" 2>&1 && fail "B1: legacy resume marker 위에서 진행됨"
expect_fail B1 "$TMP/b1.log" SESSION_BACKEND_MISMATCH
echo "11111111-1111-1111-1111-111111111111" > .agent-work/.session-b1c
ro_call b1c "$TMP/side/b1c.json" > "$TMP/b1.log" 2>&1 && fail "B1: claude 세션 위에서 진행됨"
expect_fail B1 "$TMP/b1.log" SESSION_CLI_MISMATCH
echo '{}' > .agent-work/.session-b1n.native.json
ro_call b1n "$TMP/side/b1n.json" > "$TMP/b1.log" 2>&1 && fail "B1: native Agent 세션 위에서 진행됨"
expect_fail B1 "$TMP/b1.log" SESSION_CLI_MISMATCH
[ "$(spawns)" -eq 0 ] || fail "B1: 불일치인데 서버를 띄웠다"
pass "B1: legacy_exec 원장·marker / claude CLI / native Agent 세션 → App Server 로 자동 이관 없음(서버 미기동)"

# ===== B2: App Server 세션 → legacy_exec 로 바꿔도 잇지 않는다, 원장 설정 변경도 자동 fresh 없음 =====
reset_case
ro_call b2 "$TMP/side/b2a.json" >/dev/null 2>&1 && accept REVIEWER b2 || fail "B2: 준비 실패"
( set -e; source "$LOADER"; CODEX_BACKEND=legacy_exec; run_readonly_json_role REVIEWER b2 smoke-b2 "$SCHEMA" "$TMP/side/b2b.json" prompt "" ) > "$TMP/b2.log" 2>&1 && fail "B2: App Server 세션을 codex exec 로 이었다"
expect_fail B2 "$TMP/b2.log" SESSION_BACKEND_MISMATCH
[ "$(execs)" -eq 0 ] || fail "B2: codex exec 가 호출됨"
before="$(turns)"; cp .agent-work/.session-b2.codex.json "$TMP/b2-ledger.json"
for edit in '.model="other-model"' '.effort="low"' '.project_root="/somewhere/else"' '.schema_sha256="0000"' '.sandbox="workspace-write"' '.contract_version="1"'; do
  jq "$edit" "$TMP/b2-ledger.json" > .agent-work/.session-b2.codex.json
  ro_call b2 "$TMP/side/b2c.json" > "$TMP/b2.log" 2>&1 && fail "B2($edit): 원장 불일치인데 진행됨"
  expect_fail "B2($edit)" "$TMP/b2.log" SESSION_LEDGER_MISMATCH
done
[ "$(turns)" -eq "$before" ] && [ "$(grep -c '^rpc thread/start ' "$FAKE_LOG")" -eq 1 ] || fail "B2: 불일치인데 turn·새 thread 가 만들어짐"
pass "B2: App Server 원장 → legacy_exec 금지(exec 0회), 모델·effort·root·schema·sandbox·계약 변경 → SESSION_LEDGER_MISMATCH(자동 fresh·fork 없음)"

# ===== B3: Feature Worker 저널이 codex exec 로 시작된 피처는 App Server 로 옮겨 가지 않는다 =====
reset_case
( set -e
  source "$LOADER"
  SKILL_DIR="$TMP/repo/.claude/skills/feature"; WORKER_SCHEMA="$SKILL_DIR/schemas/worker-result.schema.json"
  log() { echo "$*"; }; env_error() { echo "[ENV] $*" >&2; exit 1; }
  stop_need_user() { echo "[STOP] $1 $2" >&2; exit 2; }; stop_need_docs() { exit 3; }
  source "$SKILL_DIR/scripts/worker-invoke.sh"
  fp="$(worker_contract_fingerprint)" || exit 1
  jq -n --arg model "$(role_model WORKER)" --arg effort "$(role_effort WORKER)" --arg fp "$fp" \
    '{version:1, session:"feature-worker", cli:"codex", model:$model, effort:$effort, contract_fingerprint:$fp,
      generation:1, session_bound:false, session_id:null, last_completed_unit_id:null, last_completed_tree:null, created_at:"t"}' > .agent-work/worker-session.json
  ensure_feature_worker_session
) > "$TMP/b3.log" 2>&1; rc=$?
[ "$rc" -eq 2 ] && grep -q 'WORKER_SESSION_MISMATCH' "$TMP/b3.log" && grep -q 'backend codex_cli→codex_app_server' "$TMP/b3.log" || { cat "$TMP/b3.log"; fail "B3: codex exec 로 시작한 워커 저널이 멈추지 않음(rc=$rc)"; }
rm -f .agent-work/worker-session.json
pass "B3: codex exec 로 시작한 Feature Worker 저널 → WORKER_SESSION_MISMATCH(backend codex_cli→codex_app_server)"

# ===== I1: 다른 작업 루트는 세션·호출 기록·출력을 공유하지 않는다 =====
reset_case
ro_call i1 "$TMP/side/i1.json" >/dev/null 2>&1 && accept REVIEWER i1 || fail "I1: 준비 실패"
rm -rf "$TMP/repo2"; cp -R "$TMP/repo" "$TMP/repo2"; rm -rf "$TMP/repo2/.agent-work/.session-"* "$TMP/repo2/.agent-work/codex-app-server"
( cd "$TMP/repo2" && set -e && source .claude/skills/feature/scripts/lib/bootstrap.sh && run_readonly_json_role REVIEWER i1 smoke-i1 "$SCHEMA" "$TMP/side/i1-repo2.json" prompt "" ) > "$TMP/i1.log" 2>&1 || { cat "$TMP/i1.log"; fail "I1: 다른 루트의 호출 실패"; }
grep '^rpc thread/start ' "$FAKE_LOG" | tail -1 | grep -q "cwd=${ROOT}2\$" || fail "I1: 다른 루트의 호출이 자기 루트를 cwd 로 쓰지 않음: $(grep '^rpc thread/start' "$FAKE_LOG" | tail -1)"
[ "$(jq -r .project_root "$TMP/repo2/.agent-work/.session-i1.codex-turn.json")" = "${ROOT}2" ] && [ "$(jq -r .thread_id "$TMP/repo2/.agent-work/.session-i1.codex-turn.json")" != "$(jq -r .thread_id .agent-work/.session-i1.codex.json)" ] \
  || fail "I1: 두 루트가 같은 thread·기록을 공유한다"
cp .agent-work/.session-i1.codex.json "$TMP/repo2/.agent-work/.session-i1.codex.json"
( cd "$TMP/repo2" && set -e && source .claude/skills/feature/scripts/lib/bootstrap.sh && run_readonly_json_role REVIEWER i1 smoke-i1 "$SCHEMA" "$TMP/side/i1-repo2b.json" prompt "" ) > "$TMP/i1.log" 2>&1 && fail "I1: 다른 루트의 원장으로 resume 됨"
expect_fail I1 "$TMP/i1.log" SESSION_LEDGER_MISMATCH
# 같은 저장소의 git worktree(Git common dir 공유): 러너와 같이 FEATURE_PROJECT_ROOT 로 worktree 를 넘긴다 — 기록 루트는 원본이 아니라 현재 worktree 다.
git worktree add -q "$TMP/wt" -b smoke-wt >/dev/null 2>&1 || fail "I1: git worktree 생성 실패"
WT="$(cd "$TMP/wt" && pwd)"
mkdir -p "$WT/.claude/hooks" "$WT/.agent-work" && cp .claude/hooks/core_rules.md "$WT/.claude/hooks/"
( cd "$WT" && set -e && FEATURE_PROJECT_ROOT="$WT" && export FEATURE_PROJECT_ROOT && source "$LOADER" && run_readonly_json_role REVIEWER i1 smoke-i1 "$ROOT/$SCHEMA" "$TMP/side/i1-wt.json" prompt "" ) > "$TMP/i1.log" 2>&1 || { cat "$TMP/i1.log"; fail "I1: worktree 의 호출 실패"; }
grep '^rpc thread/start ' "$FAKE_LOG" | tail -1 | grep -q "cwd=$WT\$" && grep '^rpc turn/start ' "$FAKE_LOG" | tail -1 | grep -q "cwd=$WT " || fail "I1: worktree 호출의 thread/turn cwd 가 worktree 가 아님"
[ "$(jq -r .project_root "$WT/.agent-work/.session-i1.codex-turn.json")" = "$WT" ] && [ "$(jq -r .thread_id "$WT/.agent-work/.session-i1.codex-turn.json")" != "$(jq -r .thread_id .agent-work/.session-i1.codex.json)" ] \
  || fail "I1: worktree 가 원본 저장소의 세션을 이어 썼다"
[ "$(jq -r .state "$(rec i1)")" = ACCEPTED ] || fail "I1: worktree 호출이 원본 저장소의 호출 기록을 바꿨다"
git worktree remove --force "$TMP/wt" >/dev/null 2>&1; git branch -q -D smoke-wt >/dev/null 2>&1
pass "I1: 작업 루트마다(복사본·git worktree) 세션·호출 기록·thread 가 분리되고, 다른 루트의 원장은 project_root 불일치로 거부된다"

# ===== I2: 프로젝트 사본 — 템플릿의 기본값은 app_server, 줄이 없거나 빈 설정도 app_server, 옛 config.sh 본문은 로더가 사전 거부 =====
INST="$TMP/install-target"; mkdir -p "$INST" && git -C "$INST" init -q
bash "$PROJECT_SRC/tests/embedded-install.sh" "$INST" > "$TMP/i2.log" 2>&1 || { tail -20 "$TMP/i2.log"; fail "I2: 프로젝트 사본 준비 실패"; }
ICFG="$INST/.claude/skills/feature/config.sh"
grep -q '^CODEX_BACKEND="app_server"' "$ICFG" && [ -f "$INST/.claude/skills/feature/scripts/codex-app-server.sh" ] && [ -x "$INST/.claude/skills/feature/bin/feature-codex-app-server" ] \
  || fail "I2: 사본의 기본 backend·런타임 파일 불일치"
sed -i.bak '/^CODEX_BACKEND=/d; s/^TEST_CMD=.*/TEST_CMD="true"/; s/^LINT_CMD=.*/LINT_CMD="true"/' "$ICFG" && rm -f "$ICFG.bak"
[ "$( cd "$INST" && source "$INST/.claude/skills/feature/scripts/lib/bootstrap.sh" && role_backend REVIEWER )" = codex_app_server ] || fail "I2: CODEX_BACKEND 줄이 없는 기존 설정이 기본값 app_server 로 라우팅되지 않음"
[ "$( cd "$INST" && source "$INST/.claude/skills/feature/scripts/lib/bootstrap.sh" && CODEX_BACKEND="" && role_backend REVIEWER )" = codex_app_server ] || fail "I2: 빈 CODEX_BACKEND 가 app_server 로 라우팅되지 않음"
printf 'FEATURE_RUNTIME_CONTRACT_VERSION=2\n' >> "$ICFG"   # 구 설정: 런타임 소유 줄(분리 이전의 런타임 계약 표식)이 남은 config.sh
cp "$ICFG" "$TMP/i2-config.old"
( cd "$INST" && source "$INST/.claude/skills/feature/scripts/lib/bootstrap.sh" ) > "$TMP/i2c.log" 2>&1 && fail "I2: 옛 config.sh 본문(런타임 계약 2)이 새 스크립트와 함께 로드됨"
grep -q '혼합 설치 방지' "$TMP/i2c.log" && cmp -s "$ICFG" "$TMP/i2-config.old" || fail "I2: 혼합 설치 거부·config 보존이 아님"
# 런타임 파일이 빠진 혼합 설치: Codex 역할 호출이 exec 로 대체되지 않고 명시적으로 실패한다
reset_case
mv .claude/skills/feature/scripts/codex-app-server.sh "$TMP/held-codex-app-server.sh"
ro_call i2 "$TMP/side/i2.json" > "$TMP/i2d.log" 2>&1; rc=$?
mv "$TMP/held-codex-app-server.sh" .claude/skills/feature/scripts/codex-app-server.sh
[ "$rc" -ne 0 ] && grep -q 'Codex App Server 런타임 없음' "$TMP/i2d.log" && [ "$(execs)" -eq 0 ] || { cat "$TMP/i2d.log"; fail "I2: 런타임 없는 혼합 설치가 명시적으로 실패하지 않음"; }
pass "I2: 사본의 기본 app_server / 줄이 없거나 빈 설정도 app_server / 옛 본문·런타임 누락은 사전 거부(exec 대체 없음)"

# ===== U1: 사용량 — thread 누적값의 차이, 호출당 1행, 중복 이벤트 무시, 근거 없으면 unknown =====
reset_case
FAKE_SCENARIO=usage_dup ro_call u1 "$TMP/side/u1a.json" >/dev/null 2>&1 && accept REVIEWER u1 || fail "U1: 준비 실패"
ro_call u1 "$TMP/side/u1b.json" >/dev/null 2>&1 || fail "U1: 재개 호출 실패"
[ "$(grep -c . .agent-work/usage.jsonl)" -eq 2 ] || fail "U1: usage 행이 호출당 1개가 아님"
jq -s -e 'all(.[]; .cli=="codex" and .backend=="codex_app_server" and .source=="codex-app-server" and .role=="REVIEWER" and .usage_observation_status=="complete"
  and .input_effective==1000 and .cache_read==200 and .input_uncached==800 and .output==50 and .reasoning_output==10 and .tokens_total==1050 and .num_turns==1
  and .context_last_turn==400 and .context_window==400000 and .cost_kind=="estimated" and (.estimated_cost_usd|type)=="number" and .estimated_cost_usd>0 and .cost_usd==null and .exit_code==0
  and .long_context_turns==0 and .long_context_undetermined_turns==0 and (.pricing_assumptions | any(startswith("long_context_tier=standard("))))' .agent-work/usage.jsonl >/dev/null \
  || fail "U1: 사용량 행 불일치(누적값을 그대로 썼거나 중복 합산): $(cat .agent-work/usage.jsonl)"
[ "$(jq -s '.[0].estimated_cost_usd == .[1].estimated_cost_usd' .agent-work/usage.jsonl)" = true ] || fail "U1: 재개 호출의 비용이 누적값으로 계산됨"
jq -s -e '(.[0].pricing_assumptions | any(test("baseline=new_thread"))) and (.[1].pricing_assumptions | any(test("baseline=previous_invocation_record")))' .agent-work/usage.jsonl >/dev/null || fail "U1: 기준(provenance) 기록 없음"
jq -e '.usage.duplicates==2 and .usage.updates==2' "$(ls .agent-work/codex-app-server/u1/*.json | head -1)" >/dev/null || fail "U1: 중복 이벤트가 집계되지 않음"
pass "U1: 호출당 1행, 누적값이 아니라 증분(재개 호출도 같은 값), 중복 이벤트는 합산하지 않음, context_last_turn·창 크기 기록"

# ===== U2: 이벤트 없음·필드 손상·기준 없음 → unknown(null) — 0 으로 적지 않는다 =====
reset_case
FAKE_SCENARIO=no_usage ro_call u2 "$TMP/side/u2.json" >/dev/null 2>&1 || fail "U2: no_usage 호출 실패"
jq -e '.usage_observation_status=="unavailable" and .usage_error=="USAGE_EVENTS_MISSING" and .input_effective==null and .output==null and .estimated_cost_usd==null and .cost_kind=="unknown" and (.raw_log|length)>0' .agent-work/usage.jsonl >/dev/null \
  || fail "U2: 이벤트 없는 호출이 unknown 행이 아님: $(cat .agent-work/usage.jsonl)"
reset_case
FAKE_SCENARIO=usage_bad ro_call u2 "$TMP/side/u2.json" >/dev/null 2>&1 || fail "U2: usage_bad 호출 실패"
jq -e '.usage_observation_status=="partial" and .usage_error=="USAGE_FIELDS_INCOMPLETE" and .input_effective==null and .estimated_cost_usd==null' .agent-work/usage.jsonl >/dev/null || fail "U2: 손상된 사용량이 unknown 이 아님: $(cat .agent-work/usage.jsonl)"
# 컨텍스트 측정은 '마지막으로 관측한' 이벤트에서만 읽는다: 첫 이벤트(입력 600)는 정상이고 마지막 이벤트가 불완전할 때 앞선 600 이 남으면 안 된다.
reset_case
FAKE_SCENARIO=usage_last_bad ro_call u2 "$TMP/side/u2.json" >/dev/null 2>&1 || fail "U2: usage_last_bad 호출 실패"
jq -e '.usage_observation_status=="partial" and .usage_error=="USAGE_FIELDS_INCOMPLETE" and .input_effective==null and .estimated_cost_usd==null and .context_last_turn==400 and .context_window==400000' .agent-work/usage.jsonl >/dev/null \
  || fail "U2: 마지막 이벤트의 유효한 입력값(400)이 컨텍스트로 남지 않았거나 앞선 이벤트 값(600)이 남았다: $(jq -c '{usage_error,context_last_turn,context_window}' .agent-work/usage.jsonl)"
reset_case
FAKE_SCENARIO=usage_last_no_input ro_call u2 "$TMP/side/u2.json" >/dev/null 2>&1 || fail "U2: usage_last_no_input 호출 실패"
jq -e '.usage_observation_status=="partial" and .usage_error=="USAGE_FIELDS_INCOMPLETE" and .context_last_turn==null and .context_window==null and .input_effective==null' .agent-work/usage.jsonl >/dev/null \
  || fail "U2: 마지막 이벤트에 입력값이 없는데 앞선 이벤트의 컨텍스트 값이 남았다: $(jq -c '{usage_error,context_last_turn,context_window}' .agent-work/usage.jsonl)"
reset_case
FAKE_SCENARIO=no_usage ro_call u2 "$TMP/side/u2a.json" >/dev/null 2>&1 && accept REVIEWER u2 || fail "U2: 준비 실패"
ro_call u2 "$TMP/side/u2b.json" >/dev/null 2>&1 || fail "U2: 재개 호출 실패"
jq -s -e '.[1].usage_error=="USAGE_BASELINE_UNAVAILABLE" and .[1].input_effective==null and .[1].estimated_cost_usd==null and .[1].context_last_turn==400' .agent-work/usage.jsonl >/dev/null \
  || fail "U2: 기준 없는 재개 호출이 누적값을 증분으로 썼다: $(tail -1 .agent-work/usage.jsonl)"
# 서버가 누적값을 프로세스마다 다시 세는 경우(재개 호출의 '마지막 − 기준' 이 양수여도 틀린 값) → 첫 이벤트가 기준을 증명하지 못하므로 unknown
reset_case
ro_call u3 "$TMP/side/u3a.json" >/dev/null 2>&1 && accept REVIEWER u3 || fail "U2: usage_reset 준비 실패"
FAKE_SCENARIO=usage_reset ro_call u3 "$TMP/side/u3b.json" >/dev/null 2>&1 || fail "U2: usage_reset 재개 호출 실패"
jq -s -e '.[0].input_effective==1000 and .[1].usage_error=="USAGE_BASELINE_MISMATCH" and .[1].input_effective==null and .[1].estimated_cost_usd==null and .[1].cost_kind=="unknown"' .agent-work/usage.jsonl >/dev/null \
  || fail "U2: 기준을 증명하지 못한 재개 사용량이 값으로 기록됨: $(tail -1 .agent-work/usage.jsonl)"
reset_case
FAKE_SCENARIO=no_usage ro_call u2 "$TMP/side/u2a.json" >/dev/null 2>&1 && accept REVIEWER u2 || fail "U2: 요약 준비 실패"
ro_call u2 "$TMP/side/u2b.json" >/dev/null 2>&1 || fail "U2: 요약용 재개 호출 실패"
printf '{"schema_version":4,"invocation_id":"legacy-1","label":"l","role":"VALIDATOR","cli":"codex","model":"gpt-6-astra","cost_usd":null,"estimated_cost_usd":0.5,"usage_observation_status":"complete","source":"codex-events","num_turns":1,"cache_read":0,"output":1}\n' >> .agent-work/usage.jsonl
( source "$LOADER"; usage_summary ) > "$TMP/u2-summary.json" || fail "U2: usage_summary 실패"
jq -e '.invocations==3 and .by_source["codex-app-server"].invocations==2 and .by_source["codex-events"].invocations==1 and .by_cli.codex.invocations==3
  and .estimated_cost_usd==0.5 and .cost_unknown_invocations==2 and .usage_unobserved_invocations==2
  and .num_turns==null and .num_turns_by_backend.codex_app_server.num_turns==null and .num_turns_by_backend.codex_app_server.num_turns_unobserved_invocations==2
  and .num_turns_by_backend.codex_exec.num_turns==1 and (.num_turns_by_backend.codex_app_server.meaning | test("turn/start"))' "$TMP/u2-summary.json" >/dev/null || fail "U2: 두 backend 합산 요약 불일치: $(jq -c '{invocations,estimated_cost_usd,cost_unknown_invocations,usage_unobserved_invocations,by_source:(.by_source|map_values(.invocations))}' "$TMP/u2-summary.json")"
pass "U2: 이벤트 없음·필드 손상·기준 없음 → 토큰·비용 null(unknown), 컨텍스트는 마지막 관측 이벤트에서만(앞선 값 잔존 없음), usage_summary 가 exec 행과 App Server 행을 함께 집계"

# ===== U3: 재개 직후 서버가 직전 turn 의 사용량 이벤트를 그 turn 의 id 로 다시 보낸다(실제 서버 관측) — 이번 호출의 사용량·컨텍스트에 섞이지 않는다 =====
# 1회차는 사용량을 3배로 낸다(누적 3000, 마지막 요청 입력 1200) → 재전송 이벤트의 값(1200)이 2회차의 값(400)과 달라 섞였는지가 드러난다.
u3_resume() { # 시나리오(2회차에만) 기대-재전송-수 → 2회차 usage 행을 $TMP/u3-row.json 에 남긴다
  reset_case
  FAKE_USAGE_SCALE=3 ro_call u3r "$TMP/side/u3r-a.json" >/dev/null 2>&1 && accept REVIEWER u3r || fail "U3($1): 준비 실패"
  FAKE_SCENARIO="$1" ro_call u3r "$TMP/side/u3r-b.json" > "$TMP/u3.log" 2>&1 || { cat "$TMP/u3.log"; fail "U3($1): 재개 호출 실패"; }
  [ "$(jq -c 'select(.method=="thread/tokenUsage/updated" and .params.turnId=="turn-1")' "$TMP/side/u3r-b.json.appserver.jsonl" | grep -c .)" -eq "$2" ] \
    || fail "U3($1): 사례 전제 불일치 — 재개 호출이 받은 직전 turn 의 사용량 이벤트가 $2 개가 아님"
  jq -s -e '.[0].input_effective==3000 and .[0].context_last_turn==1200' .agent-work/usage.jsonl >/dev/null || fail "U3($1): 1회차 행 불일치: $(head -1 .agent-work/usage.jsonl)"
  [ "$(grep -c . .agent-work/usage.jsonl)" -eq 2 ] || fail "U3($1): usage 행이 호출당 1개가 아님"
  tail -1 .agent-work/usage.jsonl > "$TMP/u3-row.json"
}
u3_expect_current() { # 사례이름 — 2회차 행이 이번 turn 의 증분·컨텍스트만 담는다
  jq -e '.usage_observation_status=="complete" and .usage_error==null and .input_effective==1000 and .cache_read==200 and .input_uncached==800 and .output==50 and .tokens_total==1050
    and .context_last_turn==400 and .context_window==400000 and .cost_kind=="estimated" and (.pricing_assumptions | any(test("baseline=previous_invocation_record")))' "$TMP/u3-row.json" >/dev/null \
    || fail "U3($1): 재전송된 직전 turn 의 사용량이 이번 호출에 섞였다: $(jq -c '{usage_observation_status,usage_error,input_effective,cache_read,output,context_last_turn,estimated_cost_usd}' "$TMP/u3-row.json")"
}
u3_resume "" 1; u3_expect_current "재전송 1회"
u3_cost="$(jq -r '.estimated_cost_usd' "$TMP/u3-row.json")"
jq -e '.foreign_events>=1 and .usage.updates==2 and .usage.final_total.inputTokens==4000 and .usage.baseline_total.inputTokens==3000' "$(rec u3r)" >/dev/null \
  || fail "U3: 호출 기록의 사용량 집계 불일치(재전송 이벤트가 이번 turn 의 이벤트로 세어졌다): $(jq -c '{foreign_events,usage}' "$(rec u3r)")"
for sc in "no_resume_replay:0" "resume_replay_dup:2" "resume_replay_early:2" "resume_replay_late:2" "resume_replay_dup,resume_replay_early,resume_replay_late:4"; do
  u3_resume "${sc%%:*}" "${sc#*:}"; u3_expect_current "${sc%%:*}"
  [ "$(jq -r '.estimated_cost_usd' "$TMP/u3-row.json")" = "$u3_cost" ] || fail "U3(${sc%%:*}): 재전송 여부·횟수에 따라 이번 turn 의 비용이 달라졌다($(jq -r '.estimated_cost_usd' "$TMP/u3-row.json") ≠ $u3_cost)"
done
# 이번 turn 이 사용량 이벤트를 내지 않으면: 재전송된 과거 이벤트를 이번 호출의 관측값(토큰·비용·컨텍스트)으로 올리지 않는다
for sc in "no_usage:1" "no_usage,resume_replay_dup,resume_replay_early,resume_replay_late:4"; do
  u3_resume "${sc%%:*}" "${sc#*:}"
  jq -e '.usage_observation_status=="unavailable" and .usage_error=="USAGE_EVENTS_MISSING" and .input_effective==null and .cache_read==null and .output==null and .tokens_total==null
    and .estimated_cost_usd==null and .cost_kind=="unknown" and .context_last_turn==null and .context_window==null' "$TMP/u3-row.json" >/dev/null \
    || fail "U3(${sc%%:*}): 새 이벤트가 없는데 재전송된 과거 사용량이 이번 호출의 관측값이 됐다: $(jq -c '{usage_observation_status,usage_error,input_effective,context_last_turn,context_window,estimated_cost_usd}' "$TMP/u3-row.json")"
done
pass "U3: 재개 직후 직전 turn 의 사용량 재전송(0·1·2회, 재개 응답과 같은 묶음·turn id 확정 전·turn 시작 뒤) — 이번 호출의 증분·비용·context_last_turn 불변, 새 이벤트가 없으면 과거 값을 올리지 않고 unknown"

# ===== 종합: 이 스모크 전체에서 codex exec 는 한 번도 불리지 않았다(각 사례가 초기화하므로 사례별로 이미 확인) =====
rm -rf "$TMP"
echo "[SMOKE DONE] Codex App Server backend 스모크 통과"
