#!/usr/bin/env bash
# 범위 지문: 경로별 Git 출력에서 계산한 기존 승인 지문과의 바이트 호환성. 모델 호출 없음.
set -eu -o pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.claude/skills/feature/scripts/lib" && pwd)"
WORK_DIR=.agent-work
source "$LIB/runtime.sh"
source "$LIB/contract/scope.sh"
source "$LIB/contract/review.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-scope-fp.XXXXXX")"
TMP="$(cd "$TMP" && pwd -P)"
trap 'rm -rf -- "$TMP"' EXIT
cd "$TMP"
git init -q
mkdir -p "$WORK_DIR" sub/data
printf '.agent-work/\n' > .gitignore
for path in 'sub/data/file' 'sub/file' 'sub/한 글' '01' '1' 'literal*' 'literal-more' '-dash' ':colon'; do
  printf '%s\n' "$path" > "$path"
done
ln -s sub/file link
git add -A
git -c user.email=smoke@test -c user.name=smoke commit -qm fixture
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }

check_fingerprint() {
  local path tree expected actual
  jq -n '{version:1, files:$ARGS.positional}' --args -- "$@" > "$FEATURE_SCOPE_FILE"
  tree="$(snapshot_worktree_tree)"
  expected="$({
    printf 'feature-scope\0'; cat "$FEATURE_SCOPE_FILE"; printf '\0'
    for path in "$@"; do command git ls-tree -rz "$tree" -- ":(literal)$path"; done
  } | sha256_stdin)"
  : > "$WORK_DIR/queries"
  actual="$(compute_feature_fingerprint)" || fail "지문 계산 실패"
  [ "$actual" = "$expected" ] || fail "경로별 지문과 다름 ($actual / $expected)"
}
git() {
  case " $* " in *" ls-tree "*) echo query >> "$WORK_DIR/queries";; esac
  command git "$@"
}
check_fingerprint 'sub/file' 'missing' '01' '1' 'sub' 'sub/한 글' 'sub/file' 'literal*' 'link' '-dash' ':colon'
[ "$(wc -l < "$WORK_DIR/queries")" -eq 1 ] || fail "일반 경로 묶음 조회가 한 번이 아님"
echo "[SMOKE PASS] 순서·중복·누락·겹친 디렉터리·공백·리터럴 특수문자·링크 지문 일치, Git 1회"

printf x > $'sub/tab\tfile'
printf x > $'sub/line\nbreak'
check_fingerprint 'sub' 'link' $'sub/tab\tfile'
check_fingerprint $'sub/line\nbreak' 'sub/file'
check_fingerprint 'missing'
check_fingerprint
echo "[SMOKE PASS] Git 인용 경로·줄바꿈·단일 경로·빈 files의 지문 일치"

printf '{"version":1,"files":["sub/file","link"]}' > "$FEATURE_SCOPE_FILE"
git() { case " $* " in *" ls-tree "*) return 1;; esac; command git "$@"; }
if digest="$(compute_feature_fingerprint)" || [ -n "$digest" ]; then fail "Git 조회 실패로 만든 지문이 반환됨"; fi
echo "[SMOKE PASS] Git 조회 실패 시 부분 지문 없음"
