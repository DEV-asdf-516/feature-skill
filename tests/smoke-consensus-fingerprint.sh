#!/usr/bin/env bash
# =============================================================
# 스모크: 계약 기반 합의 지문(design.md 4.10) — 실제 LLM 호출 없음 (mock claude / fake codex), 임시 저장소
# 파일 경로: tests/smoke-consensus-fingerprint.sh
# 사용법: bash tests/smoke-consensus-fingerprint.sh   (어디서든 실행 가능)
#
# 불변식: design ← request·design 절·SRC 파일·scope=design 결정·conventions / impl ← + implementation·approach·units 절·scope=impl 결정.
#         stage·TOON 표현·DISPOSITION 은 pass/upstream 에 들어가지 않는다. downstream 은 upstream 결정을 상속하지만 upstream 은 downstream 결정을 보지 않는다.
# 사례:
#   A. impl 결정(scope=impl)은 design PASS 를 깨지 않고 impl PASS 만 깬다
#   B. design 결정(scope=design)은 design·impl PASS 를 모두 깬다
#   C. TOON 표현·key 순서만 다른 초안 재수용, stage DESIGN→IMPL, DISPOSITION append 는 design pass 지문을 바꾸지 않는다. DISPOSITION 은 impl pass 도 바꾸지 않는다
#   D. stage=worker 에서 scope=impl 결정 추가 후 러너 재실행 → design 으로 내려가지 않고 impl 로만 내려간다 (design 검증자 0회, impl 검증자 1회)
#   E. design 레코드 문장 1개·path SRC 파일 변경은 design(과 impl) PASS 를 깨고, implementation·approach·units 변경은 impl PASS 만 깬다
#   G. worktree conventions.md 내용은 design·impl 합의 입력이다 — 생성·변경·삭제하면 이전 PASS 를 재사용하지 않는다(upstream 지문도 함께).
#      러너 재실행은 design 부터 다시 검증하고, 재검증 검증자 프롬프트에는 바뀐 conventions 본문이 들어간다.
#   H. checkpoint version 4(Markdown 지문) 파일은 재사용되지 않는다
# =============================================================
set -u
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-fp-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
unset NTFY_TOPIC NTFY_TOKEN FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT CLAUDE_PID
source "$PROJECT_SRC/tests/contract-fixture.sh"
FC() { node "$SKILL_SRC/scripts/feature-contract.mjs" "$@"; }

# --- 임시 저장소: 스킬 복사 + CHANGE_ME 채움 ---
mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
LOADER="$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh"
RUNTIME_LIB="$TMP/repo/.claude/skills/feature/scripts/lib/runtime.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^TEST_CMD=\"CHANGE_ME\"|TEST_CMD=\"true\"|; s|^LINT_CMD=\"CHANGE_ME\"|LINT_CMD=\"true\"|; s|^VALIDATOR_CLI=.*|VALIDATOR_CLI=\"codex\"|; s|^WORKER_CLI=.*|WORKER_CLI=\"codex\"|" "$CFG" && rm -f "$CFG.bak"   # 검증자·워커 픽스처가 codex mock 에 있으므로 CLI 를 명시 고정(모델 기본값 독립)
cd "$TMP/repo" || exit 1
git init -q
printf '.agent-work/\n.claude/\n' > .gitignore
mkdir -p src docs && echo "base" > src/u01.txt && printf '# spec\nwidget answers fast\n' > docs/spec.md
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
mkdir -p .agent-work/reviews
printf '{"feature":"smoke-fp"}\n' > .agent-work/feature.json   # 러너가 계약 feature_id 를 대조할 id(--feature 부트스트랩 기록과 같은 필드)
RUN=".claude/skills/feature/scripts/feature-run.sh"
LOOP=".claude/skills/feature/scripts/consensus-loop.sh"
CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
CHECKPOINT_VERSION="$(grep -E '^CONSENSUS_CHECKPOINT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_LOG="$TMP/calls.log" FEATURE_LIVE_TEE=1 MOCK_VALIDATOR_CONTRACT="$CONTRACT" CONTRACT_FEATURE_ID=smoke-fp
: > "$MOCK_LOG"

# --- fake codex: 모든 호출을 기록한다. 검증자(read-only)는 대상별로 기록하고 PASS 를 -o 에 쓴다. 워커는 USER_DECISION 으로 멈춘다 ---
cat > "$TMP/bin/codex" <<'EOF'
#!/usr/bin/env bash
RESUME_TID=""
if [ "$1" = exec ] && [ "$2" = resume ]; then
  [ "$3" = --help ] && { echo "usage: codex exec resume [--json] [--output-schema] [--output-last-message] [--sandbox]"; exit 0; }
  RESUME_TID="$3"
fi
out=""; readonly_sb=0; prompt=""
while [ "$#" -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; --sandbox) [ "$2" = read-only ] && readonly_sb=1; shift 2;; *) prompt="$1"; shift;; esac; done
printf '{"type":"thread.started","thread_id":"%s"}\n' "${RESUME_TID:-mock-thread-$$}"
if [ "$readonly_sb" = 1 ]; then
  if printf '%s' "$prompt" | grep -q 'You are the design validator'; then echo "validator design" >> "$MOCK_LOG"
  elif printf '%s' "$prompt" | grep -q 'You are the implementation validator'; then echo "validator impl" >> "$MOCK_LOG"
  else echo "readonly unknown" >> "$MOCK_LOG"; fi
  conv_tag="$(printf '%s' "$prompt" | grep -o 'CONV-RULE-V[0-9]*' | sort -u | paste -sd, -)"
  [ -z "$conv_tag" ] || echo "conventions-in-prompt $conv_tag" >> "$MOCK_LOG"
  printf '{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}\n' "$MOCK_VALIDATOR_CONTRACT" > "$out"
  exit 0
fi
echo "worker" >> "$MOCK_LOG"
printf '{"status":"UNDECIDED","undecided":[{"kind":"USER_DECISION","location":"src/u01.txt","paths":["src/u01.txt"],"decision_needed":"policy","options":["a","b"]}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}' > "$out"
exit 0
EOF
cat > "$TMP/bin/claude" <<'EOF'
#!/usr/bin/env bash
echo "claude-called" >> "$MOCK_LOG"; exit 1
EOF
chmod +x "$TMP/bin/codex" "$TMP/bin/claude"

fake_pass() { # design|impl — 가짜 검증자가 PASS 를 -o 에 쓴다
  bash "$LOOP" "$1" > "$TMP/consensus-$1.log" 2>&1 || { cat "$TMP/consensus-$1.log"; fail "픽스처: $1 합의 PASS 체크포인트 생성 실패"; }
}
current() { ( source "$LOADER"; consensus_pass_current "$1" ) && echo true || echo false; }
pass_fp() { ( source "$LOADER"; consensus_pass_fingerprint "$1" ); }
upstream_fp() { ( source "$LOADER"; consensus_upstream_fingerprint "$1" ); }
run_runner() { : > "$MOCK_LOG"; bash "$RUN" > "$TMP/run.log" 2>&1; echo $?; }
decide() { # UD-id scope — 원장에 USER_DECISION append(오케스트레이터 몫)
  contract_fixture_decision "$TMP/repo" "$1" "$2"
}
redraft() { # jq-filter [design-accepted] — 정본을 바꾼 초안을 러너의 수용 함수로 받는다
  jq "$1" .agent-work/feature-contract.json > "$TMP/next.json" && FC encode "$TMP/next.json" > .agent-work/contract-draft.toon \
    && FC canon --sha .agent-work/feature-contract.json > .agent-work/contract-draft.base && contract_fixture_accept "$TMP/repo" smoke-fp "${2:-1}" \
    || fail "초안 수용 실패: $1"
}

contract_fixture_impl "$TMP/repo" smoke-fp "01-intake:src/u01.txt:tests/u01.sh" && contract_fixture_accept "$TMP/repo" smoke-fp 1 || fail "전제: IMPL 정본 준비 실패"
fake_pass design; fake_pass impl
[ "$(current design)" = true ] && [ "$(current impl)" = true ] || fail "전제: design/impl PASS 체크포인트가 유효하지 않음"
jq -e --argjson cv "$CHECKPOINT_VERSION" '.version==$cv' .agent-work/consensus-design.json >/dev/null || fail "전제: 체크포인트 포맷 버전이 $CHECKPOINT_VERSION 이 아님"
[ "$CHECKPOINT_VERSION" -ge 5 ] || fail "전제: 지문 입력이 계약으로 바뀌었으므로 CONSENSUS_CHECKPOINT_VERSION 은 5 이상이어야 함 (현재 $CHECKPOINT_VERSION)"

# ===== 사례 A: impl 결정은 design PASS 를 깨지 않는다 =====
design_fp_before="$(pass_fp design)"; design_up_before="$(upstream_fp design)"
decide UD-001 impl
[ "$(current design)" = true ] || fail "A: scope=impl 결정이 design PASS 를 무효화함"
[ "$(current impl)" = false ] || fail "A: scope=impl 결정인데 impl PASS 가 그대로 유효함"
[ "$(pass_fp design)" = "$design_fp_before" ] && [ "$(upstream_fp design)" = "$design_up_before" ] || fail "A: design PASS·upstream 지문이 scope=impl 결정으로 바뀜"
pass "A: scope=impl 결정 → design PASS 유지, impl PASS 만 무효"

# ===== 사례 B: design 결정은 둘 다 깬다 =====
fake_pass impl
[ "$(current impl)" = true ] || fail "B: 전제 — impl PASS 재동기화 실패"
decide UD-002 design
[ "$(current design)" = false ] || fail "B: scope=design 결정인데 design PASS 가 유효함"
[ "$(current impl)" = false ] || fail "B: scope=design 결정인데 impl PASS 가 유효함 (downstream 은 upstream 결정을 상속해야 함)"
pass "B: scope=design 결정 → design·impl PASS 모두 무효"

# ===== 사례 C: 표현·stage·DISPOSITION 은 pass 지문을 바꾸지 않는다 =====
fake_pass design; fake_pass impl
d0="$(pass_fp design)"; i0="$(pass_fp impl)"
# C-1. TOON 표현·key 순서만 다른 초안(키를 역순으로 넣은 JSON 을 encode)을 다시 수용 — 정본 바이트·지문 불변
redraft 'to_entries | reverse | from_entries | .design.contracts[0] |= (to_entries | reverse | from_entries)'
[ "$(pass_fp design)" = "$d0" ] && [ "$(pass_fp impl)" = "$i0" ] || fail "C-1: 표현·key 순서만 다른 초안 재수용이 PASS 지문을 바꿈"
# C-2. stage DESIGN→IMPL: 같은 request·design 의 DESIGN 정본과 IMPL 정본은 design pass 입력이 같다(stage 는 입력이 아니다)
fp_of() { FC fingerprint-input --kind design-pass --worktree . --journal .agent-work/decisions.jsonl --request-txt .agent-work/request.txt "$1" | shasum -a 256 | cut -d' ' -f1; }
jq 'del(.implementation, .approach, .units) | .stage = "DESIGN"' .agent-work/feature-contract.json > "$TMP/design-stage.json"
[ "$(fp_of "$TMP/design-stage.json")" = "$(fp_of .agent-work/feature-contract.json)" ] || fail "C-2: stage DESIGN→IMPL 이 design pass 입력을 바꿈"
[ "$(pass_fp design)" = "$d0" ] || fail "C-2: design pass 지문이 바뀜"
# C-3. DISPOSITION append(러너가 append 한 것처럼 ledger 갱신)는 design·impl pass 지문을 바꾸지 않는다
printf '%s\n' '{"type":"DISPOSITION","role":"DESIGNER","stage":"design","round":1,"issue_id":"B-01","disposition":"REJECT","reason":"not required","recorded_at":"t"}' >> .agent-work/decisions.jsonl
jq --argjson l "$(awk 'END{print NR}' .agent-work/decisions.jsonl)" --arg s "$(shasum -a 256 < .agent-work/decisions.jsonl | cut -d' ' -f1)" '.journal = {lines:$l, prefix_sha256:$s}' \
  .agent-work/contract-state.json > "$TMP/st.json" && cp "$TMP/st.json" .agent-work/contract-state.json
[ "$(pass_fp design)" = "$d0" ] && [ "$(pass_fp impl)" = "$i0" ] || fail "C-3: DISPOSITION append 가 PASS 지문을 바꿈"
[ "$(current design)" = true ] && [ "$(current impl)" = true ] || fail "C-3: DISPOSITION append 가 PASS 를 무효화함"
pass "C: TOON 표현·key 순서 재수용, stage DESIGN→IMPL, DISPOSITION append → design pass 지문 동일(DISPOSITION 은 impl 도 동일)"

# ===== 사례 D: stage=worker 에서 scope=impl 결정 추가 → impl 로만 내려감, design 검증자 0회 =====
printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' > .agent-work/run-state.json
decide UD-003 impl
rc="$(run_runner)"
grep -q 'impl 합의 PASS 가 현재 입력에 대해 유효하지 않음 — impl 부터' "$TMP/run.log" || { tail -20 "$TMP/run.log"; fail "D: 러너가 impl 로 내려가지 않음 (rc $rc)"; }
grep -q 'design 합의 PASS 가 현재 입력에 대해 유효하지 않음' "$TMP/run.log" && fail "D: scope=impl 결정인데 러너가 design 으로 내려감"
[ "$(grep -c '^validator design' "$MOCK_LOG")" -eq 0 ] || fail "D: design 검증자가 호출됨 ($(grep -c '^validator design' "$MOCK_LOG")회)"
[ "$(grep -c '^validator impl' "$MOCK_LOG")" -eq 1 ] || fail "D: impl 검증자 호출이 1회가 아님: $(paste -sd'|' "$MOCK_LOG")"
grep -q 'claude-called' "$MOCK_LOG" && fail "D: 디자이너/리뷰어가 호출됨 (PASS 픽스처인데)"
[ "$(current impl)" = true ] || fail "D: impl 재합의 뒤 impl PASS 가 현재 입력(새 scope=impl 결정 포함)에 대해 유효하지 않음"
pass "D: scope=impl 결정 후 재실행 → design PASS 재사용(검증자 0회), impl 만 재검증(1회)"

# ===== 사례 E: design 레코드·SRC 파일·하위 절 변경 =====
# 사례 D 의 워커 mock 이 남긴 DOC_GAP 체크포인트를 옆으로 옮긴다 — 대기 중이면 G1 이 gap DEC 밖 초안을 거부한다(design.md 4.6-c)
[ ! -f .agent-work/doc-gap-resume.json ] || mv .agent-work/doc-gap-resume.json "$TMP/doc-gap-resume.after-d.json"
fake_pass design; fake_pass impl
redraft '.design.contracts[0].statement += " Changed."'
[ "$(current design)" = false ] && [ "$(current impl)" = false ] || fail "E-1: design 문장 변경이 design·impl PASS 를 깨지 않음"
fake_pass design; fake_pass impl
redraft '.request.sources += [{"id":"SRC-002","kind":"SPEC_DOCUMENT","path":"docs/spec.md"}] | .request.requirements[0].source_refs += ["SRC-002"]'
fake_pass design; fake_pass impl
cp docs/spec.md "$TMP/spec.keep"; echo "new line" >> docs/spec.md
[ "$(current design)" = false ] && [ "$(current impl)" = false ] || fail "E-2: path SRC 파일 변경이 design·impl PASS 를 깨지 않음"
cp "$TMP/spec.keep" docs/spec.md
[ "$(current design)" = true ] && [ "$(current impl)" = true ] || fail "E-2: SRC 파일을 되돌렸는데 PASS 가 복구되지 않음"
for f in '.implementation.points[0].behavior += " More."' '.approach.decisions[0].contract += " More."' '.units[0].title += " More"'; do
  redraft "$f"
  [ "$(current design)" = true ] && [ "$(current impl)" = false ] || fail "E-3: 하위 절 변경($f)이 design PASS 를 깨거나 impl PASS 를 깨지 않음"
  fake_pass impl
done
pass "E: design 문장·SRC 파일 변경 → design·impl PASS 무효(되돌리면 복구), implementation·approach·units 변경 → impl PASS 만 무효"

# ===== 사례 G: conventions.md 내용은 합의 입력 — 변경 시 design·impl PASS 무효 =====
[ "$(current design)" = true ] && [ "$(current impl)" = true ] || fail "G: 전제 — design/impl PASS 가 유효하지 않음"
[ ! -e conventions.md ] || fail "G: 전제 — 임시 저장소에 conventions.md 가 이미 있음"
d_none="$(pass_fp design)"; i_none="$(pass_fp impl)"; du_none="$(upstream_fp design)"; iu_none="$(upstream_fp impl)"
[ "$(pass_fp design)" = "$d_none" ] && [ "$(pass_fp impl)" = "$i_none" ] || fail "G: conventions 없는 프로젝트의 PASS 지문이 호출마다 다름"
printf '# conventions\n- CONV-RULE-V1 Service 는 엔티티를 반환하지 않는다\n' > conventions.md
[ "$(current design)" = false ] && [ "$(current impl)" = false ] || fail "G-1: conventions.md 가 생겼는데 이전 PASS 가 재사용됨"
[ "$(upstream_fp design)" != "$du_none" ] && [ "$(upstream_fp impl)" != "$iu_none" ] || fail "G-1: conventions 생성이 upstream 지문을 바꾸지 않음"
: > "$MOCK_LOG"; fake_pass design; fake_pass impl
[ "$(current design)" = true ] && [ "$(current impl)" = true ] || fail "G-1: conventions 반영 재합의 뒤 PASS 가 유효하지 않음"
[ "$(grep -c '^conventions-in-prompt CONV-RULE-V1$' "$MOCK_LOG")" -eq 2 ] || fail "G-1: design·impl 검증자 프롬프트에 conventions 본문이 없음: $(paste -sd'|' "$MOCK_LOG")"
cp conventions.md "$TMP/conventions.v1"
printf -- '- CONV-RULE-V2 Repository 는 Service 에서만 호출한다\n' >> conventions.md
[ "$(current design)" = false ] && [ "$(current impl)" = false ] || fail "G-3: conventions.md 내용이 바뀌었는데 이전 PASS 가 재사용됨"
cp "$TMP/conventions.v1" conventions.md
[ "$(current design)" = true ] && [ "$(current impl)" = true ] || fail "G-3: conventions.md 를 되돌렸는데 PASS 가 복구되지 않음"
printf -- '- CONV-RULE-V2 Repository 는 Service 에서만 호출한다\n' >> conventions.md
printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' > .agent-work/run-state.json
rc="$(run_runner)"
grep -q 'design 합의 PASS 가 현재 입력에 대해 유효하지 않음 — design 부터' "$TMP/run.log" || { tail -20 "$TMP/run.log"; fail "G-4: conventions 변경 뒤 러너가 design 으로 내려가지 않음 (rc $rc)"; }
[ "$(grep -c '^validator design' "$MOCK_LOG")" -eq 1 ] && [ "$(grep -c '^validator impl' "$MOCK_LOG")" -eq 1 ] || fail "G-4: design·impl 검증자 호출이 각 1회가 아님: $(paste -sd'|' "$MOCK_LOG")"
[ "$(grep -c '^conventions-in-prompt CONV-RULE-V1,CONV-RULE-V2$' "$MOCK_LOG")" -eq 2 ] || fail "G-4: 재검증 프롬프트에 바뀐 conventions 본문이 없음: $(paste -sd'|' "$MOCK_LOG")"
[ "$(current design)" = true ] && [ "$(current impl)" = true ] || fail "G-4: 재합의 뒤 PASS 가 현재 conventions 에 대해 유효하지 않음"
mv conventions.md "$TMP/conventions.removed"
[ "$(current design)" = false ] && [ "$(current impl)" = false ] || fail "G-6: conventions.md 가 사라졌는데 이전 PASS 가 재사용됨"
: > conventions.md
[ "$(pass_fp design)" != "$(mv conventions.md "$TMP/conventions.empty"; pass_fp design)" ] || fail "G-6: 빈 conventions.md 와 파일 부재가 같은 지문임"
fake_pass design; fake_pass impl
pass "G: conventions.md 생성·변경·삭제 → design·impl PASS 무효(되돌리면 복구), 러너는 design 부터 새 conventions 로 재검증"

# ===== 사례 H: checkpoint version 4 는 재사용되지 않는다 =====
[ "$(current design)" = true ] || fail "H: 전제 — design PASS 가 유효하지 않음"
jq '.version = 4' .agent-work/consensus-design.json > "$TMP/cp.json" && cp "$TMP/cp.json" .agent-work/consensus-design.json
[ "$(current design)" = false ] || fail "H: checkpoint version 4 파일이 재사용됨"
pass "H: CONSENSUS_CHECKPOINT_VERSION 4 체크포인트는 재사용되지 않음"

rm -rf "$TMP"
echo "[SMOKE OK] 계약 기반 합의 지문 스모크 전체 통과"
