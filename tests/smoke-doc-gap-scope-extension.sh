#!/usr/bin/env bash
# =============================================================
# 스모크: 구현 후 DOC_GAP 의 범위 확장(scope extension) + 사용자 결정의 unit 영향 범위 태그([units=…]) + 구현 문서 인용 경로 검사 — 실제 LLM 호출 없음(공용 mock CLI), 임시 저장소
# 파일 경로: tests/smoke-doc-gap-scope-extension.sh
# 사용법: bash tests/smoke-doc-gap-scope-extension.sh
#
# 불변식: unit 워커 gap 의 사용자 결정이 그 unit scope 밖 파일을 요구하면, 사용자가 확인한 파일 목록(doc-gap-scope-extension.json)을 러너가 검증해
#   manifest(원본 + lock)에 **경로 추가만** 적용하고 검증자·디자이너·impl 재합의 없이 그 unit 부터 이어 간다. 승인되지 않은 변경·허용 범위 밖 요청은 모델 0회로 멈춘다.
# 사례:
#   S1. 정상 확장(gap unit + 진행 흔적 없는 뒤 unit) → manifest 원본·lock 갱신·요청 소비, validator/designer 0, gap unit 워커가 [CHANGED CONTRACT] 로 추가 파일을 받음,
#       consensus-impl.json·완료 unit 01 의 done.json·계약 스냅샷 불변
#   S6. 후속 gap(unit 03)이 앞 확장 기록을 prior_scope_extensions 로 승계 → 두 번째 확장(사슬: 앞 approved == 다음 base) → DONE
#       + 그 답에 [units=03-tail] 결정을 더해도 완료 unit 01·02 에 영향 확정(UNIT_CONTRACT_IMPACT_REQUIRED)을 요구하지 않음
#   S2. 미승인 추가(manifest 손편집) → DOC_GAP_SCOPE_EXCEEDED(모델 0, 안내에 요청 형식), 손편집 + 요청 → DOC_GAP_SCOPE_EXTENSION_INVALID
#   S3. 허용 범위 밖 요청(완료 unit·gap unit 누락·하네스 게이트(hooks·settings·agents·실행 중인 스킬·WORK_DIR)·이미 scope·gitignore·디렉터리·비정규 경로·glob·없는 unit·지문 불일치·알 수 없는 필드·tag 불일치)
#       → DOC_GAP_SCOPE_EXTENSION_INVALID, 모델 0, manifest·체크포인트 불변 / 검사 정책 입력 판정(함수)
#   S4. 중복·중단: journal 만 기록된 채 중단 → 이어 적용 / 네 파일 중 둘만 바뀐 채 중단 → 나머지만 적용(중복 없음) / APPLIED 뒤 요청이 남은 채 중단 → 소비만 /
#       적용 도중 제3의 내용 → INVALID / APPLIED 뒤 다른 요청 → INVALID / APPLIED 뒤 답 줄 변경 → INVALID
#   S5. 추가 파일에 외부 변경(워커 기준선 → gap 시점) → DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE(모델 0, 미적용)
#   S7. 리뷰 DOC_GAP 체크포인트에 요청 → INVALID(unit 워커 gap 전용), 이미 수리된 체크포인트 위의 요청 → INVALID
#   S8. decisions.md 기존 줄 수정(해결 범위 밖) + 유효한 요청 → manifest·lock 을 고치기 전에 INVALID(scope_extension 미기록)
#   S9. 외부 리뷰 반영: APPLYING 중 implementation.md 변경 → INVALID(새 승인 지문 없음) / 답 줄의 질문 불일치·플레이스홀더·파일 목록 없음·목록 불일치 → INVALID /
#       journal 뒤 승인 목록 변경 → INVALID / 따옴표·경로 표기가 다른 검사 스크립트 → 정책 입력 / mode 만 바뀐 외부 변경 → FOREIGN_CHANGE /
#       unit targeted_test 가 실행하는 스크립트 → 정책 입력 / 기록·적용 뒤 정책 선언·gitignore → 이어 적용·소비 없이 INVALID /
#       check-ignore 실패(심볼릭 링크 아래 경로) → ENV_ERROR
#   P2. [units=…]: 전역 결정 줄 → 완료 unit 영향 확정 요구(종전) / [units=02-drop] → 요구 없음 / 무효 태그 → DECISION_UNITS_INVALID(모델 0) /
#       태그 없는 렌더링은 종전 파이프라인과 바이트 동일 / 에스컬레이션 답 줄의 [units=…] 는 답으로 인정
#   C.  implementation.md·approach.md 의 `<경로>:L<n>` 인용 — 함수 판정(있음·유일·scope 생성 가능 통과 / 없음·모호 위반 / 코드 블록·URL·낱말 제외) + 러너는 검증자 호출 전 NEED_DOCS
# =============================================================
set -u
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-scopeext-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
LOADER="$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh"
RUNTIME_LIB="$TMP/repo/.claude/skills/feature/scripts/lib/runtime.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^TEST_CMD=\"CHANGE_ME\"|TEST_CMD=\"echo full-test >> $TMP/calls.log\"|; s|^LINT_CMD=\"CHANGE_ME\"|LINT_CMD=\"echo full-lint >> $TMP/calls.log\"|" "$CFG" && rm -f "$CFG.bak"
cd "$TMP/repo" || exit 1
git init -q
printf '.agent-work/\n.claude/\nignored/\n' > .gitignore
mkdir -p src cfg ignored && for u in 01 02 03; do echo "base $u" > "src/u$u.txt"; done
echo "base cfg" > cfg/build.conf; echo "ignored" > ignored/x.txt
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
mkdir -p .agent-work/reviews
for doc in request design implementation approach; do printf '# %s\n' "$doc" > ".agent-work/$doc.md"; done
printf '\n## 01\nunit 01 contract\n\n## 02\nunit 02 contract\n\n## 03\nunit 03 contract\n' >> .agent-work/implementation.md
: > .agent-work/decisions.md
printf '{"version":1,"files":["src/u01.txt","src/u02.txt","src/u03.txt"],"new_file_roots":[]}\n' > .agent-work/feature-scope.json
# unit 01 의 targeted test 는 S5 에서만 범위 밖 파일을 바꾼다(다른 세션의 변경을 흉내 — 워커 기준선 뒤, gap 기록 전)
cat > .agent-work/implementation-units.json <<EOF
{"version":1,"units":[
 {"id":"01-intake","title":"접수","goal":"unit 01","requirements":["REQ-01"],"scope":{"files":["src/u01.txt"],"new_file_roots":[]},"references":["implementation.md#01"],"targeted_test":"echo test-01 >> $TMP/calls.log; bash $TMP/bin/side-01"},
 {"id":"02-drop","title":"Drop","goal":"unit 02","requirements":["REQ-02"],"scope":{"files":["src/u02.txt"],"new_file_roots":[]},"references":["implementation.md#02"],"targeted_test":"echo test-02 >> $TMP/calls.log"},
 {"id":"03-tail","title":"Tail","goal":"unit 03","requirements":["REQ-03"],"scope":{"files":["src/u03.txt"],"new_file_roots":[]},"references":["implementation.md#03"],"targeted_test":"echo test-03 >> $TMP/calls.log; [ ! -f tools/unit-check.sh ] || bash tools/unit-check.sh"}
]}
EOF
# unit 01 targeted test 의 부작용(S5·S9e — 워커 기준선 뒤 다른 세션의 변경을 흉내). 경로는 이 헬퍼 안에만 둔다
cat > "$TMP/bin/side-01" <<EOF
#!/usr/bin/env bash
if [ -f $TMP/mock-state/foreign-on-test-01 ]; then rm -f $TMP/mock-state/foreign-on-test-01; echo foreign >> cfg/build.conf; fi
if [ -f $TMP/mock-state/chmod-on-test-01 ]; then rm -f $TMP/mock-state/chmod-on-test-01; chmod +x cfg/build.conf; fi
exit 0
EOF
cp .agent-work/feature-scope.json "$TMP/orig-scope.json"; cp .agent-work/implementation-units.json "$TMP/orig-units.json"
RUN=".claude/skills/feature/scripts/feature-run.sh"
CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
REVIEW_CONTRACT="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_LOG="$TMP/calls.log" MOCK_STATE="$TMP/mock-state" FEATURE_LIVE_TEE=1 MOCK_VALIDATOR_CONTRACT="$CONTRACT" MOCK_REVIEW_CONTRACT="$REVIEW_CONTRACT"
mkdir -p "$MOCK_STATE"

# --- 공용 mock CLI (역할은 스키마로 판별) ---
cat > "$TMP/bin/mock-cli" <<'EOF'
#!/usr/bin/env bash
cli="$(basename "$0")"
out=""; schema=""; prompt=""; editing=0
while [ "$#" -gt 0 ]; do case "$1" in
  exec|-p|--json) shift;;
  -o) out="$2"; shift 2;;
  --output-schema) schema="$(cat "$2")"; shift 2;;
  --json-schema) schema="$2"; shift 2;;
  --sandbox) [ "$2" = workspace-write ] && editing=1; shift 2;;
  --permission-mode) editing=1; shift 2;;
  -m|-c|--model|--effort|--output-format|--tools|--allowedTools|--disallowedTools|--append-system-prompt|--session-id|--resume) shift 2;;
  *) prompt="$1"; shift;;
esac; done
usage='"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":0,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}'
[ "$cli" = codex ] && printf '{"type":"thread.started","thread_id":"mock-thread-%s"}\n' "$$"
emit() { if [ "$cli" = codex ]; then if [ -n "$out" ]; then printf '%s\n' "$1" > "$out"; else printf '%s\n' "$1"; fi; else printf '{"structured_output":%s,%s}\n' "$1" "$usage"; fi; }
role=""
case "$schema" in
  *'"blocking_issues"'*) role=validator;;
  *'"issues"'*) role=reviewer;;
  *'"context_updates"'*) role=worker;;
  "") [ "$editing" = 1 ] && role=editor;;
esac
[ -n "$role" ] || { echo "UNKNOWN-ROLE" >> "$MOCK_LOG"; exit 1; }
case "$role" in
  validator) echo "validator" >> "$MOCK_LOG"; emit "{\"schema_version\":$MOCK_VALIDATOR_CONTRACT,\"verdict\":\"PASS\",\"blocking_issues\":[]}"; exit 0;;
  editor) echo "editor" >> "$MOCK_LOG"; if [ "$cli" = codex ]; then echo ok; else printf '{"result":"ok",%s}\n' "$usage"; fi; exit 0;;
  reviewer)
    mode="$(cat "$MOCK_STATE/review-next" 2>/dev/null || echo APPROVE)"; printf 'APPROVE' > "$MOCK_STATE/review-next"
    echo "reviewer $mode" >> "$MOCK_LOG"
    if [ "$mode" = DOCGAP ]; then
      emit "{\"schema_version\":$MOCK_REVIEW_CONTRACT,\"verdict\":\"REQUEST_CHANGES\",\"issues\":[{\"id\":\"R-01\",\"action\":\"DOC_GAP\",\"category\":\"UNDECIDED_APPROACH\",\"evidence_type\":\"DIRECT_MISMATCH\",\"basis_refs\":[\"approach.md:L1-L1\"],\"code_refs\":[\"src/u01.txt:L1-L1\"],\"reachable_scenario\":\"\",\"impact\":\"i\",\"why_blocks_now\":\"w\",\"required_outcome\":\"r\",\"origin\":\"ROUND_1\",\"previous_issue_id\":\"\",\"fix_ref\":\"\",\"user_question\":\"q\",\"options\":[\"a\",\"b\"]}]}"
    else emit "{\"schema_version\":$MOCK_REVIEW_CONTRACT,\"verdict\":\"APPROVE\",\"issues\":[]}"; fi
    exit 0;;
esac
if printf '%s' "$prompt" | grep -q '^\[REVIEW GAP CONTEXT\]$'; then
  echo "review-gap-worker" >> "$MOCK_LOG"; emit '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'; exit 0
fi
unit="$(printf '%s' "$prompt" | grep -oE '"id": *"[0-9]+-[a-z0-9-]+"' | head -1 | sed -E 's/.*"([0-9]+-[a-z0-9-]+)"/\1/')"
n="${unit%%-*}"
echo "worker ${unit:-none}" >> "$MOCK_LOG"
printf '%s' "$prompt" > "$MOCK_STATE/prompt-$n.txt"
echo "worker $unit" >> "src/u$n.txt"
# 확장으로 scope 에 들어온 파일만 고친다(scope 밖이면 러너의 write-set 검사가 멈춘다 — 확장이 실제로 적용됐다는 증거)
if [ "$n" = 02 ] && printf '%s' "$prompt" | grep -q '"cfg/build.conf"'; then echo "worker $unit cfg" >> cfg/build.conf; fi
if [ "$n" = 03 ] && printf '%s' "$prompt" | grep -q '"src/u03-extra.txt"'; then echo "extra" > src/u03-extra.txt; fi
if [ "$n" = 03 ] && printf '%s' "$prompt" | grep -q '"src/u03-more.txt"'; then echo "more" > src/u03-more.txt; fi
if [ -f "$MOCK_STATE/undecided-$n" ]; then
  rm -f "$MOCK_STATE/undecided-$n"
  emit "$(printf '{"status":"UNDECIDED","undecided":[{"kind":"DOC_GAP","location":"src/u%s.txt","paths":["src/u%s.txt"],"decision_needed":"설정 위치 %s","options":["범위 밖 설정 파일","코드 안"]}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}' "$n" "$n" "$n")"; exit 0
fi
emit "$(printf '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[{"name":"u%s","result":"PASS"}],"context_updates":{"upsert":[],"remove":[]}}' "$n")"
exit 0
EOF
chmod +x "$TMP/bin/mock-cli"; cp "$TMP/bin/mock-cli" "$TMP/bin/claude"; cp "$TMP/bin/mock-cli" "$TMP/bin/codex"

fake_pass() { bash .claude/skills/feature/scripts/consensus-loop.sh "$1" > "$TMP/consensus-$1.log" 2>&1 || { cat "$TMP/consensus-$1.log"; fail "픽스처: $1 합의 PASS 체크포인트 생성 실패"; }; }
fake_pass design; fake_pass impl
run_runner() { : > "$MOCK_LOG"; bash "$RUN" > "$TMP/run.log" 2>&1; echo $?; }
reason() { jq -r '.reason' .agent-work/run-state.json; }
status() { jq -r '.status' .agent-work/run-state.json; }
calls() { grep -c "^$1" "$MOCK_LOG" 2>/dev/null || true; }
seq_calls() { paste -sd'|' "$MOCK_LOG"; }
gap() { jq -r "$1" .agent-work/doc-gap-resume.json; }
sha() { if [ -f "$1" ]; then shasum -a 256 "$1" | cut -c1-64; else echo MISSING; fi; }
manifests_sha() { for f in feature-scope.json feature-scope.lock.json implementation-units.json implementation-units.lock.json; do sha ".agent-work/$f"; done | paste -sd, -; }
no_reconsensus() {
  [ "$(calls validator)" -eq 0 ] || fail "$1: 검증자가 호출됨 ($(seq_calls))"
  [ "$(calls editor)" -eq 0 ] || fail "$1: 디자이너/수정자(편집 역할)가 호출됨 ($(seq_calls))"
  grep -q 'consensus-loop impl\|impl 부터\|NEED_DOCS' "$TMP/run.log" && fail "$1: impl 재합의 경로로 빠짐: $(grep 'impl 부터\|NEED_DOCS' "$TMP/run.log")"
  return 0
}
reset_tree() { # 테스트 환경 정리(파이프라인 동작 아님)
  git checkout -q -- src cfg; chmod -x cfg/build.conf; rm -f src/u03-extra.txt src/u03-more.txt
  rm -rf .agent-work/units .agent-work/implementation-context.json .agent-work/implementation-units.lock.json .agent-work/feature-scope.lock.json .agent-work/worker-baseline.tree \
    .agent-work/worker-result.json .agent-work/review-gap-result.json .agent-work/review-gap-*.tree .agent-work/review-impl.json .agent-work/approved.fingerprint \
    .agent-work/reviews/impl-attempt-* .agent-work/.session-* .agent-work/worker-session.json .agent-work/worker-session.migrate* .agent-work/worker-handoff.json \
    .agent-work/doc-gap-resume.json .agent-work/doc-gap-scope-extension*.json .agent-work/worker-outcome.guard.json .agent-work/unit-contract-impact*.json "$MOCK_STATE"/*
  cp "$TMP/orig-scope.json" .agent-work/feature-scope.json; cp "$TMP/orig-units.json" .agent-work/implementation-units.json
  : > .agent-work/decisions.md; printf '# approach\n' > .agent-work/approach.md
  fake_pass impl
  printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' > .agent-work/run-state.json
}
to_waiting_02() { # unit 01 완료 + unit 02 워커 gap(WAITING_USER)
  reset_tree; touch "$MOCK_STATE/undecided-02"
  local rc; rc="$(run_runner)"
  [ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] && [ "$(gap .unit_id)" = 02-drop ] || { tail -20 "$TMP/run.log"; fail "$1: 전제(unit 02 gap) 실패 — rc $rc/$(reason)"; }
}
answer() { # unit-num — 사용자 역할: 답 줄 + approach.md 최소 동기화
  printf -- '- [USER-QUESTION][scope=impl][worker-gap=%s#1] 설정 위치 %s → 범위 밖 설정 파일\n' "$(gap .unit_id)" "$1" >> .agent-work/decisions.md
  printf '\n## 결정 %s (REQUIRED)\n설정은 범위 밖 설정 파일에 둔다.\n' "$1" >> .agent-work/approach.md
}
ext_token() { # unit_files-json → 답 줄에 넣는 승인 목록 [scope-ext=<unit>:<경로>,…;<unit>:…]
  jq -r '"[scope-ext=" + ([to_entries[] | .key + ":" + (.value | join(","))] | join(";")) + "]"' <<< "$1"
}
bind() { # unit-num unit_files-json [답] [질문] — 사용자 역할: gap 답 줄에 사용자가 확인한 파일 목록을 함께 적는다(decisions.md 추가만)
  printf -- '- [USER-QUESTION][scope=impl][worker-gap=%s#1] %s → %s %s\n' "$(gap .unit_id)" "${4:-설정 위치 $1}" "${3:-범위 밖 설정 파일}" "$(ext_token "$2")" >> .agent-work/decisions.md
}
answer_ext() { # unit-num unit_files-json — 범위 확장을 요구하는 답: 답 줄(파일 목록 결속) + approach.md 최소 동기화
  bind "$1" "$2"
  printf '\n## 결정 %s (REQUIRED)\n설정은 범위 밖 설정 파일에 둔다.\n' "$1" >> .agent-work/approach.md
}
req_bound() { # unit_files-json [gap_tag] [fingerprint] — 그 목록을 답 줄에 결속한 뒤 요청을 쓴다(S3: 거부 사유가 결속 불일치가 아니라 그 사례의 것이 되게)
  bind 02 "$1"; write_request "$@"
}
write_request() { # unit_files-json [gap_tag] [fingerprint]
  jq -n --arg tag "${2:-$(gap '.gaps[0].tag')}" --arg fp "${3:-$(gap .gap_impl_fingerprint)}" --argjson uf "$1" \
    '{version:1, gap_tag:$tag, gap_impl_fingerprint:$fp, unit_files:$uf}' > .agent-work/doc-gap-scope-extension.json
}
lib() { ( source "$LOADER" >/dev/null 2>&1; "$@" ); }

# ===== S1: 정상 확장 =====
to_waiting_02 S1
grep -q 'doc-gap-scope-extension.json' .agent-work/run-state.json && grep -qF "$(gap .gap_impl_fingerprint)" .agent-work/run-state.json \
  || fail "S1: UNDECIDED 안내에 범위 확장 요청 형식·gap_impl_fingerprint 가 없음: $(jq -r .detail .agent-work/run-state.json)"
answer_ext 02 '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'
C_IMPL="$(sha .agent-work/consensus-impl.json)"; D01="$(sha .agent-work/units/01-intake/done.json)"; K01="$(sha .agent-work/units/01-intake/contract/contract.json)"
write_request '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'
touch "$MOCK_STATE/undecided-03"   # S6: 후속 gap
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] && [ "$(gap .unit_id)" = 03-tail ] || { tail -30 "$TMP/run.log"; fail "S1: 확장 뒤 unit 02 → unit 03 gap 기대, 실제 rc $rc/$(reason)"; }
[ "$(seq_calls)" = "worker 02-drop|test-02|worker 03-tail" ] || fail "S1: 호출 순서 불일치(01 재호출·검증자 금지): $(seq_calls)"
no_reconsensus S1
grep -q 'DOC_GAP 범위 확장 적용됨' "$TMP/run.log" || fail "S1: 적용 로그가 없음"
cmp -s .agent-work/feature-scope.json .agent-work/feature-scope.lock.json && cmp -s .agent-work/implementation-units.json .agent-work/implementation-units.lock.json || fail "S1: 원본과 lock 이 다름"
jq -e '.files == ["src/u01.txt","src/u02.txt","src/u03.txt","cfg/build.conf","src/u03-extra.txt"] and .new_file_roots == []' .agent-work/feature-scope.lock.json >/dev/null || fail "S1: feature-scope 확장 불일치: $(jq -c . .agent-work/feature-scope.lock.json)"
jq -e '[.units[] | {id, f:.scope.files}] == [{id:"01-intake",f:["src/u01.txt"]},{id:"02-drop",f:["src/u02.txt","cfg/build.conf"]},{id:"03-tail",f:["src/u03.txt","src/u03-extra.txt"]}]
  and ([.units[].targeted_test] | length) == 3' .agent-work/implementation-units.lock.json >/dev/null || fail "S1: unit scope 확장 불일치: $(jq -c '[.units[] | {id, f:.scope.files}]' .agent-work/implementation-units.lock.json)"
[ ! -f .agent-work/doc-gap-scope-extension.json ] && ls .agent-work/doc-gap-scope-extension.used.*.json >/dev/null 2>&1 || fail "S1: 요청 파일이 소비되지 않음"
[ "$(tail -1 cfg/build.conf)" = "worker 02-drop cfg" ] || fail "S1: gap unit 워커가 추가된 파일을 고치지 못함(범위 미적용)"
grep -qE '^\+.*"cfg/build.conf"' "$MOCK_STATE/prompt-02.txt" || fail "S1: gap unit 워커의 [CHANGED CONTRACT] 에 추가 파일 diff 가 없음"
grep -q 'kind=RESUME' "$MOCK_STATE/prompt-02.txt" || fail "S1: gap unit 워커 턴이 RESUME 이 아님"
[ -f src/u03-extra.txt ] || fail "S1: 뒤 unit 03 이 확장된 scope 를 받지 못함"
[ "$(sha .agent-work/consensus-impl.json)" = "$C_IMPL" ] && [ "$(sha .agent-work/units/01-intake/done.json)" = "$D01" ] && [ "$(sha .agent-work/units/01-intake/contract/contract.json)" = "$K01" ] \
  || fail "S1: consensus-impl.json·완료 unit 01 의 done/계약 기록이 바뀜"
jq -e '(.prior_scope_extensions | length) == 1 and .prior_scope_extensions[0].state == "APPLIED"
  and .prior_scope_extensions[0].added_files == ["cfg/build.conf","src/u03-extra.txt"]
  and .prior_scope_extensions[0].gap_tags == ["worker-gap=02-drop#1"]
  and .prior_scope_extensions[0].approved_frozen_hash == .frozen_docs_hash
  and any(.prior_gaps[]; .tag == "worker-gap=02-drop#1")' .agent-work/doc-gap-resume.json >/dev/null \
  || fail "S1: 후속 gap 체크포인트가 확장 기록을 승계하지 않음: $(jq -c '{prior_scope_extensions, frozen_docs_hash}' .agent-work/doc-gap-resume.json)"
pass "S1: 정상 확장 — manifest 원본·lock 경로 추가만, 요청 소비, 검증자·디자이너 0, [CHANGED CONTRACT] 전달, 완료 unit·PASS 기록 불변, 후속 gap 이 확장 기록 승계"

# ===== S6: 후속 gap 의 두 번째 확장(사슬) + [units=03-tail] 결정은 완료 unit 영향 확정을 부르지 않는다 =====
answer_ext 03 '{"03-tail":["src/u03-more.txt"]}'
printf -- '- [USER-QUESTION][scope=impl][units=03-tail] tail 의 보조 파일 이름 → src/u03-more.txt\n' >> .agent-work/decisions.md
write_request '{"03-tail":["src/u03-more.txt"]}'
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "S6: 두 번째 확장 뒤 DONE 기대, 실제 rc $rc/$(reason)"; }
[ "$(seq_calls)" = "worker 03-tail|test-03|reviewer APPROVE|full-test|full-lint" ] || fail "S6: 호출 순서 불일치: $(seq_calls)"
no_reconsensus S6
grep -q 'UNIT_CONTRACT_IMPACT_REQUIRED' "$TMP/run.log" && fail "S6: [units=03-tail] 결정이 완료 unit 의 영향 확정을 요구함"
jq -e '.next_step == "RESOLVED" and .scope_extension.state == "APPLIED" and .scope_extension.base_frozen_hash == .prior_scope_extensions[0].approved_frozen_hash' .agent-work/doc-gap-resume.json >/dev/null \
  || fail "S6: 확장 사슬 불일치: $(jq -c '{next_step, scope_extension, prior:[.prior_scope_extensions[].approved_frozen_hash]}' .agent-work/doc-gap-resume.json)"
jq -e '.files[-1] == "src/u03-more.txt" and (.files | length) == 6 and (.files | unique | length) == 6' .agent-work/feature-scope.lock.json >/dev/null || fail "S6: 두 번째 확장 결과 불일치"
grep -qF '[units=03-tail]' .agent-work/units/03-tail/contract/baseline/contract.txt && ! grep -qF '[units=03-tail]' .agent-work/units/03-tail/contract/baseline/global.txt \
  || fail "S6: [units=03-tail] 결정이 unit 03 의 local 계약에 들어가지 않음"
[ -f src/u03-more.txt ] && [ "$(sha .agent-work/units/01-intake/done.json)" = "$D01" ] || fail "S6: 두 번째 확장 파일 미생성 또는 unit 01 완료 기록 변경"
pass "S6: 후속 gap 의 두 번째 확장이 앞 확장과 사슬로 이어져 DONE, [units=03-tail] 결정은 unit 03 계약에만 들어가 완료 unit 01·02 영향 확정 없음"

# ===== S2: 미승인 추가(manifest 손편집) =====
to_waiting_02 S2; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'
jq '.files += ["cfg/build.conf"]' "$TMP/orig-scope.json" > .agent-work/feature-scope.json
jq '.units[1].scope.files += ["cfg/build.conf"]' "$TMP/orig-units.json" > .agent-work/implementation-units.json
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXCEEDED ] && [ ! -s "$MOCK_LOG" ] || { tail -20 "$TMP/run.log"; fail "S2: 손편집 manifest → DOC_GAP_SCOPE_EXCEEDED(모델 0) 기대, 실제 rc $rc/$(reason) calls $(seq_calls)"; }
grep -q 'doc-gap-scope-extension.json' .agent-work/run-state.json || fail "S2: SCOPE_EXCEEDED 안내에 요청 형식이 없음"
write_request '{"02-drop":["cfg/build.conf"]}'
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap '.scope_extension // "none"')" = none ] \
  || fail "S2: 손편집 + 요청 → INVALID(모델 0, 미기록) 기대, 실제 rc $rc/$(reason)"
pass "S2: 미승인 manifest 변경 → DOC_GAP_SCOPE_EXCEEDED(모델 0, 요청 형식 안내), 손편집 위의 요청은 받지 않음"

# ===== S3: 허용 범위 밖 요청 =====
to_waiting_02 S3; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'
BASE_M="$(manifests_sha)"
bad_case() { # label request-writer...
  local label="$1"; shift
  "$@"
  local rc; rc="$(run_runner)"
  [ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] || { tail -15 "$TMP/run.log"; fail "S3($label): INVALID 기대, 실제 rc $rc/$(reason)"; }
  [ ! -s "$MOCK_LOG" ] || fail "S3($label): 모델이 호출됨: $(seq_calls)"
  [ "$(manifests_sha)" = "$BASE_M" ] && [ "$(gap '.scope_extension // "none"')" = none ] && [ "$(gap .next_step)" = WAITING_USER ] || fail "S3($label): manifest·체크포인트가 바뀜"
  [ -f .agent-work/doc-gap-scope-extension.json ] || fail "S3($label): 거부한 요청을 소비함"
}
bad_case completed-unit req_bound '{"01-intake":["cfg/build.conf"],"02-drop":["cfg/build.conf"]}'
grep -q '앞의 unit' .agent-work/run-state.json || fail "S3: 완료 unit 사유가 없음"
bad_case no-gap-unit req_bound '{"03-tail":["src/u03-extra.txt"]}'
bad_case harness-claude req_bound '{"02-drop":[".claude/hooks/x.sh"]}'
bad_case harness-workdir req_bound '{"02-drop":[".agent-work/x.md"]}'
bad_case harness-settings req_bound '{"02-drop":[".claude/settings.json"]}'
bad_case running-skill req_bound '{"02-drop":[".claude/skills/feature/scripts/x.sh"]}'
grep -q '실행 중인 스킬' .agent-work/run-state.json || fail "S3: 실행 중인 스킬 디렉터리 사유가 없음"
# 하네스 게이트 판정(함수): 게이트·실행 중인 스킬은 거부, 그 밖의 .claude 경로는 허용 / 러너 사본(저장소 밖 스킬)이면 worktree 의 .claude/skills/feature 는 소스로 허용
( source "$LOADER" >/dev/null 2>&1
  for p in .claude/hooks/pre.sh .claude/settings.json .claude/settings.local.json .claude/agents/feature-worker.md .claude/ALLOW_DELETE .codex/hooks.json .git/config .agent-work/x .claude/skills/feature/SKILL.md; do
    _doc_gap_ext_harness_path "$p" || { echo "게이트로 판정되지 않음: $p"; exit 1; }
  done
  for p in .claude/skills/other/SKILL.md .claude/commands/x.md .claude/hooksx/a src/u01.txt; do
    ! _doc_gap_ext_harness_path "$p" || { echo "게이트로 오판: $p"; exit 1; }
  done
  FEATURE_SKILL_DIR=/nonexistent-runner-copy/.claude/skills/feature FEATURE_ORIGIN_ROOT="$PROJECT_ROOT"
  ! _doc_gap_ext_harness_path .claude/skills/feature/scripts/x.sh || { echo "러너 사본인데 worktree 의 스킬 소스를 게이트로 판정"; exit 1; }
  _doc_gap_ext_harness_path .claude/hooks/pre.sh || { echo "러너 사본에서도 hooks 는 게이트여야 함"; exit 1; } ) > "$TMP/harness.out" 2>&1 \
  || fail "S3: 하네스 게이트 판정 불일치 — $(cat "$TMP/harness.out")"
bad_case already-in-scope req_bound '{"02-drop":["src/u02.txt"]}'
bad_case gitignored req_bound '{"02-drop":["ignored/x.txt"]}'
bad_case directory req_bound '{"02-drop":["cfg"]}'
bad_case dotdot req_bound '{"02-drop":["../x.txt"]}'
bad_case glob req_bound '{"02-drop":["src/*.txt"]}'
bad_case unknown-unit req_bound '{"02-drop":["cfg/build.conf"],"99-none":["cfg/build.conf"]}'
bad_case fingerprint req_bound '{"02-drop":["cfg/build.conf"]}' "" deadbeef
bad_case gap-tag req_bound '{"02-drop":["cfg/build.conf"]}' "worker-gap=02-drop#9"
bad_case tab-path req_bound '{"02-drop":["cfg/a\tb.conf"]}'
grep -q '제어 문자' .agent-work/run-state.json || fail "S3: 탭이 든 경로의 제어 문자 사유가 없음"
bad_case ctrl-path req_bound '{"02-drop":["cfg/a\u0001b.conf"]}'
roots_req() { write_request '{"02-drop":["cfg/build.conf"]}'; jq '.new_file_roots = ["cfg/"]' .agent-work/doc-gap-scope-extension.json > "$TMP/r.json" && mv "$TMP/r.json" .agent-work/doc-gap-scope-extension.json; }
bad_case roots-field roots_req
grep -q '알 수 없는 필드' .agent-work/run-state.json || fail "S3: new_file_roots 필드 사유가 없음"
# 검사 정책 입력 판정(러너 함수): 명령 토큰 파일·UNIT_CHECK_POLICY_PATHS 선언(그 아래 포함)은 정책, 그 밖은 아니다
( source "$LOADER" >/dev/null 2>&1; TEST_CMD="./tools/check.sh --all"; LINT_CMD="echo x"; FAST_CHECK_CMD="tools/fast.sh --files"; UNIT_CHECK_CMD=""; RISK_VERIFY_CMD=""; UNIT_CHECK_POLICY_PATHS="rules/ cfg/lint.yml"
  _doc_gap_ext_policy_path tools/check.sh && _doc_gap_ext_policy_path tools/fast.sh && _doc_gap_ext_policy_path rules/a.yml && _doc_gap_ext_policy_path cfg/lint.yml \
  && ! _doc_gap_ext_policy_path cfg/build.conf && ! _doc_gap_ext_policy_path rulesx/a.yml ) || fail "S3: 검사 정책 입력 판정 불일치"
pass "S3: 허용 범위 밖 요청 17종(제어 문자 경로 포함) → DOC_GAP_SCOPE_EXTENSION_INVALID(모델 0, manifest·체크포인트·요청 불변), 검사 정책 입력·하네스 게이트 판정(그 밖의 .claude·러너 사본 소스는 허용)"

# ===== S4: 중복·중단 =====
to_waiting_02 S4; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
REQ_SHA="$(sha .agent-work/doc-gap-scope-extension.json)"
# S4a: journal 만 기록된 채 중단 → 재실행이 네 파일을 이어 적용
lib _doc_gap_ext_validate .agent-work/doc-gap-scope-extension.json && lib _doc_gap_ext_journal "$REQ_SHA" || fail "S4a: journal 기록 실패"
[ "$(gap .scope_extension.state)" = APPLYING ] && [ "$(manifests_sha)" = "$BASE_M" ] || fail "S4a: journal 이 manifest 를 바꿈"
# S4b 를 함께: 네 파일 중 둘(원본 scope·units lock)만 적용된 상태로 만든다
lib _doc_gap_ext_transform .agent-work/feature-scope.json '{"02-drop":["cfg/build.conf"]}' > "$TMP/s.json" && mv "$TMP/s.json" .agent-work/feature-scope.json
lib _doc_gap_ext_transform .agent-work/implementation-units.lock.json '{"02-drop":["cfg/build.conf"]}' > "$TMP/u.json" && mv "$TMP/u.json" .agent-work/implementation-units.lock.json
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "S4ab: 중단된 적용 이어 받기 뒤 DONE 기대, 실제 rc $rc/$(reason)"; }
no_reconsensus S4ab
for f in feature-scope.json feature-scope.lock.json; do jq -e '[.files[] | select(. == "cfg/build.conf")] | length == 1' ".agent-work/$f" >/dev/null || fail "S4ab: $f 에 중복 적용"; done
for f in implementation-units.json implementation-units.lock.json; do jq -e '[.units[1].scope.files[] | select(. == "cfg/build.conf")] | length == 1' ".agent-work/$f" >/dev/null || fail "S4ab: $f 에 중복 적용"; done
[ "$(gap .scope_extension.state)" = APPLIED ] && [ ! -f .agent-work/doc-gap-scope-extension.json ] || fail "S4ab: APPLIED·소비가 아님"
pass "S4ab: journal 만 남은 중단·네 파일 중 둘만 바뀐 중단 → 나머지만 적용(중복 없음), 이어서 DONE"
# S4c: 적용 도중 제3의 내용 → INVALID
to_waiting_02 S4c; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
lib _doc_gap_ext_validate .agent-work/doc-gap-scope-extension.json && lib _doc_gap_ext_journal "$(sha .agent-work/doc-gap-scope-extension.json)" || fail "S4c: journal 실패"
jq '.files += ["cfg/other.conf"]' .agent-work/feature-scope.json > "$TMP/s.json" && mv "$TMP/s.json" .agent-work/feature-scope.json
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .scope_extension.state)" = APPLYING ] || fail "S4c: 제3의 내용 → INVALID(모델 0, APPLYING 유지) 기대, 실제 rc $rc/$(reason)"
pass "S4c: 적용 도중 manifest 가 적용 전·후 어느 쪽도 아닌 내용 → 이어 쓰지 않고 INVALID"
# S4d: APPLIED 뒤 요청이 남은 채 중단 → 소비만, 재적용 없음 / S4e: 다른 요청 → INVALID / S4f: 답 줄 변경 → INVALID
to_waiting_02 S4d; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
lib _doc_gap_ext_validate .agent-work/doc-gap-scope-extension.json && lib _doc_gap_ext_journal "$(sha .agent-work/doc-gap-scope-extension.json)" && lib _doc_gap_ext_roll_forward || fail "S4d: 적용 실패"
APPLIED_M="$(manifests_sha)"
[ "$(gap .scope_extension.state)" = APPLIED ] && [ -f .agent-work/doc-gap-scope-extension.json ] || fail "S4d: 전제 실패"
cp .agent-work/doc-gap-scope-extension.json "$TMP/req-applied.json"
write_request '{"02-drop":["cfg/build.conf","src/u03.txt"]}'
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(manifests_sha)" = "$APPLIED_M" ] || fail "S4e: APPLIED 뒤 다른 요청 → INVALID 기대, 실제 rc $rc/$(reason)"
cp "$TMP/req-applied.json" .agent-work/doc-gap-scope-extension.json
printf -- '- [USER-QUESTION][scope=impl][worker-gap=02-drop#1] 설정 위치 02 → 코드 안\n' >> .agent-work/decisions.md
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && grep -q '답 줄' .agent-work/run-state.json || fail "S4f: 승인 뒤 답 변경 → INVALID 기대, 실제 rc $rc/$(reason)"
head -n -1 .agent-work/decisions.md > "$TMP/d.md" 2>/dev/null || sed '$d' .agent-work/decisions.md > "$TMP/d.md"; mv "$TMP/d.md" .agent-work/decisions.md
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(manifests_sha)" = "$APPLIED_M" ] && [ ! -f .agent-work/doc-gap-scope-extension.json ] \
  || { tail -20 "$TMP/run.log"; fail "S4d: APPLIED + 남은 같은 요청 → 소비만 하고 DONE 기대(재적용 없음), 실제 rc $rc/$(reason)"; }
pass "S4def: APPLIED 뒤 다른 요청·답 줄 변경 → INVALID, 같은 요청이 남은 중단 → 재적용 없이 소비하고 DONE"

# ===== S5: 추가 파일의 외부 변경 =====
reset_tree; touch "$MOCK_STATE/undecided-02" "$MOCK_STATE/foreign-on-test-01"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] || { tail -20 "$TMP/run.log"; fail "S5: 전제(unit 02 gap) 실패 — rc $rc/$(reason)"; }
[ "$(tail -1 cfg/build.conf)" = foreign ] || fail "S5: 전제(기준선 뒤 외부 변경) 실패"
answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
BASE_M="$(manifests_sha)"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE ] && [ ! -s "$MOCK_LOG" ] && [ "$(manifests_sha)" = "$BASE_M" ] && [ "$(gap '.scope_extension // "none"')" = none ] \
  || { tail -15 "$TMP/run.log"; fail "S5: 외부 변경 → FOREIGN_CHANGE(모델 0, 미적용) 기대, 실제 rc $rc/$(reason)"; }
grep -q 'cfg/build.conf' .agent-work/run-state.json || fail "S5: 사유에 파일이 없음"
pass "S5: 범위에 더할 파일에 워커 기준선 뒤 외부 변경 → DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE(모델 0, manifest 불변)"

# ===== S7: 리뷰 DOC_GAP 체크포인트·이미 수리된 체크포인트 위의 요청 =====
reset_tree; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] || fail "S7: 전제(리뷰 DOC_GAP) 실패 — rc $rc/$(reason)"
printf -- '- [USER-QUESTION][scope=impl][review-issue=R-01] q → a\n' >> .agent-work/decisions.md
printf '\n## 결정 R-01 (REQUIRED)\na 를 쓴다. [review-issue=R-01]\n' >> .agent-work/approach.md
write_request '{"01-intake":["cfg/build.conf"]}'
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && grep -q 'unit 워커 gap' .agent-work/run-state.json || fail "S7: 리뷰 gap 위 요청 → INVALID 기대, 실제 rc $rc/$(reason)"
to_waiting_02 S7b; answer 02
( source "$LOADER" >/dev/null 2>&1; doc_gap_accept ) || fail "S7b: 수리 실패"
write_request '{"02-drop":["cfg/build.conf"]}'
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] || fail "S7b: 수리된(WORKER_PENDING) 체크포인트 위 요청 → INVALID 기대, 실제 rc $rc/$(reason)"
pass "S7: 리뷰 DOC_GAP·이미 수리된 체크포인트 위의 범위 확장 요청 → INVALID(모델 0)"

# ===== S8: 해결 범위 밖 변경(decisions.md 기존 줄 수정)이 있으면 manifest 를 고치기 전에 멈춘다 =====
reset_tree
printf -- '- [USER-QUESTION][scope=impl] 기존 결정 → X\n' > .agent-work/decisions.md; fake_pass impl   # gap 기록 전부터 있던 줄(픽스처)
touch "$MOCK_STATE/undecided-02"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] && [ "$(gap .decisions_lines)" = 1 ] || { tail -15 "$TMP/run.log"; fail "S8: 전제(기존 결정 1줄 위의 unit 02 gap) 실패 — rc $rc/$(reason)"; }
answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
sed -i.bak '1s/→ X/→ Y/' .agent-work/decisions.md && rm -f .agent-work/decisions.md.bak
BASE_M="$(manifests_sha)"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(manifests_sha)" = "$BASE_M" ] && [ "$(gap '.scope_extension // "none"')" = none ] \
  && grep -q '기존 줄' .agent-work/run-state.json || { tail -15 "$TMP/run.log"; fail "S8: 기존 결정 줄 수정 + 요청 → manifest 불변·미기록 INVALID 기대, 실제 rc $rc/$(reason)"; }
pass "S8: decisions.md 기존 줄이 바뀐 상태의 범위 확장 요청 → manifest·lock 을 고치기 전에 INVALID(모델 0, scope_extension 미기록)"

# ===== S9: 외부 리뷰 반영 — 승인 결속·복구 검증 =====
# S9a: journal(APPLYING) 뒤 중단 중 implementation.md 에 gap 과 무관한 계약을 더하면 이어 적용하지 않는다(새 승인 지문 발급 금지)
to_waiting_02 S9a; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
lib _doc_gap_ext_validate .agent-work/doc-gap-scope-extension.json && lib _doc_gap_ext_journal "$(sha .agent-work/doc-gap-scope-extension.json)" || fail "S9a: journal 실패"
BASE_M="$(manifests_sha)"; cp .agent-work/implementation.md "$TMP/impl.md.s9a"
printf '\n## 04\nunit 04 contract (gap 과 무관하게 중단 중 추가)\n' >> .agent-work/implementation.md
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .scope_extension.state)" = APPLYING ] && [ "$(manifests_sha)" = "$BASE_M" ] \
  && grep -q 'implementation.md' .agent-work/run-state.json || { tail -15 "$TMP/run.log"; fail "S9a: APPLYING 중 implementation.md 변경 → INVALID(모델 0, APPLYING 유지, manifest 불변) 기대, 실제 rc $rc/$(reason) state $(gap .scope_extension.state)"; }
cp "$TMP/impl.md.s9a" .agent-work/implementation.md
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(gap .scope_extension.state)" = APPLIED ] || { tail -20 "$TMP/run.log"; fail "S9a: implementation.md 를 journal 때 내용으로 되돌린 뒤 이어 적용 → DONE 기대, 실제 rc $rc/$(reason)"; }
pass "S9a: APPLYING 중 implementation.md 변경 → 이어 적용·승인 지문 발급 없이 INVALID, 되돌리면 기록된 지문으로 이어 적용"
# S9a2: 예상 승인 지문이 빠진(온전하지 않은) APPLYING 기록에는 지금 상태로 지문을 새로 만들지 않는다
to_waiting_02 S9a2; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
lib _doc_gap_ext_validate .agent-work/doc-gap-scope-extension.json && lib _doc_gap_ext_journal "$(sha .agent-work/doc-gap-scope-extension.json)" || fail "S9a2: journal 실패"
jq '.scope_extension.approved_frozen_hash = ""' .agent-work/doc-gap-resume.json > "$TMP/dgr.json" && mv "$TMP/dgr.json" .agent-work/doc-gap-resume.json
BASE_M="$(manifests_sha)"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .scope_extension.state)" = APPLYING ] && [ "$(manifests_sha)" = "$BASE_M" ] \
  && [ -z "$(gap .scope_extension.approved_frozen_hash)" ] && grep -q '예상 승인 지문' .agent-work/run-state.json \
  || { tail -15 "$TMP/run.log"; fail "S9a2: 예상 승인 지문 없는 APPLYING → INVALID(모델 0, 지문 미발급, manifest 불변) 기대, 실제 rc $rc/$(reason) state $(gap .scope_extension.state)"; }
pass "S9a2: 예상 승인 지문이 빠진 APPLYING 기록 → 지문을 새로 만들지 않고 INVALID(manifest 불변)"

# S9b: 범위 확장의 근거가 되는 답 줄 — 질문 불일치·플레이스홀더·파일 목록 없음·목록 불일치는 사용자 결정이 아니다
to_waiting_02 S9b
printf '\n## 결정 02 (REQUIRED)\n설정은 범위 밖 설정 파일에 둔다.\n' >> .agent-work/approach.md
write_request '{"02-drop":["cfg/build.conf"]}'
BASE_M="$(manifests_sha)"
s9_bad() { # label 사유-문구
  local rc; rc="$(run_runner)"
  [ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] || { tail -15 "$TMP/run.log"; fail "S9b($1): INVALID 기대, 실제 rc $rc/$(reason) calls $(seq_calls)"; }
  [ "$(manifests_sha)" = "$BASE_M" ] && [ "$(gap '.scope_extension // "none"')" = none ] && [ "$(gap .next_step)" = WAITING_USER ] && [ -f .agent-work/doc-gap-scope-extension.json ] \
    || fail "S9b($1): manifest·체크포인트·요청이 바뀜"
  grep -qF -- "$2" .agent-work/run-state.json || fail "S9b($1): 사유에 '$2' 가 없음: $(jq -r .detail .agent-work/run-state.json)"
}
bind 02 '{"02-drop":["cfg/build.conf"]}' '범위 밖 설정 파일' 'unrelated question'; s9_bad question '질문 문구'
bind 02 '{"02-drop":["cfg/build.conf"]}' '<선택한 option>'; s9_bad placeholder '플레이스홀더'
printf -- '- [USER-QUESTION][scope=impl][worker-gap=02-drop#1] 설정 위치 02 → 범위 밖 설정 파일\n' >> .agent-work/decisions.md; s9_bad no-list '[scope-ext='
bind 02 '{"02-drop":["cfg/other.conf"]}'; s9_bad other-path '목록'
bind 02 '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'; s9_bad extra-unit '목록'
printf -- '- [USER-QUESTION][scope=impl][worker-gap=02-drop#1] 설정 위치 02 → 범위 밖 설정 파일 [scope-ext=02-drop:cfg/build.conf] [scope-ext=02-drop:cfg/build.conf]\n' >> .agent-work/decisions.md; s9_bad two-lists '[scope-ext='
bind 02 '{"02-drop":["cfg/build.conf"]}'
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(gap .scope_extension.state)" = APPLIED ] || { tail -20 "$TMP/run.log"; fail "S9b: 마지막 답 줄이 질문·목록과 맞으면 적용 → DONE 기대, 실제 rc $rc/$(reason)"; }
pass "S9b: 질문 불일치·플레이스홀더·목록 없음·목록 불일치(다른 경로·다른 unit)·목록 둘 → INVALID(모델 0, 미기록), 마지막 답 줄이 맞으면 적용"

# S9c: journal(APPLYING) 뒤 답 줄의 승인 목록을 바꾸면 이어 적용하지 않는다
to_waiting_02 S9c; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
lib _doc_gap_ext_validate .agent-work/doc-gap-scope-extension.json && lib _doc_gap_ext_journal "$(sha .agent-work/doc-gap-scope-extension.json)" || fail "S9c: journal 실패"
BASE_M="$(manifests_sha)"
bind 02 '{"02-drop":["cfg/build.conf","src/u03.txt"]}'
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(manifests_sha)" = "$BASE_M" ] && grep -q '답 줄' .agent-work/run-state.json \
  || { tail -15 "$TMP/run.log"; fail "S9c: APPLYING 뒤 승인 목록 변경 → INVALID(manifest 불변) 기대, 실제 rc $rc/$(reason)"; }
pass "S9c: journal 뒤 답 줄의 승인 파일 목록이 바뀌면 이어 적용하지 않음(INVALID, manifest 불변)"

# S9d: 검사 명령의 따옴표·경로 표기와 무관하게 검사 정책 파일은 확장 대상이 아니다
( source "$LOADER" >/dev/null 2>&1; LINT_CMD=""; FAST_CHECK_CMD=""; UNIT_CHECK_CMD=""; RISK_VERIFY_CMD=""; UNIT_CHECK_POLICY_PATHS=""
  root_p="$(cd "$PROJECT_ROOT" && pwd -P)"
  for cmd in 'bash "tools/check.sh"' "bash 'tools/check.sh' --all" 'bash "./tools/check.sh"' 'tools/check.sh;echo x' 'run --config=tools/check.sh' 'x && tools/check.sh' \
             "bash \"$PROJECT_ROOT/tools/check.sh\"" "bash $root_p/tools/check.sh" 'bash "$ROOT/tools/check.sh"' 'bash "${ROOT}/tools/check.sh"' 'bash "$(git rev-parse --show-toplevel)/tools/check.sh"' \
             'bash tools//check.sh' 'bash tools/./check.sh' 'bash tools/x/../check.sh' 'bash tools/check\.sh' '(tools/check.sh)' 'sh <tools/check.sh' '`tools/check.sh`'; do
    TEST_CMD="$cmd"; _doc_gap_ext_policy_path tools/check.sh || { echo "정책으로 판정되지 않음: $cmd"; exit 1; }
  done
  for cmd in 'bash src/tools/check.sh' 'bash tools/check.sh.bak' 'bash tools/check.shx' 'bash /elsewhere/tools/check.sh' 'echo tools-check.sh'; do
    TEST_CMD="$cmd"; ! _doc_gap_ext_policy_path tools/check.sh || { echo "정책으로 오판: $cmd"; exit 1; }
  done ) > "$TMP/policy.out" 2>&1 || fail "S9d: 검사 정책 입력 판정 불일치 — $(cat "$TMP/policy.out")"
to_waiting_02 S9d; answer_ext 02 '{"02-drop":["tools/check.sh"]}'; write_request '{"02-drop":["tools/check.sh"]}'
cp "$CFG" "$TMP/cfg.saved"
awk -v line="TEST_CMD='bash \"tools/check.sh\" --all'" '/^TEST_CMD=/ { print line; next } { print }' "$TMP/cfg.saved" > "$CFG"
BASE_M="$(manifests_sha)"
rc="$(run_runner)"; cp "$TMP/cfg.saved" "$CFG"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(manifests_sha)" = "$BASE_M" ] && grep -q '검사 정책 입력' .agent-work/run-state.json \
  || { tail -15 "$TMP/run.log"; fail "S9d: TEST_CMD='bash \"tools/check.sh\"' 의 스크립트 확장 → INVALID(검사 정책 입력) 기대, 실제 rc $rc/$(reason)"; }
pass "S9d: 따옴표·./·저장소 절대경로·\$변수/·\$(…)/·중복 슬래시·..·역슬래시 표기의 검사 스크립트도 정책 입력 — 확장 거부, 접미·다른 디렉터리는 오판 없음"

# S9e: 내용은 같고 실행 권한만 바뀐 외부 변경도 외부 변경이다
reset_tree; touch "$MOCK_STATE/undecided-02" "$MOCK_STATE/chmod-on-test-01"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] && [ -x cfg/build.conf ] || { tail -20 "$TMP/run.log"; fail "S9e: 전제(기준선 뒤 chmod + unit 02 gap) 실패 — rc $rc/$(reason)"; }
answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
BASE_M="$(manifests_sha)"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE ] && [ ! -s "$MOCK_LOG" ] && [ "$(manifests_sha)" = "$BASE_M" ] && [ "$(gap '.scope_extension // "none"')" = none ] \
  && grep -q '100755' .agent-work/run-state.json || { tail -15 "$TMP/run.log"; fail "S9e: chmod 만 바뀐 파일 → FOREIGN_CHANGE(모델 0, 미적용, 사유에 mode) 기대, 실제 rc $rc/$(reason)"; }
pass "S9e: 내용이 같고 mode 만 바뀐 범위 밖 파일 → DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE(tree entry 의 mode·type·blob 비교)"

# S9f: 어느 unit 의 targeted_test 가 실행하는 스크립트도 검사 정책 입력이다 — 다른 unit 의 범위로도 가져오지 않는다
( source "$LOADER" >/dev/null 2>&1; TEST_CMD=""; LINT_CMD=""; FAST_CHECK_CMD=""; UNIT_CHECK_CMD=""; RISK_VERIFY_CMD=""; UNIT_CHECK_POLICY_PATHS=""
  _doc_gap_ext_policy_path tools/unit-check.sh && ! _doc_gap_ext_policy_path tools/other.sh ) || fail "S9f: targeted_test 가 실행하는 스크립트가 검사 정책 입력으로 판정되지 않음(또는 무관한 경로를 오판)"
to_waiting_02 S9f; answer_ext 02 '{"02-drop":["tools/unit-check.sh"]}'; write_request '{"02-drop":["tools/unit-check.sh"]}'
BASE_M="$(manifests_sha)"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(manifests_sha)" = "$BASE_M" ] && [ "$(gap '.scope_extension // "none"')" = none ] \
  && grep -q '검사 정책 입력' .agent-work/run-state.json || { tail -15 "$TMP/run.log"; fail "S9f: unit 03 targeted_test 의 스크립트를 unit 02 범위로 확장 → INVALID(검사 정책 입력) 기대, 실제 rc $rc/$(reason)"; }
pass "S9f: unit targeted_test 가 실행하는 스크립트는 검사 정책 입력 — 어느 unit 의 범위로도 확장 거부(모델 0, manifest 불변)"

# S9g: 기록(APPLYING)·적용(APPLIED) 뒤 보호 정책이 바뀌면(UNIT_CHECK_POLICY_PATHS 에 그 파일을 선언) 이어 적용·요청 소비·수리를 하지 않는다
cp "$CFG" "$TMP/cfg.orig"
cfg_policy() { awk -v line="UNIT_CHECK_POLICY_PATHS=\"$1\"" '/^UNIT_CHECK_POLICY_PATHS=/ { print line; next } { print }' "$TMP/cfg.orig" > "$CFG"; }
to_waiting_02 S9g; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
lib _doc_gap_ext_validate .agent-work/doc-gap-scope-extension.json && lib _doc_gap_ext_journal "$(sha .agent-work/doc-gap-scope-extension.json)" || fail "S9g: journal 실패"
BASE_M="$(manifests_sha)"; cfg_policy cfg/build.conf
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .scope_extension.state)" = APPLYING ] && [ "$(manifests_sha)" = "$BASE_M" ] \
  && grep -q '보호 판정' .agent-work/run-state.json || { tail -15 "$TMP/run.log"; cp "$TMP/cfg.orig" "$CFG"; fail "S9g: APPLYING 뒤 정책 선언 → INVALID(모델 0, APPLYING 유지, manifest 불변) 기대, 실제 rc $rc/$(reason) state $(gap .scope_extension.state)"; }
cp "$TMP/cfg.orig" "$CFG"
lib _doc_gap_ext_roll_forward || fail "S9g: 적용 실패"
APPLIED_M="$(manifests_sha)"; [ "$(gap .scope_extension.state)" = APPLIED ] && [ -f .agent-work/doc-gap-scope-extension.json ] || fail "S9g: 전제(APPLIED + 요청 남음) 실패"
cfg_policy cfg/build.conf
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .next_step)" = WAITING_USER ] && [ "$(manifests_sha)" = "$APPLIED_M" ] \
  && [ -f .agent-work/doc-gap-scope-extension.json ] || { tail -15 "$TMP/run.log"; cp "$TMP/cfg.orig" "$CFG"; fail "S9g: APPLIED 뒤 정책 선언 → 요청 소비·수리 없이 INVALID 기대, 실제 rc $rc/$(reason) step $(gap .next_step)"; }
cp "$TMP/cfg.orig" "$CFG"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ ! -f .agent-work/doc-gap-scope-extension.json ] || { tail -20 "$TMP/run.log"; fail "S9g: 설정을 되돌린 뒤 이어 받기 → DONE 기대, 실제 rc $rc/$(reason)"; }
pass "S9g: 기록·적용 뒤 추가 경로가 검사 정책 입력이 되면 이어 적용·요청 소비·수리 없이 INVALID, 설정을 되돌리면 이어서 DONE"

# S9h: 기록(APPLYING)·적용(APPLIED) 뒤 추가 경로가 gitignore 되면(.git/info/exclude) 이어 적용·요청 소비·수리를 하지 않는다 — 워커가 만든 파일이 리뷰·finalize 에서 빠진다
EXCL="$(git rev-parse --git-path info/exclude)"; mkdir -p "$(dirname "$EXCL")"; touch "$EXCL"; cp "$EXCL" "$TMP/exclude.orig"
to_waiting_02 S9h; answer_ext 02 '{"02-drop":["cfg/generated.conf"]}'; write_request '{"02-drop":["cfg/generated.conf"]}'
lib _doc_gap_ext_validate .agent-work/doc-gap-scope-extension.json && lib _doc_gap_ext_journal "$(sha .agent-work/doc-gap-scope-extension.json)" || fail "S9h: journal 실패"
BASE_M="$(manifests_sha)"; printf 'cfg/generated.conf\n' >> "$EXCL"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .scope_extension.state)" = APPLYING ] && [ "$(manifests_sha)" = "$BASE_M" ] \
  && grep -q 'gitignore' .agent-work/run-state.json || { tail -15 "$TMP/run.log"; cp "$TMP/exclude.orig" "$EXCL"; fail "S9h: APPLYING 뒤 gitignore → INVALID(모델 0, APPLYING 유지, manifest 불변) 기대, 실제 rc $rc/$(reason) state $(gap .scope_extension.state)"; }
cp "$TMP/exclude.orig" "$EXCL"
lib _doc_gap_ext_roll_forward || fail "S9h: 적용 실패"
APPLIED_M="$(manifests_sha)"; printf 'cfg/generated.conf\n' >> "$EXCL"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .next_step)" = WAITING_USER ] && [ "$(manifests_sha)" = "$APPLIED_M" ] \
  && [ -f .agent-work/doc-gap-scope-extension.json ] || { tail -15 "$TMP/run.log"; cp "$TMP/exclude.orig" "$EXCL"; fail "S9h: APPLIED 뒤 gitignore → 요청 소비·수리 없이 INVALID 기대, 실제 rc $rc/$(reason) step $(gap .next_step)"; }
cp "$TMP/exclude.orig" "$EXCL"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -20 "$TMP/run.log"; fail "S9h: exclude 를 되돌린 뒤 이어 받기 → DONE 기대, 실제 rc $rc/$(reason)"; }
pass "S9h: 기록·적용 뒤 추가 경로가 gitignore 되면 이어 적용·요청 소비·수리 없이 INVALID, 되돌리면 이어서 DONE"

# S9i: git 경로 검사(check-ignore)가 실패하면(심볼릭 링크 아래 경로 — exit 128) 무시되지 않은 경로로 넘기지 않고 멈춘다
reset_tree; ln -s cfg lnk; touch "$MOCK_STATE/undecided-02"   # 링크는 워커 기준선 전에 만든다(gap 뒤 변경으로 잡히지 않게)
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] || { tail -15 "$TMP/run.log"; rm -f lnk; fail "S9i: 전제(unit 02 gap) 실패 — rc $rc/$(reason)"; }
( source "$LOADER" >/dev/null 2>&1; ! _doc_gap_ext_protected_why lnk/build.conf >/dev/null 2>&1 ) || { rm -f lnk; fail "S9i: 심볼릭 링크 아래 경로의 check-ignore 실패가 판정 실패로 돌아오지 않음"; }
answer_ext 02 '{"02-drop":["lnk/build.conf"]}'; write_request '{"02-drop":["lnk/build.conf"]}'
BASE_M="$(manifests_sha)"
rc="$(run_runner)"
[ "$rc" -eq 1 ] && [ "$(status)" = ENV_ERROR ] && [ ! -s "$MOCK_LOG" ] && [ "$(manifests_sha)" = "$BASE_M" ] && [ "$(gap '.scope_extension // "none"')" = none ] \
  && grep -q 'check-ignore' .agent-work/run-state.json || { tail -15 "$TMP/run.log"; rm -f lnk; fail "S9i: check-ignore 실패 → ENV_ERROR(모델 0, 미적용) 기대, 실제 rc $rc/$(status)/$(reason)"; }
rm -f lnk
pass "S9i: check-ignore 가 0/1 이 아닌 종료(심볼릭 링크 아래 경로)면 판정 실패로 멈춤(ENV_ERROR, 모델 0, manifest·체크포인트 불변)"

# ===== P2: [units=…] 영향 범위 태그 =====
# P2a: 태그 없는 새 전역 결정 → 완료 unit 01 영향 확정 요구(종전)
to_waiting_02 P2a; answer 02
printf -- '- [USER-QUESTION][scope=impl] 공통 로그 형식 → JSON\n' >> .agent-work/decisions.md
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CONTRACT_IMPACT_REQUIRED ] && [ ! -s "$MOCK_LOG" ] || { tail -15 "$TMP/run.log"; fail "P2a: 전역 결정 → UNIT_CONTRACT_IMPACT_REQUIRED 기대, 실제 rc $rc/$(reason)"; }
jq -e '[.units[].id] == ["01-intake"]' .agent-work/unit-contract-impact.request.json >/dev/null || fail "P2a: 확정 대상이 unit 01 이 아님"
pass "P2a: 태그 없는 새 결정은 종전대로 전역 입력 — 완료 unit 01 의 영향 확정 요구"
# P2b: 같은 결정에 [units=02-drop] → 요구 없음, unit 02 local 계약에만
to_waiting_02 P2b; answer 02
printf -- '- [USER-QUESTION][scope=impl][units=02-drop] 공통 로그 형식 → JSON\n' >> .agent-work/decisions.md
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -15 "$TMP/run.log"; fail "P2b: [units=02-drop] → DONE 기대, 실제 rc $rc/$(reason)"; }
[ "$(seq_calls)" = "worker 02-drop|test-02|worker 03-tail|test-03|reviewer APPROVE|full-test|full-lint" ] || fail "P2b: 호출 순서 불일치: $(seq_calls)"
grep -qF '[units=02-drop]' .agent-work/units/02-drop/contract/baseline/contract.txt && ! grep -qF '[units=02-drop]' .agent-work/units/01-intake/contract/baseline/global.txt \
  && ! grep -qF '[units=02-drop]' .agent-work/units/03-tail/contract/baseline/contract.txt || fail "P2b: [units=02-drop] 결속이 unit 02 local 계약에만 있지 않음"
pass "P2b: [units=02-drop] 결정은 unit 02 계약에만 들어가 완료 unit 01 에 영향 확정을 요구하지 않음"
# P2c: 무효 태그 → DECISION_UNITS_INVALID(모델 0)
for bad in '[scope=impl][units=99-none]' '[scope=design][units=02-drop]' '[scope=impl][worker-gap=02-drop#1][units=02-drop]' '[scope=impl][units=global,02-drop]' '[scope=impl][units=02-drop,02-drop]' '[scope=impl][units=]'; do
  to_waiting_02 P2c; answer 02
  printf -- '- [USER-QUESTION]%s 무효 태그 → x\n' "$bad" >> .agent-work/decisions.md
  rc="$(run_runner)"
  [ "$rc" -eq 2 ] && [ "$(reason)" = DECISION_UNITS_INVALID ] && [ ! -s "$MOCK_LOG" ] || { tail -10 "$TMP/run.log"; fail "P2c($bad): DECISION_UNITS_INVALID(모델 0) 기대, 실제 rc $rc/$(reason)"; }
done
pass "P2c: 무효 [units=…] 태그 6종(없는 unit·design scope·worker-gap 과 혼용·global 혼용·중복·빈 값) → DECISION_UNITS_INVALID(모델 0)"
# P2d: 태그가 없으면 unit 계약 렌더링은 종전 파이프라인 그대로(바이트 동일) — 설치 시 진행 중 피처의 unit 계약 지문 불변
reset_tree
cat > .agent-work/decisions.md <<'EOF'
- [USER-QUESTION][scope=design] 화면 → A
- [USER-QUESTION][scope=impl] 공통 → B
- [USER-QUESTION][scope=impl][worker-gap=01-intake#1] 질문 → C
- [USER-QUESTION][scope=impl][review-issue=R-01] 질문 → D
- [USER-QUESTION][scope=impl][escalation=R1-001] 기각 → E
[round 1] ACCEPT 기록 줄
EOF
( source "$LOADER" >/dev/null 2>&1; unit_contract_render 01-intake "$TMP/r01" && unit_contract_render 02-drop "$TMP/r02" ) || fail "P2d: 렌더링 실패"
for u in r01 r02; do
  { grep -E '^[[:space:]]*- \[USER-QUESTION\]' .agent-work/decisions.md || true; } | { grep -vE '\[(worker-gap|review-issue)=[^]]*\]' || true; } > "$TMP/expect-global"
  sed -n '/^=== user decisions not bound to a unit (decisions.md) ===$/,$p' "$TMP/$u/global.txt" | tail -n +2 > "$TMP/got-global"
  cmp -s "$TMP/expect-global" "$TMP/got-global" || fail "P2d($u): 태그 없는 전역 결정 블록이 종전 출력과 다름: $(diff "$TMP/expect-global" "$TMP/got-global")"
  grep -q 'decisions.md \[units=' "$TMP/$u/contract.txt" && fail "P2d($u): 태그가 없는데 units 블록이 생김"
done
[ "$(tail -1 "$TMP/r01/contract.txt")" = '- [USER-QUESTION][scope=impl][worker-gap=01-intake#1] 질문 → C' ] || fail "P2d: unit 01 계약의 끝(worker-gap 블록)이 종전과 다름"
pass "P2d: [units=…] 태그가 없으면 unit 계약·전역 입력 렌더링이 종전 파이프라인과 같은 바이트"
# P2e: 에스컬레이션 답 줄 — escalation 태그 바로 뒤의 [units=…] 는 같은 답으로 인정, 그 밖의 태그는 아니다
jq -n '{version:1, target:"impl", issues:[{id:"R1-001", question:"변환 책임 위치"}], decisions_lines:0}' > .agent-work/user-escalation-resume-impl.json
esc_line() { ( source "$LOADER" >/dev/null 2>&1; user_escalation_answer_line impl R1-001 ); }
printf -- '- [USER-QUESTION][scope=impl][escalation=R1-001][units=02-drop] 변환 책임 위치 → 기각\n' > .agent-work/decisions.md
[ -n "$(esc_line)" ] || fail "P2e: [escalation=…][units=…] 답 줄이 인정되지 않음"
printf -- '- [USER-QUESTION][scope=impl][escalation=R1-001] 변환 책임 위치 → 기각\n' > .agent-work/decisions.md
[ -n "$(esc_line)" ] || fail "P2e: 태그 없는 종전 답 줄이 인정되지 않음"
printf -- '- [USER-QUESTION][scope=impl][escalation=R1-001][other=x] 변환 책임 위치 → 기각\n' > .agent-work/decisions.md
[ -z "$(esc_line)" ] || fail "P2e: units 가 아닌 태그가 붙은 줄이 답으로 인정됨"
rm -f .agent-work/user-escalation-resume-impl.json; : > .agent-work/decisions.md
pass "P2e: 에스컬레이션 답 줄의 [units=…] 는 답 인정에 영향 없음(다른 태그는 종전대로 불인정)"

# ===== C: 구현 문서의 근거 인용 경로 검사 =====
reset_tree
mkdir -p src/a src/b && echo s > src/a/same.txt && echo s > src/b/same.txt
cat >> .agent-work/approach.md <<'EOF'

## 결정 C1 (REQUIRED)
근거: src/u01.txt:L1-L1, cfg/build.conf:L1, build.conf:L1, design.md:L1, step:L1, 단계:L2, https://example.com/x/a.txt:L1
근거(문제): src/missing.txt:L3-L9 / same.txt:L1 / nothing.txt:L2 / conventions.md:L1
```
src/in-fence.txt:L1
```
EOF
lib impl_doc_citation_violations > "$TMP/cites.out" || fail "C1: 검사 실행 실패"
got="$(sed -E 's/^approach\.md:[0-9]+: ([^ ]+) — .*/\1/' "$TMP/cites.out" | paste -sd' ' -)"
[ "$got" = "src/missing.txt:L3 same.txt:L1 nothing.txt:L2 conventions.md:L1" ] || fail "C1: 인용 판정 불일치 — 실제: $got / $(cat "$TMP/cites.out")"
grep -q '같은 이름의 파일이 2개' "$TMP/cites.out" || fail "C1: 모호한 이름 사유가 없음"
printf '{"version":1,"files":["src/u01.txt","src/u02.txt","src/u03.txt","src/new.txt","new-root.yml"],"new_file_roots":["gen/"]}\n' > .agent-work/feature-scope.json
cp .agent-work/implementation.md "$TMP/impl.md.saved"
printf 'near: src/new.txt:L1, gen/x/y.txt:L2, new-root.yml:L1\n' >> .agent-work/implementation.md
lib impl_doc_citation_violations | grep -q '^implementation\.md' && fail "C1: feature-scope 가 만드는 경로(files·new_file_roots, 아직 없는 루트 파일 포함)를 위반으로 판정함: $(lib impl_doc_citation_violations | grep '^implementation\.md')"
lib impl_doc_citation_violations | grep -q 'nothing\.txt:L2' || fail "C1: scope 밖의 없는 루트 파일 인용을 통과시킴"
cp "$TMP/impl.md.saved" .agent-work/implementation.md; cp "$TMP/orig-scope.json" .agent-work/feature-scope.json; rm -rf src/a src/b
pass "C1: 인용 경로 판정 — 있는 파일·유일한 이름·합의 문서·scope 가 만드는 경로(아직 없는 루트 파일 포함)는 통과, 없음·모호·없는 conventions 는 위반, 코드 블록·URL·낱말은 제외, 줄 범위는 보지 않음"
# C2: 러너 — 검증자 호출 전 NEED_DOCS(모델 0), 고치면 impl 합의로 진행
reset_tree
printf '\n## 결정 C2 (REQUIRED)\n근거: src/missing.txt:L1\n' >> .agent-work/approach.md
rc="$(run_runner)"
[ "$rc" -eq 3 ] && [ "$(reason)" = IMPL_DOCS_MISSING ] && [ ! -s "$MOCK_LOG" ] && grep -q 'src/missing.txt:L1' .agent-work/run-state.json \
  || { tail -15 "$TMP/run.log"; fail "C2: 잘못된 인용 → NEED_DOCS/IMPL_DOCS_MISSING(검증자 0) 기대, 실제 rc $rc/$(reason) calls $(seq_calls)"; }
sed -i.bak 's|src/missing.txt:L1|src/u01.txt:L1|' .agent-work/approach.md && rm -f .agent-work/approach.md.bak
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(calls validator)" -ge 1 ] || { tail -15 "$TMP/run.log"; fail "C2: 인용을 고친 뒤 impl 합의 → DONE 기대, 실제 rc $rc/$(reason) calls $(seq_calls) detail $(jq -r .detail .agent-work/run-state.json)"; }
pass "C2: 러너가 impl 검증자 호출 전에 잘못된 인용을 NEED_DOCS 로 돌려보내고(모델 0), 고치면 impl 합의부터 진행"

rm -rf "$TMP"
echo "[SMOKE OK] doc-gap scope extension + decision units tag"
