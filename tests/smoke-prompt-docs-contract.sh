#!/usr/bin/env bash
# =============================================================
# 스모크: 프롬프트 철학 가드와 SKILL.md 진입 문서·참조 문서·사용자 문서 계약. LLM CLI 호출 없음
# 파일 경로: tests/smoke-prompt-docs-contract.sh
# 사용법: bash tests/run-smokes.sh smoke-prompt-docs-contract
#   tests/embedded-install.sh 가 만든 프로젝트 사본에서 돈다. 공용 준비: tests/install-smoke-fixture.sh
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install-smoke-fixture.sh"

# 프롬프트 가드는 설치된 프로젝트 사본의 prompts/ 를 본다
embedded_install "$TARGET"

# ---------- 14. 프롬프트 철학 가드 (LLM 호출 없음) ----------
# 합의 문서는 production diff 를 사전에 고정하지 않고 material implementation contract 를 고정한다.
# 옛 철학("과잉 명세 > 과소 명세", "두 워커가 구조적으로 다르면 불완전", "워커는 타이피스트", helper/local/iteration 미정 → DOC_GAP)이
# 프롬프트·문서에 되살아나면 실패한다. exact 문장 grep 이 아니라 그 의미를 담는 핵심 어구 몇 개만 본다.
PROMPTS="$TARGET_SKILL/prompts"
forbid() { # file phrase
  grep -Fq -- "$2" "$1" && fail "프롬프트 철학 회귀: $(basename "$1") 에 '$2' 가 남아 있음"; return 0
}
require() { # file phrase
  grep -Fq -- "$2" "$1" || fail "프롬프트 철학 누락: $(basename "$1") 에 '$2' 가 없음"; return 0
}
for f in "$PROMPTS/designer-revise-impl.md" "$SOURCE_ROOT/.claude/skills/feature/SKILL.md" "$SOURCE_ROOT/README.md" "$SOURCE_ROOT/tests/solution-shape-cases.md"; do
  forbid "$f" "과잉 명세를 택한다"; forbid "$f" "과잉 명세 > 과소 명세"; forbid "$f" "구조적으로 다른 코드를 쓸 수 있다면"; forbid "$f" "타이피스트"
  forbid "$f" "choose over-specification"; forbid "$f" "over-specification > under-specification"; forbid "$f" "could write structurally different code"; forbid "$f" "typist"
done
require "$PROMPTS/designer-revise-impl.md" "material decision"; require "$PROMPTS/designer-revise-impl.md" "local implementation expression"
forbid "$PROMPTS/designer-revise-impl.md" "code blueprint level"; forbid "$PROMPTS/designer-revise-impl.md" "helper presence and signature"
for f in "$PROMPTS/validator-review-impl.md" "$PROMPTS/validator-overlays/guided.md"; do
  forbid "$f" "two workers following the documents"; forbid "$f" "non-trivial diff"; forbid "$f" "documents are a code specification"
done
require "$PROMPTS/validator-review-impl.md" "what changes among product / architecture"; require "$PROMPTS/validator-review-impl.md" "local implementation expression"
for f in "$PROMPTS"/worker-*.md; do
  forbid "$f" "typist"; forbid "$f" "must choose helper placement"; forbid "$f" "must choose collection/aggregation location"; forbid "$f" "variable names and pseudocode as written"
  require "$f" "material"
done
require "$PROMPTS/role-rules/worker-unit.md" "local implementation expression (you decide)"; require "$PROMPTS/worker-implement.md" "local implementation expression (you decide)"
for rp in "$PROMPTS/reviewer.md" "$PROMPTS/role-rules/reviewer.md"; do
  forbid "$rp" "extracting a private helper the documents did not designate or inlining a designated helper"; forbid "$rp" "used a different name or structure"
done
require "$PROMPTS/reviewer.md" "local implementation expression"; require "$PROMPTS/role-rules/reviewer.md" "standalone abstraction"
forbid "$PROMPTS/fixer.md" "do not inline the designated helper"; require "$PROMPTS/fixer.md" "material contract"
echo "[OK] 14. 프롬프트 철학 가드 — material decision / local implementation expression 경계 (과잉 명세·두 워커 diff·타이피스트·helper/local DOC_GAP 의미 부재)"

# ---------- 15. SKILL.md 진입 문서 + 참조 문서 계약 (LLM 호출 없음) ----------
ENTRY="$SRC_SKILL/SKILL.md"; REFS="$SRC_SKILL/references"
# (a) 진입 문서는 압축 뒤에도 남는 크기여야 한다. 토큰 계측기가 없으므로 바이트·문자 수 상한으로 회귀만 막는다(토큰의 정확한 대체값이 아니다).
entry_bytes="$(wc -c < "$ENTRY" | tr -d ' ')"
[ "$entry_bytes" -le 14000 ] || fail "SKILL.md 진입 문서가 다시 커짐: ${entry_bytes} bytes (> 14000) — 상세 절차는 references/ 에 둔다"
# (b) 참조 문서를 @import 로 한꺼번에 펼치지 않는다(필요 시 읽는 파일이어야 한다)
grep -nE '(^|[[:space:]])@[A-Za-z0-9._/-]*references/' "$ENTRY" && fail "SKILL.md 가 references 를 @import 로 펼침"
# (c) 분기별 읽기 지시·누락 시 중단·압축 뒤 재확인이 진입 문서에 있다
for phrase in '행동하기 전에 그 파일을 Read 로 읽고' '파일이 없거나 읽히지 않으면 진행하지 않는다' '압축·재개 뒤 복구' '피처 worktree 의' '[SKILL REFERENCE]' \
              'DESIGN_MISSING' 'IMPL_DOCS_MISSING' 'ASK_USER' 'DEADLOCK' 'MAX_ROUNDS' 'UNDECIDED' 'REVIEW_DOC_GAP' 'UNIT' 'DONE' '--finalize' 'USER_RESOLVED' 'ENV_ERROR' \
              '--contract-draft' 'contract-draft.toon' 'decisions.jsonl' 'contract-state.json' 'Concise English' 'request.amendments' \
              'CONTRACT_DRAFT_INVALID' 'CONTRACT_INVALID' 'DECISION_JOURNAL_INVALID' 'CONTRACT_TAMPERED' 'DECISION_JOURNAL_TAMPERED' 'REQUEST_SOURCE_CHANGED' \
              'LEGACY_FEATURE_CONTRACT' 'DESIGNER_CANDIDATE_REJECTED' 'UNIT_TEST_COMMAND_INVALID' 'RUNTIME_ARTIFACT_INVALID' \
              '[CONTRACT PLAN]' '--record-decision' 'DECISION_INPUT_INVALID' 'CONTRACT_PREFLIGHT_ERROR' 'CHANGE_DELETE_DENIED' \
              'feature-skill entry' '.claude/feature/' 'PROJECT_PATH_INVALID' 'RUNTIME_*' 'MIGRATION_*'; do
  grep -Fq -- "$phrase" "$ENTRY" || fail "SKILL.md 진입 문서에 필수 항목 누락: '$phrase'"
done
# (d) 러너가 내는 모든 NEED_USER/NEED_DOCS reason 이 참조 문서에 설명돼 있다(요약 편집으로 종료 사유가 문서에서 사라지지 않게)
runner_reasons="$(grep -ohE 'stop_need_(user|docs) [A-Z][A-Z_]+' "$SRC_SKILL"/scripts/*.sh | awk '{print $2}' | sort -u)"
[ "$(printf '%s\n' "$runner_reasons" | grep -c .)" -ge 20 ] || fail "참조 문서 계약: 러너 reason 추출 실패"
for r in $runner_reasons; do
  grep -Fq -- "$r" "$REFS"/*.md || fail "참조 문서 계약: 러너가 내는 reason '$r' 이 references/ 어디에도 없음"
done
# (e) 사용자 결정 태그·승인 경계 등 필수 계약의 원문이 참조 문서에 남아 있다
ref_require() { grep -Fq -- "$2" "$REFS/$1" || fail "참조 문서 계약: references/$1 에 '$2' 가 없음"; }
ref_require exit-states-resume.md '--record-decision <입력 파일>'
ref_require exit-states-resume.md '"event":{"kind":"ESCALATION","target":"impl","fingerprint":"<출력된 값>"}'
ref_require exit-states-resume.md '러너도 오케스트레이터도 사용자 대신 답하지 않는다'
ref_require exit-states-resume.md '`event.kind` `ESCALATION`'
[ "$(grep -cF '`event.kind` `DOC_GAP`' "$REFS/exit-states-resume.md")" = 2 ] || fail "참조 문서 계약: UNDECIDED·REVIEW_DOC_GAP 절에 DOC_GAP 답 기록 안내가 없음"
ref_require exit-states-resume.md '`DECISION_UNCHANGED`'
ref_require exit-states-resume.md '"scope_extension":[{"unit":"<unit id>","paths":["<경로>",…]},…]'
# 질문이 보존된 대기의 답은 원장 줄을 손으로 만들게 하지 않는다
! grep -qF '"question":"<' "$REFS/exit-states-resume.md" || fail "참조 문서 계약: exit-states-resume.md 가 질문 문구를 손으로 옮긴 원장 줄을 만들게 함"
ref_require exit-states-resume.md '`resolved_gap_refs`'
ref_require exit-states-resume.md '검증자 PASS 가 아니다'
ref_require exit-states-resume.md 'resolved_impl_fingerprint'
ref_require phase0-design.md '"scope":"design"'
ref_require phase0-design.md '`request.amendments`'
ref_require phase0-design.md 'templates/feature-contract.toon'
ref_require impl-docs.md '--contract-draft'
ref_require impl-docs.md 'argv'
ref_require impl-docs.md 'feature-scope.lock.json'
ref_require impl-docs.md 'REUSE_DISCOVERY_GAP'
ref_require done-finalize.md 'finalize 는 사용자 승인 없이는 실행하지 않는다'
ref_require done-finalize.md 'touch .claude/ALLOW_COMMIT'
ref_require done-finalize.md 'FINALIZE_CONFLICT'
ref_require pipeline-contracts.md '범위 밖 변경은 자동 원복하지 않는다'
ref_require pipeline-contracts.md '파일 삭제 절대 금지'
ref_require pipeline-contracts.md 'WORKER_SESSION_MISMATCH'
ref_require pipeline-contracts.md '막히면 AI끼리 풀지 말고 사용자에게 묻는다'
# 필수 경로·대상 환경 전제 안내(DEC-012): 작성 규칙(phase0 D 표·impl-docs) · preflight 문서 · 순수 경로 gap 제시 · 워커 gap 규칙
ref_require phase0-design.md '| 만들거나 바꾸는 요소의 필수 경로 |'
ref_require phase0-design.md '| 대상 시스템의 런타임 동작(쿼리 계획·제약 적용·fixture 허용·라이브러리·엔진 동작) |'
ref_require phase0-design.md '**검사기가 증명하는 것은 경로와 줄 범위가 있다는 것뿐이다**'
ref_require impl-docs.md '**등록·내보내기·연결해야 하는 파일**'
ref_require pipeline-contracts.md '- **검사할 수 있는 것(예).** 필수 경로'
grep -Fq '대상 환경 전제(계약이 기대는 쿼리 계획·제약·fixture 가 실제 대상 환경과 입력에서 성립하는지)' "$SOURCE_ROOT/docs/checks.md" || fail "사용자 문서: docs/checks.md 의 preflight 절에 필수 경로·대상 환경 전제 안내가 없음"
ref_require exit-states-resume.md '**순수 필수 경로 누락**'
ref_require exit-states-resume.md '**그 정확한 범위 확장의 승인만**'
for f in "$TARGET_SKILL/prompts/role-rules/worker-unit.md" "$TARGET_SKILL/prompts/worker-implement.md"; do
  grep -Fq 'report exactly one DOC_GAP for it' "$f" && grep -Fq 'Do NOT offer an alternative that contradicts a REQUIRED decision' "$f" \
    || fail "워커 gap 규칙: $(basename "$f") 에 필수 경로 누락의 범위 확장 요청 하나·REQUIRED 위반 대안 금지가 없음"
done
# 새 절차마다 담당 문서 하나가 원문을 갖는다: 파일 연산·change_refs·삭제·DELEGATED·검사 대상 = impl-docs, 가정한 타입·API 의 근거 = phase0, 버전·계획·preflight·기록 입력 = pipeline-contracts
for phrase in 'CHANGE_OPERATION_KIND' 'CHANGE_OPERATION_MISMATCH' 'CHANGE_DELETE_DENIED' 'DECISION_CHANGE_REF_UNLINKED' 'DECISION_CHANGE_REF_OUT_OF_SCOPE' 'DECISION_CHANGE_REF_MODE' \
              'DECISION_DELEGATED_MULTI_UNIT' '**파일 삭제가 필요할 때.**' '**검사 대상이 달라지는 계약.**' '[CONTRACT PLAN]'; do
  ref_require impl-docs.md "$phrase"
done
ref_require phase0-design.md '검사기가 증명하는 것은 경로와 줄 범위가 있다는 것뿐이다'
for phrase in '- **계약 문서 버전.**' 'CONTRACT_VERSION_REQUIRED' 'OWNERSHIP_DOC_GAP' '## 계약 작성 계획 (`contract-plan.json`)' '## 프로젝트 계약 preflight (선택)' 'CONTRACT_PREFLIGHT_RESULT' \
              '## 사용자 답 기록 입력 (`--record-decision`)' '`source_kind`' '`replaces`'; do
  ref_require pipeline-contracts.md "$phrase"
done
ref_require exit-states-resume.md 'CONTRACT_PREFLIGHT_VIOLATION'
ref_require exit-states-resume.md '[CONTRACT PLAN]'
ref_require done-finalize.md '**아직 수행하지 않은 파일 삭제.**'
# 문서는 버전 상수의 이름만 적고 값을 옮겨 적지 않는다
! grep -nE '_VERSION`?[ =(]+[0-9]' "$REFS/pipeline-contracts.md" || fail "참조 문서 계약: pipeline-contracts.md 가 버전 상수의 값을 옮겨 적음"
# 문서가 가리키는 references/*.md 가 실제로 있다
for f in $(grep -ohE 'references/[a-z0-9-]+\.md' "$ENTRY" "$REFS"/*.md "$SOURCE_ROOT/README.md" | sort -u); do
  [ -s "$SRC_SKILL/$f" ] || fail "문서 링크: $f 가 없음"
done
# 함정 문서의 절은 번호로 인용된다 — 번호 열 개가 순서대로 있고, 저장소의 모든 인용이 있는 절을 가리킨다
pitfall_sections="$(sed -n 's/^## \([0-9]*\)\. .*/\1/p' "$REFS/pitfalls.md" | paste -sd' ' -)"
[ "$pitfall_sections" = '1 2 3 4 5 6 7 8 9 10' ] || fail "함정 문서: 절 번호가 1~10 이 아님: $pitfall_sections"
pitfall_cites="$(grep -rohE --include='*.md' --include='*.sh' --include='*.mjs' --include='*.py' --include='*.rs' 'pitfalls\.md`? *(§ ?[0-9]+|[0-9]+ ?(절|번))' "$SRC_SKILL" "$SOURCE_ROOT/.claude/hooks" "$SOURCE_ROOT/docs" "$SOURCE_ROOT/tests" "$SOURCE_ROOT/README.md" | sed 's/^pitfalls\.md//' | grep -oE '[0-9]+' | sort -un)"
[ -n "$pitfall_cites" ] || fail "함정 문서: 절 인용 추출 실패"
for n in $pitfall_cites; do case " $pitfall_sections " in *" $n "*) ;; *) fail "함정 문서: 인용된 $n 절이 없음";; esac; done
# gap 체크포인트는 공식 명령으로 닫는다 — 파일을 옮기거나 치우라는 안내가 참조 문서·정지 문구에 다시 생기지 않는다. 끝난 TODO 절도 돌아오지 않는다
moves="$(grep -rnE 'doc-gap-resume\.json`? ?(을 )?(archive ?로 ?)?(옮기고|옮겨|치우고|치운 뒤|이동)' "$ENTRY" "$REFS" "$SRC_SKILL/scripts" | cut -c1-200 || true)"
[ -z "$moves" ] || fail "DOC_GAP 안내: 체크포인트 파일을 옮기라고 함: $moves"
for r in DOC_GAP_SCOPE_EXCEEDED DOC_GAP_LOCATION_UNRESOLVED DOC_GAP_SCOPE_EXTENSION_INVALID RESOLVED_GAP_REPEATED; do
  awk -v r="\`$r\`" '/^### / { on = index($0, r) > 0 } on' "$REFS/exit-states-resume.md" | grep -Fq -- '--supersede-doc-gap' || fail "DOC_GAP 안내: '$r' 절에 --supersede-doc-gap 이 없음"
done
! grep -q '^## 버린 native 워커 요청' "$SOURCE_ROOT/docs/TODO.md" || fail "TODO: 끝난 '버린 native 워커 요청' 절이 남음"
# (f) 줄 길이: Read 도구는 한 줄이 2,000자를 넘으면 뒷부분을 잘라 보여 준다 — 진입 문서·참조 문서의 어느 줄도 그 근처에 가지 않게 한다(코드 블록 포함).
#     표의 한 행은 나눌 수 없으므로 긴 설명은 표가 아니라 절(### reason)과 문단으로 쓴다.
#     로케일·awk 구현에 따라 length 가 문자/바이트로 갈리므로 LC_ALL=C 의 바이트로 고정해 센다(바이트 ≥ 문자 수 — 1,500바이트 이하면 1,500자 이하다).
MAX_DOC_LINE_BYTES=1500
long_lines="$(LC_ALL=C awk -v max="$MAX_DOC_LINE_BYTES" 'length($0) > max { printf "%s:%d(%d bytes) ", FILENAME, FNR, length($0) }' "$ENTRY" "$REFS"/*.md)"
[ -z "$long_lines" ] || fail "참조 문서에 ${MAX_DOC_LINE_BYTES}바이트를 넘는 줄이 있음(Read 에서 잘릴 수 있다 — 문장 경계에서 줄을 나눈다): $long_lines"
# (g) 모든 종료 reason 이 exit-states-resume.md 의 절 제목에 있어야 한다(SKILL.md 가 "제목에 그 reason 이 든 절 전체"를 읽게 한다 — 통합 절도 제목에 reason 이름이 든다).
#     러너가 stop_need_* 로 내는 reason 전부 + 합의 루프 status 에서 오는 동적 reason(ASK_USER/DEADLOCK/MAX_ROUNDS) + ENV_ERROR + 공용 런타임·관리 명령의 중단 코드. 새 reason 을 절 없이 추가하면 여기서 실패한다.
heading_count() { # file marker — 펜스 밖 ##·### 제목 중 marker 를 담은 줄 수
  awk -v m="$2" '/^[ \t]*(```|~~~)/ { f = !f; next } !f && /^###? / && index($0, m) { n++ } END { print n + 0 }' "$1"
}
shared_codes="$(grep -rohE '\b(PROJECT_PATH|RUNTIME_(VERSION|REF|BINDING)|MIGRATION)_[A-Z]+\b' "$SRC_SKILL/scripts" | sort -u)"
for r in PROJECT_PATH_INVALID RUNTIME_VERSION_INVALID RUNTIME_VERSION_MISSING RUNTIME_REF_UNSUPPORTED RUNTIME_BINDING_INVALID RUNTIME_BINDING_MISSING RUNTIME_BINDING_MISMATCH MIGRATION_HELD MIGRATION_INTERRUPTED; do
  grep -qx "$r" <<< "$shared_codes" || fail "참조 문서 계약: 공용 런타임 중단 코드 추출 실패($r): $(echo $shared_codes)"
done
for r in $runner_reasons $shared_codes ASK_USER DEADLOCK MAX_ROUNDS ENV_ERROR DESIGNER_CANDIDATE_REJECTED RUNTIME_ARTIFACT_INVALID; do
  grep -q "^### .*\`$r\`" "$REFS/exit-states-resume.md" || fail "참조 문서 계약: exit-states-resume.md 에 '$r' 절 제목이 없음"
  [ "$(heading_count "$REFS/exit-states-resume.md" "\`$r\`")" = 1 ] || fail "참조 문서 계약: exit-states-resume.md 에서 '$r' 를 담은 ##·### 제목이 정확히 하나가 아님(러너가 절 범위를 못 정한다)"
done
# exit 42 정상 왕복 절은 native-agent.md 에서 유일하고, 부모·Agent 결속·정확한 dispatch·중복 실행 금지·결과 소비·재실행 조건을 한 덩어리로 담는다(복구 절차는 밖)
[ "$(heading_count "$REFS/native-agent.md" '`NATIVE_AGENT_REQUIRED`')" = 1 ] || fail "참조 문서 계약: native-agent.md 에서 \`NATIVE_AGENT_REQUIRED\` 를 담은 ##·### 제목이 정확히 하나가 아님"
round_trip="$(awk '/^[ \t]*(```|~~~)/ { f = !f } !f && /^## / { on = index($0, "`NATIVE_AGENT_REQUIRED`") > 0 } on' "$REFS/native-agent.md")"
for phrase in '정확히 한 번' 'dispatch_line' '다시 호출하지 않는다' '같은 `feature-run.sh` 명령을 재실행' '`model`·`isolation` 인자를 주지 않는다' '요약·재작성'; do
  printf '%s\n' "$round_trip" | grep -Fq -- "$phrase" || fail "참조 문서 계약: native-agent.md 정상 왕복 절에 '$phrase' 가 없음"
done
printf '%s\n' "$round_trip" | grep -q '^#.*`NATIVE_DISPATCH_DENIED`' && fail "참조 문서 계약: native-agent.md 정상 왕복 절 안에 NATIVE_DISPATCH_DENIED 복구 절이 있음"
# 통합 절과 WORKER_SESSION_* 의 추가 읽기 경로는 진입 문서가 명시한다
grep -Fq '`DEADLOCK`/`MAX_ROUNDS`, `TEST_RETRIES_EXHAUSTED`/`APPROVAL_STALE_REPEATED`' "$ENTRY" || fail "SKILL.md: 통합 절(reason 둘이 한 절) 안내가 없음"
grep -q 'WORKER_SESSION_\*.*references/pipeline-contracts.md' "$ENTRY" || fail "SKILL.md: WORKER_SESSION_* 의 pipeline-contracts.md 읽기 경로가 없음"
grep -q '^|' "$REFS/exit-states-resume.md" && fail "참조 문서 계약: exit-states-resume.md 에 표가 다시 생김(긴 행은 Read 에서 잘린다)"
# (h) 사용자 결정 원장은 append 만 한다(러너가 물은 질문의 답은 --record-decision) — 없앤 사유(SCOPE_MISSING·DECISION_SCOPE_REQUIRED·DECISION_UNITS_INVALID)는 러너·진입 문서·reason 절 어디에도 없다
grep -Fq '원장 `decisions.jsonl` 은 append 만 한다' "$ENTRY" || fail "SKILL.md: 원장 append-only 결정 기록 규칙이 없음"
for r in SCOPE_MISSING DECISION_SCOPE_REQUIRED DECISION_UNITS_INVALID; do
  ! grep -rqF -- "$r" "$SRC_SKILL/scripts" "$ENTRY" || fail "없앤 사유 '$r' 가 러너 스크립트·SKILL.md 에 남음"
  [ "$(heading_count "$REFS/exit-states-resume.md" "\`$r\`")" = 0 ] || fail "없앤 사유 '$r' 의 절이 exit-states-resume.md 에 남음"
done
# (i) 버전 상수와 스키마 schema_version 이 같다(검증자·리뷰어 출력 스키마, 계약 스키마 ↔ 계약 명령 --runtime-info 의 가장 새 계약 버전 — version 출력은 지문 형식의 판이라 문서 버전과 무관하다)
[ "$(jq -c '.properties.schema_version.enum' "$SRC_SKILL/schemas/spec-review.schema.json")" = "[$VALIDATOR_CONTRACT]" ] \
  || fail "버전: spec-review.schema.json schema_version enum 이 VALIDATOR_CONTRACT_VERSION($VALIDATOR_CONTRACT)과 다름"
[ "$(jq -c '.properties.schema_version.enum' "$SRC_SKILL/schemas/impl-review.schema.json")" = "[$REVIEWER_CONTRACT]" ] \
  || fail "버전: impl-review.schema.json schema_version enum 이 REVIEWER_CONTRACT_VERSION($REVIEWER_CONTRACT)과 다름"
[ "$(jq -r '.properties.schema_version.const' "$SRC_SKILL/schemas/feature-contract.schema.json")" = "$("$FEATURE_SMOKE_RUNTIME_DIR/feature-contract" --runtime-info | jq -r '.contract_schema_versions | max')" ] \
  || fail "버전: feature-contract.schema.json schema_version 이 bin/feature-contract --runtime-info 의 contract_schema_versions 최댓값과 다름"
# (j) 구 Markdown 계약 파일명(request.md·design.md·implementation.md·approach.md·decisions.md)이 스킬 스크립트에서 사라졌다(코드·주석 모두).
#     허용 목록: legacy 감지 목록 1곳(lib/contract/feature-contract.sh 의 contract_legacy_detected) · scripts/lib/runtime.sh 머리의 계약 버전 이력 주석.
runtime_history_end="$(grep -n '^FEATURE_RUNTIME_CONTRACT_VERSION=' "$SRC_SKILL/scripts/lib/runtime.sh" | cut -d: -f1)"
legacy_md_lines="$(grep -rnE '(^|[^-A-Za-z0-9_])(request|design|implementation|approach|decisions)\.md' "$SRC_SKILL/scripts" --include='*.sh' --include='*.mjs' \
  | grep -v '/vendor/' \
  | grep -vE '/lib/contract/feature-contract\.sh:[0-9]+:[[:space:]]*for f in request\.md design\.md implementation\.md approach\.md decisions\.md; do$' \
  | awk -F: -v end="${runtime_history_end:-0}" '!($1 ~ /\/scripts\/lib\/runtime\.sh$/ && $2 < end && $3 ~ /^#/)' || true)"
[ -z "$legacy_md_lines" ] || fail "잔여 Markdown 계약 경로: 허용 목록 밖의 줄 — $legacy_md_lines"
for f in "$REFS"/*.md; do
  forbid "$f" "과잉 명세를 택한다"; forbid "$f" "과잉 명세 > 과소 명세"; forbid "$f" "구조적으로 다른 코드를 쓸 수 있다면"; forbid "$f" "타이피스트"
done
# (k) 사용자 문서는 구현된 명령만 적는다: 중단 코드마다 첫 조치가 있고, 적힌 feature-skill 명령과 exec 스크립트가 실제로 있고, 프로젝트에 복사하던 설치기의 사용법이 남아 있지 않다
for r in $shared_codes; do
  for f in installation.md troubleshooting.md; do grep -Fq "\`$r\`" "$SOURCE_ROOT/docs/$f" || fail "사용자 문서: docs/$f 에 '$r' 의 첫 조치가 없음"; done
done
USER_DOCS=("$SOURCE_ROOT/README.md" "$SOURCE_ROOT/CHANGELOG.md" "$SOURCE_ROOT"/docs/*.md "$ENTRY" "$REFS"/*.md "$SRC_SKILL/config.sh")
manage_commands=" $(bash "$SRC_SKILL/scripts/feature-skill.sh" --help | sed -n 's/^  \([a-z]*\).*/\1/p' | tr '\n' ' ')"
exec_scripts=" $(sed -n 's/^MANAGE_EXEC_SCRIPTS="\(.*\)"$/\1/p' "$SRC_SKILL/scripts/feature-skill.sh") "
case "$manage_commands" in *" init "*) ;; *) fail "사용자 문서: 관리 명령 목록 추출 실패: $manage_commands" ;; esac
for name in $(grep -ohE 'feature-skill(\.sh)? [a-z][a-z-]*' "${USER_DOCS[@]}" | awk '{ print $2 }' | sort -u); do
  case "$manage_commands" in *" $name "*) ;; *) fail "사용자 문서: 없는 명령 'feature-skill $name' 을 적음" ;; esac
done
for name in $(grep -ohE 'feature-skill exec [a-z][a-z.-]*' "${USER_DOCS[@]}" | awk '{ print $3 }' | sort -u); do
  case "$exec_scripts" in *" $name "*) ;; *) fail "사용자 문서: exec 목록에 없는 스크립트 '$name' 을 적음" ;; esac
done
! grep -nE 'config\.sh\.new|install\.sh --allow-inflight' "${USER_DOCS[@]}" || fail "사용자 문서: 없어진 복사 설치기의 사용법이 남아 있음"
echo "[OK] 15. SKILL.md 진입 문서(${entry_bytes} bytes)·분기별 읽기 지시 / 러너 reason $(printf '%s\n' "$runner_reasons" | grep -c .)개와 공용 런타임 중단 코드 $(printf '%s\n' "$shared_codes" | grep -c .)개 전부 references 에 존재 / 필수 계약 원문 보존 / 사용자 문서의 명령은 구현된 것뿐"

echo ""
echo "smoke-prompt-docs-contract 전부 통과"
