#!/usr/bin/env bash
# =============================================================
# 스모크: 유료 회귀 세 스크립트의 실행 조건(--conditions·--resolve)과 실행 기록(run-record.json) — 모델 호출 0회, 가짜 CLI·가짜 App Server
# 사용법: bash tests/run-smokes.sh smoke-regression-conditions
# smoke-shards: R1 C1 R2 R3 N1 N2 U1 D1 | P1 E1 | O1 F1 I1 O2 | X1 V1 K1 | Z1 T1 T2 T3 W1 W2 M1 | B1 B2 L1 W3 C2
#
# 저장소 사본에 운영 설정과 덮어쓰기 설정을 고정하고 실제 tests/*-regression.sh 를 CLI 로 부른다. 승인 파일은 사본 안에만 만든다.
# 사례:
#   R1. production --resolve — 역할마다 운영 모델·effort·CLI·backend, 강제 없음, 관측값은 전부 unobserved, 승인 파일 없이 exit 0
#   R2. override --resolve(기본값) — 덮어쓴 값과 backend 강제 표시, 운영 설정은 따로 남는다
#   R3. --resolve 는 있는 승인 파일을 소모하지 않는다(사례 이름 뒤에 적어도 같다). 잘못된 옵션·모순된 지정도 소모 전에 멈춘다
#   N1. 워커의 운영 backend(native)는 헤드리스로 몰 수 없다 — NOT_RUN 과 이유, exit 4, 다른 backend 호출 0회, 승인 보존
#   N2. app_server 검증자의 Round 2 사례 — NOT_RUN, 대조군만 유료로 돌리지 않는다
#   C1. 출력 디렉터리가 저장소 안(무시되지 않는 경로)이어도 깨끗한 HEAD 는 dirty false·HEAD tree — 이번 실행의 산출물은 후보 tree 에 들지 않는다
#   U1. 라우터가 받지 않는 backend 값 — 띄울 사례가 있으면 세 스크립트 모두 [FAIL] exit 1·승인 보존,
#       --resolve 는 기록을 남기고 exit 1, Round 2 사례는 CLI backend 가 확인되지 않아 NOT_RUN
#   E1. 요청 설정은 러너처럼 config.sh 를 source 한 값이다 — export 줄, 같은 이름 여러 줄(마지막), ${X:-기본값}(환경 상속 — 기록과 실제 호출이 같다),
#       빈 모델과 source 실패(return N · set +e 뒤 return N · set -e 아래 실패, --resolve 포함)는 승인 소모 전 [FAIL] exit 1
#   X1. 원본 config 의 export CLAUDE_BIN=·export CODEX_BIN= — 검증자 Round 2 의 가짜 디자이너·검증자가 그대로 가짜로 간다(실제 CLI 는 Round 2 평가 1회만)
#   V1. impl 합의 준비의 가짜 검증자 — Claude 검증자 모델·VALIDATOR_CLI 줄 없음, legacy_cli 와 native 모두 실제 CLI 0회
#   K1. Claude 검증자 Round 1(claude_cli) — 설정된 codex 실행 파일이 없어도 돈다, 프롬프트는 claude -p 캡처
#   Z1. 상대 경로 출력 디렉터리 — 사례가 돌고 캡처·기록이 이어진다
#   T1. TMPDIR 이 저장소 안(무시되지 않는 경로) — 깨끗한 HEAD 는 dirty false·HEAD tree, TMPDIR 에 regression-candidate.* 없음
#   D1. 검증자 Round 2 의 디자이너가 codex 로 가면 가짜(fake-claude)가 받지 못한다 — NOT_RUN, 대조군도 돌리지 않는다
#   P1. 검증자·리뷰어 production 실행 — App Server 로만 가고 관측 모델·effort·backend·프롬프트 경로가 호출 기록에서 나온다
#   O1. 리뷰어 override Round 2 — 강제된 codex exec, 모델·effort 는 unobserved, 프롬프트는 래퍼가 남긴 캡처, 가짜 단계가 따로 세어진다
#   F1. 평가 호출이 실패하면 provider·mock 이 아니라 unconfirmed 로 따로 센다
#   I1. 첫 사례가 끝나고 둘째 사례 도중 TERM — exit 143, 기록은 interrupted(끝난 사례는 결과 그대로, 돌던 사례 INTERRUPTED, 나머지 NOT_STARTED), 임시 config 는 남지 않는다
#   O2. 리뷰어 override claude CLI — 응답의 모델이 요청과 다르면 다른 그대로 남는다(요청값을 관측값으로 옮기지 않는다), 프롬프트 캡처
#   T2. 저장소 안 TMPDIR 에서 연속 실행 — 덮어쓰기를 합친 임시 config 가 실행마다(정상·승인 없음 exit 3·[FAIL] exit 1) 지워져 다음 기록도 HEAD tree·dirty false
#   T3. 상대 경로 TMPDIR(사본 밖 cwd, 사본 안에도 같은 이름의 디렉터리) — --resolve 가 운영 설정을 읽고, 어느 쪽에도 임시 파일이 남지 않는다
#   M1. 모델 값의 $FEATURE_SKILL_DIR — 기록·요청은 로더가 준 전체 경로이고 사례도 그 모델로 돈다
#   W1. cwd 에 따라 값이 갈리는 config — 요청 설정은 프로젝트 루트에서 source 한 값(운영 router 와 같다), 사례도 그 값으로 돈다
#   W2. 사례가 복사해 넣는 파일에 따라 값이 갈리는 config — 사례는 스냅샷(계획한 설정)으로 돌고 계획·관측 backend 가 같다. 사례 로더의 경로 설정은 사례 디렉터리를 가리킨다
#   W3. 사례 준비가 사례 로더의 설정 파일 선택을 바꾼다(changed/ 가 소스 저장소 표식과 프로젝트 설정을 넣는다) — 평가 호출 직전 확인이 잡아 호출 0회 ERROR, 이유에 다른 필드
#   B1. 상대 경로 CLI(CODEX_BIN=./localbin/codex) — 프로젝트 루트 기준 절대 경로로 래퍼가 사례 디렉터리에서 부른다. 없는 상대 경로는 승인 소모 전 [FAIL]
#   B2. config 가 PATH 앞에 프로젝트 디렉터리를 넣고 전역에도 있는 이름(codex)을 쓴다 — 프로젝트 쪽이 불린다. CODEX_BIN="$PROJECT_ROOT/…" 는 프로젝트 루트 아래로 풀린다
#   L1. 로더가 고르는 설정 파일 — 소스 저장소 표식이 있으면 .claude/feature/config.sh(템플릿 legacy_exec 를 app_server 로 덮음): --resolve 가 실제 bootstrap 과 같고, 사례도 그 backend 로 돈다
#   C2. compare(결과 파일 대조)는 설정을 실행하지 않는다 — 명령 치환 부작용이 없고 return 3 으로 끝나는 config 에도 대조 결과가 같다(옵션이 compare 앞에 와도)
# 평가 실행기는 모두 가짜다 — REGRESSION_EVALUATED_EXECUTOR=mock 으로 알리므로 완료가 확인된 평가 호출은 provider 가 아니라 mock 으로 남는다
# =============================================================
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
unset CLAUDE_PID CLAUDE_CODE_SESSION_ID FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_LIVE_TEE REGRESSION_CONFIG_FILE FAKE_SCENARIO
for v in $(env | sed -n 's/^\(NTFY_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "$v"; done
source "$ROOT/tests/runtime-fixture.sh"
source "$ROOT/tests/case-select.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-smoke-regression-conditions.XXXXXX")" || exit 1
TMP="$(cd "$TMP" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/out.log" ] || tail -40 "$TMP/out.log" >&2; exit 1; }
pass() { echo "[PASS] $*"; }

COPY="$TMP/repo"; mkdir -p "$COPY" "$TMP/bin" "$TMP/state"
(cd "$ROOT" && git ls-files -co --exclude-standard -z -- .claude .codex tests feature-live .gitignore | tar --null -T - -cf -) | tar -C "$COPY" -xf - || fail "저장소 사본 만들기 실패"
export FAKE_STATE="$TMP/state" FAKE_LOG="$TMP/fake.log" CLI_LOG="$TMP/cli.log"; : > "$FAKE_LOG"; : > "$CLI_LOG"
export REGRESSION_EVALUATED_EXECUTOR=mock

# codex: exec 는 CLI 규약(-o 결과·이벤트), 나머지는 가짜 App Server
cat > "$TMP/bin/codex" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" != exec ]; then exec python3 "$ROOT/tests/fake-codex-app-server.py" "\$@"; fi
case " \$* " in *" --help "*) echo "--json --model --config --sandbox --output-schema --output-last-message"; exit 0;; esac
echo "codex exec" >> "\$CLI_LOG"
if [ -f "\$FAKE_STATE/exec-fail" ]; then echo "fake codex exec failure" >&2; exit 7; fi
if [ -f "\$FAKE_STATE/block-second" ] && [ "\$(grep -c '^codex exec\$' "\$CLI_LOG")" -ge 2 ]; then
  touch "\$FAKE_STATE/blocked"; while [ ! -f "\$FAKE_STATE/release" ]; do sleep 0.2; done; exit 9
fi
out=""; while [ "\$#" -gt 0 ]; do case "\$1" in -o) out="\$2"; shift 2;; *) shift;; esac; done
cp "\$FAKE_STATE/reply-default.txt" "\$out"
printf '{"type":"thread.started","thread_id":"exec-%s"}\n{"type":"turn.completed","usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":1}}\n' "\$\$"
EOF
cat > "$TMP/bin/claude" <<'EOF'
#!/usr/bin/env bash
echo "claude" >> "$CLI_LOG"
jq -nc --slurpfile r "$FAKE_STATE/reply-default.txt" '{type:"result", session_id:"claude-observed", structured_output:$r[0], total_cost_usd:0, num_turns:1,
  usage:{input_tokens:1, output_tokens:1, cache_read_input_tokens:0, cache_creation_input_tokens:0}, modelUsage:{"claude-served-model":{contextWindow:200000}}}'
EOF
chmod +x "$TMP/bin/codex" "$TMP/bin/claude"
export PATH="$TMP/bin:$PATH"   # 어느 경로로 새어도 실제 CLI 에 닿지 않는다

source "$COPY/tests/config-fixture.sh"
# 사본의 설정 디렉터리(또는 그 위)가 링크이면 아래의 설정 초기화·쓰기·승인 파일 삭제가 링크 대상의 사용자 원본을 바꾼다 — 사본에 손대기 전에 멈춘다
config_fixture_own_dir "$COPY" "$COPY/.claude/skills/feature" "$COPY/tests"
for link in .claude .claude/skills/feature .claude/feature; do
  lc="$TMP/linked-copy-${link//\//-}"; lu="$TMP/linked-user-${link//\//-}"
  mkdir -p "$lu/skills/feature" "$lu/feature" "$lc/tests" "$(dirname "$lc/$link")" || fail "디렉터리 링크 사본 준비 실패"
  for f in config.sh feature/config.sh skills/feature/config.sh ALLOW_REAL_LLM_REGRESSION; do printf 'USER_SETTING="keep"\n' > "$lu/$f"; done
  ln -s "$lu" "$lc/$link" && mkdir -p "$lc/.claude/skills/feature" "$lc/.claude/feature" || fail "디렉터리 링크 사본 준비 실패"
  if ( config_fixture_own_dir "$lc" "$lc/.claude/skills/feature" "$lc/.claude/feature" "$lc/tests" ) 2> "$TMP/own-dir.err"; then fail "$link 가 링크인 사본을 거부하지 않았다"; fi
  grep -q '심볼릭 링크' "$TMP/own-dir.err" || fail "$link 가 링크인 사본의 거부 이유가 링크가 아니다: $(cat "$TMP/own-dir.err")"
  for f in config.sh feature/config.sh skills/feature/config.sh ALLOW_REAL_LLM_REGRESSION; do
    [ "$(cat "$lu/$f")" = 'USER_SETTING="keep"' ] || fail "$link 링크 대상의 $f 가 바뀌었다"
  done
done
CFG="$COPY/.claude/skills/feature/config.sh"
# 사본의 두 설정 파일은 사용자 파일(링크일 수 있다)이다 — 새 일반 파일로 바꾸고, 그 뒤로는 이 스모크가 만든 파일에만 덧붙인다
config_fixture_write "$CFG" git -C "$ROOT" show HEAD:.claude/skills/feature/config.sh || fail "설정 템플릿 읽기 실패"
config_fixture_set "$CFG" WORKER_MODEL claude-prod-worker WORKER_EFFORT high WORKER_CLI "" REVIEWER_MODEL gpt-prod-reviewer REVIEWER_EFFORT high REVIEWER_CLI "" \
  VALIDATOR_MODEL gpt-prod-validator VALIDATOR_EFFORT medium VALIDATOR_CLI "" VALIDATOR_PROFILE none FIXER_MODEL claude-prod-fixer \
  CLAUDE_BACKEND native CODEX_BACKEND app_server CLAUDE_BIN "$TMP/bin/claude" CODEX_BIN "$TMP/bin/codex" TEST_CMD true LINT_CMD true
OVERLAY="$COPY/tests/regression.config.sh"
overlay() { config_fixture_write "$OVERLAY" printf '%s\n' "$@" || fail "덮어쓰기 설정 쓰기 실패"; }
overlay 'REGRESSION_WORKER_MODEL="claude-cheap"' 'REGRESSION_WORKER_EFFORT="low"' 'REGRESSION_REVIEWER_MODEL="gpt-cheap"' 'REGRESSION_REVIEWER_EFFORT="low"' \
  'REGRESSION_VALIDATOR_MODEL="gpt-cheap"' 'REGRESSION_VALIDATOR_EFFORT="low"'
# 로더가 프로젝트 설정을 고르는 사본(소스 저장소 표식, L1)에서도 사용자 설정을 실행하지 않는다 — 위 템플릿만 source 하는 전용 파일(+ 사례의 줄)
PROJ_CFG="$COPY/.claude/feature/config.sh"
proj_cfg() { # 덧붙일 줄... → 프로젝트 설정
  mkdir -p "$(dirname "$PROJ_CFG")" && config_fixture_own_dir "$COPY" "$(dirname "$PROJ_CFG")" && config_fixture_write "$PROJ_CFG" printf '%s\n' \
    'if [ -f "$FEATURE_SKILL_DIR/config.sh" ]; then source "$FEATURE_SKILL_DIR/config.sh" || return 1' \
    'else source "$FEATURE_SKILL_DIR/templates/project/config.sh" || return 1; fi' "$@" || fail "프로젝트 설정 쓰기 실패"
}
proj_cfg
git -C "$COPY" init -q && git -C "$COPY" add -A && git -C "$COPY" -c user.email=smoke@test -c user.name=smoke commit -qm fixture || fail "사본 커밋 실패"

ALLOW="$COPY/.claude/ALLOW_REAL_LLM_REGRESSION"
N=0; RC=0; REC=""
run() { # role args... → RC, REC(이번 실행의 run-record.json), $TMP/out.log
  local role="$1" dir; shift; N=$((N + 1)); dir="${RUN_DIR:-$TMP/run-$N}"
  RC=0; (cd "$COPY" && WORKER_REGRESSION_DIR="$dir" REVIEWER_REGRESSION_DIR="$dir" VALIDATOR_REGRESSION_DIR="$dir" bash "tests/$role-regression.sh" "$@") > "$TMP/out.log" 2>&1 || RC=$?
  REC="$(ls "$dir"/run.*/run-record.json 2>/dev/null || true)"
}
rec() { jq -e "$1" "$REC" > /dev/null || fail "$2 — 기록: $(jq -c . "$REC")"; }
no_calls() { [ ! -s "$CLI_LOG" ] && ! grep -q '^spawn' "$FAKE_LOG" || fail "$1: CLI·App Server 가 불렸다"; }
UNSEEN='{model:"unobserved", effort:"unobserved", backend:"unobserved"}'
cp "$CFG" "$TMP/cfg.keep"
RUNTIME_LIB="$COPY/.claude/skills/feature/scripts/lib/runtime.sh"
version_of() { grep -E "^$1=" "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1; }
APPROVE="{\"schema_version\":$(version_of REVIEWER_CONTRACT_VERSION),\"verdict\":\"APPROVE\",\"issues\":[]}"
reply_validator_pass() { printf '{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}' "$(version_of VALIDATOR_CONTRACT_VERSION)" > "$FAKE_STATE/reply-default.txt"; }
reply_approve() { printf '%s' "$APPROVE" > "$FAKE_STATE/reply-default.txt"; }
captured() { # 기록의 prompt 가 래퍼 캡처이고 그 호출의 마지막 인자이며 첫 인자가 $1 인지
  local p; p="$(jq -r '.cases[0].prompt' "$REC")"
  case "$p" in "$(dirname "$REC")"/*.captures/call.*/prompt) ;; *) return 1;; esac
  [ -s "$p" ] && jq -e --arg first "$1" --rawfile p "$p" '.[0] == $first and .[-1] == $p' "$(dirname "$p")/argv.json" > /dev/null
}
settle() { git -C "$COPY" add -A && git -C "$COPY" -c user.email=smoke@test -c user.name=smoke commit -q --allow-empty -m settle || fail "사본 커밋 실패"; }
no_merged() { ! ls "$COPY"/tmp-in-repo/regression-config.* > /dev/null 2>&1 || fail "$1: TMPDIR 에 regression-config.* 가 남았다: $(ls "$COPY"/tmp-in-repo)"; }

# ---------- R1 ----------
if smoke_case R1; then
for spec in "worker claude-prod-worker high claude claude_native" "reviewer gpt-prod-reviewer high codex codex_app_server" "validator gpt-prod-validator medium codex codex_app_server"; do
  set -- $spec
  run "$1" --conditions production --resolve
  [ "$RC" = 0 ] && [ -n "$REC" ] || fail "R1 $1: exit $RC"
  rec '.state == "resolved" and .conditions.mode == "production" and .conditions.backend_forced == false' "R1 $1: 조건 표시"
  rec ".production_binding == {model:\"$2\", effort:\"$3\", cli:\"$4\", backend:\"$5\"} and all(.cases[]; .requested.model == \"$2\" and .requested.effort == \"$3\" and .requested.cli == \"$4\" and .requested.backend == \"$5\")" "R1 $1: 운영 설정과 요청값"
  rec "(.cases | length) > 0 and all(.cases[]; .observed == $UNSEEN and .prompt == \"unobserved\" and .execution == \"not-run\" and (.mocked | length) > 0)" "R1 $1: 관측값·대체 경계"
  rec ".candidate.commit == \"$(git -C "$COPY" rev-parse HEAD)\" and .candidate.tree == \"$(git -C "$COPY" rev-parse 'HEAD^{tree}')\" and .candidate.dirty == false" "R1 $1: 후보 커밋·tree"
  grep -q '^\[REGRESSION CONFIG\] 운영 조건(production)' "$TMP/out.log" || fail "R1 $1: 운영 조건 표시 없음"
done
echo change >> "$COPY/feature-live"; run worker --resolve; rec '.candidate.dirty == true' "R1: 커밋하지 않은 변경이 dirty 로 남지 않음"
git -C "$COPY" checkout -q -- feature-live
no_calls R1
pass "R1. production --resolve — 세 역할의 운영 설정, 강제 없음, 관측값 unobserved, 후보 커밋·tree"
smoke_case_done R1; fi

# ---------- C1 ----------
if smoke_case C1; then
! git -C "$COPY" check-ignore -q regression-out/run.x || fail "C1: 전제 — 저장소 안 출력 경로가 무시 대상이다"
RUN_DIR="$COPY/regression-out" run worker --resolve
[ "$RC" = 0 ] && case "$REC" in "$COPY"/regression-out/run.*/run-record.json) true;; *) false;; esac || fail "C1: exit $RC, 기록 $REC"
rec ".candidate.dirty == false and .candidate.tree == \"$(git -C "$COPY" rev-parse 'HEAD^{tree}')\"" "C1: 저장소 안 출력 디렉터리가 후보 tree 를 더럽혔다"
pass "C1. 저장소 안 출력 디렉터리 — 깨끗한 HEAD 는 dirty false·HEAD tree(이번 실행의 산출물·임시 index 는 후보 밖)"
smoke_case_done C1; fi

# ---------- R2 ----------
if smoke_case R2; then
run worker --resolve; [ "$RC" = 0 ] || fail "R2 worker: exit $RC"
rec '.conditions.mode == "override" and .conditions.backend_forced and .production_binding.backend == "claude_native" and all(.cases[]; .backend_forced and .requested == {model:"claude-cheap", effort:"low", cli:"claude", backend:"claude_cli"})' "R2 worker"
grep -q 'backend 강제 — 운영 증거가 아니다' "$TMP/out.log" || fail "R2: 강제 표시 없음"
run reviewer --conditions override --resolve
rec 'all(.cases[]; .backend_forced and .requested == {model:"gpt-cheap", effort:"low", cli:"codex", backend:"codex_cli"})' "R2 reviewer"
run validator --resolve
rec 'all(.cases[]; .requested.model == "gpt-cheap" and .backend_forced == (.round == 2) and .requested.backend == (if .round == 2 then "codex_cli" else "codex_app_server" end))' "R2 validator"
no_calls R2
pass "R2. override --resolve — 덮어쓴 값, backend 강제는 실제로 강제하는 사례에만 표시"
smoke_case_done R2; fi

# ---------- R3 ----------
if smoke_case R3; then
touch "$ALLOW"
run worker case-02-reuse-utility --resolve; [ "$RC" = 0 ] && [ -f "$ALLOW" ] || fail "R3: 사례 뒤의 --resolve 가 승인 파일을 소모했거나 실패(exit $RC)"
rec '[.cases[].case] == ["case-02-reuse-utility"]' "R3: 고른 사례"
run reviewer --resolv; [ "$RC" = 1 ] && [ -f "$ALLOW" ] || fail "R3: 모르는 옵션(exit $RC)"
run reviewer --conditions prod; [ "$RC" = 1 ] && [ -f "$ALLOW" ] || fail "R3: 모르는 조건(exit $RC)"
export REGRESSION_CONFIG_FILE="$OVERLAY"; run validator --conditions production; unset REGRESSION_CONFIG_FILE
[ "$RC" = 1 ] && [ -f "$ALLOW" ] || fail "R3: production 과 REGRESSION_CONFIG_FILE 의 모순(exit $RC)"
no_calls R3
pass "R3. --resolve·잘못된 지정은 승인 파일을 소모하지 않는다"
smoke_case_done R3; fi

# ---------- N1 · N2 ----------
if smoke_case N1; then
touch "$ALLOW"
run worker --conditions production case-01-material-contract-only
[ "$RC" = 4 ] && [ -f "$ALLOW" ] || fail "N1: exit 4·승인 보존이 아님(exit $RC)"
rec '.state == "finished" and .counts == {provider:0, mock:0, unconfirmed:0, mock_steps:0, not_run:1} and (.cases[0] | .status == "NOT_RUN" and .execution == "not-run" and .execution_reason == "BACKEND_NOT_HEADLESS:native" and .requested.backend == "claude_native")' "N1"
grep -q '^\[REGRESSION RUN\] 조건 production / provider 실행 0 .* not-run 1(이 중 NOT_RUN 1)' "$TMP/out.log" && ! grep -q '\[OK\]' "$TMP/out.log" || fail "N1: 마지막 집계 줄"
smoke_case_done N1; fi
if smoke_case N2; then
touch "$ALLOW"
run validator --conditions production case-08b-round2-new-issue
[ "$RC" = 4 ] && [ -f "$ALLOW" ] || fail "N2: exit $RC"
rec '(.cases | length) == 1 and .cases[0].execution_reason == "FIXTURE_NEEDS_CLI_BACKEND:app_server"' "N2"
no_calls N
pass "N1·N2. 헤드리스로 몰 수 없는 사례 — NOT_RUN 과 이유, exit 4, 다른 backend 호출 0회, 승인 보존"
smoke_case_done N2; fi

# ---------- U1 ----------
if smoke_case U1; then
touch "$ALLOW"
config_fixture_set "$CFG" CODEX_BACKEND bogus CLAUDE_BACKEND bogus
for spec in "worker case-01-material-contract-only" "reviewer case-01-existing-defect-outside-diff" "validator case-14-material-contract-pass"; do
  set -- $spec
  run "$1" --conditions production "$2"
  [ "$RC" = 1 ] && [ -f "$ALLOW" ] && grep -q "^\[FAIL\] 평가 역할 .* 의 요청 설정을 정하지 못했다: $2" "$TMP/out.log" || fail "U1 $1: 정하지 못한 요청 설정으로 [FAIL] exit 1·승인 보존이 아님(exit $RC)"
done
run validator --conditions production --resolve case-14-material-contract-pass
[ "$RC" = 1 ] && [ -n "$REC" ] && grep -q '^\[FAIL\] .*(기록의 requested 가 unresolved)' "$TMP/out.log" || fail "U1 --resolve: exit $RC"
rec '.state == "resolved" and (.cases[0].requested | .backend == "unresolved" and (.error | test("CODEX_BACKEND")))' "U1 --resolve: 기록의 요청 설정"
run validator --conditions production case-08b-round2-new-issue
[ "$RC" = 4 ] && [ -f "$ALLOW" ] || fail "U1 Round 2: exit $RC"
rec '(.cases | length) == 1 and .cases[0].execution_reason == "FIXTURE_NEEDS_CLI_BACKEND:unresolved"' "U1 Round 2: CLI backend 로 확인되지 않은 평가 역할"
cp "$TMP/cfg.keep" "$CFG"
no_calls U1
pass "U1. 요청 설정을 정하지 못하면 세 스크립트 모두 승인 소모 전 [FAIL] exit 1(--resolve 는 기록을 남기고 exit 1), 가짜를 쓰는 Round 2 는 NOT_RUN"
smoke_case_done U1; fi

# ---------- D1 ----------
if smoke_case D1; then
touch "$ALLOW"
config_fixture_set "$CFG" DESIGN_REVISION_MODEL gpt-designer
run validator case-08b-round2-new-issue
[ "$RC" = 4 ] && [ -f "$ALLOW" ] || fail "D1: exit $RC"
rec '(.cases | length) == 1 and (.cases[0] | .status == "NOT_RUN" and .execution_reason == "FIXTURE_ROLE_NOT_COVERED:DESIGNER=codex(fake:claude)")' "D1"
cp "$TMP/cfg.keep" "$CFG"
no_calls D1
pass "D1. 검증자 Round 2 의 디자이너가 codex 로 가면 NOT_RUN — 가짜 codex 의 실제 CLI 통과로 새지 않고 대조군도 돌리지 않는다"
smoke_case_done D1; fi

# ---------- P1 ----------
if smoke_case P1; then
reply_validator_pass; touch "$ALLOW"
run validator --conditions production case-14-material-contract-pass
[ "$RC" = 0 ] && [ ! -f "$ALLOW" ] || fail "P1 validator: exit $RC"
rec '.counts.provider == 0 and .counts.mock == 1 and (.cases[0] | .status == "PASS" and .execution == "mock" and .execution_reason == "EVALUATED_EXECUTOR_DECLARED_MOCK" and .backend_forced == false and .observed == {model:"gpt-prod-validator", effort:"medium", backend:"codex_app_server"})' "P1 validator"
[ -s "$(jq -r '.cases[0].prompt' "$REC")" ] && [ -f "$(jq -r '.cases[0].run_log' "$REC")" ] || fail "P1 validator: 프롬프트·로그 경로"
printf '%s' "$APPROVE" > "$FAKE_STATE/reply-default.txt"
touch "$ALLOW"; run reviewer --conditions production case-01-existing-defect-outside-diff
[ "$RC" = 0 ] || fail "P1 reviewer: exit $RC"
rec '.cases[0] | .status == "PASS" and .execution == "mock" and .observed == {model:"gpt-prod-reviewer", effort:"high", backend:"codex_app_server"}' "P1 reviewer"
[ ! -s "$CLI_LOG" ] || fail "P1: legacy CLI 가 불렸다: $(cat "$CLI_LOG")"
pass "P1. 검증자·리뷰어 production — App Server 로만 실행, 관측값과 프롬프트 경로는 호출 기록에서"
smoke_case_done P1; fi

# ---------- O1 · O2 ----------
if smoke_case O1; then
reply_approve
touch "$ALLOW"; run reviewer case-10-round2-old-issue
[ "$RC" = 0 ] || fail "O1: exit $RC"
rec '.conditions.backend_forced and .counts.provider == 0 and .counts.mock == 1 and .counts.mock_steps == 5 and (.cases[0] | .status == "PASS" and .execution == "mock" and .observed == {model:"unobserved", effort:"unobserved", backend:"codex_cli"})' "O1"
[ "$(cat "$CLI_LOG")" = "codex exec" ] || fail "O1: 평가 호출이 codex exec 1회가 아님: $(cat "$CLI_LOG")"
captured exec || fail "O1: 프롬프트가 codex exec 캡처가 아님 — 기록: $(jq -c '.cases[0].prompt' "$REC")"
smoke_case_done O1; fi

# ---------- F1 ----------
if smoke_case F1; then
touch "$FAKE_STATE/exec-fail"; : > "$CLI_LOG"; touch "$ALLOW"; run reviewer case-01-existing-defect-outside-diff
mv "$FAKE_STATE/exec-fail" "$FAKE_STATE/exec-fail.done"
[ "$RC" = 1 ] || fail "F1: 실패한 평가 호출인데 exit $RC"
rec '.counts.provider == 0 and .counts.mock == 0 and .counts.unconfirmed == 1 and (.cases[0] | .status == "ERROR" and .execution == "unconfirmed" and (.execution_reason | startswith("EVALUATED_CALL_UNCONFIRMED:exit=7")))' "F1"
pass "F1. 실패한 평가 호출은 provider·mock 이 아니라 unconfirmed 로 따로 센다"
smoke_case_done F1; fi

# ---------- I1 ----------
if smoke_case I1; then
reply_approve
: > "$CLI_LOG"; touch "$ALLOW" "$FAKE_STATE/block-second"; N=$((N + 1)); dir="$TMP/run-$N"; mkdir -p "$TMP/i1-tmp"
(cd "$COPY" && TMPDIR="$TMP/i1-tmp" REVIEWER_REGRESSION_DIR="$dir" exec bash tests/reviewer-regression.sh) > "$TMP/out.log" 2>&1 &
pid=$!; i=0
while [ ! -f "$FAKE_STATE/blocked" ]; do
  i=$((i + 1))
  if [ "$i" -gt 900 ] || ! kill -0 "$pid" 2>/dev/null; then kill -TERM "$pid" 2>/dev/null; touch "$FAKE_STATE/release"; fail "I1: 둘째 사례의 평가 호출에 닿지 않음"; fi
  sleep 0.2
done
kill -TERM "$pid"; RC=0; wait "$pid" || RC=$?
touch "$FAKE_STATE/release"; mv "$FAKE_STATE/block-second" "$FAKE_STATE/block-second.done"
REC="$(ls "$dir"/run.*/run-record.json 2>/dev/null || true)"
[ "$RC" = 143 ] && [ -n "$REC" ] || fail "I1: TERM 뒤 exit 143 이 아님(exit $RC)"
! ls "$TMP"/i1-tmp/regression-config.* > /dev/null 2>&1 || fail "I1: 신호 종료 뒤 덮어쓰기를 합친 임시 config 가 남았다"
rec '.state == "interrupted" and (.cases | length) > 2 and .counts.mock == 1 and .counts.unconfirmed == 1
  and (.cases[0] | .case == "case-01-existing-defect-outside-diff" and .status == "PASS" and .execution == "mock")
  and (.cases[1] | .status == "INTERRUPTED" and .execution == "unconfirmed" and .execution_reason == "INTERRUPTED")
  and all(.cases[2:][]; .status == "NOT_STARTED" and .execution_reason == "INTERRUPTED_BEFORE_START")' "I1"
pass "I1. 둘째 사례 도중 TERM — exit 143, 기록 interrupted: 끝난 사례는 결과 그대로, 돌던 사례 INTERRUPTED, 나머지 NOT_STARTED"
smoke_case_done I1; fi
if smoke_case O2; then
reply_approve
overlay 'REGRESSION_REVIEWER_MODEL="claude-cheap"' 'REGRESSION_REVIEWER_EFFORT="low"'
: > "$CLI_LOG"; touch "$ALLOW"; run reviewer case-01-existing-defect-outside-diff
[ "$RC" = 0 ] || fail "O2: exit $RC"
rec '.cases[0] | .requested.model == "claude-cheap" and .observed == {model:"claude-served-model", effort:"unobserved", backend:"claude_cli"}' "O2"
[ "$(cat "$CLI_LOG")" = claude ] || fail "O2: 평가 호출이 claude 1회가 아님: $(cat "$CLI_LOG")"
captured -p || fail "O2: 프롬프트가 claude -p 캡처가 아님 — 기록: $(jq -c '.cases[0].prompt' "$REC")"
pass "O1·O2. override 실행 — 강제된 CLI backend, 관측하지 못한 값은 unobserved, 관측 모델은 요청과 달라도 그대로, 프롬프트는 래퍼 캡처"
smoke_case_done O2; fi

# ---------- E1 ----------
if smoke_case E1; then
reply_approve
overlay 'REGRESSION_WORKER_MODEL="claude-cheap"' 'REGRESSION_WORKER_EFFORT="low"' 'REGRESSION_REVIEWER_MODEL="gpt-cheap"' 'REGRESSION_REVIEWER_EFFORT="low"' \
  'REGRESSION_VALIDATOR_MODEL="gpt-cheap"' 'REGRESSION_VALIDATOR_EFFORT="low"'   # 커밋한 덮어쓰기로 되돌린다 — 아래 후보 tree 사례(Z1·T1)는 깨끗한 HEAD 를 전제한다
printf '%s\n' 'CODEX_BACKEND="legacy_exec"' 'export CODEX_BACKEND="app_server"' 'REVIEWER_MODEL="gpt-first"' 'REVIEWER_MODEL="gpt-last"' 'export VALIDATOR_MODEL="my-validator"' 'VALIDATOR_CLI="codex"' >> "$CFG"
run reviewer --conditions production --resolve case-10-round2-old-issue; [ "$RC" = 0 ] || fail "E1 export·중복: exit $RC"
rec '.cases[0] | .requested == {model:"gpt-last", effort:"high", cli:"codex", backend:"codex_app_server"} and .backend_forced == false and .execution_reason == "FIXTURE_NEEDS_CLI_BACKEND:app_server"' "E1 export·중복: 마지막 대입이 아님"
touch "$ALLOW"; : > "$CLI_LOG"; : > "$FAKE_LOG"; run reviewer --conditions production case-10-round2-old-issue
[ "$RC" = 4 ] && [ -f "$ALLOW" ] || fail "E1 export: App Server 리뷰어의 Round 2 가 NOT_RUN·승인 보존이 아님(exit $RC)"
no_calls "E1 export"
run validator --conditions production --resolve case-14-material-contract-pass
rec '.cases[0].requested == {model:"my-validator", effort:"medium", cli:"codex", backend:"codex_app_server"}' "E1 export 모델"
sed 's/^CODEX_BACKEND=.*/CODEX_BACKEND="${CODEX_BACKEND:-app_server}"/' "$TMP/cfg.keep" > "$CFG"
run reviewer --conditions production --resolve case-01-existing-defect-outside-diff
rec '.cases[0].requested.backend == "codex_app_server"' "E1 확장 기본값"
: > "$CLI_LOG"; touch "$ALLOW"; CODEX_BACKEND=legacy_exec run reviewer --conditions production case-01-existing-defect-outside-diff
[ "$RC" = 0 ] || fail "E1 확장·환경: exit $RC"
rec '.cases[0] | .status == "PASS" and .requested.backend == "codex_cli" and .backend_forced == false and .observed.backend == "codex_cli"' "E1 확장·환경: 기록이 실제 호출과 다르다"
[ "$(cat "$CLI_LOG")" = "codex exec" ] || fail "E1 확장·환경: 평가 호출이 codex exec 1회가 아님: $(cat "$CLI_LOG")"
cp "$TMP/cfg.keep" "$CFG"; config_fixture_set "$CFG" VALIDATOR_MODEL "" VALIDATOR_CLI codex
: > "$CLI_LOG"; : > "$FAKE_LOG"; touch "$ALLOW"; run validator --conditions production case-14-material-contract-pass
[ "$RC" = 1 ] && [ -f "$ALLOW" ] && grep -q '^\[FAIL\] 평가 역할 VALIDATOR 의 요청 설정을 정하지 못했다: case-14-material-contract-pass — model=unresolved' "$TMP/out.log" || fail "E1 빈 모델: [FAIL] exit 1·승인 보존이 아님(exit $RC)"
# set +e 뒤의 return N 은 errexit 로 잡히지 않는다 — 실제 bootstrap 처럼 source 의 종료 코드로 멈춰야 한다
for tail_lines in 'return 3' 'set +e|return 3' 'false|REVIEWER_MODEL="after-false"'; do
  cp "$TMP/cfg.keep" "$CFG"; printf '%s\n' "$tail_lines" | tr '|' '\n' >> "$CFG"
  for args in "case-01-existing-defect-outside-diff" "--resolve case-01-existing-defect-outside-diff"; do
    run reviewer --conditions production $args
    [ "$RC" = 1 ] && [ -f "$ALLOW" ] && grep -q '^\[FAIL\] CONFIG_SOURCE_FAILED' "$TMP/out.log" || fail "E1 source 실패($tail_lines, $args): [FAIL] CONFIG_SOURCE_FAILED exit 1·승인 보존이 아님(exit $RC)"
  done
done
cp "$TMP/cfg.keep" "$CFG"
no_calls "E1 정지"
pass "E1. 요청 설정은 source 한 값 — export·마지막 대입·\${X:-기본값}(기록과 실제 호출이 같다), 빈 모델·source 실패(return N·set +e 뒤 return N·set -e 아래 실패)는 승인 소모 전 [FAIL](--resolve 도)"
smoke_case_done E1; fi

# ---------- X1 ----------
if smoke_case X1; then
sed 's/^CLAUDE_BIN=/export CLAUDE_BIN=/; s/^CODEX_BIN=/export CODEX_BIN=/' "$TMP/cfg.keep" > "$CFG"
grep -q '^export CLAUDE_BIN=' "$CFG" && grep -q '^export CODEX_BIN=' "$CFG" || fail "X1: 전제 — export 줄이 없다"
# 대조군 case-24a 는 Round 1 App Server 호출이다 — 그 사례의 고정 Round 1 리뷰를 응답으로 줘서 통과시킨다
cp "$COPY/tests/validator-cases/case-24b-reachable-failure-resolved-round2/prev-review.json" "$FAKE_STATE/reply-default.txt"
: > "$CLI_LOG"; touch "$ALLOW"; run validator case-24b-reachable-failure-resolved-round2
rec '(.cases | map(.case)) == ["case-24a-reachable-failure-round1", "case-24b-reachable-failure-resolved-round2"] and .cases[0].status == "PASS" and .cases[1].execution != "not-run"' "X1: 대조군 통과 뒤 Round 2 에 닿지 않았다"
[ "$(cat "$CLI_LOG")" = "codex exec" ] || fail "X1: 실제 CLI 호출이 Round 2 평가 codex exec 1회가 아님(가짜 디자이너·검증자가 새었다): $(cat "$CLI_LOG")"
cp "$TMP/cfg.keep" "$CFG"
pass "X1. 원본 config 의 export CLAUDE_BIN·CODEX_BIN — Round 2 의 가짜 디자이너·Round 1 검증자는 가짜로, 실제 CLI 는 평가 1회"
smoke_case_done X1; fi

# ---------- V1 ----------
if smoke_case V1; then
printf '%s' "$APPROVE" > "$FAKE_STATE/reply-default.txt"
for backend in legacy_cli native; do
  sed '/VALIDATOR_CLI=/d' "$TMP/cfg.keep" > "$CFG"; config_fixture_set "$CFG" VALIDATOR_MODEL claude-validator CLAUDE_BACKEND "$backend"
  ! grep -q 'VALIDATOR_CLI=' "$CFG" || fail "V1: 전제 — VALIDATOR_CLI 줄이 남았다"
  : > "$CLI_LOG"; touch "$ALLOW"; run reviewer --conditions production case-01-existing-defect-outside-diff
  [ "$RC" = 0 ] || fail "V1 $backend: exit $RC"
  rec '.cases[0] | .status == "PASS" and .observed.backend == "codex_app_server"' "V1 $backend"
  [ ! -s "$CLI_LOG" ] || fail "V1 $backend: 가짜 검증자 대신 CLI 가 불렸다: $(cat "$CLI_LOG")"
  case_cfg="$(dirname "$REC")/case-01-existing-defect-outside-diff/.claude/skills/feature/config.sh"
  ! grep -q 'VALIDATOR_CLI=' "$case_cfg" && grep -Eq "^CLAUDE_BACKEND=\"?$backend\"?\$" "$case_cfg" || fail "V1 $backend: 합의 준비 뒤 사례 config 가 원래대로 돌아오지 않았다"
done
cp "$TMP/cfg.keep" "$CFG"
pass "V1. impl 합의 준비의 가짜 검증자 — Claude 모델·VALIDATOR_CLI 줄 없음(legacy_cli·native)에서도 가짜로, 실제 CLI 0회, 사례 config 복원"
smoke_case_done V1; fi

# ---------- K1 ----------
if smoke_case K1; then
reply_validator_pass
config_fixture_set "$CFG" VALIDATOR_MODEL claude-validator CLAUDE_BACKEND legacy_cli CODEX_BIN "$TMP/absent/codex"
: > "$CLI_LOG"; touch "$ALLOW"; run validator --conditions production case-14-material-contract-pass
[ "$RC" = 0 ] || fail "K1: codex 가 없으면 Claude 검증자 사례가 돌지 않는다(exit $RC)"
rec '.cases[0] | .status == "PASS" and .requested.backend == "claude_cli" and .observed.backend == "claude_cli"' "K1"
[ "$(cat "$CLI_LOG")" = claude ] || fail "K1: 평가 호출이 claude 1회가 아님: $(cat "$CLI_LOG")"
captured -p || fail "K1: 프롬프트가 claude -p 캡처가 아님 — 기록: $(jq -c '.cases[0].prompt' "$REC")"
cp "$TMP/cfg.keep" "$CFG"
pass "K1. Claude 검증자 Round 1 — codex 실행 파일 없이 돌고, 평가 CLI 를 래퍼로 감싸 claude -p 캡처가 기록에 이어진다"
smoke_case_done K1; fi

# ---------- Z1 ----------
if smoke_case Z1; then
# 앞 사례가 사본에 남긴 산출물(저장소 안 출력 디렉터리 등)을 커밋해 깨끗한 HEAD 에서 시작한다
for role in validator reviewer; do
  settle
  if [ "$role" = validator ]; then case=case-14-material-contract-pass; reply_validator_pass; else case=case-01-existing-defect-outside-diff; reply_approve; fi
  touch "$ALLOW"; RUN_DIR="out-$role" run "$role" --conditions production "$case"
  REC="$(ls "$COPY/out-$role"/run.*/run-record.json 2>/dev/null || true)"
  [ "$RC" = 0 ] && [ -n "$REC" ] || fail "Z1 $role: 상대 경로 출력 디렉터리에서 exit $RC"
  rec '.cases[0].status == "PASS" and (.cases[0].prompt | startswith("/")) and .candidate.dirty == false' "Z1 $role"
  [ -s "$(jq -r '.cases[0].prompt' "$REC")" ] || fail "Z1 $role: 프롬프트 경로가 이어지지 않음"
done
pass "Z1. 상대 경로 출력 디렉터리 — 사례가 돌고 프롬프트 경로는 절대 경로, 저장소 안 출력은 후보 밖"
smoke_case_done Z1; fi

# ---------- T1 ----------
if smoke_case T1; then
settle; mkdir -p "$COPY/tmp-in-repo"
! git -C "$COPY" check-ignore -q tmp-in-repo/x || fail "T1: 전제 — 저장소 안 TMPDIR 이 무시 대상이다"
TMPDIR="$COPY/tmp-in-repo" run worker --resolve
[ "$RC" = 0 ] || fail "T1: exit $RC"
rec ".conditions.backend_forced and .candidate.dirty == false and .candidate.tree == \"$(git -C "$COPY" rev-parse 'HEAD^{tree}')\"" "T1: 저장소 안 TMPDIR 이 후보 tree 를 더럽혔다"
! ls -d "$COPY"/tmp-in-repo/regression-candidate.* > /dev/null 2>&1 || fail "T1: TMPDIR 에 regression-candidate.* 가 남았다"
pass "T1. TMPDIR 이 저장소 안 — 깨끗한 HEAD 는 dirty false·HEAD tree, TMPDIR 에 후보 index 없음"
smoke_case_done T1; fi

# ---------- T2 ----------
if smoke_case T2; then
for i in 1 2; do
  TMPDIR="$COPY/tmp-in-repo" run worker --resolve
  [ "$RC" = 0 ] || fail "T2 $i: exit $RC"
  rec ".candidate.dirty == false and .candidate.tree == \"$(git -C "$COPY" rev-parse 'HEAD^{tree}')\"" "T2 $i: 앞 실행의 임시 config 가 후보 tree 를 더럽혔다"
  no_merged "T2 $i"
done
[ ! -f "$ALLOW" ] || fail "T2: 전제 — 승인 파일이 있다"
TMPDIR="$COPY/tmp-in-repo" run reviewer case-01-existing-defect-outside-diff
[ "$RC" = 3 ] || fail "T2 승인 없음: exit $RC"
no_merged "T2 승인 없음"
pass "T2. 저장소 안 TMPDIR 연속 실행 — 두 기록 모두 HEAD tree·dirty false, 임시 config 는 정상·exit 3 종료 뒤 남지 않는다"
smoke_case_done T2; fi

# ---------- T3 ----------
if smoke_case T3; then
# 상대 경로 TMPDIR — 스냅샷은 프로젝트 루트에서 쓰므로 같은 이름의 디렉터리가 사본 안에도 있으면 다른 파일을 쓰고 읽게 된다
mkdir -p "$TMP/outside/tmp" "$COPY/tmp"
for conditions in production override; do
  N=$((N + 1)); dir="$TMP/run-$N"; RC=0
  (cd "$TMP/outside" && CDPATH=.:/tmp TMPDIR=tmp REVIEWER_REGRESSION_DIR="$dir" bash "$COPY/tests/reviewer-regression.sh" --conditions "$conditions" --resolve case-01-existing-defect-outside-diff) > "$TMP/out.log" 2>&1 || RC=$?
  REC="$(ls "$dir"/run.*/run-record.json 2>/dev/null || true)"
  [ "$RC" = 0 ] && [ -n "$REC" ] || fail "T3 $conditions: 상속된 CDPATH·상대 경로 TMPDIR 에서 exit $RC"
  rec '.production_binding == {model:"gpt-prod-reviewer", effort:"high", cli:"codex", backend:"codex_app_server"}' "T3 $conditions: 운영 설정을 읽지 못했다"
  [ -z "$(find "$TMP/outside/tmp" "$COPY/tmp" -mindepth 1 | head -1)" ] || fail "T3 $conditions: TMPDIR 이름의 디렉터리에 남은 파일: $(find "$TMP/outside/tmp" "$COPY/tmp" -mindepth 1)"
done
rmdir "$COPY/tmp"
pass "T3. 상속된 CDPATH·상대 경로 TMPDIR(사본 밖 cwd, 사본 안에도 같은 이름) — 운영 설정 그대로 읽고(production·override), 두 디렉터리 모두 남은 파일 없음"
smoke_case_done T3; fi

# ---------- W1 · W2 ----------
if smoke_case W1; then
reply_validator_pass
cp "$TMP/cfg.keep" "$CFG"; printf '%s\n' 'if [ -d .git ]; then CODEX_BACKEND="app_server"; else CODEX_BACKEND="legacy_exec"; fi' >> "$CFG"
run reviewer --conditions production --resolve case-10-round2-old-issue
[ "$RC" = 0 ] || fail "W1 --resolve: exit $RC"
rec '.cases[0] | .requested.backend == "codex_app_server" and .backend_forced == false and .status == "NOT_RUN" and .execution_reason == "FIXTURE_NEEDS_CLI_BACKEND:app_server"' "W1 --resolve: 프로젝트 루트의 운영 router 값이 아니다"
: > "$CLI_LOG"; : > "$FAKE_LOG"; touch "$ALLOW"; run validator --conditions production case-14-material-contract-pass
[ "$RC" = 0 ] || fail "W1: 계획과 같은 사례 config 인데 exit $RC"
rec '.cases[0] | .status == "PASS" and .requested.backend == "codex_app_server" and .observed.backend == "codex_app_server"' "W1: 기록과 실제 호출이 다르다"
[ ! -s "$CLI_LOG" ] || fail "W1: legacy CLI 가 불렸다: $(cat "$CLI_LOG")"
smoke_case_done W1; fi
if smoke_case W2; then
reply_validator_pass
# 사례 복사가 더하는 파일(case-14 의 src/Batch.java)에 따라 갈리는 config — 사례 config 는 스냅샷이라 복사 뒤에도 계획한 backend 다
cp "$TMP/cfg.keep" "$CFG"; printf '%s\n' 'if [ -f src/Batch.java ]; then CODEX_BACKEND="legacy_exec"; else CODEX_BACKEND="app_server"; fi' >> "$CFG"
[ -f "$COPY/tests/validator-cases/case-14-material-contract-pass/src/Batch.java" ] || fail "W2: 전제 — 사례가 src/Batch.java 를 복사하지 않는다"
: > "$CLI_LOG"; : > "$FAKE_LOG"; touch "$ALLOW"; run validator --conditions production case-14-material-contract-pass
[ "$RC" = 0 ] || fail "W2: 사례 파일에 따라 갈리는 config 인데 계획한 설정으로 돌지 않았다(exit $RC)"
rec '.cases[0] | .status == "PASS" and .requested.backend == "codex_app_server" and .observed.backend == "codex_app_server"' "W2: 계획과 관측 backend 가 다르다"
[ ! -s "$CLI_LOG" ] || fail "W2: legacy CLI 가 불렸다: $(cat "$CLI_LOG")"
w2_case="$(dirname "$REC")/case-14-material-contract-pass"
[ -f "$w2_case/src/Batch.java" ] || fail "W2: 전제 — 사례 디렉터리에 src/Batch.java 가 없다"
w2_paths="$(cd "$w2_case" && bash -c 'source .claude/skills/feature/scripts/lib/bootstrap.sh > /dev/null 2>&1; printf "%s\n%s\n%s" "$CORE_RULES_FILE" "$CONVENTIONS_FILE" "$CODEX_BACKEND"')"
[ "$w2_paths" = "$w2_case/.claude/hooks/core_rules.md"$'\n'"$w2_case/conventions.md"$'\n'app_server ] \
  || fail "W2: 사례 로더의 경로 설정이 사례 디렉터리가 아니거나 backend 가 스냅샷과 다르다: $w2_paths"
cp "$TMP/cfg.keep" "$CFG"
pass "W1·W2. cwd·사례 파일에 따라 갈리는 config — 요청 설정은 프로젝트 루트 기준이고 사례는 그 스냅샷으로 돈다(계획·관측 같음), 경로 설정은 사례 디렉터리"
smoke_case_done W2; fi

# ---------- M1 ----------
if smoke_case M1; then
reply_validator_pass
# 라우팅 값 안의 로더 경로($FEATURE_SKILL_DIR) — 기록은 로더가 준 전체 경로이고, 사례도 사례 경로가 아니라 그 값으로 돈다
printf '%s\n' 'VALIDATOR_MODEL="$FEATURE_SKILL_DIR/models/custom"' 'VALIDATOR_CLI="codex"' >> "$CFG"
real_model="$(cd "$COPY" && bash -c 'source .claude/skills/feature/scripts/lib/bootstrap.sh > /dev/null 2>&1 && role_model VALIDATOR')"
[ "$real_model" = "$COPY/.claude/skills/feature/models/custom" ] || fail "M1: 전제 — 실제 bootstrap 의 모델이 스킬 경로 아래가 아니다: $real_model"
run validator --conditions production --resolve case-14-material-contract-pass; [ "$RC" = 0 ] || fail "M1 --resolve: exit $RC"
rec ".production_binding.model == \"$real_model\" and .cases[0].requested.model == \"$real_model\"" "M1 --resolve: 로더가 준 모델이 아니다"
: > "$CLI_LOG"; : > "$FAKE_LOG"; touch "$ALLOW"; run validator --conditions production case-14-material-contract-pass
[ "$RC" = 0 ] && ! grep -q 'FIXTURE_ROUTE_MISMATCH' "$TMP/out.log" || fail "M1: 사례가 계획한 모델로 돌지 않았다(exit $RC)"
rec ".cases[0] | .status == \"PASS\" and .observed.model == \"$real_model\"" "M1: 관측 모델이 로더가 준 모델이 아니다"
cp "$TMP/cfg.keep" "$CFG"
pass "M1. 모델 값의 \$FEATURE_SKILL_DIR — 기록·요청은 로더가 준 전체 경로, 사례도 그 모델로 돈다(호출 직전 확인 통과)"
smoke_case_done M1; fi

# ---------- B1 ----------
if smoke_case B1; then
mkdir -p "$COPY/localbin" "$COPY/tmp-in-repo"
printf '#!/usr/bin/env bash\necho localbin >> "$CLI_LOG"\nexec %q "$@"\n' "$TMP/bin/codex" > "$COPY/localbin/codex"; chmod +x "$COPY/localbin/codex"
config_fixture_set "$CFG" CODEX_BIN ./localbin/codex
reply_approve
: > "$CLI_LOG"; touch "$ALLOW"; run reviewer case-01-existing-defect-outside-diff
[ "$RC" = 0 ] || fail "B1: 상대 경로 CLI 로 exit $RC"
rec '.cases[0] | .status == "PASS" and .observed.backend == "codex_cli"' "B1"
grep -q '^localbin$' "$CLI_LOG" && [ "$(grep -c '^codex exec$' "$CLI_LOG")" = 1 ] || fail "B1: 평가 호출이 ./localbin/codex 를 지난 codex exec 1회가 아님: $(cat "$CLI_LOG")"
captured exec || fail "B1: 프롬프트가 래퍼 캡처가 아님 — 기록: $(jq -c '.cases[0].prompt' "$REC")"
config_fixture_set "$CFG" CODEX_BIN ./localbin/absent
: > "$CLI_LOG"; : > "$FAKE_LOG"; touch "$ALLOW"; TMPDIR="$COPY/tmp-in-repo" run reviewer case-01-existing-defect-outside-diff
[ "$RC" = 1 ] && [ -f "$ALLOW" ] && grep -q "^\[FAIL\] 평가 역할 REVIEWER 의 CLI 실행 파일 './localbin/absent'" "$TMP/out.log" || fail "B1 없는 경로: 승인 소모 전 [FAIL] exit 1 이 아님(exit $RC)"
no_calls "B1 없는 경로"
no_merged "B1 없는 경로([FAIL] exit 1)"
cp "$TMP/cfg.keep" "$CFG"
pass "B1. 상대 경로 CLI — 프로젝트 루트 기준 절대 경로로 래퍼가 사례 디렉터리에서 부르고, 없는 경로는 승인 소모 전 [FAIL](임시 config 도 남지 않는다)"
smoke_case_done B1; fi

# ---------- B2 ----------
if smoke_case B2; then
# 전역 PATH 의 codex($TMP/bin/codex)와 같은 이름이 프로젝트의 localbin 에도 있다(B1 이 만든 기록용 래퍼)
config_fixture_set "$CFG" CODEX_BIN codex
printf '%s\n' 'export PATH="$PROJECT_ROOT/localbin:$PATH"' >> "$CFG"
: > "$CLI_LOG"; touch "$ALLOW"; run reviewer case-01-existing-defect-outside-diff
[ "$RC" = 0 ] || fail "B2 PATH: exit $RC"
grep -q '^localbin$' "$CLI_LOG" && [ "$(grep -c '^codex exec$' "$CLI_LOG")" = 1 ] || fail "B2 PATH: config 의 PATH 로 프로젝트의 codex 가 불리지 않았다: $(cat "$CLI_LOG")"
cp "$TMP/cfg.keep" "$CFG"; printf '%s\n' 'CODEX_BIN="$PROJECT_ROOT/localbin/codex"' >> "$CFG"
: > "$CLI_LOG"; touch "$ALLOW"; run reviewer case-01-existing-defect-outside-diff
[ "$RC" = 0 ] || fail "B2 \$PROJECT_ROOT: exit $RC"
grep -q '^localbin$' "$CLI_LOG" && [ "$(grep -c '^codex exec$' "$CLI_LOG")" = 1 ] || fail "B2 \$PROJECT_ROOT: 프로젝트 루트 아래 실행 파일이 불리지 않았다: $(cat "$CLI_LOG")"
cp "$TMP/cfg.keep" "$CFG"
pass "B2. config 의 PATH·\$PROJECT_ROOT 로 정한 CLI — 전역의 같은 이름이 아니라 프로젝트의 실행 파일이 불린다"
smoke_case_done B2; fi

# ---------- L1 ----------
if smoke_case L1; then
reply_approve
# 로더(paths.sh)는 스킬의 소스 저장소(rust/crates/feature-contract/Cargo.toml + .claude/feature/config.sh)에서 프로젝트 설정을 고른다 — 템플릿과 값이 다르게 둔다
config_fixture_set "$CFG" CODEX_BACKEND legacy_exec
proj_cfg 'CODEX_BACKEND="app_server"'
mkdir -p "$COPY/rust/crates/feature-contract"; : > "$COPY/rust/crates/feature-contract/Cargo.toml"
real_backend="$(cd "$COPY" && bash -c 'source .claude/skills/feature/scripts/lib/bootstrap.sh > /dev/null 2>&1 && printf "%s %s" "$FEATURE_CONFIG_FILE" "$(role_backend REVIEWER)"')"
[ "$real_backend" = "$PROJ_CFG codex_app_server" ] || fail "L1: 전제 — 실제 bootstrap 이 프로젝트 설정의 app_server 를 고르지 않는다: $real_backend"
run reviewer --conditions production --resolve case-10-round2-old-issue; [ "$RC" = 0 ] || fail "L1 --resolve: exit $RC"
rec '.production_binding.backend == "codex_app_server" and (.cases[0] | .requested.backend == "codex_app_server" and .backend_forced == false and .execution_reason == "FIXTURE_NEEDS_CLI_BACKEND:app_server")' "L1 --resolve: 실제 bootstrap 과 다르다"
: > "$CLI_LOG"; : > "$FAKE_LOG"; touch "$ALLOW"; run reviewer --conditions production case-01-existing-defect-outside-diff
[ "$RC" = 0 ] || fail "L1: 프로젝트 설정으로 사례가 돌지 않았다(exit $RC)"
rec '.cases[0] | .status == "PASS" and .requested.backend == "codex_app_server" and .observed.backend == "codex_app_server"' "L1: 사례가 프로젝트 설정의 backend 로 돌지 않았다"
[ ! -s "$CLI_LOG" ] || fail "L1: 템플릿의 legacy CLI 가 불렸다: $(cat "$CLI_LOG")"
rm -rf "$COPY/rust"; proj_cfg; cp "$TMP/cfg.keep" "$CFG"
pass "L1. 로더가 고르는 프로젝트 설정 — --resolve 가 실제 bootstrap 과 같고(app_server), 사례도 그 backend 로 돈다(템플릿의 legacy_exec 아님)"
smoke_case_done L1; fi

# ---------- W3 ----------
if smoke_case W3; then
# 리뷰어 사례의 changed/ 가 소스 저장소 표식과 backend 를 바꾸는 프로젝트 설정을 넣는다 — 사례 로더의 설정 파일 선택이 사례 준비 뒤에 바뀐다
W3_CHANGED="$COPY/tests/reviewer-cases/case-01-existing-defect-outside-diff/changed"
mkdir -p "$W3_CHANGED/rust/crates/feature-contract" "$W3_CHANGED/.claude/feature"; : > "$W3_CHANGED/rust/crates/feature-contract/Cargo.toml"
printf '%s\n' 'source "$FEATURE_SKILL_DIR/config.sh"' 'CODEX_BACKEND="legacy_exec"' > "$W3_CHANGED/.claude/feature/config.sh"
: > "$CLI_LOG"; : > "$FAKE_LOG"; touch "$ALLOW"; run reviewer --conditions production case-01-existing-defect-outside-diff
[ "$RC" = 1 ] || fail "W3: 사례 준비 뒤 backend 가 계획과 다른데 exit $RC"
rec '.cases[0] | .status == "ERROR" and .execution == "not-run" and .requested.backend == "codex_app_server"' "W3"
grep -q 'FIXTURE_ROUTE_MISMATCH:.*REVIEWER 요청 설정 backend=codex_cli(계획 codex_app_server)' "$TMP/out.log" || fail "W3: 이유에 다른 필드(backend)가 없다"
! grep -q 'REVIEWER=.*(기대' "$TMP/out.log" || fail "W3: 전제 — 실행 파일까지 달라졌다"
no_calls W3
rm -rf "$W3_CHANGED/rust" "$W3_CHANGED/.claude"
pass "W3. 사례 준비가 사례 로더의 설정 파일 선택을 바꾸면 평가 호출 직전 확인이 잡는다 — 호출 0회 ERROR(이유에 그 필드)"
smoke_case_done W3; fi

# ---------- C2 ----------
if smoke_case C2; then
: > "$CLI_LOG"; : > "$FAKE_LOG"
printf '{"verdict":"APPROVE","issues":[]}' > "$TMP/c2-reviewer.json"; printf '{"verdict":"PASS","blocking_issues":[]}' > "$TMP/c2-validator.json"
printf '{"verdict":"APPROVE","issues":[]}' > "$TMP/c2-reviewer-exp.json"; printf '{"verdict":"PASS","issues":[]}' > "$TMP/c2-validator-exp.json"
printf '{"verdict":"REQUEST_CHANGES","issues":[]}' > "$TMP/c2-reviewer-bad.json"; printf '{"verdict":"BLOCK","issues":[]}' > "$TMP/c2-validator-bad.json"
for tail_line in "SIDE=\"\$(: >> $(printf '%q' "$TMP/c2-side"))\"" 'return 3'; do
  cp "$TMP/cfg.keep" "$CFG"; printf '%s\n' "$tail_line" >> "$CFG"
  for role in reviewer validator; do
    # 옵션은 compare 앞에 와도 된다(docs/testing.md — 위치 무관)
    for opts in "" "--conditions production" "-j 1"; do
      run "$role" $opts compare "$TMP/c2-$role.json" "$TMP/c2-$role-exp.json"
      [ "$RC" = 0 ] && grep -q '^\[OK\] 일치$' "$TMP/out.log" || fail "C2 $role($tail_line, '$opts'): 같은 결과의 대조가 일치가 아니다(exit $RC)"
      run "$role" $opts compare "$TMP/c2-$role-bad.json" "$TMP/c2-$role-exp.json"
      [ "$RC" = 1 ] && grep -q '^\[DIFF\] ' "$TMP/out.log" || fail "C2 $role($tail_line, '$opts'): 다른 결과의 대조가 불일치가 아니다(exit $RC)"
    done
  done
done
[ ! -e "$TMP/c2-side" ] || fail "C2: compare 가 config 의 명령 치환을 실행했다"
cp "$TMP/cfg.keep" "$CFG"
no_calls C2
pass "C2. compare 는 설정을 실행하지 않는다 — 명령 치환 부작용 없음, return 3 으로 끝나는 config 에도 대조 결과(일치·불일치) 그대로"
smoke_case_done C2; fi

echo "smoke-regression-conditions 전부 통과"
