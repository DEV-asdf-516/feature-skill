#!/usr/bin/env bash
# =============================================================
# tests/smoke-bash-guard.sh — .claude/hooks/pre_bash_guard.sh (메인 세션 Bash PreToolUse 가드) 회귀
# 훅은 등록된 대로 파일을 직접 실행한다(shebang 의 /bin/bash — macOS 에서는 3.2).
#   G1. 커밋·푸시: 플래그 없으면 차단, git 전역 옵션(-C·-c·--no-pager) 뒤 하위 명령도 같은 규칙, force push 는 플래그가 있어도 차단(플래그 보존)
#   G2. 삭제 면제: 명령 조각(; & && || | ( ) { } 백틱 $( )마다 rm/unlink 의 모든 대상이 .agent-work/·/tmp/·/private/tmp/ 아래이고 '..' 이 없을 때만. 섞인 대상·'..'·대상 없는 rm·git rm·find -delete 는 차단
#   G3. 원복: git restore·checkout --·reset --hard·stash pop 차단(전역 옵션 포함)
#   G4. 1회용 플래그: 통과한 명령만 소모한다. 뒤 규칙이 막은 명령은 앞 규칙의 플래그를 남긴다. 필요한 플래그가 모두 있으면 모두 소모
#   G5. 차단 출력은 이유와 다음 행동(어떤 플래그를 누가 만드는지)을 담는다
#   G6. 의도된 정책(KEEP_POLICY): 명령 문자열 매칭이라 인자 안의 'git commit' 도 차단된다 — 우회 해석을 넣지 않는다(references/pitfalls.md 1절)
# 모델·네트워크 호출 없음.
# =============================================================
set -u
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
G="$PROJECT_SRC/.claude/hooks/pre_bash_guard.sh"
TMP="${TMPDIR:-/tmp}/feature-smoke-bash-guard-$$"
mkdir -p "$TMP/p/.claude"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
[ -x "$G" ] || fail "가드가 실행 파일이 아님: $G"

RC=0; ERR=""
guard() { # flags cmd → RC, ERR, 남은 플래그는 left
  rm -f "$TMP"/p/.claude/ALLOW_*
  local f; for f in $1; do : > "$TMP/p/.claude/$f"; done
  RC=0
  jq -n --arg c "$2" '{tool_input:{command:$c}}' | CLAUDE_PROJECT_DIR="$TMP/p" "$G" 2> "$TMP/err" || RC=$?
  ERR="$(cat "$TMP/err")"
}
left() { (cd "$TMP/p/.claude" && ls ALLOW_* 2>/dev/null | tr '\n' ' ' | sed 's/ $//'); }
expect() { # label rc flags cmd [left]
  guard "$3" "$4"
  [ "$RC" = "$2" ] || fail "$1: rc $RC (기대 $2) — 명령: $4 — $ERR"
  [ "$#" -lt 5 ] || [ "$(left)" = "$5" ] || fail "$1: 남은 플래그 '$(left)' (기대 '$5') — 명령: $4"
}

# ---------- G1 ----------
expect "G1 commit 무플래그" 2 "" "git commit -m t"
expect "G1 push 무플래그" 2 "" "git push origin main"
expect "G1 git -C commit" 2 "" "git -C . commit -m t"
expect "G1 git -c commit" 2 "" "git -c user.name=x commit -m t"
expect "G1 git --no-pager push" 2 "" "git --no-pager push origin main"
expect "G1 commit 플래그" 0 "ALLOW_COMMIT" "git -C . commit -m t" ""
expect "G1 force push" 2 "ALLOW_COMMIT" "git push --force origin main" "ALLOW_COMMIT"
expect "G1 무관한 git" 0 "" "git -C . status --short"
pass "G1. 커밋·푸시 — 무플래그 차단, 전역 옵션 뒤 하위 명령 포함, force push 는 플래그 보존한 채 차단"

# ---------- G2 ----------
D='r''m'
expect "G2 /tmp 면제" 0 "" "$D -rf /tmp/x"
expect "G2 여러 면제 대상" 0 "" "$D -f .agent-work/a \"/private/tmp/b\"; $D -rf /tmp/c"
expect "G2 일반 대상" 2 "" "$D src/a.txt"
expect "G2 면제+일반 대상 섞임" 2 "" "$D -rf /tmp/x src/important"
expect "G2 면제 조각 뒤 일반 조각" 2 "" "$D -rf .agent-work/x; $D src/a.txt"
expect "G2 '..' 탈출" 2 "" "$D .agent-work/../src/a.txt"
expect "G2 대상 없는 rm" 2 "" "find src -name '*.o' | xargs $D -f"
expect "G2 git rm" 2 "" "git -C . $D old.txt"
expect "G2 find -delete" 2 "" "find src -name '*.o' -delete"
expect "G2 면제 + 리다이렉션" 0 "" "$D -rf /tmp/x 2>/dev/null"
expect "G2 면제 + 출력 버림" 0 "" "$D -f /tmp/a >/dev/null 2>&1"
expect "G2 면제 + 배경 실행" 0 "" "$D -f /tmp/a &"
expect "G2 면제 + 리다이렉션 대상 파일" 0 "" "$D -f /tmp/a > .agent-work/rm.log"
expect "G2 단일 & 뒤 일반 대상" 2 "" "true&$D -rf src"
expect "G2 서브셸" 2 "" "($D -rf src)"
expect "G2 명령 치환" 2 "" "echo \$($D src/a.txt)"
expect "G2 삭제 플래그" 0 "ALLOW_DELETE" "$D src/a.txt" ""
pass "G2. 삭제 면제 — 조각(; & && || | ( ) { } \` \$( )별 전 대상이 면제 경로이고 '..' 없을 때만(리다이렉션·배경 실행은 대상 아님), 섞인 대상·탈출·대상 없는 rm·서브셸·명령 치환·git rm·-delete 는 차단"

# ---------- G3 ----------
expect "G3 restore" 2 "" "git restore src/a.txt"
expect "G3 git -C restore" 2 "" "git -C . restore src/a.txt"
expect "G3 checkout --" 2 "" "git checkout HEAD -- src/a.txt"
expect "G3 reset --hard" 2 "" "git reset --hard HEAD"
expect "G3 stash pop" 2 "" "git stash pop"
expect "G3 원복 플래그" 0 "ALLOW_RESTORE" "git restore src/a.txt" ""
pass "G3. 원복 — restore·checkout --·reset --hard·stash pop 차단(전역 옵션 포함), 플래그 1회 소모"

# ---------- G4 ----------
expect "G4 commit 통과 뒤 삭제 차단" 2 "ALLOW_COMMIT" "git commit -m x && $D src/a.txt" "ALLOW_COMMIT"
expect "G4 commit 통과 뒤 원복 차단" 2 "ALLOW_COMMIT" "git commit -m x && git restore src/a.txt" "ALLOW_COMMIT"
expect "G4 pgrep -f 차단" 2 "ALLOW_COMMIT" "git commit -m x; pgrep -f runner" "ALLOW_COMMIT"
expect "G4 필요한 플래그 모두" 0 "ALLOW_COMMIT ALLOW_DELETE" "git commit -m x && $D src/a.txt" ""
expect "G4 무관한 플래그 보존" 0 "ALLOW_COMMIT ALLOW_RESTORE" "git commit -m x" "ALLOW_RESTORE"
pass "G4. 1회용 플래그 — 막힌 명령은 앞 규칙의 플래그를 남기고, 통과한 명령은 쓴 플래그만 소모"

# ---------- G5 ----------
guard "" "git commit -m t"; printf '%s' "$ERR" | grep -q "touch .claude/ALLOW_COMMIT" || fail "G5: 커밋 차단 출력에 다음 행동이 없음: $ERR"
guard "" "$D src/a.txt"; printf '%s' "$ERR" | grep -q "ALLOW_DELETE" && printf '%s' "$ERR" | grep -q '대상과 사유' || fail "G5: 삭제 차단 출력에 다음 행동이 없음: $ERR"
guard "" "git restore a"; printf '%s' "$ERR" | grep -q "ALLOW_RESTORE" && printf '%s' "$ERR" | grep -q '되돌리지 말고' || fail "G5: 원복 차단 출력에 다음 행동이 없음: $ERR"
pass "G5. 차단 출력이 이유와 다음 행동(플래그·보고)을 담는다"

# ---------- G6 ----------
expect "G6 인자 속 문자열" 2 "" "grep -n 'git commit' notes.md"
pass "G6. KEEP_POLICY — 인자 속 'git commit' 도 차단(문자열 매칭 정책 유지)"
echo "[SMOKE OK] bash guard"
