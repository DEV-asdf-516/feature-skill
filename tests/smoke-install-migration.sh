#!/usr/bin/env bash
# =============================================================
# 스모크: 종전 설치(프로젝트 안의 스킬 사본)를 feature-skill init 이 공용 런타임용 프로젝트로 옮긴다. 모델 호출·빌드 없음, 임시 홈·저장소·소스 저장소
# 파일 경로: tests/smoke-install-migration.sh
# 사용법: bash tests/run-smokes.sh smoke-install-migration
#
# 종전 설치는 임시 소스 저장소의 커밋 A 를 tests/embedded-install.sh 로 복사한 것이고, 기본 버전은 그 뒤의 커밋 B 다. 이관을 막는 피처는 그 사본의 러너가 실제로 시작한 것이다.
# 실패와 중단은 FEATURE_SKILL_DEBUG_AT 지점의 FEATURE_SKILL_DEBUG_HOOK 으로 만든다.
# 사례:
#   M1. 이전 설치에 없는 Watch 질문 훅도 목적 버전에서 가져온다. 고친 관리 파일이 있으면 목록을 내고 멈춘다(아무것도 바꾸지 않음). --plan 은 계획만. --replace-modified 로 옮기면 사용자 파일·설정·등록·index·HEAD 가 그대로이고,
#       옛 파일은 전부 프로젝트나 보관 위치에 있고, 옛 스크립트 경로가 맞는 버전에 닿고, 두 번째 init 은 아무것도 쓰지 않는다
#   M2. 위치에 따라 값이 달라지는 설정·새 위치에서 읽지 못하는 설정·런타임 코드가 든 설정은 이름을 대며 멈춘다. 위치로 찾지만 값이 같은 설정은 옮긴다
#   M3. 실행 중·미수용·확정되지 않은 호출·끝나지 않은 실행·반영 전 DONE·버려진 피처·읽을 수 없는 기록은 exit 2 로 미룬다. 어떤 옵션도 풀지 않고, 종전 설치로 이어 갈 수 있고,
#       피처를 마치거나 worktree 를 지운 뒤에만 옮긴다
#   M4. 모든 단계의 실패는 종전 설치로 되돌리고, 모든 단계의 강제 종료는 status 가 알리고 entry 가 거부하며 init 한 번으로 끝난다. 최종 검사 실패·동시 init 도 종전 설치를 지킨다.
#       이관이 놓은 뒤에 사용자가 고친 파일은 되돌리면서 지우지 않는다(막고 알린 뒤, 그 파일을 치우면 이어서 되돌린다)
#   M6. 종전 러너와의 경계: 조사 뒤·잠금 전에 시작한 러너는 보류(exit 2), 잠금 뒤에 시작하는 새 피처는 종전 러너가 거부하고 이관은 끝난다,
#       첫 조사 뒤에 생긴 worktree 는 상태가 없어도 옮기기 전이면 보류, 옮긴 뒤면 되돌리고, 중단된 이관의 복구도 러너가 잠금을 쥐고 있으면 하지 않는다
#   M5. 일부만 있는 설치·다른 WORK_DIR·linked worktree 의 사본·이미 공용인 프로젝트에 남은 사본, 설정 없는 호환 진입점
# 분할: 아래 묶음마다 run-smokes 의 작业 하나(tests/case-select.sh). M4 의 지점 행렬(지점마다 일반 실패·강제 종료, 기대 2 × (S + 4) 건)은 지점 순서로 네 몫(M4P1~M4P4)으로 나눠
#   공통 대기열에서 돈다. 각 몫은 정상 이관(S 를 정하는 기준)을 스스로 다시 만들고, 지점·유형별 결과 기록이 그 몫의 기대 집합과 정확히 같아야 통과다.
#   직접 실행(사례 선택 없음)은 네 몫을 동시에 돌린 뒤 전체 2 × (S + 4) 건을 대조한다.
#   묶음마다 준비(버전 A·B 설치, 종전 설치 기준)를 다시 하므로 짧은 사례(M1~M3, M6·M5)는 한 묶음으로 둔다.
# smoke-shards: M1 M2 M3 | M4 | M4P1 | M4P2 | M4P3 | M4P4 | M6 M5
# =============================================================
set -u
unset FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_SKILL_DEBUG_HOOK FEATURE_SKILL_DEBUG_AT FEATURE_WORKTREE_PARENT FEATURE_BRANCH_PREFIX WORK_DIR CLAUDE_PID CLAUDE_PROJECT_DIR CLAUDE_CODE_SESSION_ID NTFY_TOPIC NTFY_URL NTFY_TOKEN
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/case-select.sh"
source "$PROJECT_SRC/tests/runtime-fixture.sh"
source "$PROJECT_SRC/tests/shared-layout-fixture.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/smoke-install-migration-XXXXXX")" && TMP="$(cd "$TMP" && pwd -P)" || exit 1
trap 'kill $(jobs -p) 2>/dev/null; shared_layout_remove "$TMP"' EXIT
shared_layout_home "$TMP/user" || exit 1
STORE="$FEATURE_SKILL_HOME"; SOURCE="$TMP/source"; W="$TMP/work"; LAUNCHER="$STORE/bin/feature-skill"; OUT="$TMP/out"; mkdir -p "$W" "$TMP/bin"
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$OUT" ] || tail -30 "$OUT" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

export CALLS="$TMP/calls"; : > "$CALLS"
for cli in claude codex cargo; do printf '#!/bin/sh\necho "%s $*" >> "$CALLS"\nexit 1\n' "$cli" > "$TMP/bin/$cli"; chmod +x "$TMP/bin/$cli"; done
export PATH="$TMP/bin:$PATH"

shared_layout_repository "$SOURCE" || fail "소스 저장소 준비 실패"
for ref in A B; do
  (shared_layout_manage "$SOURCE/.claude/skills/feature/scripts/feature-skill.sh" update --source "$SOURCE" --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" "$ref") > "$OUT" 2>&1 || fail "버전 $ref 설치 실패"
done
VB="$(readlink "$STORE/current")"; VB="${VB##*/}"; VERSION="$STORE/versions/$VB"; TEMPLATE="$VERSION/templates/project"
mkdir "$TMP/tree-a" && git -C "$SOURCE" archive A | tar -xf - -C "$TMP/tree-a" || fail "커밋 A 의 트리 준비 실패"
SKILL=.claude/skills/feature; OLD_CONFIG=$SKILL/config.sh; CONFIG=.claude/feature/config.sh; JOURNAL=.agent-work/migration.json
WATCH_QUESTION_HOOK=.claude/hooks/feature_watch_question.sh

save() { git -C "$1" add -A && git -C "$1" -c user.email=smoke@test -c user.name=smoke commit -qm "$2"; } # dir message
run_at() { # dir args… → RC, 출력 $OUT
  local dir="$1"; shift
  RC=0; (cd "$dir" && shared_layout_manage "$LAUNCHER" "$@") > "$OUT" 2>&1 < /dev/null || RC=$?
}
if stat -c %Y / >/dev/null 2>&1; then STAT=(-c '%Y %a %n'); MODE=(-c '%a %n'); else STAT=(-f '%m %Lp %N'); MODE=(-f '%Lp %N'); fi
digest() { (cd "$1" && { find . -exec stat "${STAT[@]}" {} + ; find . -type f -exec shasum -a 256 {} + ; } | LC_ALL=C sort) | shasum -a 256; } # dir → 목록·권한·시각·내용(.git 포함)
tree_digest() { (cd "$1" && { find . -name .git -prune -o -exec stat "${MODE[@]}" {} + ; find . -name .git -prune -o -type f -exec shasum -a 256 {} + ; } | LC_ALL=C sort) | shasum -a 256; } # 시각을 뺀 목록·권한·내용
sums() { (cd "$1" && find . \( -name .git -o -name .agent-work \) -prune -o -type f -exec shasum -a 256 {} +) | LC_ALL=C sort; } # dir → "<sha>  ./<경로>"
refused() { # label dir rc 문구 args… — 그 종료 코드·문구이고 아무것도 바뀌지 않는다
  local label="$1" dir="$2" rc="$3" text="$4" before; shift 4
  before="$(digest "$dir")"; run_at "$dir" "$@"
  [ "$RC" = "$rc" ] && grep -qF -- "$text" "$OUT" || fail "$label: exit $rc · '$text' 가 아님(rc $RC)"
  [ "$(digest "$dir")" = "$before" ] || fail "$label: 멈췄는데 프로젝트가 바뀜"
}
healthy() { # label dir — 공용 프로젝트이고 불일치가 없다
  run_at "$2" status --json
  [ "$RC" = 0 ] && [ "$(jq -r .project.layout "$OUT")" = shared ] && [ ! -e "$2/$JOURNAL" ] && [ ! -e "$2/.agent-work/migration-staging" ] || fail "$1: 이관 뒤의 status 가 깨끗하지 않음(rc $RC)"
}
entry_embedded() { # label dir
  run_at "$2" entry --feature any
  [ "$RC" = 0 ] && grep -qx "skill_dir=$2/$SKILL" "$OUT" && grep -qx 'layout=embedded' "$OUT" || fail "$1: entry 가 프로젝트 사본을 내지 않음(rc $RC)"
}
old_runner() { # dir args… → RC, $OUT. 프로젝트 사본(또는 그 자리의 호환 진입점)의 러너
  local dir="$1"; shift
  RC=0; (cd "$dir" && bash $SKILL/scripts/feature-run.sh "$@") > "$OUT" 2>&1 < /dev/null || RC=$?
}

# 임시 소스의 작업 트리에만 표식을 둬서, 같은 저장소의 링크가 HEAD 템플릿을 썼는지 구별한다.
SAME_SOURCE="$TMP/source-alias"
mkdir -p "$SOURCE/tests" && cp "$PROJECT_SRC/tests/"{embedded-install,runtime-fixture,config-fixture}.sh "$SOURCE/tests/" \
  && ln -s "$SOURCE" "$SAME_SOURCE" && git -C "$SOURCE" show "HEAD:$OLD_CONFIG" > "$TMP/same-template" \
  && printf '%s\n' 'LOCAL_FIXTURE_MARKER=not-a-template' >> "$SOURCE/$OLD_CONFIG" || fail "소스 링크 준비 실패"
SAME_TARGET="$TMP/alias-target"; git init -q -b main "$SAME_TARGET" \
  && bash "$SOURCE/tests/embedded-install.sh" "$SAME_TARGET" "$SAME_SOURCE" > "$OUT" 2>&1 \
  && cmp -s "$TMP/same-template" "$SAME_TARGET/$OLD_CONFIG" || fail "같은 소스의 링크 경로는 HEAD 설정 템플릿을 써야 함"
cp "$TMP/same-template" "$SOURCE/$OLD_CONFIG" || fail "임시 소스 설정 복구 실패"
BASE="$TMP/base"; git init -q -b main "$BASE" && bash "$PROJECT_SRC/tests/embedded-install.sh" "$BASE" "$TMP/tree-a" > "$OUT" 2>&1 || fail "종전 설치 준비 실패"
for pair in TEST_CMD=true LINT_CMD=true CODEX_BACKEND=legacy_exec; do config_fixture_set "$BASE/$OLD_CONFIG" "${pair%%=*}" "${pair#*=}"; done
echo base > "$BASE/base.txt"; echo '# 컨벤션' > "$BASE/conventions.md"; save "$BASE" baseline || fail "종전 설치 커밋 실패"
project() { cp -Rp "$BASE" "$W/$1" && P="$W/$1" && git -C "$P" update-index -q --refresh || fail "프로젝트 $1 준비 실패"; } # name → P

# 여러 사례가 쓰는 도우미(묶음으로 나눠 돌아도 있어야 한다)
held() { # label 피처 문구 — 어떤 옵션으로도 exit 2 이고 아무것도 바뀌지 않으며 entry 는 프로젝트 사본을 낸다
  local args
  for args in "init" "init --replace-modified" "init --plan"; do
    # shellcheck disable=SC2086 # 인자 문자열을 나눈다
    refused "M3($1: $args)" "$P" 2 "$3" $args
    grep -q 'MIGRATION_HELD' "$OUT" && grep -qF -- "  - $2 (" "$OUT" && grep -q '이어가기: cd ' "$OUT" || fail "M3($1): 피처 $2 와 이어 가는 명령을 알리지 않음"
  done
  entry_embedded "M3($1)" "$P"
}
reversed() { [ "$RC" = 1 ] && grep -q '종전 설치로 되돌렸다' "$OUT" && grep -qF -- "$2" "$OUT" && [ "$(tree_digest "$P")" = "$ORIGINAL" ] || fail "M4($1): '$2' 로 되돌리지 않음(rc $RC)"; } # label 문구
interrupted_at() { # point — 그 지점의 실패와 강제 종료. 몫끼리 동시에 돌 수 있어 출력과 프로젝트가 따로다. 끝낸 유형을 $M4_DONE 에 적는다
  local point="$1" OUT="$TMP/out-$1" P RC
  project "fail-$point"
  (export FEATURE_SKILL_DEBUG_AT="$point" FEATURE_SKILL_DEBUG_HOOK=false; run_at "$P" init; exit "$RC"); RC=$?
  if [ "$point" = migrate-checked ]; then
    [ "$RC" = 1 ] && grep -q '저널을 닫지 못했다' "$OUT" && [ -e "$P/$JOURNAL" ] || fail "M4($point 실패): 검사 뒤의 실패를 알리지 않음(rc $RC)"
    run_at "$P" init; [ "$RC" = 0 ] && grep -q '마지막 단계를 마쳤다' "$OUT" || fail "M4($point 실패): 다음 init 이 마무리하지 않음(rc $RC)"
    healthy "M4($point 실패)" "$P"
  else
    [ "$RC" = 1 ] && [ "$(tree_digest "$P")" = "$ORIGINAL" ] && [ "$(git -C "$P" ls-files -s | shasum)" = "$BASE_INDEX" ] || fail "M4($point 실패): exit 1 로 종전 설치가 그대로 돌아오지 않음(rc $RC)"
    entry_embedded "M4($point 실패)" "$P"
  fi
  echo "$point fail" >> "$M4_DONE"
  project "kill-$point"
  (export FEATURE_SKILL_DEBUG_AT="$point" FEATURE_SKILL_DEBUG_HOOK='kill -KILL $$'; run_at "$P" init; exit "$RC") 2>/dev/null; RC=$?
  [ "$RC" = 137 ] || fail "M4($point 종료): 강제 종료되지 않음(rc $RC)"
  if [ "$point" != migrate-stage ]; then
    run_at "$P" status --json; [ "$RC" = 2 ] && [ "$(jq -r .project.layout "$OUT")" = interrupted ] || fail "M4($point 종료): status 가 중단을 알리지 않음(rc $RC)"
    refused "M4($point 종료: entry)" "$P" 1 "MIGRATION_INTERRUPTED" entry --feature x
    refused "M4($point 종료: run)" "$P" 1 "MIGRATION_INTERRUPTED" run --feature x
    refused "M4($point 종료: 계획)" "$P" 0 "중단된 이관이 있다" init --plan
  else entry_embedded "M4($point 종료)" "$P"; fi
  run_at "$P" init
  [ "$RC" = 0 ] && grep -q '이미 준비된 프로젝트다' "$OUT" || fail "M4($point 종료): 다음 init 이 끝내지 못함(rc $RC)"
  healthy "M4($point 종료)" "$P"
  [ "$(ls -d "$P"/.agent-work/archive/embedded-install/* | wc -l | tr -d ' ')" = 1 ] && [ "$(sums "$P")" = "$STEPS_SUMS" ] || fail "M4($point 종료): 결과가 중단 없는 이관과 다름: $(ls "$P/.agent-work/archive/embedded-install") $(diff <(sums "$W/steps") <(sums "$P"))"
  echo "$point kill" >> "$M4_DONE"
}
# M4 기준: 정상 이관 한 번으로 지점 집합(S = migration.json 의 실제 단계 수)과 비교 기준을 정한다. 한 프로세스에서 한 번
M4_DONE="$TMP/m4-done"
m4_base() {
  [ -z "${STEPS:-}" ] || return 0
  project steps; run_at "$P" init; [ "$RC" = 0 ] || fail "M4: 기준 이관 실패(rc $RC)"
  STEPS="$(jq '.steps | length' "$P"/.agent-work/archive/embedded-install/*/migration.json)"; [ "$STEPS" -gt 10 ] || fail "M4: 단계 수가 이상함: $STEPS"
  STEPS_SUMS="$(sums "$W/steps")"   # 정상 이관의 결과 — 이 뒤로 $W/steps 는 아무도 바꾸지 않으므로 지점마다 다시 계산하지 않는다(대상 쪽은 매번 실제로 잰다)
  ORIGINAL="$(tree_digest "$BASE")"; BASE_INDEX="$(git -C "$BASE" ls-files -s | shasum)"
  M4_POINTS="migrate-stage migrate-journal $(seq -f 'migrate-step-%g' 1 "$STEPS") migrate-check migrate-checked"
  [ "$(printf '%s\n' $M4_POINTS | sort -u | grep -c .)" = "$((STEPS + 4))" ] || fail "M4: 지점 집합이 S + 4 개가 아님: $M4_POINTS"
}
m4_points_of() { # 몫(1~4) → 그 몫의 지점(지점 순서로 돌아가며 나눈다)
  local i=0 point
  for point in $M4_POINTS; do i=$((i + 1)); [ "$(( (i - 1) % 4 + 1 ))" != "$1" ] || echo "$point"; done
}
m4_part() { # 몫 — 그 몫의 지점을 차례로
  local point
  for point in $(m4_points_of "$1"); do interrupted_at "$point"; done
}
m4_check() { # 기록-파일 몫… — 기록이 그 몫들의 기대 집합(지점 × 실패·종료)과 정확히 같다(누락·중복·남의 지점 없이)
  local rec="$1" want got k; shift
  want="$(for k in "$@"; do m4_points_of "$k"; done | awk '{ print $0 " fail"; print $0 " kill" }' | LC_ALL=C sort)"
  got="$(LC_ALL=C sort "$rec" 2>/dev/null)"
  [ "$got" = "$want" ] || fail "M4 행렬(몫 $*): 지점·유형별 결과가 기대와 다름 — 누락 $(comm -23 <(echo "$want") <(echo "$got") | tr '\n' ',') 남는 것 $(comm -13 <(echo "$want") <(echo "$got") | tr '\n' ',')"
}
m4_check_strict() { # 몫… — 기록 대조 + 대조가 결과 하나의 누락·중복을 실제로 잡는지
  m4_check "$M4_DONE" "$@"
  sed 1d "$M4_DONE" > "$TMP/m4-missing"; { cat "$M4_DONE"; head -1 "$M4_DONE"; } > "$TMP/m4-dup"
  ! (m4_check "$TMP/m4-missing" "$@") 2>/dev/null && ! (m4_check "$TMP/m4-dup" "$@") 2>/dev/null || fail "M4 행렬: 결과 하나를 빼거나 겹쳐도 대조가 통과함"
}

if smoke_case M1; then
# ===== M1 =====
settings_of() { # dir runtime-dir [env…] — 실제 로더가 읽은 뒤의 값(설정 파일에 나오는 이름 전부). 줄이 없던 MAX_TEST_RETRIES 는 따로 본다
  local dir="$1" runtime="$2"; shift 2
  (cd "$dir" && env ${@+"$@"} bash -c 'source "$1/scripts/lib/bootstrap.sh" || exit 1; for name in $2; do declare -p "$name"; done' _ "$runtime" "$NAMES" 2>&1)
}
customized() { # name — 사용자 설정·파일이 있는 종전 설치. P 와 MODIFIED 를 정한다
  project "$1"
  grep -v '^MAX_TEST_RETRIES=' "$P/$OLD_CONFIG" > "$TMP/config" && cat "$TMP/config" > "$P/$OLD_CONFIG"
  printf '%s\n' 'NTFY_URL=""' 'CHECK_LEVEL="${CHECK_LEVEL:-quiet}"' 'CHECK_ROOT="$PROJECT_ROOT/checks"' 'CHECK_TEXT="한 줄' 'A=$CHECK_LEVEL `printf x` 둘째 \"줄\""' 'if [ -f "$PROJECT_ROOT/settings.local" ]; then source "$PROJECT_ROOT/settings.local"; fi' >> "$P/$OLD_CONFIG"
  echo 'CHECK_LOCAL="${CHECK_LOCAL:-here}"' > "$P/settings.local"
  mkdir -p "$P/$SKILL/specs/feature_001" "$P/$SKILL/notes" "$P/.claude/skills/mine"
  echo spec > "$P/$SKILL/specs/feature_001/design.md"; echo mine > "$P/$SKILL/notes/내 메모.txt"; echo local > "$P/$SKILL/references/team.local.md"; echo new > "$P/$OLD_CONFIG.new"
  echo '# 다른 스킬' > "$P/.claude/skills/mine/SKILL.md"; echo '# 고친 가드' >> "$P/.codex/hooks/worker_guard.sh"; echo '# 팀 규칙' >> "$P/.claude/hooks/core_rules.md"
  MODIFIED="$SKILL/prompts/$(ls "$P/$SKILL/prompts" | head -1)"; [ -f "$P/$MODIFIED" ] || MODIFIED="$SKILL/SKILL.md"
  echo '우리 팀의 변경' >> "$P/$MODIFIED"
}
NAMES="WORKER_MODEL TEST_CMD NTFY_URL WORKER_SKILLS CORE_RULES_FILE WORKER_SESSION_ROTATE_POLICY WORKER_SESSION_ROTATE_MIN_CALLS CHECK_LEVEL CHECK_ROOT CHECK_TEXT CHECK_LOCAL CLAUDE_BACKEND WORK_DIR"
for kind in tracked untracked; do
  customized "custom-$kind"
  rm "$P/$WATCH_QUESTION_HOOK" || fail "M1($kind): 질문 훅이 아직 없던 종전 설치 준비 실패"
  if [ "$kind" = tracked ]; then echo '#!/bin/sh' > "$P/$SKILL/scripts/my-lint.sh"; save "$P" custom || fail "M1: 준비 실패"
  else
    # 스킬과 훅을 git 이 모르는 설치: 저장소 이력 없이 다시 시작한다
    mv "$P/.git" "$TMP/untracked.git"; git init -q -b main "$P"; printf '.agent-work/\n.claude/\n.codex/\nfeature-live\n' > "$P/.gitignore"; save "$P" custom || fail "M1: 준비 실패"
  fi
  refused "M1($kind, 동의 없음)" "$P" 1 "         $P/$MODIFIED" init
  [ "$(grep -c "^         $P/" "$OUT")" = 1 ] && grep -q -- '--replace-modified' "$OUT" || fail "M1($kind): 고친 관리 파일 하나만 알리지 않음"
  refused "M1($kind, 계획)" "$P" 0 "고친 관리 파일(보관되고 더는 적용되지 않는다): $P/$MODIFIED" init --plan --replace-modified
  sed -n "s|^  만든다: $P/||p" "$OUT" | LC_ALL=C sort > "$TMP/planned"
  grep -qxF -- "$WATCH_QUESTION_HOOK" "$TMP/planned" || fail "M1($kind): 질문 훅이 이관 계획에 없음"
  sums "$P" > "$TMP/before"; plain="$(settings_of "$P" "$P/$SKILL")" && forced="$(settings_of "$P" "$P/$SKILL" CHECK_LEVEL=loud CHECK_LOCAL= WORKER_SESSION_ROTATE_MIN_CALLS=9 WORKER_MODEL=ignored)" || fail "M1($kind): 종전 설정 로드 실패: $plain"
  index="$(git -C "$P" ls-files -s | shasum)"; head="$(git -C "$P" rev-parse HEAD)"; branches="$(git -C "$P" for-each-ref)"
  run_at "$P" init --replace-modified
  [ "$RC" = 0 ] && grep -q '이관을 마쳤다' "$OUT" || fail "M1($kind): 이관 실패(rc $RC)"
  [ -x "$P/$WATCH_QUESTION_HOOK" ] && cmp -s "$P/$WATCH_QUESTION_HOOK" "$TEMPLATE/feature_watch_question.sh" \
    || fail "M1($kind): 목적 버전의 실행 가능한 질문 훅을 놓지 않음"
  ARCHIVE="$(ls -d "$P"/.agent-work/archive/embedded-install/*)"
  [ "$(wc -l <<< "$ARCHIVE")" -eq 1 ] && jq -e '.moved | length > 0' "$ARCHIVE/manifest.json" >/dev/null && [ -f "$ARCHIVE/migration.json" ] || fail "M1($kind): 보관 위치에 manifest 와 닫은 저널이 없음"
  sums "$P" > "$TMP/after"; sums "$ARCHIVE" > "$TMP/archived"
  LC_ALL=C sort -u "$TMP/after" "$TMP/archived" | LC_ALL=C comm -23 "$TMP/before" - > "$TMP/lost"; [ ! -s "$TMP/lost" ] || fail "M1($kind): 같은 경로·내용으로 남지 않은 옛 파일: $(cat "$TMP/lost")"
  for path in "$OLD_CONFIG" "$OLD_CONFIG.new" "$SKILL/specs/feature_001/design.md" "$SKILL/notes/내 메모.txt" "$SKILL/references/team.local.md" .claude/skills/mine/SKILL.md .claude/settings.json .codex/hooks.json \
      .codex/hooks/worker_guard.sh .claude/hooks/core_rules.md .claude/hooks/pre_bash_guard.sh conventions.md settings.local $([ "$kind" = untracked ] || echo "$SKILL/scripts/my-lint.sh"); do
    grep -F "  ./$path" "$TMP/before" | while IFS= read -r line; do grep -qxF -- "$line" "$TMP/after" || exit 1; done || fail "M1($kind): 사용자 파일이 바뀌었거나 옮겨짐: $path"
  done
  grep -qF "  ./$MODIFIED" "$TMP/archived" && ! grep -qF "  ./$MODIFIED" "$TMP/after" || fail "M1($kind): 고친 관리 파일이 보관되지 않음"
  cut -c67- "$TMP/after" | sed 's|^\./||' > "$TMP/paths"; while IFS= read -r path; do grep -qxF -- "$path" "$TMP/paths" || exit 1; done < "$TMP/planned" || fail "M1($kind): 계획한 파일이 만들어지지 않음"
  cmp -s "$P/$OLD_CONFIG" "$P/$CONFIG" || fail "M1($kind): 설정이 바이트 그대로 복사되지 않음"
  [ "$(settings_of "$P" "$VERSION")" = "$plain" ] && [ "$(settings_of "$P" "$VERSION" CHECK_LEVEL=loud CHECK_LOCAL= WORKER_SESSION_ROTATE_MIN_CALLS=9 WORKER_MODEL=ignored)" = "$forced" ] && [ "$plain" != "$forced" ] \
    || fail "M1($kind): 설정의 값이 이관 전과 다름"
  grep -q '^declare .* NTFY_URL=""$' <<< "$plain" || fail "M1($kind): 빈 값이 기본값으로 바뀜: $plain"
  line="$(NAMES=MAX_TEST_RETRIES; settings_of "$P" "$VERSION")"; [ "$line" = 'declare -- MAX_TEST_RETRIES="1"' ] || fail "M1($kind): 없는 줄에 버전 기본값이 쓰이지 않음: $line"
  [ "$(find "$P/.claude/skills" -name SKILL.md)" = "$P/.claude/skills/mine/SKILL.md" ] || fail "M1($kind): 공용 스킬과 겹치는 스킬 문서가 남음"
  [ "$(git -C "$P" ls-files -s | shasum)" = "$index" ] && [ "$(git -C "$P" rev-parse HEAD)" = "$head" ] && [ "$(git -C "$P" for-each-ref)" = "$branches" ] || fail "M1($kind): index·HEAD·브랜치가 바뀜"
  [ "$(ls "$P/.claude/agents" | grep -cE '^feature-[a-z]+-[0-9a-f]{12}\.md$')" = "$(ls "$BASE/.claude/agents" | wc -l | tr -d ' ')" ] && [ "$(ls "$P/.claude/agents" | wc -l)" -eq "$(ls "$BASE/.claude/agents" | wc -l)" ] \
    || fail "M1($kind): agent 정의가 버전의 것으로 바뀌지 않았거나 옛 정의가 남음: $(ls "$P/.claude/agents")"
  before="$(digest "$P")"; run_at "$P" init
  [ "$RC" = 0 ] && grep -q '이미 준비된 프로젝트다' "$OUT" && ! grep -q '이관' "$OUT" && [ "$(digest "$P")" = "$before" ] || fail "M1($kind): 두 번째 init 이 무언가를 바꿈(rc $RC)"
  healthy "M1($kind)" "$P"
done
P="$W/custom-tracked"
old_runner "$P" --feature m1
[ "$RC" = 3 ] && grep -q DESIGN_MISSING "$OUT" && [ "$(jq -r .runtime_id "$W/custom-tracked-feature-m1/.agent-work/runtime.json")" = "$VB" ] || fail "M1: 옛 러너 경로가 기본 버전으로 피처를 시작하지 않음(rc $RC)"
(shared_layout_manage "$LAUNCHER" rollback) > "$OUT" 2>&1 && [ "$(readlink "$STORE/current")" != "versions/$VB" ] || fail "M1: 기본 버전 전환 실패"
old_runner "$P" --feature m1; [ "$RC" = 3 ] && grep -q "$VERSION/references/" "$OUT" || fail "M1: 옛 러너 경로가 피처의 결속 버전으로 이어지지 않음(rc $RC)"
(shared_layout_manage "$LAUNCHER" rollback) > "$OUT" 2>&1 && [ "$(readlink "$STORE/current")" = "versions/$VB" ] || fail "M1: 기본 버전 복원 실패"
for name in feature-run feature-patch feature-recovery native-agent-bridge native-continuation codex-app-server runner-watch parent-usage compact-policy; do
  (cd "$P" && bash "$VERSION/scripts/$name.sh" --no-such-option) > "$TMP/want" 2>&1 < /dev/null; want=$?
  RC=0; (cd "$P" && "./$SKILL/scripts/$name.sh" --no-such-option) > "$OUT" 2>&1 < /dev/null || RC=$?
  [ "$RC" = "$want" ] && cmp -s "$OUT" "$TMP/want" || fail "M1: 옛 경로의 $name.sh 가 버전의 것과 다르게 끝남(rc $RC / $want)"
done
(cd / && exec "$P/feature-live") > "$OUT" 2>&1 < /dev/null &
viewer_job=$!
viewer_pid="$P/.agent-work/.feature-live.lock/viewer.pid"
# PID 가 먼저 기록된다. 대기 문구까지 보인 뒤에만 종료해 초기화 도중에 끊지 않는다.
for _ in $(seq 1 100); do
  if [ -s "$viewer_pid" ] && grep -q '대기 중' "$OUT"; then break; fi
  kill -0 "$viewer_job" 2>/dev/null || break
  sleep 0.1
done
[ -s "$viewer_pid" ] && [ "$(cat "$viewer_pid")" = "$viewer_job" ] && grep -q '대기 중' "$OUT" \
  || fail "M1: 저장소 밖에서 부른 feature-live 가 이 프로젝트를 보지 않음"
kill "$viewer_job" || fail "M1: 준비된 feature-live 를 끝내지 못함"
wait "$viewer_job" 2>/dev/null || :
# 손으로 고친 agent 정의도 고친 관리 파일이다
project agent-edit; AGENT=".claude/agents/$(ls "$P/.claude/agents" | head -1)"; echo "우리 팀의 지시" >> "$P/$AGENT"; save "$P" agent; cp "$P/$AGENT" "$TMP/agent.edited"
refused "M1(고친 agent 정의)" "$P" 1 "         $P/$AGENT" init; [ "$(grep -c "^         $P/" "$OUT")" = 1 ] || fail "M1: 고친 agent 정의 하나만 알리지 않음"
run_at "$P" init --replace-modified
[ "$RC" = 0 ] && [ ! -e "$P/$AGENT" ] && cmp -s "$(ls -d "$P"/.agent-work/archive/embedded-install/*)/$AGENT" "$TMP/agent.edited" || fail "M1: 고친 agent 정의를 보관하고 옮기지 못함(rc $RC)"
healthy "M1(고친 agent 정의)" "$P"; P="$W/custom-tracked"
pass "M1: 고친 관리 파일은 동의 뒤에만 보관되고, 사용자 파일·설정 값·등록·index·HEAD 는 그대로이고, 옛 경로가 결속 버전에 닿고, 두 번째 init 은 쓰지 않는다(추적·비추적 설치)"
smoke_case_done M1; fi

if smoke_case M2; then
# ===== M2 =====
project settings; cp "$P/$OLD_CONFIG" "$TMP/config"
echo 'TEAM=1' > "$P/$OLD_CONFIG.team"
{ cat "$TMP/config"; echo 'source "$(dirname "${BASH_SOURCE[0]}")/config.sh.team"'; } > "$P/$OLD_CONFIG"
refused "M2(옆 파일을 읽는 설정)" "$P" 1 "새 위치의 설정 파일을 읽지 못한다" init
for line in 'TOOLS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/tools"|TOOLS_DIR=' 'GUIDE="$FEATURE_SKILL_DIR/references/pitfalls.md"|GUIDE=' 'EXTRA="${EXTRA:+$FEATURE_SKILL_DIR}"|[환경에 EXTRA 이 있을 때]'; do
  { cat "$TMP/config"; echo "${line%|*}"; } > "$P/$OLD_CONFIG"
  refused "M2(${line%%=*})" "$P" 1 "${line##*|}" init
  grep -q '종전: ' "$OUT" && grep -q '새 위치: ' "$OUT" && grep -q '설정의 값이 새 위치' "$OUT" || fail "M2(${line%%=*}): 두 값을 알리지 않음"
done
grep -q "$P/$SKILL" <<< "$(: ; { cat "$TMP/config"; echo 'GUIDE="$FEATURE_SKILL_DIR/x"'; } > "$P/$OLD_CONFIG"; run_at "$P" init; cat "$OUT")" || fail "M2: 종전 값이 종전 런타임 디렉터리를 보이지 않음"
{ cat "$TMP/config"; echo "touch '$TMP/executed'"; echo 'render_prompt() { :; }'; } > "$P/$OLD_CONFIG"
refused "M2(런타임 코드)" "$P" 1 "render_prompt() { :; }" init
[ ! -e "$TMP/executed" ] && grep -q '런타임 소유 줄' "$OUT" || fail "M2: 런타임 코드가 든 설정을 실행했거나 이유를 알리지 않음"
{ cat "$TMP/config"; echo 'REPO_TOOLS="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)/tools"'; } > "$P/$OLD_CONFIG"
run_at "$P" init
[ "$RC" = 0 ] && healthy "M2(위치로 찾지만 같은 값)" "$P" || fail "M2: 새 위치에서도 값이 같은 설정을 거부함(rc $RC)"
pass "M2: 달라지는 값은 설정 이름과 두 값을, 런타임 코드는 그 줄을 알리며 실행·변경 없이 멈추고, 값이 같은 설정은 옮긴다"
smoke_case_done M2; fi

if smoke_case M3; then
# ===== M3 =====
project holds; STATE="$P/.agent-work"; mkdir -p "$STATE/native-agent"
sleep 600 & live=$!
mkdir "$STATE/.runner.lock"; echo "$live" > "$STATE/.runner.lock/pid"; held "실행 중인 러너" holds "러너가 실행 중이다(pid $live)"
mv "$STATE/.runner.lock/pid" "$TMP/pid"; held "소유자를 모르는 잠금" holds "러너 잠금의 소유자를 읽을 수 없다"; mv "$STATE/.runner.lock" "$TMP/held-lock"; kill "$live"; wait "$live" 2>/dev/null
echo '{"request_id": "native-1", "role": "WORKER"}' > "$STATE/native-agent/pending.json"; held "미수용 요청" holds "수용하지 않은 native 요청이 있다(WORKER native-1)"; mv "$STATE/native-agent/pending.json" "$TMP/pending"
for state in SEND_UNCONFIRMED RUNNING UNKNOWN RESULT_READY NEW_STATE; do
  echo "{\"state\": \"$state\"}" > "$STATE/.session-validator.codex-turn.json"; held "App Server $state" holds "결과가 확정되지 않은 Codex App Server 호출이 있다(상태 $state)"
done
echo '{"state": "ACCEPTED"}' > "$STATE/.session-validator.codex-turn.json"
# 새 위치의 설정이 이미 있어도 보류 중에는 종전 설치다
echo '{"status": "RUNNING"}' > "$STATE/run-state.json"; mkdir -p "$P/.claude/feature"; cp "$P/$OLD_CONFIG" "$P/$CONFIG"
held "새 설정이 이미 있는 보류" holds "끝나지 않은 실행이 있다(run-state: RUNNING)"
run_at "$P" status --json; [ "$(jq -r .project.layout "$OUT")" = embedded ] || fail "M3: 새 설정이 있는 보류 중의 설치를 공용으로 표시함(rc $RC)"
run_at "$P" run --no-such-option; grep -q "$STORE" "$OUT" && fail "M3: 새 설정이 있는 보류 중에 공용 버전의 러너가 돎"
mv "$P/.claude/feature" "$TMP/early-config"
for state in NEED_USER RUNNING; do echo "{\"status\": \"$state\"}" > "$STATE/run-state.json"; held "끝나지 않은 실행 $state" holds "끝나지 않은 실행이 있다(run-state: $state)"; done
echo '{' > "$STATE/run-state.json"; held "읽을 수 없는 상태" holds "끝나지 않은 실행이 있다(run-state: 읽을 수 없음)"
echo '{"status": "DONE"}' > "$STATE/run-state.json"
if [ "$(id -u)" != 0 ]; then
  chmod 000 "$STATE"; RC=0; run_at "$P" init; chmod 755 "$STATE"; [ "$RC" = 2 ] && grep -q '상태 디렉터리를 읽을 수 없다' "$OUT" || fail "M3: 읽을 수 없는 상태 디렉터리를 지나침(rc $RC)"
fi
cp "$P/$OLD_CONFIG" "$TMP/config"; echo 'return 3' >> "$P/$OLD_CONFIG"; refused "M3(조사 실패)" "$P" 2 "진행 중인 피처를 조사하지 못했다" init; cat "$TMP/config" > "$P/$OLD_CONFIG"

# 종전 설치의 러너가 시작한 피처: 하나는 DONE 까지, 하나는 시작만, 하나는 다른 브랜치·경로
old_runner "$P" --feature done; [ "$RC" = 3 ] || fail "M3: 종전 설치의 피처 시작 실패(rc $RC)"
old_runner "$P" --feature left; [ "$RC" = 3 ] || fail "M3: 종전 설치의 피처 시작 실패(rc $RC)"
old_runner "$P" --feature odd --branch topic/odd --worktree "$W/odd-tree"; [ "$RC" = 3 ] || fail "M3: 종전 설치의 피처 시작 실패(rc $RC)"
DONE_TREE="$W/holds-feature-done"; echo "피처의 변경" > "$DONE_TREE/new.txt"
(cd "$DONE_TREE" && source "$P/$SKILL/scripts/lib/bootstrap.sh" && compute_approval_fingerprint > "$WORK_DIR/approved.fingerprint") || fail "M3: 승인 지문 계산 실패"
jq -n '{version:1, stage:"done", status:"DONE", reason:null, detail:"smoke", test_retries:0, stale_count:0, updated_at:"", history:[]}' > "$DONE_TREE/.agent-work/run-state.json"
trees="$(digest "$DONE_TREE") $(digest "$W/holds-feature-left") $(digest "$W/odd-tree")"
held "반영 전 DONE" "done" "정리하지 않은 피처 worktree 다(run-state: DONE)"; held "버려진 피처" left "(run-state: NEED_DOCS)"; held "다른 브랜치·경로" odd "--feature odd --branch topic/odd --worktree $W/odd-tree"
[ "$(digest "$DONE_TREE") $(digest "$W/holds-feature-left") $(digest "$W/odd-tree")" = "$trees" ] || fail "M3: 조사가 피처 worktree 를 바꿈"
refused "M3(피처 worktree 안의 init)" "$DONE_TREE" 2 "MIGRATION_HELD" init
refused "M3(목록)" "$P" 2 MIGRATION_HELD init; [ "$(grep -c '^  - ' "$OUT")" = 3 ] || fail "M3: 막는 피처가 정확히 셋이 아님"
run_at "$P" run --feature left; [ "$RC" = 3 ] && [ ! -e "$W/holds-feature-left/.agent-work/runtime.json" ] || fail "M3: 보류 중에 종전 설치의 러너로 이어지지 않음(rc $RC)"
old_runner "$P" --feature fresh; [ "$RC" = 3 ] && [ ! -e "$W/holds-feature-fresh/.agent-work/runtime.json" ] || fail "M3: 보류 중에 새 피처를 종전 설치로 시작하지 못함(rc $RC)"
old_runner "$P" --feature "done" --finalize; [ "$RC" = 0 ] && [ ! -e "$DONE_TREE" ] && [ -f "$P/new.txt" ] || fail "M3: 종전 설치의 finalize 실패(rc $RC)"
# 종전 설치는 환경의 FEATURE_ORIGIN_ROOT 와 무관하게 자기 실행 루트의 archive 를 읽는다
for mode in --cost-report --finalize-diagnose; do
  RC=0; (cd "$P" && FEATURE_ORIGIN_ROOT="$W" bash $SKILL/scripts/feature-run.sh --feature "done" $mode) > "$OUT" 2>&1 < /dev/null || RC=$?
  [ "$RC" = 0 ] || fail "M3: 종전 설치의 $mode 가 자기 archive 를 읽지 못함(rc $RC)"
done
refused "M3(하나를 마친 뒤)" "$P" 2 "  - left (" init; ! grep -q '  - done (' "$OUT" || fail "M3: 반영한 피처가 여전히 막음"
for tree in holds-feature-left holds-feature-fresh odd-tree; do git -C "$P" worktree remove --force "$W/$tree" || fail "M3: worktree 정리 실패"; done
run_at "$P" init
[ "$RC" = 0 ] && grep -q '원본에 종전 설치의 실행 기록이 있다' "$OUT" || fail "M3: 피처를 모두 정리했는데 이관하지 못함(rc $RC)"
healthy "M3" "$P"; [ "$(jq -r .status "$STATE/run-state.json")" = DONE ] || fail "M3: 끝난 실행의 기록을 바꿈"
before="$(digest "$P")"; run_at "$P" init; [ "$RC" = 0 ] && [ "$(digest "$P")" = "$before" ] || fail "M3: 실행 기록이 있는 프로젝트의 두 번째 init 이 무언가를 바꿈(rc $RC)"
old_runner "$P" --feature next; [ "$RC" = 3 ] && [ "$(jq -r .runtime_id "$W/holds-feature-next/.agent-work/runtime.json")" = "$VB" ] || fail "M3: 이관 뒤의 새 피처가 공용 버전에 결속되지 않음(rc $RC)"
run_at "$P" exec feature-patch.sh --feature "done"; [ "$RC" = 0 ] || fail "M3: 종전 설치가 남긴 archive 를 읽지 못함(rc $RC)"
pass "M3: 막는 상태 전부가 exit 2 로 목록·이어 가는 명령을 내고 아무것도 바꾸지 않으며, 종전 설치로 계속 실행되고, 모두 마치거나 지운 뒤에만 옮긴다"
smoke_case_done M3; fi


# ===== M4 행렬 =====
if [ -z "${SMOKE_CASES:-}" ]; then
  # 직접 실행: 네 몫을 동시에(종전처럼 4개) 돌리고 전체 2 × (S + 4) 건을 대조한다
  m4_base; m4_pids=()
  for k in 1 2 3 4; do m4_part "$k" & m4_pids+=("$!"); done
  for pid in "${m4_pids[@]}"; do wait "$pid" || fail "M4: 중단 사례 실패(위 출력)"; done
  m4_check_strict 1 2 3 4; [ "$(grep -c . "$M4_DONE")" = "$((2 * (STEPS + 4)))" ] || fail "M4 행렬: 결과 수가 2 × (S + 4) 가 아님"
  pass "M4 행렬: 지점 $((STEPS + 4))개 × 일반 실패·강제 종료 = $((2 * (STEPS + 4)))건이 기대 집합과 정확히 같다(누락·중복 대조 포함)"
  for k in 1 2 3 4; do smoke_case_done "M4P$k"; done
else
  for k in 1 2 3 4; do
    smoke_case "M4P$k" || continue
    m4_base; m4_part "$k"; m4_check_strict "$k"
    pass "M4 행렬 몫 $k/4: 지점 $(m4_points_of "$k" | grep -c .)개 × 일반 실패·강제 종료가 기대 집합과 정확히 같다(전체 S = $STEPS, 지점 $((STEPS + 4))개)"
    smoke_case_done "M4P$k"
  done
fi

if smoke_case M4; then
# ===== M4 =====
m4_base
# 중단 뒤에 막는 피처가 생기면 종전 설치로만 돌아간다
project recovered
(export FEATURE_SKILL_DEBUG_AT="migrate-step-$((STEPS - 2))" FEATURE_SKILL_DEBUG_HOOK='kill -KILL $$'; run_at "$P" init) 2>/dev/null
echo '{"status": "NEED_USER"}' > "$P/.agent-work/run-state.json"; run_at "$P" init
[ "$RC" = 2 ] && grep -q '종전 설치를 복원했다' "$OUT" || fail "M4: 복구한 뒤 보류하지 않음(rc $RC)"
mv "$P/.agent-work/run-state.json" "$TMP/run-state"; [ "$(sums "$P")" = "$(sums "$BASE")" ] && [ ! -e "$P/$JOURNAL" ] || fail "M4: 복구한 종전 설치가 처음과 다름"
old_runner "$P" --feature r1; [ "$RC" = 3 ] && [ ! -e "$W/recovered-feature-r1/.agent-work/runtime.json" ] || fail "M4: 복구한 종전 설치의 러너가 돌지 않음(rc $RC)"
# 되돌릴 자리에 남의 파일이 생겼으면 옮기지도 지우지도 않는다
project foreign-file
(export FEATURE_SKILL_DEBUG_AT="migrate-step-$((STEPS - 1))" FEATURE_SKILL_DEBUG_HOOK='kill -KILL $$'; run_at "$P" init) 2>/dev/null
echo mine > "$P/$SKILL/scripts/late.txt"; run_at "$P" init
[ "$RC" = 1 ] && grep -q "이관이 만들지 않은 파일이 있다.*$SKILL/scripts/late.txt" "$OUT" && [ "$(cat "$P/$SKILL/scripts/late.txt")" = mine ] && [ -e "$P/$JOURNAL" ] || fail "M4: 중단된 사이에 생긴 파일을 지키지 않음(rc $RC)"
mv "$P/$SKILL/scripts/late.txt" "$TMP/late.txt"; run_at "$P" init; [ "$RC" = 0 ] || fail "M4: 파일을 치운 뒤에도 복구하지 못함(rc $RC)"; healthy "M4(남의 파일)" "$P"
# 최종 검사 실패와 실제 rename 실패
project check; rm "$P/$WATCH_QUESTION_HOOK" || fail "M4: 질문 훅이 아직 없던 종전 설치 준비 실패"
watch_before="$(tree_digest "$P")"
mv "$CLAUDE_CONFIG_DIR/skills/feature" "$TMP/held-entry"; run_at "$P" init; mv "$TMP/held-entry" "$CLAUDE_CONFIG_DIR/skills/feature"
( ORIGINAL="$watch_before"; reversed "공용 진입 문서 없음" "공용 /feature 진입 문서가 설치돼 있지 않다" ) || exit 1
[ ! -e "$P/$WATCH_QUESTION_HOOK" ] && [ ! -L "$P/$WATCH_QUESTION_HOOK" ] || fail "M4: 되돌린 종전 설치에 새 질문 훅이 남음"
# 이 사례 뒤의 공통 준비는 BASE 의 파일 내용·권한을 사용한다.
project check-restored
for broken in "위임:chmod -x '$P/.claude/hooks/compact_recovery.sh':위임 파일이 준비되지 않았다" "정의:for f in '$P'/.claude/agents/feature-worker-*; do mv \"\$f\" '$TMP/held-definition'; done:agent 정의가 없거나 다르다"; do
  rest="${broken#*:}"; (export FEATURE_SKILL_DEBUG_AT="migrate-step-$STEPS" FEATURE_SKILL_DEBUG_HOOK="${rest%:*}"; run_at "$P" init; exit "$RC"); RC=$?
  reversed "검사 실패 ${broken%%:*}" "${rest##*:}"
done
# 놓은 뒤에 고친 설정: 검사가 실패해도 되돌리면서 지우지 않는다. 다시 실행해도 막히고, 그 파일을 치우면 이어서 되돌린다
project edited
(export FEATURE_SKILL_DEBUG_AT="migrate-step-$STEPS" FEATURE_SKILL_DEBUG_HOOK="echo 'WORKER_MODEL=other' >> '$P/$CONFIG'"; run_at "$P" init; exit "$RC"); RC=$?
edited="이관이 놓은 뒤에 고친 파일이 있다(되돌리면 그 변경이 지워진다) — 고친 파일을 다른 곳으로 옮긴 뒤 다시 실행한다: $P/$CONFIG"
[ "$RC" = 1 ] && grep -qF '설정의 값이 새 위치에서 다르다' "$OUT" && grep -qF -- "$edited" "$OUT" && [ -e "$P/$JOURNAL" ] && [ "$(tail -1 "$P/$CONFIG")" = WORKER_MODEL=other ] \
  || fail "M4(고친 설정): 되돌리기를 멈추고 고친 파일을 지키지 않음(rc $RC)"
refused "M4(고친 설정: 다시 실행)" "$P" 1 "$edited" init
[ "$(tail -1 "$P/$CONFIG")" = WORKER_MODEL=other ] && mv "$P/$CONFIG" "$TMP/edited-config" || fail "M4(고친 설정): 고친 파일이 남지 않음"
echo '{"status": "NEED_USER"}' > "$P/.agent-work/run-state.json"; run_at "$P" init   # 되돌린 뒤 다시 옮기지 않게 막는 피처를 둔다
[ "$RC" = 2 ] && grep -q '종전 설치를 복원했다' "$OUT" && [ ! -e "$P/$JOURNAL" ] && [ "$(sums "$P")" = "$(sums "$BASE")" ] || fail "M4(고친 설정): 고친 파일을 치운 뒤 종전 설치로 되돌리지 않음(rc $RC)"
if [ "$(id -u)" != 0 ]; then
  project readonly; chmod 555 "$P/.claude/hooks"; run_at "$P" init; chmod 755 "$P/.claude/hooks"; reversed "쓸 수 없는 훅 디렉터리" "옮기지 못했다"
fi
# 이관 중에 시작한 다른 init 은 저널을 되돌리지도, 옛 파일을 옮긴 뒤의 빈 자리에 기본 파일을 놓지도 않는다 — 시작 잠금에서 멈춘다
for at in migrate-examined migrate-step-3 "migrate-step-$STEPS"; do
  project "twice-$at"
  (export FEATURE_SKILL_DEBUG_AT="$at" FEATURE_SKILL_DEBUG_HOOK="cd '$P' && env -u FEATURE_SKILL_DEBUG_AT bash '$LAUNCHER' init > '$TMP/second' 2>&1; echo \$? >> '$TMP/second'"; run_at "$P" init; exit "$RC"); RC=$?
  [ "$RC" = 0 ] && [ "$(tail -1 "$TMP/second")" = 1 ] && grep -q '다른 init 이 이 프로젝트를 이관하거나 준비하는 중이다' "$TMP/second" || fail "M4: $at 에서 동시에 시작한 init 을 시작 잠금에서 막지 않음(rc $RC): $(cat "$TMP/second")"
  healthy "M4(동시 init $at)" "$P"
done
# 소유자가 사라진 init 잠금(공용 저장소의 프로젝트별 잠금)은 넘겨받는다 — 여럿이 동시에 넘겨받으려 해도 하나만 쥔다
sleep 0 & dead=$!; wait "$dead"
lock_of() { printf '%s/locks/project-%s' "$1" "$(printf '%s' "$2" | shasum -a 256 | cut -c1-64)"; } # store project → 잠금 디렉터리(경로의 SHA-256)
project stale-lock; lock="$(lock_of "$STORE" "$P")"
mkdir -p "$lock" && printf '%s\nThu Jan  1 00:00:00 1970\n' "$dead" > "$lock/owner"
run_at "$P" init; [ "$RC" = 0 ] && [ ! -e "$lock" ] || fail "M4(남은 잠금): 소유자 없는 잠금을 넘겨받아 이관하지 않음(rc $RC)"
healthy "M4(남은 잠금)" "$P"
lock="$(lock_of "$TMP/race-store" "$TMP/race")"
mkdir -p "$lock" && printf '%s\nThu Jan  1 00:00:00 1970\n' "$dead" > "$lock/owner"
pids=""; for n in 1 2 3 4 5 6; do
  STORE_HOME="$TMP/race-store" bash -c 'store_fail() { exit 1; }; source "$1/scripts/lib/manage/store.sh" && source "$1/scripts/lib/manage/migrate.sh" || exit 3
    _migrate_mutex "$2" || exit 1; sleep 1; [ "$(head -1 "$3/owner")" = "$$" ] || exit 4; _migrate_mutex_release' _ "$VERSION" "$TMP/race" "$lock" &
  pids="$pids $!"
done
held=0; for n in $pids; do rc=0; wait "$n" || rc=$?; case $rc in 0) held=$((held + 1)) ;; 1) ;; *) fail "M4(잠금 경쟁): 잠금을 쥔 동안 소유자가 바뀌었거나 모듈을 읽지 못함" ;; esac; done
[ "$held" = 1 ] && [ ! -e "$lock" ] || fail "M4(잠금 경쟁): 소유자 없는 잠금을 $held 개 프로세스가 쥠"
# 잠금 이름은 실행 위치 저장소의 해시 형식과 무관하다
mkdir -p "$TMP/sha256-repo" && git -C "$TMP/sha256-repo" init -q --object-format=sha256 || fail "M4: SHA-256 저장소 준비 실패"
for dir in / "$TMP/sha256-repo" "$P"; do
  got="$(cd "$dir" && STORE_HOME="$TMP/race-store" bash -c 'source "$1/scripts/lib/manage/store.sh" && source "$1/scripts/lib/manage/migrate.sh" && _migrate_lock_dir "$2"' _ "$VERSION" "$TMP/race")"
  [ "$got" = "$lock" ] || fail "M4(잠금 이름): $dir 에서 실행하면 잠금 이름이 다름: $got (기대 $lock)"
done
pass "M4: 단계 $STEPS 개와 그 앞뒤의 실패·강제 종료, 최종 검사·rename 실패, 동시 init 에서 종전 설치나 완성된 이관만 남고, 놓은 뒤에 고친 파일은 지우지 않는다"
smoke_case_done M4; fi

if smoke_case M6; then
m4_base
# ===== M6 =====
# 조사를 지난 뒤 잠금을 잡기 전에 시작한 러너(살아 있는 잠금): 빼앗지 않고 보류한다
project raced; sleep 60 & runner=$!
(export FEATURE_SKILL_DEBUG_AT=migrate-examined FEATURE_SKILL_DEBUG_HOOK="mkdir -p '$P/.agent-work/.runner.lock' && echo $runner > '$P/.agent-work/.runner.lock/pid'"; run_at "$P" init; exit "$RC"); RC=$?
[ "$RC" = 2 ] && grep -q "러너가 실행 중이다(pid $runner)" "$OUT" && [ "$(cat "$P/.agent-work/.runner.lock/pid")" = "$runner" ] && [ "$(sums "$P")" = "$(sums "$BASE")" ] && [ ! -e "$P/$JOURNAL" ] \
  || fail "M6(잠금 전에 시작한 러너): 보류하지 않았거나 잠금·프로젝트를 바꿈(rc $RC)"
kill "$runner" 2>/dev/null; wait "$runner" 2>/dev/null
run_at "$P" init; [ "$RC" = 0 ] || fail "M6: 러너가 끝난 뒤 이관하지 못함(rc $RC)"; healthy "M6(잠금 전에 시작한 러너)" "$P"
# 잠금을 잡은 뒤에 종전 러너로 새 피처를 시작한다: 러너가 원본 트리의 잠금을 보고 거부하고 이관은 끝난다
project locked
(export FEATURE_SKILL_DEBUG_AT=migrate-locked FEATURE_SKILL_DEBUG_HOOK="cd '$P' && env -u FEATURE_SKILL_DEBUG_AT -u FEATURE_SKILL_DEBUG_HOOK bash $SKILL/scripts/feature-run.sh --feature late > '$TMP/late' 2>&1 < /dev/null; echo \$? >> '$TMP/late'"; run_at "$P" init; exit "$RC"); RC=$?
[ "$RC" = 0 ] && [ "$(tail -1 "$TMP/late")" = 1 ] && grep -q '러너가 실행 중' "$TMP/late" && [ ! -e "$W/locked-feature-late" ] || fail "M6(잠금 뒤의 새 피처): 종전 러너가 거부하지 않았거나 이관이 끝나지 않음(rc $RC): $(cat "$TMP/late")"
[ ! -e "$P/.agent-work/.runner.lock" ] || fail "M6: 이관이 잡은 잠금을 놓지 않음"; healthy "M6(잠금 뒤의 새 피처)" "$P"
# 첫 조사 뒤에 worktree 가 생겼다(잠금 확인을 이미 지난 부트스트랩) — 잠금 전·잠금 뒤 재조사 전 모두, 아직 상태가 없어도 옮기기 전에 미룬다
for point in migrate-examined migrate-locked; do
  project "early-$point"
  (export FEATURE_SKILL_DEBUG_AT="$point" FEATURE_SKILL_DEBUG_HOOK="git -C '$P' worktree add -q -b 'early-$point' '$W/early-tree-$point'"; run_at "$P" init; exit "$RC"); RC=$?
  [ "$RC" = 2 ] && grep -q 'MIGRATION_HELD' "$OUT" && grep -qF "worktree 가 생겼다(종전 설치의 러너가 피처를 시작했을 수 있다): $W/early-tree-$point" "$OUT" \
    && [ "$(sums "$P")" = "$(sums "$BASE")" ] && [ ! -e "$P/$JOURNAL" ] && [ ! -e "$P/.agent-work/.runner.lock" ] \
    || fail "M6($point 뒤에 생긴 worktree): 옮기기 전에 미루지 않았거나 프로젝트·잠금이 남음(rc $RC)"
done
# 옮긴 뒤에 생긴 worktree: 종전 설치로 되돌린다
project sneaked
(export FEATURE_SKILL_DEBUG_AT="migrate-step-$STEPS" FEATURE_SKILL_DEBUG_HOOK="git -C '$P' worktree add -q -b sneaked '$W/sneaked-tree'"; run_at "$P" init; exit "$RC"); RC=$?
reversed "이관 중에 생긴 worktree" "이관을 조사한 뒤에 worktree 가 생겼다(종전 설치의 러너가 피처를 시작했을 수 있다): $W/sneaked-tree"
[ ! -e "$P/.agent-work/.runner.lock" ] || fail "M6: 되돌린 뒤 이관이 잡은 잠금을 놓지 않음"
# 중단된 이관의 복구: 살아 있는 러너가 잠금을 쥐고 있으면 되돌리지 않고 저널을 남긴다. 러너가 끝나면 복구한다
project recover-locked
(export FEATURE_SKILL_DEBUG_AT="migrate-step-2" FEATURE_SKILL_DEBUG_HOOK='kill -KILL $$'; run_at "$P" init) 2>/dev/null
sleep 60 & runner=$!; echo "$runner" > "$P/.agent-work/.runner.lock/pid"   # 강제 종료된 init 이 남긴 잠금을 살아 있는 러너가 쥔 것으로
journal="$(shasum -a 256 < "$P/$JOURNAL")"; files="$(sums "$P")"; run_at "$P" init
[ "$RC" = 1 ] && grep -q 'MIGRATION_INTERRUPTED: 러너 잠금을 잡지 못했다' "$OUT" && [ "$(shasum -a 256 < "$P/$JOURNAL")" = "$journal" ] && [ "$(sums "$P")" = "$files" ] \
  && [ "$(cat "$P/.agent-work/.runner.lock/pid")" = "$runner" ] || fail "M6(잠금을 쥔 러너가 있는 복구): 복구를 멈추지 않았거나 저널·파일·잠금을 바꿈(rc $RC)"
kill "$runner" 2>/dev/null; wait "$runner" 2>/dev/null
run_at "$P" init; [ "$RC" = 0 ] && grep -q '종전 설치를 복원했다' "$OUT" || fail "M6: 러너가 끝난 뒤 복구하지 못함(rc $RC)"; healthy "M6(잠금을 쥔 러너가 있는 복구)" "$P"
pass "M6: 잠금 전에 시작한 러너와 첫 조사 뒤에 생긴 worktree 는 보류하고, 잠금 뒤의 새 피처는 종전 러너가 거부하며, 옮긴 뒤에 생긴 worktree 는 되돌리고, 러너가 잠금을 쥔 동안에는 복구하지 않는다"
smoke_case_done M6; fi

if smoke_case M5; then
# ===== M5 =====
project partial; for path in "$OLD_CONFIG" .claude/skills/feature-patch feature-live .claude/hooks/feature_native_wake.sh; do mkdir -p "$TMP/removed"; mv "$P/$path" "$TMP/removed/${path//\//_}"; done
run_at "$P" init
[ "$RC" = 0 ] && cmp -s "$P/$CONFIG" "$TEMPLATE/config.sh" && [ ! -e "$P/feature-live" ] && [ ! -e "$P/$OLD_CONFIG" ] && [ -x "$P/.claude/hooks/feature_native_wake.sh" ] || fail "M5: 일부만 있는 설치를 옮기지 못함(rc $RC)"
project work-dir; mkdir -p "$P/.state/native-agent"; config_fixture_set "$P/$OLD_CONFIG" WORK_DIR .state; echo '{}' > "$P/.state/native-agent/pending.json"
refused "M5(다른 WORK_DIR)" "$P" 2 "수용하지 않은 native 요청이 있다" init
mv "$P/.state/native-agent/pending.json" "$TMP/pending"; run_at "$P" init; [ "$RC" = 0 ] || fail "M5: 다른 WORK_DIR 의 설치를 옮기지 못함(rc $RC)"; healthy "M5(다른 WORK_DIR)" "$P"
project main; git -C "$P" worktree add -q -b side "$W/side" || fail "M5: worktree 준비 실패"
side="$(digest "$W/side")"; run_at "$P" init; [ "$RC" = 0 ] && [ "$(digest "$W/side")" = "$side" ] || fail "M5: 원본의 이관이 다른 worktree 를 바꿨거나 실패함(rc $RC)"
config_fixture_set "$W/side/$OLD_CONFIG" WORKER_MODEL claude-side-1; run_at "$W/side" init
[ "$RC" = 0 ] && grep -q '^WORKER_MODEL="claude-side-1"' "$W/side/$CONFIG" || fail "M5: linked worktree 의 사본이 자기 설정으로 옮겨지지 않음(rc $RC)"; healthy "M5(linked worktree)" "$W/side"
# 공용이 된 프로젝트에 사본의 문서가 다시 생겼다: 지금 설정을 지키고 그 파일만 옮긴다
config_fixture_set "$P/$CONFIG" WORKER_MODEL claude-now-1; cp "$TMP/tree-a/$SKILL/SKILL.md" "$P/$SKILL/SKILL.md"; cp "$P/$CONFIG" "$TMP/config"
run_at "$P" status; [ "$RC" = 2 ] || fail "M5: 되살아난 스킬 문서를 status 가 알리지 않음(rc $RC)"
run_at "$P" init; [ "$RC" = 0 ] && cmp -s "$P/$CONFIG" "$TMP/config" && [ ! -e "$P/$SKILL/SKILL.md" ] && grep -q "$SKILL/scripts/feature-run.sh" <(cd "$P" && find "$SKILL/scripts") || fail "M5: 남은 사본만 옮기지 않음(rc $RC)"; healthy "M5(남은 사본)" "$P"
# 설정 없이 호환 진입점만 있는 저장소에서 진입점이 자기 자신을 다시 부르지 않는다
mv "$P/$CONFIG" "$TMP/config"; RC=0; (cd "$P" && bash $SKILL/scripts/feature-run.sh --feature x) > "$OUT" 2>&1 < /dev/null || RC=$?
[ "$RC" = 1 ] && grep -q 'PROJECT_PATH_INVALID: 프로젝트 설정이 없다' "$OUT" || fail "M5: 설정 없는 진입점이 init 을 안내하지 않음(rc $RC)"
mv "$P/.claude/skills/feature" "$TMP/real-skill"; ln -s "$TMP/real-skill" "$P/.claude/skills/feature"; cp "$TMP/tree-a/$SKILL/SKILL.md" "$TMP/real-skill/SKILL.md"
refused "M5(링크인 스킬 디렉터리)" "$P" 1 "스킬 디렉터리가 링크다" init
pass "M5: 일부만 있는 설치·다른 WORK_DIR·linked worktree·남은 사본을 각자의 설정으로 옮기고, 링크는 거부하고, 설정 없는 진입점은 init 을 안내한다"
smoke_case_done M5; fi

# 어느 묶음이든 끝에서 본다 — 이 실행이 돈 사례 중 하나라도 모델·빌드 명령을 불렀으면 실패다
[ ! -s "$CALLS" ] || fail "모델·빌드 명령이 불렸다: $(cat "$CALLS")"
