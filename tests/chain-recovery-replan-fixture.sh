#!/usr/bin/env bash
# =============================================================
# tests/chain-recovery-replan-fixture.sh — 사슬 복구 세대 스모크(smoke-chain-recovery-replan*.sh)가 source 하는 공용 준비와 도우미.
# 실제 git 저장소와 실제 러너를 쓰고 역할 CLI 만 목이다. 모델·네트워크 호출 없음. 기준 커밋(BASE_COMMIT) 런타임으로 수정 전 실패를 함께 단언한다.
# =============================================================
set -u
unset NTFY_TOPIC NTFY_TOKEN FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT CLAUDE_PID CLAUDE_CODE_SESSION_ID CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_EFFORT_LEVEL
export FEATURE_LIVE_TEE=1
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE_COMMIT=98cf44e9902cb29dffca97ff35183cf72e6a1f8c
TMP="${TMPDIR:-/tmp}/feature-smoke-chain-replan-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks" "$TMP/repo/.claude/skills" "$TMP/skills" "$TMP/states" "$TMP/mock"
TMP="$(cd "$TMP" && pwd -P)"
[ -n "${SMOKE_KEEP:-}" ] || trap 'rm -rf "$TMP"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/run.log" ] || tail -25 "$TMP/run.log" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
source "$PROJECT_SRC/tests/case-select.sh"
source "$PROJECT_SRC/tests/runtime-fixture.sh"
source "$PROJECT_SRC/tests/config-fixture.sh"
source "$PROJECT_SRC/tests/contract-fixture.sh"

# ---------- 런타임 두 벌: 현재 스킬과 기준 커밋 ----------
git -C "$PROJECT_SRC" cat-file -e "$BASE_COMMIT^{commit}" 2>/dev/null || fail "기준 커밋 $BASE_COMMIT 이 이 저장소에 없다 — 수정 전 실패를 입증할 수 없다"
cp -R "$PROJECT_SRC/.claude/skills/feature" "$TMP/skills/current" && config_fixture_reset "$TMP/skills/current/config.sh" || fail "현재 스킬 복사 실패"
mkdir -p "$TMP/base-tree" && git -C "$PROJECT_SRC" archive "$BASE_COMMIT" .claude/skills/feature | tar -xf - -C "$TMP/base-tree" \
  && mv "$TMP/base-tree/.claude/skills/feature" "$TMP/skills/baseline" || fail "기준 런타임 조립 실패"
for rt in current baseline; do
  rm -rf "$TMP/skills/$rt/bin" && cp -R "$FEATURE_SMOKE_RUNTIME_DIR" "$TMP/skills/$rt/bin" || fail "$rt: Rust 런타임 복사 실패"
  config_fixture_reset "$TMP/skills/$rt/config.sh"
  config_fixture_set "$TMP/skills/$rt/config.sh" CLAUDE_BACKEND legacy_cli CLAUDE_BIN "$TMP/bin/claude" CODEX_BACKEND legacy_exec CODEX_BIN "$TMP/bin/codex" \
    TEST_CMD "echo full-test >> $TMP/calls.log" LINT_CMD true WORKER_CLI codex REVIEWER_CLI claude VALIDATOR_CLI claude FIXER_CLI claude DESIGNER_CLI claude
done
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
mkdir -p "$TMP/repo/.codex/hooks" && printf '#!/bin/sh\nexit 0\n' > "$TMP/repo/.codex/hooks/worker_guard.sh" && chmod +x "$TMP/repo/.codex/hooks/worker_guard.sh"
use_runtime() { # 런타임 — 목 검증자·리뷰어가 답에 적는 계약 버전도 그 런타임의 값으로 맞춘다
  rm -rf "$TMP/repo/.claude/skills/feature" && cp -R "$TMP/skills/$1" "$TMP/repo/.claude/skills/feature" || fail "$1 런타임 설치 실패"
  MOCK_VC="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$TMP/skills/$1/scripts/lib/runtime.sh" | cut -d= -f2 | cut -d' ' -f1)"
  MOCK_RC="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$TMP/skills/$1/scripts/lib/runtime.sh" | cut -d= -f2 | cut -d' ' -f1)"
}

cd "$TMP/repo" || exit 1
git init -q -b main
printf '.agent-work/\n.claude/\n.codex/\n' > .gitignore
mkdir -p src tests
cat > tests/unit.sh <<'EOT'
#!/usr/bin/env bash
echo "test $1" >> "$MOCK_LOG"
[ ! -f "$MOCK_STATE/test-$1.sh" ] || exec bash "$MOCK_STATE/test-$1.sh"
EOT
RUN=.claude/skills/feature/scripts/feature-run.sh; AW=.agent-work; FLAG="$TMP/repo/.claude/ALLOW_CHAIN_RECOVERY"
export MOCK_LOG="$TMP/calls.log" MOCK_STATE="$TMP/mock" CONTRACT_FEATURE_ID=smoke-replan; : > "$MOCK_LOG"
RUNTIME_SH="$TMP/skills/current/scripts/lib/runtime.sh"
MOCK_VC="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_SH" | cut -d= -f2 | cut -d' ' -f1)"
MOCK_RC="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$RUNTIME_SH" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_VC MOCK_RC

# ---------- 목 CLI: claude = 검증자·리뷰어, codex = 워커 ----------
cat > "$TMP/bin/claude" <<'EOM'
#!/usr/bin/env bash
schema=""
while [ "$#" -gt 0 ]; do case "$1" in --json-schema) schema="$2"; shift 2;; *) shift;; esac; done
usage='"session_id":"fake","total_cost_usd":0,"num_turns":1,"usage":{"input_tokens":10,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}'
case "$schema" in
  *'"blocking_issues"'*) echo validator >> "$MOCK_LOG"; printf '{"structured_output":{"schema_version":%s,"verdict":"PASS","blocking_issues":[]},%s}\n' "$MOCK_VC" "$usage";;
  *'"issues"'*) echo reviewer >> "$MOCK_LOG"; printf '{"structured_output":{"schema_version":%s,"verdict":"APPROVE","issues":[]},%s}\n' "$MOCK_RC" "$usage";;
  *) echo "claude other" >> "$MOCK_LOG"; exit 9;;
esac
EOM
# 워커: $MOCK_STATE/work-<unit>.sh 가 있으면 그 스크립트가 이 턴의 구현이다(실패 = 결과 없이 끝남). 없으면 범위의 첫 파일에 한 줄을 더한다
cat > "$TMP/bin/codex" <<'EOM'
#!/usr/bin/env bash
out=""; prompt=""; thread="mock-thread-$$"
case " $* " in *" --help "*) echo "usage: codex exec resume [--json] [--output-schema] [--output-last-message] [--sandbox]"; exit 0;; esac
while [ "$#" -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; --output-schema|-m|-c|--sandbox) shift 2;; mock-thread-*) thread="$1"; shift;; *) prompt="$1"; shift;; esac; done
printf '{"type":"thread.started","thread_id":"%s"}\n' "$thread"
unit="$(printf '%s' "$prompt" | sed -n '/^\[UNIT CONTRACT\]$/,/^\[\/UNIT CONTRACT\]$/p' | grep -m1 -oE '^  id: [0-9]+-[a-z0-9-]+' | sed 's/^  id: //')"
echo "worker $unit" >> "$MOCK_LOG"; printf '%s' "$prompt" > "$MOCK_STATE/prompt-$unit.txt"
if [ -f "$MOCK_STATE/work-$unit.sh" ]; then bash "$MOCK_STATE/work-$unit.sh" || exit 9
else
  file="$(printf '%s\n' "$prompt" | sed -n 's/^\[UNIT SCOPE\] \({.*}\).*$/\1/p' | head -1 | jq -r '.files[0]')"; echo "worker $unit" >> "$file"
fi
updates='{"upsert":[],"remove":[]}'; [ ! -f "$MOCK_STATE/context-$unit.json" ] || updates="$(cat "$MOCK_STATE/context-$unit.json")"
printf '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":%s}\n' "$updates" > "$out"
printf '{"type":"turn.completed","usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":1}}\n'
EOM
chmod +x "$TMP/bin/claude" "$TMP/bin/codex"

# ---------- 공용 도우미 ----------
RC=0; KID=""; DIR=""; mkdir -p "$AW"
run() { RC=0; : > "$MOCK_LOG"; bash "$RUN" "$@" > "$TMP/run.log" 2>&1 || RC=$?; }
reason() { jq -r '.reason // "-"' "$AW/last-result.json"; }
calls() { grep -Fxc -- "$1" "$MOCK_LOG" || true; }
work() { cat > "$MOCK_STATE/work-$1.sh"; }
testing() { cat > "$MOCK_STATE/test-$1.sh"; }
keep() { rm -rf "$TMP/states/$1"; mkdir -p "$TMP/states/$1"; cp -Rp "$AW" .git src tests "$MOCK_STATE" "$TMP/states/$1/" || fail "상태 보관 실패: $1"; }
restore() {
  rm -rf "$AW" .git src tests "$MOCK_STATE" "$FLAG"
  cp -Rp "$TMP/states/$1/$AW" "$TMP/states/$1/.git" "$TMP/states/$1/src" "$TMP/states/$1/tests" . && cp -Rp "$TMP/states/$1/mock" "$MOCK_STATE" || fail "상태 복원 실패: $1"
}
verdict() { jq -r '[.verdict, .reason, (.test_executed|tostring), (.test_result // "null")] | join(" ")' "$DIR/results/$1/verdict.json" 2>/dev/null || echo none; }
accept() { contract_fixture_write "$TMP/repo" "$1" && contract_fixture_accept "$TMP/repo" "$CONTRACT_FEATURE_ID" 1 || fail "픽스처: 계약 수용 실패"; }
consensus() { local t; for t in design impl; do bash .claude/skills/feature/scripts/consensus-loop.sh "$t" > "$TMP/consensus.log" 2>&1 || { tail -20 "$TMP/consensus.log" >&2; fail "픽스처: $t 합의 실패"; }; done; }
stopped() { # 이름 reason
  [ "$RC" = 2 ] && [ "$(reason)" = "$2" ] || fail "$1: exit 2·$2 기대, 실제 $RC·$(reason)"
}
# unit 목록으로 기능을 새로 시작한다. 마지막 unit 의 워커는 변경 없이 실패해 미완료로 남는다(OPEN_LAST=1 이면 사례가 정한 대로 미완료)
begin() { # jq-식 unit-spec…
  local edit="$1" last; shift
  git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline || fail "저장소 준비 실패"
  mkdir -p "$AW/reviews" && printf '{"feature":"%s"}\n' "$CONTRACT_FEATURE_ID" > "$AW/feature.json"
  contract_fixture_json "$CONTRACT_FEATURE_ID" IMPL "$@" | jq '.units |= map(.targeted_test.argv = ["bash","tests/unit.sh",.id])' | jq "$edit" > "$TMP/contract.json"
  accept "$TMP/contract.json"; consensus
  last="${*: -1}"; last="${last%%:*}"; [ "${OPEN_LAST:-0}" = 1 ] || echo 'exit 9' | work "$last"
  run; [ "$RC" != 0 ] && [ "$(ls -d "$AW"/units/*/done.json | wc -l | tr -d ' ')" = "$(($# - 1))" ] || fail "준비: 마지막 unit 앞까지 완료되지 않음(rc $RC)"
  [ "${OPEN_LAST:-0}" = 1 ] || rm -f "$MOCK_STATE/work-$last.sh"
}
# 계약 변경 → 재합의 → 사슬 정지가 낸 계획
replan() { # jq-식
  jq "$1" "$AW/feature-contract.json" > "$TMP/changed.json" && accept "$TMP/changed.json"; consensus
  plan_id
}
confirm_text_only() { # unit — 문구만 바뀐 완료 unit 을 사용자가 영향 없음으로 확정하고 계획을 다시 받는다
  jq --arg u "$1" '{version:2, target_fingerprint, affected_units:[], unaffected_units:[$u]}' "$AW/unit-contract-impact.request.json" > "$AW/unit-contract-impact.json" || fail "문구 무영향 확정 실패"
  plan_id
}
plan_id() {
  run; stopped "계획" UNIT_CHECKPOINT_CHAIN_STALE
  KID="$(sed -nE 's/^.*사슬 복구 계획 ([0-9a-f]{64}):.*$/\1/p' "$TMP/run.log" | tail -1)"; [ "${#KID}" = 64 ] || fail "계획: 승인할 복구 계획 ID 없음"
  DIR="$AW/recovery/approved/$KID"
}
activate() { printf '%s\n' "$KID" > "$FLAG"; FEATURE_CHAIN_RECOVERY_FAULT=after-activate run; [ "$RC" = 97 ] && [ -f "$AW/recovery/active.json" ] || fail "활성화 실패(rc $RC)"; }
CHANGE_01='(.approach.decisions[] | select(.implementation_refs | index("IMP-001")) | .contract) |= . + " Changed after implementation."'
CHANGE_02='(.approach.decisions[] | select(.implementation_refs | index("IMP-002")) | .contract) |= . + " Wording only."'
recovery() { jq -rc ".recovery | $1" "$AW/last-result.json"; }
keep blank
UNITS=(01-keep:src/k.txt:- 02-core:src/a.txt:- 03-func:src/f.txt:- 04-next:src/n.txt:- 05-open:src/e.txt:-)
CHANGE_FIRST='(.approach.decisions[] | select(.implementation_refs | index("IMP-001")) | .contract) |= . + " Keep working after 05."'
BROKEN='! grep -q broken src/e.txt'
feature() { # [런타임] — 01 보존, 02 재실행, 03·04 재검증, 05 미완료. 05 가 앞 unit 의 기능을 깨뜨릴 수 있다
  local f
  use_runtime "${1:-current}"; for f in k a f n e; do echo "base $f" > "src/$f.txt"; done
  begin . "${UNITS[@]}"
  replan "$CHANGE_02"; activate; echo 'echo broken >> src/e.txt' | work 05-open
}
models() { grep -v '^test' "$MOCK_LOG" | paste -sd'|' -; }
query() { bash "$RUN" --contract-impact --json 2>/dev/null; }
RTOKEN="$TMP/repo/.claude/ALLOW_CHAIN_RECOVERY_REPLAN"
active() { jq -r .approval_id "$AW/recovery/active.json" 2>/dev/null || echo none; }
records() { (cd "$AW/recovery/approved/$1" && find . -type f ! -name superseded.json ! -name released -exec shasum -a 256 {} + | LC_ALL=C sort); } # 세대의 기록 전부
everything() { find "$AW" -type f ! -path '*/.unit-contract/*' ! -name live.log ! -path '*/.runner.lock*' -exec shasum -a 256 {} + | LC_ALL=C sort; git ls-files -s; git status --porcelain; }
preserve_failure() { echo "$BROKEN || grep -q fixed src/k.txt" | testing 01-keep; echo 'echo fixed >> src/k.txt' | work 01-keep; run; stopped "보존 실패" UNIT_CHECKPOINT_CHAIN_STALE; }
exhausted() { # 03·04 가 마지막 수리를 한 번씩 쓰고 04 의 수리가 03 을 다시 깨뜨린다
  echo "$BROKEN || grep -q fixed2 src/f.txt && ! grep -q again2 src/n.txt || { grep -q fixed src/f.txt && ! grep -q again src/n.txt; }" | testing 03-func; echo 'echo fixed >> src/f.txt' | work 03-func
  echo "$BROKEN || grep -q again src/n.txt" | testing 04-next; echo 'echo again >> src/n.txt' | work 04-next
  run; stopped "수리 소진" UNIT_CHECKPOINT_CHAIN_STALE
}
baseline_replan() { # 이름 — 적용할 계획도 명령도 없는 replan, 같은 정지의 반복
  query | jq -e '.chain_recovery | .next_action == "replan" and ([has("replan"), has("release"), has("next_command")] | any | not)' >/dev/null || fail "$1 기준: $(query)"
  run; stopped "$1 기준" UNIT_CHECKPOINT_CHAIN_STALE; [ -z "$(models)" ] || fail "$1 기준: 모델을 부름"
}
same_verdict() { jq -cS 'del(.recorded_at)'; }
foretold() { # 이름 unit|- phase "판정 사유" 다음-행동 state [status] — 조회가 아무것도 쓰지 않고 다음 실행이 낼 판정을 보이고, 실행은 모델 없이 그 판정으로 멈춘다
  local before out; before="$(everything)"; out="$(query)"
  [ "$(everything)" = "$before" ] || { diff <(printf '%s\n' "$before") <(everything) >&2; fail "$1: 조회가 파일을 바꿈"; }
  jq -e --arg u "$2" --arg p "$3" --arg v "$4" --arg a "$5" --arg s "$6" --arg st "${7:-$6}" '.verdict == "RECOVERY_ACTIVE" and (.chain_recovery | .state == $s and .status == $st and .next_action == $a and .next_role == "none" and .condition != null
    and (.verdict | "\(.verdict) \(.reason)" == $v and (.unit // "-") == $u and .phase == $p and .test_executed == false and .model_call_allowed == false and (.generation | test("^[0-9a-f]{64}$"))))' <<< "$out" >/dev/null || fail "$1 조회: $out"
  run; stopped "$1" UNIT_CHECKPOINT_CHAIN_STALE; [ -z "$(models)" ] || fail "$1: 모델을 부름: $(models)"
  [ "$(jq -c .chain_recovery.verdict <<< "$out" | same_verdict)" = "$(recovery . | same_verdict)" ] || fail "$1: 조회와 실행의 판정이 다름: $out / $(recovery .)"
}
Q=""; NEXT=""; FREE=""
preview() { # 이름 — 후속·해제 계획이 함께 보이고 조회는 아무 파일도 바꾸지 않는다
  local before; before="$(everything)"; Q="$(query)"
  [ "$(everything)" = "$before" ] || { diff <(printf '%s\n' "$before") <(everything) >&2; fail "$1: 조회가 파일을 바꿈"; }
  jq -e --arg run "$PWD" '.chain_recovery | .state == "REPLAN_REQUIRED" and .next_action == "replan" and .next_command == .replan.apply_command and (.next_command | endswith("/scripts/feature-run.sh"))
    and .replan.plan.kind == "successor" and .release.plan.kind == "release" and .replan.id != .release.id and .replan.plan.version == 2
    and .replan.plan.predecessor.id == .plan_id and (.replan.approval_file == ".claude/ALLOW_CHAIN_RECOVERY_REPLAN") and (.replan.approval_action | length > 0)
    and ([.replan.plan.feature, .replan.plan.worktree, .replan.plan.head, .replan.plan.tree, .replan.plan.index, .replan.plan.contract_binding, .replan.bound.units_lock_sha256, .replan.bound.scope_lock_sha256, .replan.bound.rolling_context_sha256, .replan.bound.sealed_evidence_sha256] | all(type == "string" and length > 0))
    and (.release.plan.units | all(.action == "preserve")) and (.release.plan.grants | all(.worker_calls == 0 and .final_repair == 0))' <<< "$Q" >/dev/null || fail "$1: 미리 보기가 다름: $Q"
  NEXT="$(jq -r .chain_recovery.replan.id <<< "$Q")"; FREE="$(jq -r .chain_recovery.release.id <<< "$Q")"
  [ "$(jq -cS .chain_recovery.replan.plan <<< "$Q" | shasum -a 256 | cut -d' ' -f1)" = "$NEXT" ] || fail "$1: 계획 ID 가 정본의 sha256 이 아님"
}
no_replan() { query | jq -e '.chain_recovery | (has("replan") or has("release")) | not' >/dev/null || fail "$1: 계속할 수 있는 상태에 후속 계획이 보임: $(query)"; }
ignored_token() { # 이름 — 토큰이 있어도 세대·토큰이 그대로이고 모델을 부르지 않는다
  local token; token="$(cat "$RTOKEN")"; run
  [ "$RC" != 0 ] && [ "$(active)" = "$KID" ] && [ "$(cat "$RTOKEN")" = "$token" ] && [ ! -e "$AW/recovery/supersede" ] && [ -z "$(models)" ] || fail "$1: 승인 밖의 토큰이 효과를 냄($RC·$(reason)): $(active) $(models)"
}
