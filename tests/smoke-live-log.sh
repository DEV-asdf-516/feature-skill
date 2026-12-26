#!/usr/bin/env bash
# =============================================================
# 스모크: live.log 아카이브·중첩 tee 중복 방지와 feature-live 저장소별 단일 실행 lock. LLM CLI 호출 없음
# 파일 경로: tests/smoke-live-log.sh
# 사용법: bash tests/run-smokes.sh smoke-live-log
#   tests/embedded-install.sh 가 만든 프로젝트 사본에서 돈다. 공용 준비: tests/install-smoke-fixture.sh
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install-smoke-fixture.sh"

# ---------- 8. live.log 아카이브 + 중첩 tee 중복 방지 ----------
LOG_TARGET="$SCRATCH/logging"
LOG_SKILL="$LOG_TARGET/.claude/skills/feature"
git init -q "$LOG_TARGET"
embedded_install "$LOG_TARGET"
sed -i.sedbak 's|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND="legacy_cli"|; s/^CLAUDE_BIN=.*/CLAUDE_BIN="true"/' "$LOG_SKILL/config.sh" && rm -f "$LOG_SKILL/config.sh.sedbak"
sed -i.sedbak 's/^CODEX_BACKEND=.*/CODEX_BACKEND="legacy_exec"/; s/^CODEX_BIN=.*/CODEX_BIN="true"/' "$LOG_SKILL/config.sh" && rm -f "$LOG_SKILL/config.sh.sedbak"
sed -i.sedbak 's/^TEST_CMD=.*/TEST_CMD="true"/' "$LOG_SKILL/config.sh" && rm -f "$LOG_SKILL/config.sh.sedbak"
sed -i.sedbak 's/^LINT_CMD=.*/LINT_CMD="true"/' "$LOG_SKILL/config.sh" && rm -f "$LOG_SKILL/config.sh.sedbak"
# 워커 픽스처가 전부 가짜 codex(CODEX_BIN 교체)이므로 모델 기본값과 무관하게 codex 로 고정한다
sed -i.sedbak 's/^WORKER_CLI=.*/WORKER_CLI="codex"/' "$LOG_SKILL/config.sh" && rm -f "$LOG_SKILL/config.sh.sedbak"
chmod -x "$LOG_TARGET/feature-live"

mkdir -p "$LOG_TARGET/.agent-work"
printf '이전 피처 로그\n' > "$LOG_TARGET/.agent-work/live.log"
printf '이전 산출물\n' > "$LOG_TARGET/.agent-work/previous.txt"
set +e
(cd "$LOG_TARGET" && bash "$LOG_SKILL/scripts/feature-run.sh" --new --archive-as live-regression) >"$LOG_TARGET/.need-docs-design.out" 2>&1
new_rc=$?
set -e
[ "$new_rc" = 3 ] || fail "live.log 아카이브: 새 피처 초기화 종료 코드가 3이 아님 ($new_rc)"
# NEED_DOCS 반환은 conventions.md 본문을 출력하지 않는다(파일 유무와 무관) — 이 시점엔 파일도 없다
grep -q '\[PROJECT CONVENTIONS\]' "$LOG_TARGET/.need-docs-design.out" \
  && fail "NEED_DOCS conventions 주입: conventions.md 가 없는데 블록이 출력됨"
# 로딩 경로: 종료 상태마다 러너가 다음 행동 전에 읽을 참조 문서의 절대 경로를 알려 준다(파일이 실제로 있어야 한다)
ref_hint_ok "$LOG_TARGET/.need-docs-design.out" 'NEED_DOCS(DESIGN_MISSING)' phase0-design.md \
  || fail "로딩 경로: DESIGN_MISSING 반환에 references/phase0-design.md 안내가 없음: $(grep 'SKILL REFERENCE' "$LOG_TARGET/.need-docs-design.out")"
# 표식이 없는 상태(NEED_DOCS)는 줄 범위 없이 파일 전체를 가리킨다
grep '^\[SKILL REFERENCE\] NEED_DOCS(DESIGN_MISSING)' "$LOG_TARGET/.need-docs-design.out" | grep -q 'phase0-design\.md:L' \
  && fail "로딩 경로: DESIGN_MISSING 안내의 phase0-design.md 에 줄 범위가 붙음"

# Claude 부모는 같은 종료 코드를 받고 진행 원문은 live.log에 남는다.
rc=0
(cd "$LOG_TARGET" && CLAUDE_CODE_SESSION_ID=smoke-parent CLAUDE_PID="$$" bash "$LOG_SKILL/scripts/feature-run.sh") > "$SCRATCH/parent.out" 2>&1 || rc=$?
[ "$rc" = 3 ] && grep -q 'phase0-design.md:L.*Read offset=' "$SCRATCH/parent.out" &&
  [ "$(grep -c 'SKILL REFERENCE.*DESIGN_MISSING' "$SCRATCH/parent.out")" = 1 ] &&
  grep -q '^\[SKILL REFERENCE\].*phase0-design.md:L' "$LOG_TARGET/.agent-work/live.log" ||
    fail "부모용 DESIGN_MISSING 절·원문 로그·종료 코드 불일치"
for marker in '[WARN] unexpected' '[FAIL] bad' '[주의] check' 'Permission denied'; do
  { echo "$marker"; cat "$SCRATCH/parent.out"; } > "$SCRATCH/with-warning"
  LC_ALL=C awk -f "$LOG_SKILL/scripts/lib/parent-output.awk" "$SCRATCH/with-warning" | cmp -s - "$SCRATCH/with-warning" ||
    fail "부모용 출력이 경고를 숨김"
done
[ "$(cat "$LOG_TARGET/.agent-work/archive/live-regression/live.log")" = '이전 피처 로그' ] \
  || fail "live.log 아카이브: 이전 로그 내용이 보존되지 않음"
[ -f "$LOG_TARGET/.agent-work/archive/live-regression/previous.txt" ] \
  || fail "live.log 아카이브: 다른 이전 산출물과 같은 디렉터리에 보관되지 않음"
grep -q '이전 피처 로그' "$LOG_TARGET/.agent-work/live.log" \
  && fail "live.log 아카이브: 새 로그에 이전 로그가 계속 누적됨"

# 설계 계약: request.txt + stage DESIGN 초안 — 러너가 시작 때(G1) 수용하고 설계 합의를 돈다(구현 계약과 같은 unit spec 이라 design 절이 같다)
smoke_feature_id "$LOG_TARGET"
contract_fixture_design "$LOG_TARGET" "$SMOKE_FID" "01-all:src/x.txt:$SMOKE_TRUE_TEST" || fail "픽스처: 설계 계약 초안 작성 실패"
mkdir -p "$LOG_TARGET/.agent-work/reviews"
# 설계 검증자는 PASS 를 실제 -o 경로에 쓰는 가짜 codex 로 돈다(미리 깔아 둔 리뷰 파일은 이번 invocation 의 결과로 인정되지 않는다)
sed -i.sedbak "s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$FAKE_PASS_CODEX\"|" "$LOG_SKILL/config.sh" && rm -f "$LOG_SKILL/config.sh.sedbak"
set +e
printf 'SMOKE-CONV-RULE-1: 러너 NEED_DOCS 주입 확인용\n' > "$LOG_TARGET/conventions.md"
(cd "$LOG_TARGET" && FAKE_PASS_CONTRACT="$VALIDATOR_CONTRACT" bash "$LOG_SKILL/scripts/feature-run.sh") >"$LOG_TARGET/.need-docs-impl.out" 2>&1
resume_rc=$?
set -e
[ "$resume_rc" = 3 ] || fail "중첩 tee: 설계 합의 후 구현 문서 대기 종료 코드가 3이 아님 ($resume_rc)"
# 러너는 conventions.md 가 있어도 본문을 출력하지 않는다 — 오케스트레이터는 아래 [SKILL REFERENCE] 줄의 [CONVENTIONS] 경로를 Read 로 직접 읽는다(중복 전달 제거)
grep -q '\[PROJECT CONVENTIONS\]' "$LOG_TARGET/.need-docs-impl.out" \
  && fail "NEED_DOCS conventions: IMPL_DOCS_MISSING 출력에 [PROJECT CONVENTIONS] 본문 블록이 다시 출력됨"
grep -q 'SMOKE-CONV-RULE-1' "$LOG_TARGET/.need-docs-impl.out" \
  && fail "NEED_DOCS conventions: conventions.md 본문이 러너 출력에 들어감"
ref_hint_ok "$LOG_TARGET/.need-docs-impl.out" 'NEED_DOCS(IMPL_DOCS_MISSING)' impl-docs.md \
  || fail "로딩 경로: IMPL_DOCS_MISSING 반환에 references/impl-docs.md 안내가 없음: $(grep 'SKILL REFERENCE' "$LOG_TARGET/.need-docs-impl.out")"
# impl-docs.md 는 conventions 재대조·material decision 확인 절차를 phase0-design.md(3번·4번)에 위임한다 — 구현 문서 분기도 그 파일을 함께 안내해야 한다
ref_hint_ok "$LOG_TARGET/.need-docs-impl.out" 'NEED_DOCS(IMPL_DOCS_MISSING)' phase0-design.md \
  || fail "로딩 경로: IMPL_DOCS_MISSING 반환에 references/phase0-design.md(conventions 대조 절차) 안내가 없음: $(grep 'SKILL REFERENCE' "$LOG_TARGET/.need-docs-impl.out")"
# 출력을 head/grep 으로 줄여 읽어도 살아남는 [SKILL REFERENCE] 줄에 worktree conventions.md 경로와 직접 Read 지시가 있어야 한다(러너는 본문을 출력하지 않는다)
grep '^\[SKILL REFERENCE\] NEED_DOCS(IMPL_DOCS_MISSING)' "$LOG_TARGET/.need-docs-impl.out" | grep -Fq "[CONVENTIONS]" \
  || fail "로딩 경로: IMPL_DOCS_MISSING 의 [SKILL REFERENCE] 줄에 conventions.md 직접 Read 지시가 없음"
grep '^\[SKILL REFERENCE\] NEED_DOCS(IMPL_DOCS_MISSING)' "$LOG_TARGET/.need-docs-impl.out" | grep -Fq "/conventions.md" \
  || fail "로딩 경로: IMPL_DOCS_MISSING 의 [SKILL REFERENCE] 줄에 worktree conventions.md 경로가 없음"
# conventions.md 가 없던 DESIGN_MISSING 반환에는 그 지시가 붙지 않는다(없는 파일을 읽으라고 하지 않는다)
grep '^\[SKILL REFERENCE\] NEED_DOCS(DESIGN_MISSING)' "$LOG_TARGET/.need-docs-design.out" | grep -Fq "[CONVENTIONS]" \
  && fail "로딩 경로: conventions.md 가 없는데 DESIGN_MISSING 의 [SKILL REFERENCE] 줄에 Read 지시가 붙음"
consensus_start_count="$(grep -c 'consensus-loop design 시작' "$LOG_TARGET/.agent-work/live.log")"
[ "$consensus_start_count" = 1 ] \
  || fail "중첩 tee: consensus-loop 시작 로그가 ${consensus_start_count}회 기록됨 (1회여야 함)"

# 구현 시작 절차는 나머지 구현 문서 전체를 포함하지 않는다.
rc=0
(cd "$LOG_TARGET" && CLAUDE_CODE_SESSION_ID=smoke-parent CLAUDE_PID="$$" bash "$LOG_SKILL/scripts/feature-run.sh") > "$SCRATCH/parent-impl.out" 2>&1 || rc=$?
last="$(awk '/^## 구현 계약 작성 / {print NR-1; exit}' "$LOG_SKILL/references/impl-docs.md")"
[ "$rc" = 3 ] && [ -n "$last" ] &&
  grep -Eq "impl-docs.md:L[0-9]+-L$last .*Read offset=" "$SCRATCH/parent-impl.out" ||
  fail "부모용 구현 지침이 다음 절까지 포함됨"

: > "$LOG_TARGET/.agent-work/live.log"
set +e
(cd "$LOG_TARGET" && FEATURE_LIVE_TEE=1 bash "$LOG_SKILL/scripts/impl-review-loop.sh") \
  >> "$LOG_TARGET/.agent-work/live.log" 2>&1
set -e
impl_start_count="$(grep -c 'impl-review-loop 시작' "$LOG_TARGET/.agent-work/live.log")"
[ "$impl_start_count" = 1 ] \
  || fail "중첩 tee: impl-review-loop 시작 로그가 ${impl_start_count}회 기록됨 (1회여야 함)"

# 워커 원문 로그를 reviews/에 보존하면서 live.log에도 실시간 전달한다.
fake_contract "$LOG_TARGET" src/x.txt
fake_consensus_pass "$LOG_TARGET" impl
# 워커 원문: codex --json stdout 은 <raw>.events.jsonl, stderr 진단은 <raw>.stderr.log 에 분리 보존된다(live.log 로 tee 하지 않는다 — JSONL 보호).
# 가짜 codex 는 stderr 에 마커를 찍고 호출 횟수를 저장소 밖 카운터에 남긴다. UNDECIDED 는 doc-gap-resume.json(사용자 대기)을 남기므로 다음 사례 전에 치운다.
export FAKE_WORKER_COUNT="$SCRATCH/log-target.worker-calls"
clear_gap() { [ ! -f "$LOG_TARGET/.agent-work/doc-gap-resume.json" ] || mv "$LOG_TARGET/.agent-work/doc-gap-resume.json" "$SCRATCH/doc-gap-resume.$RANDOM$RANDOM.json"; }
FAKE_CODEX="$LOG_TARGET/fake-codex"
printf '%s\n' \
  '#!/usr/bin/env bash' \
  'set -e' \
  '# codex 세션 계약: exec resume --help / thread.started 첫 이벤트(재개면 같은 id)' \
  'RESUME_TID=""' \
  'if [ "$1" = exec ] && [ "$2" = resume ]; then' \
  '  [ "$3" = --help ] && { echo "usage: codex exec resume [--json] [--output-schema] [--output-last-message] [--sandbox]"; exit 0; }' \
  '  RESUME_TID="$3"' \
  'fi' \
  'printf "{\"type\":\"thread.started\",\"thread_id\":\"%s\"}\n" "${RESUME_TID:-mock-thread-$$}"' \
  'output_file=""' \
  'while [ "$#" -gt 0 ]; do' \
  '  case "$1" in -o) output_file="$2"; shift 2;; *) shift;; esac' \
  'done' \
  'printf "WORKER_STREAM_MARKER\\n" >&2; echo called >> "$FAKE_WORKER_COUNT"' \
  'if [ "${FAKE_TAMPER_BASELINE:-0}" = 1 ]; then printf "%s\\n" 4b825dc642cb6eb9a060e54bf8d69288fbee4904 > .agent-work/worker-baseline.tree; echo tampered >> src/existing-under-root.txt; fi' \
  'if [ "${FAKE_TAMPER_BOTH:-0}" = 1 ]; then printf "%s\\n" 4b825dc642cb6eb9a060e54bf8d69288fbee4904 > .agent-work/worker-baseline.tree; for m in .agent-work/feature-scope.json .agent-work/feature-scope.lock.json; do jq -c ".files += [\"src/z.txt\"]" "$m" > "$m.tmp" && mv "$m.tmp" "$m"; done; echo tampered-both >> src/existing-under-root.txt; fi' \
  'printf '\''{"status":"UNDECIDED","undecided":[{"kind":"'"'"'"$FAKE_KIND"'"'"'","location":"test","paths":["src/x.txt"],"decision_needed":"test decision","options":[]}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'\'' > "$output_file"' \
  > "$FAKE_CODEX"
chmod +x "$FAKE_CODEX"
sed -i.sedbak "s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$FAKE_CODEX\"|" "$LOG_SKILL/config.sh" && rm -f "$LOG_SKILL/config.sh.sedbak"
printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' \
  > "$LOG_TARGET/.agent-work/run-state.json"
: > "$LOG_TARGET/.agent-work/live.log"
set +e
(cd "$LOG_TARGET" && FAKE_KIND=USER_DECISION bash "$LOG_SKILL/scripts/feature-run.sh") >"$SCRATCH/need-user.out" 2>&1
worker_rc=$?
set -e
[ "$worker_rc" = 2 ] || fail "워커 스트리밍: USER_DECISION 종료 코드가 2가 아님 ($worker_rc)"
ref_hint_ok "$SCRATCH/need-user.out" 'NEED_USER(UNDECIDED)' exit-states-resume.md \
  || fail "로딩 경로: NEED_USER(UNDECIDED) 반환에 references/exit-states-resume.md 안내가 없음: $(grep 'SKILL REFERENCE' "$SCRATCH/need-user.out")"
# 절이 정해지는 반환은 그 절의 줄 범위를 함께 준다(파일 전체 대신 그 절)
grep '^\[SKILL REFERENCE\] NEED_USER(UNDECIDED)' "$SCRATCH/need-user.out" | grep -qE 'exit-states-resume\.md:L[0-9]+-L[0-9]+ \(### `UNDECIDED`' \
  || fail "로딩 경로: NEED_USER(UNDECIDED) 안내에 UNDECIDED 절 줄 범위가 없음: $(grep 'SKILL REFERENCE' "$SCRATCH/need-user.out")"
[ -f "$LOG_TARGET/.agent-work/worker-baseline.tree" ] || fail "워커 기준선: 러너가 worker-baseline.tree 를 기록하지 않음"
(cd "$LOG_TARGET" && git cat-file -e "$(cat .agent-work/worker-baseline.tree)") || fail "워커 기준선: tree 객체가 저장소에 없음"
worker_raw="$(ls "$LOG_TARGET"/.agent-work/units/01-all/worker-*.log.stderr.log | tail -1)"   # unit 워커 원문은 units/<id>/ 에 남는다
[ "$(grep -c 'WORKER_STREAM_MARKER' "$worker_raw")" = 1 ] \
  || fail "워커 원문: stderr 진단 로그에 출력이 정확히 1회 보존되지 않음"
[ -f "${worker_raw%.stderr.log}.events.jsonl" ] || fail "워커 원문: --json 이벤트 JSONL 이 stderr 와 분리 보존되지 않음"
grep -q 'WORKER_STREAM_MARKER' "${worker_raw%.stderr.log}.events.jsonl" && fail "워커 원문: stderr 가 이벤트 JSONL 에 섞임"
jq -e '.origin=="worker" and .unit_id=="01-all" and .next_step=="WAITING_USER" and .gaps[0].tag=="01-all#1"' "$LOG_TARGET/.agent-work/doc-gap-resume.json" >/dev/null \
  || fail "워커 USER_DECISION: doc-gap-resume.json(WAITING_USER) 이 기록되지 않음"
clear_gap
# DOC_GAP 만 있어도 impl 재합의(NEED_DOCS/APPROACH_GAP)가 아니라 USER_DECISION 과 같은 사용자 결정 경로(NEED_USER/UNDECIDED, stage doc-gap)다
printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' > "$LOG_TARGET/.agent-work/run-state.json"
: > "$FAKE_WORKER_COUNT"
set +e
(cd "$LOG_TARGET" && FAKE_KIND=DOC_GAP bash "$LOG_SKILL/scripts/feature-run.sh") >/dev/null 2>&1
docgap_rc=$?
set -e
[ "$docgap_rc" = 2 ] || fail "DOC_GAP: 종료 코드가 2(NEED_USER)가 아님 ($docgap_rc)"
[ "$(jq -r '.reason' "$LOG_TARGET/.agent-work/run-state.json")" = UNDECIDED ] || fail "DOC_GAP: reason 이 UNDECIDED 가 아님 ($(jq -r '.reason' "$LOG_TARGET/.agent-work/run-state.json"))"
[ "$(jq -r '.stage' "$LOG_TARGET/.agent-work/run-state.json")" = worker ] || fail "DOC_GAP: 재개 stage 가 worker 가 아님(impl 재합의로 되돌리면 안 됨)"
[ -s "$FAKE_WORKER_COUNT" ] || fail "DOC_GAP: 워커가 호출되지 않음"
[ "$(jq -r '.gaps[0].impact' "$LOG_TARGET/.agent-work/doc-gap-resume.json")" = DOC_GAP ] || fail "DOC_GAP: 체크포인트에 kind(진단 정보)가 남지 않음"
clear_gap
# 필수 워커 스킬 누락 → run_worker 가 실제로 중단하고(exit 1) 가짜 codex 를 부르지 않는다 (load_worker_rules 단독 호출로는 잡히지 않는 경로)
sed -i.sedbak 's/^WORKER_SKILLS=.*/WORKER_SKILLS=("missing-skill")/' "$LOG_SKILL/config.sh" && rm -f "$LOG_SKILL/config.sh.sedbak"
printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' > "$LOG_TARGET/.agent-work/run-state.json"
: > "$LOG_TARGET/.agent-work/live.log"; : > "$FAKE_WORKER_COUNT"
set +e
(cd "$LOG_TARGET" && FAKE_KIND=USER_DECISION bash "$LOG_SKILL/scripts/feature-run.sh") >/dev/null 2>&1
missing_skill_rc=$?
set -e
[ "$missing_skill_rc" = 1 ] || fail "필수 워커 스킬 누락: 러너 종료 코드가 1 이 아님 ($missing_skill_rc)"
grep -q "필수 워커 스킬 'missing-skill' 없음" "$LOG_TARGET/.agent-work/live.log" || fail "필수 워커 스킬 누락: 실패 사유가 기록되지 않음"
[ ! -s "$FAKE_WORKER_COUNT" ] || fail "필수 워커 스킬 누락: 워커(codex)가 호출됨"
sed -i.sedbak 's/^WORKER_SKILLS=.*/WORKER_SKILLS=()/' "$LOG_SKILL/config.sh" && rm -f "$LOG_SKILL/config.sh.sedbak"
# worker 단계 진입 시 원본 != lock → exit 2, run-state NEED_USER/SCOPE_MANIFEST_CHANGED, codex 호출 0 (set -e 아래 stop_need_user 도달 확인)
[ -f "$LOG_TARGET/.agent-work/feature-scope.lock.json" ] || fail "scope lock: 러너가 feature-scope.lock.json 을 확정하지 않음"
cp "$LOG_TARGET/.agent-work/feature-scope.json" "$LOG_TARGET/.agent-work/feature-scope.json.orig"
jq -c '.files += ["src/y.txt"]' "$LOG_TARGET/.agent-work/feature-scope.json.orig" > "$LOG_TARGET/.agent-work/feature-scope.json"
# projection 을 손으로 고친 상태(정본은 그대로) — lock 이 있으므로 러너는 재생성하지 않고 멈춘다
printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' > "$LOG_TARGET/.agent-work/run-state.json"
: > "$LOG_TARGET/.agent-work/live.log"; : > "$FAKE_WORKER_COUNT"
set +e
(cd "$LOG_TARGET" && FAKE_KIND=USER_DECISION bash "$LOG_SKILL/scripts/feature-run.sh") >/dev/null 2>&1
lock_mismatch_rc=$?
set -e
[ "$lock_mismatch_rc" = 2 ] || fail "scope lock 불일치: 러너 종료 코드가 2 가 아님 ($lock_mismatch_rc)"
[ "$(jq -r '.status' "$LOG_TARGET/.agent-work/run-state.json")" = NEED_USER ] || fail "scope lock 불일치: run-state status 가 NEED_USER 가 아님 ($(jq -r '.status' "$LOG_TARGET/.agent-work/run-state.json"))"
[ "$(jq -r '.reason' "$LOG_TARGET/.agent-work/run-state.json")" = SCOPE_MANIFEST_CHANGED ] || fail "scope lock 불일치: reason 이 SCOPE_MANIFEST_CHANGED 가 아님"
[ ! -s "$FAKE_WORKER_COUNT" ] || fail "scope lock 불일치: 워커(codex)가 호출됨"
cp "$LOG_TARGET/.agent-work/feature-scope.json.orig" "$LOG_TARGET/.agent-work/feature-scope.json"
# 워커가 worker-baseline.tree 를 빈 tree 로 바꾸고 new_file_roots 아래 기존 파일을 수정 → SCOPE_BASELINE_CHANGED, review 미진입, 원복 없음
# 준비: 기준선에 있는 root 아래 파일을 커밋하고, NEW_FILE_ROOT src/ 를 가진 구현 계약으로 바꾼 뒤 impl 체크포인트를 다시 만든다.
# 계약이 바뀌었으므로 옛 projection·lock 을 치운다(사용자가 범위 변경 뒤 하는 정리) — 러너가 워커 진입 때 새 정본에서 다시 만들고 lock 한다
mkdir -p "$LOG_TARGET/src" && echo "existing" > "$LOG_TARGET/src/existing-under-root.txt"
(cd "$LOG_TARGET" && git add src/existing-under-root.txt && git -c user.email=smoke@test -c user.name=smoke commit -qm "existing under root")
fake_contract "$LOG_TARGET" src/x.txt src/
rm -f "$LOG_TARGET/.agent-work/feature-scope.json" "$LOG_TARGET/.agent-work/feature-scope.lock.json" "$LOG_TARGET/.agent-work/implementation-units.json" "$LOG_TARGET/.agent-work/implementation-units.lock.json"
sed -i.sedbak "s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"true\"|" "$LOG_SKILL/config.sh" && rm -f "$LOG_SKILL/config.sh.sedbak"
fake_consensus_pass "$LOG_TARGET" impl
sed -i.sedbak "s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$FAKE_CODEX\"|" "$LOG_SKILL/config.sh" && rm -f "$LOG_SKILL/config.sh.sedbak"
(cd "$LOG_TARGET" && bash -c 'source .claude/skills/feature/scripts/lib/bootstrap.sh; snapshot_worktree_tree > .agent-work/worker-baseline.tree')   # 기준선에 existing-under-root.txt 포함
cp "$LOG_TARGET/.agent-work/worker-baseline.tree" "$LOG_TARGET/.agent-work/worker-baseline.tree.keep"
# 이전 하위 사례의 unit 시도 산출물(UNDECIDED 결과 + 옛 tree)을 치운다 — 위에서 파일을 커밋해 작업 트리가 그 시도와 달라졌고,
# 러너의 재개 판정은 그런 드리프트를 WORKER_OUTCOME_UNCERTAIN 으로 막는다(생산 동작). 이 하위 사례는 워커 진입 직후 시나리오를 새로 구성한다.
rm -rf "$LOG_TARGET/.agent-work/units" "$LOG_TARGET/.agent-work/implementation-context.json"
printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' > "$LOG_TARGET/.agent-work/run-state.json"
: > "$LOG_TARGET/.agent-work/live.log"
set +e
(cd "$LOG_TARGET" && FAKE_TAMPER_BASELINE=1 FAKE_KIND=USER_DECISION bash "$LOG_SKILL/scripts/feature-run.sh") >/dev/null 2>&1
tamper_rc=$?
set -e
[ "$tamper_rc" = 2 ] || fail "기준선 조작: 러너 종료 코드가 2 가 아님 ($tamper_rc)"
[ "$(jq -r '.reason' "$LOG_TARGET/.agent-work/run-state.json")" = SCOPE_BASELINE_CHANGED ] || fail "기준선 조작: reason 이 SCOPE_BASELINE_CHANGED 가 아님 ($(jq -r '.reason' "$LOG_TARGET/.agent-work/run-state.json"))"
[ "$(jq -r '.stage' "$LOG_TARGET/.agent-work/run-state.json")" = worker ] || fail "기준선 조작: review 단계로 진입함"
[ "$(tail -1 "$LOG_TARGET/src/existing-under-root.txt")" = tampered ] || fail "기준선 조작: 워커의 기존 파일 변경이 원복됨(보존돼야 함)"
[ "$(cat "$LOG_TARGET/.agent-work/worker-baseline.tree")" = 4b825dc642cb6eb9a060e54bf8d69288fbee4904 ] || fail "기준선 조작: 기준선 파일이 자동 복구됨(복구 금지)"
[ "$(jq -r .expected "$LOG_TARGET/.agent-work/worker-baseline.guard.json")" = "$(cat "$LOG_TARGET/.agent-work/worker-baseline.tree.keep")" ] || fail "기준선 조작: 가드 기대값이 원래 기준선이 아님"
# 복구 없이 같은 명령 재실행 → 다시 SCOPE_BASELINE_CHANGED, codex 호출 0회
: > "$LOG_TARGET/.agent-work/live.log"; : > "$FAKE_WORKER_COUNT"
set +e
(cd "$LOG_TARGET" && FAKE_KIND=USER_DECISION bash "$LOG_SKILL/scripts/feature-run.sh") >/dev/null 2>&1
tamper_rerun_rc=$?
set -e
[ "$tamper_rerun_rc" = 2 ] || fail "기준선 미복구 재실행: 종료 코드가 2 가 아님 ($tamper_rerun_rc)"
[ "$(jq -r '.reason' "$LOG_TARGET/.agent-work/run-state.json")" = SCOPE_BASELINE_CHANGED ] || fail "기준선 미복구 재실행: reason 이 SCOPE_BASELINE_CHANGED 가 아님"
[ ! -s "$FAKE_WORKER_COUNT" ] || fail "기준선 미복구 재실행: 워커(codex)가 호출됨"
# 원래 값으로 복구하면 워커가 재개된다 (가짜 워커는 USER_DECISION 을 내므로 exit 2 / UNDECIDED)
cp "$LOG_TARGET/.agent-work/worker-baseline.tree.keep" "$LOG_TARGET/.agent-work/worker-baseline.tree"
: > "$LOG_TARGET/.agent-work/live.log"; : > "$FAKE_WORKER_COUNT"
set +e
(cd "$LOG_TARGET" && FAKE_KIND=USER_DECISION bash "$LOG_SKILL/scripts/feature-run.sh") >/dev/null 2>&1
restored_rc=$?
set -e
[ "$restored_rc" = 2 ] && [ "$(jq -r '.reason' "$LOG_TARGET/.agent-work/run-state.json")" = UNDECIDED ] || fail "기준선 복구 후: 워커가 재개되지 않음 (rc $restored_rc, reason $(jq -r '.reason' "$LOG_TARGET/.agent-work/run-state.json"))"
[ -s "$FAKE_WORKER_COUNT" ] || fail "기준선 복구 후: 워커(codex)가 호출되지 않음"
[ "$(jq -r .active "$LOG_TARGET/.agent-work/worker-baseline.guard.json")" = false ] || fail "기준선 복구 후: 가드가 비활성화되지 않음"
clear_gap
# 복합 변경: 기준선 + manifest(원본·lock) 를 함께 바꾸면 SCOPE_MANIFEST_CHANGED 로 먼저 멈추더라도 가드가 남아야 한다
cp "$LOG_TARGET/.agent-work/feature-scope.json" "$LOG_TARGET/.agent-work/feature-scope.json.keep"
printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' > "$LOG_TARGET/.agent-work/run-state.json"
: > "$LOG_TARGET/.agent-work/live.log"
set +e
(cd "$LOG_TARGET" && FAKE_TAMPER_BOTH=1 FAKE_KIND=USER_DECISION bash "$LOG_SKILL/scripts/feature-run.sh") >/dev/null 2>&1
both_rc=$?
set -e
[ "$both_rc" = 2 ] || fail "복합 변조: 종료 코드가 2 가 아님 ($both_rc)"
[ "$(jq -r '.reason' "$LOG_TARGET/.agent-work/run-state.json")" = SCOPE_MANIFEST_CHANGED ] || fail "복합 변조: 첫 사유가 SCOPE_MANIFEST_CHANGED 가 아님 ($(jq -r '.reason' "$LOG_TARGET/.agent-work/run-state.json"))"
[ "$(jq -r .active "$LOG_TARGET/.agent-work/worker-baseline.guard.json")" = true ] || fail "복합 변조: manifest 사유로 먼저 멈췄는데 기준선 가드가 기록되지 않음"
# manifest 만 복구(원본·lock)하고 재실행 → SCOPE_BASELINE_CHANGED, codex 0회
cp "$LOG_TARGET/.agent-work/feature-scope.json.keep" "$LOG_TARGET/.agent-work/feature-scope.json"
cp "$LOG_TARGET/.agent-work/feature-scope.json.keep" "$LOG_TARGET/.agent-work/feature-scope.lock.json"
: > "$LOG_TARGET/.agent-work/live.log"; : > "$FAKE_WORKER_COUNT"
set +e
(cd "$LOG_TARGET" && FAKE_KIND=USER_DECISION bash "$LOG_SKILL/scripts/feature-run.sh") >/dev/null 2>&1
both_rerun_rc=$?
set -e
[ "$both_rerun_rc" = 2 ] && [ "$(jq -r '.reason' "$LOG_TARGET/.agent-work/run-state.json")" = SCOPE_BASELINE_CHANGED ] || fail "복합 변조: manifest 만 복구한 재실행이 막히지 않음 (rc $both_rerun_rc, reason $(jq -r '.reason' "$LOG_TARGET/.agent-work/run-state.json"))"
[ ! -s "$FAKE_WORKER_COUNT" ] || fail "복합 변조: 기준선 미복구 재실행에서 워커(codex)가 호출됨"
# 기준선까지 복구하면 재개
cp "$LOG_TARGET/.agent-work/worker-baseline.tree.keep" "$LOG_TARGET/.agent-work/worker-baseline.tree"
: > "$LOG_TARGET/.agent-work/live.log"; : > "$FAKE_WORKER_COUNT"
set +e
(cd "$LOG_TARGET" && FAKE_KIND=USER_DECISION bash "$LOG_SKILL/scripts/feature-run.sh") >/dev/null 2>&1
both_restored_rc=$?
set -e
[ "$both_restored_rc" = 2 ] && [ "$(jq -r '.reason' "$LOG_TARGET/.agent-work/run-state.json")" = UNDECIDED ] || fail "복합 변조 복구 후: 워커가 재개되지 않음 (rc $both_restored_rc, reason $(jq -r '.reason' "$LOG_TARGET/.agent-work/run-state.json"))"
[ -s "$FAKE_WORKER_COUNT" ] || fail "복합 변조 복구 후: 워커(codex)가 호출되지 않음"
clear_gap
echo "[OK] 8. live.log 아카이브 + 중첩 tee 중복 방지 + 워커 원문(events.jsonl/stderr.log 분리) + 워커 DOC_GAP/USER_DECISION → 사용자 결정 체크포인트 + 필수 워커 스킬 누락 시 워커 미실행 + scope lock 불일치 시 NEED_USER + 기준선 조작 시 SCOPE_BASELINE_CHANGED(미복구 재실행 재중단·복구 후 재개·복합 변조 시 가드 보존)"

# ---------- 9. feature-live 저장소별 단일 실행 lock ----------
chmod +x "$LOG_TARGET/feature-live"
: > "$LOG_TARGET/.agent-work/live.log"
"$LOG_TARGET/feature-live" >/dev/null 2>&1 &
viewer_pid=$!
for _ in $(seq 1 50); do
  [ -f "$LOG_TARGET/.agent-work/.feature-live.lock/viewer.pid" ] && break
  sleep 0.02
done
[ -f "$LOG_TARGET/.agent-work/.feature-live.lock/viewer.pid" ] \
  || fail "feature-live lock: viewer.pid가 생성되지 않음"
[ "$(cat "$LOG_TARGET/.agent-work/.feature-live.lock/viewer.pid")" = "$viewer_pid" ] \
  || fail "feature-live lock: 실제 뷰어 PID와 기록값이 다름"

duplicate_viewer_output="$("$LOG_TARGET/feature-live")"
grep -q '이미 실행 중' <<< "$duplicate_viewer_output" \
  || fail "feature-live lock: 두 번째 실행이 기존 뷰어를 감지하지 못함"
kill "$viewer_pid"
wait "$viewer_pid" 2>/dev/null || true
[ ! -e "$LOG_TARGET/.agent-work/.feature-live.lock" ] \
  || fail "feature-live lock: 뷰어 종료 후 lock이 정리되지 않음"

mkdir -p "$LOG_TARGET/.agent-work/.feature-live.lock"
printf '99999999\n' > "$LOG_TARGET/.agent-work/.feature-live.lock/viewer.pid"
"$LOG_TARGET/feature-live" >/dev/null 2>&1 &
replacement_viewer_pid=$!
for _ in $(seq 1 50); do
  replacement_recorded_pid="$(cat "$LOG_TARGET/.agent-work/.feature-live.lock/viewer.pid" 2>/dev/null || true)"
  [ "$replacement_recorded_pid" = "$replacement_viewer_pid" ] && break
  sleep 0.02
done
[ "$replacement_recorded_pid" = "$replacement_viewer_pid" ] \
  || fail "feature-live lock: stale lock을 회수하지 못함"
kill "$replacement_viewer_pid"
wait "$replacement_viewer_pid" 2>/dev/null || true
echo "[OK] 9. feature-live 저장소별 단일 실행 lock"

echo ""
echo "smoke-live-log 전부 통과"
