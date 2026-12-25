#!/usr/bin/env bash
# =============================================================
# 검증자 판정 감도 회귀 — 고정 픽스처로 실제 검증자(codex, config.sh 의 VALIDATOR_MODEL/EFFORT)를 돌린다.
# 사용법:
#   bash tests/validator-regression.sh                 # 전 사례
#   bash tests/validator-regression.sh case-02-...     # 사례 하나만
#   bash tests/validator-regression.sh -j 3            # 사례를 동시에 3개까지 (기본 1 = 직렬, 최대 4)
#   bash tests/validator-regression.sh --conditions production   # 덮어쓰기·backend 강제 없이 운영 설정 그대로(기본은 override). 띄울 수 없는 사례는 NOT_RUN(실패가 없으면 exit 4)
#   bash tests/validator-regression.sh --resolve                 # 조건·요청 설정·대체 경계만 기록하고 끝낸다(모델 호출 0회, 승인 불필요)
#   bash tests/validator-regression.sh compare <validator-round-json> <expected.json>   # 결과 파일만 대조
# 비용: 사례당 실제 검증자 호출 1회. Round 2 사례(08b·23b·24b) 선택 시 대조군(requires_case)도 먼저 실행하므로 2회.
# Round 2 사례는 -j 와 무관하게 대조군(Round 1 사례)이 모두 끝난 뒤 두 번째 단계에서 돈다(직렬이어도 출력 순서상 맨 뒤).
# 병렬(-j 2 이상): 첫 사례를 혼자 먼저 돌려 실행·출력 오류가 없을 때만 나머지를 띄운다.
#   사례 출력은 끝난 순서대로 사례 단위로 묶여 나온다(tests/regression-pool.sh).
# 대조 기준: verdict 일치 + blocking_issues 개수 일치 + expected.issues 각각을 만족하는 이슈 존재.
#   expected 이슈 필드는 정확 일치(action, origin …) 또는 `<field>_any_of` 배열로 허용 집합을 준다.
# Round 2 사례(08b·23b·24b): 한 consensus-loop 프로세스 안에서 Round 1(가짜 codex 가 prev-review.json 을 그대로 출력)
#   → 가짜 디자이너(candidate 를 revised-input/contract.toon 으로 + disposition 파일을 decisions-round1.jsonl 로) → Round 2(실제 검증자) 로 진행한다.
# 사례 입력은 input/{request.txt, contract.toon, decisions.jsonl} 이다 — contract.toon(버전 1)을 초안으로 두고 contract_fixture_accept 가 이전 런타임이 수용한 계약으로 검사해 심는다.
# =============================================================
set -euo pipefail
unset CDPATH   # 상속된 CDPATH 는 상대 경로 cd 가 경로를 출력하게 해 $(cd … && pwd) 결과를 깨뜨린다
SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CASES_DIR="$SOURCE_ROOT/tests/validator-cases"
VALIDATOR_FEATURE_ID="validator-case"   # 모든 사례 contract.toon 의 feature_id
compare() { # result.json expected.json [full|gate] → 0 일치 / 1 불일치
  jq -e --slurpfile exp "$2" --arg mode "${3:-full}" '
    def matches($want):
      . as $issue
      | [ $want | to_entries[]
          | select($mode != "gate" or .key == "action" or .key == "action_any_of")
          | if (.key | endswith("_any_of")) then ($issue[(.key | sub("_any_of$"; ""))] as $v | (.value | index([$v])) != null)
            else ($issue[.key] == .value) end
        ] | all;
    # ponytail: 이슈가 적은 fixture의 완전 매칭. 이슈 수가 커지면 이분 매칭으로 교체.
    def matches_all($wants):
      if ($wants | length) == 0 then length == 0
      else . as $remaining | any(range(length);
        . as $i | ($remaining[$i] | matches($wants[0])) and
        ($remaining | del(.[$i]) | matches_all($wants[1:])))
      end;
    $exp[0] as $e
    | (.verdict == $e.verdict) as $v_ok
    | ((.blocking_issues | length) == ($e.issues | length)) as $n_ok
    | (.blocking_issues | matches_all($e.issues)) as $m_ok
    | if ($v_ok and $n_ok and $m_ok) then true
      else error("verdict=\(.verdict)(기대 \($e.verdict)) issues=\(.blocking_issues|length)(기대 \($e.issues|length)) 매칭=\($m_ok) 실제: \([.blocking_issues[] | {id,action,category,evidence_type,origin}])")
      end' "$1" >/dev/null
}
diff_msg() { printf '%s' "${1#*error (at*): }"; }

# 사례 실행기(-j N 동시 실행·첫 사례 선행 확인·결과 파일 집계)와 실행 조건(--conditions·--resolve)·실행 기록. source 와 옵션 읽기는 설정을 읽지 않는다
source "$SOURCE_ROOT/tests/regression-pool.sh"
regression_parse_args "$@"; set -- ${REGRESSION_ARGS[@]+"${REGRESSION_ARGS[@]}"}

# 결과 파일만 대조하는 명령은 설정을 읽지도 실행하지도 않는다 — 아래 설정 스냅샷(사용자 config 실행)보다 먼저 끝낸다
if [ "${1:-}" = compare ]; then
  if out="$(compare "$2" "$3" "${4:-full}" 2>&1)"; then echo "[OK] 일치"; else echo "[DIFF] $(diff_msg "$out")"; exit 1; fi
  exit 0
fi

source "$SOURCE_ROOT/tests/contract-fixture.sh"
source "$SOURCE_ROOT/tests/config-fixture.sh"
regression_apply_config   # 운영 설정 스냅샷 + tests/regression.config.sh 덮어쓰기 → SRC_CONFIG(승인 파일 소모 전에 검사)

# 사례 이름 인자는 승인 파일을 소모하기 전에 검사한다 (오타·셸 주석 잔재 '#' 로 승인이 낭비되지 않게)
if [ -n "${1:-}" ] && [ ! -f "$CASES_DIR/$1/expected.json" ]; then
  echo "[FAIL] 일치하는 회귀 사례가 없음: $1 (승인 파일은 소모하지 않음). 사용 가능: $(ls "$CASES_DIR" | tr '\n' ' ')" >&2; exit 1
fi

regression_conditions_init VALIDATOR
VALIDATOR_MOCKED='[{"role":"DESIGNER","step":"합의 계약","replaced_by":"사례의 input/contract.toon"}]'
VALIDATOR_ROUND2_MOCKED="$(jq -c '. + [{role:"VALIDATOR", step:"Round 1 검증", replaced_by:"fake-codex(prev-review.json)"}, {role:"DESIGNER", step:"Round 1 수정", replaced_by:"fake-claude(revised-input/ 와 decisions-round1.jsonl)"}]' <<< "$VALIDATOR_MOCKED")"
# Round 2 가짜: fake-codex 는 첫 호출만 대신하고 이후 호출은 실제 codex 로 넘긴다 — 디자이너가 codex 로 가면 디자이너 호출이 유료가 된다
VALIDATOR_ROUND2_ROUTES="VALIDATOR:codex DESIGNER:claude"
requested_dependency=""
if [ -n "${1:-}" ]; then
  requested_dependency="$(jq -r '.requires_case // empty' "$CASES_DIR/$1/expected.json")"
  # 고른 Round 2 사례를 이 조건으로 띄울 수 없으면 대조군만 유료로 돌리지 않는다
  if [ -n "$(regression_blocked_reason 1 "$VALIDATOR_ROUND2_ROUTES")" ]; then requested_dependency=""; fi
fi
# 선택: Round 2 사례(requires_case 있음)는 선행 대조군이 끝난 뒤 두 번째 단계에서만 띄운다 — 병렬이어도 순서 의존이 깨지지 않는다.
selected_names=""; phase1=(); phase2=()   # 사례 경로는 배열이다 — 저장소 경로에 공백이 있어도 갈라지지 않는다(이름만 공백 구분 목록)
for case_dir in "$CASES_DIR"/case-*/; do
  case_dir="${case_dir%/}"; name="$(basename "$case_dir")"
  [ -z "${1:-}" ] || [ "$1" = "$name" ] || [ "$requested_dependency" = "$name" ] || continue
  selected_names="$selected_names $name"
  if [ -n "$(jq -r '.requires_case // empty' "$case_dir/expected.json")" ]; then phase2+=("$case_dir"); else phase1+=("$case_dir"); fi
  if [ "$(jq -r '.round // 1' "$case_dir/expected.json")" = 2 ]; then regression_plan_case "$name" 2 1 "$VALIDATOR_ROUND2_ROUTES" "$VALIDATOR_ROUND2_MOCKED"
  else regression_plan_case "$name" 1 0 "" "$VALIDATOR_MOCKED"; fi
done
if [ -z "$selected_names" ]; then
  echo "[FAIL] 일치하는 회귀 사례가 없음: ${1:-$CASES_DIR/case-*}" >&2; exit 1
fi
regression_conditions_begin "${VALIDATOR_REGRESSION_DIR:-}"

# ---------- 유료 실행 승인 게이트 ----------
# 이 스크립트는 실제 LLM CLI 를 부르고 비용이 든다. 사용자가 명시적으로 승인한 실행만 허용한다:
# 사용자 지시 후 `touch .claude/ALLOW_REAL_LLM_REGRESSION` (1회용 — 실행 시 소모). 오케스트레이터가 지시 없이 만들면 안 된다.
APPROVAL_FILE="$SOURCE_ROOT/.claude/ALLOW_REAL_LLM_REGRESSION"
if [ ! -f "$APPROVAL_FILE" ]; then
  echo "[BLOCK] 이 회귀는 실제 claude/codex 호출과 비용이 발생합니다. 사용자 승인 후 1회용 허용 파일을 만든 뒤 다시 실행: touch $APPROVAL_FILE" >&2
  exit 3
fi
regression_require_bins jq uuidgen envsubst git   # 실패할 수 있는 설치 확인은 승인 파일을 소모하기 전에 — 평가 역할의 CLI 만 필수다
mkdir -p "$SOURCE_ROOT/.agent-work"
mv "$APPROVAL_FILE" "$SOURCE_ROOT/.agent-work/ALLOW_REAL_LLM_REGRESSION.used.$(date +%s)"   # 한 번 쓴 승인은 재사용하지 않는다

change_me="$(regression_change_me VALIDATOR_MODEL VALIDATOR_EFFORT)" || { echo "[FAIL] $SRC_CONFIG 를 끝까지 source 하지 못했다" >&2; exit 1; }
if [ -n "$change_me" ]; then
  echo "[FAIL] config.sh 의 검증자 설정($change_me) CHANGE_ME 를 먼저 채우세요." >&2; exit 1
fi

regression_scratch "${VALIDATOR_REGRESSION_DIR:-}"
regression_record_start
echo "작업 디렉터리: $SCRATCH (결과 JSON·로그 보존)"
# 실제 CLI 앞의 래퍼: codex exec·claude -p 호출의 인자·프롬프트를 사례별로 남긴다(실행 기록의 prompt). App Server 호출은 그대로 넘긴다
mkdir -p "$SCRATCH/bin"
regression_capture_wrapper "$REGRESSION_REAL_CLAUDE" "$SCRATCH/bin/real-claude"
regression_capture_wrapper "$REGRESSION_REAL_CODEX" "$SCRATCH/bin/real-codex"

# Round 2 사례용 가짜 실행기: Round 1 검증자 호출만 고정 리뷰로 대체하고, 디자이너는 revised-input/contract.toon 을 candidate 에 쓴다
write_fakes() { # target case_dir real_codex
  local target="$1" case_dir="$2" real_codex="$3"
  cat > "$target/fake-codex" <<EOF
#!/usr/bin/env bash
# 첫 호출(Round 1): 고정 prev-review.json 을 -o 경로에 그대로 출력. 이후 호출: 실제 codex.
set -euo pipefail
count_file="$target/.codex-calls"; n=\$(( \$(cat "\$count_file" 2>/dev/null || echo 0) + 1 )); printf '%s' "\$n" > "\$count_file"
if [ "\$n" -eq 1 ]; then
  out=""; while [ "\$#" -gt 0 ]; do case "\$1" in -o) out="\$2"; shift 2;; *) shift;; esac; done
  cp "$case_dir/prev-review.json" "\$out"; exit 0
fi
exec "$real_codex" "\$@"
EOF
  cat > "$target/fake-claude" <<EOF
#!/usr/bin/env bash
# 디자이너 대체: 러너가 만든 최신 candidate 를 revised-input/contract.toon 으로 바꾸고, disposition 파일에 decisions-round1.jsonl 의 판정(ACCEPT 또는 REJECT)을 쓴다
set -euo pipefail
cand="\$(ls -t "$target/.agent-work/reviews/"designer-candidate-*-round-*.toon | head -1)"
disp="\$(dirname "\$cand")/\$(basename "\$cand" .toon | sed 's/designer-candidate-/designer-dispositions-/').jsonl"
cp "$case_dir/revised-input/contract.toon" "\$cand"
cp "$case_dir/decisions-round1.jsonl" "\$disp"
printf '{"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":0,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}\n'
EOF
  chmod +x "$target/fake-codex" "$target/fake-claude"
}

# 사례 하나 — 실행기(tests/regression-pool.sh)가 서브셸로 부른다. 집계는 결과 파일(regression_note/regression_result)로만 한다.
run_validator_case() { # case_dir
  local case_dir="$1" name prerequisite stage round expected_verdict target cfg rc result actual_verdict out status routes
  name="$(basename "$case_dir")"
  mark_fail() { echo "  [FAIL] $1"; }
  prerequisite="$(jq -r '.requires_case // empty' "$case_dir/expected.json")"
  if [ -n "$prerequisite" ] && [ ! -f "$SCRATCH/$prerequisite/passed" ]; then
    echo "=== $name ==="
    regression_note skipped=1; mark_fail "선행 대조군 $prerequisite 미통과 — $name 호출 생략"; regression_result FAIL; return 0
  fi
  stage="$(jq -r '.stage' "$case_dir/expected.json")"
  round="$(jq -r '.round // 1' "$case_dir/expected.json")"
  expected_verdict="$(jq -r '.verdict' "$case_dir/expected.json")"
  target="$SCRATCH/$name"; mkdir -p "$target"; git -C "$target" init -q
  bash "$SOURCE_ROOT/tests/embedded-install.sh" "$target" >/dev/null
  cfg="$target/.claude/skills/feature/config.sh"
  cp "$SRC_CONFIG" "$cfg"   # 운영 설정 스냅샷 그대로
  # 프로젝트 검사 명령은 원본 저장소의 파일을 부른다 — 사례 저장소에는 그 대상이 없다
  config_fixture_set "$cfg" TEST_CMD true LINT_CMD true CONTRACT_PREFLIGHT_CMD "" FAST_CHECK_CMD "" UNIT_CHECK_CMD "" RISK_VERIFY_CMD "" \
    CLAUDE_BIN "$SCRATCH/bin/real-claude" CODEX_BIN "$SCRATCH/bin/real-codex"
  mkdir -p "$target/.agent-work"
  cp "$case_dir/input/request.txt" "$target/.agent-work/request.txt"
  cp "$case_dir/input/contract.toon" "$target/.agent-work/contract-draft.toon"
  cp "$case_dir/input/decisions.jsonl" "$target/.agent-work/decisions.jsonl"
  if [ "$round" = 2 ]; then
    write_fakes "$target" "$case_dir" "$SCRATCH/bin/real-codex"
    config_fixture_set "$cfg" MAX_SPEC_ROUNDS 1 CODEX_BACKEND legacy_exec CODEX_BIN "$target/fake-codex" CLAUDE_BACKEND legacy_cli CLAUDE_BIN "$target/fake-claude"
    routes=("VALIDATOR=$target/fake-codex" "DESIGNER=$target/fake-claude")
  else
    config_fixture_set "$cfg" MAX_SPEC_ROUNDS 0   # 검증자 Round 1 만
    routes=("VALIDATOR=$SCRATCH/bin/real-$(regression_case_cli "$name")")
  fi
  [ -d "$case_dir/src" ] && cp -R "$case_dir/src" "$target/src"
  if [ -d "$case_dir/db" ]; then cp -R "$case_dir/db" "$target/db"; fi
  # 사례에 conventions.md 가 있으면 임시 저장소 루트에 둔다 — 검증자 프롬프트의 [PROJECT CONVENTIONS] 블록으로 렌더링된다(없는 사례는 블록 없음)
  if [ -f "$case_dir/conventions.md" ]; then cp "$case_dir/conventions.md" "$target/conventions.md"; fi
  # 근거 줄 범위는 src/·db/·conventions.md 를 기준으로 검사되므로 그것들을 둔 뒤 수용한다. impl 사례는 design 합의를 전제로 IMPL 초안을 받는다.
  if ! contract_fixture_accept "$target" "$VALIDATOR_FEATURE_ID" "$([ "$stage" = impl ] && echo 1 || echo 0)" > "$target.accept.log" 2>&1; then
    regression_note invalid=1; echo "=== $name ==="; mark_fail "계약 초안 수용 실패 — $target.accept.log"; tail -5 "$target.accept.log" | sed 's/^/    /'
    regression_result ERROR; return 0
  fi
  (cd "$target" && git add -A && git -c user.email=t@t -c user.name=t commit -qm fixture)
  # 가짜·래퍼라고 계획한 역할이 러너가 읽을 사례 config 에서 실제로 그 실행 파일·요청 설정으로 가는지 — 사례 준비가 다 끝난 지금, 합의 루프 바로 앞에서 본다. 아니면 아무것도 부르지 않고 ERROR
  if ! out="$(regression_fixture_routes "$target" "${routes[@]}")"; then
    echo "=== $name ==="; mark_fail "사례 config 의 라우팅이 계획과 다르다(호출 0회): $out"; regression_result ERROR; return 0
  fi

  echo "=== $name ($stage, round $round) ==="
  set +e
  # 로그는 저장소 밖(target 의 형제 파일)에 쓴다 — 저장소 안에 두면 검증자 호출 중 미추적 파일이 자라서
  # 읽기 전용 역할의 호출 전후 작업 트리 대조(CODEX_APP_SERVER_READONLY_VIOLATION)에 걸린다.
  (cd "$target" && CONTRACT_FEATURE_ID="$VALIDATOR_FEATURE_ID" bash .claude/skills/feature/scripts/consensus-loop.sh "$stage") > "$target.run.log" 2>&1
  rc=$?
  set -e
  result="$target/.agent-work/reviews/validator-$stage-round-$(printf '%02d' "$round").json"
  # 기대값과 다른 유효 판정은 gate 실패다. 출력 거부/실행 오류와 구분한다.
  actual_verdict="$(jq -r '.verdict' "$result" 2>/dev/null || true)"
  case "$actual_verdict:$rc" in
    PASS:0|BLOCK:2) ;;
    *) regression_note invalid=1; mark_fail "실행·출력 오류: verdict=$actual_verdict, exit=$rc — $target.run.log"; tail -10 "$target.run.log" | sed 's/^/    /'
       regression_result ERROR; return 0;;
  esac
  if compare "$result" "$case_dir/expected.json" gate >/dev/null 2>&1; then
    regression_note gate=1; echo "  [GATE OK]"
  else
    echo "  [GATE FAIL] 기대 verdict=$expected_verdict, 실제 verdict=$actual_verdict (action·개수 포함)"
  fi
  if out="$(compare "$result" "$case_dir/expected.json" 2>&1)"; then
    echo "  [OK]"; touch "$target/passed"; status=PASS
  else
    mark_fail "$(diff_msg "$out")"; status=FAIL
    if [ "$round" = 2 ]; then echo "    Round 2 인과 확인용 diff: $target/.agent-work/reviews/contract-diff-$stage-round-02.json"; fi
  fi
  regression_result "$status"
  # 자연어 본문은 자동 대조하지 않는다 — 처방 금지(불변식만 서술)는 사람이 본다. 정규식 게이트로 만들지 않는다.
  if [ -f "$case_dir/manual-check.txt" ]; then
    echo "  [MANUAL] $(cat "$case_dir/manual-check.txt")"
    jq -r '.blocking_issues[] | select(.action == "REVISE_DOC") | "    minimum_contract_needed: \(.minimum_contract_needed)"' "$result"
  fi
}

echo "동시 실행: $REGRESSION_JOBS"
# 평범한 명령으로 부른다('|| …' 문맥이면 사례 서브셸의 set -e 가 꺼진다). 첫 사례 중단은 REGRESSION_STOPPED 로 본다.
# 빈 배열은 길이로 가린다 — bash 4.4 미만은 set -u 에서 빈 배열의 "${a[@]}" 를 unbound variable 로 끝낸다.
if [ "${#phase1[@]}" -gt 0 ]; then
  regression_run_cases run_validator_case "${phase1[@]}"
fi
if [ "$REGRESSION_STOPPED" = 0 ] && [ "${#phase2[@]}" -gt 0 ]; then
  regression_run_cases run_validator_case "${phase2[@]}"
fi

selected=0; pass=0; fail=0; gate_pass=0; invalid=0; skipped=0; notrun=0; failed_list=""
for name in $selected_names; do
  selected=$((selected + 1))
  if [ "$(regression_note_of "$name" gate)" = 1 ]; then gate_pass=$((gate_pass + 1)); fi
  if [ "$(regression_note_of "$name" skipped)" = 1 ]; then skipped=$((skipped + 1)); fi
  if [ ! -f "$SCRATCH/$name.rc" ]; then notrun=$((notrun + 1)); fail=$((fail + 1)); failed_list="$failed_list $name"; continue; fi
  case "$(regression_status_of "$name")" in
    PASS) pass=$((pass + 1));;
    NOT_RUN) ;;   # 통과·실패 어느 쪽도 아니다 — regression_finish 가 따로 센다
    ERROR) invalid=$((invalid + 1)); fail=$((fail + 1)); failed_list="$failed_list $name";;
    *) fail=$((fail + 1)); failed_list="$failed_list $name";;
  esac
done
echo; echo "Gate: $gate_pass/$selected / Classification: $pass/$selected / 실행·출력 오류: $invalid / 선행 실패로 생략: $skipped / 미실행: $notrun"
echo "통과 $pass / 실패 $fail"
echo "$REGRESSION_CONFIG_SUMMARY"
regression_finish
[ "$fail" -eq 0 ] || { for name in $failed_list; do echo "  - $name"; done; exit 1; }
[ "$REGRESSION_NOT_RUN" -eq 0 ] || exit "$REGRESSION_NOT_RUN_EXIT"
