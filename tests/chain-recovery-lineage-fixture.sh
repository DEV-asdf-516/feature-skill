#!/usr/bin/env bash
# =============================================================
# tests/chain-recovery-lineage-fixture.sh — 사슬 복구 계보 스모크(smoke-chain-recovery-lineage*.sh)가 source 하는 공용 준비와 도우미.
# 실제 git 저장소와 실제 러너를 쓰고 역할 CLI 만 목이다. 모델·네트워크 호출 없음.
# 결함 사례는 기준 커밋(BASE_COMMIT)으로 조립한 런타임에서 같은 fixture 로 한 번 더 돌려 수정 전 실패를 단언한다.
# =============================================================
set -u
unset NTFY_TOPIC NTFY_TOKEN FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT CLAUDE_PID CLAUDE_CODE_SESSION_ID CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_EFFORT_LEVEL
export FEATURE_LIVE_TEE=1
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE_COMMIT=98cf44e9902cb29dffca97ff35183cf72e6a1f8c
TMP="${TMPDIR:-/tmp}/feature-smoke-chain-lineage-$$"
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
  && mv "$TMP/base-tree/.claude/skills/feature" "$TMP/skills/baseline" && runtime_fixture_align_review_contract "$TMP/skills/baseline" || fail "기준 런타임 조립 실패"
for rt in current baseline; do
  rm -rf "$TMP/skills/$rt/bin" && cp -R "$FEATURE_SMOKE_RUNTIME_DIR" "$TMP/skills/$rt/bin" || fail "$rt: Rust 런타임 복사 실패"
  config_fixture_reset "$TMP/skills/$rt/config.sh"
  config_fixture_set "$TMP/skills/$rt/config.sh" CLAUDE_BACKEND legacy_cli CLAUDE_BIN "$TMP/bin/claude" CODEX_BACKEND legacy_exec CODEX_BIN "$TMP/bin/codex" \
    TEST_CMD "echo full-test >> $TMP/calls.log" LINT_CMD true WORKER_CLI codex REVIEWER_CLI claude VALIDATOR_CLI claude FIXER_CLI claude DESIGNER_CLI claude
done
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
mkdir -p "$TMP/repo/.codex/hooks" && printf '#!/bin/sh\nexit 0\n' > "$TMP/repo/.codex/hooks/worker_guard.sh" && chmod +x "$TMP/repo/.codex/hooks/worker_guard.sh"
use_runtime() { rm -rf "$TMP/repo/.claude/skills/feature" && cp -R "$TMP/skills/$1" "$TMP/repo/.claude/skills/feature" || fail "$1 런타임 설치 실패"; }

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
export MOCK_LOG="$TMP/calls.log" MOCK_STATE="$TMP/mock" CONTRACT_FEATURE_ID=smoke-lineage; : > "$MOCK_LOG"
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
if [ -f "$MOCK_STATE/gap-$unit.json" ]; then
  jq -c '{status:"UNDECIDED",undecided:.,delegated_choices:[],tests:[],context_updates:{upsert:[],remove:[]}}' "$MOCK_STATE/gap-$unit.json" > "$out" || exit 9
  mv "$MOCK_STATE/gap-$unit.json" "$MOCK_STATE/gap-$unit.used" || exit 9
  printf '{"type":"turn.completed","usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":1}}\n'
  exit 0
fi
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
CHAIN_UNITS=("01-core:src/a.txt:-" "02-make:src/made/:-" "03-edit:src/made/m.txt:-" "04-more:src/made/m.txt:-" "05-open:src/e.txt:-")
keep blank
chain_feature() { # [런타임] — 02 가 만든 새 파일을 완료된 03·04 가 고치고 05 는 미완료
  use_runtime "${1:-current}"
  echo "base a" > src/a.txt; echo "base e" > src/e.txt
  printf '%s\n' 'mkdir -p src/made; [ -f src/made/m.txt ] || printf "one\ntwo\nthree\n" > src/made/m.txt; echo again >> src/made/log.txt' | work 02-make
  printf '%s\n' 'sed -i.bak "s/^two$/two by 03/" src/made/m.txt; rm -f src/made/m.txt.bak' | work 03-edit
  printf '%s\n' 'sed -i.bak "s/^two by 03$/two by 04/" src/made/m.txt; rm -f src/made/m.txt.bak' | work 04-more
  begin "${CHAIN_EDIT:-.}" "${CHAIN_UNITS[@]}"
  if [ "${TEXT_ONLY:-0}" = 1 ]; then replan "$CHANGE_01 | $CHANGE_02"; confirm_text_only 02-make; else replan "$CHANGE_01"; fi
  activate
}

# 01 의 재실행까지 끝내고 지정한 unit 앞에서 멈춘 상태를 만든다: 결과 경로가 링크면 러너는 아무것도 쓰지 않고 멈춘다
hold_at() { # unit
  mkdir -p "$DIR/results" && ln -s /nonexistent "$DIR/results/$1"
  run; stopped "준비($1 앞)" UNIT_CHECKPOINT_CHAIN_STALE; [ "$(recovery .unit)" = "$1" ] || fail "준비: $1 앞에서 멈추지 않음: $(recovery .)"
  rm -f "$DIR/results/$1"
}
recovery() { jq -rc ".recovery | $1" "$AW/last-result.json"; }
foretold_inputs() { # 이름 — 기록 없이 멈추는 가드라 조회가 실행과 같은 판정을 스스로 낸다(DEC-019)
  local out; out="$(query)"
  jq -e --argjson want "$(recovery .)" '.chain_recovery | .next_unit == null and .next_action == "resolve-unsafe" and .next_role == "none" and .state == "STALE" and .condition != null and (.verdict | del(.recorded_at)) == ($want | del(.recorded_at))' <<< "$out" >/dev/null || fail "$1 조회: 실행과 다름: $out"
}
line_matches() { # 결과 블록의 recovery 줄 = last-result.json 의 recovery
  [ "$(grep '^  recovery: ' "$TMP/run.log")" = "$(recovery '"  recovery: verdict=\(.verdict) reason=\(.reason) unit=\(.unit) phase=\(.phase) test_executed=\(.test_executed) next=\(.next_action) model_call=\(.model_call_allowed)"')" ]
}
baseline_stops() { # 이름 unit — 기준 런타임이 그 unit 의 검사 전에 멈추고 판정도 남기지 않는다(호출자가 상태를 되돌린다)
  use_runtime baseline; run; stopped "$1 기준" UNIT_CHECKPOINT_CHAIN_STALE
  [ ! -s "$MOCK_LOG" ] && [ ! -e "$DIR/results/$2" ] && ! jq -e 'has("recovery")' "$AW/last-result.json" >/dev/null && ! grep -q RESULT_REMOVED "$TMP/run.log" \
    || fail "$1 기준: 검사 없이 $2 에서 멈춘 상태가 아님: $(paste -sd'|' "$MOCK_LOG")"
  use_runtime current
}
reseal() { # 빼낼 봉인 기록 — 봉인된 증거에 그 기록이 처음부터 없던 세대를 만든다
  local tmp; tmp="$(mktemp -d "$TMP/reseal.XXXXXX")"
  tar -xf "$DIR/unit-evidence.tar" -C "$tmp" && rm "$tmp/$1" && tar -cf "$DIR/unit-evidence.tar" -C "$tmp" units \
    && jq -c --arg s "$(shasum -a 256 < "$DIR/unit-evidence.tar" | cut -d' ' -f1)" '.prior_evidence_sha256 = $s' "$DIR/seal.json" > "$tmp/seal" && cat "$tmp/seal" > "$DIR/seal.json" || fail "봉인 fixture 실패: $1"
}
reverse_applies() { # unit — 그 unit 의 패치가 현재 트리에서 역적용된다(예전 판정이라면 재사용)
  local idx="$TMP/reverse.index"; rm -f "$idx"
  GIT_INDEX_FILE="$idx" git read-tree HEAD && GIT_INDEX_FILE="$idx" git add -A \
    && git diff --binary "$(cat "$AW/units/$1/before.tree")" "$(jq -r .tree "$AW/units/$1/done-tree.json")" | GIT_INDEX_FILE="$idx" git apply --cached --check --reverse
}

authority() { # 정지 결과와 판정 기록을 뺀 권위 파일의 지문
  { find "$AW/units" "$AW/recovery" "$AW/native-agent" "$AW"/*.lock.json "$AW/feature-contract.json" "$AW/contract-state.json" "$AW/decisions.jsonl" "$AW/worker-session.json" "$AW/doc-gap-resume.json" \
      \( -type f -o -type l \) ! -name verdict.json 2>/dev/null | LC_ALL=C sort | while IFS= read -r f; do if [ -L "$f" ]; then echo "$f -> $(readlink "$f")"; else shasum -a 256 "$f"; fi; done
    git ls-files --stage -v; find src -type f -exec shasum -a 256 {} + | LC_ALL=C sort; }
}
under_recovery() { find "$AW/recovery" | LC_ALL=C sort; }
# ---------- 상태 조회(TST-016) ----------
query() { bash "$RUN" --contract-impact --json 2>/dev/null; }
snapshot_all() { authority; under_recovery; find "$AW/recovery" -name verdict.json -exec shasum -a 256 {} + | LC_ALL=C sort; shasum -a 256 "$AW/last-result.json" "$AW/run-state.json"; ls -A .claude; }
shows() { # 이름 unit|- 다음-행동|- 다음-역할 state [그 unit 의 판정 파일] — 조회가 실행이 남긴 판정과 같고 아무 파일도 바꾸지 않는다
  local before out want=null; [ -z "${6:-}" ] || want="$(jq -c . "$DIR/results/$2/$6")" || fail "$1 조회: 판정 기록이 없음: $2/$6"
  echo waiting > "$FLAG"; before="$(snapshot_all)"; out="$(query)" || fail "$1 조회: 실패"
  [ "$(snapshot_all)" = "$before" ] && [ "$(cat "$FLAG")" = waiting ] || { diff <(printf '%s\n' "$before") <(snapshot_all) >&2; fail "$1 조회: 파일을 바꾸거나 승인을 소비함"; }
  rm -f "$FLAG"
  jq -e --argjson want "$want" --arg u "$2" --arg a "$3" --arg r "$4" --arg s "$5" '.verdict == "RECOVERY_ACTIVE" and (.chain_recovery
      | keys == (["condition","cost","next_action","next_command","next_role","next_unit","plan_id","reason","resume_approval_id","state","status","units","verdict"]
          + (if $s == "REPLAN_REQUIRED" then ["release","replan"] else [] end) | sort)
      and (.next_unit // "-") == $u and (.next_action // "-") == $a and .next_role == $r and .state == $s and .verdict == $want
      and (.next_command != null or .condition != null))' <<< "$out" >/dev/null || fail "$1 조회: 실행과 다름(기대 $2 $3 $4 $5 $want): $out"
}
receipt_v1() { # unit… — 이전 런타임이 쓴 version 1 영수증으로 바꾼다
  local u
  for u in "$@"; do
    jq -c '{version:1, id, unit, done_evidence, tree, verdict, run_id, ignored_inputs_sha256, ignored_inputs, targeted_test_log, targeted_test_log_sha256}' "$DIR/results/$u/revalidate.json" > "$TMP/v1" && cat "$TMP/v1" > "$DIR/results/$u/revalidate.json" || fail "version 1 영수증 준비 실패: $u"
  done
}
no_recovery() { # 이름 — 끝난 복구는 종전의 복구 없음 출력 그대로다
  query | jq -e 'keys == ["verdict","version"] and .verdict == "NO_CANDIDATE"' >/dev/null || fail "$1: 끝난 뒤의 조회가 다름: $(query)"
}
