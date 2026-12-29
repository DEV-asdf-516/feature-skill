#!/usr/bin/env bash
# =============================================================
# 스모크: 버전 저장소 관리 명령(feature-skill update · rollback · status)과 사용자 단위 진입 문서. 모델 호출·실제 cargo 빌드 없음, 임시 홈·저장소·소스 저장소
# 파일 경로: tests/smoke-version-store.sh
# 사용법: bash tests/run-smokes.sh smoke-version-store
#
# 사례:
#   G1. 픽스처 — 홈·저장소·Claude 설정 위치 중 하나라도 임시 디렉터리 밖이면 관리 명령을 실행하지 않는다
#   U1. 첫 update: main 커밋 A 를 설치(미커밋 변경 제외)·전환, 시작점·링크·소스 기록, 배포 파일 목록, 읽기 전용, 스테이징·잠금 없음
#   U2. 반복 update: cargo 0회, 저장소·진입 문서의 내용·시각 불변. 설치된 옛 커밋의 update 는 전환만 한다
#   U3. 실패(모르는 ref·소스 없음·cargo 없음·빌드·바뀐 바이너리·깨진 manifest·조립 결과 변조·읽히지 않는 설정·지원하지 않는 커밋) → exit 1, current 는 A
#   K1. 단계마다 KILL → current 의 rename 전이면 A, 그 뒤면 B(남은 진입 문서·시작점은 다음 update 가 채운다). versions/ 에는 완전한 버전만. 남은 잠금은 다음 update 가 넘겨받아 성공하고 스테이징을 치운다
#   L1. 동시 update: 기다림 한도를 넘으면 아무것도 바꾸지 않고 알린다 / 기다리면 둘 다 끝난다. 소유자 없는 잠금은 빼앗지 않는다. 죽은 소유자의 잠금을 여럿이 다퉈도 모두 차례로 끝난다
#   R1. rollback: 인자 없음·접두사·전체 id. 모르는·모호한·손상된·빈 버전은 exit 1 이고 아무것도 바꾸지 않는다
#   R2. 손상된 설치 버전의 update 는 덮어쓰지 않는다. 옮긴 뒤 다시 설치하면 manifest 해시가 같다
#   V1. 기능 세대가 다른 커밋 C: cargo 빌드·--runtime-dir 의 update, rollback 왕복, status 가 서로를 유효로 본다. 세대가 섞인 실행 파일과 손상은 종전 코드로 거부되고, 손상된 버전의 모듈은 실행되지 않는다
#   S1. status: 쓰지 않는다. 0(정상)·2(손상·기본 버전 없음), --json 이 같은 사실
#   P1. 시작점: 링크를 지나도, 저장소 위치 변수가 없어도 자기 저장소의 기본 버전을 물리 경로로 실행한다
#   E1. 진입 문서: 없음·관리 문서·남의 디렉터리·링크·파일, --replace-entry 는 항목 자신만 백업으로 옮긴다. 링크 대상은 바뀌지 않는다
# =============================================================
set -u
unset FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_SKILL_DEBUG_HOOK FEATURE_SKILL_DEBUG_AT FEATURE_SKILL_LOCK_WAIT_SEC CARGO_TARGET_DIR
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/runtime-fixture.sh"
source "$PROJECT_SRC/tests/shared-layout-fixture.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/smoke-version-store-XXXXXX")" && TMP="$(cd "$TMP" && pwd -P)" || exit 1
trap 'shared_layout_remove "$TMP"' EXIT
shared_layout_home "$TMP/user" || exit 1
mkdir -p "$HOME/.local/bin" "$TMP/bin"
STORE="$FEATURE_SKILL_HOME"; SOURCE="$TMP/source"; MANAGE="$PROJECT_SRC/.claude/skills/feature/scripts/feature-skill.sh"
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/out" ] || tail -20 "$TMP/out" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

# ---- 가짜 도구: cargo 는 호출을 적고 미리 빌드한 바이너리를 자기 target 에 둔다. 모델 CLI 는 부르면 기록된다
export CALLS="$TMP/calls"; : > "$CALLS"
cat > "$TMP/bin/cargo" <<EOF
#!/usr/bin/env bash
case "\$1" in metadata) printf '%s\n' '{"packages":[{"name":"toon-format","version":"0.7.0","license":"MIT"}]}'; exit 0;; esac
printf 'cargo %s %s\n' "\$*" "\$PWD" >> "\$CALLS"
[ -z "\${FAKE_CARGO_FAIL:-}" ] || { echo "fake cargo: failed"; exit 1; }
mkdir -p "\$CARGO_TARGET_DIR/release" && cp "\${FAKE_CARGO_BINARIES:-$FEATURE_SMOKE_RUNTIME_DIR}"/feature-* "\$CARGO_TARGET_DIR/release/"
EOF
printf '#!/usr/bin/env bash\ncase "$1" in -vV) echo "host: %s";; *) echo "rustc 0.0.0 (fake)";; esac\n' "$(jq -r .target "$FEATURE_SMOKE_RUNTIME_DIR/runtime-manifest.json")" > "$TMP/bin/rustc"
for cli in claude codex; do printf '#!/bin/sh\necho "%s $*" >> "$CALLS"\nexit 1\n' "$cli" > "$TMP/bin/$cli"; done
chmod +x "$TMP"/bin/*
export PATH="$TMP/bin:$PATH"

run() { # args… → RC, 출력 $TMP/out
  RC=0; (shared_layout_manage "${PROGRAM:-$MANAGE}" "$@") > "$TMP/out" 2>&1 < /dev/null || RC=$?
}
if stat -c %Y / >/dev/null 2>&1; then STAT=(-c '%Y %a %n'); else STAT=(-f '%m %Lp %N'); fi
digest() { # path… → 파일·링크의 내용·권한·시각(디렉터리의 시각은 잠금이 지나가며 바뀐다)
  local path
  for path in "$@"; do
    [ -e "$path" ] || [ -L "$path" ] || { echo "absent $path"; continue; }
    (cd "$(dirname "$path")" && { find "$(basename "$path")" ! -type d -exec stat "${STAT[@]}" {} + ; find "$(basename "$path")" -type l -exec readlink {} \; ; find "$(basename "$path")" -type f -exec shasum -a 256 {} + ; } | LC_ALL=C sort)
  done | shasum -a 256
}
linked() { readlink "$STORE/$1" 2>/dev/null; }
verified() { # 설치된 버전이 모두 완전하고, versions/ 에 다른 것이 없고, 최상위 디렉터리까지 읽기 전용인가
  local name
  for name in $(ls -A "$STORE/versions"); do
    (release_verify "$STORE/versions/$name") && [ ! -w "$STORE/versions/$name" ] || { echo "불완전한 항목: $name"; return 1; }
  done
}
quiet() { # 잠금·스테이징이 남지 않았나
  [ ! -e "$STORE/lock" ] && [ -z "$(ls -A "$STORE/staging" 2>/dev/null)" ] && [ -z "$(find "$STORE" -maxdepth 1 -name '.*' ! -path "$STORE")" ]
}

shared_layout_repository "$SOURCE" || fail "소스 저장소 준비 실패"
CA="$(git -C "$SOURCE" rev-parse A)"; CB="$(git -C "$SOURCE" rev-parse B)"; CU="$(git -C "$SOURCE" rev-parse unsupported)"
VA="$(release_version_id "$CA")"; VB="$(release_version_id "$CB")"

# ===== G1 =====
printf 'touch %q\n' "$TMP/managed-ran" > "$TMP/probe.sh"
# run-smokes의 HOME 자체가 임시 디렉터리다. 그 안의 경로를 거부 사례로 사용하지 않는다.
# 루트는 임시 디렉터리의 바깥이며, probe는 성공해도 임시 표식 외에는 쓰지 않는다.
outside="$(cd / && pwd -P)" || fail "G1: 임시 범위 밖 경로를 찾지 못함"
for name in HOME FEATURE_SKILL_HOME CLAUDE_CONFIG_DIR; do
  (export "$name=$outside"; shared_layout_manage "$TMP/probe.sh") > "$TMP/out" 2>&1 && fail "G1: $name 이 임시 범위 밖인데 실행됨"
  grep -q "$name(" "$TMP/out" && [ ! -e "$TMP/managed-ran" ] || fail "G1: $name 의 거부 사유가 없거나 프로그램이 실행됨"
done
shared_layout_manage "$TMP/probe.sh" && [ -e "$TMP/managed-ran" ] || fail "G1: 임시 위치인데 실행되지 않음"
pass "G1: 홈·저장소·Claude 설정 위치가 임시 디렉터리 밖이면 관리 명령을 실행하지 않는다"

# ===== U3 앞부분: 저장소가 없을 때의 실패는 아무것도 만들지 않는다 =====
for args in "update" "update --source $SOURCE no-such-ref" "update --source $TMP/bin" "rollback" "update --bogus" "update --source $SOURCE A B"; do
  # shellcheck disable=SC2086 # 인자 문자열을 나눈다
  run $args
  [ "$RC" = 1 ] && [ ! -e "$STORE" ] || fail "U3: '$args' 가 exit 1·저장소 미생성이 아님(rc $RC)"
done

# ===== U1 =====
echo "커밋하지 않은 변경" >> "$SOURCE/.claude/skills/feature/SKILL.md"; echo x > "$SOURCE/.claude/skills/feature/scripts/uncommitted.sh"
run update --source "$SOURCE"
A="$STORE/versions/$VA"
[ "$RC" = 0 ] && [ "$(linked current)" = "versions/$VA" ] && [ -z "$(linked previous)" ] || fail "U1: 첫 update 가 A 를 기본으로 만들지 못함(rc $RC)"
verified > "$TMP/why" || fail "U1: $(cat "$TMP/why")"
quiet || fail "U1: 잠금이나 스테이징이 남음: $(ls -A "$STORE" "$STORE/staging")"
[ ! -e "$A/scripts/uncommitted.sh" ] && ! grep -q '커밋하지 않은 변경' "$A/SKILL.md" && ! grep -q '버전 B' "$A/references/pitfalls.md" || fail "U1: 커밋 A 에 없는 내용이 설치됨"
[ "$(find "$A" ! -type l -perm -u+w | wc -l | tr -d ' ')" = 0 ] || fail "U1: 쓰기 가능한 항목이 있음"
[ "$(grep -c '^cargo build --locked --release ' "$CALLS")" = 1 ] && grep -q "^cargo .* $STORE/staging/$VA/tree/rust$" "$CALLS" || fail "U1: cargo 호출이 다름: $(cat "$CALLS")"
[ "$(jq -r .source "$STORE/source.json")" = "$SOURCE" ] && cmp -s "$STORE/bin/feature-skill" "$A/templates/launcher.sh" && [ -x "$STORE/bin/feature-skill" ] \
  && [ "$(readlink "$HOME/.local/bin/feature-skill")" = "$STORE/bin/feature-skill" ] || fail "U1: 소스 기록·시작점·명령 링크가 다름"
[ "$(jq -r .commit_time "$A/release-manifest.json")" = "$(git -C "$SOURCE" show -s --format=%cI A)" ] || fail "U1: commit_time 이 커밋 시각이 아님"
shipped="$A/templates/shipped-files.tsv"
for at in unsupported:.claude/skills/feature/SKILL.md A:.claude/skills/feature/SKILL.md A:.claude/hooks/compact_recovery.sh A:.claude/skills/feature-patch/SKILL.md A:feature-live A:.claude/skills/feature/scripts/feature-skill.sh; do
  grep -qxF "$(printf '%s\t%s' "${at#*:}" "$(git -C "$SOURCE" rev-parse "$at")")" "$shipped" || fail "U1: 배포 파일 목록에 $at 의 blob 이 없음"
done
LC_ALL=C sort -uc "$shipped" 2>/dev/null && ! grep -qvE $'^(\\.claude/skills/feature/|\\.claude/skills/feature-patch/|\\.claude/hooks/|feature-live\t)' "$shipped" \
  && ! grep -qF "$(git -C "$SOURCE" rev-parse B:.claude/skills/feature/references/pitfalls.md)" "$shipped" || fail "U1: 배포 파일 목록이 정렬되지 않았거나 관리 경로·조상 밖의 항목이 있음"
pass "U1: main 의 커밋만 설치·전환, 읽기 전용, 조상까지의 배포 파일 목록, 시작점·링크·소스 기록, 잠금·스테이징 없음"

# 병합에서만 생긴 내용과 지워진 파일도 배포된 적이 있는 내용이다
MERGE="$TMP/merge"; git init -q -b main "$MERGE"; mkdir -p "$MERGE/.claude/hooks"
commit() { git -C "$MERGE" add -A && git -C "$MERGE" -c user.email=smoke@test -c user.name=smoke commit -qm "$1"; }
echo base > "$MERGE/.claude/hooks/한글.sh"; echo gone > "$MERGE/.claude/hooks/gone.sh"; commit base
git -C "$MERGE" checkout -q -b side; echo side > "$MERGE/.claude/hooks/한글.sh"; commit side
git -C "$MERGE" checkout -q main; echo main > "$MERGE/.claude/hooks/한글.sh"; mv "$MERGE/.claude/hooks/gone.sh" "$TMP/gone.sh"; commit main
git -C "$MERGE" -c user.email=smoke@test -c user.name=smoke merge -q side > /dev/null 2>&1; echo merged > "$MERGE/.claude/hooks/한글.sh"; commit merge
want="$(for body in base side main merged; do printf '.claude/hooks/한글.sh\t%s\n' "$(echo "$body" | git hash-object --stdin)"; done; printf '.claude/hooks/gone.sh\t%s\n' "$(echo gone | git hash-object --stdin)")"
[ "$(release_shipped_files "$MERGE" main)" = "$(LC_ALL=C sort <<< "$want")" ] || fail "U1: 병합·삭제 이력의 배포 파일 목록이 다름: $(release_shipped_files "$MERGE" main)"
pass "U1: 배포 파일 목록 — 병합에서만 생긴 내용·지워진 파일·한글 경로"

# ===== P1 =====
for program in "$STORE/bin/feature-skill" "$HOME/.local/bin/feature-skill"; do
  PROGRAM="$program" run status --json
  [ "$RC" = 0 ] && [ "$(jq -r .default "$TMP/out")" = "$VA" ] || fail "P1: $program status 가 기본 버전을 말하지 않음(rc $RC)"
done
RC=0; (cd / && env -u FEATURE_SKILL_HOME XDG_DATA_HOME="$TMP/no-data" bash "$HOME/.local/bin/feature-skill" status --json) > "$TMP/out" 2>&1 || RC=$?
[ "$RC" = 0 ] && [ "$(jq -r .store "$TMP/out")" = "$STORE" ] || fail "P1: 위치 변수 없이 부른 시작점이 자기 저장소를 쓰지 않음(rc $RC)"
run bogus; [ "$RC" = 1 ] || fail "P1: 모르는 명령이 exit 1 이 아님"
RC=0; bash "$STORE/current/scripts/feature-skill.sh" status > "$TMP/out" 2>&1 || RC=$?
[ "$RC" = 1 ] && grep -q PROJECT_PATH_INVALID "$TMP/out" || fail "P1: current 를 지난 경로로 시작했는데 거부되지 않음(rc $RC)"
pass "P1: 시작점은 링크를 지나도 자기 저장소의 기본 버전을 실행하고, current 를 지난 직접 실행은 거부된다"

# ===== U2 =====
PROGRAM="$STORE/bin/feature-skill"   # 이후에는 설치된 시작점으로 부른다
: > "$CALLS"; before="$(digest "$STORE" "$CLAUDE_CONFIG_DIR" "$HOME/.local/bin" "$SOURCE")"; sleep 1.1
repeat_update() {
  run "$@"
  [ "$RC" = 0 ] && grep -q '이미 설치된 버전' "$TMP/out" && [ ! -s "$CALLS" ] && [ "$(digest "$STORE" "$CLAUDE_CONFIG_DIR" "$HOME/.local/bin" "$SOURCE")" = "$before" ] \
    || fail "U2: 반복 '$*' 가 무언가를 빌드하거나 바꿈(rc $RC): $(cat "$CALLS")"
}
repeat_update update
repeat_update update main
repeat_update update --source "$SOURCE" "$CA"
repeat_update update --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" A
pass "U2: 같은 커밋의 반복 update 는 cargo 0회, 저장소·진입 문서의 내용·시각 불변"

# ===== U3 =====
git -C "$SOURCE" branch -f main B
unchanged() { # label — current 는 A 이고 설치된 버전은 모두 온전하며 잠금·스테이징이 없다
  [ "$(linked current)" = "versions/$VA" ] && [ ! -e "$STORE/versions/$VB" ] || fail "$1: 기본 버전이나 설치 목록이 바뀜"
  verified > "$TMP/why" || fail "$1: $(cat "$TMP/why")"
}
refused() { # label 메시지-정규식 [env…] -- args… — exit 1, A 유지
  local label="$1" want="$2" vars=(FAKE=1) before; shift 2
  while [ "$1" != -- ]; do vars+=("$1"); shift; done; shift
  before="$(digest "$STORE" "$CLAUDE_CONFIG_DIR")"
  RC=0; (export "${vars[@]}"; shared_layout_manage "$PROGRAM" "$@") > "$TMP/out" 2>&1 < /dev/null || RC=$?
  [ "$RC" = 1 ] && grep -qE "$want" "$TMP/out" || fail "$label: exit 1 [$want] 이 아님(rc $RC)"
  unchanged "$label"; quiet || fail "$label: 잠금이나 스테이징이 남음"
  [ "$(digest "$STORE" "$CLAUDE_CONFIG_DIR")" = "$before" ] || fail "$label: 실패했는데 저장소나 진입 문서가 바뀜"
}
NOCARGO="$TMP/nocargo"; mkdir -p "$NOCARGO"
for tool in bash env cat cp mv rm mkdir rmdir ln ls find grep sed awk tr cut head tail sort date mktemp dirname basename readlink stat chmod jq git shasum ps sleep tar xargs cmp wc uname; do ln -s "$(command -v "$tool")" "$NOCARGO/$tool"; done
mkdir -p "$TMP/bad-bin"; cp "$FEATURE_SMOKE_RUNTIME_DIR"/* "$TMP/bad-bin/"; chmod u+w "$TMP/bad-bin"/*; printf X >> "$TMP/bad-bin/feature-contract"
refused "U3(모르는 ref)" "ref 'nope'" -- update nope
refused "U3(cargo 없음)" "build: cargo 없음" "PATH=$NOCARGO" -- update
refused "U3(빌드 실패)" "build: cargo build .* 실패" FAKE_CARGO_FAIL=1 -- update
refused "U3(바뀐 바이너리)" "build: RUNTIME_ARTIFACT_INVALID: sha256: .*feature-contract" -- update --runtime-dir "$TMP/bad-bin"
refused "U3(바이너리 없는 디렉터리)" "build: copy: " -- update --runtime-dir "$SOURCE"
STAGED="$STORE/versions/.$VB.stage"
hook() { printf '%s' "chmod u+w '$STAGED/$1' && $2 && chmod 444 '$STAGED/$1'"; }
refused "U3(깨진 manifest)" "verify: RUNTIME_VERSION_INVALID: manifest: " FEATURE_SKILL_DEBUG_AT=assemble "FEATURE_SKILL_DEBUG_HOOK=$(hook release-manifest.json "echo '{' > '$STAGED/release-manifest.json'")" -- update
refused "U3(조립 뒤 바뀐 파일)" "verify: RUNTIME_VERSION_INVALID: sha256: SKILL.md" FEATURE_SKILL_DEBUG_AT=assemble "FEATURE_SKILL_DEBUG_HOOK=$(hook SKILL.md "echo x >> '$STAGED/SKILL.md'")" -- update
refused "U3(읽히지 않는 설정)" "self-check: " FEATURE_SKILL_DEBUG_AT=verify "FEATURE_SKILL_DEBUG_HOOK=$(hook templates/project/config.sh "echo 'return 7' >> '$STAGED/templates/project/config.sh'")" -- update
refused "U3(지원하지 않는 커밋)" "RUNTIME_REF_UNSUPPORTED: 커밋 $CU" -- update unsupported
pass "U3: ref·cargo·빌드·바이너리·manifest·조립·설정 로드·지원하지 않는 커밋의 실패 → exit 1 과 단계 이름, A 와 저장소·진입 문서 그대로"

# ===== K1 =====
for step in lock export build assemble verify self-check rename verify-installed previous switch entries; do
  # 전환 뒤의 단계가 할 일을 남겨 둔다 — 전환 직후에 종료되면 이것이 다음 update 의 몫이 된다
  echo "옛 줄" >> "$CLAUDE_CONFIG_DIR/skills/feature/SKILL.md"; echo "# 옛 줄" >> "$STORE/bin/feature-skill"
  (export FEATURE_SKILL_DEBUG_AT="$step" FEATURE_SKILL_DEBUG_HOOK='kill -KILL $$'; shared_layout_manage "$PROGRAM" update) > "$TMP/out" 2>&1 < /dev/null
  [ -d "$STORE/lock" ] || fail "K1($step): KILL 된 update 의 잠금이 없다 — 그 단계에서 끝나지 않았다"
  case "$step" in switch|entries) want="$VB" ;; *) want="$VA" ;; esac
  [ "$(linked current)" = "versions/$want" ] || fail "K1($step): current 가 $(linked current)"
  if [ "$step" != entries ]; then grep -q '옛 줄' "$CLAUDE_CONFIG_DIR/skills/feature/SKILL.md" && grep -q '옛 줄' "$STORE/bin/feature-skill" || fail "K1($step): 전환 뒤의 단계가 이미 실행됨"; fi
  (cd "$STORE/versions" && for id in *; do release_verify "$STORE/versions/$id" || exit 1; done) || fail "K1($step): versions/ 에 불완전한 버전이 있음: $(ls "$STORE/versions")"
  : > "$CALLS"
  run update
  [ "$RC" = 0 ] && [ "$(linked current)" = "versions/$VB" ] || fail "K1($step): 다시 실행한 update 가 B 로 전환하지 못함(rc $RC)"
  ! grep -q '옛 줄' "$CLAUDE_CONFIG_DIR/skills/feature/SKILL.md" && cmp -s "$STORE/bin/feature-skill" "$STORE/versions/$VB/templates/launcher.sh" || fail "K1($step): 다시 실행한 update 가 진입 문서·시작점을 채우지 않음"
  verified > "$TMP/why" || fail "K1($step): $(cat "$TMP/why")"
  quiet || fail "K1($step): 다시 실행한 뒤에도 잠금이나 스테이징이 남음: $(ls -A "$STORE" "$STORE/staging")"
  case "$step" in
    rename|verify-installed|previous|switch|entries) [ ! -s "$CALLS" ] || fail "K1($step): 이미 들어온 버전을 다시 빌드함" ;;
    *) [ "$(grep -c '^cargo build' "$CALLS")" = 1 ] || fail "K1($step): 다시 실행한 update 의 빌드가 1회가 아님" ;;
  esac
  run rollback "$VA"; [ "$RC" = 0 ] && [ "$(linked current)" = "versions/$VA" ] || fail "K1($step): A 로 되돌리지 못함(rc $RC)"
  shared_layout_remove "$STORE/versions/$VB"
done
pass "K1: 어느 단계에서 KILL 돼도 current 는 완전한 버전(전환 전이면 A, 뒤면 B)이고, 다음 update 가 잠금을 넘겨받아 남은 단계까지 마친다"

# ===== L1 =====
hold() { # args… — 잠금을 쥔 채 $TMP/release 를 기다리는 관리 명령을 배경에 띄운다(HOLDER)
  mkdir -p "$TMP/hold"; HELD="$TMP/hold/held-$1-$RANDOM"; RELEASE="$HELD.release"
  (export FEATURE_SKILL_DEBUG_AT=lock FEATURE_SKILL_DEBUG_HOOK="touch '$HELD'; while [ ! -e '$RELEASE' ]; do sleep 0.1; done"; shared_layout_manage "$PROGRAM" "$@") > "$TMP/holder.out" 2>&1 < /dev/null &
  HOLDER=$!
  local n=0; while [ ! -e "$HELD" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
  [ -e "$HELD" ] || fail "L1: 잠금을 쥔 update 가 시작되지 않음: $(cat "$TMP/holder.out")"
}
hold update
for args in "update A" "rollback $VA"; do
  before="$(digest "$STORE")"
  # shellcheck disable=SC2086
  RC=0; (export FEATURE_SKILL_LOCK_WAIT_SEC=1; shared_layout_manage "$PROGRAM" $args) > "$TMP/out" 2>&1 < /dev/null || RC=$?
  [ "$RC" = 1 ] && grep -q '저장소를 쓰는 중이다(pid ' "$TMP/out" && [ "$(digest "$STORE")" = "$before" ] || fail "L1: 잠긴 저장소의 '$args' 가 바꾸지 않고 끝나지 않음(rc $RC)"
done
RC=0; (export TZ=Asia/Seoul LC_ALL=ko_KR.UTF-8 FEATURE_SKILL_LOCK_WAIT_SEC=1; shared_layout_manage "$PROGRAM" update) > "$TMP/out" 2>&1 < /dev/null || RC=$?
[ "$RC" = 1 ] || fail "L1: 시간대·로캘이 다른 실행이 살아 있는 잠금을 빼앗음(rc $RC)"
(shared_layout_manage "$PROGRAM" update A) > "$TMP/waiter.out" 2>&1 < /dev/null & waiter=$!
sleep 0.5; [ "$(linked current)" = "versions/$VA" ] || fail "L1: 잠금을 쥔 update 가 끝나기 전에 전환됨"
touch "$RELEASE"
wait "$HOLDER" || fail "L1: 잠금을 쥔 update 실패: $(cat "$TMP/holder.out")"
wait "$waiter" || fail "L1: 기다린 update 실패: $(cat "$TMP/waiter.out")"
[ "$(linked current)" = "versions/$VA" ] && [ "$(linked previous)" = "versions/$VB" ] && verified > "$TMP/why" && quiet || fail "L1: 두 update 뒤의 상태가 다름: $(linked current) $(linked previous) $(cat "$TMP/why")"
mkdir "$STORE/lock"
RC=0; (export FEATURE_SKILL_LOCK_WAIT_SEC=0; shared_layout_manage "$PROGRAM" update) > "$TMP/out" 2>&1 < /dev/null || RC=$?
[ "$RC" = 1 ] && grep -qF "$STORE/lock" "$TMP/out" && [ -d "$STORE/lock" ] || fail "L1: 소유자 기록이 없는 잠금을 빼앗음(rc $RC)"
# 살아 있는 pid 여도 시작 시각이 다르면 그 프로세스의 잠금이 아니다(pid 재사용)
printf '%s\n%s\n' "$$" "Thu Jan  1 00:00:00 1970" > "$STORE/lock/owner"
pids=""; for i in 1 2 3 4 5 6; do (shared_layout_manage "$PROGRAM" rollback $([ $((i % 2)) = 0 ] && echo "$VA" || echo "$VB")) > "$TMP/race-$i.out" 2>&1 < /dev/null & pids="$pids $!"; done
for pid in $pids; do wait "$pid" || fail "L1: 죽은 소유자의 잠금을 다툰 rollback 실패: $(cat "$TMP"/race-*.out)"; done
quiet && verified > "$TMP/why" || fail "L1: 다툰 뒤 잠금이 남거나 버전이 불완전함"
RC=0; (export FEATURE_SKILL_LOCK_WAIT_SEC=abc; shared_layout_manage "$PROGRAM" rollback) > "$TMP/out" 2>&1 || RC=$?
[ "$RC" = 1 ] && quiet || fail "L1: 잘못된 대기 한도를 받아들임(rc $RC)"
pass "L1: 동시 update 는 한도 안에서 기다리거나 바꾸지 않고 알린다, 소유자 없는 잠금은 두고 죽은 소유자의 잠금만 넘겨받는다"

# 전환하는 동안 읽는 쪽은 current 가 없는 순간을 보지 않는다
( while [ ! -e "$TMP/stop-reader" ]; do target="$(readlink "$STORE/current")" && [ -f "$STORE/$target/release-manifest.json" ] || echo missing; done ) > "$TMP/reader.out" 2>&1 & reader=$!
for i in 1 2 3 4 5 6; do run rollback; [ "$RC" = 0 ] || fail "L1: rollback 왕복 실패(rc $RC)"; done
touch "$TMP/stop-reader"; wait "$reader"
[ ! -s "$TMP/reader.out" ] || fail "L1: 전환 중에 current 가 없거나 불완전한 순간이 있음"
pass "L1: 전환이 거듭되는 동안 current 는 늘 완전한 버전을 가리킨다"

# GNU mv 의 모양(-h 없음, -T 있음)에서도 링크를 따라가지 않고 바꾼다. 이 호스트의 mv 가 -T 를 모르면 -h 로 옮겨 실행한다
mkdir -p "$TMP/gnu"; MV="$(command -v mv)"; ln -s a "$TMP/gnu/probe"
"$MV" -f -T "$TMP/gnu/probe" "$TMP/gnu/probe2" 2>/dev/null && same=-T || same=-h
cat > "$TMP/gnu/mv" <<EOF
#!/usr/bin/env bash
args=()
for arg in "\$@"; do case "\$arg" in -h) echo "mv: invalid option -- 'h'" >&2; exit 1;; -T) echo used >> "$TMP/gnu/used"; arg=$same;; esac; args+=("\$arg"); done
exec "$MV" "\${args[@]}"
EOF
chmod +x "$TMP/gnu/mv"; former="$(linked current)"; target="$(linked previous)"
RC=0; (export PATH="$TMP/gnu:$PATH"; shared_layout_manage "$PROGRAM" rollback) > "$TMP/out" 2>&1 || RC=$?
[ "$RC" = 0 ] && [ -s "$TMP/gnu/used" ] && [ "$(linked current)" = "$target" ] && [ "$(linked previous)" = "$former" ] && verified > "$TMP/why" && quiet || fail "L1: -h 를 모르는 mv 에서 전환 실패(rc $RC)"
pass "L1: mv 가 -h 를 모르면 -T 로 전환한다"

# ===== R1 =====
run rollback "$VA"; run update B; [ "$(linked current)" = "versions/$VB" ] && [ "$(linked previous)" = "versions/$VA" ] || fail "R1: 준비 실패"
: > "$CALLS"; versions_before="$(digest "$STORE/versions")"
run rollback; [ "$RC" = 0 ] && [ "$(linked current)" = "versions/$VA" ] && [ "$(linked previous)" = "versions/$VB" ] || fail "R1: 인자 없는 rollback(rc $RC)"
run rollback "${VB:0:12}"; [ "$RC" = 0 ] && [ "$(linked current)" = "versions/$VB" ] && [ "$(linked previous)" = "versions/$VA" ] || fail "R1: 접두사 rollback(rc $RC)"
run rollback "$VA"; [ "$RC" = 0 ] && [ "$(linked current)" = "versions/$VA" ] || fail "R1: 전체 id rollback(rc $RC)"
run update "$CB"; [ "$RC" = 0 ] && [ "$(linked current)" = "versions/$VB" ] && [ ! -s "$CALLS" ] || fail "U2: 설치된 커밋의 update 가 전환만 하지 않음(rc $RC): $(cat "$CALLS")"
[ "$(digest "$STORE/versions")" = "$versions_before" ] || fail "R1: 전환이 설치된 버전을 바꿈"
# 같은 커밋 접두사의 두 버전(다른 아키텍처의 저장소를 같이 쓰는 홈)
cp -Rp "$STORE/versions/$VA" "$TMP/foreign" && chmod u+w "$TMP/foreign" && mv "$TMP/foreign" "$STORE/versions/$CA-plan9-mips"
rejected() { # label args… — exit 1, 링크와 버전 그대로
  local label="$1" links; shift; links="$(linked current) $(linked previous) $(digest "$STORE")"
  run "$@"
  [ "$RC" = 1 ] && [ "$(linked current) $(linked previous) $(digest "$STORE")" = "$links" ] && quiet || fail "$label: exit 1·불변이 아님(rc $RC)"
}
rejected "R1(모호한 접두사)" rollback "${CA:0:10}"; grep -q 'is ambiguous' "$TMP/out" || fail "R1: 모호하다는 사유가 없음"
rejected "R1(다른 호스트의 버전)" rollback "$CA-plan9-mips"; grep -q RUNTIME_VERSION_INVALID "$TMP/out" || fail "R1: 다른 호스트 버전의 사유가 없음"
shared_layout_remove "$STORE/versions/$CA-plan9-mips"
rejected "R1(모르는 버전)" rollback 0000000; rejected "R1(빈 버전)" rollback ""; rejected "R1(glob)" rollback '*'; rejected "R1(인자 둘)" rollback "$VA" "$VB"
damage="$STORE/versions/$VA/SKILL.md"; cp -p "$damage" "$TMP/SKILL.good"; chmod u+w "$damage"; echo x >> "$damage"; chmod 444 "$damage"
rejected "R1(손상된 버전)" rollback "$VA"; grep -q 'RUNTIME_VERSION_INVALID: sha256: SKILL.md' "$TMP/out" || fail "R1: 손상 사유가 없음"
rejected "R1(손상된 직전 버전)" rollback
pass "R1: rollback — 직전·접두사·전체 id 는 전환, 모르는·모호한·빈·손상된 버전은 exit 1 과 불변"

# ===== S1 =====
before="$(digest "$STORE" "$HOME")"; stamp="$(stat "${STAT[@]}" "$STORE")"
run status; [ "$RC" = 2 ] && grep -q "기본 버전: ${VB:0:12}" "$TMP/out" && grep -q "${VA:0:12}  무효 — sha256: SKILL.md" "$TMP/out" || fail "S1: 손상된 버전을 알리지 않음(rc $RC)"
run status --json; [ "$RC" = 2 ] && jq -e --arg a "$VA" --arg b "$VB" --arg s "$SOURCE" '.default == $b and .previous == $a and .source == $s and (.versions | map({(.id): .valid}) | add) == {($a): false, ($b): true} and (.mismatches | length) == 1' "$TMP/out" >/dev/null \
  || fail "S1: --json 의 사실이 다름(rc $RC)"
[ "$(digest "$STORE" "$HOME")" = "$before" ] && [ "$(stat "${STAT[@]}" "$STORE")" = "$stamp" ] || fail "S1: status 가 무언가를 썼다"
mkdir "$STORE/lock"; run status; [ "$RC" = 2 ] || fail "S1: 잠긴 저장소에서 status 가 기다리거나 실패함(rc $RC)"; rmdir "$STORE/lock"
(export FEATURE_SKILL_HOME="$TMP/empty-store"; shared_layout_manage "$MANAGE" status) > "$TMP/out" 2>&1; RC=$?
[ "$RC" = 2 ] && grep -q '기본 버전이 없다' "$TMP/out" && [ ! -e "$TMP/empty-store" ] || fail "S1: 없는 저장소의 status(rc $RC)"
pass "S1: status 는 쓰지도 기다리지도 않고 손상·기본 버전 없음을 exit 2 로 알린다"

# ===== R2 =====
manifest_before="$(shasum -a 256 < "$STORE/versions/$VA/release-manifest.json")"
rejected "R2(손상된 버전의 update)" update A; grep -q "RUNTIME_VERSION_INVALID: sha256: SKILL.md.*mv '" "$TMP/out" || fail "R2: 옮기라는 안내가 없음"
mv "$STORE/versions/$VA" "$STORE/versions/$VA.damaged"
PROGRAM="$MANAGE" run update "$CA"   # 손상된 것이 기본 버전이면 시작점이 없다 — 안내대로 소스 쪽의 명령으로 설치한다
[ "$RC" = 0 ] && [ "$(shasum -a 256 < "$STORE/versions/$VA/release-manifest.json")" = "$manifest_before" ] && cmp -s "$TMP/SKILL.good" "$STORE/versions/$VA/SKILL.md" || fail "R2: 다시 설치한 버전이 같지 않음(rc $RC)"
shared_layout_remove "$STORE/versions/$VA.damaged"
run status; [ "$RC" = 0 ] && grep -q '불일치 없음' "$TMP/out" || fail "S1: 정상 저장소의 status 가 0 이 아님(rc $RC)"
pass "R2: 손상된 버전은 덮어쓰지 않고, 옮긴 뒤의 재설치는 같은 manifest 해시다"

# ===== V1 =====
NEXT="$TMP/runtime-next"; CDIR="$TMP/source-c"
git clone -q "$SOURCE" "$CDIR" && shared_layout_generation "$CDIR" "$NEXT" || fail "V1: 세대가 다른 소스 준비 실패"
printf '[ ! -e %q ] || touch %q\n' "$TMP/c-armed" "$TMP/c-ran" >> "$CDIR/.claude/skills/feature/scripts/lib/runtime-artifact.sh"   # 표식: 이 모듈이 읽히면 알 수 있다
_shared_layout_commit "$CDIR" C "2026-01-04T00:00:00+00:00" && git -C "$SOURCE" fetch -q "$CDIR" refs/tags/C:refs/tags/C || fail "V1: 커밋 C 준비 실패"
VC="$(release_version_id "$(git -C "$SOURCE" rev-parse C)")"; C="$STORE/versions/$VC"
[ "$(linked current)" = "versions/$VA" ] || fail "V1: 준비 — 기본 버전이 A 가 아님"
rejected "V1(커밋과 세대가 다른 실행 파일)" update --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" C
grep -q "build: RUNTIME_ARTIFACT_INVALID: generation: manifest generation $FEATURE_RUNTIME_GENERATION, expected $((FEATURE_RUNTIME_GENERATION + 1))" "$TMP/out" || fail "V1: 세대가 다르다는 사유가 없음"
RC=0; (export FAKE_CARGO_BINARIES="$NEXT"; shared_layout_manage "$PROGRAM" update C) > "$TMP/out" 2>&1 < /dev/null || RC=$?
[ "$RC" = 0 ] && [ "$(linked current)" = "versions/$VC" ] && [ "$(jq -r .generation "$C/bin/runtime-manifest.json")" = $((FEATURE_RUNTIME_GENERATION + 1)) ] || fail "V1: A 의 명령으로 세대가 다른 C 를 빌드·설치하지 못함(rc $RC)"
all_valid() { # 기본-버전 — 그 버전의 status 가 세 버전을 모두 유효로 본다
  run status --json
  [ "$RC" = 0 ] && jq -e --arg d "$1" '.default == $d and (.versions | length) == 3 and all(.versions[]; .valid)' "$TMP/out" > /dev/null || fail "V1: ${1:0:12} 의 status 가 다른 세대를 무효로 봄(rc $RC)"
}
all_valid "$VC"
run rollback; [ "$RC" = 0 ] && [ "$(linked current)" = "versions/$VA" ] || fail "V1: C 의 명령으로 옛 세대 A 로 되돌리지 못함(rc $RC)"; all_valid "$VA"
run rollback "$VC"; [ "$RC" = 0 ] && [ "$(linked current)" = "versions/$VC" ] || fail "V1: A 의 명령으로 새 세대 C 로 전환하지 못함(rc $RC)"
run update B; [ "$RC" = 0 ] && [ "$(linked current)" = "versions/$VB" ] || fail "V1: C 의 명령으로 설치된 옛 세대를 기본으로 만들지 못함(rc $RC)"
mv "$STORE/versions/$VA" "$TMP/version-a"; run rollback "$VC"; run update --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" A
[ "$RC" = 0 ] && [ "$(linked current)" = "versions/$VA" ] && [ "$(shasum -a 256 < "$STORE/versions/$VA/release-manifest.json")" = "$manifest_before" ] || fail "V1: C 의 명령으로 옛 세대 A 를 같은 내용으로 설치하지 못함(rc $RC)"
touch "$TMP/c-armed"; run rollback "$VC"; [ "$RC" = 0 ] && [ -e "$TMP/c-ran" ] || fail "V1: 준비 — C 를 C 의 모듈이 판정하지 않음(rc $RC)"
run rollback "$VA"; [ "$RC" = 0 ] || fail "V1: A 로 되돌리지 못함(rc $RC)"
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
for file in scripts/lib/runtime-artifact.sh bin/feature-contract bin/runtime-manifest.json; do
  mode="$(mode_of "$C/$file")"; cat "$C/$file" > "$TMP/c-file"; mv -f "$TMP/c-ran" "$TMP/c-ran.before" 2>/dev/null
  chmod u+w "$C/$file"; echo "# 손상" >> "$C/$file"; chmod "$mode" "$C/$file"
  rejected "V1(손상된 $file)" rollback "$VC"
  grep -q "RUNTIME_VERSION_INVALID: sha256: $file" "$TMP/out" && [ ! -e "$TMP/c-ran" ] || fail "V1: 손상된 $file 의 사유가 다르거나, 해시를 다 보기 전에 C 의 모듈이 실행됨"
  chmod u+w "$C/$file"; cat "$TMP/c-file" > "$C/$file"; chmod "$mode" "$C/$file"
done
all_valid "$VA"
pass "V1: 기능 세대가 다른 버전을 빌드·설치·전환하고 되돌리며 서로 유효로 본다, 세대가 섞인 실행 파일과 손상은 종전 코드로 거부된다"

# ===== E1 =====
SKILLS="$CLAUDE_CONFIG_DIR/skills"; BACKUP="$CLAUDE_CONFIG_DIR/feature-skill-backup"
managed() { grep -q '^<!-- managed-by: feature-skill entry' "$SKILLS/$1/SKILL.md" && grep -qF "\"$STORE/bin/feature-skill\" entry" "$SKILLS/$1/SKILL.md" && ! grep -q __FEATURE_SKILL_STORE__ "$SKILLS/$1/SKILL.md"; }
front() { awk 'NR > 1 && $0 == "---" { exit } { print }' "$1"; }
for name in feature feature-patch; do
  managed "$name" || fail "E1: 첫 update 가 $name 진입 문서를 만들지 않음"
  [ "$(front "$SKILLS/$name/SKILL.md")" = "$(front "$PROJECT_SRC/.claude/skills/$name/SKILL.md")" ] || fail "E1: $name 의 이름·설명·인자 안내가 지금 스킬과 다름"
done
echo "손댄 줄" >> "$SKILLS/feature/SKILL.md"; echo keep > "$SKILLS/feature/notes.txt"
run update A; [ "$RC" = 0 ] && managed feature && ! grep -q '손댄 줄' "$SKILLS/feature/SKILL.md" && [ -f "$SKILLS/feature/notes.txt" ] || fail "E1: 다른 관리 문서가 다시 쓰이지 않음(rc $RC)"
before="$(digest "$CLAUDE_CONFIG_DIR")"; sleep 1.1; run update A; [ "$(digest "$CLAUDE_CONFIG_DIR")" = "$before" ] || fail "E1: 두 번째 update 가 진입 문서를 씀"

entries_reset() { mv "$CLAUDE_CONFIG_DIR" "$TMP/config-$RANDOM-$RANDOM"; mkdir -p "$SKILLS"; }
OWN="$TMP/own-skill"; mkdir -p "$OWN"; { echo mine; cat "$STORE/versions/$VA/templates/entry/feature.md"; } > "$OWN/SKILL.md"
own_before="$(digest "$OWN")"
entries_reset
mkdir "$SKILLS/feature"; echo "내 스킬" > "$SKILLS/feature/SKILL.md"; ln -s "../../../own-link" "$SKILLS/feature-patch"; ln -s "$OWN" "$HOME/../own-link"
before="$(digest "$CLAUDE_CONFIG_DIR")"
run update B
[ "$RC" = 0 ] && [ "$(linked current)" = "versions/$VB" ] && [ "$(grep -c '아직 공용 런타임을 쓰지 않는다' "$TMP/out")" = 2 ] && [ "$(digest "$CLAUDE_CONFIG_DIR")" = "$before" ] && [ "$(digest "$OWN")" = "$own_before" ] \
  || fail "E1: 남의 항목이 있을 때 설치·전환·보고·불변이 아님(rc $RC)"
run update --replace-entry B
moved="$(ls -d "$BACKUP"/*/ | head -1)"
[ "$RC" = 0 ] && managed feature && managed feature-patch && [ ! -L "$SKILLS/feature-patch" ] && [ "$(cat "$BACKUP"/*/feature/SKILL.md)" = "내 스킬" ] \
  && [ "$(readlink "$BACKUP"/*/feature-patch)" = "../../../own-link" ] && [ "$(digest "$OWN")" = "$own_before" ] || fail "E1: --replace-entry 가 항목 자신만 옮기지 않음(rc $RC, $moved)"
before="$(digest "$CLAUDE_CONFIG_DIR")"; run update --replace-entry B; [ "$RC" = 0 ] && [ "$(digest "$CLAUDE_CONFIG_DIR")" = "$before" ] || fail "E1: 관리 문서뿐인데 --replace-entry 가 무언가를 옮김"

entries_reset
ln -s "$OWN" "$SKILLS/feature"; echo file > "$SKILLS/feature-patch"   # 대상에 표식이 있는 링크, 디렉터리가 아닌 파일
run update B; [ "$RC" = 0 ] && [ -L "$SKILLS/feature" ] && [ "$(cat "$SKILLS/feature-patch")" = file ] && [ "$(digest "$OWN")" = "$own_before" ] || fail "E1: 표식이 있는 링크 대상이나 파일 항목을 건드림(rc $RC)"
run update --replace-entry B; [ "$RC" = 0 ] && managed feature && managed feature-patch && [ "$(digest "$OWN")" = "$own_before" ] || fail "E1: 링크·파일 항목의 교체(rc $RC)"

entries_reset; mv "$HOME/.local/bin/feature-skill" "$TMP/link-moved"; echo other > "$HOME/.local/bin/feature-skill"
run update B; [ "$RC" = 0 ] && managed feature && [ "$(cat "$HOME/.local/bin/feature-skill")" = other ] || fail "E1: 같은 이름의 다른 명령을 바꿈(rc $RC)"
mv "$HOME/.local/bin" "$TMP/local-bin"; run update B; [ "$RC" = 0 ] && [ ! -e "$HOME/.local/bin" ] || fail "E1: 없는 ~/.local/bin 을 만듦(rc $RC)"
entries_reset; echo file > "$BACKUP"; mkdir "$SKILLS/feature"; echo mine > "$SKILLS/feature/SKILL.md"; before="$(digest "$SKILLS")"
run update --replace-entry A
[ "$RC" = 1 ] && [ "$(linked current)" = "versions/$VB" ] && [ "$(digest "$SKILLS")" = "$before" ] || fail "E1: 백업 위치를 만들 수 없는 update 가 기본 버전을 옮기거나 항목을 바꿈(rc $RC, current $(linked current))"
pass "E1: 없거나 관리하는 항목만 쓰고, 남의 디렉터리·파일·링크는 알리기만 하며 --replace-entry 는 항목 자신만 백업으로 옮긴다"

! grep -qE '^(claude|codex) ' "$CALLS" || fail "모델 CLI 가 불렸다: $(cat "$CALLS")"
echo "smoke-version-store: 모두 통과"
