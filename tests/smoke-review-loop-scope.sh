#!/usr/bin/env bash
# =============================================================
# 스모크: 구현 리뷰 루프의 리뷰어 계약 연계 검사와 범위 밖 변경·index 변경·기준선 변조의 보존 중단. LLM CLI 호출 없음
# 파일 경로: tests/smoke-review-loop-scope.sh
# 사용법: bash tests/run-smokes.sh smoke-review-loop-scope
#   tests/embedded-install.sh 가 만든 프로젝트 사본에서 돈다. 공용 준비: tests/install-smoke-fixture.sh
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install-smoke-fixture.sh"

# ---------- 10. 구현 리뷰 루프 — 리뷰어 계약 연계 검사 (가짜 claude, LLM 호출 없음) ----------
REVIEW_TARGET="$SCRATCH/review"
REVIEW_SKILL="$REVIEW_TARGET/.claude/skills/feature"
REVIEW_SIDE="$SCRATCH/review.side"; mkdir -p "$REVIEW_SIDE"
git init -q "$REVIEW_TARGET"
embedded_install "$REVIEW_TARGET"
chmod -x "$REVIEW_TARGET/feature-live"
# 가짜 claude: FAKE_REVIEW 파일을 structured_output 으로 감싸 출력 (카운터·픽스처는 저장소 밖 — 지문 보호)
printf '%s\n' \
  '#!/usr/bin/env bash' \
  '[ "${FEATURE_ROLE_CHILD:-}" = 1 ] || { echo "child claude without FEATURE_ROLE_CHILD=1: $*" >&2; exit 9; }' \
  'jq -n -c --slurpfile r "$FAKE_REVIEW" '"'"'{structured_output: $r[0], session_id:"fake", total_cost_usd:0, usage:{input_tokens:0,output_tokens:0,cache_read_input_tokens:0,cache_creation_input_tokens:0}}'"'" \
  > "$REVIEW_SIDE/fake-claude"
chmod +x "$REVIEW_SIDE/fake-claude"
# 이 절의 가짜는 claude 형태뿐이다 — production config 의 REVIEWER/FIXER 모델이 codex 로 라우팅돼도 가짜 claude 가 쓰이도록 역할 CLI 를 고정한다((f) 라우팅 절만 해제)
sed -i.sedbak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$REVIEW_SIDE/fake-claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"true\"|; s/^TEST_CMD=.*/TEST_CMD=\"true\"/; s/^LINT_CMD=.*/LINT_CMD=\"true\"/; s/^MAX_IMPL_ROUNDS=.*/MAX_IMPL_ROUNDS=0/; s/^REVIEWER_CLI=.*/REVIEWER_CLI=\"claude\"/; s/^FIXER_CLI=.*/FIXER_CLI=\"claude\"/" "$REVIEW_SKILL/config.sh" && rm -f "$REVIEW_SKILL/config.sh.sedbak"
mkdir -p "$REVIEW_TARGET/src" "$REVIEW_TARGET/.agent-work/reviews"
printf 'base\n' > "$REVIEW_TARGET/src/a.txt"
printf 'base\n' > "$REVIEW_TARGET/src/b.txt"
(cd "$REVIEW_TARGET" && git add -A && git -c user.email=t@t -c user.name=t commit -qm base)
# 피처 이전부터 있던 사용자의 미커밋 변경(b.txt) → 워커 진입 기준선에 포함돼 리뷰 diff 에 나오면 안 된다
printf 'user edit before feature\n' > "$REVIEW_TARGET/src/b.txt"
(cd "$REVIEW_TARGET" && bash -c 'source .claude/skills/feature/scripts/lib/bootstrap.sh; snapshot_worktree_tree' > .agent-work/worker-baseline.tree)
printf 'changed\n' > "$REVIEW_TARGET/src/a.txt"
printf 'new\n' > "$REVIEW_TARGET/src/new.txt"
fake_contract "$REVIEW_TARGET" src/a.txt src/new.txt   # b.txt 는 범위 밖 — 리뷰 diff·승인 지문에서 제외된다
fake_projection "$REVIEW_TARGET"
fake_consensus_pass "$REVIEW_TARGET" design
fake_consensus_pass "$REVIEW_TARGET" impl
printf '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[]}\n' > "$REVIEW_TARGET/.agent-work/worker-result.json"
review_issue='{"id":"R-01","action":"FIX_CODE","category":"CONTRACT_VIOLATION","evidence_type":"DIRECT_MISMATCH","basis_refs":["contract:IMP-001"],"code_refs":["src/a.txt:L1-L1"],"reachable_scenario":"","impact":"","why_blocks_now":"x","required_outcome":"y","origin":"ROUND_1","previous_issue_id":"","fix_ref":"","user_question":"","options":[]}'
run_review_loop() { # fake-review-json → exit code (stdout 은 run.log)
  printf '%s\n' "$1" > "$REVIEW_SIDE/review.json"
  # 각 사례는 새 리뷰어 호출을 전제한다 — 직전 사례의 APPROVE 체크포인트가 재사용되지 않게 포맷 버전 불일치로 무효화
  printf '{"version":0}\n' > "$REVIEW_TARGET/.agent-work/review-impl.json"
  local rc=0   # 함수 안에서 set ±e 를 토글하지 않는다 — 호출자의 errexit 상태를 바꾼다
  # --new-attempt: 직전 사례가 REVIEW_OUTPUT_INVALID 기록을 남겼으면 명시적 새 리뷰 시도로 닫는다(없으면 WARN 뿐 — 일반 재실행은 리뷰어 0회로 같은 진단을 돌려준다)
  (cd "$REVIEW_TARGET" && FAKE_REVIEW="$REVIEW_SIDE/review.json" FEATURE_LIVE_TEE=1 bash "$REVIEW_SKILL/scripts/impl-review-loop.sh" --new-attempt) > "$REVIEW_SIDE/run.log" 2>&1 || rc=$?
  return $rc
}
# 리뷰어 출력 계약 위반은 exit 4 / state.json REVIEW_OUTPUT_INVALID / 구조화 진단(rule_id) — ENV_ERROR(exit 1)로 뭉개지지 않는다
expect_review_invalid() { # 사례-이름 rule_id
  local rc=0; run_review_loop "$3" || rc=$?
  [ "$rc" = 4 ] || { tail -5 "$REVIEW_SIDE/run.log" >&2; fail "리뷰 루프: $1 — 종료 코드가 4(REVIEW_OUTPUT_INVALID)가 아님 ($rc)"; }
  [ "$(jq -r '.status' "$REVIEW_TARGET/.agent-work/state.json")" = REVIEW_OUTPUT_INVALID ] || fail "리뷰 루프: $1 — state.json 이 REVIEW_OUTPUT_INVALID 가 아님"
  jq -e --arg r "$2" '.active==true and (.errors|length)>0 and any(.errors[]; .rule_id==$r and has("issue_id") and has("field") and has("observed") and has("expected")) and (.result_sha256|length)==64 and (.input_fingerprint|length)==64' \
    "$REVIEW_TARGET/.agent-work/reviews/invalid-review.json" >/dev/null || fail "리뷰 루프: $1 — invalid-review.json 에 구조화 진단($2)이 없음: $(cat "$REVIEW_TARGET/.agent-work/reviews/invalid-review.json" 2>/dev/null)"
  [ ! -f "$REVIEW_TARGET/.agent-work/approved.fingerprint" ] || fail "리뷰 루프: $1 — 무효 출력인데 승인 지문이 생김"
}
# (a) APPROVE → exit 0, 승인 지문 생성, diff 에 untracked 신규 파일 포함
run_review_loop "{\"schema_version\":$REVIEWER_CONTRACT,\"verdict\":\"APPROVE\",\"issues\":[]}" || fail "리뷰 루프: APPROVE 가 exit 0 이 아님"
[ -f "$REVIEW_TARGET/.agent-work/approved.fingerprint" ] || fail "리뷰 루프: 승인 지문 미생성"
grep -q 'src/new.txt' "$REVIEW_TARGET/.agent-work/reviews/impl-attempt-01/diff-round-01.patch" || fail "리뷰 루프: untracked 신규 파일이 리뷰 diff 에 없음"
grep -q 'src/b.txt' "$REVIEW_TARGET/.agent-work/reviews/impl-attempt-01/diff-round-01.patch" && fail "리뷰 루프: 기준선 이전 사용자 변경(b.txt)이 리뷰 diff 에 섞임"
grep -q '리뷰 기준선: 워커 진입 직전 tree' "$REVIEW_SIDE/run.log" || fail "리뷰 루프: 기준선 tree 를 쓰지 않음"
# 세션은 stage/attempt 단위 — 리뷰어 세션 파일은 attempt 번호를 달고, 역할 전체를 잇는 옛 이름(.session-reviewer)은 생기지 않는다
[ -f "$REVIEW_TARGET/.agent-work/.session-reviewer-a01" ] || fail "세션 범위: 리뷰어 세션이 attempt 단위(.session-reviewer-a01)가 아님"
[ ! -e "$REVIEW_TARGET/.agent-work/.session-reviewer" ] || fail "세션 범위: 역할 전체를 잇는 .session-reviewer 가 생성됨"
mv "$REVIEW_TARGET/.agent-work/approved.fingerprint" "$REVIEW_SIDE/approved.fingerprint.a"   # (a) 의 승인 지문이 아래 무효 사례의 "승인 지문 없음" 단언에 섞이지 않게 (삭제 대신 이동)
# (b) Round 1 인데 origin=FIX_REGRESSION → 출력 계약 위반(REVIEW_OUTPUT_INVALID, exit 4) — origin 과 fix_ref 위반이 따로 기록된다
expect_review_invalid "Round 1 의 FIX_REGRESSION origin" INVALID_ORIGIN "$(printf '%s' "$review_issue" | jq -c --argjson v "$REVIEWER_CONTRACT" '{schema_version:$v,verdict:"REQUEST_CHANGES",issues:[. + {origin:"FIX_REGRESSION",fix_ref:"src/a.txt:L1-L1"}]}')"
jq -e '[.errors[].rule_id] | index("INVALID_FIX_REF") != null' "$REVIEW_TARGET/.agent-work/reviews/invalid-review.json" >/dev/null || fail "리뷰 루프: 여러 위반이 하나로 뭉쳐짐(INVALID_FIX_REF 누락)"
# (c) schema_version 불일치 → REVIEW_OUTPUT_INVALID
expect_review_invalid "구버전 schema_version" SCHEMA_VERSION_MISMATCH '{"schema_version":1,"verdict":"APPROVE","issues":[]}'
# (c2) verdict 와 issues 모순 → REVIEW_OUTPUT_INVALID
expect_review_invalid "APPROVE 인데 issue 있음" VERDICT_INCONSISTENT "$(printf '%s' "$review_issue" | jq -c --argjson v "$REVIEWER_CONTRACT" '{schema_version:$v,verdict:"APPROVE",issues:[.]}')"
# (d) FIX_CODE 인데 required_outcome 비어 있음 → REVIEW_OUTPUT_INVALID
expect_review_invalid "required_outcome 없는 FIX_CODE" SCHEMA_INVALID "$(printf '%s' "$review_issue" | jq -c --argjson v "$REVIEWER_CONTRACT" '{schema_version:$v,verdict:"REQUEST_CHANGES",issues:[. + {required_outcome:""}]}')"
# (e) DOC_GAP → user_question/options 계약 + exit 3 + doc-gap-resume.json(WAITING_USER), 러너는 NEED_USER(REVIEW_DOC_GAP) + stage=doc-gap (impl 재합의 아님)
expect_review_invalid "user_question/options 없는 DOC_GAP" ACTION_FIELDS "$(printf '%s' "$review_issue" | jq -c --argjson v "$REVIEWER_CONTRACT" '{schema_version:$v,verdict:"REQUEST_CHANGES",issues:[. + {action:"DOC_GAP"}]}')"
expect_review_invalid "user_question/options 가 있는 FIX_CODE" ACTION_FIELDS "$(printf '%s' "$review_issue" | jq -c --argjson v "$REVIEWER_CONTRACT" '{schema_version:$v,verdict:"REQUEST_CHANGES",issues:[. + {user_question:"q?",options:["A","B"]}]}')"
# fix_ref 정의는 한 문장이다 — config.sh(REVIEW_FIX_REF_RULE) · 리뷰어 프롬프트 · 스키마 설명이 글자 그대로 같아야 한다
fix_ref_rule="$(sed -n "s/^REVIEW_FIX_REF_RULE='\(.*\)'\$/\1/p" "$SOURCE_ROOT/.claude/skills/feature/scripts/lib/contract/review.sh")"
[ -n "$fix_ref_rule" ] || fail "fix_ref 계약: scripts/lib/contract/review.sh 에 REVIEW_FIX_REF_RULE 이 없음"
grep -qF -- "$fix_ref_rule" "$SOURCE_ROOT/.claude/skills/feature/prompts/reviewer.md" || fail "fix_ref 계약: reviewer.md 의 문장이 REVIEW_FIX_REF_RULE 과 다름"
[ "$(jq -r '.properties.issues.items.properties.fix_ref.description' "$SOURCE_ROOT/.claude/skills/feature/schemas/impl-review.schema.json" | grep -cF -- "$fix_ref_rule")" = 1 ] || fail "fix_ref 계약: 스키마 설명의 문장이 REVIEW_FIX_REF_RULE 과 다름"
grep -qF '$REVIEW_FIX_REF_RULE' "$SOURCE_ROOT/.claude/skills/feature/scripts/lib/review/reviewer.sh" "$SOURCE_ROOT/.claude/skills/feature/scripts/review-output.sh" || fail "fix_ref 계약: 리뷰 루프가 REVIEW_FIX_REF_RULE 을 쓰지 않음"
set +e; run_review_loop "$(printf '%s' "$review_issue" | jq -c --argjson v "$REVIEWER_CONTRACT" '{schema_version:$v,verdict:"REQUEST_CHANGES",issues:[. + {action:"DOC_GAP",user_question:"Map 인가 선형 탐색인가",options:["Map","linear"]}]}')"; docgap_loop_rc=$?; set -e
[ "$docgap_loop_rc" = 3 ] || fail "리뷰 루프: DOC_GAP 종료 코드가 3 이 아님 ($docgap_loop_rc)"
[ "$(jq -r '.status' "$REVIEW_TARGET/.agent-work/state.json")" = DOC_GAP ] || fail "리뷰 루프: state.json 이 DOC_GAP 이 아님"
jq -e '.version==2 and .origin=="review" and .next_step=="WAITING_USER" and .gaps[0].key=="R-01" and .gaps[0].tag=="R-01" and (.gaps[0].options|length)==2 and .source_tree!=""' "$REVIEW_TARGET/.agent-work/doc-gap-resume.json" >/dev/null \
  || fail "리뷰 루프: doc-gap-resume.json 이 WAITING_USER 로 기록되지 않음: $(cat "$REVIEW_TARGET/.agent-work/doc-gap-resume.json" 2>/dev/null)"
printf '{"stage":"review","test_retries":0,"stale_count":0,"history":[]}\n' > "$REVIEW_TARGET/.agent-work/run-state.json"
set +e
(cd "$REVIEW_TARGET" && FAKE_REVIEW="$REVIEW_SIDE/review.json" bash "$REVIEW_SKILL/scripts/feature-run.sh") >/dev/null 2>&1
review_docgap_rc=$?
set -e
[ "$review_docgap_rc" = 2 ] || fail "리뷰어 DOC_GAP: 러너 종료 코드가 2(NEED_USER)가 아님 ($review_docgap_rc)"
[ "$(jq -r '.reason' "$REVIEW_TARGET/.agent-work/run-state.json")" = REVIEW_DOC_GAP ] || fail "리뷰어 DOC_GAP: reason 이 REVIEW_DOC_GAP 이 아님 ($(jq -r '.reason' "$REVIEW_TARGET/.agent-work/run-state.json"))"
[ "$(jq -r '.stage' "$REVIEW_TARGET/.agent-work/run-state.json")" = doc-gap ] || fail "리뷰어 DOC_GAP: 재개 stage 가 doc-gap 이 아님"
mv "$REVIEW_TARGET/.agent-work/doc-gap-resume.json" "$REVIEW_SIDE/doc-gap-resume.e.json"   # 이후 절은 pending gap 없이 계속 (삭제 대신 이동)
# (f) 역할 → CLI 라우팅: REVIEWER_MODEL 을 gpt-* 로 바꾸면 같은 루프가 codex 로 리뷰어를 부른다 (읽기 전용 sandbox + 스키마 + -o), claude 는 호출 0회
printf '%s\n' \
  '#!/usr/bin/env bash' \
  '# 가짜 codex: 리뷰어 호출 형태를 검사하고 FAKE_REVIEW 를 -o 경로에 쓴다' \
  'case " $* " in *" --sandbox read-only "*) ;; *) echo "codex reviewer without read-only sandbox: $*" >&2; exit 9;; esac' \
  'case " $* " in *" --output-schema "*) ;; *) echo "codex reviewer without --output-schema: $*" >&2; exit 9;; esac' \
  'case " $* " in *" -m gpt-6-astra "*) ;; *) echo "codex reviewer with wrong model: $*" >&2; exit 9;; esac' \
  'out=""; while [ "$#" -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; *) shift;; esac; done' \
  'printf "{\"type\":\"thread.started\",\"thread_id\":\"mock-thread-%s\"}\n" "$$"' \
  'printf "codex\n" >> "$FAKE_COUNT.codex"; cp "$FAKE_REVIEW" "$out"' \
  > "$REVIEW_SIDE/fake-codex-reviewer"
printf '%s\n' '#!/usr/bin/env bash' 'printf "claude\n" >> "$FAKE_COUNT.claude"; exit 9' > "$REVIEW_SIDE/fake-claude-never"
chmod +x "$REVIEW_SIDE/fake-codex-reviewer" "$REVIEW_SIDE/fake-claude-never"
cp "$REVIEW_SKILL/config.sh" "$REVIEW_SIDE/config.before-routing.sh"
sed -i.sedbak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$REVIEW_SIDE/fake-claude-never\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$REVIEW_SIDE/fake-codex-reviewer\"|; s/^REVIEWER_MODEL=.*/REVIEWER_MODEL=\"gpt-6-astra\"/; s/^REVIEWER_EFFORT=.*/REVIEWER_EFFORT=\"low\"/; s/^REVIEWER_CLI=.*/REVIEWER_CLI=\"\"/" "$REVIEW_SKILL/config.sh"
mv "$REVIEW_SKILL/config.sh.sedbak" "$REVIEW_SIDE/config.sedbak.routing"
FAKE_COUNT="$REVIEW_SIDE/.routing-calls" run_review_loop "{\"schema_version\":$REVIEWER_CONTRACT,\"verdict\":\"APPROVE\",\"issues\":[]}" \
  || { tail -5 "$REVIEW_SIDE/run.log" >&2; fail "라우팅: REVIEWER_MODEL=gpt-* 인데 codex 리뷰어가 APPROVE 로 exit 0 이 아님"; }
[ -f "$REVIEW_SIDE/.routing-calls.codex" ] || fail "라우팅: codex 리뷰어가 호출되지 않음"
[ ! -f "$REVIEW_SIDE/.routing-calls.claude" ] || fail "라우팅: 리뷰어가 codex 인데 claude 가 호출됨"
routing_attempt_dir="$(ls -d "$REVIEW_TARGET/.agent-work/reviews/impl-attempt-"* | sort | tail -1)"   # 앞 사례들이 attempt 를 소비했으므로 마지막 attempt
[ -f "$routing_attempt_dir/reviewer-round-01.json.events.jsonl" ] && [ -f "$routing_attempt_dir/reviewer-round-01.json.stderr.log" ] || fail "라우팅: codex 리뷰어 이벤트 JSONL/stderr 로그가 남지 않음 ($routing_attempt_dir)"
[ "$(jq -r '.verdict' "$routing_attempt_dir/reviewer-round-01.json")" = APPROVE ] || fail "라우팅: codex 리뷰어 결과 JSON 이 -o 경로에 없음"
grep -q '검증자 CLI\|claude 실행 실패' "$REVIEW_SIDE/run.log" && fail "라우팅: codex 리뷰어 경로에서 claude 오류 메시지가 나옴"
cp "$REVIEW_SIDE/config.before-routing.sh" "$REVIEW_SKILL/config.sh"   # 이후 절은 원래(claude 리뷰어) 설정으로 계속
# 이 사례의 APPROVE 산출물(승인 지문·체크포인트)이 다음 절에서 재사용되지 않게 치운다 (삭제 대신 이동)
mv "$REVIEW_TARGET/.agent-work/approved.fingerprint" "$REVIEW_SIDE/approved.fingerprint.routing"
printf '{"version":0}\n' > "$REVIEW_TARGET/.agent-work/review-impl.json"
echo "[OK] 10. 구현 리뷰 루프 계약 연계 검사 (APPROVE / REVIEW_OUTPUT_INVALID 구조화 진단: origin·schema_version·verdict·필드 / fix_ref 단일 문장 / DOC_GAP / 리뷰어 codex 라우팅)"

# ---------- 11. 범위 밖 변경은 자동 원복하지 않는다 — FOREIGN_WORKTREE_CHANGE 로 보존 후 중단 ----------
# b.txt: 기준선 이전 사용자 unstaged 변경 + 기준선 이후 (워커 또는 다른 세션의) 추가 변경. 리뷰어가 OUT_OF_SCOPE_CHANGE 를 내면
# 수정자를 부르지 않고 exit 2 / FOREIGN_WORKTREE_CHANGE. 내용·git status 모두 그대로 (worker-baseline.tree 는 시점 기준선이지 소유권 증거가 아니다).
printf 'user edit before feature\nworker edit\n' > "$REVIEW_TARGET/src/b.txt"
status_before="$(cd "$REVIEW_TARGET" && git status --porcelain=v1 -- src/b.txt)"
[ "$status_before" = " M src/b.txt" ] || fail "원복 금지 픽스처: b.txt 초기 상태가 unstaged 수정이 아님 ($status_before)"
printf '%s\n' \
  '#!/usr/bin/env bash' \
  '# 리뷰어 호출: 1회차 FAKE_REVIEW, 2회차 FAKE_REVIEW2. 수정자 호출(--permission-mode): FAKE_FIX_CMD 를 실행하고 호출 사실을 기록' \
  '[ "${FEATURE_ROLE_CHILD:-}" = 1 ] || { echo "child claude without FEATURE_ROLE_CHILD=1: $*" >&2; exit 9; }' \
  'case " $* " in *" --permission-mode "*) printf "fixer\n" >> "$FAKE_COUNT.fixer"; eval "${FAKE_FIX_CMD:-true}"; printf "%s\n" "{\"session_id\":\"fake\",\"total_cost_usd\":0,\"usage\":{\"input_tokens\":0,\"output_tokens\":0,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0}}"; exit "${FAKE_FIX_RC:-0}";; esac' \
  'n=$(( $(cat "$FAKE_COUNT" 2>/dev/null || echo 0) + 1 )); printf "%s" "$n" > "$FAKE_COUNT"' \
  'f="$FAKE_REVIEW"; [ "$n" -ge 2 ] && f="$FAKE_REVIEW2"' \
  'jq -n -c --slurpfile r "$f" '"'"'{structured_output: $r[0], session_id:"fake", total_cost_usd:0, usage:{input_tokens:0,output_tokens:0,cache_read_input_tokens:0,cache_creation_input_tokens:0}}'"'" \
  > "$REVIEW_SIDE/fake-claude-fix"
chmod +x "$REVIEW_SIDE/fake-claude-fix"
printf '%s\n' "$review_issue" | jq -c --argjson v "$REVIEWER_CONTRACT" '{schema_version:$v,verdict:"REQUEST_CHANGES",issues:[. + {category:"OUT_OF_SCOPE_CHANGE",code_refs:["src/b.txt:L2-L2"],required_outcome:"src/b.txt 의 변경이 범위 밖"}]}' > "$REVIEW_SIDE/review-oos.json"
printf '%s\n' "$review_issue" | jq -c --argjson v "$REVIEWER_CONTRACT" '{schema_version:$v,verdict:"REQUEST_CHANGES",issues:[.]}' > "$REVIEW_SIDE/review-fix.json"
printf '{"schema_version":%s,"verdict":"APPROVE","issues":[]}\n' "$REVIEWER_CONTRACT" > "$REVIEW_SIDE/review-approve.json"
sed -i.sedbak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$REVIEW_SIDE/fake-claude-fix\"|; s/^MAX_IMPL_ROUNDS=.*/MAX_IMPL_ROUNDS=1/" "$REVIEW_SKILL/config.sh" && rm -f "$REVIEW_SKILL/config.sh.sedbak"
set +e
(cd "$REVIEW_TARGET" && FAKE_COUNT="$REVIEW_SIDE/.oos-calls" FAKE_REVIEW="$REVIEW_SIDE/review-oos.json" FAKE_REVIEW2="$REVIEW_SIDE/review-approve.json" FEATURE_LIVE_TEE=1 \
  bash "$REVIEW_SKILL/scripts/impl-review-loop.sh") > "$REVIEW_SIDE/run-oos.log" 2>&1
oos_rc=$?
set -e
[ "$oos_rc" = 2 ] || { tail -5 "$REVIEW_SIDE/run-oos.log" >&2; fail "원복 금지: OUT_OF_SCOPE_CHANGE 가 exit 2 로 끝나지 않음 (exit $oos_rc)"; }
[ "$(jq -r '.status' "$REVIEW_TARGET/.agent-work/state.json")" = FOREIGN_WORKTREE_CHANGE ] || fail "원복 금지: state.json 이 FOREIGN_WORKTREE_CHANGE 가 아님"
[ ! -f "$REVIEW_SIDE/.oos-calls.fixer" ] || fail "원복 금지: 범위 밖 변경인데 수정자가 호출됨"
[ "$(cat "$REVIEW_TARGET/src/b.txt")" = "$(printf 'user edit before feature\nworker edit')" ] || fail "원복 금지: b.txt 내용이 바뀜(보존돼야 함)"
status_after="$(cd "$REVIEW_TARGET" && git status --porcelain=v1 -- src/b.txt)"
[ "$status_after" = "$status_before" ] || fail "원복 금지: git status 가 바뀜 (전 '$status_before' → 후 '$status_after')"
grep -q 'src/b.txt' "$REVIEW_TARGET/.agent-work/reviews/impl-attempt-"*"/diff-round-01.patch" && fail "원복 금지: 범위 밖 파일(b.txt)이 리뷰 diff 에 포함됨"
echo "[OK] 11. 범위 밖 변경 → FOREIGN_WORKTREE_CHANGE, 수정자 미호출, 내용·index 보존, diff 범위 한정"

# ---------- 11b. 수정자가 index 를 바꾸면 결과 기준으로 중단 (자동 복구 없음) ----------
# 수정자 픽스처: FIX_CODE 이슈(a.txt)를 받고 b.txt 를 git add 한다 (index 조작)
printf 'user edit before feature\nworker edit\n' > "$REVIEW_TARGET/src/b.txt"
set +e
(cd "$REVIEW_TARGET" && FAKE_COUNT="$REVIEW_SIDE/.stage-calls" FAKE_FIX_CMD="git add src/b.txt" FAKE_REVIEW="$REVIEW_SIDE/review-fix.json" FAKE_REVIEW2="$REVIEW_SIDE/review-approve.json" FEATURE_LIVE_TEE=1 \
  bash "$REVIEW_SKILL/scripts/impl-review-loop.sh") > "$REVIEW_SIDE/run-stage.log" 2>&1
stage_rc=$?
set -e
[ "$stage_rc" = 1 ] || fail "index 검사: 수정자의 git add 가 중단(exit 1)으로 이어지지 않음 (exit $stage_rc)"
grep -q '수정자가 git index 를 변경함' "$REVIEW_SIDE/run-stage.log" || fail "index 검사: 중단 사유가 기록되지 않음"
# 수정자 세션도 attempt 단위. 이 사례의 attempt 번호는 리뷰 디렉터리에서 읽는다 (앞 사례들이 attempt 를 올렸을 수 있다)
stage_attempt="$(ls -d "$REVIEW_TARGET/.agent-work/reviews/impl-attempt-"* | sed 's/.*impl-attempt-//' | sort | tail -1)"
[ -f "$REVIEW_TARGET/.agent-work/.session-fixer-a$stage_attempt" ] || fail "세션 범위: 수정자 세션이 attempt 단위(.session-fixer-a$stage_attempt)가 아님 ($(find "$REVIEW_TARGET/.agent-work" -maxdepth 1 -name '*session*' -exec basename {} \; | paste -sd, -))"
[ ! -e "$REVIEW_TARGET/.agent-work/.session-fixer" ] || fail "세션 범위: 역할 전체를 잇는 .session-fixer 가 생성됨"
[ "$(cd "$REVIEW_TARGET" && git status --porcelain=v1 -- src/b.txt)" = "M  src/b.txt" ] || fail "index 검사: 중단 시 index 를 임의로 복구함(자동 복구 금지)"
(cd "$REVIEW_TARGET" && git restore --staged src/b.txt)   # 테스트 정리
echo "[OK] 11b. 수정자 index 변경 → 결과 기준 중단, 자동 복구 없음"

# ---------- 11c. index 변경 + CLI 실패 → CLI 실패보다 index 변경이 먼저 보고됨 (수정자 / 워커) ----------
# 11c-1 수정자: git add 후 exit 7
printf 'user edit before feature\nworker edit\n' > "$REVIEW_TARGET/src/b.txt"
set +e
(cd "$REVIEW_TARGET" && FAKE_COUNT="$REVIEW_SIDE/.stagefail-calls" FAKE_FIX_CMD="git add src/b.txt" FAKE_FIX_RC=7 FAKE_REVIEW="$REVIEW_SIDE/review-fix.json" FAKE_REVIEW2="$REVIEW_SIDE/review-approve.json" FEATURE_LIVE_TEE=1 \
  bash "$REVIEW_SKILL/scripts/impl-review-loop.sh") > "$REVIEW_SIDE/run-stagefail.log" 2>&1
stagefail_rc=$?
set -e
[ "$stagefail_rc" = 1 ] || fail "index 검사(수정자 실패 경로): exit 1 이 아님 ($stagefail_rc)"
grep -q '수정자가 git index 를 변경함' "$REVIEW_SIDE/run-stagefail.log" || fail "index 검사(수정자 실패 경로): CLI 가 실패해도 index 변경이 보고돼야 함"
grep -q 'claude 실행 실패' "$REVIEW_SIDE/run-stagefail.log" && fail "index 검사(수정자 실패 경로): index 변경보다 CLI 실패가 먼저 보고됨"
[ "$(cd "$REVIEW_TARGET" && git status --porcelain=v1 -- src/b.txt)" = "M  src/b.txt" ] || fail "index 검사(수정자 실패 경로): index 를 임의로 복구함"
(cd "$REVIEW_TARGET" && git restore --staged src/b.txt)
# 11c-2 워커: 가짜 codex 가 git add 후 (a) 정상 JSON + exit 0, (b) exit 7. 둘 다 러너가 index 변경으로 중단하고 복구하지 않는다
WIDX_TARGET="$SCRATCH/worker-index"; WIDX_SKILL="$WIDX_TARGET/.claude/skills/feature"; WIDX_SIDE="$SCRATCH/worker-index.side"; mkdir -p "$WIDX_SIDE"
git init -q "$WIDX_TARGET"; embedded_install "$WIDX_TARGET"; chmod -x "$WIDX_TARGET/feature-live"
mkdir -p "$WIDX_TARGET/src" "$WIDX_TARGET/.agent-work/reviews"
printf 'base\n' > "$WIDX_TARGET/src/w.txt"
(cd "$WIDX_TARGET" && git add -A && git -c user.email=t@t -c user.name=t commit -qm base)
sed -i.sedbak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"true\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"true\"|; s/^TEST_CMD=.*/TEST_CMD=\"true\"/; s/^LINT_CMD=.*/LINT_CMD=\"true\"/" "$WIDX_SKILL/config.sh" && rm -f "$WIDX_SKILL/config.sh.sedbak"
fake_contract "$WIDX_TARGET" src/w.txt
fake_projection "$WIDX_TARGET"
fake_consensus_pass "$WIDX_TARGET" design
fake_consensus_pass "$WIDX_TARGET" impl
printf '%s\n' \
  '#!/usr/bin/env bash' \
  'out=""; while [ "$#" -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; *) shift;; esac; done' \
  'printf "worker edit\n" >> src/w.txt; git add src/w.txt' \
  'printf '\''{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[]}'\'' > "$out"' \
  'exit "${FAKE_WORKER_RC:-0}"' \
  > "$WIDX_SIDE/fake-codex"
chmod +x "$WIDX_SIDE/fake-codex"
sed -i.sedbak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"true\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$WIDX_SIDE/fake-codex\"|; s/^TEST_CMD=.*/TEST_CMD=\"true\"/; s/^LINT_CMD=.*/LINT_CMD=\"true\"/; s/^WORKER_CLI=.*/WORKER_CLI=\"codex\"/" "$WIDX_SKILL/config.sh" && rm -f "$WIDX_SKILL/config.sh.sedbak"   # 워커 픽스처가 fake codex 이므로 모델 기본값과 무관하게 고정
for worker_rc_case in 0 7; do
  (cd "$WIDX_TARGET" && git restore --staged --worktree src/w.txt)
  printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' > "$WIDX_TARGET/.agent-work/run-state.json"
  set +e
  (cd "$WIDX_TARGET" && FAKE_WORKER_RC="$worker_rc_case" bash "$WIDX_SKILL/scripts/feature-run.sh") > "$WIDX_SIDE/run-$worker_rc_case.log" 2>&1
  widx_rc=$?
  set -e
  [ "$widx_rc" = 1 ] || fail "index 검사(워커, codex exit $worker_rc_case): 러너 종료 코드가 1 이 아님 ($widx_rc)"
  grep -q '워커가 git index 를 변경함' "$WIDX_SIDE/run-$worker_rc_case.log" || fail "index 검사(워커, codex exit $worker_rc_case): index 변경이 보고되지 않음"
  grep -q 'codex 워커 실행 실패' "$WIDX_SIDE/run-$worker_rc_case.log" && fail "index 검사(워커, codex exit $worker_rc_case): index 변경보다 CLI 실패가 먼저 보고됨"
  [ "$(cd "$WIDX_TARGET" && git status --porcelain=v1 -- src/w.txt)" = "M  src/w.txt" ] || fail "index 검사(워커, codex exit $worker_rc_case): index 를 임의로 복구함"
done
# assume-unchanged 플래그 변경도 지문에 잡힌다
idx_a="$(cd "$WIDX_TARGET" && bash -c 'source .claude/skills/feature/scripts/lib/bootstrap.sh; compute_index_fingerprint')"
(cd "$WIDX_TARGET" && git update-index --assume-unchanged src/w.txt)
idx_b="$(cd "$WIDX_TARGET" && bash -c 'source .claude/skills/feature/scripts/lib/bootstrap.sh; compute_index_fingerprint')"
(cd "$WIDX_TARGET" && git update-index --no-assume-unchanged src/w.txt)
[ "$idx_a" != "$idx_b" ] || fail "index 지문: assume-unchanged 플래그 변경이 지문에 반영되지 않음"
echo "[OK] 11c. index 변경 + CLI 실패 → index 변경 우선 보고 (수정자·워커), assume-unchanged 감지"

# ---------- 11d. verify 단계 worker-fix 가 기준선을 바꾼 뒤 verify 재진입 — 전역 가드가 DONE 을 막는다 ----------
# exact files 범위(src/w.txt)만 쓰므로 범위 밖 파일·기준선 변경은 승인 지문에 잡히지 않는다. 가드가 없으면 두 번째 실행에서
# 테스트만 통과하면 run_worker·리뷰 루프를 거치지 않고 DONE 이 된다.
VFIX_TARGET="$SCRATCH/verify-fix"; VFIX_SKILL="$VFIX_TARGET/.claude/skills/feature"; VFIX_SIDE="$SCRATCH/verify-fix.side"; mkdir -p "$VFIX_SIDE"
git init -q "$VFIX_TARGET"; embedded_install "$VFIX_TARGET"; chmod -x "$VFIX_TARGET/feature-live"
mkdir -p "$VFIX_TARGET/src" "$VFIX_TARGET/.agent-work/reviews"
printf 'base\n' > "$VFIX_TARGET/src/w.txt"; printf 'other\n' > "$VFIX_TARGET/src/other.txt"
(cd "$VFIX_TARGET" && git add -A && git -c user.email=t@t -c user.name=t commit -qm base)
# 테스트 더블: 호출 횟수를 기록하고 flag 파일이 있을 때만 통과
printf '%s\n' '#!/usr/bin/env bash' 'echo t >> "$VFIX_COUNT"' '[ -f "$VFIX_PASS_FLAG" ]' > "$VFIX_SIDE/test.sh"; chmod +x "$VFIX_SIDE/test.sh"
# 가짜 codex(worker-fix): 기준선을 빈 tree 로 바꾸고 범위 밖 파일 수정, DONE
printf '%s\n' \
  '#!/usr/bin/env bash' \
  'out=""; while [ "$#" -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; *) shift;; esac; done' \
  'printf "VFIX_WORKER_MARKER\n" >&2' \
  'printf "%s\n" 4b825dc642cb6eb9a060e54bf8d69288fbee4904 > .agent-work/worker-baseline.tree; echo tampered >> src/other.txt' \
  'printf '\''{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[]}'\'' > "$out"' \
  > "$VFIX_SIDE/fake-codex"
chmod +x "$VFIX_SIDE/fake-codex"
sed -i.sedbak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"true\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"true\"|; s|^TEST_CMD=.*|TEST_CMD=\"VFIX_COUNT=$VFIX_SIDE/test-calls VFIX_PASS_FLAG=$VFIX_SIDE/tests-pass bash $VFIX_SIDE/test.sh\"|; s/^LINT_CMD=.*/LINT_CMD=\"true\"/; s/^MAX_IMPL_ROUNDS=.*/MAX_IMPL_ROUNDS=0/; s/^REVIEWER_CLI=.*/REVIEWER_CLI=\"claude\"/; s/^WORKER_CLI=.*/WORKER_CLI=\"codex\"/" "$VFIX_SKILL/config.sh" && rm -f "$VFIX_SKILL/config.sh.sedbak"
fake_contract "$VFIX_TARGET" src/w.txt
fake_projection "$VFIX_TARGET"
fake_consensus_pass "$VFIX_TARGET" design
fake_consensus_pass "$VFIX_TARGET" impl
sed -i.sedbak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$REVIEW_SIDE/fake-claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$VFIX_SIDE/fake-codex\"|" "$VFIX_SKILL/config.sh" && rm -f "$VFIX_SKILL/config.sh.sedbak"
(cd "$VFIX_TARGET" && bash -c 'source .claude/skills/feature/scripts/lib/bootstrap.sh; snapshot_worktree_tree' > .agent-work/worker-baseline.tree)
cp "$VFIX_TARGET/.agent-work/worker-baseline.tree" "$VFIX_SIDE/baseline.keep"
cp "$VFIX_TARGET/.agent-work/feature-scope.json" "$VFIX_TARGET/.agent-work/feature-scope.lock.json"
printf 'worker change\n' >> "$VFIX_TARGET/src/w.txt"
printf '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[]}\n' > "$VFIX_TARGET/.agent-work/worker-result.json"
# 워커 단계가 끝난 상태(모든 unit 완료)의 구현 문맥 — fresh 세션의 verify worker-fix 는 이 파일 전문을 받는다
printf '{"version":1,"completed_units":[],"facts":[]}\n' > "$VFIX_TARGET/.agent-work/implementation-context.json"
printf '{"stage":"review","test_retries":0,"stale_count":0,"history":[]}\n' > "$VFIX_TARGET/.agent-work/run-state.json"
# 1차: 리뷰 APPROVE → verify 테스트 실패 → worker-fix 가 기준선 변조 → SCOPE_BASELINE_CHANGED (stage verify)
set +e
(cd "$VFIX_TARGET" && FAKE_REVIEW="$REVIEW_SIDE/review-approve.json" bash "$VFIX_SKILL/scripts/feature-run.sh") > "$VFIX_SIDE/run1.log" 2>&1
vfix_rc1=$?
set -e
[ "$vfix_rc1" = 2 ] || { tail -5 "$VFIX_SIDE/run1.log" >&2; fail "verify worker-fix 변조: 1차 종료 코드가 2 가 아님 ($vfix_rc1)"; }
[ "$(jq -r '.reason' "$VFIX_TARGET/.agent-work/run-state.json")" = SCOPE_BASELINE_CHANGED ] || fail "verify worker-fix 변조: 1차 reason 이 SCOPE_BASELINE_CHANGED 가 아님 ($(jq -r '.reason' "$VFIX_TARGET/.agent-work/run-state.json"))"
[ "$(jq -r '.stage' "$VFIX_TARGET/.agent-work/run-state.json")" = verify ] || fail "verify worker-fix 변조: 1차 stage 가 verify 가 아님"
[ "$(jq -r .active "$VFIX_TARGET/.agent-work/worker-baseline.guard.json")" = true ] || fail "verify worker-fix 변조: 가드가 기록되지 않음"
[ "$(wc -l < "$VFIX_SIDE/test-calls" | tr -d ' ')" = 1 ] || fail "verify worker-fix 변조: 1차 테스트 호출 횟수가 1 이 아님"
# 2차: 테스트는 통과하도록 바꾸고 기준선은 복구하지 않음 → 전역 가드가 exit 2, 테스트·codex 호출 0회, DONE 아님
touch "$VFIX_SIDE/tests-pass"
: > "$VFIX_TARGET/.agent-work/live.log"
set +e
(cd "$VFIX_TARGET" && FAKE_REVIEW="$REVIEW_SIDE/review-approve.json" bash "$VFIX_SKILL/scripts/feature-run.sh") > "$VFIX_SIDE/run2.log" 2>&1
vfix_rc2=$?
set -e
[ "$vfix_rc2" = 2 ] || { tail -5 "$VFIX_SIDE/run2.log" >&2; fail "verify 재진입: 기준선 미복구인데 종료 코드가 2 가 아님 ($vfix_rc2)"; }
[ "$(jq -r '.reason' "$VFIX_TARGET/.agent-work/run-state.json")" = SCOPE_BASELINE_CHANGED ] || fail "verify 재진입: reason 이 SCOPE_BASELINE_CHANGED 가 아님 ($(jq -r '.reason' "$VFIX_TARGET/.agent-work/run-state.json"))"
[ "$(jq -r '.status' "$VFIX_TARGET/.agent-work/run-state.json")" != DONE ] || fail "verify 재진입: 기준선 미복구인데 DONE 이 됨"
[ "$(wc -l < "$VFIX_SIDE/test-calls" | tr -d ' ')" = 1 ] || fail "verify 재진입: 기준선 미복구인데 테스트가 실행됨"
[ "$(ls "$VFIX_TARGET"/.agent-work/reviews/worker-*.log.stderr.log | wc -l | tr -d ' ')" = 1 ] || fail "verify 재진입: 기준선 미복구인데 codex 가 호출됨(worker 원문 로그가 늘어남)"
# 3차: 기준선 복구 → verify 재개, 테스트 통과, DONE, 가드 비활성화
cp "$VFIX_SIDE/baseline.keep" "$VFIX_TARGET/.agent-work/worker-baseline.tree"
set +e
(cd "$VFIX_TARGET" && FAKE_REVIEW="$REVIEW_SIDE/review-approve.json" bash "$VFIX_SKILL/scripts/feature-run.sh") > "$VFIX_SIDE/run3.log" 2>&1
vfix_rc3=$?
set -e
[ "$vfix_rc3" = 0 ] && [ "$(jq -r '.status' "$VFIX_TARGET/.agent-work/run-state.json")" = DONE ] || { tail -5 "$VFIX_SIDE/run3.log" >&2; fail "verify 재진입: 기준선 복구 후 DONE 에 이르지 못함 (rc $vfix_rc3, status $(jq -r '.status' "$VFIX_TARGET/.agent-work/run-state.json"))"; }
[ "$(wc -l < "$VFIX_SIDE/test-calls" | tr -d ' ')" = 2 ] || fail "verify 재진입: 복구 후 테스트가 다시 실행되지 않음"
[ "$(jq -r .active "$VFIX_TARGET/.agent-work/worker-baseline.guard.json")" = false ] || fail "verify 재진입: 복구 후 가드가 비활성화되지 않음"
[ "$(tail -1 "$VFIX_TARGET/src/other.txt")" = tampered ] || fail "verify 재진입: 범위 밖 변경이 원복됨(보존돼야 함)"
ref_hint_ok "$VFIX_SIDE/run1.log" 'NEED_USER(SCOPE_BASELINE_CHANGED)' exit-states-resume.md || fail "로딩 경로: NEED_USER(SCOPE_BASELINE_CHANGED) 반환에 references/exit-states-resume.md 안내가 없음"
ref_hint_ok "$VFIX_SIDE/run3.log" 'DONE' done-finalize.md || fail "로딩 경로: DONE 반환에 references/done-finalize.md 안내가 없음: $(grep 'SKILL REFERENCE' "$VFIX_SIDE/run3.log")"
echo "[OK] 11d. verify worker-fix 기준선 변조 → 미복구 재진입은 테스트·codex 0회로 재중단, 복구 후에만 DONE"

echo ""
echo "smoke-review-loop-scope 전부 통과"
