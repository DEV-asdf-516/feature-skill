#!/usr/bin/env bash
# =============================================================
# 역할 전달(렌더링 입력) 전후 비교 — 모델 호출 0회(실제 feature-run.sh + 가짜 native Agent + mock codex)
# 사용: bash tests/delivery-compare.sh <기준 러너 사본 루트> [출력 디렉터리 — 기본 임시 디렉터리]
#       bash tests/delivery-compare.sh --rows <requests.tsv> <usage.jsonl>   저장된 payload·usage 로 요청별 행만 출력(러너 실행 없음)
#   기준 = <사본 루트>/.claude/skills/feature · .claude/hooks, 현재 = 이 저장소의 같은 두 디렉터리. 둘 다 읽기만 하고 fixture 임시 저장소로 복사한 뒤 복사본만 고친다.
# 시나리오(같은 fixture 를 두 스킬로 각각 돌린다):
#   small           unit 셋, 첫 unit 은 targeted test 1회 실패 → test-fix 1회
#   large-context   small + 워커 결과마다 600자 note 사실 3개(문맥 delta 가 전문보다 작다)
#   references      small + unit 별 approach 절의 참조 인용(겹치는 범위·100줄 초과·한글/공백 경로)
#   final-test-fail small + 최종 TEST_CMD 첫 실행 실패(큰 로그) → verify-fix
#   review-round2   small + A01 인용 하나, 리뷰어·수정자 native: Round 1 REQUEST_CHANGES → 수정자 → Round 2 APPROVE
# 가짜 Agent 가 받은 payload 를 <출력>/<base|current>/<시나리오>/<순번>-<label>.txt 로 보존하고,
#   <출력>/summary.tsv(요청별 payload·블록(계약 TOON 블록은 feature_contract)·test log bytes, 문맥·참조 전달 모드, delivery 의 계약 블록 bytes), exits.tsv(러너 종료별 출력·참조 안내 대상 bytes),
#   summary.txt(사람용)에 쓴다. 결과는 렌더링 입력의 차이이며 비용 절감의 증명이 아니다.
# fixture 준비(임시 저장소·mock codex·sim_agent·전사 모양)는 tests/smoke-native-worker.sh·smoke-native-pipeline.sh 를 따른다. tests/run-smokes.sh 대상이 아니다.
# =============================================================
set -u
export FEATURE_NATIVE_CONTINUATION=manual   # 이 파일은 결과 뒤 재실행을 직접 몬다 — 자동 재개 감시자(native-continuation.sh)는 tests/smoke-native-continuation.sh 가 본다
# 블록 표식별 bytes: 표식 줄(줄 머리의 접두사)부터 다음 블록 표식 또는 템플릿 본문 시작 줄(영어 템플릿 첫 문장 "You are ") 직전까지.
# 닫는 표식([/이름])은 앞 블록에 속하고, 다른 블록 표식은 어디에 있든(다른 블록 안쪽 포함) 새 블록의 시작이다. 같은 규칙을 양쪽에 적용한다.
# 계약 TOON 블록([UNIT CONTRACT / [FEATURE CONTRACT → feature_contract)만 자기 닫는 표식에서 끝난다 — unit 템플릿에서는 본문 시작 줄 뒤에 와서 다음 표식까지 세면 본문이 섞인다.
# 출력: payload bytes + 일곱 블록 bytes(탭 구분)
block_bytes() { # payload-file
  LC_ALL=C awk '
    function kind(l) {
      if (index(l, "[CORE RULES") == 1) return 1
      if (index(l, "[RULES RECHECK") == 1) return 2
      if (index(l, "[IMPLEMENTATION CONTEXT]") == 1) return 3
      if (index(l, "[REFERENCE CODE") == 1) return 4
      if (index(l, "[CHECK PLAN") == 1) return 5
      if (index(l, "[OUTPUT CONTRACT") == 1) return 6
      if (index(l, "[UNIT CONTRACT") == 1 || index(l, "[FEATURE CONTRACT") == 1) return 7
      return 0
    }
    { total += length($0) + 1 }
    index($0, "You are ") == 1 { cur = 0; next }
    { k = kind($0); if (k) cur = k; if (cur) sum[cur] += length($0) + 1 }
    cur == 7 && ($0 == "[/UNIT CONTRACT]" || $0 == "[/FEATURE CONTRACT]") { cur = 0 }
    END { printf "%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\n", total, sum[1] + 0, sum[2] + 0, sum[3] + 0, sum[4] + 0, sum[5] + 0, sum[6] + 0, sum[7] + 0 }' "$1"
}
# 요청별 행: requests.tsv(scenario side seq role label request_id payload-file test-log-bytes)의 각 요청에 블록 bytes 와
# 그 요청의 usage 행 delivery(워커·리뷰어 — 없는 필드는 빈 값: 문맥·참조 전달 모드, 계약 블록 bytes, 블록별 전달 모드 kind:mode 목록)를 붙인다
request_rows() { # requests.tsv usage.jsonl
  local sc sd seq rrole rlabel rid rfile rlog
  while IFS=$'\t' read -r sc sd seq rrole rlabel rid rfile rlog; do
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$sc" "$sd" "$seq" "$rrole" "$rlabel" "$(block_bytes "$rfile")" "$rlog" \
      "$(jq -rs --arg id "$rid" '([.[] | select(.request_id == $id) | .delivery // empty] | last) // {}
        | [.context.mode, .context.reason, .reference.mode, .reference.reason, .reference.dedup_bytes, .reference.omitted_bytes, .contract.bytes,
           ((.blocks // []) | map("\(.kind):\(.mode)") | join(","))]
        | map(if . == null then "" else tostring end) | @tsv' "$2")"
  done < "$1"
}
# 저장된 payload·usage 로 행만 낸다(러너 실행 없음 — tests/smoke-delivery-compare.sh 가 쓴다)
if [ "${1:-}" = --rows ]; then
  [ "$#" = 3 ] && [ -f "$2" ] && [ -f "$3" ] || { echo "사용: bash tests/delivery-compare.sh --rows <requests.tsv> <usage.jsonl>" >&2; exit 2; }
  request_rows "$2" "$3"; exit $?
fi
usage() { echo "사용: bash tests/delivery-compare.sh <기준 러너 사본 루트> [출력 디렉터리]" >&2; }
[ "$#" -ge 1 ] && [ -n "$1" ] || { usage; exit 2; }
[ -d "$1/.claude/skills/feature" ] && [ -d "$1/.claude/hooks" ] || { usage; echo "기준 사본에 .claude/skills/feature 또는 .claude/hooks 가 없음: $1" >&2; exit 2; }
BASE_ROOT="$(cd "$1" && pwd)"
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-delivery-compare.XXXXXX")" || exit 2
trap 'rm -rf "$TMP"' EXIT
if [ "$#" -ge 2 ] && [ -n "$2" ]; then OUT="$2"; else OUT="$(mktemp -d "${TMPDIR:-/tmp}/feature-delivery-compare-out.XXXXXX")" || exit 2; fi
for name in base current summary.tsv summary.txt exits.tsv; do
  if [ -e "$OUT/$name" ] || [ -L "$OUT/$name" ]; then echo "[COMPARE FAIL] 출력 디렉터리에 이미 있어 쓰지 않음(아무것도 바꾸지 않았다): $OUT/$name" >&2; exit 2; fi
done
mkdir -p "$OUT/base" "$OUT/current" && OUT="$(cd "$OUT" && pwd)" || exit 2
die() { echo "[COMPARE FAIL] $*" >&2; [ ! -f "${SIDE_DIR:-/nonexistent}/run.log" ] || tail -25 "$SIDE_DIR/run.log" >&2; [ ! -f "${SIDE_DIR:-/nonexistent}/run.err" ] || tail -25 "$SIDE_DIR/run.err" >&2; exit 1; }

unset CLAUDE_PID FEATURE_PROJECT_ROOT FEATURE_LIVE_TEE CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_EFFORT_LEVEL \
  WORKER_SESSION_ROTATE_INPUT_TOKENS WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS WORKER_SESSION_ROTATE_CONTEXT_RATIO
for v in $(env | sed -n 's/^\(NTFY_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "$v"; done
export CLAUDE_CODE_SESSION_ID="sess-main"
SCENARIOS="small large-context references final-test-fail review-round2"
REQUEST_LIMIT=40

DONE_JSON_FOR() { # unit-id — 그 unit 의 결과(문맥 갱신 — 다음 unit 의 문맥 전달에 차이가 드러나게)
  if [ "$SCENARIO" = large-context ]; then
    jq -nc --arg u "$1" '{status:"DONE", undecided:[], delegated_choices:[], tests:[],
      context_updates:{upsert:[range(1; 4) as $k | {kind:"INVARIANT", subject:"Sym.\($u).\($k)", note:(("note \($u) \($k) " + ("가나다라마바사아자차 " * 60))[0:600])}], remove:[]}}'
    return
  fi
  printf '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[{"kind":"REUSE","subject":"Sym.%s","note":"note for %s"}],"remove":[]}}' "$1" "$1"
}
REVIEW_ISSUE_JSON() { # 리뷰어 Round 1 — FIX_CODE 이슈 하나(tests/smoke-native-pipeline.sh 의 issue 모양)
  printf '{"schema_version":%s,"verdict":"REQUEST_CHANGES","issues":[{"id":"R-01","action":"FIX_CODE","category":"CONTRACT_VIOLATION","evidence_type":"DIRECT_MISMATCH","basis_refs":["%s"],"code_refs":["src/u01.txt:L1-L1"],"reachable_scenario":"","impact":"i","why_blocks_now":"x","required_outcome":"y","origin":"ROUND_1","previous_issue_id":"","fix_ref":"","user_question":"","options":[]}]}' "$MOCK_REVIEW_CONTRACT" "$REVIEW_BASIS_REF"
}

# 마지막 [SKILL REFERENCE] 줄의 항목(줄마다 하나) — 범위 항목은 "<경로>:L<a>-L<b> (…)", 그 밖은 경로
skill_reference_items() { # run-log
  local line
  line="$(grep '^\[SKILL REFERENCE\]' "$1" | tail -1)"
  [ -n "$line" ] || return 0
  line="${line#*디스크에서 다시): }"; line="${line#*때만 읽는다: }"; line="${line%% || \[*}"; line="${line%% — 줄 범위가 있는 항목은*}"
  printf '%s\n' "${line//' , '/$'\n'}"
}
skill_reference_bytes() { # run-log — 항목별 대상 bytes 의 합(범위는 그 줄들, 경로만 있으면 파일 전체)
  local item path total=0 b
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    if [[ "$item" =~ ^(.*):L([0-9]+)-L([0-9]+)\  ]]; then
      path="${BASH_REMATCH[1]}"; b="$(sed -n "${BASH_REMATCH[2]},${BASH_REMATCH[3]}p" "$path" 2>/dev/null | LC_ALL=C wc -c | tr -d ' ')"
    else
      b="$(LC_ALL=C wc -c < "$item" 2>/dev/null | tr -d ' ')"
    fi
    total=$((total + ${b:-0}))
  done < <(skill_reference_items "$1")
  printf '%s' "$total"
}

# ---- 한 쪽 실행: scenario side(base|current) skill-dir hooks-dir ----
run_side() {
  SCENARIO="$1"; local side="$2" skill_src="$3" hooks_src="$4"
  # 두 쪽의 임시 경로 길이를 같게 둔다(payload 에 절대 경로가 실린다)
  SIDE_DIR="$TMP/$SCENARIO/$( [ "$side" = base ] && echo base || echo curr )"
  local bin="$SIDE_DIR/bin" repo="$SIDE_DIR/repo" payload_dir="$OUT/$side/$SCENARIO"
  mkdir -p "$bin" "$repo/.claude/hooks" "$repo/.claude/skills" "$SIDE_DIR/transcripts" "$SIDE_DIR/state" "$payload_dir"
  cp -R "$skill_src" "$repo/.claude/skills/feature" && config_fixture_reset "$repo/.claude/skills/feature/config.sh" || die "$SCENARIO/$side: 스킬 복사 실패"
  cp "$hooks_src/core_rules.md" "$repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$repo/.claude/hooks/core_rules.md"
  cp "$hooks_src/feature_native_agent.sh" "$repo/.claude/hooks/" || die "$SCENARIO/$side: 훅 복사 실패"
  HOOK="$repo/.claude/hooks/feature_native_agent.sh"
  local cfg="$repo/.claude/skills/feature/config.sh" runtime_lib="$repo/.claude/skills/feature/scripts/lib/runtime.sh"
  export CLI_LOG="$SIDE_DIR/cli.log" MOCK_LOG="$SIDE_DIR/calls.log" MOCK_STATE="$SIDE_DIR/state"; : > "$CLI_LOG"; : > "$MOCK_LOG"
  # 러너 사본 config 의 원본 저장소 지정(FEATURE_ORIGIN_ROOT)은 환경 값이 이긴다 — 양쪽 모두 fixture 저장소로 둔다(현재 스킬의 기본값과 같은 위치)
  export FEATURE_ORIGIN_ROOT="$repo"
  MOCK_CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$runtime_lib" | cut -d= -f2 | cut -d' ' -f1)"
  MOCK_REVIEW_CONTRACT="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$runtime_lib" | cut -d= -f2 | cut -d' ' -f1)"
  export MOCK_CONTRACT MOCK_REVIEW_CONTRACT
  local review_model="gpt-5.6-sol" roles="WORKER"
  if [ "$SCENARIO" = review-round2 ]; then review_model="claude-sonnet-5-5"; roles="WORKER REVIEWER FIXER"; fi
  cat > "$bin/claude" <<'EOS'
#!/usr/bin/env bash
echo "claude $*" >> "$CLI_LOG"; exit 9
EOS
  cat > "$bin/codex" <<'EOS'
#!/usr/bin/env bash
out=""; schema=""; help=0
while [ "$#" -gt 0 ]; do case "$1" in
  --help) help=1; shift;; -o) out="$2"; shift 2;; --output-schema) schema="$(cat "$2")"; shift 2;; *) shift;;
esac; done
[ "$help" = 0 ] || { echo "usage: codex exec resume [--json] [--output-schema] [--output-last-message] [--sandbox]"; exit 0; }
printf '{"type":"thread.started","thread_id":"mock-thread-%s"}\n' "$$"
case "$schema" in
  *'"blocking_issues"'*) echo "codex validator" >> "$CLI_LOG"; printf '{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}\n' "$MOCK_CONTRACT" > "$out";;
  *'"context_updates"'*) echo "codex WORKER" >> "$CLI_LOG"; exit 9;;
  *'"issues"'*) echo "codex reviewer" >> "$CLI_LOG"; printf '{"schema_version":%s,"verdict":"APPROVE","issues":[]}\n' "$MOCK_REVIEW_CONTRACT" > "$out";;
  *) echo "codex other" >> "$CLI_LOG";;
esac
printf '{"type":"turn.completed","usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":1}}\n'
EOS
  cat > "$bin/full-test" <<'EOS'
#!/usr/bin/env bash
echo full-test >> "$MOCK_LOG"
[ -f "$MOCK_STATE/fail-full" ] || exit 0
rm -f "$MOCK_STATE/fail-full"
for i in $(seq 1 300); do echo "progress step $i of suite run"; done
echo "FAIL tests/x.sh: case 3 (src/u01.txt:1)"
for i in $(seq 1 20); do echo "progress tail $i"; done
exit 1
EOS
  chmod +x "$bin/claude" "$bin/codex" "$bin/full-test"
  # fixture 설정은 그 줄의 현재 값과 무관하게 덮어쓴다(사본 config 의 검사 명령은 실제 래퍼라 fixture 안에서 돌면 안 된다)
  sed -i.bak "s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$bin/codex\"|; \
    s|^TEST_CMD=.*|TEST_CMD=\"$bin/full-test\"|; s|^LINT_CMD=.*|LINT_CMD=\"true\"|; \
    s|^FAST_CHECK_CMD=.*|FAST_CHECK_CMD=\"\"|; s|^UNIT_CHECK_CMD=.*|UNIT_CHECK_CMD=\"\"|; s|^CHECK_GUIDE_FILE=.*|CHECK_GUIDE_FILE=\"\"|; \
    s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"native\"|; s|^WORKER_MODEL=.*|WORKER_MODEL=\"claude-opus-5-5\"|; s|^DESIGN_REVISION_MODEL=.*|DESIGN_REVISION_MODEL=\"gpt-6-sol\"|; \
    s|^VALIDATOR_MODEL=.*|VALIDATOR_MODEL=\"gpt-6.2-astra\"|; s|^REVIEWER_MODEL=.*|REVIEWER_MODEL=\"$review_model\"|; s|^FIXER_MODEL=.*|FIXER_MODEL=\"$review_model\"|" "$cfg" && rm -f "$cfg.bak"
  local kv
  for kv in "CLAUDE_BIN=\"$bin/claude\"" 'CODEX_BACKEND="legacy_exec"' "CODEX_BIN=\"$bin/codex\"" "TEST_CMD=\"$bin/full-test\"" 'LINT_CMD="true"' \
    'FAST_CHECK_CMD=""' 'UNIT_CHECK_CMD=""' 'CHECK_GUIDE_FILE=""' 'CLAUDE_BACKEND="native"' 'WORKER_MODEL="claude-opus-5-5"' \
    'DESIGN_REVISION_MODEL="gpt-6-sol"' 'VALIDATOR_MODEL="gpt-6.2-astra"' "REVIEWER_MODEL=\"$review_model\"" "FIXER_MODEL=\"$review_model\""; do
    [ "$(grep -cxF "$kv" "$cfg")" = 1 ] && [ "$(grep -c "^${kv%%=*}=" "$cfg")" = 1 ] || die "$SCENARIO/$side: config fixture 설정이 적용되지 않음: $kv"
  done

  cd "$repo" || die "$SCENARIO/$side: fixture 저장소 이동 실패"
  git init -q
  printf '.agent-work/\n.claude/\n' > .gitignore
  mkdir -p src && for u in 01 02 03; do echo "base $u" > "src/u$u.txt"; done
  case "$SCENARIO" in
    references|review-round2)
      seq 1 160 | sed 's/^/ref line /' > src/ref.txt
      mkdir -p "src/한글 경로" && seq 1 10 | sed 's/^/참조 줄 /' > "src/한글 경로/참조 파일.txt";;
  esac
  git add -A && git -c user.email=compare@test -c user.name=compare commit -qm baseline
  mkdir -p .agent-work/reviews
  for u in 01 02 03; do
    printf '%s\n' '#!/usr/bin/env bash' "echo test-$u >> \"$MOCK_LOG\"" "[ ! -f \"$MOCK_STATE/fail-test-$u\" ] || { rm -f \"$MOCK_STATE/fail-test-$u\"; echo \"unit $u test failed\"; exit 1; }" > "$bin/test-$u"
    chmod +x "$bin/test-$u"
  done
  if [ -x .claude/skills/feature/bin/feature-contract ] || [ -f .claude/skills/feature/scripts/feature-contract.mjs ]; then
    # 계약 정본 런타임: 공용 fixture 의 3-unit IMPL 계약을 수용한다(projection 은 러너가 만든다). 참조 인용은 unit 별 DEC evidence 다
    # 초안 인코딩은 그 스킬의 계약 명령으로 한다 — Rust 런타임(bin/)이 있으면 그것, 없는 옛 기준 사본만 node 로 feature-contract.mjs 를 돌린다
    if [ -x .claude/skills/feature/bin/feature-contract ]; then
      CONTRACT_FIXTURE_BIN="$repo/.claude/skills/feature/bin/feature-contract"
    else
      printf '%s\n' '#!/usr/bin/env bash' "exec node \"$repo/.claude/skills/feature/scripts/feature-contract.mjs\" \"\$@\"" > "$bin/feature-contract-mjs"
      chmod +x "$bin/feature-contract-mjs"; CONTRACT_FIXTURE_BIN="$bin/feature-contract-mjs"
    fi
    source "$PROJECT_SRC/tests/contract-fixture.sh"
    # 비교하는 스킬 사본이 아는 계약 버전으로 만든다 — 기준 사본은 버전 2 를 모를 수 있다
    if contract_fixture_skill_has_v2 "$repo/.claude/skills/feature"; then CONTRACT_FIXTURE_SCHEMA_VERSION=2; else CONTRACT_FIXTURE_SCHEMA_VERSION=1; fi
    REVIEW_BASIS_REF="contract:IMP-001"; FIXER_RECORD="echo '{\"issue_id\":\"R-01\",\"disposition\":\"ACCEPT\",\"reason\":\"src/u01.txt:L2\"}' >> .agent-work/reviews/impl-attempt-01/fixer-dispositions-round-01.jsonl"
    printf '{"feature":"delivery-compare"}\n' > .agent-work/feature.json; export CONTRACT_FEATURE_ID=delivery-compare
    local ev='def f($p; $a; $b): {kind:"FACT", path:$p, start_line:$a, end_line:$b, fact:"Referenced code."};'
    case "$SCENARIO" in
      references) ev="$ev"' .approach.decisions[0].evidence = [f("src/ref.txt"; 1; 40), f("src/ref.txt"; 30; 60), f("src/u01.txt"; 1; 1)]
        | .approach.decisions[1].evidence = [f("src/ref.txt"; 1; 40), f("src/ref.txt"; 41; 160), f("src/u02.txt"; 1; 1)]
        | .approach.decisions[2].evidence = [f("src/u03.txt"; 1; 1), f("src/한글 경로/참조 파일.txt"; 1; 5)]';;
      review-round2) ev="$ev"' .approach.decisions[0].evidence = [f("src/ref.txt"; 1; 40)]';;
      *) ev="$ev ."
    esac
    contract_fixture_json delivery-compare IMPL "01-intake:src/u01.txt:$bin/test-01" "02-drop:src/u02.txt:$bin/test-02" "03-reassign:src/u03.txt:$bin/test-03" \
      | jq "$ev" > "$SIDE_DIR/contract.json" && contract_fixture_write "$repo" "$SIDE_DIR/contract.json" && contract_fixture_accept "$repo" delivery-compare 1 \
      || die "$SCENARIO/$side: 계약 정본 수용 실패"
  else
  REVIEW_BASIS_REF="approach.md:L1"; FIXER_RECORD="echo '- [fix round 1] R-01 ACCEPT: src/u01.txt' >> .agent-work/decisions.md"
  for doc in request design implementation approach; do printf '# %s\n' "$doc" > ".agent-work/$doc.md"; done
  printf '\n## 01\nunit 01 contract\n\n## 02\nunit 02 contract\n\n## 03\nunit 03 contract\n' >> .agent-work/implementation.md
  local ref01="" ref02="" ref03=""
  case "$SCENARIO" in
    references)
      cat >> .agent-work/approach.md <<'EOF'

## A01
`src/ref.txt:L1-L40`  `src/ref.txt:L30-L60`  `src/u01.txt:L1-L1`

## A02
`src/ref.txt:L1-L40`  `src/ref.txt:L41-L160`  `src/u02.txt:L1-L1`

## A03
`src/u03.txt:L1-L1`

```text
`src/한글 경로/참조 파일.txt:L1-L5`
```
EOF
      ref01=',"approach.md#A01"'; ref02=',"approach.md#A02"'; ref03=',"approach.md#A03"';;
    review-round2)
      printf '\n## A01\n`src/ref.txt:L1-L40`\n' >> .agent-work/approach.md
      ref01=',"approach.md#A01"';;
  esac
  : > .agent-work/decisions.md
  printf '{"version":1,"files":["src/u01.txt","src/u02.txt","src/u03.txt"],"new_file_roots":[]}\n' > .agent-work/feature-scope.json
  cat > .agent-work/implementation-units.json <<EOF
{"version":1,"units":[
 {"id":"01-intake","title":"접수","goal":"unit 01","requirements":["REQ-01"],"scope":{"files":["src/u01.txt"],"new_file_roots":[]},"references":["implementation.md#01"$ref01],"targeted_test":"$bin/test-01"},
 {"id":"02-drop","title":"Drop","goal":"unit 02","requirements":["REQ-02"],"scope":{"files":["src/u02.txt"],"new_file_roots":[]},"references":["implementation.md#02"$ref02],"targeted_test":"$bin/test-02"},
 {"id":"03-reassign","title":"재배정","goal":"unit 03","requirements":["REQ-03"],"scope":{"files":["src/u03.txt"],"new_file_roots":[]},"references":["implementation.md#03"$ref03],"targeted_test":"$bin/test-03"}
]}
EOF
  fi
  local t
  for t in design impl; do
    bash .claude/skills/feature/scripts/consensus-loop.sh "$t" > "$SIDE_DIR/consensus-$t.log" 2>&1 || { cat "$SIDE_DIR/consensus-$t.log" >&2; die "$SCENARIO/$side: $t 합의 PASS 체크포인트 생성 실패"; }
  done
  : > "$CLI_LOG"
  printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' > .agent-work/run-state.json
  touch "$MOCK_STATE/fail-test-01"
  [ "$SCENARIO" != final-test-fail ] || touch "$MOCK_STATE/fail-full"

  ND="$repo/.agent-work/native-agent"; MAIN_TR="$SIDE_DIR/transcripts/main-sess-main.jsonl"; : > "$MAIN_TR"; SIM_SEQ=0; REVIEW_N=0
  local rc n=0 runs=0 req slot unit role label file log_path log_bytes
  : > "$SIDE_DIR/requests.tsv"; : > "$SIDE_DIR/exits.tsv"
  while :; do
    rc=0; bash .claude/skills/feature/scripts/feature-run.sh > "$SIDE_DIR/run.log" 2> "$SIDE_DIR/run.err" || rc=$?
    runs=$((runs + 1))
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$SCENARIO" "$side" "$runs" "$rc" "$(LC_ALL=C wc -c < "$SIDE_DIR/run.log" | tr -d ' ')" \
      "$(skill_reference_bytes "$SIDE_DIR/run.log")" "$(skill_reference_items "$SIDE_DIR/run.log" | sed "s|^$repo/||" | paste -sd'|' -)" >> "$SIDE_DIR/exits.tsv"
    [ "$rc" = 42 ] || break
    [ "$n" -lt "$REQUEST_LIMIT" ] || die "$SCENARIO/$side: 요청이 ${REQUEST_LIMIT}회를 넘음 — 시나리오가 끝나지 않는다"
    n=$((n + 1))
    req="$(jq -r '.request_path' "$ND/pending.json")"
    slot="$(jq -r '.slot' "$req")"; role="$(jq -r '.role' "$req")"
    case " $roles " in *" $role "*) ;; *) die "$SCENARIO/$side: 이 시나리오가 받지 않는 역할의 native 요청: $slot";; esac
    unit="$(printf '%s' "$slot" | cut -d'|' -f2)"
    label="$unit:$(jq -r '.label' "$req" | sed -E 's/-[0-9]{8}-[0-9]{6}$//')"
    file="$payload_dir/$n-$(printf '%s' "$label" | tr ':|/' '---').txt"
    cp "$(jq -r '.prompt_path' "$req")" "$file" || die "$SCENARIO/$side: payload 보존 실패"
    log_path="$(grep -o 'The failure log is in [^ ]*' "$file" | head -1 | sed 's/^The failure log is in //; s/\.$//')"; log_bytes=""
    if [ -n "$log_path" ]; then
      case "$log_path" in /*) ;; *) log_path="$repo/$log_path";; esac
      [ ! -f "$log_path" ] || log_bytes="$(LC_ALL=C wc -c < "$log_path" | tr -d ' ')"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$SCENARIO" "$side" "$n" "$role" "$label" "$(jq -r '.request_id' "$req")" "$file" "$log_bytes" >> "$SIDE_DIR/requests.tsv"
    sim_agent "$req" "$unit" "$role" || die "$SCENARIO/$side: $label dispatch 실패"
  done
  [ "$rc" = 0 ] && [ "$(jq -r '.status' .agent-work/run-state.json)" = DONE ] \
    || die "$SCENARIO/$side: 시나리오가 DONE 으로 끝나지 않음 (rc $rc, $(jq -r '.status + " / " + (.reason // "")' .agent-work/run-state.json 2>/dev/null))"
  [ "$(grep -c '^test-01$' "$MOCK_LOG")" = 2 ] || die "$SCENARIO/$side: 첫 unit 의 targeted test 가 실패 1 + 통과 1 이 아님"
  ! grep -q '^claude\|codex WORKER' "$CLI_LOG" || die "$SCENARIO/$side: 워커에 CLI 가 불림: $(cat "$CLI_LOG")"
  # 요청별 전달 모드: 그 요청의 usage 행 delivery(워커만 있다 — 없는 필드는 빈 값)
  request_rows "$SIDE_DIR/requests.tsv" .agent-work/usage.jsonl > "$SIDE_DIR/rows.tsv"
  cd "$TMP" || exit 1
}

# 메인 세션 + Claude Code 흉내(tests/smoke-native-worker.sh 의 sim_agent 와 같은 모양): req unit role — 역할에 맞는 답과 부작용
sim_agent() {
  local req="$1" unit="$2" role="$3" report out aid tr model effort intent tool prompt tu file
  intent="$(jq -r '.session_intent' "$req")"
  SIM_SEQ=$((SIM_SEQ + 1)); tu="toolu_sim_$SIM_SEQ"
  if [ "$intent" = RESUME ]; then
    tool=SendMessage
    out="$(jq -n --arg to "$(jq -r '.resume_agent_id' "$req")" --arg p "$(jq -r '.dispatch_line' "$req")" --arg tu "$tu" --arg tp "$MAIN_TR" \
      '{hook_event_name:"PreToolUse", session_id:"sess-main", transcript_path:$tp, tool_name:"SendMessage", tool_use_id:$tu, tool_input:{to:$to, message:$p}}' | "$HOOK")"
  else
    tool=Agent
    out="$(jq -n --arg t "$(jq -r '.agent_definition' "$req")" --arg p "$(jq -r '.dispatch_line' "$req")" --arg tu "$tu" --arg tp "$MAIN_TR" \
      '{hook_event_name:"PreToolUse", session_id:"sess-main", transcript_path:$tp, tool_name:"Agent", tool_use_id:$tu, tool_input:{subagent_type:$t, description:"sim", prompt:$p}}' | "$HOOK")"
  fi
  [ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision')" = allow ] || { echo "sim: dispatch 거부됨: $out" >&2; return 1; }
  prompt="$(printf '%s' "$out" | jq -r '.hookSpecificOutput.updatedInput | (.prompt // .message)')"
  aid="$(jq -r '.resume_agent_id // empty' "$req")"; [ -n "$aid" ] || aid="agentcompare$SIM_SEQ"
  tr="$SIDE_DIR/transcripts/agent-$aid.jsonl"
  model="$(jq -r '.model' "$req")"; effort="$(jq -r '.effort' "$req")"
  if [ "$tool" = Agent ]; then
    jq -n --arg tu "$tu" --arg a "$aid" --arg m "$model" --argjson i "$(printf '%s' "$out" | jq -c '.hookSpecificOutput.updatedInput')" \
      '{hook_event_name:"PostToolUse", session_id:"sess-main", tool_name:"Agent", tool_use_id:$tu, tool_input:$i, tool_response:{isAsync:true, status:"async_launched", agentId:$a, resolvedModel:$m, canContinueAgent:true}}' | "$HOOK"
  else
    jq -n --arg tu "$tu" --arg a "$aid" --argjson i "$(printf '%s' "$out" | jq -c '.hookSpecificOutput.updatedInput')" \
      '{hook_event_name:"PostToolUse", session_id:"sess-main", tool_name:"SendMessage", tool_use_id:$tu, tool_input:$i, tool_response:{success:true, message:("Resuming agent " + $a), resumedAgentId:$a, revivedAgentId:$a}}' | "$HOOK"
  fi
  case "$role" in
    WORKER)
      # unit 호출이면 그 unit 의 파일, unit 밖 호출이면 마지막 unit 파일을 고친다
      case "$unit" in 01-*) file=src/u01.txt;; 02-*) file=src/u02.txt;; *) file=src/u03.txt;; esac
      echo "worker $SIM_SEQ" >> "$file"
      report="$(DONE_JSON_FOR "$unit")";;
    REVIEWER)
      REVIEW_N=$((REVIEW_N + 1))
      if [ "$REVIEW_N" = 1 ]; then report="$(REVIEW_ISSUE_JSON)"
      else report="$(printf '{"schema_version":%s,"verdict":"APPROVE","issues":[]}' "$MOCK_REVIEW_CONTRACT")"; fi;;
    FIXER)
      echo "fixed by fixer" >> src/u01.txt
      eval "$FIXER_RECORD"
      report="수정했다.";;
  esac
  { if [ "$tool" = SendMessage ]; then
      jq -nc --arg p "$prompt" --arg a "$aid" '{type:"user", isMeta:true, agentId:$a, sessionId:"sess-main", message:{role:"user", content:("The coordinator sent a message while you were working:\n" + $p + "\n" + "\n\nAddress this before completing your current task.")}}'
    else
      jq -nc --arg p "$prompt" --arg a "$aid" '{type:"user", agentId:$a, sessionId:"sess-main", message:{role:"user", content:$p}}'
    fi
    jq -nc --arg a "$aid" --arg m "$model" --arg e "$effort" --arg n "$SIM_SEQ" \
      '{type:"assistant", agentId:$a, sessionId:"sess-main", requestedModel:$m, effort:$e, message:{id:("m1-" + $a + "-" + $n), model:$m, stop_reason:"tool_use", usage:{input_tokens:10,cache_read_input_tokens:1000,cache_creation_input_tokens:100,output_tokens:50}, content:[{type:"tool_use", name:"Edit", input:{}}]}}'
    jq -nc --arg a "$aid" --arg m "$model" --arg e "$effort" --arg r "$report" --arg n "$SIM_SEQ" \
      '{type:"assistant", agentId:$a, sessionId:"sess-main", requestedModel:$m, effort:$e, message:{id:("m2-" + $a + "-" + $n), model:$m, stop_reason:"tool_use", usage:{input_tokens:5,cache_read_input_tokens:2000,cache_creation_input_tokens:0,output_tokens:70}, content:[{type:"tool_use", name:"SubagentHandback", input:{message:$r}}]}}'
  } >> "$tr"
  jq -n --arg a "$aid" --arg t "$(jq -r '.agent_definition' "$req")" --arg tp "$tr" \
    '{hook_event_name:"SubagentStop", session_id:"sess-main", agent_id:$a, agent_type:$t, agent_transcript_path:$tp, stop_hook_active:false}' | "$HOOK"
  [ "$(jq -r '.state' "$req")" = RESULT_READY ] || { echo "sim: 캡처되지 않음(state $(jq -r '.state' "$req"))" >&2; return 1; }
}

for scenario in $SCENARIOS; do
  run_side "$scenario" base "$BASE_ROOT/.claude/skills/feature" "$BASE_ROOT/.claude/hooks" || exit 1
  run_side "$scenario" current "$PROJECT_SRC/.claude/skills/feature" "$PROJECT_SRC/.claude/hooks" || exit 1
done

TSV="$OUT/summary.tsv"; EXITS="$OUT/exits.tsv"
printf 'scenario\tside\tseq\trole\tlabel\tpayload_bytes\tcore_rules\trules_recheck\timplementation_context\treference_code\tcheck_plan\toutput_contract\tfeature_contract\ttest_log_bytes\tcontext_mode\tcontext_reason\treference_mode\treference_reason\tdedup_bytes\tomitted_bytes\tcontract_bytes\n' > "$TSV"
printf 'scenario\tside\tn\texit_code\tstdout_bytes\tskill_reference_bytes\tskill_reference\n' > "$EXITS"
for scenario in $SCENARIOS; do
  for dir in base curr; do
    side="$( [ "$dir" = base ] && echo base || echo current )"
    cat "$TMP/$scenario/$dir/rows.tsv" >> "$TSV"
    awk -F'\t' -v sc="$scenario" -v s="$side" '{ c++; for (i = 6; i <= 14; i++) t[i] += $i }
      END { printf "%s\t%s\ttotal\tcalls=%d\t", sc, s, c; for (i = 6; i <= 14; i++) printf "\t%d", t[i] + 0; printf "\t\t\t\t\t\t\t\n" }' "$TMP/$scenario/$dir/rows.tsv" >> "$TSV"
    cat "$TMP/$scenario/$dir/exits.tsv" >> "$EXITS"
  done
done
{
  echo "렌더링 입력 비교 — 비용 절감의 증명이 아니다(모델·캐시 미반영)"
  echo "기준: $BASE_ROOT  ·  현재: $PROJECT_SRC  ·  시나리오: $SCENARIOS. 단위 bytes."
  for scenario in $SCENARIOS; do
    echo
    echo "== $scenario"
    awk -F'\t' -v sc="$scenario" '
      FNR == 1 { next }
      FILENAME ~ /summary\.tsv$/ && $1 == sc && $3 != "total" {
        k = ($2 == "base") ? 1 : 2
        calls[k]++; roles[$4]; rc[$4, k]++
        for (i = 6; i <= 14; i++) t[i, k] += $i
        key = $4 " " $5; id = key SUBSEP (++occ[k, key])
        pay[id, k] = $6; if (k == 2) { ord[++no] = id; nm_of[id] = key; seq_of[id] = $3 }
      }
      FILENAME ~ /exits\.tsv$/ && $1 == sc { k = ($2 == "base") ? 1 : 2; out[k] += $5; ref[k] += $6; runs[k]++ }
      END {
        line = "  역할별 호출 수(base → current):"
        for (r in roles) line = line " " r " " rc[r, 1] + 0 "→" rc[r, 2] + 0
        print line
        if (calls[1] != calls[2]) printf "  [차이] 호출 수가 다르다: base %d · current %d\n", calls[1], calls[2]
        split("payload_bytes core_rules rules_recheck implementation_context reference_code check_plan output_contract feature_contract test_log_bytes", nm, " ")
        for (i = 6; i <= 14; i++) printf "  %-24s base %9d · current %9d · 차이 %+d\n", nm[i - 5], t[i, 1], t[i, 2], t[i, 2] - t[i, 1]
        printf "  %-24s base %9d · current %9d · 차이 %+d (러너 실행 base %d · current %d)\n", "runner_output_bytes", out[1], out[2], out[2] - out[1], runs[1], runs[2]
        printf "  %-24s base %9d · current %9d · 차이 %+d\n", "skill_reference_bytes", ref[1], ref[2], ref[2] - ref[1]
        n = 0; m = 0
        for (j = 1; j <= no; j++) {
          id = ord[j]
          if (!((id, 1) in pay)) {
            if (!m++) print "  current 쪽에만 있는 호출(같은 역할·label 의 base 짝 없음 — 비교하지 않는다):"
            printf "    #%d %s: current %d\n", seq_of[id], nm_of[id], pay[id, 2]
          }
        }
        for (j = 1; j <= no; j++) {
          id = ord[j]
          if (((id, 1) in pay) && pay[id, 2] > pay[id, 1]) {
            if (!n++) print "  current 쪽 payload 가 더 큰 호출(같은 역할·label·순번끼리 비교, 합계로 상쇄하지 않는다):"
            printf "    #%d %s: base %d → current %d (+%d)\n", seq_of[id], nm_of[id], pay[id, 1], pay[id, 2], pay[id, 2] - pay[id, 1]
          }
        }
      }' "$TSV" "$EXITS"
  done
  echo
  column -t -s "$(printf '\t')" "$TSV"
} > "$OUT/summary.txt"
cat "$OUT/summary.txt"
echo "payload: $OUT/base · $OUT/current"
