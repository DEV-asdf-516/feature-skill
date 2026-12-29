#!/usr/bin/env bash
# =============================================================
# 스모크: 조기 압축 설정 조회(scripts/compact-policy.sh)와 압축 복구(scripts/feature-recovery.sh · .claude/hooks/compact_recovery.sh · scripts/hooks/precompact.sh)
# 모델·Claude Code·네트워크 호출 없음 — 실제 feature-run.sh(native 워커 fixture, tests/native-worker-common.sh) + 훅 입력 fixture + 합성 전사.
# 파일 경로: tests/smoke-compaction-recovery.sh
# 사용법: bash tests/run-smokes.sh smoke-compaction-recovery
#
#   K1(C04). compact-policy status·plan — 환경 변수·프로젝트/로컬/사용자 settings·우선순위·버전 stub, 후보 99999·200·창 초과·200000·문자열 거부/수용 사유,
#            settings.local.json env 한 줄과 /autocompact 줄(전역·하위 에이전트 안내), 세션 전사의 모델, 설정 파일 바이트 불변·버전 외 명령 0회
#   K2(C05). 한 피처 PREPARED → dispatch 한 번 / RESULT_READY + 살아 있는 감시자(락 대기) → 재실행·재dispatch 없이 대기, 락이 풀리면 감시자 재개로 1회 소비
#            / 감시 기록 없는 RESULT_READY(manual) → 같은 러너 명령 1회, 그 재실행으로 1회 소비 / 기록된 lstart 가 다른 pid → 살아 있는 감시자 아님
#            / PREPARED·RESULT_READY 에 사용자 취소(STOPPED/CANCELLED·이번 세대 .cancel)·OWNER_SESSION_GONE·다른 세션 소유 → dispatch·재실행·대기 안내 없이 보고·확인(이전 세대 .cancel 은 무관)
#            공용 버전의 복구는 자기에게 결속된 피처만 싣고, 같은 상태에서 프로젝트 상대 경로 대신 그 버전의 물리 경로로 러너 명령을 낸다
#            두 피처에 결속된 세션 → 둘 다 나열 + 사용자 확인, 행동을 고르지 않음. 훅은 요청·pending·이어가기 기록을 바꾸지 않는다
#   K3(C06). NEED_USER 피처의 PreCompact·SessionStart(compact) 두 번 — 같은 출력·쓰기 없음·참조 절·decisions.jsonl 대조, 결속 없는 세션은 종전 일반 문구,
#            child(FEATURE_ROLE_CHILD=1)는 무출력, 압축 두 번이 세 요청 간격인 전사 → 분석기의 압축 2회·thrashing·압축 뒤 구간
# 실제 Claude Code 의 PreCompact·SessionStart 전달 시점과 압축 요약 반영은 이 fixture 로 증명하지 않는다(훅 입력·출력 계약까지만 본다).
# =============================================================
set -u
export TZ=UTC
unset FEATURE_NATIVE_DEFER_PRINT FEATURE_PROJECT_ROOT FEATURE_ROLE_CHILD WORK_DIR FEATURE_CONTINUATION_PARENT FEATURE_CONTINUATION_GENERATION ORCHESTRATOR_AUTO_COMPACT_WINDOW
unset CLAUDE_CODE_AUTO_COMPACT_WINDOW CLAUDE_AUTOCOMPACT_PCT_OVERRIDE DISABLE_AUTO_COMPACT DISABLE_COMPACT
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/native-worker-common.sh" || exit 1
source "$PROJECT_SRC/tests/runtime-fixture.sh"; source "$PROJECT_SRC/tests/shared-layout-fixture.sh"
export FEATURE_CONTINUATION_POLL_SEC=0.2
export CLAUDE_CONFIG_DIR="$TMP/claude-config"; mkdir -p "$CLAUDE_CONFIG_DIR/projects"
HOLDER=""
cleanup_all() {
  [ -z "$HOLDER" ] || kill "$HOLDER" 2>/dev/null
  # 감시자가 끝난 뒤 같은 pid 를 받은 다른 프로세스를 끝내지 않는다
  [ -z "${SUP_PID:-}" ] || [ -z "${SUP_LSTART:-}" ] || [ "$(ps -o lstart= -p "$SUP_PID" 2>/dev/null | sed 's/^ *//; s/ *$//')" != "$SUP_LSTART" ] || kill "$SUP_PID" 2>/dev/null
  return 0
}
trap 'cleanup_all; shared_layout_remove "$TMP"' EXIT
SCRIPTS="$TMP/repo/.claude/skills/feature/scripts"
cp "$PROJECT_SRC/.claude/hooks/compact_recovery.sh" "$TMP/repo/.claude/hooks/" || fail "압축 복구 훅 복사 실패"
COMPACT_HOOK="$TMP/repo/.claude/hooks/compact_recovery.sh"
PRECOMPACT_HOOK="$SCRIPTS/hooks/precompact.sh"
[ -x "$PRECOMPACT_HOOK" ] || fail "precompact.sh 가 실행 파일이 아님(settings.json 이 command 로 직접 실행한다)"
git branch -m feature/smoke-native-worker || fail "fixture 브랜치 이름 변경 실패"

compact_hook() { # session_id [env...]
  local sid="$1"; shift
  jq -nc --arg s "$sid" '{session_id: $s, hook_event_name: "SessionStart", source: "compact"}' | env "$@" CLAUDE_PROJECT_DIR="$TMP/repo" bash "$COMPACT_HOOK"
}
precompact_hook() { # session_id [env...]
  local sid="$1"; shift
  jq -nc --arg s "$sid" '{session_id: $s, hook_event_name: "PreCompact", trigger: "auto", custom_instructions: ""}' | env "$@" CLAUDE_PROJECT_DIR="$TMP/repo" "$PRECOMPACT_HOOK"
}
project() { CLAUDE_PROJECT_DIR="$TMP/repo" bash "$SCRIPTS/feature-recovery.sh" project "$1"; }
snap() { # dir... → 파일 목록·해시(이어가기 기록은 감시자 heartbeat 를 뺀 값)
  local d f
  for d in "$@"; do
    find "$d" -type f ! -path '*/continuation/*' 2>/dev/null | LC_ALL=C sort | while IFS= read -r f; do printf '%s %s\n' "$(shasum -a 256 < "$f" | cut -c1-64)" "$f"; done
    for f in "$d"/native-agent/continuation/*.json; do
      [ -f "$f" ] && printf '%s %s\n' "$(jq -cS 'del(.supervisor.heartbeat_at, .supervisor.heartbeat_epoch, .observed)' "$f")" "$f"
    done
  done
}
rec_of() { printf '%s' "$ND/continuation/$1.json"; }
wait_rec() { # rid jq-condition name [timeout-sec]
  local i=0 lim=$(( ${4:-30} * 10 ))
  until jq -e "$2" "$(rec_of "$1")" >/dev/null 2>&1; do
    i=$((i + 1)); [ "$i" -lt "$lim" ] || fail "$3: 감시 기록이 ${4:-30}s 안에 '$2' 가 되지 않음: $(jq -c '{phase, observed, outcome}' "$(rec_of "$1")" 2>&1) — $(tail -5 "$ND/continuation/$1.supervisor.log" 2>/dev/null)"
    sleep 0.1
  done
}

# ================= K1(C04). compact-policy status·plan =================
CP="$TMP/cp"; mkdir -p "$CP/proj/.claude" "$CP/home/.claude/projects/p" "$CP/bin"
printf '%s\n' '#!/usr/bin/env bash' "echo \"claude \$*\" >> \"$CP/stub.log\"" 'echo "9.9.9 (Claude Code)"' > "$CP/bin/claude"; chmod +x "$CP/bin/claude"
jq -n '{autoCompactEnabled: true, hooks: {}}' > "$CP/proj/.claude/settings.json"
jq -n '{env: {CLAUDE_CODE_AUTO_COMPACT_WINDOW: "200000"}}' > "$CP/proj/.claude/settings.local.json"
jq -n '{autoCompactWindow: 300000, env: {CLAUDE_AUTOCOMPACT_PCT_OVERRIDE: "70"}}' > "$CP/home/.claude/settings.json"
jq -nc '{type: "assistant", isSidechain: false, timestamp: "2026-01-01T00:00:01Z", message: {id: "m1", model: "claude-sonnet-5-5", content: [], usage: {input_tokens: 1, cache_read_input_tokens: 0, cache_creation_input_tokens: 0, output_tokens: 1}}}' > "$CP/home/.claude/projects/p/sess-cp.jsonl"
settings_snap() { shasum -a 256 "$CP/proj/.claude/settings.json" "$CP/proj/.claude/settings.local.json" "$CP/home/.claude/settings.json" "$CFG"; }
before="$(settings_snap)"
policy() { env -u CLAUDE_CODE_SESSION_ID HOME="$CP/home" CLAUDE_CONFIG_DIR="$CP/home/.claude" CLAUDE_BIN="$CP/bin/claude" CLAUDE_PROJECT_DIR="$CP/proj" "$@"; }
st="$(policy CLAUDE_CODE_AUTO_COMPACT_WINDOW=150000 WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=360000 bash "$SCRIPTS/compact-policy.sh" status)" || fail "K1: status 실패: $st"
grep -qF 'WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=360000' <<< "$st" || fail "K1: 워커 상한 환경 값 누락"
for want in "claude 버전: 9.9.9 (Claude Code)" "CLAUDE_CODE_AUTO_COMPACT_WINDOW=150000" "실행 중인 Claude Code 세션의 값이라는 증거가 아니다" "DISABLE_AUTO_COMPACT: 미설정" \
  "project $CP/proj/.claude/settings.json: autoCompactWindow=미설정 autoCompactEnabled=true" "local $CP/proj/.claude/settings.local.json: autoCompactWindow=미설정 autoCompactEnabled=미설정 env.CLAUDE_CODE_AUTO_COMPACT_WINDOW=200000" \
  "user $CP/home/.claude/settings.json: autoCompactWindow=300000 autoCompactEnabled=미설정 env.CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=70" \
  "CLAUDE_CODE_AUTO_COMPACT_WINDOW 환경 변수 > /autocompact(세션) > --autocompact(실행 인자) > autoCompactWindow(설정)" "하위 에이전트에도 적용된다"; do
  grep -qF -- "$want" <<< "$st" || fail "K1: status 에 '$want' 가 없음: $st"
done
plan_rc=0; pl="$(policy bash "$SCRIPTS/compact-policy.sh" plan 99999 --model claude-opus-5-5)" || plan_rc=$?
[ "$plan_rc" = 1 ] && grep -qF -- "- 99999: 거부 — 100000 미만이다" <<< "$pl" || fail "K1: 99999 가 사유와 함께 거부되지 않음(rc $plan_rc): $pl"
plan_rc=0; pl="$(policy bash "$SCRIPTS/compact-policy.sh" plan 200 --model claude-opus-5-5)" || plan_rc=$?
[ "$plan_rc" = 1 ] && grep -qF -- "- 200: 거부 — 100000 미만이다" <<< "$pl" || fail "K1: 200 이 거부되지 않음: $pl"
plan_rc=0; pl="$(policy bash "$SCRIPTS/compact-policy.sh" plan 2000000 --model claude-opus-5-5)" || plan_rc=$?
[ "$plan_rc" = 1 ] && grep -qF -- "- 2000000: 거부 — 모델 claude-opus-5-5 의 컨텍스트 창(1000000)보다 크다" <<< "$pl" || fail "K1: 창 초과 후보가 거부되지 않음: $pl"
plan_rc=0; pl="$(policy bash "$SCRIPTS/compact-policy.sh" plan 15e4 --model claude-opus-5-5)" || plan_rc=$?
[ "$plan_rc" = 1 ] && grep -qF -- "- 15e4: 거부 — 정수 토큰 수가 아니다" <<< "$pl" || fail "K1: 정수가 아닌 후보가 거부되지 않음: $pl"
pl="$(policy bash "$SCRIPTS/compact-policy.sh" plan 200000 --model claude-opus-5-5)" || fail "K1: 200000 이 거부됨: $pl"
grep -qF 'CLAUDE_CODE_AUTO_COMPACT_WINDOW=200000 claude' <<< "$pl" || fail "K1: 단일 세션용 적용 경로 누락"
for want in "- 200000: 수용 — 모델 claude-opus-5-5 창 1000000 이하" "$CP/proj/.claude/settings.local.json 의 env 블록 {\"env\": {\"CLAUDE_CODE_AUTO_COMPACT_WINDOW\": \"200000\"}}" \
  "/autocompact 200000 — 사용자 모델별 설정에 저장된다(전역 변경" "하위 에이전트에도 적용된다(부모 전용 아님)" "토큰 상한이 아니다" "/autocompact 로 확인한다"; do
  grep -qF -- "$want" <<< "$pl" || fail "K1: plan 200000 에 '$want' 가 없음: $pl"
done
pl="$(policy bash "$SCRIPTS/compact-policy.sh" plan 200000 --model claude-x-unknown)" && grep -qF "상한 미확인(모델 claude-x-unknown의 창 크기를 모른다)" <<< "$pl" \
  || fail "K1: 창을 모르는 모델의 상한이 미확인으로 표시되지 않음: $pl"
plan_rc=0; pl="$(policy CLAUDE_CODE_SESSION_ID=sess-cp bash "$SCRIPTS/compact-policy.sh" plan 2000000)" || plan_rc=$?
[ "$plan_rc" = 1 ] && grep -qF "모델: claude-sonnet-5-5" <<< "$pl" || fail "K1: --model 없이 세션 전사의 모델을 쓰지 않음: $pl"
pl="$(policy bash "$SCRIPTS/compact-policy.sh" plan --model claude-opus-5-5)" || fail "K1: 기본 후보 목록 검사 실패: $pl"
[ "$(grep -c '^- .*: 수용' <<< "$pl")" = 5 ] && grep -qF -- "- default: 수용 — 설정 없음(현행 기본 동작)" <<< "$pl" || fail "K1: 기본 후보(default·100K·150K·200K·300K)가 모두 검사되지 않음: $pl"
pl="$(policy ORCHESTRATOR_AUTO_COMPACT_WINDOW=150000 bash "$SCRIPTS/compact-policy.sh" plan --model claude-opus-5-5)" || fail "K1: 설정 후보 검사 실패: $pl"
[ "$(grep -c '^- ' <<< "$pl")" = 1 ] && grep -qF -- "- 150000: 수용" <<< "$pl" || fail "K1: 설정된 후보(ORCHESTRATOR_AUTO_COMPACT_WINDOW)만 검사하지 않음: $pl"
[ "$before" = "$(settings_snap)" ] || fail "K1: settings 파일·config.sh 가 바뀜"
[ "$(sort -u "$CP/stub.log")" = "claude --version" ] || fail "K1: 버전 확인 외의 claude 명령이 실행됨: $(cat "$CP/stub.log")"
[ ! -s "$CLI_LOG" ] || fail "K1: 모델 CLI 가 불림: $(cat "$CLI_LOG")"
pass "K1(C04). compact-policy — 출처·우선순위·후보 거부 사유·공식 적용 줄·전역/하위 에이전트 안내, 세션 전사 모델, 설정 불변·버전 외 명령 0회"

# ================= K2(C05). 한 피처 — PREPARED / 살아 있는 감시자 / 감시 기록 없음 / lstart 불일치 =================
WD="$TMP/repo/.agent-work"; REPO_P="$(cd "$TMP/repo" && pwd -P)"   # git worktree list 는 물리 경로를 낸다
run; [ "$RC" = 42 ] && [ "$(req_get '.state')" = PREPARED ] || fail "K2: 첫 실행이 PREPARED 요청으로 exit 42 가 아님 (rc $RC, $(status)/$(reason))"
grep -q '"session_id":"sess-main"' "$WD/parent-sessions.jsonl" || fail "K2: 러너가 부모 세션 결속 기록을 남기지 않음"
rid1="$(req_get '.request_id')"
s0="$(snap "$WD")"
o1="$(compact_hook sess-main)"; o2="$(compact_hook sess-main)"
[ -n "$o1" ] && [ "$o1" = "$o2" ] || fail "K2: PREPARED 복구 출력이 비었거나 반복마다 다름"
grep -qF "이 세션에 결속된 진행 중 피처" <<< "$o1" && grep -qF -- "- feature smoke-native-worker · worktree $REPO_P" <<< "$o1" \
  && grep -qF "  다음 허용 행동: pending 요청 $rid1(PREPARED)의 dispatch 를 한 번 보낸다" <<< "$o1" \
  && grep -qF "FEATURE-NATIVE-DISPATCH $(req_file)" <<< "$o1" && grep -qF "$REPO_P/.agent-work/decisions.jsonl" <<< "$o1" \
  && grep -qF "  참조: [SKILL REFERENCE] NATIVE_AGENT_REQUIRED — 위에 출력된 dispatch 를 그대로 한 번 수행한다" <<< "$o1" || fail "K2: PREPARED 복구 문맥이 계약과 다름: $o1"
[ "$(project sess-main | jq -r '.[0].next_action.code')" = DISPATCH_ONCE ] || fail "K2: PREPARED 의 다음 행동이 DISPATCH_ONCE 가 아님"
[ "$s0" = "$(snap "$WD")" ] || fail "K2: 복구 훅이 .agent-work 를 바꿈(PREPARED)"

bash "$SCRIPTS/native-continuation.sh" start --dir "$ND" --request "$(req_file)" --launch-root "$TMP/repo" --runner "$TMP/repo/$RUN" > "$TMP/cont-start.log" 2>&1 \
  || fail "K2: 감시자 시작 실패: $(cat "$TMP/cont-start.log")"
wait_rec "$rid1" '.phase == "WAIT_NATIVE"' "K2/감시 시작"
SUP_PID="$(jq -r '.supervisor.pid' "$(rec_of "$rid1")")"; SUP_LSTART="$(jq -r '.supervisor.lstart // ""' "$(rec_of "$rid1")")"
mkdir "$WD/.runner.lock"; sleep 300 & HOLDER=$!; printf '%s\n' "$HOLDER" > "$WD/.runner.lock/pid"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "K2: unit01 dispatch 실패"
wait_rec "$rid1" '.phase == "RESUMING" and .observed.waiting == "runner_lock"' "K2/락 대기"
[ "$(req_get '.state')" = RESULT_READY ] || fail "K2: 락 대기 중 요청이 RESULT_READY 가 아님: $(req_get '.state')"
s1="$(snap "$WD")"
o1="$(compact_hook sess-main)"; o2="$(compact_hook sess-main)"; p1="$(project sess-main)"
[ "$o1" = "$o2" ] || fail "K2: 감시자 대기 중 복구 출력이 반복마다 다름"
[ "$(jq -r '.[0].next_action.code' <<< "$p1")" = WAIT_SUPERVISOR ] && [ "$(jq -r '.[0].continuation.supervisor_live' <<< "$p1")" = true ] \
  && grep -qF "자동 재개 감시자(phase RESUMING)가 살아 있다 — 러너를 다시 실행하지도 다시 dispatch 하지도 않고" <<< "$o1" \
  && ! grep -q "FEATURE-NATIVE-DISPATCH\|러너가 결과를 소비" <<< "$o1" || fail "K2: 살아 있는 감시자가 있는데 대기가 아님: $o1"
[ "$s1" = "$(snap "$WD")" ] || fail "K2: 복구 훅이 요청·pending·이어가기 기록을 바꿈(감시자 대기)"
kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null; HOLDER=""
wait_rec "$rid1" '.phase == "TERMINAL" or .phase == "STOPPED"' "K2/락 해제 뒤 재개" 90
jq -e '.outcome.code == "NEXT_NATIVE" and .resume.attempt == 1' "$(rec_of "$rid1")" >/dev/null || fail "K2: 감시자가 한 번 재개하지 않음: $(jq -c '{outcome, resume}' "$(rec_of "$rid1")")"
[ "$(jq -r '.state' "$ND/requests/$rid1.json")" = CONSUMED ] && [ -f "$ND/consumed/$rid1.pending.json" ] && [ "$(grep -c '^test-01$' "$MOCK_LOG")" = 1 ] \
  || fail "K2: 감시자 재개로 unit01 결과가 정확히 한 번 소비되지 않음(state $(jq -r '.state' "$ND/requests/$rid1.json"), test-01 $(grep -c '^test-01$' "$MOCK_LOG")회)"

rid2="$(req_get '.request_id')"
[ "$rid2" != "$rid1" ] && [ "$(req_get '.state')" = PREPARED ] && [ ! -f "$(rec_of "$rid2")" ] || fail "K2: unit02 요청이 감시 기록 없는 PREPARED 가 아님"
SIM_SIDE='echo "worker 02" >> src/u02.txt' sim_agent "$DONE_JSON" || fail "K2: unit02 dispatch 실패"
s2="$(snap "$WD")"
o1="$(compact_hook sess-main)"; o2="$(compact_hook sess-main)"; p2="$(project sess-main)"
[ "$o1" = "$o2" ] && [ "$(jq -r '.[0].next_action.code' <<< "$p2")" = RERUN_ONCE_CONSUME ] && [ "$(jq -r '.[0].continuation' <<< "$p2")" = null ] \
  && grep -qF "결과가 준비됐고 살아 있는 감시자가 없다 — 다시 dispatch 하지 않고 같은 러너 명령을 한 번 실행해 러너가 결과를 소비하게 한다: cd $TMP/repo && bash .claude/skills/feature/scripts/feature-run.sh" <<< "$o1" \
  && ! grep -q "FEATURE-NATIVE-DISPATCH" <<< "$o1" || fail "K2: 감시 기록 없는 RESULT_READY 가 같은 명령 1회 재실행이 아님: $o1"
[ "$s2" = "$(snap "$WD")" ] || fail "K2: 복구 훅이 .agent-work 를 바꿈(manual RESULT_READY)"
VERSION="$(shared_layout_version "$TMP/store")" && VERSION="$(cd "$VERSION" && pwd -P)" || fail "K2: 공용 버전 조립 실패"
[ "$(CLAUDE_PROJECT_DIR="$TMP/repo" bash "$VERSION/scripts/feature-recovery.sh" project sess-main)" = "[]" ] && [ -z "$(CLAUDE_PROJECT_DIR="$TMP/repo" bash "$VERSION/scripts/feature-recovery.sh" compact sess-main)" ] \
  || fail "K2: 공용 버전의 복구가 자기에게 결속되지 않은 피처를 안내함"
jq -n --arg id "$(basename "$VERSION")" '{version: 1, runtime_id: $id, commit: ($id | split("-")[0]), manifest_sha256: "x", origin_root: "/x", created_at: "t"}' > "$WD/runtime.json"
s2b="$(snap "$WD")"
for sub in project compact; do
  grep -qF "cd $TMP/repo && bash $VERSION/scripts/feature-run.sh" <<< "$(CLAUDE_PROJECT_DIR="$TMP/repo" bash "$VERSION/scripts/feature-recovery.sh" "$sub" sess-main)" || fail "K2: 공용 버전의 복구($sub)가 자기 러너의 물리 경로를 주지 않음"
done
[ "$(CLAUDE_PROJECT_DIR="$TMP/repo" bash "$VERSION/scripts/feature-recovery.sh" project sess-main | jq -cS 'del(.. | .runner_command?, .text?)')" = "$(jq -cS 'del(.. | .runner_command?, .text?)' <<< "$p2")" ] \
  && [ "$s2b" = "$(snap "$WD")" ] || fail "K2: 공용 버전의 복구가 명령 밖의 값을 바꿨거나 무언가를 썼음"
mv "$WD/runtime.json" "$TMP/runtime.json.used"   # 이어지는 러너는 프로젝트 사본이다
run; [ "$RC" = 42 ] && [ "$(jq -r '.state' "$ND/requests/$rid2.json")" = CONSUMED ] && [ "$(grep -c '^test-02$' "$MOCK_LOG")" = 1 ] \
  || fail "K2: 재실행 한 번으로 unit02 결과가 소비되지 않음(rc $RC, state $(jq -r '.state' "$ND/requests/$rid2.json"))"

rid3="$(req_get '.request_id')"
SIM_SIDE='echo "worker 03" >> src/u03.txt' sim_agent "$DONE_JSON" || fail "K2: unit03 dispatch 실패"
mk_rec() { # lstart
  jq -n --arg rid "$rid3" --arg pid "$$" --arg ls "$1" --arg lr "$TMP/repo" --arg runner "$TMP/repo/$RUN" \
    '{version: 1, request_id: $rid, phase: "WAIT_NATIVE", generation: "g-fixture", launch_root: $lr, runner: $runner, argv: [],
      supervisor: {pid: ($pid | tonumber), lstart: $ls}, outcome: null}' > "$(rec_of "$rid3")"
}
mk_rec "Thu Jan  1 00:00:00 1970"
p3="$(project sess-main)"
[ "$(jq -r '.[0].next_action.code' <<< "$p3")" = RERUN_ONCE_CONSUME ] && [ "$(jq -r '.[0].continuation.supervisor_live' <<< "$p3")" = false ] \
  || fail "K2: 기록된 lstart 와 다른 pid 를 살아 있는 감시자로 봄: $(jq -c '.[0] | {next_action, continuation}' <<< "$p3")"
mk_rec "$(ps -o lstart= -p $$ | sed 's/^ *//; s/ *$//')"
[ "$(project sess-main | jq -r '.[0].next_action.code')" = WAIT_SUPERVISOR ] || fail "K2: pid·lstart 가 맞는 WAIT_NATIVE 기록을 살아 있는 감시자로 보지 않음"
# 멈춤 판정(사용자 취소·부모 세션 종료·다른 세션 소유)이 PREPARED dispatch·RESULT_READY 재실행·감시자 대기 안내보다 먼저다 — 재실행 안내도 내지 않는다
req3="$ND/requests/$rid3.json"; cp "$req3" "$TMP/req3.bak"
stop_rec() { jq --arg c "$1" '.phase = "STOPPED" | .outcome = {code: $c, detail: "fixture", at: "2026-01-01T00:00:00Z"}' "$(rec_of "$rid3")" > "$TMP/rec.tmp" && mv "$TMP/rec.tmp" "$(rec_of "$rid3")"; }
halt_check() { # 기대 code 기대 문구 사례
  local o p; o="$(compact_hook sess-main)"; p="$(project sess-main)"
  [ "$(jq -r '.[0].next_action.code' <<< "$p")" = "$1" ] && grep -qF "$2" <<< "$o" && ! grep -q "FEATURE-NATIVE-DISPATCH\|dispatch 를 한 번 보낸다\|러너가 결과를 소비\|감시자(phase [A-Z_]*)가 살아 있다" <<< "$o" \
    || fail "K2b($3): 멈춤 판정이 dispatch·재실행·대기 안내보다 먼저가 아님: $(jq -c '.[0].next_action' <<< "$p") / $o"
}
for st in PREPARED RESULT_READY; do
  jq --arg s "$st" '.state = $s' "$TMP/req3.bak" > "$req3"
  mk_rec "Thu Jan  1 00:00:00 1970"; stop_rec CANCELLED
  halt_check USER_CANCELLED "사용자가 요청 $rid3 의 자동 이어가기를 취소했다(request state $st)" "$st + STOPPED/CANCELLED"
  mk_rec "$(ps -o lstart= -p $$ | sed 's/^ *//; s/ *$//')"; printf 'g-fixture\n' > "$ND/continuation/$rid3.cancel"
  halt_check USER_CANCELLED "러너 재실행은 새 감시 세대를 열어 취소를 푼다" "$st + 살아 있는 감시자 + 이번 세대 .cancel"
  printf 'g-older\n' > "$ND/continuation/$rid3.cancel"
  want="$( [ "$st" = PREPARED ] && echo DISPATCH_ONCE || echo WAIT_SUPERVISOR)"
  [ "$(project sess-main | jq -r '.[0].next_action.code')" = "$want" ] || fail "K2b($st): 이전 세대의 .cancel 이 지금 세대를 멈춤(기대 $want)"
  rm -f "$ND/continuation/$rid3.cancel"
  mk_rec "Thu Jan  1 00:00:00 1970"; stop_rec OWNER_SESSION_GONE
  halt_check OWNER_SESSION_GONE "세션 종료는 진행 의사가 아니다" "$st + OWNER_SESSION_GONE"
  mk_rec "Thu Jan  1 00:00:00 1970"; jq --arg s "$st" '.state = $s | .owner_session_id = "sess-other"' "$TMP/req3.bak" > "$req3"
  halt_check OWNER_MISMATCH "다른 메인 세션(sess-other)의 것이다" "$st + 다른 세션 소유"
done
cp "$TMP/req3.bak" "$req3"
mk_rec "Thu Jan  1 00:00:00 1970"
[ "$(project sess-main | jq -r '.[0].next_action.code')" = RERUN_ONCE_CONSUME ] || fail "K2b: 멈춤 기록을 걷어낸 뒤 RESULT_READY 안내가 돌아오지 않음"
pass "K2(C05). 한 피처 — PREPARED dispatch 1회 / 살아 있는 감시자는 대기 후 감시자 재개로 1회 소비 / 기록 없는 RESULT_READY 는 같은 명령 1회로 1회 소비 / lstart 불일치는 감시자 아님 / 훅 쓰기 없음"

# ================= K3(C06). NEED_USER 피처·결속 없는 세션·child·압축 분석 =================
WTB="$TMP/repo-fb"; WDB="$WTB/.agent-work"
git worktree add -q -b feature/fb "$WTB" HEAD || fail "K3: 두 번째 피처 worktree 생성 실패"
WTB="$(cd "$WTB" && pwd -P)"; WDB="$WTB/.agent-work"
mkdir -p "$WDB"
printf '{"feature":"fb"}\n' > "$WDB/feature.json"
REF_LINE="[SKILL REFERENCE] NEED_USER(UNIT_UNDECIDED) — 다음 행동 전에 반드시 읽는다(전에 읽었어도 디스크에서 다시): $TMP/repo/.claude/skills/feature/references/exit-states-resume.md:L10-L40 (### \`UNIT_UNDECIDED\`; Read offset=10 limit=31) || [CONTRACT PLAN] $WDB/contract-plan.json — 계약 단계 IMPL · 파일 삭제는 모든 역할에 금지"
jq -n '{version: 1, stage: "worker", status: "NEED_USER", reason: "UNIT_UNDECIDED", detail: "SECRET-QUESTION 어느 쪽으로 할까? 선택지: A / B", updated_at: "2026-01-01 00:00:00", history: []}' > "$WDB/run-state.json"
jq -n --arg ref "$REF_LINE" --arg wt "$WTB" '{version: 1, exit_code: 2, status: "NEED_USER", reason: "UNIT_UNDECIDED", detail: "SECRET-QUESTION", worktree: $wt, live_log: null, skill_reference: [$ref], dispatch: null, dispatch_warning: false}' > "$WDB/last-result.json"
jq -nc '{session_id: "sess-nu", claude_pid: null, kind: "run", continuation_parent_request_id: null, started_at: "2026-01-01T00:00:00Z"}' > "$WDB/parent-sessions.jsonl"
printf '# fb conventions\n' > "$WTB/conventions.md"
: > "$WDB/decisions.jsonl"
s3="$(snap "$WD" "$WDB")"
c1="$(compact_hook sess-nu)"; c2="$(compact_hook sess-nu)"; q1="$(precompact_hook sess-nu)"; q2="$(precompact_hook sess-nu)"
[ -n "$c1" ] && [ "$c1" = "$c2" ] && [ -n "$q1" ] && [ "$q1" = "$q2" ] || fail "K3: NEED_USER 피처의 복구·요약 지침이 비었거나 반복마다 다름"
grep -qF -- "- feature fb · worktree $WTB · branch feature/fb" <<< "$c1" && grep -qF "run-state: NEED_USER(UNIT_UNDECIDED) · stage worker" <<< "$c1" \
  && grep -qF "사용자 답 대기: 예" <<< "$c1" && grep -qF "  참조: $REF_LINE" <<< "$c1" && grep -qF "[CONTRACT PLAN] $WDB/contract-plan.json" <<< "$c1" && grep -qF "exit-states-resume.md:L10-L40" <<< "$c1" \
  && grep -qF "사용자 결정 원장: $WDB/decisions.jsonl · conventions: $WTB/conventions.md" <<< "$c1" && grep -qF "decisions.jsonl(사용자 결정 원장)과 대조한다" <<< "$c1" \
  && grep -qF "압축 요약·압축 전 서술은 사용자 승인이 아니다" <<< "$c1" && grep -qF "$WDB/run-state.json 의 detail(러너 질문·선택지)을 그대로 사용자에게 전달" <<< "$c1" \
  && ! grep -q "SECRET-QUESTION" <<< "$c1" || fail "K3: NEED_USER 복구 문맥이 계약과 다름: $c1"
grep -qF -- "- feature=fb worktree=$WTB status=NEED_USER reason=UNIT_UNDECIDED pending_request=- request_state=- continuation_phase=- user_question_open=yes" <<< "$q1" \
  && grep -qF "사용자 승인이 아니다" <<< "$q1" && [ "${#q1}" -lt 10000 ] && ! grep -q '"decision"' <<< "$q1" || fail "K3: PreCompact 요약 지침이 계약과 다름: $q1"
u1="$(compact_hook sess-none)"
grep -qF "[FEATURE SKILL — 컨텍스트 압축 직후 복구]" <<< "$u1" && grep -qF "feature 스킬 작업을 이어 가는 중이면 다음 행동 전에:" <<< "$u1" \
  && grep -qF "   - $WTB/conventions.md" <<< "$u1" && ! grep -q "결속된 진행 중 피처" <<< "$u1" || fail "K3: 결속 없는 세션이 종전 일반 문구를 받지 않음: $u1"
if git -C "$PROJECT_SRC" show HEAD:.claude/hooks/compact_recovery.sh > "$TMP/compact_recovery.base.sh" 2>/dev/null; then
  [ "$u1" = "$(jq -nc '{session_id: "sess-none", source: "compact"}' | CLAUDE_PROJECT_DIR="$TMP/repo" bash "$TMP/compact_recovery.base.sh")" ] \
    || fail "K3: 결속 없는 세션의 출력이 종전 훅 출력과 다름"
fi
[ -z "$(precompact_hook sess-none)" ] || fail "K3: 결속 없는 세션에 PreCompact 지침을 냄"
[ -z "$(compact_hook sess-nu FEATURE_ROLE_CHILD=1)" ] && [ -z "$(precompact_hook sess-nu FEATURE_ROLE_CHILD=1)" ] || fail "K3: child(FEATURE_ROLE_CHILD=1)에 복구·요약 지침을 냄"
[ "$s3" = "$(snap "$WD" "$WDB")" ] || fail "K3: 복구·요약 훅이 기록을 바꿈"

# 두 피처에 결속된 세션(C05): 둘 다 나열하고 사용자 확인 — 어느 피처의 행동도 고르지 않는다
jq -nc '{session_id: "sess-main", claude_pid: null, kind: "run", continuation_parent_request_id: null, started_at: "2026-01-01T00:01:00Z"}' >> "$WDB/parent-sessions.jsonl"
s4="$(snap "$WD" "$WDB")"
m1="$(compact_hook sess-main)"; m2="$(compact_hook sess-main)"
[ "$m1" = "$m2" ] && [ "$(project sess-main | jq 'length')" = 2 ] || fail "K3: 두 피처 결속 세션의 projection 이 둘이 아니거나 반복마다 다름"
grep -qF "이 세션에 결속된 진행 중 피처가 2개다 — 어느 피처를 이어 갈지 사용자에게 확인하기 전에는 어떤 피처의 행동도 하지 않는다" <<< "$m1" \
  && grep -qF -- "- feature smoke-native-worker · worktree $REPO_P" <<< "$m1" && grep -qF -- "- feature fb · worktree $WTB" <<< "$m1" \
  && ! grep -q "^  다음 허용 행동:" <<< "$m1" && [ "$(grep -c '다음 허용 행동(사용자가 이 피처로 확정한 뒤에만)' <<< "$m1")" = 2 ] \
  && ! grep -q "FEATURE-NATIVE-DISPATCH" <<< "$m1" || fail "K3: 두 피처 결속 세션이 사용자 확인 없이 행동을 고름: $m1"
[ "$s4" = "$(snap "$WD" "$WDB")" ] || fail "K3: 두 피처 복구 훅이 기록을 바꿈"

# A verified exception action survives compaction. Its question text stays on disk.
jq --arg binding "$(source "$SCRIPTS/lib/handoff/binding.sh"; runner_action_binding "$WDB")" \
  '.next_action={version:1,binding:$binding,code:"ANSWER_ONCE",when:"after_user_answer",text:"fill the input",command:"bash runner --apply-decision input",questions:[{question:"SECRET-QUESTION"}]}' \
  "$WDB/run-state.json" > "$WDB/new-state" && mv "$WDB/new-state" "$WDB/run-state.json"
jq --slurpfile s "$WDB/run-state.json" '.session_id="sess-nu" | .detail=$s[0].detail | .next_action=$s[0].next_action' \
  "$WDB/last-result.json" > "$WDB/new-result" && mv "$WDB/new-result" "$WDB/last-result.json"
single="$(compact_hook sess-nu)"
grep -qF '[COMMAND after_user_answer] bash runner --apply-decision input' <<< "$single" &&
  ! grep -q 'SECRET-QUESTION' <<< "$single" &&
  ! grep -q -- '--apply-decision' <<< "$(compact_hook sess-main)" || fail "K3: cross-session or incomplete action projection"
jq '.reason="NATIVE_CONTINUATION_UNAVAILABLE" | .next_action.when="stop"' "$WDB/run-state.json" > "$WDB/new-state" && mv "$WDB/new-state" "$WDB/run-state.json"
mkdir -p "$WDB/native-agent/requests"
file="$WDB/native-agent/requests/held.json"
jq -nc --arg f "$file" '{request_path:$f,request_id:"held",owner_session_id:"sess-nu",state:"PREPARED"}' > "$file"
cp "$file" "$WDB/native-agent/pending.json"
project sess-nu | jq -e '.[0].next_action.code=="REPORT_AND_STOP"' >/dev/null || fail "K3: stale handoff overrode a stopped PREPARED request"

# 압축 분석(C06): 압축 두 번이 세 요청 간격 → 압축 2회·thrashing 1·압축 뒤 구간 2개
T="$TMP/compact-thrash.jsonl"
{ for i in 1 2 3 4 5; do
    case "$i" in 2|5) jq -nc '{type: "system", subtype: "compact_boundary", compactMetadata: {trigger: "auto", preTokens: 300000, postTokens: 20000}}';; esac
    jq -nc --arg id "m$i" --arg ts "2026-01-01T00:0$i:00Z" '{type: "assistant", isSidechain: false, timestamp: $ts, message: {id: $id, model: "claude-opus-5-5", content: [{type: "text", text: "x"}],
      usage: {input_tokens: 10, cache_read_input_tokens: 1000, cache_creation_input_tokens: 0, output_tokens: 5, service_tier: "standard", speed: "standard"}}}'
  done; } > "$T"
an="$(bash "$SCRIPTS/parent-usage.sh" analyze "$T")" || fail "K3: 압축 분석 실패: $an"
jq -e '.sessions[0].metrics.compactions | .count == 2 and .thrashing == 1 and (.post_compaction_spans | length) == 2 and .compaction_call_cost == "unobserved"' <<< "$an" >/dev/null \
  || fail "K3: 분석기의 압축·thrashing·압축 뒤 구간이 맞지 않음: $(jq -c '.sessions[0].metrics.compactions' <<< "$an")"
[ ! -s "$CLI_LOG" ] || fail "K3: 모델 CLI 가 불림: $(cat "$CLI_LOG")"
pass "K3(C06). NEED_USER 복구·요약 지침 반복 동일·쓰기 없음·참조 절·결정 원장 대조, 결속 없는 세션 종전 문구, child 무출력, 두 피처는 사용자 확인, 압축 2회·thrashing 분석"
