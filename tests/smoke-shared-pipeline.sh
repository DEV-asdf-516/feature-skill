#!/usr/bin/env bash
# =============================================================
# 스모크: 공용 배치의 종단 파이프라인 — 실행 도중 기본 버전이 바뀌어도 진행 중인 피처는 그대로인가 (모델 호출·cargo 빌드 없음)
# 파일 경로: tests/smoke-shared-pipeline.sh
# 사용법: bash tests/run-smokes.sh smoke-shared-pipeline
#
# 같은 시나리오를 세 세계에서 돌려 기록(단계마다 종료 코드·상태·사유, 호출 수, 막힌 행동)을 비교한다:
#   embedded  프로젝트 사본(소스 A)          control  공용 버전 A 만          update  공용 버전 A 로 시작하고 도중에 update 로 B 를 설치·전환
# 역할: 검증자·리뷰어·수정자는 Codex App Server(가짜 서버, 실제 Rust 런타임), 워커는 native Agent(tests/native-worker-common.sh 의 sim_agent — 실제 훅 또는 위임 훅).
# 자동 재개 감시자를 켜 둔다 — 결과 뒤의 실행은 감시자가 한다.
#
# 시나리오(피처 f1 — unit 셋, f2 — unit 하나):
#   1. f1 설계 검증자의 turn 이 도는 중에 전환하고, 러너를 죽인 뒤 다시 실행한다 → 새 turn 없이 멈춤 → turn 이 끝난 뒤의 재실행이 그 결과를 쓴다
#   2. f1 unit 01 요청이 PREPARED, unit 02 요청이 DISPATCHING, unit 03 요청이 캡처됐지만 수용 전일 때 각각 전환한다 → 감시자가 이어 간다
#   3. 그 사이 f2 를 시작해 나란히 진행한다(update 에서는 B 에 결속). f2 의 워커는 범위 밖 파일을 바꾼다 → SCOPE_VIOLATION, 되돌리면 다시 요청해 DONE·반영까지 간다
#   4. f1 빠른 검사 위반 → 검사 수정 워커, 리뷰 변경 요청 → 본문이 바뀐 가드로는 수정자를 실행하지 않음 → 가드를 되돌리면 수정·재리뷰·DONE
#   5. 승인 뒤의 변경은 finalize 를 막고, 되돌리면 반영된다. Bash·Codex 가드의 금지 명령 판정
# 비교 밖에서 따로 보는 것: A 의 버전 디렉터리·이전 정의·요청 기록 불변, 피처마다 자기 버전의 프로그램만 돌았는가, 가드 안내가 가리키는 세 파일, archive 의 결속
# =============================================================
set -u
unset FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_CONFIG_QUERY_ONLY_PID CLAUDE_PROJECT_DIR WORK_DIR FEATURE_WORKTREE_PARENT FEATURE_BRANCH_PREFIX FEATURE_BOOTSTRAP_DEBUG_HOOK \
  FEATURE_SKILL_DEBUG_HOOK FEATURE_SKILL_DEBUG_AT FEATURE_NATIVE_DEFER_PRINT FEATURE_ROLE_CHILD FEATURE_DELIVERY_MODE CODEX_APP_GUARD_REVIEWED_SHA256 FAKE_SCENARIO
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/native-worker-common.sh" || exit 1
source "$PROJECT_SRC/tests/runtime-fixture.sh"
source "$PROJECT_SRC/tests/shared-layout-fixture.sh"
unset FEATURE_NATIVE_CONTINUATION
export FEATURE_CONTINUATION_POLL_SEC=0.2
TMP="$(cd "$TMP" && pwd -P)"
stop_watchers() {
  local record pid
  for record in "$TMP"/worlds/*/proj-feature-*/.agent-work/native-agent/continuation/native-*.json; do
    case "$record" in *.wake.json|*.notice.json) continue ;; esac
    pid="$(jq -r '.supervisor.pid // empty' "$record" 2>/dev/null)"
    [ -z "$pid" ] || ! ps -o command= -p "$pid" 2>/dev/null | grep -qF "$record" || kill "$pid" 2>/dev/null
  done
}
trap 'stop_watchers; shared_layout_remove "$TMP"' EXIT
cd "$TMP" || exit 1

# ---- 소스 저장소: A, 그리고 스크립트·훅·역할 정의·지침이 다른 B. 런타임의 모든 스크립트와 훅이 "주 프로그램|자기 경로" 를 남긴다(프로젝트 소유 훅은 빼고)
SOURCE="$TMP/source"
shared_layout_source "$SOURCE" && git init -q -b main "$SOURCE" || fail "소스 준비 실패"
while IFS= read -r script; do
  awk 'NR == 2 { print "[ -z \"${MARKS:-}\" ] || echo \"$0|${BASH_SOURCE[0]}\" >> \"$MARKS\"" } { print }' "$script" > "$TMP/marked" && cat "$TMP/marked" > "$script" || fail "표식을 넣지 못함: $script"
done < <(find "$SOURCE/.claude/skills/feature/scripts" "$SOURCE/.claude/hooks" -name '*.sh' ! -name pre_bash_guard.sh ! -name inject_conventions.sh)
_shared_layout_commit "$SOURCE" A "2026-01-01T00:00:00+00:00" || fail "소스 커밋 실패"
for file in agents/feature-worker.md prompts/worker-unit.md references/native-agent.md; do echo "버전 B" >> "$SOURCE/.claude/skills/feature/$file"; done
for file in .claude/hooks/feature_native_agent.sh .claude/skills/feature/scripts/native-agent-bridge.sh; do echo "# 버전 B" >> "$SOURCE/$file"; done
_shared_layout_commit "$SOURCE" B "2026-01-02T00:00:00+00:00" || fail "소스 커밋 실패"
VA="$(release_version_id "$(git -C "$SOURCE" rev-parse A)")"; VB="$(release_version_id "$(git -C "$SOURCE" rev-parse B)")"
digest() { (cd "$1" && find . -type f -exec shasum -a 256 {} + | LC_ALL=C sort | shasum -a 256); }

# ================= 세계 =================
world_fail() { echo "[$WORLD] $*"; [ ! -f "$D/run.log" ] || { echo "--- run.log"; tail -25 "$D/run.log"; }; exit 1; }
note() { printf '%s\n' "$*" >> "$D/log"; }   # 세 세계가 같아야 하는 기록 — 경로·버전·시각은 넣지 않는다
manage() { (shared_layout_manage "$@"); }
become() { # A|B — update 세계에서만 기본 버전을 바꾼다. B 의 첫 전환은 실제 update(설치 + 활성)다
  [ "$WORLD" = update ] || return 0
  if [ "$1" = B ] && [ ! -d "$FEATURE_SKILL_HOME/versions/$VB" ]; then
    MARKS= manage "$FEATURE_SKILL_HOME/bin/feature-skill" update --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" B > "$D/switch.log" 2>&1
  else
    MARKS= manage "$FEATURE_SKILL_HOME/bin/feature-skill" rollback "$(release_version_id "$(git -C "$SOURCE" rev-parse "$1")")" > "$D/switch.log" 2>&1
  fi
  [ "$(basename "$(readlink "$FEATURE_SKILL_HOME/current")")" = "$(release_version_id "$(git -C "$SOURCE" rev-parse "$1")")" ] || world_fail "기본 버전을 $1 로 바꾸지 못함: $(cat "$D/switch.log")"
}
feature() { # id — 이후의 명령이 다룰 피처
  FEATURE="$1"; TREE="$P-feature-$1"; ND="$TREE/.agent-work/native-agent"; export MARKS="$D/marks-$1"
}
run_raw() { # feature-run 인자 → RC
  RC=0
  if [ "$WORLD" = embedded ]; then (cd "$P" && bash "$P/.claude/skills/feature/scripts/feature-run.sh" --feature "$FEATURE" "$@") > "$D/run.log" 2>&1 < /dev/null || RC=$?
  else (cd "$P" && bash "$FEATURE_SKILL_HOME/bin/feature-skill" run --feature "$FEATURE" "$@") > "$D/run.log" 2>&1 < /dev/null || RC=$?; fi
}
state() { jq -r '"\(.stage) \(.status // "-") \(.reason // "-")"' "$TREE/.agent-work/run-state.json" 2>/dev/null; }
step() { # label want-rc [feature-run 인자...]
  local label="$1" want="$2"; shift 2
  run_raw "$@"; note "$FEATURE/$label rc=$RC state=$(state)"
  [ "$RC" = "$want" ] || world_fail "$FEATURE/$label: 종료 코드 $RC (기대 $want), $(state)"
}
resumed() { # label request outcome-code — 감시자가 결과를 이어받아 끝난 상태
  local record n=0; record="$ND/continuation/$(jq -r .request_id "$2").json"
  until jq -e '.phase == "TERMINAL" or .phase == "STOPPED"' "$record" > /dev/null 2>&1; do n=$((n + 1)); [ "$n" -lt 900 ] || world_fail "$FEATURE/$1: 자동 재개가 끝나지 않음: $(jq -c '{phase, observed}' "$record")"; sleep 0.2; done
  note "$FEATURE/$1 resumed=$(jq -r '"\(.phase) \(.outcome.code) attempt=\(.resume.attempt) rc=\(.resume.runner_rc)"' "$record") request=$(jq -r .state "$2") state=$(state)"
  cp "${record%.json}.runner.log" "$D/run.log" 2>/dev/null
  [ "$(jq -r .outcome.code "$record")" = "$3" ] || world_fail "$FEATURE/$1: 자동 재개의 결과가 $3 이 아님: $(jq -c .outcome "$record") $(state)"
}
request() { jq -r .request_path "$ND/pending.json"; }
worker() { # label outcome [SIM_SIDE] — pending 요청을 한 번 dispatch 하고 결과 뒤의 자동 재개를 기다린다
  local req; req="$(request)"
  note "$FEATURE/$1 request=$(jq -r '"\(.state) \(.role) \(.session_intent) \(.slot)"' "$req")"
  SIM_SIDE="cd '$TREE' && { ${3:-:}; }" sim_agent "$DONE_JSON" 2>> "$D/sim.err" || world_fail "$FEATURE/$1: dispatch 실패: $(tail -3 "$D/sim.err") $(tail -3 "$ND/hook-trace.jsonl" 2>/dev/null)"
  [ -z "${BEFORE_RESUME:-}" ] || eval "$BEFORE_RESUME"
  resumed "$1" "$req" "$2"
}
contract_specs() { # feature-id → unit-spec 줄
  case "$1" in
    f1) printf '%s\n' "01-a:src/a.txt:$D/bin/unit-test" "02-b:src/b.txt:$D/bin/unit-test" "03-c:src/c.txt:$D/bin/unit-test" ;;
    f2) printf '%s\n' "01-d:src/d.txt:$D/bin/unit-test" ;;
  esac
}
write_contract() { # DESIGN|IMPL
  local specs=(); while IFS= read -r line; do specs+=("$line"); done < <(contract_specs "$FEATURE")
  if [ "$1" = DESIGN ]; then contract_fixture_design "$TREE" "$FEATURE" "${specs[@]}"; else contract_fixture_impl "$TREE" "$FEATURE" "${specs[@]}"; fi || world_fail "$FEATURE: $1 초안 작성 실패"
}

project() { # 세 세계가 같은 프로젝트 — 배치만 다르다
  local config pair
  if [ "$WORLD" = embedded ]; then
    git -C "$SOURCE" archive A .claude .codex | (mkdir -p "$P" && tar -x -C "$P") && runtime_artifact_copy "$FEATURE_SMOKE_RUNTIME_DIR" "$P/.claude/skills/feature/bin" || world_fail "프로젝트 사본 준비 실패"
    config="$P/.claude/skills/feature/config.sh"; git init -q -b main "$P"
  else
    shared_layout_project "$P" "$FEATURE_SKILL_HOME/versions/$VA" && mv "$P/.git" "$D/git.unused" && git init -q -b main "$P" || world_fail "공용 프로젝트 준비 실패"
    config="$P/.claude/feature/config.sh"
  fi
  for pair in "CLAUDE_BIN=$D/bin/claude" "CODEX_BIN=$D/bin/codex" "TEST_CMD=$D/bin/full-test" LINT_CMD=true FAST_CHECK_CMD=tools/check.sh CLAUDE_BACKEND=native CODEX_BACKEND=app_server VALIDATOR_PROFILE=none \
    VALIDATOR_MODEL=gpt-6-astra WORKER_MODEL=claude-opus-5-5 REVIEWER_MODEL=gpt-5.6-sol FIXER_MODEL=gpt-6-luna DESIGN_REVISION_MODEL=gpt-6-sol; do config_fixture_set "$config" "${pair%%=*}" "${pair#*=}"; done
  printf '.agent-work/\n.claude/\n.codex/\n' > "$P/.gitignore"; mkdir -p "$P/src" "$P/tools"
  for name in a b c d outside; do echo "base $name" > "$P/src/$name.txt"; done
  printf '%s\n' '#!/usr/bin/env bash' 'if grep -n BAD src/*.txt; then echo "[no-bad-token] 금지 토큰"; exit 1; fi' > "$P/tools/check.sh"; chmod +x "$P/tools/check.sh"
  (cd "$P" && git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline) || world_fail "기준 커밋 실패"
}

guard_decision() { # guard-script(실행 디렉터리 기준) command → "<종료 코드> <결정>"
  local rc=0 out
  out="$(cd "$TREE" && jq -nc --arg c "$2" '{hook_event_name: "PreToolUse", session_id: "s", tool_name: "Bash", tool_input: {command: $c}}' | CLAUDE_PROJECT_DIR="$TREE" bash "$1" 2>&1)" || rc=$?
  printf '%s %s' "$rc" "$(jq -r '.hookSpecificOutput.permissionDecision // .decision // "-"' <<< "$out" 2>/dev/null || echo -)"
}

world() ( # embedded | control | update
  WORLD="$1"; D="$TMP/worlds/$1"; P="$D/proj"; S="$D/codex-state"; mkdir -p "$D/bin" "$S"; : > "$D/log"; : > "$D/hooks.log"
  export CLI_LOG="$D/cli.log" MOCK_LOG="$D/tests.log"; : > "$CLI_LOG"; : > "$MOCK_LOG"
  printf '%s\n' '#!/usr/bin/env bash' 'echo "claude $*" >> "$CLI_LOG"; exit 9' > "$D/bin/claude"
  printf '%s\n' '#!/usr/bin/env bash' 'echo full-test >> "$MOCK_LOG"' > "$D/bin/full-test"; printf '%s\n' '#!/usr/bin/env bash' 'echo unit-test >> "$MOCK_LOG"' > "$D/bin/unit-test"; chmod +x "$D/bin"/*
  shared_layout_codex "$D/bin/codex" "$S" || world_fail "가짜 codex 준비 실패"
  printf '{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}' "$CONTRACT" > "$S/gpt-6-astra.reply"
  printf '{"schema_version":%s,"verdict":"APPROVE","issues":[]}' "$REVIEW_CONTRACT" > "$S/gpt-5.6-sol.reply"
  jq -nc --argjson v "$REVIEW_CONTRACT" '{schema_version: $v, verdict: "REQUEST_CHANGES", issues: [{id: "R-01", action: "FIX_CODE", category: "CONTRACT_VIOLATION", evidence_type: "DIRECT_MISMATCH", basis_refs: ["contract:IMP-001"],
    code_refs: ["src/a.txt:L1-L1"], reachable_scenario: "", impact: "i", why_blocks_now: "x", required_outcome: "y", origin: "ROUND_1", previous_issue_id: "", fix_ref: "", user_question: "", options: []}]}' > "$D/request-changes.json"
  echo "수정했다." > "$S/gpt-6-luna.reply"
  if [ "$WORLD" != embedded ]; then
    shared_layout_home "$D/user"
    MARKS= manage "$SOURCE/.claude/skills/feature/scripts/feature-skill.sh" update --source "$SOURCE" --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" A > "$D/install.log" 2>&1 || world_fail "버전 A 설치 실패: $(tail -3 "$D/install.log")"
    VERSION_A="$FEATURE_SKILL_HOME/versions/$VA"; version_a="$(digest "$VERSION_A")"
  fi
  project
  HOOK="$D/bin/hook"; shared_layout_hook "$HOOK" "$P/.claude/hooks/feature_native_agent.sh" "$D/hooks.log"; export CLAUDE_PROJECT_DIR="$P"

  # ---- 1. 설계 검증자의 turn 이 도는 중의 전환과 러너 중단
  feature f1; step "첫 실행" 3; write_contract DESIGN
  export -f run_raw become manage shared_layout_manage _shared_layout_temporary release_version_id _release_host world_fail; export WORLD D P FEATURE SOURCE VA VB
  cat > "$S/gpt-6-astra.on-1" <<EOS
become B
record=\$(ls "$TREE"/.agent-work/.session-validator-design-*.codex-turn.json); n=0
while [ "\$(jq -r .state "\$record")" != RUNNING ] && [ "\$n" -lt 100 ]; do sleep 0.1; n=\$((n + 1)); done
jq -r .state "\$record" > "$D/state-while-running"
for pid in \$(cat "$TREE/.agent-work/.runner.lock/pid") \$(jq -r .runner_pid "\$record"); do kill -9 "\$pid"; done
n=0; while kill -0 "\$(jq -r .runner_pid "\$record")" 2>/dev/null && [ "\$n" -lt 50 ]; do sleep 0.1; n=\$((n + 1)); done
run_raw
echo "rc=\$RC \$(grep -o CODEX_TURN_UNCERTAIN "$D/run.log" | head -1)" > "$D/repeated-while-running"
EOS
  run_raw; note "f1/검증 중 중단 killed=$([ "$RC" -gt 128 ] && echo yes || echo "no($RC)") turn=$(cat "$D/state-while-running")"
  n=0; while [ ! -f "$D/repeated-while-running" ] && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n + 1)); done
  note "f1/도는 동안의 재실행 $(cat "$D/repeated-while-running") turns=$(grep -c '^rpc turn/start' "$S/rpc.log")"
  record="$(ls "$TREE"/.agent-work/.session-validator-design-*.codex-turn.json)"; n=0
  while [ "$(jq -r .state "$record")" != RESULT_READY ] && [ "$n" -lt 200 ]; do sleep 0.1; n=$((n + 1)); done
  note "f1/끝난 turn $(jq -r .state "$record")"
  step "중단 뒤 재실행" 3; write_contract IMPL
  become A; step "구현 계약 합의" 42

  # ---- 2·3. 요청의 세 상태에서 전환, f2 병행
  become B; feature f2; step "첫 실행" 3; write_contract DESIGN; step "설계 합의" 3; write_contract IMPL; step "구현 계약 합의" 42
  feature f1; worker "unit 01(PREPARED 에서 전환)" NEXT_NATIVE 'echo work >> src/a.txt'
  become A
  export SIM_AFTER_DISPATCH='become B'; worker "unit 02(DISPATCHING 에서 전환)" NEXT_NATIVE 'echo "BAD work" >> src/b.txt'; unset SIM_AFTER_DISPATCH
  become A
  mkdir "$TREE/.agent-work/.runner.lock"; sleep 600 & holder=$!; echo "$holder" > "$TREE/.agent-work/.runner.lock/pid"
  BEFORE_RESUME='note "f1/수용 전 $(jq -r .state "$req")"; become B; kill "$holder"; wait "$holder" 2>/dev/null' worker "unit 03(캡처 뒤 전환)" NEXT_NATIVE 'echo work >> src/c.txt'
  feature f2; worker "범위 밖 변경" NEED_USER 'echo work >> src/d.txt; echo leak >> src/outside.txt'
  note "f2/범위 밖 변경은 그대로 $(grep -c leak "$TREE/src/outside.txt")"; step "위반 뒤 재실행" 2
  echo "base outside" > "$TREE/src/outside.txt"; step "되돌린 뒤 재실행" 42
  worker "범위 안의 재작업" RUNNER_EXIT_0 'echo work >> src/d.txt'

  # ---- 4. 검사 위반 수정, 바뀐 가드, 리뷰 수정
  feature f1; guard="$TREE/.codex/hooks/worker_guard.sh"; cp "$guard" "$D/guard.good"; echo "# 손으로 고친 가드" >> "$guard"
  cp "$D/request-changes.json" "$S/gpt-5.6-sol.reply-$(( $(cat "$S/gpt-5.6-sol.turns") + 1 ))"
  echo "echo 'fixed' >> '$TREE/src/a.txt'" > "$S/gpt-6-luna.on-1"
  worker "검사 위반 수정" RUNNER_ERROR 'echo "clean work" > src/b.txt'
  cp "$D/run.log" "$D/guard.log"; note "f1/바뀐 가드 $(grep -o '판정: [a-z_]*' "$D/guard.log" | head -1) 수정자 turn=$(cat "$S/gpt-6-luna.turns" 2>/dev/null || echo 0)"
  cat "$D/guard.good" > "$guard"
  step "가드를 되돌린 실행" 0

  # ---- 5. 승인 뒤의 변경, 반영, 금지 명령
  for command in "git push origin main" "git commit -m x" "rm -rf src" "ls src"; do
    note "guard [$command] bash=$(guard_decision .claude/hooks/pre_bash_guard.sh "$command") codex=$(guard_decision .codex/hooks/worker_guard.sh "$command")"
  done
  cp "$TREE/src/a.txt" "$D/a.approved"; echo "승인 뒤의 변경" >> "$TREE/src/a.txt"; run_raw --finalize
  note "f1/승인 뒤 변경의 finalize rc=$RC reason=$(grep -oE 'approval|승인 지문[^.—(]*' "$D/run.log" | head -1) 원본=$(git -C "$P" status --porcelain | wc -l | tr -d ' ')"
  [ "$RC" != 0 ] && [ -d "$TREE" ] || world_fail "승인 뒤의 변경이 반영됨"
  cat "$D/a.approved" > "$TREE/src/a.txt"; cp "$ND"/requests/native-*.json "$D/" 2>/dev/null
  run_raw --finalize; note "f1/finalize rc=$RC 원본=$(git -C "$P" status --porcelain | sort | paste -sd, -) worktree=$([ -d "$TREE" ] && echo 남음 || echo 정리됨)"
  [ "$RC" = 0 ] || world_fail "finalize 실패(rc $RC)"

  feature f2; run_raw --finalize; note "f2/finalize rc=$RC 원본=$(git -C "$P" status --porcelain | sort | paste -sd, -) worktree=$([ -d "$TREE" ] && echo 남음 || echo 정리됨)"
  [ "$RC" = 0 ] || world_fail "f2 의 finalize 실패(rc $RC)"

  # ---- 호출 수
  note "turns $(for model in gpt-6-astra gpt-5.6-sol gpt-6-luna; do printf '%s=%s ' "$model" "$(cat "$S/$model.turns" 2>/dev/null || echo 0)"; done)threads=$(grep -c '^rpc thread/start' "$S/rpc.log") exec=$(grep -c '^EXEC' "$S/rpc.log") claude=$(wc -l < "$CLI_LOG" | tr -d ' ')"
  note "hooks $(LC_ALL=C sort "$D/hooks.log" | uniq -c | awk '{$1=$1; print}' | paste -sd';' -)"
  note "tests $(LC_ALL=C sort "$MOCK_LOG" | uniq -c | awk '{$1=$1; print}' | paste -sd';' -)"

  # ================= 이 세계만의 확인 =================
  [ "$WORLD" != embedded ] || exit 0
  [ "$(digest "$VERSION_A")" = "$version_a" ] || world_fail "A 의 버전 디렉터리가 바뀜"
  only() { # feature version-dir — 버전 선택 명령 뒤에 돈 프로그램이 모두 그 버전의 것이다
    local foreign; foreign="$(awk -F'|' '$1 !~ /\/feature-skill\.sh$/' "$D/marks-$1" | grep -vE "^[^|]*\|$2/")"
    [ -s "$D/marks-$1" ] && [ -z "$foreign" ] || world_fail "피처 $1 에 $(basename "$2") 밖의 프로그램이 돎: $(sort -u <<< "$foreign" | head -5)"
    grep -q "|$2/hooks/feature_native_agent.sh$" "$D/marks-$1" && grep -q "|$2/scripts/native-continuation.sh$" "$D/marks-$1" || world_fail "피처 $1 의 훅·감시자가 $(basename "$2") 의 것이 아님"
  }
  second="$VERSION_A"; [ "$WORLD" = control ] || second="$FEATURE_SKILL_HOME/versions/$VB"
  only f1 "$VERSION_A"; only f2 "$second"
  jq -e --arg v "$VA" '.runtime.runtime_id == $v' "$P/.agent-work/archive/worktree/f1"/*/finalize.json > /dev/null && jq -e --arg v "$(basename "$second")" '.runtime.runtime_id == $v' "$P/.agent-work/archive/worktree/f2"/*/finalize.json > /dev/null \
    || world_fail "archive 의 결속이 f1=A, f2=$(basename "$second") 이 아님"
  [ "$(sed 's/^[^ ]* //; s/ .*//' "$S/servers.log" | sort -u | grep -vc "^$VERSION_A/bin/\|^$second/bin/")" = 0 ] && grep -q "^gpt-5.6-sol $VERSION_A/bin/" "$S/servers.log" || world_fail "App Server 를 띄운 실행 파일이 결속 버전의 것이 아님: $(sort -u "$S/servers.log")"
  for file in "$P-feature-f1/.codex/hooks/worker_guard.sh" "$P/.codex/hooks/worker_guard.sh" "$VERSION_A/templates/project/worker_guard.sh"; do grep -qF "$file" "$D/guard.log" || world_fail "바뀐 가드의 안내에 $file 이 없음"; done
  ! grep -q 'install.sh' "$D/guard.log" || world_fail "공용 배치의 가드 안내가 install.sh 를 가리킴"
  workers="$(ls "$P/.claude/agents" | grep -c '^feature-worker-')"; [ "$workers" = "$([ "$WORLD" = control ] && echo 1 || echo 2)" ] || world_fail "워커 정의의 수가 다름: $(ls "$P/.claude/agents")"
  for file in "$D"/native-*.json; do
    [ "$(jq -r '"\(.state) \(.runtime_id) \(.dispatch_history // [] | length)"' "$file")" = "CONSUMED $VA 0" ] && [ "$(shasum -a 256 < "$(jq -r .agent_definition_path "$file")" | awk '{print $1}')" = "$(jq -r .agent_definition_sha256 "$file")" ] \
      || world_fail "A 의 요청이 한 번의 dispatch 로 수용되지 않았거나 정의가 바뀜: $(jq -c '{state, runtime_id}' "$file")"
  done
  exit 0
)

for name in embedded control update; do world "$name" > "$TMP/$name.out" 2>&1 & eval "pid_$name=$!"; done
failed=0
for name in embedded control update; do
  pid="pid_$name"; wait "${!pid}" || { failed=1; echo "===== $name ====="; cat "$TMP/$name.out"; echo "--- 기록"; cat "$TMP/worlds/$name/log"; } >&2
done
[ "$failed" = 0 ] || fail "시나리오를 끝내지 못한 세계가 있음"
cat "$TMP/worlds/control/log"
diff "$TMP/worlds/embedded/log" "$TMP/worlds/control/log" >&2 || fail "공용 배치의 결과가 프로젝트 사본과 다름(< embedded, > control)"
pass "공용 배치의 상태·사유·종료 코드·호출 수·막힌 행동이 프로젝트 사본과 같다"
diff "$TMP/worlds/control/log" "$TMP/worlds/update/log" >&2 || fail "도중의 update 가 결과를 바꿈(< control, > update)"
pass "PREPARED·DISPATCHING·캡처 뒤·App Server turn 중의 update 가 결과와 호출 수를 바꾸지 않고, 피처마다 자기 버전으로 끝난다"
echo "smoke-shared-pipeline: 모두 통과"
