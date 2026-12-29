#!/usr/bin/env bash
# =============================================================
# tests/smoke-runtime-rebind.sh — 멈춘 피처의 런타임 재결속(feature-skill rebind): 조회·승인 적용·중단 뒤 재개·거부. 모델·네트워크 호출 없음, 임시 홈·저장소·프로젝트.
# 사용법: bash tests/run-smokes.sh smoke-runtime-rebind
# 두 버전은 임시 소스 저장소의 커밋을 실제 update 로 설치한 것이다: 옛 버전 = 기준 커밋(BASE_COMMIT)의 트리, 새 버전 = 지금 작업 트리.
# 피처 f1 은 옛 버전의 feature-skill 로 돌려 '뒤 unit 이 고친 새 파일의 unit 02' 에서 멈춘 사슬 복구다. 역할 CLI 만 목이다.
#   flow     TST-012. 기준 실패(명령 없음·update 무효·같은 정지) → 조회 → 승인 적용 → 일반 실행으로 DONE·finalize. 다른 피처·기본 버전·archive 불변. 다른 WORK_DIR
#   refuse   TST-013. 읽지 못하는 기록, 변조된 옛·새 manifest, 남은 요청·호출·계약 변경, 도는 러너·재결속, 조회 뒤의 변경, 예외의 범위
#   journal  TST-013. 저널 단계마다 강제 종료(한 일의 앞뒤) → 같은 명령으로 재개, 끝나기 전의 새 러너 거부, 바뀐 권위 파일의 보류
#   runners  TST-013. 결속을 확인하고 잠금 앞에서 멈춘 옛 러너 — 절대 경로·상대 경로·feature-skill run. 식별은 macOS 에서만 관찰한 것으로 친다
#   worker   TST-012. 재결속 뒤에도 워커를 불러야 하는 피처 — 미완료 unit·최종 수정은 새 세대의 세션으로, 설명되지 않는 지문과 없는 옛 버전은 정지
# =============================================================
# smoke-shards: flow | refuse | journal | runners | worker
set -u
unset NTFY_TOPIC NTFY_TOKEN FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_CONFIG_QUERY_ONLY_PID FEATURE_LIVE_TEE CLAUDE_PID CLAUDE_CODE_SESSION_ID CLAUDE_PROJECT_DIR WORK_DIR FEATURE_WORKTREE_PARENT \
  FEATURE_BRANCH_PREFIX FEATURE_SKILL_DEBUG_HOOK FEATURE_SKILL_DEBUG_AT FEATURE_REBIND_CHECK CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_EFFORT_LEVEL
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE_COMMIT=98cf44e9902cb29dffca97ff35183cf72e6a1f8c
source "$PROJECT_SRC/tests/case-select.sh"
source "$PROJECT_SRC/tests/runtime-fixture.sh"
source "$PROJECT_SRC/tests/shared-layout-fixture.sh"
source "$PROJECT_SRC/tests/contract-fixture.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/smoke-runtime-rebind-XXXXXX")" && TMP="$(cd "$TMP" && pwd -P)" || exit 1
PAUSED=""
trap '[ -z "$PAUSED" ] || kill -9 $PAUSED 2>/dev/null; [ -n "${SMOKE_KEEP:-}" ] || shared_layout_remove "$TMP"' EXIT
shared_layout_home "$TMP/user" || exit 1
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/out" ] || tail -25 "$TMP/out" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
STORE="$FEATURE_SKILL_HOME"; W="$TMP/world"; PROJ="$W/proj"; TREE="$W/proj-feature-f1"; AW="$TREE/.agent-work"; LAUNCHER="$STORE/bin/feature-skill"
TOKEN="$PROJ/.claude/ALLOW_RUNTIME_REBIND"
mkdir -p "$W" "$TMP/bin" "$TMP/mock" "$TMP/states"
export MOCK_LOG="$TMP/calls.log" MOCK_STATE="$TMP/mock"; : > "$MOCK_LOG"
echo "[관찰 환경] $(uname -srm) · bash $BASH_VERSION · ps $(command -v ps) ($(ps -V 2>/dev/null | head -1 | grep . || echo "버전 표시 없음, $(sw_vers -productVersion 2>/dev/null || echo '운영체제 버전 미상')"))"

# ---------- 목 CLI: claude = 검증자·리뷰어, codex = 워커(smoke-chain-recovery-lineage.sh 와 같은 답) ----------
cat > "$TMP/bin/claude" <<'EOM'
#!/usr/bin/env bash
schema=""
while [ "$#" -gt 0 ]; do case "$1" in --json-schema) schema="$2"; shift 2;; *) shift;; esac; done
usage='"session_id":"fake","total_cost_usd":0,"num_turns":1,"usage":{"input_tokens":10,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}'
case "$schema" in
  *'"blocking_issues"'*) echo validator >> "$MOCK_LOG"; printf '{"structured_output":{"schema_version":%s,"verdict":"PASS","blocking_issues":[]},%s}\n' "$MOCK_VC" "$usage";;
  *'"issues"'*) echo reviewer >> "$MOCK_LOG"; [ ! -e "$MOCK_STATE/no-review" ] || exit 9; printf '{"structured_output":{"schema_version":%s,"verdict":"APPROVE","issues":[]},%s}\n' "$MOCK_RC" "$usage";;
  *) echo "claude other" >> "$MOCK_LOG"; exit 9;;
esac
EOM
cat > "$TMP/bin/codex" <<'EOM'
#!/usr/bin/env bash
out=""; prompt=""; thread="mock-thread-$$"
case " $* " in *" --help "*) echo "usage: codex exec resume [--json] [--output-schema] [--output-last-message] [--sandbox]"; exit 0;; esac
while [ "$#" -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; --output-schema|-m|-c|--sandbox) shift 2;; mock-thread-*) thread="$1"; shift;; *) prompt="$1"; shift;; esac; done
printf '{"type":"thread.started","thread_id":"%s"}\n' "$thread"
unit="$(printf '%s' "$prompt" | sed -n '/^\[UNIT CONTRACT\]$/,/^\[\/UNIT CONTRACT\]$/p' | grep -m1 -oE '^  id: [0-9]+-[a-z0-9-]+' | sed 's/^  id: //')"
echo "worker $unit" >> "$MOCK_LOG"
case "$thread" in "mock-thread-$$") echo fresh;; *) echo resumed;; esac > "$MOCK_STATE/last-session"
[ ! -e "$MOCK_STATE/no-$unit" ] || exit 9
if [ -f "$MOCK_STATE/work-$unit.sh" ]; then bash "$MOCK_STATE/work-$unit.sh" || exit 9
else
  file="$(printf '%s\n' "$prompt" | sed -n 's/^\[UNIT SCOPE\] \({.*}\).*$/\1/p' | head -1 | jq -r '.files[0]')"; echo "worker $unit" >> "$file"
fi
printf '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}\n' > "$out"
printf '{"type":"turn.completed","usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":1}}\n'
EOM
chmod +x "$TMP/bin/claude" "$TMP/bin/codex"

# ---------- 두 버전 ----------
git -C "$PROJECT_SRC" cat-file -e "$BASE_COMMIT^{commit}" 2>/dev/null || fail "기준 커밋 $BASE_COMMIT 이 이 저장소에 없다 — 수정 전 실패를 입증할 수 없다"
manage() { (shared_layout_manage "$@"); }
SOURCE="$TMP/source"
mkdir -p "$SOURCE" && (set -o pipefail; git -C "$PROJECT_SRC" archive "$BASE_COMMIT" .claude .codex feature-live install.sh | tar -xf - -C "$SOURCE") && runtime_fixture_align_review_contract "$SOURCE/.claude/skills/feature" && config_fixture_reset "$SOURCE/.claude/skills/feature/config.sh" \
  && git init -q -b main "$SOURCE" && _shared_layout_commit "$SOURCE" old "2026-01-01T00:00:00+00:00" \
  && shared_layout_source "$SOURCE" && _shared_layout_commit "$SOURCE" new "2026-01-02T00:00:00+00:00" || fail "소스 저장소 준비 실패"
for ref in new old; do
  manage "$PROJECT_SRC/.claude/skills/feature/scripts/feature-skill.sh" update --source "$SOURCE" --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" "$ref" > "$TMP/out" 2>&1 || fail "버전 $ref 설치 실패"
done
VA="$(release_version_id "$(git -C "$SOURCE" rev-parse old)")"; VB="$(release_version_id "$(git -C "$SOURCE" rev-parse new)")"; A="$STORE/versions/$VA"; B="$STORE/versions/$VB"
MOCK_VC="$(sed -n 's/^VALIDATOR_CONTRACT_VERSION=\([0-9]*\).*/\1/p' "$B/scripts/lib/runtime.sh")"; MOCK_RC="$(sed -n 's/^REVIEWER_CONTRACT_VERSION=\([0-9]*\).*/\1/p' "$B/scripts/lib/runtime.sh")"
export MOCK_VC MOCK_RC

# ---------- 공용 도우미 ----------
RC=0
run_in() { # cwd cmd… → RC, 출력 $TMP/out, 호출 $MOCK_LOG
  local cwd="$1"; shift
  RC=0; : > "$MOCK_LOG"
  (cd "$cwd" && "$@") > "$TMP/out" 2>&1 < /dev/null || RC=$?
}
run() { run_in "$PROJ" bash "$LAUNCHER" run --feature f1 "$@"; }
rebind() { run_in "$PROJ" bash "$B/scripts/feature-skill.sh" rebind --feature "${FEATURE:-f1}" "$@"; }
says() { sed -n "s/^$1=//p" "$TMP/out"; }
reason() { jq -r '.reason // "-"' "$AW/last-result.json"; }
models() { grep -v '^test' "$MOCK_LOG" | paste -sd'|' -; }
bound() { jq -r .runtime_id "${1:-$TREE}/.agent-work/runtime.json"; }
authority() { # 결속을 뺀 권위 파일 전부 — 운영 코드와 따로 센다
  (cd "$AW" && find . -type f ! -path './.unit-contract/*' ! -path './runtime-rebind/*' ! -path './.runner.lock/*' ! -name live.log ! -path ./last-result.json ! -path ./usage-summary.json ! -path ./runtime.json -exec shasum -a 256 {} + | LC_ALL=C sort)
}
same() { # 이름 이전-authority
  [ "$(authority)" = "$2" ] || { diff <(printf '%s\n' "$2") <(authority) >&2; fail "$1: 권위 파일이 바뀜"; }
}
keep() { cp -Rp "$W" "$TMP/states/$1" || fail "상태 보관 실패: $1"; }
restore() { rm -rf "$W" && cp -Rp "$TMP/states/$1" "$W" || fail "상태 복원 실패: $1"; }
untouched() { # 이름 이전-authority — 거부: 결속·권위 파일 그대로, 잠금·저널 없음, 모델 호출 없음
  [ "$(bound)" = "$VA" ] && [ ! -e "$AW/.runner.lock" ] && ! ls "$AW"/runtime-rebind/*/journal.json >/dev/null 2>&1 && [ ! -s "$MOCK_LOG" ] || fail "$1: 결속을 바꾸거나 잠금·저널을 남기거나 모델을 부름: $(bound) $(models)"
  same "$1" "$2"
}
approve() { # 이름 — 조회해 호환을 확인하고 그 id 를 승인한다
  rebind; [ "$RC" = 0 ] && [ "$(says compatibility)" = compatible ] || fail "$1: 호환으로 조회되지 않음(rc $RC)"
  ID="$(says rebind_id)"; [ "${#ID}" = 64 ] || fail "$1: 재결속 id 없음"
  printf '%s\n' "$ID" > "$TOKEN"
}
journal() { printf '%s/runtime-rebind/%s/journal.json\n' "$AW" "$ID"; }
ALL_STEPS="LOCKED OLD_BINDING_KEPT BINDING_SWITCHED VERIFIED OLD_RUNNERS_GONE TOKEN_CONSUMED LOCK_RELEASED"
completed() { # 이름 이전-authority
  [ "$RC" = 0 ] && [ "$(bound)" = "$VB" ] && [ "$(jq -r '.steps | join(" ")' "$(journal)")" = "$ALL_STEPS" ] && [ ! -e "$AW/.runner.lock" ] && [ ! -e "$TOKEN" ] && [ -z "$(models)" ] \
    || fail "$1: 재결속이 끝난 상태가 아님(rc $RC): $(bound) $(cat "$(journal)" | jq -c .steps)"
  [ "$(jq -cS . "$AW/runtime-rebind/$ID/runtime.json")" = "$(jq -cS .bound "$(journal)")" ] && [ "$(jq -r .runtime_id "$AW/runtime-rebind/$ID/runtime.json")" = "$VA" ] || fail "$1: 이전 결속이 보관되지 않음"
  same "$1" "$2"
}

# ---------- 프로젝트와, 옛 버전에서 멈춘 피처 f1 ----------
project() { # dir [NAME VALUE…]
  local dir="$1"; shift
  shared_layout_project "$dir" "$A" || fail "프로젝트 준비 실패"
  config_fixture_set "$dir/.claude/feature/config.sh" CLAUDE_BIN "$TMP/bin/claude" CODEX_BIN "$TMP/bin/codex" TEST_CMD "echo full-test >> $TMP/calls.log; if [ -e $TMP/mock/mutate-test ]; then echo test-mutated >> src/a.txt; fi; [ ! -e $TMP/mock/fail-test ]" \
    WORKER_CLI codex REVIEWER_CLI claude VALIDATOR_CLI claude FIXER_CLI claude DESIGNER_CLI claude "$@" || fail "설정 준비 실패"
  mkdir -p "$dir/src" "$dir/tests"; echo "base a" > "$dir/src/a.txt"
  printf '#!/usr/bin/env bash\necho "test $1" >> "$MOCK_LOG"\n' > "$dir/tests/unit.sh"
  printf '.agent-work/\n.claude/ALLOW_*\n' > "$dir/.gitignore"
  (cd "$dir" && git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm fixture) || fail "프로젝트 커밋 실패"
}
accept() { # contract-json — 옛 버전의 수용 함수로 정본을 만들고 두 합의를 통과시킨다
  local target
  contract_fixture_write "$TREE" "$1" && (cd "$TREE" && source "$A/scripts/lib/bootstrap.sh" && contract_draft_accept f1 1) > "$TMP/out" 2>&1 || fail "픽스처: 계약 수용 실패"
  for target in design impl; do (cd "$TREE" && bash "$A/scripts/consensus-loop.sh" "$target") > "$TMP/out" 2>&1 || fail "픽스처: $target 합의 실패"; done
}
stopped_feature() { # [끝내지 못한 채 남길 다섯째 unit] — 01 의 계약이 바뀌어 재실행되고, 뒤 unit 이 고친 새 파일의 unit 02 에서 옛 버전이 멈춘다
  local id
  project "$PROJ"
  [ "$(shared_layout_feature "$PROJ" f1 "$A")" = "$TREE" ] || fail "픽스처: 피처를 시작하지 못함"
  echo 'mkdir -p src/made; [ -f src/made/m.txt ] || printf "one\ntwo\nthree\n" > src/made/m.txt; echo again >> src/made/log.txt' > "$MOCK_STATE/work-02-make.sh"
  echo 'sed "s/^two$/two by 03/" src/made/m.txt > src/made/m.next && mv src/made/m.next src/made/m.txt' > "$MOCK_STATE/work-03-edit.sh"
  echo 'sed "s/^two by 03$/two by 04/" src/made/m.txt > src/made/m.next && mv src/made/m.next src/made/m.txt' > "$MOCK_STATE/work-04-more.sh"
  contract_fixture_json f1 IMPL "01-core:src/a.txt:-" "02-make:src/made/:-" "03-edit:src/made/m.txt:-" "04-more:src/made/m.txt:-" ${1:+"$1:src/b.txt:-"} | jq '.units |= map(.targeted_test.argv = ["bash","tests/unit.sh",.id])' > "$TMP/contract.json"
  accept "$TMP/contract.json"
  : > "$MOCK_STATE/no-${1:-review}"; run; rm -f "$MOCK_STATE/no-${1:-review}"
  [ "$(ls "$AW"/units/*/done.json | wc -l | tr -d ' ')" = 4 ] && [ "$(jq -r .stage "$AW/run-state.json")" = "$([ -z "${1:-}" ] && echo review || echo worker)" ] || fail "픽스처: 네 unit 을 끝내고 ${1:-리뷰}에서 멈춘 상태가 아님(rc $RC): $(jq -c . "$AW/run-state.json")"
  jq '(.approach.decisions[] | select(.implementation_refs | index("IMP-001")) | .contract) |= . + " Changed after implementation."' "$AW/feature-contract.json" > "$TMP/changed.json"
  accept "$TMP/changed.json"; run
  id="$(sed -nE 's/^.*사슬 복구 계획 ([0-9a-f]{64}):.*$/\1/p' "$TMP/out" | tail -1)"; [ "${#id}" = 64 ] || fail "픽스처: 복구 계획 없음(rc $RC)"
  printf '%s\n' "$id" > "$PROJ/.claude/ALLOW_CHAIN_RECOVERY"; run
  [ "$RC" = 2 ] && [ "$(reason)" = UNIT_CHECKPOINT_CHAIN_STALE ] && [ "$(models)" = 'worker 01-core' ] && jq -r .detail "$AW/last-result.json" | grep -q 'unit 02-make' || fail "픽스처: 02 에서 멈춘 상태가 아님($RC·$(reason)): $(models)"
}
stopped_feature

if smoke_case flow; then
# ===== TST-012 =====
FINISHED="$W/proj-feature-f0"
[ "$(shared_layout_feature "$PROJ" f0 "$A")" = "$FINISHED" ] && [ "$(shared_layout_feature "$PROJ" f2 "$A")" = "$W/proj-feature-f2" ] || fail "다른 피처 준비 실패"
(cd "$FINISHED" && source "$A/scripts/lib/bootstrap.sh" && compute_approval_fingerprint > "$WORK_DIR/approved.fingerprint") || fail "승인 지문 준비 실패"
jq -n '{version:1, stage:"done", status:"DONE", reason:null, detail:"smoke", test_retries:0, stale_count:0, updated_at:"", history:[]}' > "$FINISHED/.agent-work/run-state.json"
run_in "$PROJ" bash "$LAUNCHER" run --feature f0 --finalize; [ "$RC" = 0 ] || fail "archive 준비 실패(rc $RC)"
others() { readlink "$STORE/current"; (cd "$W" && find proj-feature-f2/.agent-work proj/.agent-work/archive/worktree/f0 -type f -exec shasum -a 256 {} + | LC_ALL=C sort); }

# 기준: 옛 버전에는 명령이 없고, update 는 결속을 바꾸지 않으며, 다음 실행은 같은 unit 에서 멈춘다
[ "$(readlink "$STORE/current")" = "versions/$VA" ] || fail "준비: 기본 버전이 옛 버전이 아님"
run_in "$PROJ" bash "$LAUNCHER" rebind --feature f1; [ "$RC" = 1 ] && grep -q '알 수 없는 명령: rebind' "$TMP/out" || fail "TST-012 기준: 옛 버전에 rebind 가 있음(rc $RC)"
binding="$(shasum -a 256 < "$AW/runtime.json")"
manage "$LAUNCHER" update --source "$SOURCE" --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" new > "$TMP/out" 2>&1 && [ "$(readlink "$STORE/current")" = "versions/$VB" ] || fail "TST-012 기준: update 실패"
run; [ "$RC" = 2 ] && [ "$(reason)" = UNIT_CHECKPOINT_CHAIN_STALE ] && [ -z "$(models)" ] && jq -r .detail "$AW/last-result.json" | grep -q 'unit 02-make' && [ "$(shasum -a 256 < "$AW/runtime.json")" = "$binding" ] \
  || fail "TST-012 기준: update 뒤의 실행이 같은 정지가 아님($RC·$(reason))"
pass "TST-012 기준: 옛 버전에는 rebind 가 없고, update 뒤에도 결속과 unit 02 의 정지가 그대로다"

before="$(authority)"; elsewhere="$(others)"
run_in "$PROJ" bash "$LAUNCHER" rebind --feature f1
[ "$RC" = 0 ] && [ "$(says bound)" = "$VA" ] && [ "$(says target)" = "$VB" ] && [ "$(says feature)" = f1 ] && [ "$(says worktree)" = "$TREE" ] && [ "$(says compatibility)" = compatible ] \
  && [ -z "$(says hold)$(says unsupported)" ] && printf '%s\n%s\n' "$(says rebind_id)" "$(says state_fingerprint)" | grep -cE '^[0-9a-f]{64}$' | grep -qx 2 && says next | grep -q -- '--apply' || fail "TST-012: 조회 출력이 다름(rc $RC)"
untouched "TST-012 조회" "$before"; [ ! -e "$TOKEN" ] && [ "$(others)" = "$elsewhere" ] || fail "TST-012: 조회가 승인이나 다른 피처를 바꿈"
approve "TST-012"; [ "$ID" = "$(says rebind_id)" ] || fail "TST-012: 같은 상태의 id 가 다름"
rebind --apply; completed "TST-012 적용" "$before"
[ "$(others)" = "$elsewhere" ] || fail "TST-012: 다른 피처·기본 버전·archive 가 바뀜"
jq -e --arg o "$PROJ" --arg s "$(shasum -a 256 < "$B/release-manifest.json" | awk '{print $1}')" '.version == 1 and .origin_root == $o and .manifest_sha256 == $s' "$AW/runtime.json" >/dev/null || fail "TST-012: 새 결속의 내용이 다름: $(cat "$AW/runtime.json")"
rebind --apply; [ "$RC" = 0 ] && grep -q '이미 이 버전' "$TMP/out" || fail "TST-012: 끝난 뒤의 재실행이 할 일 없음이 아님(rc $RC)"
usage="$(cat "$AW/usage.jsonl")"; done01="$(shasum -a 256 < "$AW/units/01-core/done.json")"; generation="$(jq -r .approval_id "$AW/recovery/active.json")"
run; [ "$RC" = 0 ] && [ "$(jq -r .status "$AW/run-state.json")" = DONE ] && [ "$(models)" = 'reviewer|full-test' ] || fail "TST-012: 재결속한 피처가 워커 없이 DONE 에 이르지 않음($RC·$(reason)): $(models)"
[ "$(head -n "$(wc -l <<< "$usage")" "$AW/usage.jsonl")" = "$usage" ] && [ "$(shasum -a 256 < "$AW/units/01-core/done.json")" = "$done01" ] && [ -f "$AW/recovery/approved/$generation/finished" ] \
  && [ "$(jq -r .verdict "$AW/recovery/approved/$generation/results/02-make/verdict.json")" = REVALIDATED_PASS ] || fail "TST-012: 사용량·완료 unit·복구 세대를 이어받지 않음"
run --finalize; [ "$RC" = 0 ] && [ ! -d "$TREE" ] && grep -q '^two by 04$' "$PROJ/src/made/m.txt" && jq -e --arg v "$VB" '.runtime.runtime_id == $v' "$PROJ/.agent-work/archive/worktree/f1"/*/finalize.json >/dev/null || fail "TST-012: finalize 실패(rc $RC)"
[ "$(others)" = "$elsewhere" ] || fail "TST-012: finalize 까지 다른 피처·archive 가 바뀜"
[ "$(bound "$(shared_layout_feature "$PROJ" f3 "$B")")" = "$VB" ] || fail "TST-012: 새 피처가 기본 버전에 결속되지 않음"
run_in "$PROJ" bash "$LAUNCHER" run --feature f2; [ "$RC" = 3 ] && [ "$(bound "$W/proj-feature-f2")" = "$VA" ] || fail "TST-012: 다른 피처가 자기 버전으로 이어지지 않음(rc $RC)"
pass "TST-012: 승인한 재결속 뒤 같은 피처가 새 판정으로 02 를 재검증해 DONE·finalize, 다른 피처·기본 버전·archive 는 그대로"

# 프로젝트가 정한 WORK_DIR
OTHER="$W/other"; project "$OTHER" WORK_DIR .state/work
printf '.agent-work/\n.state/\n.claude/ALLOW_*\n' > "$OTHER/.gitignore"; (cd "$OTHER" && git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm ignore) || fail "WORK_DIR 프로젝트 준비 실패"
tree="$(shared_layout_feature "$OTHER" w1 "$A")" || fail "WORK_DIR 피처 준비 실패"
at() { run_in "$OTHER" bash "$B/scripts/feature-skill.sh" rebind --feature w1 "$@"; }
at; first="$(says rebind_id)"; [ "$RC" = 0 ] && [ "$(says compatibility)" = compatible ] || fail "WORK_DIR: 조회 실패(rc $RC)"
echo note > "$tree/.state/work/note.txt"; at; [ -n "$first" ] && [ "$(says rebind_id)" != "$first" ] || fail "WORK_DIR: 설정한 디렉터리의 변경이 id 를 바꾸지 않음"
says rebind_id > "$OTHER/.claude/ALLOW_RUNTIME_REBIND"; at --apply
[ "$RC" = 0 ] && [ "$(bound "$tree")" = "$VB" ] && [ -d "$tree/.agent-work/runtime-rebind" ] && [ ! -e "$tree/.state/work/.runner.lock" ] || fail "WORK_DIR: 적용 실패(rc $RC)"
tree="$(shared_layout_feature "$OTHER" w2 "$A")" || fail "WORK_DIR 두 번째 피처 준비 실패"
cp "$OTHER/.claude/feature/config.sh" "$TMP/config.keep"; echo 'WORK_DIR="$(exit 3)"; false' >> "$OTHER/.claude/feature/config.sh"
run_in "$OTHER" bash "$B/scripts/feature-skill.sh" rebind --feature w2; [ "$RC" = 1 ] && grep -qF "$OTHER/.claude/feature/config.sh" "$TMP/out" && [ "$(bound "$tree")" = "$VA" ] || fail "WORK_DIR: 평가할 수 없는 설정을 거부하지 않음(rc $RC)"
cat "$TMP/config.keep" > "$OTHER/.claude/feature/config.sh"
pass "TST-012: 권위 파일과 러너 잠금은 프로젝트가 정한 WORK_DIR 의 것이고, 그 값을 평가할 수 없으면 거부한다"
smoke_case_done flow; fi

if smoke_case refuse; then
# ===== TST-013 거부 =====
before="$(authority)"; approve "TST-013"; keep approved
id="$ID"
rebind_refused() { # 이름 종료-코드 출력-문구
  local now; now="$(authority)"; rebind --apply
  [ "$RC" = "$2" ] && grep -q "$3" "$TMP/out" || fail "$1: rc $2·'$3' 기대, 실제 rc $RC"
  untouched "$1" "$now"
}
printf '%064d\n' 1 > "$TOKEN"; rebind_refused "TST-013 다른 id" 1 REBIND_REFUSED
rm -f "$TOKEN"; rebind_refused "TST-013 승인 없음" 1 ALLOW_RUNTIME_REBIND
# 조회와 적용 사이의 변경 — 상태 지문이 달라져 승인이 효과를 잃는다
progress="$(cd "$AW" && ls recovery/approved/*/progress.json | head -1)"; [ -n "$progress" ] || fail "TST-013 준비: 복구 결과 기록 없음"
for file in units/01-core/done.json "$progress"; do
  restore approved; echo >> "$AW/$file"; rebind_refused "TST-013 조회 뒤 바뀐 $file" 1 REBIND_REFUSED
  restore approved; now="$(authority)"
  FEATURE_SKILL_DEBUG_AT=rebind-did-LOCKED FEATURE_SKILL_DEBUG_HOOK="echo >> '$AW/$file'" rebind --apply
  [ "$RC" = 1 ] && [ "$(authority)" != "$now" ] || fail "TST-013 잠금 직전에 바뀐 $file: rc $RC"
  untouched "TST-013 잠금 직전에 바뀐 $file" "$(authority)"
done
pass "TST-013: 다른 id·승인 없음·조회 뒤의 unit 기록과 복구 결과 변경은 거부되고 잠금·저널을 남기지 않는다"

unsupported() { # 이름 기록 — 조회가 그 기록을 들어 unsupported 로 알리고, 그 상태의 id 를 승인해도 적용하지 않는다
  local now; now="$(authority)"; rebind
  [ "$RC" = 0 ] && [ "$(says compatibility)" = unsupported ] && says unsupported | grep -qF "$2" || fail "$1: '$2' 를 든 unsupported 가 아님(rc $RC)"
  untouched "$1 조회" "$now"; says rebind_id > "$TOKEN"; rebind_refused "$1 적용" 1 "$2"
}
alter() { jq -c "$2" "$AW/$1" > "$TMP/altered" && cat "$TMP/altered" > "$AW/$1" || fail "기록 변경 실패: $1"; }
restore approved; alter worker-session.json '.version = 99'; unsupported "TST-013 워커 저널" worker-session.json
restore approved; alter units/03-edit/done.json '.version = 99'; unsupported "TST-013 완료 기록" units/03-edit/done.json
restore approved; alter .session-feature-worker.codex.json '.version = 99'; unsupported "TST-013 codex 원장" .session-feature-worker.codex.json
restore approved; printf x >> "$(ls "$AW"/recovery/approved/*/unit-evidence.tar)"; unsupported "TST-013 복구 봉인" recovery/active.json
restore approved; echo '{"type":"BROKEN"' > "$AW/decisions.jsonl"; unsupported "TST-013 결정 원장" decisions.jsonl
restore approved; alter units/03-edit/worker-result.json '.status = "x"'; unsupported "TST-013 시도 결과" units/03-edit/worker-result.json
restore approved; [ -f "$AW/units/03-edit/worker-after.tree" ] || fail "TST-013 준비: 시도의 tree 기록 없음"; echo broken > "$AW/units/03-edit/worker-after.tree"; unsupported "TST-013 시도 tree" units/03-edit/worker-after.tree
restore approved; kept="$(cd "$AW" && ls -d recovery/approved/*/results/01-core/retired)"; [ -f "$AW/$kept/worker-result.json" ] && [ -f "$AW/$kept/before.tree" ] || fail "TST-013 준비: 보관한 시도 기록 없음"
alter "$kept/worker-result.json" '.status = "x"'; unsupported "TST-013 보관한 시도 결과" "$kept/worker-result.json"
restore approved; : > "$AW/$kept/before.tree"; unsupported "TST-013 빈 보관 tree" "$kept/before.tree"
restore approved; mv "$AW/$kept/worker-before.tree" "$AW/$kept/worker-before.real"; ln -s worker-before.real "$AW/$kept/worker-before.tree"; unsupported "TST-013 링크인 보관 tree" "$kept/worker-before.tree"
# 픽스처의 실행이 만들지 않는 보관 위치 — 같은 바이트의 정상 기록은 호환, 깨진 것은 경로를 든다
restore approved; results="${kept%/01-core/retired}"; [ -f "$AW/$results/01-core/accepted-worker" ] || fail "TST-013 준비: 수용 표식 없음"
for dir in late-retired discarded/rid unused-before.ab12 late-unused.ab12 late-answers/answer-ev late-answers/initial-worker; do
  mkdir -p "$AW/$results/01-core/$dir" && cp "$AW/$kept/worker-before.tree" "$AW/$results/01-core/$dir/" || fail "TST-013 준비: $dir"
done
printf '%064d\nanswered-gap:ev:%064d:worker\n' 1 2 > "$AW/$results/01-core/late-retired/accepted-test-fix-01"
rebind; [ "$(says compatibility)" = compatible ] || fail "TST-013: 정상인 보관 기록을 지원하지 않는 형식으로 봄: $(says unsupported)"
keep archived
for record in late-retired/accepted-test-fix-01 discarded/rid/worker-before.tree unused-before.ab12/worker-before.tree late-unused.ab12/worker-before.tree late-answers/answer-ev/worker-before.tree late-answers/initial-worker/worker-before.tree; do
  restore archived; echo broken > "$AW/$results/01-core/$record"; unsupported "TST-013 보관 위치 $record" "$results/01-core/$record"
done
restore archived; echo x > "$AW/$kept/unknown.record"; unsupported "TST-013 판정 없는 기록" "$kept/unknown.record"
# 낡은 완료는 형식의 문제가 아니다 — 대상 버전이 다시 돌리거나 재검증한다
restore approved; alter units/03-edit/done.json '.spec_hash = "stale"'; rebind; [ "$(says compatibility)" = compatible ] || fail "TST-013: 낡은 완료를 지원하지 않는 형식으로 봄"
pass "TST-013: 읽지 못하는 기록은 이름을 들어 unsupported, 낡은 완료는 호환"

restore approved
tamper() { # 이름 버전-파일 문구 [jq-식] — jq 식이 없으면 빈 줄만 더한다
  local now; now="$(authority)"; cat "$2" > "$TMP/original"; chmod u+w "$2"
  if [ -n "${4:-}" ]; then jq "$4" "$TMP/original" > "$2"; else echo >> "$2"; fi
  rebind --apply; cat "$TMP/original" > "$2"; chmod u-w "$2"
  [ "$RC" = 1 ] && grep -q "$3" "$TMP/out" || fail "$1: '$3' 로 거부되지 않음(rc $RC)"
  untouched "$1" "$now"
}
tamper "TST-013 변조된 옛 manifest" "$A/release-manifest.json" RUNTIME_VERSION_INVALID
tamper "TST-013 변조된 새 manifest" "$B/release-manifest.json" RUNTIME_VERSION_INVALID '.files[0].sha256 = "0"'
tamper "TST-013 승인 뒤 바이트만 바뀐 새 manifest" "$B/release-manifest.json" ALLOW_RUNTIME_REBIND
tamper "TST-013 변조된 새 버전 파일" "$B/SKILL.md" RUNTIME_VERSION_INVALID
pass "TST-013: 옛·새 버전의 manifest 나 파일이 변조되면 거부한다"

held() { # 이름 문구 — 조회는 사유를, 적용은 보류(2)를 낸다
  local now; now="$(authority)"; rebind; [ "$RC" = 0 ] && says hold | grep -q "$2" || fail "$1: 조회에 보류 사유가 없음(rc $RC)"
  says rebind_id > "$TOKEN"; rebind --apply; [ "$RC" = 2 ] && grep -q "$2" "$TMP/out" && [ "$(bound)" = "$VA" ] && [ ! -s "$MOCK_LOG" ] || fail "$1: 보류되지 않음(rc $RC)"
  same "$1" "$now"
}
restore approved; mkdir -p "$AW/native-agent/requests"
jq -n --arg r "$AW/native-agent/requests/native-smoke.json" '{version:1, request_id:"native-smoke", request_path:$r, slot:"WORKER|02-make|worker", role:"WORKER"}' > "$AW/native-agent/pending.json"
jq '. + {state:"DISPATCHED", backend:"claude_native"}' "$AW/native-agent/pending.json" > "$AW/native-agent/requests/native-smoke.json"
held "TST-013 남은 native 요청" native-smoke; [ "$(says compatibility)$(jq -r .state "$AW/native-agent/requests/native-smoke.json")" = DISPATCHED ] || fail "TST-013: 요청 상태가 바뀜"
restore approved; echo '{"version":1,"key":"feature-worker","role":"WORKER","role_kind":"edit","state":"RUNNING"}' > "$AW/.session-feature-worker.codex-turn.json"; held "TST-013 진행 중 Codex 호출" 'codex-app-server.sh reconcile'
restore approved; mkdir -p "$AW/contract-change"; echo '{}' > "$AW/contract-change/txn.json"; held "TST-013 끝나지 않은 계약 변경" contract-change/txn.json
restore approved; mkdir -p "$AW/recovery/supersede/$id"; jq -n --arg id "$id" '{version:1, successor:$id, predecessor:"x", kind:"successor", steps:["VERIFIED"]}' > "$AW/recovery/supersede/$id/journal.json"; held "TST-013 끝나지 않은 세대 교체" recovery/supersede
restore approved; sleep 600 & PAUSED=$!; mkdir "$AW/.runner.lock"; echo "$PAUSED" > "$AW/.runner.lock/pid"; held "TST-013 도는 러너" "pid $PAUSED"
rebind; [ "$(says compatibility)" = unchecked ] || fail "TST-013: 러너가 도는 동안의 판정이 unchecked 가 아님"
kill "$PAUSED"; wait "$PAUSED" 2>/dev/null; PAUSED=""; approve "TST-013 죽은 러너의 잠금"; rebind --apply; completed "TST-013 죽은 러너의 잠금" "$before"
pass "TST-013: 남은 요청·진행 중 호출·끝나지 않은 변경·도는 러너는 해결 방법과 함께 보류되고, 죽은 러너의 잠금은 막지 않는다"

restore approved; ID="$id"
(cd "$PROJ" && FEATURE_SKILL_DEBUG_AT=rebind-LOCKED FEATURE_SKILL_DEBUG_HOOK="touch '$TMP/first'; while [ ! -e '$TMP/go' ]; do sleep 0.1; done" bash "$B/scripts/feature-skill.sh" rebind --feature f1 --apply) > "$TMP/one.log" 2>&1 < /dev/null & one=$!
for _ in $(seq 1 600); do [ ! -e "$TMP/first" ] || break; sleep 0.1; done; [ -e "$TMP/first" ] || fail "TST-013: 첫 재결속이 잠금에 이르지 않음"
rebind --apply; second="$RC"; grep -q '다른 재결속이 진행 중' "$TMP/out" || fail "TST-013: 두 번째 재결속이 거부되지 않음(rc $second)"
touch "$TMP/go"; RC=0; wait "$one" || RC=$?; [ "$second" = 1 ] || fail "TST-013: 두 번째 재결속의 종료 코드 $second"; completed "TST-013 동시 재결속" "$before"
pass "TST-013: 소유자가 살아 있는 동안 두 번째 재결속은 거부된다"

# 읽기 전용 예외는 --contract-impact 와 정확한 id 에만 있다
restore approved
exception() { run_in "$PROJ" env FEATURE_REBIND_CHECK="$1" bash "$B/scripts/${2}" "${@:3}"; }
exception "$id" feature-run.sh --feature f1 --contract-impact --json; [ "$RC" = 0 ] && grep -q '"rebind_check"' "$TMP/out" || fail "TST-013: 정확한 id 의 호환 검사가 막힘(rc $RC)"
for args in "" "--contract-show" "--reapprove" "--finalize"; do
  # shellcheck disable=SC2086 # 인자 문자열을 나눈다
  exception "$id" feature-run.sh --feature f1 $args; [ "$RC" = 1 ] && grep -q RUNTIME_BINDING_MISMATCH "$TMP/out" || fail "TST-013: 모드 '$args' 가 예외를 얻음(rc $RC)"
done
exception "$(printf '%064d' 1)" feature-run.sh --feature f1 --contract-impact --json; [ "$RC" = 1 ] && grep -q RUNTIME_BINDING_MISMATCH "$TMP/out" || fail "TST-013: 다른 id 가 예외를 얻음(rc $RC)"
run_in "$TREE" env CONTRACT_IMPACT=1 FEATURE_REBIND_CHECK="$id" bash "$B/scripts/consensus-loop.sh" impl; [ "$RC" = 1 ] && grep -q RUNTIME_BINDING_MISMATCH "$TMP/out" || fail "TST-013: 다른 스크립트가 환경 변수로 예외를 얻음(rc $RC)"
same "TST-013 예외" "$before"
run_in "$TREE" bash "$B/scripts/feature-skill.sh" rebind --feature f1; [ "$RC" = 1 ] && grep -qF "$PROJ" "$TMP/out" || fail "TST-013: worktree 안의 재결속을 거부하지 않음(rc $RC)"
run_in "$PROJ" bash "$PROJECT_SRC/.claude/skills/feature/scripts/feature-skill.sh" rebind --feature f1; [ "$RC" = 1 ] && grep -q REBIND_REFUSED "$TMP/out" || fail "TST-013: 설치되지 않은 사본이 대상이 됨(rc $RC)"
FEATURE=none rebind; [ "$RC" = 1 ] && grep -q runtime.json "$TMP/out" || fail "TST-013: 결속 없는 피처를 거부하지 않음(rc $RC)"
pass "TST-013: 결속 불일치의 예외는 읽기 전용 호환 검사와 정확한 id 에만 있고, 원본 밖·설치되지 않은 사본·결속 없는 피처는 거부된다"
smoke_case_done refuse; fi

if smoke_case journal; then
# ===== TST-013 중단과 재개 =====
before="$(authority)"; approve "TST-013"; keep approved; id="$ID"
switched() { case "$1" in opened|*LOCKED|*OLD_BINDING_KEPT) return 1 ;; esac; }
for point in opened $(for step in $ALL_STEPS; do echo "did-$step $step"; done); do
  restore approved
  FEATURE_SKILL_DEBUG_AT="rebind-$point" FEATURE_SKILL_DEBUG_HOOK='kill -9 $$' rebind --apply
  [ "$RC" = 137 ] || fail "TST-013 $point: 그 지점에서 끝나지 않음(rc $RC)"
  if switched "$point"; then want="$VB"; else want="$VA"; fi
  [ "$(bound)" = "$want" ] || fail "TST-013 $point: 결속이 $(bound)"
  case "$point" in opened|did-LOCK_RELEASED|LOCK_RELEASED) ;; *) [ -d "$AW/.runner.lock" ] && [ ! -e "$AW/.runner.lock/pid" ] || fail "TST-013 $point: 재결속의 잠금이 남지 않음" ;; esac
  same "TST-013 $point" "$before"
  if [ "$point" != LOCK_RELEASED ]; then
    for args in "" "--contract-impact" "--finalize"; do
      # shellcheck disable=SC2086 # 인자 문자열을 나눈다
      run_in "$PROJ" bash "$B/scripts/feature-run.sh" --feature f1 $args
      [ "$RC" = 1 ] && grep -q RUNTIME_REBIND_INCOMPLETE "$TMP/out" && grep -q -- 'rebind --feature f1 --apply' "$TMP/out" && [ ! -s "$MOCK_LOG" ] || fail "TST-013 $point: 끝나기 전에 새 러너('$args')가 시작함(rc $RC)"
    done
    rebind; [ "$RC" = 0 ] && says hold | grep -q "$id" || fail "TST-013 $point: 조회가 끝나지 않은 재결속을 알리지 않음(rc $RC)"
  fi
  if switched "$point"; then run_in "$PROJ" bash "$A/scripts/feature-run.sh" --feature f1; [ "$RC" = 1 ] && grep -q RUNTIME_BINDING_MISMATCH "$TMP/out" || fail "TST-013 $point: 옛 러너가 결속 불일치로 멈추지 않음(rc $RC)"; fi
  same "TST-013 $point 거부 뒤" "$before"
  rebind --apply; completed "TST-013 $point 재개" "$before"
done
pass "TST-013: 저널 열기와 일곱 단계의 앞뒤 열다섯 지점의 강제 종료 — 그 사이 새·옛 러너는 시작하지 않고, 같은 명령이 이어서 끝낸다"
run; [ "$RC" = 0 ] && [ "$(models)" = 'reviewer|full-test' ] || fail "TST-013: 재개로 끝낸 피처가 DONE 에 이르지 않음($RC·$(reason)): $(models)"
pass "TST-013: 재개로 끝낸 피처도 중복 호출 없이 DONE"

for point in OLD_BINDING_KEPT BINDING_SWITCHED; do
  restore approved; FEATURE_SKILL_DEBUG_AT="rebind-$point" FEATURE_SKILL_DEBUG_HOOK='kill -9 $$' rebind --apply; now="$(bound)"
  cp "$AW/units/02-make/done.json" "$TMP/record"; echo >> "$AW/units/02-make/done.json"
  for _ in 1 2; do rebind --apply; [ "$RC" = 2 ] && grep -q 'units/02-make/done.json' "$TMP/out" && [ "$(bound)" = "$now" ] && [ -d "$AW/.runner.lock" ] || fail "TST-013 $point 뒤 바뀐 기록: 그 파일을 들어 머무르지 않음(rc $RC)"; done
  cat "$TMP/record" > "$AW/units/02-make/done.json"; rebind --apply; completed "TST-013 $point 뒤 되돌린 기록" "$before"
  restore approved; FEATURE_SKILL_DEBUG_AT="rebind-$point" FEATURE_SKILL_DEBUG_HOOK='kill -9 $$' rebind --apply; now="$(bound)"
  echo added > "$AW/units/02-make/added.note"
  rebind --apply; [ "$RC" = 2 ] && grep -q 'units/02-make/added.note' "$TMP/out" && [ "$(bound)" = "$now" ] && [ -d "$AW/.runner.lock" ] || fail "TST-013 $point 뒤 생긴 파일: 그 파일을 들어 머무르지 않음(rc $RC)"
  mv "$AW/units/02-make/added.note" "$TMP/added.note"; rebind --apply; completed "TST-013 $point 뒤 생긴 파일을 치운 재개" "$before"
done
restore approved; FEATURE_SKILL_DEBUG_AT=rebind-VERIFIED FEATURE_SKILL_DEBUG_HOOK='kill -9 $$' rebind --apply; printf '%064d\n' 1 > "$TOKEN"; rebind --apply
[ "$RC" = 1 ] && [ "$(cat "$TOKEN")" != "$id" ] && [ -d "$AW/.runner.lock" ] || fail "TST-013: 다른 id 의 승인이 끝나지 않은 재결속에 쓰임(rc $RC)"
printf '%s\n' "$id" > "$TOKEN"; rebind --apply; completed "TST-013 승인을 되돌린 재개" "$before"
restore approved; fake="$TMP/no-ps"; mkdir -p "$fake"; printf '#!/bin/sh\ncase " $* " in *" -axo "*) exit 1;; esac\nexec /bin/ps "$@"\n' > "$fake/ps"; chmod +x "$fake/ps"
PATH="$fake:$PATH" rebind --apply; [ "$RC" = 2 ] && [ -d "$AW/.runner.lock" ] && [ "$(jq -r '.steps[-1]' "$(journal)")" = VERIFIED ] || fail "TST-013: ps 가 실패했는데 옛 러너가 없다고 봄(rc $RC)"
rebind --apply; completed "TST-013 ps 복구 뒤" "$before"
pass "TST-013: 바뀐 기록·다른 승인·실패한 ps 에서는 단계와 잠금을 지킨 채 머무르고, 까닭이 없어지면 이어서 끝낸다"
smoke_case_done journal; fi

if smoke_case runners; then
# ===== TST-013 결속을 확인하고 잠금 앞에서 멈춘 옛 러너 =====
before="$(authority)"; approve "TST-013"; keep approved
mkdir() { # 러너 잠금을 만들기 직전에 멈춘다 — 옛 버전의 파일은 고치지 않는다
  case "$*" in *.runner.lock) [ -z "${PAUSE_AT:-}" ] || { echo "$$" > "$PAUSE_AT.pid"; while [ ! -e "$PAUSE_AT.go" ]; do sleep 0.1; done; } ;; esac
  command mkdir "$@"
}
export -f mkdir
relative="../../user/store/versions/$VA/scripts/feature-run.sh"
for form in absolute relative feature-skill; do
  restore approved; PAUSE="$TMP/pause-$form"
  case "$form" in
    absolute) launch=(bash "$A/scripts/feature-run.sh") ;;
    relative) launch=(bash "$relative") ;;
    feature-skill) launch=(bash "$LAUNCHER" run) ;;
  esac
  (cd "$PROJ" && PAUSE_AT="$PAUSE" exec "${launch[@]}" --feature f1) > "$TMP/old-$form.log" 2>&1 < /dev/null & old=$!
  for _ in $(seq 1 600); do [ ! -s "$PAUSE.pid" ] || break; sleep 0.1; done
  PAUSED="$(cat "$PAUSE.pid" 2>/dev/null)"; [ -n "$PAUSED" ] && kill -0 "$PAUSED" || fail "TST-013 $form: 옛 러너가 잠금 앞에서 멈추지 않음: $(tail -3 "$TMP/old-$form.log")"
  # 전환 직후에 죽은 재결속을 다시 실행한다
  FEATURE_SKILL_DEBUG_AT=rebind-BINDING_SWITCHED FEATURE_SKILL_DEBUG_HOOK='kill -9 $$' rebind --apply; [ "$RC" = 137 ] && [ "$(bound)" = "$VB" ] || fail "TST-013 $form: 전환 직후의 종료가 아님(rc $RC)"
  for _ in 1 2; do
    rebind --apply
    [ "$RC" = 2 ] && [ "$(jq -r '.steps[-1]' "$(journal)")" = VERIFIED ] && [ -d "$AW/.runner.lock" ] && [ ! -e "$AW/.runner.lock/pid" ] || fail "TST-013 $form: 옛 러너가 살아 있는데 재결속이 진행됨(rc $RC)"
    if [ "$(uname -s)" = Darwin ]; then grep -E "pid $PAUSED \(현재 디렉터리 $TREE\)" "$TMP/out" | grep -q feature-run.sh || fail "TST-013 $form: 멈춘 옛 러너를 pid 와 이름으로 알리지 않음"; fi
  done
  same "TST-013 $form 보류" "$before"
  : > "$MOCK_LOG"; touch "$PAUSE.go"; RC=0; wait "$old" || RC=$?; PAUSED=""
  [ "$RC" = 1 ] && grep -q '러너가 이미 실행 중' "$TMP/old-$form.log" && [ ! -s "$MOCK_LOG" ] && [ ! -e "$AW/.runner.lock/pid" ] || fail "TST-013 $form: 옛 러너가 잠금을 얻음(rc $RC): $(tail -3 "$TMP/old-$form.log")"
  same "TST-013 $form 옛 러너가 끝난 뒤" "$before"
  rebind --apply; completed "TST-013 $form" "$before"
  if [ "$(uname -s)" = Darwin ]; then pass "TST-013 $form: 멈춘 옛 러너를 pid 와 이름으로 알리고, 그 러너는 잠금을 얻지 못한 채 아무것도 쓰지 않고 끝난다"
  else echo "[SMOKE UNVERIFIED] TST-013 $form: 이 운영체제($(uname -s))에서는 옛 러너의 식별을 확인한 것으로 치지 않는다 — 보류와 잠금만 확인했다"; fi
done
smoke_case_done runners; fi

if smoke_case worker; then
# ===== TST-012 재결속 뒤의 워커 세션 =====
LEDGER="$AW/.session-feature-worker.codex.json"
session() { jq -r "$1" "$AW/worker-session.json"; }
rebound() { # 이름 — 승인해 재결속하고 옛 세션 기록의 사본을 남긴다
  approve "$1"; rebind --apply; [ "$RC" = 0 ] && [ "$(bound)" = "$VB" ] || fail "$1: 재결속 실패(rc $RC)"
  [ "$(session '"\(.generation) \(.session_bound)"')" = '1 true' ] && [ -f "$LEDGER" ] || fail "$1 준비: 옛 버전에서 시작한 워커 세션이 아님: $(session .)"
  cp "$LEDGER" "$TMP/old-ledger"; cp "$AW/worker-session.json" "$TMP/old-session"
}
renewed() { # 이름 이관-기록의 jq 조건 — 새 세대에서 부른 새 세션, 바이트 그대로인 옛 기록
  [ "$(session .generation)" = 2 ] && [ "$(session .contract_fingerprint)" != "$(jq -r .contract_fingerprint "$TMP/old-session")" ] && [ "$(cat "$MOCK_STATE/last-session")" = fresh ] || fail "$1: 새 세대의 새 세션이 아님: $(session .)"
  jq -e --arg fp "$(session .contract_fingerprint)" ".generation == 2 and .contract_fingerprint == \$fp and $2" "$AW/worker-handoff.json" >/dev/null || fail "$1: 이관 기록이 다름: $(cat "$AW/worker-handoff.json")"
  cmp -s "$LEDGER.gen1" "$TMP/old-ledger" && cmp -s "$AW/worker-session.json.gen1" "$TMP/old-session" && ! cmp -s "$LEDGER" "$TMP/old-ledger" || fail "$1: 옛 세션 기록이 그대로 보관되지 않음"
}
mismatched() { # 이름 — 워커 없이 WORKER_SESSION_MISMATCH, 세션 기록 그대로
  run; [ "$RC" = 2 ] && [ "$(reason)" = WORKER_SESSION_MISMATCH ] && ! models | grep -q worker || fail "$1: 워커 없는 WORKER_SESSION_MISMATCH 가 아님($RC·$(reason)): $(models)"
  cmp -s "$LEDGER" "$TMP/old-ledger" && [ ! -e "$LEDGER.gen1" ] && [ ! -e "$AW/worker-handoff.json" ] && [ "$(session .generation)" = 1 ] || fail "$1: 세션 기록이 바뀜"
}
rebound "TST-012 최종 수정"; keep final-rebound
: > "$MOCK_STATE/fail-test"; : > "$MOCK_STATE/mutate-test"
run
[ "$RC" = 2 ] && [ "$(reason)" = WORKER_SESSION_MISMATCH ] && [ "$(models)" = 'reviewer|full-test' ] \
  && [ "$(jq -r .test_retries "$AW/run-state.json")" = 0 ] && [ "$(session .generation)" = 1 ] \
  && cmp -s "$LEDGER" "$TMP/old-ledger" && [ ! -e "$LEDGER.gen1" ] && [ ! -e "$AW/worker-handoff.json" ] \
  || fail "TST-012 수정하는 TEST_CMD: 미승인 tree 를 이관하거나 호출 전 수정 한도를 소모함($RC·$(reason)): $(models)"
rm "$MOCK_STATE/mutate-test"; restore final-rebound
pass "TST-012: TEST_CMD 가 바꾼 미승인 tree 는 재결속 후 첫 verify-fix 근거가 아니며 원장·세대·수정 한도를 지킨다"
: > "$MOCK_STATE/fail-test"; echo 'mv "$MOCK_STATE/fail-test" "$MOCK_STATE/passed-test"; echo fixed >> src/a.txt' > "$MOCK_STATE/work-.sh"
run; [ "$RC" = 0 ] && [ "$(jq -r .status "$AW/run-state.json")" = DONE ] && [ "$(models)" = 'reviewer|full-test|worker |reviewer|full-test' ] || fail "TST-012 최종 수정: DONE 에 이르지 않음($RC·$(reason)): $(models)"
renewed "TST-012 최종 수정" '.version == 2 and .next_site == "verify-fix" and .source_evidence.kind == "approval"'
pass "TST-012: 모든 unit 이 끝난 피처도 최종 수정 워커를 새 세대의 세션으로 부른다"

mv "$W" "$TMP/states/finished" && mkdir -p "$W" || fail "새 프로젝트 자리 준비 실패"
stopped_feature 05-last
rebound "TST-012 미완료 unit"; keep rebound
usage="$(cat "$AW/usage.jsonl")"; done01="$(shasum -a 256 < "$AW/units/01-core/done.json")"; generation="$(jq -r .approval_id "$AW/recovery/active.json")"
run; [ "$RC" = 0 ] && [ "$(jq -r .status "$AW/run-state.json")" = DONE ] && [ "$(models)" = 'worker 05-last|reviewer|full-test' ] || fail "TST-012 미완료 unit: DONE 에 이르지 않음($RC·$(reason)): $(models)"
renewed "TST-012 미완료 unit" '.version == 1 and .next_unit == "05-last" and .last_completed_unit == "01-core"'
[ "$(head -n "$(wc -l <<< "$usage")" "$AW/usage.jsonl")" = "$usage" ] && [ "$(shasum -a 256 < "$AW/units/01-core/done.json")" = "$done01" ] && [ -f "$AW/recovery/approved/$generation/finished" ] || fail "TST-012 미완료 unit: 사용량·완료 unit·복구 세대를 이어받지 않음"
pass "TST-012: 미완료 unit 이 남은 피처는 옛 세션 기록을 그대로 보관하고 새 세대의 세션으로 DONE"

restore rebound; jq '.contract_fingerprint = "unexplained"' "$AW/worker-session.json" > "$TMP/altered" && cat "$TMP/altered" > "$AW/worker-session.json"; mismatched "TST-012 설명되지 않는 지문"
manage "$LAUNCHER" update --source "$SOURCE" --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" new > "$TMP/out" 2>&1 || fail "기본 버전을 새 버전으로 바꾸지 못함"   # 옛 버전이 없어도 명령이 돌게
restore rebound; mv "$A" "$A.away"; mismatched "TST-012 없는 옛 버전"; mv "$A.away" "$A"
run; [ "$RC" = 0 ] && [ "$(models)" = 'worker 05-last|reviewer|full-test' ] || fail "TST-012: 옛 버전을 되돌린 뒤 이어지지 않음(${RC}·$(reason)): $(models)"
pass "TST-012: 재결속으로 설명되지 않는 지문과 설치에 없는 옛 버전은 워커 없이 WORKER_SESSION_MISMATCH 로 멈춘다"
smoke_case_done worker; fi
echo "smoke-runtime-rebind: 모두 통과"
