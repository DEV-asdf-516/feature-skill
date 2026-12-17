#!/usr/bin/env bash
# =============================================================
# 스모크: feature-skill watch — 등록된 프로젝트의 피처 worktree 발견(--json), 사용자 WORK_DIR 기록, 앱이 없을 때의 안내. 모델 호출·빌드 없음, 임시 홈·저장소
# 파일 경로: tests/smoke-watch-cli.sh
# 사용법: bash tests/run-smokes.sh smoke-watch-cli
#
# 사례:
#   V1. 저장소 밖에서 실행한 watch --json 이 네 피처 worktree(두 저장소의 같은 id, linked worktree 원본에서 만든 피처, 사본 배치, 실행 힌트·--work-dir 의 WORK_DIR)를
#       맞는 프로젝트 아래 한 번씩, 결속된 런타임(없으면 null)과 함께 낸다. 정리된 worktree 는 없고, 지워진·읽을 수 없는 프로젝트만 진단을 받는다
#   V2. 관찰은 읽기 전용이다 — config.sh 표식 없음, 모델 CLI 호출 0회, 저장소(무시된 파일·잠금·결정 원장 포함) 바이트 불변, 사본 배치의 관리 스크립트로 반복 실행해도 .runtime-gen-* 가 생기지 않는다
#       문구는 사유 코드의 고정 문구표에서 오고(모르는 코드는 일반 문구), 상세·질문·로그의 표식은 JSON 에 나오지 않는다
#   V3. 빈 --work-dir 는 실패하고 기록된 WORK_DIR 은 그대로다. 앱이 없으면 watch 는 빌드·설치 안내를 내고 exit 1
# =============================================================
set -u
unset FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_SKILL_DEBUG_HOOK FEATURE_SKILL_DEBUG_AT WORK_DIR CLAUDE_PID FEATURE_WATCH_NOW
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/runtime-fixture.sh"
source "$PROJECT_SRC/tests/shared-layout-fixture.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/smoke-watch-cli-XXXXXX")" && TMP="$(cd "$TMP" && pwd -P)" || exit 1
trap 'chmod 755 "$TMP/gone/unreadable" 2>/dev/null; shared_layout_remove "$TMP"' EXIT
shared_layout_home "$TMP/user" || exit 1
STORE="$FEATURE_SKILL_HOME"; REG="$STORE/watch/projects.json"; FW="$FEATURE_SMOKE_RUNTIME_DIR/feature-watch"
W="$TMP/work 공간"; OUT="$TMP/outside"; mkdir -p "$W" "$OUT" "$TMP/bin" "$TMP/gone"
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/out" ] || tail -30 "$TMP/out" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

export CALLS="$TMP/calls" MARKER="$TMP/config-ran"; : > "$CALLS"
for cli in claude codex cargo; do printf '#!/bin/sh\necho "%s $*" >> "$CALLS"\nexit 1\n' "$cli" > "$TMP/bin/$cli"; chmod +x "$TMP/bin/$cli"; done
printf '#!/bin/sh\necho "open $*" >> "%s/open-calls"\nexit 1\n' "$TMP" > "$TMP/bin/open"; chmod +x "$TMP/bin/open"
export PATH="$TMP/bin:$PATH"

shared_layout_repository "$TMP/source" || fail "소스 저장소 준비 실패"
shared_layout_manage "$TMP/source/.claude/skills/feature/scripts/feature-skill.sh" update --source "$TMP/source" --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" B > "$TMP/out" 2>&1 || fail "버전 B 설치 실패"

run_at() { # dir args… → RC, 출력 $TMP/out(stdout)·$TMP/err(stderr)
  local dir="$1"; shift
  RC=0; (cd "$dir" && shared_layout_manage "$STORE/bin/feature-skill" "$@") > "$TMP/out" 2> "$TMP/err" < /dev/null || RC=$?
}
repo() { # dir — 커밋 하나와 실행되면 표식을 남기는 config.sh
  mkdir -p "$1/.claude/feature" && git init -q -b main "$1" && printf 'touch "%s"\n' "$MARKER" > "$1/.claude/feature/config.sh" \
    && (cd "$1" && git add -A && git -c user.email=s@t -c user.name=s commit -qm init) || fail "저장소 준비 실패: $1"
}
feature() { # source tree id work-dir [runtime-id] — 그 원본에서 만든 피처 worktree 와 실제 형식의 기록
  git -C "$1" worktree add -q -b "feature/$3" "$2" || fail "worktree 실패: $2"
  mkdir -p "$2/$4" && jq -n --arg f "$3" --arg b "feature/$3" --arg w "$2" --arg s "$1" \
    '{version:1, feature:$f, branch:$b, worktree:$w, source_root:$s, main_root:$s, head:"0", snapshot_tree:null, bootstrap_tree:"0", mode:"snapshot", created_at:"2026-12-17T10:00:00+0900"}' > "$2/$4/feature.json" || fail "feature.json 실패"
  [ -z "${5:-}" ] || { mkdir -p "$2/.agent-work" && jq -n --arg id "$5" --arg o "$1" \
    '{version:1, runtime_id:$id, commit:("c-" + $id), manifest_sha256:("0" * 64), origin_root:$o, created_at:"2026-12-17T10:00:00+0900"}' > "$2/.agent-work/runtime.json"; } || fail "runtime.json 실패"
  printf '%s\n' '{"type":"USER_DECISION","scope":"impl","question":"MARKER-SECRET 질문","answer":"MARKER-SECRET 답"}' > "$2/$4/decisions.jsonl" \
    && mkdir -p "$2/$4/.runner.lock" && echo 999999 > "$2/$4/.runner.lock/pid" && echo "MARKER-SECRET 로그" > "$2/$4/live.log"
}
stopped() { # tree work-dir status reason — 실제 형식의 run-state.json(상세 문자열에 표식)
  jq -n --arg st "$3" --arg r "$4" '{version:1, stage:"worker", status:$st, reason:$r, detail:"MARKER-SECRET 상세", test_retries:0, stale_count:0, fast_check_retries:0,
    updated_at:"2026-12-17 10:05:00", history:[{stage:"worker", status:"RUNNING", reason:null, at:"2026-12-17 10:00:00"}, {stage:"worker", status:$st, reason:$r, at:"2026-12-17 10:05:00"}]}' \
    > "$1/$2/run-state.json" || fail "run-state.json 실패"
}

# ---- 준비: 세 저장소, 네 피처, 정리된 피처, 지워질·읽을 수 없을 프로젝트
A="$W/알파 저장소"; B="$W/beta"; C="$W/gamma"; L="$W/alpha linked"
repo "$A"; repo "$B"; repo "$C"
git -C "$A" worktree add -q -b side "$L" || fail "linked worktree 실패"
feature "$A" "$W/a-f1" f1 .agent-work rt-a
feature "$L" "$W/a-f3" f3 .agent-work rt-b
feature "$B" "$W/b-f1" f1 hint-work
feature "$C" "$W/c-f4" f4 user-work
feature "$C" "$W/c-f9" f9 .agent-work rt-a
git -C "$C" worktree remove --force "$W/c-f9" || fail "정리 실패"
stopped "$W/a-f1" .agent-work NEED_USER DOC_GAP_SCOPE_EXCEEDED
stopped "$W/a-f3" .agent-work NEED_USER BRAND_NEW_REASON
stopped "$W/b-f1" hint-work NEED_DOCS DESIGN_MISSING
stopped "$W/c-f4" user-work ENV_ERROR SOMETHING_UNKNOWN
bash "$PROJECT_SRC/tests/embedded-install.sh" "$B" > /dev/null || fail "사본 배치 설치 실패"
printf 'touch "%s"\n' "$MARKER" >> "$B/.claude/skills/feature/config.sh"
ln -s "$A" "$TMP/alpha-link"
repo "$TMP/gone/deleted"; repo "$TMP/gone/unreadable"
for p in "$A" "$TMP/alpha-link" "$B" "$C" "$TMP/gone/deleted" "$TMP/gone/unreadable"; do "$FW" register --via INIT --path "$p" > /dev/null || fail "등록 실패: $p"; done
"$FW" register --via RUN --worktree "$W/b-f1" --work-dir hint-work > /dev/null || fail "실행 힌트 등록 실패"
run_at "$OUT" watch --work-dir user-work --project "$C"
[ "$RC" = 0 ] || fail "watch --work-dir 실패(rc $RC): $(cat "$TMP/err")"
rm -rf "$TMP/gone/deleted"; chmod 000 "$TMP/gone/unreadable"

if stat -c %Y / >/dev/null 2>&1; then STAT=(-c '%Y %a %n'); else STAT=(-f '%m %Lp %N'); fi
digest() { (cd "$W" && { find . -exec stat "${STAT[@]}" {} + ; find . -type f -exec shasum -a 256 {} + ; } | LC_ALL=C sort | shasum -a 256); }
before="$(digest)"; reg_before="$(shasum < "$REG")"

# ===== V1 =====
run_at "$OUT" watch --json
[ "$RC" = 0 ] && [ ! -s "$TMP/err" ] && [ "$(grep -c . "$TMP/out")" = 1 ] && jq -e . "$TMP/out" > /dev/null || fail "V1: watch --json 이 JSON 한 줄·exit 0 이 아님(rc $RC): $(cat "$TMP/err")"
S="$TMP/out"
jq -e '.schema_version == 1 and (.observed_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}(Z|[+-][0-9]{2}:[0-9]{2})$")) and .home == $h' --arg h "$STORE" "$S" > /dev/null || fail "V1: 머리 필드가 다름: $(jq -c 'del(.projects, .features)' "$S")"
[ "$(jq -c '.features[0] | keys' "$S")" = '["attention","branch","category","feature_id","finished","key","label","native","progress","project_id","reason","runtime","stage","status","times","work_dir","worktree"]' ] \
  || fail "V1: 피처 필드가 계약과 다름: $(jq -c '.features[0] | keys' "$S")"
pid() { jq -r --arg p "$1" '.projects[] | select(.path == $p) | .id' "$S"; }
row() { jq -c --arg w "$1" '[.features[] | select(.worktree == $w) | [.project_id, .feature_id, .branch, .work_dir, (.runtime.runtime_id // null)]]' "$S"; }
[ "$(jq '.features | length' "$S")" = 4 ] && [ "$(jq '[.features[].key] | unique | length' "$S")" = 4 ] || fail "V1: 피처가 네 개 한 번씩이 아님: $(jq -c '[.features[].worktree]' "$S")"
[ "$(row "$W/a-f1")" = "[[\"$(pid "$A")\",\"f1\",\"feature/f1\",\".agent-work\",\"rt-a\"]]" ] || fail "V1: a-f1 이 다름: $(row "$W/a-f1")"
[ "$(row "$W/a-f3")" = "[[\"$(pid "$A")\",\"f3\",\"feature/f3\",\".agent-work\",\"rt-b\"]]" ] || fail "V1: linked 원본의 a-f3 이 다름: $(row "$W/a-f3")"
[ "$(row "$W/b-f1")" = "[[\"$(pid "$B")\",\"f1\",\"feature/f1\",\"hint-work\",null]]" ] || fail "V1: 사본 배치·실행 힌트의 b-f1 이 다름: $(row "$W/b-f1")"
[ "$(row "$W/c-f4")" = "[[\"$(pid "$C")\",\"f4\",\"feature/f4\",\"user-work\",null]]" ] || fail "V1: --work-dir 의 c-f4 가 다름: $(row "$W/c-f4")"
[ "$(row "$W/c-f9")" = "[]" ] || fail "V1: 정리된 worktree 가 보임"
[ "$(jq -c '[.projects[] | [.path, .status, [.diagnostics[].code]]]' "$S")" = "$(jq -nc --arg a "$A" --arg b "$B" --arg c "$C" --arg d "$TMP/gone/deleted" --arg u "$TMP/gone/unreadable" \
  '[[$a,"ACTIVE",[]],[$b,"ACTIVE",[]],[$c,"ACTIVE",[]],[$d,"ACTIVE",["PROJECT_PATH_MISSING"]],[$u,"ACTIVE",["PROJECT_UNREADABLE"]]]')" ] \
  || fail "V1: 프로젝트 목록·진단이 다름: $(jq -c '[.projects[] | [.path, [.diagnostics[].code]]]' "$S")"
label() { jq -r --arg w "$1" '.features[] | select(.worktree == $w) | [.category, .status, .reason, .label, .attention] | map(tostring) | join("|")' "$S"; }
[ "$(label "$W/a-f1")" = "ANSWER_NEEDED|NEED_USER|DOC_GAP_SCOPE_EXCEEDED|계약 범위 확인 필요|true" ] || fail "V1: 알려진 사유의 문구가 다름: $(label "$W/a-f1")"
[ "$(label "$W/a-f3")" = "ANSWER_NEEDED|NEED_USER|BRAND_NEW_REASON|답변 필요|true" ] || fail "V1: 모르는 사유가 일반 문구가 아님: $(label "$W/a-f3")"
[ "$(label "$W/b-f1")" = "DOCS_WAIT|NEED_DOCS|DESIGN_MISSING|문서 작업 대기|false" ] || fail "V1: NEED_DOCS 문구가 다름: $(label "$W/b-f1")"
[ "$(label "$W/c-f4")" = "ERROR|ENV_ERROR|SOMETHING_UNKNOWN|실행 환경 오류|true" ] || fail "V1: ENV_ERROR 문구가 다름: $(label "$W/c-f4")"
jq -e '[.features[] | .native, .progress, .finished] | all(. == null)' "$S" > /dev/null && jq -e '[.features[].times.total_elapsed_sec] | all(type == "number")' "$S" > /dev/null \
  || fail "V1: 없는 값이 null 이 아니거나 경과 시간이 없음"
! grep -q MARKER "$S" || fail "V1: 상세·질문·로그의 표식이 JSON 에 나왔다"
FEATURE_WATCH_NOW=2026-12-17T05:00:00Z run_at "$OUT" watch --json
[ "$RC" = 0 ] && [ "$(jq -r .observed_at "$TMP/out" | cut -c1-10)" = 2026-12-17 ] || fail "V1: FEATURE_WATCH_NOW 가 관찰 시각이 아님: $(jq -r .observed_at "$TMP/out")"
pass "V1: 저장소 밖의 watch --json 이 네 피처를 맞는 프로젝트 아래 한 번씩 런타임·WORK_DIR 과 함께 내고, 깨진 프로젝트만 진단을 받는다"

# ===== V2 =====
for _ in 1 2 3; do
  RC=0; (cd "$OUT" && bash "$B/.claude/skills/feature/scripts/feature-skill.sh" watch --json) > "$TMP/out" 2> "$TMP/err" < /dev/null || RC=$?
  [ "$RC" = 0 ] && [ "$(jq '.features | length' "$TMP/out")" = 4 ] || fail "V2: 사본 배치의 watch --json 실패(rc $RC): $(cat "$TMP/err")"
done
[ -z "$(find "$B/.claude/skills/feature" -maxdepth 1 -name '.runtime-gen-*')" ] || fail "V2: 사본 배치에 .runtime-gen-* 가 생김"
[ ! -e "$MARKER" ] || fail "V2: config.sh 가 실행됨"
[ ! -s "$CALLS" ] || fail "V2: 모델 CLI 가 불렸다: $(cat "$CALLS")"
[ "$(digest)" = "$before" ] && [ "$(shasum < "$REG")" = "$reg_before" ] || fail "V2: 관찰이 저장소나 등록 기록을 바꿈"
pass "V2: 관찰은 설정을 실행하지 않고 모델을 부르지 않으며 저장소·잠금·원장·등록 기록을 바꾸지 않는다, 사본 배치에 런타임 사본을 만들지 않는다"

# ===== V3 =====
run_at "$OUT" watch --work-dir "" --project "$C"
[ "$RC" != 0 ] && [ "$(jq -r --arg c "$C" '.projects[] | select(.path == $c) | .work_dir' "$REG")" = user-work ] || fail "V3: 빈 --work-dir 이 통과했거나 기록이 바뀜(rc $RC)"
run_at "$OUT" watch
[ "$RC" = 1 ] && grep -q 'cargo install tauri-cli --version ^2 --locked' "$TMP/err" && grep -q 'docs/feature-watch.md' "$TMP/err" \
  && grep -q 'open -b dev.feature-skill.watch' "$TMP/open-calls" || fail "V3: 앱이 없을 때 안내·exit 1 이 아님(rc $RC): $(cat "$TMP/err")"
pass "V3: 빈 --work-dir 는 실패하고 기록은 그대로, 앱이 없으면 빌드·설치 안내와 exit 1"
