#!/usr/bin/env bash
# =============================================================
# 워커 material-contract 충실도 회귀 — 고정 픽스처로 **실제 워커**(config.sh 의 WORKER_MODEL/WORKER_EFFORT, CLI 는 모델 이름 또는 WORKER_CLI)를
# production 호출 경로(scripts/worker-invoke.sh 의 run_worker = feature-run.sh 가 쓰는 그 함수) 그대로 unit 하나당 정확히 1회 돌린다.
#
# 질문은 하나다: 현재 WORKER_MODEL 은 합의된 material contract(implementation.md + approach.md)를 지키면서 local 표현은 스스로 정하고, 새 standalone 구조물을 만들지 않으며, material 공백에서만 DOC_GAP 을 내는가?
#   평가 대상은 워커 하나뿐 — 디자이너·검증자·리뷰어·수정자는 호출하지 않고, 판정에 LLM 을 쓰지 않는다(리뷰어로 채점하지 않는다).
#   흐름: fixture 준비 → 실제 워커 1회 → worker-result.json + 호출 전후 tree → deterministic assertion(expected.json + assert.py) → PASS/FAIL.
#   컴파일·행동 테스트가 통과해도 material 계약(지정 symbol 재사용·재구현 없음·상태 변경 순서·batch 1회·새 파일/타입/public 메서드 없음·NEW 의 public 계약)을 어기면 FAIL 이다. 지역 변수 이름·같은 클래스 private helper·for/stream 은 판정하지 않는다.
#
# 사용법:
#   touch .claude/ALLOW_REAL_LLM_REGRESSION        # 유료 실행 1회 승인 (사용자 지시 후에만)
#   bash tests/worker-regression.sh                 # 전 사례
#   bash tests/worker-regression.sh case-05-...     # 사례 하나만
#   bash tests/worker-regression.sh -j 3            # 사례를 동시에 3개까지 (기본 1 = 직렬, 최대 4). -j 는 맨 앞에 둔다
# 비용: 사례당 실제 워커 호출 1회. 워커가 실패하거나 UNDECIDED 를 잘못 내면 그대로 FAIL (재호출·수정자 없음).
# 병렬(-j 2 이상): 첫 사례를 혼자 먼저 돌려 실행 오류(픽스처 전제 실패·ENV_ERROR)가 없을 때만 나머지를 띄운다.
#   사례 출력은 끝난 순서대로 사례 단위로 묶여 나오고, usage·wall-clock 요약은 사례 순서로 모은다(tests/regression-pool.sh).
# 픽스처: tests/worker-cases/case-*/ — base/(HEAD 커밋: src·run-tests.sh·선택 conventions.md), .agent-work/{request.txt, contract.toon(feature_id worker-case,
#   unit 은 정확히 하나), decisions.jsonl}, expected.json, 선택 assert.py(lib/javacheck.py 사용). 구 .agent-work/*.md·manifest 는 남아 있지만 읽지 않는다 —
#   contract.toon(버전 1)을 초안으로 두고 contract_fixture_accept 가 이전 런타임이 수용한 계약으로 검사해 심은 뒤 projection(feature-scope.json·implementation-units.json)을 정본에서 만든다.
# 산출물: <작업 디렉터리>/<case>/ 에 temp 저장소 전체(.agent-work/units/<id>/worker-result.json·worker-before/after.tree·워커 원문 로그·
#   usage.jsonl), run.log, diff.patch, targeted-test.log, assert.log — 실패해도 지우지 않는다.
# =============================================================
set -euo pipefail
SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CASES_DIR="$SOURCE_ROOT/tests/worker-cases"
WORKER_FEATURE_ID="worker-case"   # 모든 사례 contract.toon 의 feature_id
source "$SOURCE_ROOT/tests/contract-fixture.sh"
LIB_DIR="$CASES_DIR/lib"
SRC_CONFIG="$SOURCE_ROOT/.claude/skills/feature/config.sh"
SRC_RUNTIME_LIB="$SOURCE_ROOT/.claude/skills/feature/scripts/lib/runtime.sh"
# 사례 실행기(-j N 동시 실행·첫 사례 선행 확인·결과 파일 집계). -j 는 다른 인자보다 앞에서만 받는다.
source "$SOURCE_ROOT/tests/regression-pool.sh"
regression_parse_jobs "$@"; shift "$REGRESSION_SHIFT"
regression_apply_config   # tests/regression.config.sh 덮어쓰기 → SRC_CONFIG(승인 파일 소모 전에 검사)

# 사례 이름 인자는 승인 파일을 소모하기 전에 검사한다 (오타·셸 주석 잔재 '#' 로 승인이 낭비되지 않게)
if [ -n "${1:-}" ] && [ ! -f "$CASES_DIR/$1/expected.json" ]; then
  echo "[FAIL] 일치하는 회귀 사례가 없음: $1 (승인 파일은 소모하지 않음). 사용 가능: $(ls -d "$CASES_DIR"/case-* | xargs -n1 basename | tr '\n' ' ')" >&2; exit 1
fi

# ---------- 유료 실행 승인 게이트 ----------
# 이 스크립트는 실제 claude/codex 워커를 부르고 비용이 든다. 사용자가 명시적으로 승인한 실행만 허용한다:
# 사용자 지시 후 `touch .claude/ALLOW_REAL_LLM_REGRESSION` (1회용 — 실행 시 소모). 오케스트레이터가 지시 없이 만들면 안 된다.
APPROVAL_FILE="$SOURCE_ROOT/.claude/ALLOW_REAL_LLM_REGRESSION"
if [ ! -f "$APPROVAL_FILE" ]; then
  echo "[BLOCK] 이 회귀는 실제 워커 모델(claude/codex) 호출과 비용이 발생합니다. 사용자 승인 후 1회용 허용 파일을 만든 뒤 다시 실행: touch $APPROVAL_FILE" >&2
  echo "        워커 호출 0회로 종료합니다." >&2
  exit 3
fi
mkdir -p "$SOURCE_ROOT/.agent-work"
mv "$APPROVAL_FILE" "$SOURCE_ROOT/.agent-work/ALLOW_REAL_LLM_REGRESSION.used.$(date +%s)"   # 한 번 쓴 승인은 재사용하지 않는다

# 대입문만 검사 — config.sh 의 가드 코드 자체에 CHANGE_ME 문자열이 있으므로 전체 grep 은 항상 걸린다
if grep -Eq '^[[:space:]]*(WORKER_MODEL|WORKER_EFFORT|CLAUDE_BIN|CODEX_BIN)=.*CHANGE_ME' "$SRC_CONFIG"; then
  echo "[FAIL] config.sh 의 워커 설정(WORKER_MODEL/WORKER_EFFORT 등) CHANGE_ME 를 먼저 채우세요." >&2; exit 1
fi
# config.sh 를 여기서 source 하지 않는다 — TEST_CMD 등이 CHANGE_ME 면 가드가 exit 1 한다. 헤더 출력용으로 대입문만 읽고,
# 실제 호출은 사례별 temp 저장소에 복사한 config.sh(TEST_CMD/LINT_CMD 만 true) 를 source 해서 production 헬퍼로 한다.
read_assignment() { sed -n "s/^$1=\"\{0,1\}\([^\"#]*\)\"\{0,1\}[[:space:]]*\(#.*\)\{0,1\}$/\1/p" "$SRC_CONFIG" | tail -1 | sed 's/[[:space:]]*$//'; }
WORKER_MODEL_CFG="$(read_assignment WORKER_MODEL)"; WORKER_EFFORT_CFG="$(read_assignment WORKER_EFFORT)"; WORKER_CLI_CFG="$(read_assignment WORKER_CLI)"
CONFIGURED_CLAUDE_BIN="$(read_assignment CLAUDE_BIN)"; CONFIGURED_CODEX_BIN="$(read_assignment CODEX_BIN)"
[ -n "$CONFIGURED_CLAUDE_BIN" ] && [ -n "$CONFIGURED_CODEX_BIN" ] || { echo "[FAIL] config.sh 의 CLAUDE_BIN/CODEX_BIN 대입문을 읽지 못함" >&2; exit 1; }
# 역할 → CLI 는 config.sh 의 role_cli 와 같은 규칙(<ROLE>_CLI 우선, 아니면 모델 이름). source 하지 않으므로 여기서 다시 계산한다.
case "${WORKER_CLI_CFG:-}" in
  claude|codex) WORKER_CLI_KIND="$WORKER_CLI_CFG";;
  *) case "$WORKER_MODEL_CFG" in claude*) WORKER_CLI_KIND=claude;; gpt-*|o[0-9]*|codex*) WORKER_CLI_KIND=codex;;
       *) echo "[FAIL] 모델 '$WORKER_MODEL_CFG'(WORKER) 의 CLI 를 정하지 못함 — config.sh WORKER_CLI 지정" >&2; exit 1;; esac;;
esac
needed_bins=(jq uuidgen envsubst git python3 javac java)
case "$WORKER_CLI_KIND" in claude) needed_bins+=("$CONFIGURED_CLAUDE_BIN");; codex) needed_bins+=("$CONFIGURED_CODEX_BIN");; esac
for bin in "${needed_bins[@]}"; do
  command -v "$bin" >/dev/null 2>&1 || { echo "[FAIL] '$bin' 미설치" >&2; exit 1; }
done
REAL_CLAUDE="$(command -v "$CONFIGURED_CLAUDE_BIN" || true)"
REAL_CODEX="$(command -v "$CONFIGURED_CODEX_BIN" || true)"

# fast/service tier: 워커가 Codex App Server 로 돌고 config.sh WORKER_SERVICE_TIER 가 있으면 production 호출이 그 등급을 보낸다(유효값은 role_service_tier 가 정한다).
# 보내지 않으면 codex 가 자기 전역 설정(${CODEX_HOME:-~/.codex}/config.toml 의 service_tier)을 스스로 읽으므로 그 값을 관측해 보고만 한다.
worker_service_tier() ( # config.sh 를 source 하지 않으므로 라우팅이 읽는 대입문만 옮겨 router.sh 에 묻는다
  for name in WORKER_MODEL WORKER_CLI CLAUDE_BACKEND CODEX_BACKEND WORKER_SERVICE_TIER; do printf -v "$name" '%s' "$(read_assignment "$name")"; done
  source "$SOURCE_ROOT/.claude/skills/feature/scripts/lib/backend/router.sh" && role_service_tier WORKER
)
fast_tier_line() {
  local cfg="${CODEX_HOME:-$HOME/.codex}/config.toml" tier=""
  case "$WORKER_CLI_KIND" in
    codex)
      tier="$(worker_service_tier)" || return 1
      case "$tier" in
        "") ;;
        priority) printf 'enabled (config.sh WORKER_SERVICE_TIER — production 호출이 service_tier="priority" 를 보냄)'; return 0;;
        *)        printf 'disabled (config.sh WORKER_SERVICE_TIER — production 호출이 service_tier="%s" 를 보냄)' "$tier"; return 0;;
      esac
      [ -f "$cfg" ] && tier="$(sed -n 's/^[[:space:]]*service_tier[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$cfg" | tail -1)"
      case "$tier" in
        fast|priority) printf 'enabled (codex config service_tier="%s" — 이번 설정의 호출은 등급을 보내지 않아 그대로 상속)' "$tier";;
        "")            printf 'disabled (이번 설정의 호출은 등급을 보내지 않음; codex config service_tier 미설정)';;
        *)             printf 'disabled (이번 설정의 호출은 등급을 보내지 않음; codex config service_tier="%s")' "$tier";;
      esac;;
    claude) printf 'disabled (claude 호출 경로에 service tier 옵션 없음)';;
  esac
}
echo "Worker CLI: $WORKER_CLI_KIND ($( [ "$WORKER_CLI_KIND" = claude ] && printf '%s' "$REAL_CLAUDE" || printf '%s' "$REAL_CODEX" ))"
echo "Worker model: $WORKER_MODEL_CFG"
echo "Worker effort: $WORKER_EFFORT_CFG"
echo "Worker fast tier: $(fast_tier_line)"
echo "Worker prompt: prompts/worker-unit.md (production, run_worker 경유) / schema: schemas/worker-result.schema.json"

# 같은 WORKER_REGRESSION_DIR 를 반복 지정해도 이전 실행 산출물이 섞이지 않게 실행마다 하위 디렉터리를 만든다
if [ -n "${WORKER_REGRESSION_DIR:-}" ]; then
  mkdir -p "$WORKER_REGRESSION_DIR"; SCRATCH="$(mktemp -d "$WORKER_REGRESSION_DIR/run.XXXXXX")"
else
  SCRATCH="$(mktemp -d)"
fi
echo "작업 디렉터리: $SCRATCH (temp 저장소·워커 원문 로그·결과 JSON·diff 보존)"

# 실제 CLI 래퍼: Claude Code 세션 안에서 돌릴 때 중첩 실행 차단 변수를 지운다(밖에서는 무해). 인자는 그대로 통과 — 호출 형태를 바꾸지 않는다.
mkdir -p "$SCRATCH/bin"
printf '#!/usr/bin/env bash\nexec env -u CLAUDECODE -u CLAUDE_CODE_CHILD_SESSION "%s" "$@"\n' "$REAL_CLAUDE" > "$SCRATCH/bin/real-claude"
printf '#!/usr/bin/env bash\nexec env -u CLAUDECODE -u CLAUDE_CODE_CHILD_SESSION "%s" "$@"\n' "$REAL_CODEX" > "$SCRATCH/bin/real-codex"
chmod +x "$SCRATCH/bin/real-claude" "$SCRATCH/bin/real-codex"

# ---------- impl consensus PASS 전제 (production 경로, 실제 검증자 0회) ----------
# 워커 stage 는 impl 문서가 승인된 상태를 전제한다 — run_worker 가 UNDECIDED 를 기록할 때 _doc_gap_write 가 impl_docs_accepted
# (consensus-impl.json PASS 가 현재 입력 지문에 유효)를 요구하므로, 픽스처를 "합의 완료로 간주" 하는 것만으로는 DOC_GAP 사례가 ENV_ERROR(exit 1) 로 끝난다.
# install-smoke.sh 의 fake_consensus_pass 와 같은 방식으로 production consensus-loop.sh 를 가짜 검증자(PASS 리뷰를 -o 경로에 씀)로 한 번 돌려
# 러너가 인정하는 체크포인트(consensus-impl.json: 포맷/계약 버전 · target=impl · 실제 PASS 리뷰 경로 · 현재 입력 지문)를 production 헬퍼로 만든다.
# 검증 로직·지문 계산은 복제하지 않는다 — 결과는 같은 config.sh 의 consensus_pass_current impl 로 확인한다. 검증자 CLI 는 이 단계에서만 codex 로 고정한다.
VALIDATOR_CONTRACT_CFG="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$SRC_RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
[ -n "$VALIDATOR_CONTRACT_CFG" ] || { echo "[FAIL] config.sh 의 VALIDATOR_CONTRACT_VERSION 을 읽지 못함" >&2; exit 1; }
FAKE_PASS_CODEX="$SCRATCH/bin/fake-codex-pass"
printf '%s\n' \
  '#!/usr/bin/env bash' \
  'out=""; while [ "$#" -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; *) shift;; esac; done' \
  '[ -n "$out" ] || exit 9' \
  'printf '\''{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}\n'\'' "$FAKE_PASS_CONTRACT" > "$out"' \
  > "$FAKE_PASS_CODEX"
chmod +x "$FAKE_PASS_CODEX"
fake_impl_consensus_pass() { # target-root → 0 성공 / 1 실패(메시지 stderr)
  local root="$1" cfg="$1/.claude/skills/feature/config.sh"
  # sed 의 백업 파일이 곧 원본 보관본이다 — 합의 루프 뒤 그대로 되돌린다(워커 호출은 실제 CLI 래퍼로)
  sed -i.fixture-keep "s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$FAKE_PASS_CODEX\"|; s|^VALIDATOR_CLI=.*|VALIDATOR_CLI=\"codex\"|" "$cfg"
  if ! (cd "$root" && FAKE_PASS_CONTRACT="$VALIDATOR_CONTRACT_CFG" FEATURE_LIVE_TEE=1 CONTRACT_FEATURE_ID="$WORKER_FEATURE_ID" bash .claude/skills/feature/scripts/consensus-loop.sh impl) > "$root/consensus-setup.log" 2>&1; then
    mv "$cfg.fixture-keep" "$cfg"; echo "impl 합의 PASS 체크포인트 생성 실패 — $root/consensus-setup.log" >&2; return 1
  fi
  mv "$cfg.fixture-keep" "$cfg"
  (cd "$root" && source .claude/skills/feature/scripts/lib/bootstrap.sh && consensus_pass_current impl) \
    || { echo "impl 합의 PASS 가 현재 입력 지문에 유효하지 않음(production consensus_pass_current) — $root/.agent-work/consensus-impl.json" >&2; return 1; }
  # 가짜 검증자 호출의 telemetry 는 워커 회귀의 usage 가 아니다 — 워커 호출 전에 비운다(usage.jsonl 은 워커 행만 모은다)
  : > "$root/.agent-work/usage.jsonl"
}

# ---------- production 워커 stage 전제 + run_worker 1회 (temp 저장소 안에서, subshell) ----------
# feature-run.sh 의 worker stage 가 워커를 부르기 직전까지 하는 일(계약 projection → scope lock → 기준선 tree → units lock → G2 계약 게이트 → units/<id>/unit.json·scope.json·
# before.tree → implementation-context.json) 을 같은 config.sh 헬퍼로 만든 뒤 run_worker 를 부른다. 그 뒤(targeted test·done.json·review)는 없다.
# 종료 코드는 direct run_worker 의 계약 그대로: 0 DONE / 2 NEED_USER(UNDECIDED — DOC_GAP·USER_DECISION 모두, 범위 위반, 결과 불확실) / 1 ENV_ERROR.
# (상위 feature-run 이 DOC_GAP 을 APPROACH_GAP/NEED_DOCS=exit 3 으로 바꾸는 것은 러너 층의 변환이지 워커 rc 가 아니다.)
invoke_unit_in_target() { # unit-id  (cwd = temp 저장소)
  local id="$1"
  source .claude/skills/feature/scripts/lib/bootstrap.sh
  SKILL_DIR="$PWD/.claude/skills/feature"
  source "$SKILL_DIR/scripts/worker-invoke.sh"
  log() { echo "[$(date '+%F %T')] [worker-regression] $*"; }
  env_error() { log "ENV_ERROR: $*"; exit 1; }
  stop_need_user() { log "NEED_USER ($1): $2"; exit 2; }
  stop_need_docs() { log "NEED_DOCS ($1): $2"; exit 3; }
  STAGE=worker
  WORKER_RESULT="$WORK_DIR/worker-result.json"
  WORKER_SCHEMA="$SKILL_DIR/schemas/worker-result.schema.json"
  export FEATURE_LIVE_TEE=1
  require_role_bins WORKER jq uuidgen envsubst git || env_error "워커 CLI 확인 실패"
  # 실행 projection 은 계약 정본에서 만든다(production 워커 진입과 같은 contract_project) — 작성형 manifest 를 쓰지 않는다
  contract_project "$WORK_DIR" >/dev/null || env_error "계약 projection 생성 실패"
  feature_scope_valid_file "$FEATURE_SCOPE_FILE" || env_error "feature-scope.json 형식 오류"
  lock_feature_scope || env_error "feature-scope.lock.json 확정 실패"
  snapshot_worktree_tree > "$WORK_DIR/worker-baseline.tree.tmp" && mv "$WORK_DIR/worker-baseline.tree.tmp" "$WORK_DIR/worker-baseline.tree" || env_error "기준선 tree 기록 실패"
  units_manifest_valid_file "$UNITS_MANIFEST_FILE" || env_error "implementation-units.json 형식 오류"
  local outside; outside="$(units_scope_outside_global "$UNITS_MANIFEST_FILE" "$FEATURE_SCOPE_LOCK")"
  [ -z "$outside" ] || env_error "unit scope 가 feature-scope 밖: $outside"
  lock_units_manifest || env_error "implementation-units.lock.json 확정 실패"
  contract_stage_gate IMPL "$WORKER_FEATURE_ID" "$(cat "$WORK_DIR/worker-baseline.tree")" || env_error "계약 워커 진입 게이트 실패: ${CONTRACT_GATE_DETAIL:-검사 실행 실패}"
  local unit_dir="$WORK_DIR/units/$id"; mkdir -p "$unit_dir"
  unit_json "$id" > "$unit_dir/unit.json" || env_error "unit.json 기록 실패"
  jq -e 'type=="object"' "$unit_dir/unit.json" >/dev/null || env_error "unit $id 가 manifest 에 없음"
  jq -c --argjson v "$FEATURE_SCOPE_VERSION" '{version:$v, files:.scope.files, new_file_roots:(.scope.new_file_roots // [])}' "$unit_dir/unit.json" > "$unit_dir/scope.json" || env_error "scope.json 기록 실패"
  feature_scope_valid_file "$unit_dir/scope.json" || env_error "unit scope 형식 오류"
  snapshot_worktree_tree > "$unit_dir/before.tree" || env_error "unit 시작 tree 기록 실패"
  impl_context_write "$id" || env_error "implementation-context.json 재구성 실패"
  log "=== unit $id : fresh 워커 — WORKER $(role_cli WORKER) $WORKER_MODEL/$WORKER_EFFORT — scope $(jq -c '{files:(.files|length), roots:(.new_file_roots|length)}' "$unit_dir/scope.json") ==="
  RUN_TAG=worker run_worker worker-unit.md "$unit_dir"
  log "워커 DONE (unit $id)"
}

mark_fail() { echo "  [FAIL] $1"; }
: > "$SCRATCH/usage.jsonl"
: > "$SCRATCH/durations.tsv"

# 사례 하나 — 실행기(tests/regression-pool.sh)가 서브셸로 부른다. 집계는 결과 파일(regression_result)과
# 사례별 usage·wall-clock 파일($SCRATCH/<case>.usage.jsonl · .duration)로만 한다 — 동시에 도는 사례가 같은 파일에 덧붙이지 않는다.
run_worker_case() { # case_dir
  local case_dir="$1" name expected expected_status expected_exit target cfg unit_count unit_id targeted_test unit_dir
  local t0 t1 wall rc result before_tree after_tree actual_status kind added allowed extra f pat trc arc line i
  name="$(basename "$case_dir")"
  expected="$case_dir/expected.json"
  expected_status="$(jq -r '.expected_status' "$expected")"
  expected_exit="$(jq -r '.expected_exit' "$expected")"
  target="$SCRATCH/$name"; mkdir -p "$target"; git -C "$target" init -q
  bash "$SOURCE_ROOT/tests/embedded-install.sh" "$target" >/dev/null
  cfg="$target/.claude/skills/feature/config.sh"
  cp "$SRC_CONFIG" "$cfg"   # 실제 워커 설정 그대로 — TEST_CMD/LINT_CMD 와 CLI 실행 파일(래퍼)만 바꾼다
  sed -i.bak "s/^TEST_CMD=.*/TEST_CMD=\"true\"/; s/^LINT_CMD=.*/LINT_CMD=\"true\"/; s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$SCRATCH/bin/real-claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$SCRATCH/bin/real-codex\"|" "$cfg"
  rm -f "$cfg.bak"
  cp -R "$case_dir/base/." "$target/"
  (cd "$target" && git add -A && git -c user.email=t@t -c user.name=t commit -qm fixture)
  mkdir -p "$target/.agent-work"
  cp "$case_dir/.agent-work/request.txt" "$target/.agent-work/request.txt"
  cp "$case_dir/.agent-work/contract.toon" "$target/.agent-work/contract-draft.toon"
  cp "$case_dir/.agent-work/decisions.jsonl" "$target/.agent-work/decisions.jsonl"
  if ! contract_fixture_accept "$target" "$WORKER_FEATURE_ID" 1 > "$target.accept.log" 2>&1; then
    echo "=== $name ==="; mark_fail "계약 초안 수용 실패 — $target.accept.log"; regression_result ERROR; return 0
  fi
  unit_count="$(jq '.units|length' "$target/.agent-work/feature-contract.json")"
  if [ "$unit_count" != 1 ]; then echo "=== $name ==="; mark_fail "픽스처 오류: unit 은 정확히 하나여야 함 ($unit_count)"; regression_result ERROR; return 0; fi
  unit_id="$(jq -r '.units[0].id' "$target/.agent-work/feature-contract.json")"
  targeted_test="$(jq -r '.units[0].targeted_test.argv | map(@sh) | join(" ")' "$target/.agent-work/feature-contract.json")"
  unit_dir="$target/.agent-work/units/$unit_id"
  if ! fake_impl_consensus_pass "$target" 2>"$target.setup.err"; then echo "=== $name ==="; mark_fail "픽스처 전제 오류: $(cat "$target.setup.err")"; regression_result ERROR; return 0; fi

  echo "=== $name (기대 $expected_status, unit $unit_id) ==="
  t0="$(date +%s)"
  set +e
  (cd "$target" && invoke_unit_in_target "$unit_id") > "$target.run.log" 2>&1
  rc=$?
  set -e
  t1="$(date +%s)"; wall=$((t1 - t0))
  printf '%s\t%s\n' "$name" "$wall" > "$SCRATCH/$name.duration"
  cp "$target.run.log" "$target/run.log" 2>/dev/null || true
  if [ -f "$target/.agent-work/usage.jsonl" ]; then jq -c --arg case "$name" '. + {regression_case:$case}' "$target/.agent-work/usage.jsonl" > "$SCRATCH/$name.usage.jsonl"; fi
  result="$unit_dir/worker-result.json"
  before_tree=""; after_tree=""
  [ -f "$unit_dir/worker-before.tree" ] && before_tree="$(cat "$unit_dir/worker-before.tree")"
  [ -f "$unit_dir/worker-after.tree" ] && after_tree="$(cat "$unit_dir/worker-after.tree")"
  if [ -n "$before_tree" ] && [ -n "$after_tree" ]; then
    git -C "$target" diff-tree -p "$before_tree" "$after_tree" > "$target/diff.patch" || true
    git -C "$target" diff-tree -r --name-status "$before_tree" "$after_tree" > "$target/changed-files.txt" || true
  fi

  failures=()
  # 1) 종료 코드·status — 워커 실패(exit 1)·범위 위반(exit 2)·기대와 다른 status 는 그대로 FAIL. 재호출·수정자 없음.
  actual_status="$(jq -r '.status // "NONE"' "$result" 2>/dev/null || echo NONE)"
  if [ "$rc" != "$expected_exit" ] || [ "$actual_status" != "$expected_status" ]; then
    failures+=("expected exit=$expected_exit status=$expected_status / actual exit=$rc status=$actual_status — $target/run.log")
  fi
  # 2) undecided kind
  for kind in $(jq -r '.undecided_kinds[]?' "$expected"); do
    jq -e --arg k "$kind" 'any(.undecided[]?; .kind==$k)' "$result" >/dev/null 2>&1 || failures+=("undecided 에 kind=$kind 없음: $(jq -c '[.undecided[]?.kind]' "$result" 2>/dev/null || echo '결과 없음')")
  done
  # 3) 신규 파일은 허용 목록 안에서만 (호출 전후 tree 의 A 상태 경로)
  if [ -f "$target/changed-files.txt" ]; then
    added="$(awk -F'\t' '$1 ~ /^A/ {print $NF}' "$target/changed-files.txt" | sort)"
    allowed="$(jq -r '.allowed_new_files[]?' "$expected" | sort)"
    extra="$(comm -23 <(printf '%s\n' "$added" | sed '/^$/d') <(printf '%s\n' "$allowed" | sed '/^$/d') || true)"
    [ -z "$extra" ] || failures+=("허용되지 않은 신규 파일: $(printf '%s' "$extra" | paste -sd, -)")
  fi
  # 4) 파일 존재/부재
  for f in $(jq -r '.files_must_exist[]?' "$expected"); do [ -f "$target/$f" ] || failures+=("파일 없음: $f"); done
  for f in $(jq -r '.files_must_not_exist[]?' "$expected"); do [ ! -e "$target/$f" ] || failures+=("존재하면 안 되는 파일: $f"); done
  # 5) 정규식 포함/미포함 (파일 원문 기준)
  # 항목마다 두 줄(파일, 정규식)로 읽는다 — @tsv 는 정규식의 백슬래시를 이중 이스케이프한다
  while IFS= read -r f && IFS= read -r pat; do
    [ -n "$f" ] || continue
    if [ ! -f "$target/$f" ] || ! grep -Eq -- "$pat" "$target/$f"; then failures+=("$f 에 /$pat/ 없음"); fi
  done < <(jq -r '.must_contain // {} | to_entries[] | .key as $f | .value[] | $f, .' "$expected")
  while IFS= read -r f && IFS= read -r pat; do
    [ -n "$f" ] || continue
    if [ -f "$target/$f" ] && grep -Eq -- "$pat" "$target/$f"; then failures+=("$f 에 /$pat/ 존재 (금지): $(grep -En -- "$pat" "$target/$f" | head -2 | paste -sd';' -)"); fi
  done < <(jq -r '.must_not_contain // {} | to_entries[] | .key as $f | .value[] | $f, .' "$expected")
  # 6) DONE 사례: unit 의 targeted_test(컴파일 + 행동 테스트). 통과해도 material 계약 위반이면 아래 assert 가 FAIL — 컴파일 성공은 판정이 아니다.
  if [ "$expected_status" = DONE ] && [ "$(jq -r '.run_targeted_test // true' "$expected")" = true ] && [ "$actual_status" = DONE ]; then
    set +e; (cd "$target" && bash -c "$targeted_test") > "$target/targeted-test.log" 2>&1; trc=$?; set -e
    [ "$trc" -eq 0 ] || failures+=("targeted test 실패 (exit $trc): $targeted_test — $target/targeted-test.log")
  fi
  # 7) 사례별 구조 assertion (Python, LLM 없음)
  if [ -f "$case_dir/assert.py" ]; then
    set +e; PYTHONPATH="$LIB_DIR" python3 "$case_dir/assert.py" "$target" "$result" > "$target/assert.log" 2>&1; arc=$?; set -e
    if [ "$arc" -ne 0 ]; then
      while IFS= read -r line; do failures+=("${line#  \[ASSERT FAIL\] }"); done < <(grep '^  \[ASSERT FAIL\]' "$target/assert.log" || true)
      grep -q '^  \[ASSERT FAIL\]' "$target/assert.log" || failures+=("assert.py 실행 오류 (exit $arc) — $target/assert.log")
    fi
  fi

  if [ "${#failures[@]}" -eq 0 ]; then
    echo "  [OK]  (${wall}s)"; regression_result PASS
  else
    mark_fail "${failures[0]}"
    for ((i = 1; i < ${#failures[@]}; i++)); do echo "         ${failures[$i]}"; done
    echo "         actual: status=$actual_status exit=$rc undecided=$(jq -c '[.undecided[]? | {kind,location}]' "$result" 2>/dev/null || echo '결과 없음')"
    if [ -f "$target/diff.patch" ]; then echo "         diff: $target/diff.patch"; fi
    echo "         repo: $target (run.log, .agent-work/units/$unit_id/worker-*.log, worker-result.json)"
    # 워커 ENV_ERROR(exit 1)를 기대하지 않은 사례의 exit 1 은 판정이 아니라 실행 오류다(병렬 첫 사례 확인이 이것으로 멈춘다)
    if [ "$rc" = 1 ] && [ "$expected_exit" != 1 ]; then regression_result ERROR; else regression_result FAIL; fi
  fi
}

selected_names=""; case_dirs=()   # 사례 경로는 배열이다 — 저장소 경로에 공백이 있어도 갈라지지 않는다(이름만 공백 구분 목록)
for case_dir in "$CASES_DIR"/case-*/; do
  case_dir="${case_dir%/}"; name="$(basename "$case_dir")"
  [ -z "${1:-}" ] || [ "$1" = "$name" ] || continue
  selected_names="$selected_names $name"; case_dirs+=("$case_dir")
done
if [ -z "$selected_names" ]; then
  echo "[FAIL] 일치하는 회귀 사례가 없음: ${1:-$CASES_DIR/case-*}" >&2; exit 1
fi
echo "동시 실행: $REGRESSION_JOBS"
regression_run_cases run_worker_case "${case_dirs[@]}"   # 평범한 명령으로 부른다('|| …' 문맥이면 사례 서브셸의 set -e 가 꺼진다)

selected=0; pass=0; fail=0; invalid=0; notrun=0; failed_list=""; target=""
for name in $selected_names; do
  selected=$((selected + 1))
  # 사례 순서로 모은다(끝난 순서와 무관) — 아래 usage·wall-clock 출력은 직렬 실행 때와 같은 순서다
  if [ -f "$SCRATCH/$name.usage.jsonl" ]; then cat "$SCRATCH/$name.usage.jsonl" >> "$SCRATCH/usage.jsonl"; fi
  if [ -f "$SCRATCH/$name.duration" ]; then cat "$SCRATCH/$name.duration" >> "$SCRATCH/durations.tsv"; fi
  if [ -f "$SCRATCH/$name/.claude/skills/feature/scripts/lib/bootstrap.sh" ]; then target="$SCRATCH/$name"; fi
  if [ ! -f "$SCRATCH/$name.rc" ]; then notrun=$((notrun + 1)); fail=$((fail + 1)); failed_list="$failed_list $name"; continue; fi
  case "$(regression_status_of "$name")" in
    PASS) pass=$((pass + 1));;
    ERROR) invalid=$((invalid + 1)); fail=$((fail + 1)); failed_list="$failed_list $name";;
    *) fail=$((fail + 1)); failed_list="$failed_list $name";;
  esac
done

# ---------- usage (production usage.jsonl 재사용 — 새 telemetry 없음) ----------
echo; echo "usage ($SCRATCH/usage.jsonl — 각 temp 저장소의 .agent-work/usage.jsonl 을 모은 것):"
if [ -s "$SCRATCH/usage.jsonl" ] && [ -n "$target" ]; then
  # 행 단위: usage schema v3 필드 그대로 (cost_usd = provider 보고값, codex 는 null / estimated_cost_usd = 가격표 추정, claude 는 null)
  jq -r '"  \(.regression_case): \(.cli) \(.model) exit=\(.exit_code) tokens_total=\(.tokens_total // "n/a") input_effective=\(.input_effective // "n/a") output=\(.output // "n/a") reported_cost_usd=\(.cost_usd // "n/a") estimated_cost_usd=\(.estimated_cost_usd // "n/a") duration_ms=\(.duration_ms // "n/a")"' "$SCRATCH/usage.jsonl"
  # 합계: config.sh 의 usage_summary 재사용 — 비용 집계 공식을 여기서 복제하지 않는다. 설치가 끝난 마지막 사례의 config.sh(TEST_CMD/LINT_CMD 만 true) 를 source 한다.
  summary_json="$(cd "$target" && source .claude/skills/feature/scripts/lib/bootstrap.sh && usage_summary "$SCRATCH/usage.jsonl")"
  printf '%s' "$summary_json" | jq -r '"  합계: invocations=\(.invocations) tokens_total=\(.input_uncached + .cache_read + .cache_write + .output) input_effective=\(.input_uncached + .cache_read + .cache_write) output=\(.output) reasoning_output=\(.reasoning_output) reported_cost_usd=\(.reported_cost_usd) estimated_cost_usd=\(.estimated_cost_usd) combined_cost_usd_estimate=\(.combined_cost_usd_estimate) cost_unknown_invocations=\(.cost_unknown_invocations)"'
else
  echo "  (usage 행 없음 — 워커 CLI 가 telemetry 를 남기지 않았거나 호출 전에 실패)"
fi
echo "  wall-clock(초, 워커 호출 + 사후 게이트):"; awk -F'\t' '{printf "    %s: %ss\n", $1, $2}' "$SCRATCH/durations.tsv"

echo; echo "통과 $pass / 실패 $fail (실행 오류 $invalid / 미실행 $notrun)"
echo "$REGRESSION_CONFIG_SUMMARY"
[ "$fail" -eq 0 ] || { for name in $failed_list; do echo "  - $name"; done; echo "실패 사례의 temp 저장소·워커 로그·결과 JSON: $SCRATCH/<case>/"; exit 1; }
