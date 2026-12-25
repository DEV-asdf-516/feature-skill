#!/usr/bin/env bash
# =============================================================
# 리뷰어 판정 감도 회귀 — 고정 픽스처로 실제 리뷰어(config.sh 의 REVIEWER_MODEL/EFFORT, CLI 는 모델 이름 또는 REVIEWER_CLI 로 라우팅)를 돌린다.
# 사용법:
#   bash tests/reviewer-regression.sh                 # 전 사례
#   bash tests/reviewer-regression.sh case-03-...     # 사례 하나만
#   bash tests/reviewer-regression.sh -j 3            # 사례를 동시에 3개까지 (기본 1 = 직렬, 최대 4)
#   bash tests/reviewer-regression.sh --conditions production   # 덮어쓰기·backend 강제 없이 운영 설정 그대로(기본은 override). 띄울 수 없는 사례는 NOT_RUN(실패가 없으면 exit 4)
#   bash tests/reviewer-regression.sh --resolve                 # 조건·요청 설정·대체 경계만 기록하고 끝낸다(모델 호출 0회, 승인 불필요)
#   bash tests/reviewer-regression.sh compare <reviewer-round-json> <expected.json>   # 결과 파일만 대조
# 비용: 사례당 실제 리뷰어 호출 1회(Round 2 사례도 1회 — Round 1 리뷰와 수정자는 고정 픽스처로 대체).
# 병렬(-j 2 이상): 첫 사례를 혼자 먼저 돌려 실행 오류가 없을 때만 나머지를 띄운다. 사례 출력은 끝난 순서대로 사례 단위로 묶여 나온다(tests/regression-pool.sh).
# 대조 기준: verdict 일치 + issues 개수 일치 + expected.issues 각각을 만족하는 이슈 존재.
#   expected 이슈 필드는 정확 일치(action, category …) 또는 `<field>_any_of` 배열로 허용 집합을 준다.
# 픽스처: base/(HEAD 커밋) → changed/(워커 결과 작업 트리). Round 2 사례는 changed/ 가 Round 1 시점이고
#   가짜 claude 가 Round 1 리뷰(prev-review.json)와 수정자(fixed/ 적용 + 수정자 disposition 파일에 decisions-round1.jsonl)를 대신한 뒤
#   Round 2 만 실제 리뷰어가 돈다.
# 계약 입력: .agent-work/{request.txt, contract.toon(feature_id reviewer-case), decisions.jsonl} 와 worker-result.json 만 적재한다 —
#   contract.toon(버전 1)을 초안으로 두고 contract_fixture_accept 가 이전 런타임이 수용한 계약으로 검사해 심는다. 구 .agent-work/*.md 는 남아 있지만 복사하지 않는다.
# =============================================================
set -euo pipefail
unset CDPATH   # 상속된 CDPATH 는 상대 경로 cd 가 경로를 출력하게 해 $(cd … && pwd) 결과를 깨뜨린다
SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CASES_DIR="$SOURCE_ROOT/tests/reviewer-cases"
REVIEWER_FEATURE_ID="reviewer-case"   # 모든 사례 contract.toon 의 feature_id
compare() { # result.json expected.json → 0 일치 / 1 불일치 (차이는 stdout)
  jq -e --slurpfile exp "$2" '
    def matches($want):
      . as $issue
      | [ $want | to_entries[]
          | if (.key | endswith("_any_of")) then ($issue[(.key | sub("_any_of$"; ""))] as $v | (.value | index([$v])) != null)
            else ($issue[.key] == .value) end
        ] | all;
    $exp[0] as $e
    | (.verdict == $e.verdict) as $v_ok
    | ((.issues | length) == ($e.issues | length)) as $n_ok
    | ([ $e.issues[] as $want | any(.issues[]; matches($want)) ] | all) as $m_ok
    | if ($v_ok and $n_ok and $m_ok) then true
      else error("verdict=\(.verdict)(기대 \($e.verdict)) issues=\(.issues|length)(기대 \($e.issues|length)) 매칭=\($m_ok) 실제: \([.issues[] | {id,action,category,evidence_type,origin,code_refs}])")
      end' "$1" >/dev/null
}
diff_msg() { printf '%s' "${1#*error (at*): }"; }

# 사례 실행기(-j N 동시 실행·첫 사례 선행 확인·결과 파일 집계)와 실행 조건(--conditions·--resolve)·실행 기록. source 와 옵션 읽기는 설정을 읽지 않는다
source "$SOURCE_ROOT/tests/regression-pool.sh"
regression_parse_args "$@"; set -- ${REGRESSION_ARGS[@]+"${REGRESSION_ARGS[@]}"}

# 결과 파일만 대조하는 명령은 설정을 읽지도 실행하지도 않는다 — 아래 설정 스냅샷(사용자 config 실행)보다 먼저 끝낸다
if [ "${1:-}" = compare ]; then
  if out="$(compare "$2" "$3" 2>&1)"; then echo "[OK] 일치"; else echo "[DIFF] $(diff_msg "$out")"; exit 1; fi
  exit 0
fi

source "$SOURCE_ROOT/tests/contract-fixture.sh"
source "$SOURCE_ROOT/tests/config-fixture.sh"
regression_apply_config   # 운영 설정 스냅샷 + tests/regression.config.sh 덮어쓰기 → SRC_CONFIG(승인 파일 소모 전에 검사)

# 사례 이름 인자는 승인 파일을 소모하기 전에 검사한다 (오타·셸 주석 잔재 '#' 로 승인이 낭비되지 않게)
if [ -n "${1:-}" ] && [ ! -f "$CASES_DIR/$1/expected.json" ]; then
  echo "[FAIL] 일치하는 회귀 사례가 없음: $1 (승인 파일은 소모하지 않음). 사용 가능: $(ls "$CASES_DIR" | tr '\n' ' ')" >&2; exit 1
fi

regression_conditions_init REVIEWER
REVIEWER_MOCKED='[{"role":"DESIGNER","step":"합의 계약","replaced_by":"사례의 contract.toon"},{"role":"WORKER","step":"구현 결과","replaced_by":"사례의 changed/ 와 worker-result.json"},{"role":"VALIDATOR","step":"impl 합의 PASS 체크포인트","replaced_by":"fake-codex-pass"}]'
REVIEWER_ROUND2_MOCKED="$(jq -c '. + [{role:"REVIEWER", step:"Round 1 리뷰", replaced_by:"가짜 CLI(prev-review.json)"}, {role:"FIXER", step:"Round 1 수정", replaced_by:"가짜 CLI(fixed/ 와 decisions-round1.jsonl)"}]' <<< "$REVIEWER_MOCKED")"
selected_names=""; case_dirs=()   # 사례 경로는 배열이다 — 저장소 경로에 공백이 있어도 갈라지지 않는다(이름만 공백 구분 목록)
for case_dir in "$CASES_DIR"/case-*/; do
  case_dir="${case_dir%/}"; name="$(basename "$case_dir")"
  [ -z "${1:-}" ] || [ "$1" = "$name" ] || continue
  selected_names="$selected_names $name"; case_dirs+=("$case_dir")
  # Round 2 가짜(fake-common)는 리뷰어·수정자 호출을 CLI 가 아니라 인자 형태로 가르므로 두 CLI 를 다 받는다
  if [ "$(jq -r '.round // 1' "$case_dir/expected.json")" = 2 ]; then regression_plan_case "$name" 2 1 "REVIEWER:any FIXER:any" "$REVIEWER_ROUND2_MOCKED"
  else regression_plan_case "$name" 1 1 "" "$REVIEWER_MOCKED"; fi
done
if [ -z "$selected_names" ]; then
  echo "[FAIL] 일치하는 회귀 사례가 없음: ${1:-$CASES_DIR/case-*}" >&2; exit 1
fi
regression_conditions_begin "${REVIEWER_REGRESSION_DIR:-}"

# ---------- 유료 실행 승인 게이트 ----------
# 이 스크립트는 실제 LLM CLI 를 부르고 비용이 든다. 사용자가 명시적으로 승인한 실행만 허용한다:
# 사용자 지시 후 `touch .claude/ALLOW_REAL_LLM_REGRESSION` (1회용 — 실행 시 소모). 오케스트레이터가 지시 없이 만들면 안 된다.
APPROVAL_FILE="$SOURCE_ROOT/.claude/ALLOW_REAL_LLM_REGRESSION"
if [ ! -f "$APPROVAL_FILE" ]; then
  echo "[BLOCK] 이 회귀는 실제 claude/codex 호출과 비용이 발생합니다. 사용자 승인 후 1회용 허용 파일을 만든 뒤 다시 실행: touch $APPROVAL_FILE" >&2
  exit 3
fi
regression_require_bins jq uuidgen envsubst git   # 실패할 수 있는 설치 확인은 승인 파일을 소모하기 전에 — 평가 역할의 CLI 만 필수다(수정자는 가짜이거나 부르지 않는다)
mkdir -p "$SOURCE_ROOT/.agent-work"
mv "$APPROVAL_FILE" "$SOURCE_ROOT/.agent-work/ALLOW_REAL_LLM_REGRESSION.used.$(date +%s)"   # 한 번 쓴 승인은 재사용하지 않는다

change_me="$(regression_change_me REVIEWER_MODEL REVIEWER_EFFORT FIXER_MODEL FIXER_EFFORT)" || { echo "[FAIL] $SRC_CONFIG 를 끝까지 source 하지 못했다" >&2; exit 1; }
if [ -n "$change_me" ]; then
  echo "[FAIL] config.sh 의 리뷰어/수정자 설정($change_me) CHANGE_ME 를 먼저 채우세요." >&2; exit 1
fi
echo "리뷰어 CLI: $(jq -r .cli <<< "$(_rp_case_binding 1)")"

regression_scratch "${REVIEWER_REGRESSION_DIR:-}"
regression_record_start
echo "작업 디렉터리: $SCRATCH (결과 JSON·로그 보존)"
mark_fail() { echo "  [FAIL] $1"; }

# DOC_GAP 사례의 전제: 리뷰어 DOC_GAP 을 기록하는 _doc_gap_write 는 impl 문서가 승인된 상태(consensus-impl.json PASS 가
# 현재 입력 지문에 유효)를 요구한다. 픽스처 문서를 "합의 완료로 간주" 하는 것만으로는 그 기록이 거부돼 exit 1 로 끝난다.
# 워커 회귀(tests/worker-regression.sh)의 fake_impl_consensus_pass 와 같은 방식으로 production consensus-loop.sh 를
# 가짜 검증자(PASS 리뷰를 -o 경로에 씀)로 한 번 돌려 러너가 인정하는 체크포인트를 만든다. 검증·지문 로직은 복제하지 않는다.
SRC_RUNTIME_LIB="$SOURCE_ROOT/.claude/skills/feature/scripts/lib/runtime.sh"
VALIDATOR_CONTRACT_CFG="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$SRC_RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
[ -n "$VALIDATOR_CONTRACT_CFG" ] || { echo "[FAIL] scripts/lib/runtime.sh 의 VALIDATOR_CONTRACT_VERSION 을 읽지 못함" >&2; exit 1; }
FAKE_PASS_CODEX="$SCRATCH/fake-codex-pass"
printf '%s\n' \
  '#!/usr/bin/env bash' \
  'out=""; while [ "$#" -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; *) shift;; esac; done' \
  '[ -n "$out" ] || exit 9' \
  'printf '\''{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}\n'\'' "$FAKE_PASS_CONTRACT" > "$out"' \
  > "$FAKE_PASS_CODEX"
chmod +x "$FAKE_PASS_CODEX"
fake_impl_consensus_pass() { # target-root → 0 성공 / 1 실패(메시지 stderr). 로그는 저장소 밖(target 의 형제 파일)
  local root="$1" cfg="$1/.claude/skills/feature/config.sh" routes
  # 보관본으로 합의 루프 뒤 그대로 되돌린다(리뷰어·수정자 호출은 케이스별 래퍼로). 검증자는 모델과 무관하게 가짜 codex exec 로 간다 —
  # CLAUDE_BACKEND=legacy_cli 는 Claude 모델에 VALIDATOR_CLI=codex 를 허용한다(native 는 ROLE_CLI_CONFLICT). 체크포인트 지문은 config 를 읽지 않는다
  cp "$cfg" "$cfg.fixture-keep"
  config_fixture_set "$cfg" VALIDATOR_CLI codex CLAUDE_BACKEND legacy_cli CODEX_BACKEND legacy_exec CODEX_BIN "$FAKE_PASS_CODEX"
  if ! routes="$(regression_fixture_routes "$root" "VALIDATOR=$FAKE_PASS_CODEX")"; then
    mv "$cfg.fixture-keep" "$cfg"; echo "impl 합의 준비의 검증자 라우팅이 가짜가 아니다(호출 0회): $routes" >&2; return 1
  fi
  if ! (cd "$root" && FAKE_PASS_CONTRACT="$VALIDATOR_CONTRACT_CFG" FEATURE_LIVE_TEE=1 CONTRACT_FEATURE_ID="$REVIEWER_FEATURE_ID" bash .claude/skills/feature/scripts/consensus-loop.sh impl) > "$root.consensus-setup.log" 2>&1; then
    mv "$cfg.fixture-keep" "$cfg"; echo "impl 합의 PASS 체크포인트 생성 실패 — $root.consensus-setup.log" >&2; return 1
  fi
  mv "$cfg.fixture-keep" "$cfg"
  (cd "$root" && source .claude/skills/feature/scripts/lib/bootstrap.sh && consensus_pass_current impl) \
    || { echo "impl 합의 PASS 가 현재 입력 지문에 유효하지 않음(production consensus_pass_current) — $root/.agent-work/consensus-impl.json" >&2; return 1; }
}

# 실제 CLI 래퍼(regression_capture_wrapper): 호출 인자·프롬프트를 사례별로 남기고 중첩 실행 차단 변수를 지운 채 같은 인자로 넘긴다.
# 호출 카운터와 픽스처는 저장소 밖(target 의 형제 디렉터리)에 둔다 — 저장소 안에 두면 리뷰 중 작업 트리 지문이 바뀐다.
# 역할은 CLI 가 아니라 호출 인자 형태로 구분한다: 리뷰어는 스키마 플래그(--json-schema / --output-schema)를 받고 수정자는 받지 않는다.
# Round 2 사례에서만 첫 리뷰어 호출을 고정 prev-review.json 으로 바꾸고 수정자 호출을 fixed/ 적용으로 바꾼다. 이후 리뷰어는 실제 CLI.
write_fakes() { # target case_dir round → stdout 두 줄: <claude bin> <codex bin>
  local target="$1" case_dir="$2" round="$3" side="$1.side"
  mkdir -p "$side"
  regression_capture_wrapper "$REGRESSION_REAL_CLAUDE" "$side/real-claude"
  regression_capture_wrapper "$REGRESSION_REAL_CODEX" "$side/real-codex"
  # 공통 역할 분기 본문. \$1 = claude|codex
  cat > "$side/fake-common" <<EOF
#!/usr/bin/env bash
set -euo pipefail
kind="\$1"; shift
is_reviewer=0; out=""
# CLI 능력 확인(--help/--version — 예: codex exec resume --help)은 역할 호출이 아니다. 실제 CLI 로 넘긴다
# (수정자 분기로 새면 fixed/ 가 다시 적용되고 decisions 가 중복 기록된다).
for a in "\$@"; do case "\$a" in --help|--version) exec "$side/real-\$kind" "\$@";; esac; done
for a in "\$@"; do case "\$a" in --json-schema|--output-schema) is_reviewer=1;; esac; done
if [ "\$is_reviewer" -eq 1 ]; then
  count_file="$side/.reviewer-calls"; n=\$(( \$(cat "\$count_file" 2>/dev/null || echo 0) + 1 )); printf '%s' "\$n" > "\$count_file"
  if [ "\$n" -eq 1 ]; then
    if [ "\$kind" = claude ]; then
      jq -n -c --slurpfile r "$case_dir/prev-review.json" '{structured_output: \$r[0], session_id:"fake", total_cost_usd:0, usage:{input_tokens:0,output_tokens:0,cache_read_input_tokens:0,cache_creation_input_tokens:0}}'
    else
      while [ "\$#" -gt 0 ]; do case "\$1" in -o) out="\$2"; shift 2;; *) shift;; esac; done
      # codex 세션 계약: 리뷰어 key 는 라운드를 잇는다 — 세션 수용(role_session_accept)이 이번 호출 이벤트의 thread.started 를 요구한다
      printf '{"type":"thread.started","thread_id":"fake-reviewer-round1"}\\n'
      cp "$case_dir/prev-review.json" "\$out"
    fi
    exit 0
  fi
  # 가짜 1차 리뷰어의 세션은 실제로 없다. codex: exec resume <id> 를 새 exec 로 열고, 새 thread 의 thread.started 는
  # 원장(가짜 id)과 대조되지 않게 걸러 낸다(재개 대조는 이벤트에 thread id 가 보일 때만 한다).
  if [ "\$kind" = codex ] && [ "\${1:-}" = exec ] && [ "\${2:-}" = resume ]; then
    shift 3
    set +e
    "$side/real-codex" exec "\$@" | grep -v '"type":"thread.started"'
    rc=\${PIPESTATUS[0]}
    exit "\$rc"
  fi
  # claude: 가짜가 받은 --session-id 는 실제 세션을 만들지 않았으므로, 실제 리뷰어의 --resume <id> 를 --session-id <id> 로 바꿔 새로 연다
  args=(); while [ "\$#" -gt 0 ]; do case "\$1" in --resume) args+=(--session-id "\$2"); shift 2;; *) args+=("\$1"); shift;; esac; done
  exec "$side/real-\$kind" "\${args[@]}"
fi
# 수정자: fixed/ 를 적용하고 러너가 만든 최신 수정자 disposition 파일에 판정을 쓴다(원장 append 는 러너가 한다)
cp -R "$case_dir/fixed/." "$target/"
disp="\$(ls -t "$target/.agent-work/reviews/"impl-attempt-*/fixer-dispositions-round-*.jsonl 2>/dev/null | grep -v '\.accepted\.jsonl\$' | head -1 || true)"
[ -n "\$disp" ] || disp="\$(ls -td "$target/.agent-work/reviews/"impl-attempt-* | head -1)/fixer-dispositions-round-01.jsonl"
cp "$case_dir/decisions-round1.jsonl" "\$disp"
[ "\$kind" = codex ] || printf '{"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":0,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}\\n'
EOF
  printf '#!/usr/bin/env bash\nexec bash "%s/fake-common" claude "$@"\n' "$side" > "$side/fake-claude"
  printf '#!/usr/bin/env bash\nexec bash "%s/fake-common" codex "$@"\n' "$side" > "$side/fake-codex"
  chmod +x "$side/real-claude" "$side/real-codex" "$side/fake-claude" "$side/fake-codex"
  if [ "$round" = 2 ]; then printf '%s\n%s\n' "$side/fake-claude" "$side/fake-codex"; else printf '%s\n%s\n' "$side/real-claude" "$side/real-codex"; fi
}

# 사례 하나 — 실행기(tests/regression-pool.sh)가 서브셸로 부른다. 집계는 결과 파일(regression_result)로만 한다.
run_reviewer_case() { # case_dir
  local case_dir="$1" name round expected_verdict target cfg claude_bin codex_bin max_rounds setup_err rc result out cli routes
  name="$(basename "$case_dir")"
  round="$(jq -r '.round // 1' "$case_dir/expected.json")"
  expected_verdict="$(jq -r '.verdict' "$case_dir/expected.json")"
  target="$SCRATCH/$name"; mkdir -p "$target"; git -C "$target" init -q
  bash "$SOURCE_ROOT/tests/embedded-install.sh" "$target" >/dev/null
  cfg="$target/.claude/skills/feature/config.sh"
  cp "$SRC_CONFIG" "$cfg"   # 운영 설정 스냅샷 그대로
  { read -r claude_bin; read -r codex_bin; } < <(write_fakes "$target" "$case_dir" "$round")
  if [ "$round" = 2 ]; then max_rounds=1; else max_rounds=0; fi   # Round 1 사례는 리뷰 1회, 수정자 없음
  # 프로젝트 검사 명령은 원본 저장소의 파일을 부른다 — 사례 저장소에는 그 대상이 없다
  config_fixture_set "$cfg" TEST_CMD true LINT_CMD true CONTRACT_PREFLIGHT_CMD "" FAST_CHECK_CMD "" UNIT_CHECK_CMD "" RISK_VERIFY_CMD "" \
    MAX_IMPL_ROUNDS "$max_rounds" CLAUDE_BIN "$claude_bin" CODEX_BIN "$codex_bin"
  # Round 2 사례는 가짜 Round 1 리뷰어·수정자가 CLI 규약만 안다. production 에서는 리뷰어 backend 가 이미 CLI 인 경우에만 여기 온다(아니면 NOT_RUN)
  if [ "$REGRESSION_CONDITIONS" = override ] || [ "$round" = 2 ]; then config_fixture_set "$cfg" CLAUDE_BACKEND legacy_cli CODEX_BACKEND legacy_exec; fi
  cli="$(regression_case_cli "$name")"
  if [ "$round" = 2 ]; then routes=("REVIEWER=$target.side/fake-$cli" "FIXER=$target.side/fake-$(regression_route legacy role_cli FIXER)")
  else routes=("REVIEWER=$target.side/real-$cli"); fi
  cp -R "$case_dir/base/." "$target/"
  (cd "$target" && git add -A && git -c user.email=t@t -c user.name=t commit -qm fixture)
  mkdir -p "$target/.agent-work"
  cp "$case_dir/.agent-work/request.txt" "$target/.agent-work/request.txt"
  cp "$case_dir/.agent-work/contract.toon" "$target/.agent-work/contract-draft.toon"
  cp "$case_dir/.agent-work/decisions.jsonl" "$target/.agent-work/decisions.jsonl"
  cp "$case_dir/.agent-work/worker-result.json" "$target/.agent-work/worker-result.json"
  git -C "$target" rev-parse 'HEAD^{tree}' > "$target/.agent-work/worker-baseline.tree"   # 워커 진입 기준선 = base/ 커밋
  if ! setup_err="$(contract_fixture_accept "$target" "$REVIEWER_FEATURE_ID" 1 2>&1)"; then
    echo "=== $name (round $round) ==="; mark_fail "계약 초안 수용 실패(리뷰어 호출 0회): $setup_err"; regression_result ERROR; return 0
  fi
  if ! setup_err="$(fake_impl_consensus_pass "$target" 2>&1)"; then
    echo "=== $name (round $round) ==="; mark_fail "픽스처 준비 실패(리뷰어 호출 0회): $setup_err"; regression_result ERROR; return 0
  fi
  cp -R "$case_dir/changed/." "$target/"
  # 가짜·래퍼라고 계획한 역할이 러너가 읽을 사례 config 에서 실제로 그 실행 파일·요청 설정으로 가는지 — 사례 준비가 다 끝난 지금, 리뷰 루프 바로 앞에서 본다. 아니면 아무것도 부르지 않고 ERROR
  if ! setup_err="$(regression_fixture_routes "$target" "${routes[@]}")"; then
    echo "=== $name (round $round) ==="; mark_fail "사례 config 의 라우팅이 계획과 다르다(리뷰어 호출 0회): $setup_err"; regression_result ERROR; return 0
  fi

  echo "=== $name (round $round) ==="
  set +e
  (cd "$target" && FEATURE_LIVE_TEE=1 CONTRACT_FEATURE_ID="$REVIEWER_FEATURE_ID" bash .claude/skills/feature/scripts/impl-review-loop.sh) > "$target.run.log" 2>&1
  rc=$?
  set -e
  # APPROVE 는 exit 0, REQUEST_CHANGES 는 라운드 소진/ASK_USER(exit 2) 또는 DOC_GAP(exit 3). 그 외는 러너/리뷰어 오류다.
  result="$target/.agent-work/reviews/impl-attempt-01/reviewer-round-$(printf '%02d' "$round").json"
  # exit 0/2/3 이 아니면 러너·리뷰어 실행 오류(ERROR)다. 0/2/3 인데 기대 verdict 와 짝이 안 맞으면 판정 불일치(FAIL)다.
  case "$expected_verdict:$rc" in
    APPROVE:0|REQUEST_CHANGES:2|REQUEST_CHANGES:3) ;;
    *:0|*:2|*:3) mark_fail "기대와 다른 종료: 기대 verdict=$expected_verdict, exit=$rc — $target.run.log"
                 if [ -f "$result" ] && ! out="$(compare "$result" "$case_dir/expected.json" 2>&1)"; then echo "    [DIFF] $(diff_msg "$out")"; fi
                 regression_result FAIL; return 0;;
    *) mark_fail "비정상 종료: 기대 verdict=$expected_verdict, exit=$rc — $target.run.log"; tail -10 "$target.run.log" | sed 's/^/    /'
       regression_result ERROR; return 0;;
  esac
  [ -f "$result" ] || { mark_fail "리뷰어 결과 없음: $result"; regression_result ERROR; return 0; }
  if out="$(compare "$result" "$case_dir/expected.json" 2>&1)"; then
    echo "  [OK]"; regression_result PASS
  else
    mark_fail "$(diff_msg "$out")"; regression_result FAIL
    if [ "$round" = 2 ]; then echo "    Round 2 인과 확인용 수정 diff: $target/.agent-work/reviews/impl-attempt-01/fix-diff-round-02.patch"; fi
  fi
  # 자연어 본문은 자동 대조하지 않는다 — required_outcome 이 처방(기법)이 아니라 결과인지는 사람이 본다.
  jq -r '.issues[]? | "    [\(.id)] required_outcome: \(.required_outcome)"' "$result"
}

echo "동시 실행: $REGRESSION_JOBS"
regression_run_cases run_reviewer_case "${case_dirs[@]}"   # 평범한 명령으로 부른다('|| …' 문맥이면 사례 서브셸의 set -e 가 꺼진다)

selected=0; pass=0; fail=0; invalid=0; notrun=0; failed_list=""
for name in $selected_names; do
  selected=$((selected + 1))
  if [ ! -f "$SCRATCH/$name.rc" ]; then notrun=$((notrun + 1)); fail=$((fail + 1)); failed_list="$failed_list $name"; continue; fi
  case "$(regression_status_of "$name")" in
    PASS) pass=$((pass + 1));;
    NOT_RUN) ;;   # 통과·실패 어느 쪽도 아니다 — regression_finish 가 따로 센다
    ERROR) invalid=$((invalid + 1)); fail=$((fail + 1)); failed_list="$failed_list $name";;
    *) fail=$((fail + 1)); failed_list="$failed_list $name";;
  esac
done
echo; echo "통과 $pass / 실패 $fail (실행 오류 $invalid / 미실행 $notrun)"
echo "$REGRESSION_CONFIG_SUMMARY"
regression_finish
[ "$fail" -eq 0 ] || { for name in $failed_list; do echo "  - $name"; done; exit 1; }
[ "$REGRESSION_NOT_RUN" -eq 0 ] || exit "$REGRESSION_NOT_RUN_EXIT"
