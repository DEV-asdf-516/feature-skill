#!/usr/bin/env bash
# =============================================================
# tests/smoke-bash-guard.sh — .claude/hooks/pre_bash_guard.sh (메인 세션 Bash PreToolUse 가드) 회귀
# 훅은 등록된 대로 파일을 직접 실행한다(shebang 의 /bin/bash — macOS 에서는 3.2).
#   G1. 커밋·푸시: 커밋은 ALLOW_COMMIT, 푸시는 ALLOW_PUSH(함께면 둘 다), 없으면 차단. git 전역 옵션(-C·-c·--no-pager) 뒤 하위 명령도 같은 규칙, force push 는 플래그가 있어도 차단(플래그 보존)
#   G7. 저장소 결속: 커밋·푸시가 든 명령은 '[cd 경로 &&] git … [&& git …]' 형태만 받는다(heredoc·따옴표 메시지는 형태 검사에서 제외).
#       작업 경로(cwd)·맨 앞 cd·git -C(따옴표 공백 경로 포함)로 정한 대상이 프로젝트 저장소(같은 git common dir)가 아니면 차단.
#       형태 밖(; || if 서브셸 pushd bash -c 다른 명령 연결)·변수 경로·--git-dir·GIT_DIR 은 확정할 수 없다며 차단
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
mkdir -p "$TMP/p/.claude" "$TMP/other"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
[ -x "$G" ] || fail "가드가 실행 파일이 아님: $G"
q() { git -c user.name=smoke -c user.email=smoke@example.invalid "$@" >/dev/null 2>&1; }
q -C "$TMP/p" init -q && q -C "$TMP/p" commit -q --allow-empty -m init && q -C "$TMP/p" worktree add -q "$TMP/p-wt" \
  && q -C "$TMP/other" init -q || fail "임시 저장소 준비 실패"

RC=0; ERR=""; GCWD="$TMP/p"
guard() { # flags cmd → RC, ERR, 남은 플래그는 left. 작업 경로는 GCWD
  rm -f "$TMP"/p/.claude/ALLOW_*
  local f; for f in $1; do : > "$TMP/p/.claude/$f"; done
  RC=0
  jq -n --arg c "$2" --arg d "$GCWD" '{cwd:$d, tool_input:{command:$c}}' | CLAUDE_PROJECT_DIR="$TMP/p" "$G" 2> "$TMP/err" || RC=$?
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
expect "G1 push 는 커밋 승인으로 안 됨" 2 "ALLOW_COMMIT" "git push origin main" "ALLOW_COMMIT"
expect "G1 push 플래그" 0 "ALLOW_PUSH ALLOW_COMMIT" "git push origin main" "ALLOW_COMMIT"
expect "G1 commit 은 푸시 승인으로 안 됨" 2 "ALLOW_PUSH" "git commit -m t" "ALLOW_PUSH"
expect "G1 복합: 커밋 승인만" 2 "ALLOW_COMMIT" "git commit -m t && git push origin main" "ALLOW_COMMIT"
expect "G1 복합: 푸시 승인만" 2 "ALLOW_PUSH" "git commit -m t && git push origin main" "ALLOW_PUSH"
expect "G1 복합: 둘 다" 0 "ALLOW_COMMIT ALLOW_PUSH" "git commit -m t && git push origin main" ""
expect "G1 heredoc 메시지 커밋" 0 "ALLOW_COMMIT" "git commit -m \"\$(cat <<'EOF'
fix: cd 처리

Co-Authored-By: Smoke <smoke@example.invalid>
EOF
)\"" ""
expect "G1 force push 는 두 플래그로도 차단" 2 "ALLOW_COMMIT ALLOW_PUSH" "git commit -m t && git push -f origin main" "ALLOW_COMMIT ALLOW_PUSH"
pass "G1. 커밋·푸시 — 커밋은 ALLOW_COMMIT, 푸시는 ALLOW_PUSH, 함께면 둘 다. 무플래그 차단, 전역 옵션 뒤 하위 명령 포함, force push 는 플래그 보존한 채 차단"

# ---------- G7 ----------
O="$TMP/other"
expect "G7 git -C 다른 저장소" 2 "ALLOW_COMMIT" "git -C $O commit -m t" "ALLOW_COMMIT"
expect "G7 cd 다른 저장소" 2 "ALLOW_COMMIT" "cd $O && git commit -m t" "ALLOW_COMMIT"
expect "G7 cd 다른 저장소 뒤 push" 2 "ALLOW_PUSH" "cd '$O'; git push origin main" "ALLOW_PUSH"
expect "G7 상대 경로 -C" 2 "ALLOW_COMMIT" "git -C ../other commit -m t" "ALLOW_COMMIT"
expect "G7 복합 중 한쪽만 다른 저장소" 2 "ALLOW_COMMIT ALLOW_PUSH" "git commit -m t && git -C $O push" "ALLOW_COMMIT ALLOW_PUSH"
expect "G7 같은 저장소 worktree" 0 "ALLOW_COMMIT" "git -C $TMP/p-wt commit -m t" ""
expect "G7 cd 뒤 -C 로 프로젝트" 0 "ALLOW_COMMIT" "cd $O && git -C $TMP/p commit -m t" ""
expect "G7 git 끼리 && 연결" 0 "ALLOW_COMMIT" "git add -A && git -C $TMP/p-wt commit -m t" ""
expect "G7 형태 밖: 커밋 뒤 cd" 2 "ALLOW_COMMIT" "git commit -m t && cd $O" "ALLOW_COMMIT"
expect "G7 형태 밖: ; 연결" 2 "ALLOW_COMMIT" "git add -A; git commit -m t" "ALLOW_COMMIT"
expect "G7 형태 밖: if then cd" 2 "ALLOW_COMMIT" "if [ -d $O ]; then cd $O; fi; git commit -m t" "ALLOW_COMMIT"
expect "G7 형태 밖: 줄바꿈 뒤 cd" 2 "ALLOW_COMMIT" "cd $O
git commit -m t" "ALLOW_COMMIT"
GCWD="$O"
expect "G7 작업 경로가 다른 저장소" 2 "ALLOW_COMMIT" "git commit -m t" "ALLOW_COMMIT"
expect "G7 작업 경로가 달라도 -C 로 프로젝트" 0 "ALLOW_COMMIT" "git -C $TMP/p commit -m t" ""
GCWD="$TMP/p"
expect "G7 경로에 변수" 2 "ALLOW_COMMIT" "cd \"\$REPO\" && git commit -m t" "ALLOW_COMMIT"
expect "G7 bash -c" 2 "ALLOW_COMMIT" "bash -c 'git commit -m t'" "ALLOW_COMMIT"
expect "G7 --git-dir" 2 "ALLOW_COMMIT" "git --git-dir=$O/.git commit -m t" "ALLOW_COMMIT"
expect "G7 GIT_DIR 환경" 2 "ALLOW_COMMIT" "GIT_DIR=$O/.git git commit -m t" "ALLOW_COMMIT"
expect "G7 pushd" 2 "ALLOW_COMMIT" "pushd $O && git commit -m t" "ALLOW_COMMIT"
mkdir -p "$O/sp ace" "$TMP/p/sub dir" && q -C "$O/sp ace" init -q || fail "공백 경로 저장소 준비 실패"
expect "G7 조건부 cd(||)" 2 "ALLOW_COMMIT" "cd $O || true; git commit -m t" "ALLOW_COMMIT"
expect "G7 조건부 cd(앞 조건)" 2 "ALLOW_COMMIT" "test -d $O && cd $O; git commit -m t" "ALLOW_COMMIT"
expect "G7 따옴표 공백 경로 -C" 2 "ALLOW_COMMIT" "git -C \"$O/sp ace\" commit -m t" "ALLOW_COMMIT"
expect "G7 홑따옴표 공백 경로 -C" 2 "ALLOW_COMMIT" "git -C '$O/sp ace' commit -m t" "ALLOW_COMMIT"
expect "G7 공백 값 -c 뒤 -C" 2 "ALLOW_COMMIT" "git -c user.name=\"A B\" -C $O commit -m t" "ALLOW_COMMIT"
expect "G7 공백 경로 cd" 2 "ALLOW_COMMIT" "cd \"$O/sp ace\" && git commit -m t" "ALLOW_COMMIT"
expect "G7 프로젝트 공백 경로 -C" 0 "ALLOW_COMMIT" "git -C \"$TMP/p/sub dir\" commit -m t" ""
expect "G7 프로젝트 공백 경로 cd" 0 "ALLOW_COMMIT" "cd '$TMP/p/sub dir' && git commit -m t" ""
expect "G7 공백 값 -c" 0 "ALLOW_COMMIT" "git -c user.name=\"A B\" commit -m t" ""
GCWD="$O"
expect "G7 서브셸 cd" 2 "ALLOW_COMMIT" "(cd $TMP/p); git commit -m t" "ALLOW_COMMIT"
expect "G7 서브셸 안 cd" 2 "ALLOW_COMMIT" "(cd $TMP/p && git commit -m t)" "ALLOW_COMMIT"
expect "G7 실행 안 되는 cd" 2 "ALLOW_COMMIT" "true || cd $TMP/p; git commit -m t" "ALLOW_COMMIT"
expect "G7 맨 앞 cd 로 프로젝트" 0 "ALLOW_COMMIT" "cd $TMP/p && git commit -m t" ""
expect "G7 형태 밖: 조건부 cd 뒤 절대 -C" 2 "ALLOW_COMMIT" "cd $O || true; git -C $TMP/p commit -m t" "ALLOW_COMMIT"
GCWD="$TMP/p"
guard "ALLOW_COMMIT" "git -C $O commit -m t"; printf '%s' "$ERR" | grep -q '직접 실행할 명령을 안내' || fail "G7: 다른 저장소 차단 출력에 다음 행동이 없음: $ERR"
guard "ALLOW_COMMIT" "bash -c 'git commit -m t'"; printf '%s' "$ERR" | grep -q '확정할 수 없습니다' || fail "G7: 미확정 차단 출력에 이유가 없음: $ERR"
pass "G7. 저장소 결속 — '[cd 경로 &&] git … [&& git …]' 형태만 받아 작업 경로·맨 앞 cd·git -C 로 대상 저장소를 정하고, 프로젝트 저장소(같은 저장소의 worktree 포함)가 아니면 플래그를 남긴 채 차단. 형태 밖·확정 불가는 별도 실행 안내"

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
expect "G4 필요한 플래그 모두" 0 "ALLOW_COMMIT ALLOW_RESTORE" "git commit -m x && git restore src/a.txt" ""
expect "G4 커밋과 삭제는 형태 밖" 2 "ALLOW_COMMIT ALLOW_DELETE" "git commit -m x && $D src/a.txt" "ALLOW_COMMIT ALLOW_DELETE"
expect "G4 무관한 플래그 보존" 0 "ALLOW_COMMIT ALLOW_RESTORE" "git commit -m x" "ALLOW_RESTORE"
expect "G4 push 통과 뒤 원복 차단" 2 "ALLOW_PUSH" "git push origin main && git restore src/a.txt" "ALLOW_PUSH"
expect "G4 복합 커밋·푸시 뒤 삭제 차단" 2 "ALLOW_COMMIT ALLOW_PUSH" "git commit -m x && git push && $D src/a.txt" "ALLOW_COMMIT ALLOW_PUSH"
expect "G4 다른 저장소 삭제 플래그도 보존" 2 "ALLOW_COMMIT ALLOW_DELETE" "$D src/a.txt; git -C $TMP/other commit -m x" "ALLOW_COMMIT ALLOW_DELETE"
pass "G4. 1회용 플래그 — 막힌 명령은 앞 규칙의 플래그를 남기고, 통과한 명령은 쓴 플래그만 소모"

# ---------- G5 ----------
guard "" "git commit -m t"; printf '%s' "$ERR" | grep -q "touch .claude/ALLOW_COMMIT" || fail "G5: 커밋 차단 출력에 다음 행동이 없음: $ERR"
guard "" "git push"; printf '%s' "$ERR" | grep -q "touch .claude/ALLOW_PUSH" || fail "G5: 푸시 차단 출력에 다음 행동이 없음: $ERR"
guard "" "$D src/a.txt"; printf '%s' "$ERR" | grep -q "ALLOW_DELETE" && printf '%s' "$ERR" | grep -q '대상과 사유' || fail "G5: 삭제 차단 출력에 다음 행동이 없음: $ERR"
guard "" "git restore a"; printf '%s' "$ERR" | grep -q "ALLOW_RESTORE" && printf '%s' "$ERR" | grep -q '되돌리지 말고' || fail "G5: 원복 차단 출력에 다음 행동이 없음: $ERR"
pass "G5. 차단 출력이 이유와 다음 행동(플래그·보고)을 담는다"

# ---------- G6 ----------
expect "G6 인자 속 문자열" 2 "" "grep -n 'git commit' notes.md"
pass "G6. KEEP_POLICY — 인자 속 'git commit' 도 차단(문자열 매칭 정책 유지)"

# ---------- G8 ---------- 계약 변경 적용·DOC_GAP 닫기: 대상(계획 ID / supersede-doc-gap)을 담은 1회용 ALLOW_CONTRACT_CHANGE
PID64="$(printf 'a%.0s' $(seq 1 64))"; OTHER64="$(printf 'b%.0s' $(seq 1 64))"
change_guard() { # 플래그-내용(빈 값 = 없음) 명령 → RC·ERR, 플래그 남음 여부는 CHANGE_LEFT
  rm -f "$TMP"/p/.claude/ALLOW_*
  [ -z "$1" ] || printf '%s\n' "$1" > "$TMP/p/.claude/ALLOW_CONTRACT_CHANGE"
  RC=0
  jq -n --arg c "$2" --arg d "$GCWD" '{cwd:$d, tool_input:{command:$c}}' | CLAUDE_PROJECT_DIR="$TMP/p" "$G" 2> "$TMP/err" || RC=$?
  ERR="$(cat "$TMP/err")"; CHANGE_LEFT=0; [ ! -f "$TMP/p/.claude/ALLOW_CONTRACT_CHANGE" ] || CHANGE_LEFT=1
}
change_guard "" "bash run.sh --feature f --contract-change-apply $PID64"
[ "$RC" = 2 ] && printf '%s' "$ERR" | grep -q 'ALLOW_CONTRACT_CHANGE' || fail "G8: 승인 플래그 없는 적용이 통과(rc $RC)"
change_guard "$OTHER64" "bash run.sh --feature f --contract-change-apply $PID64"
[ "$RC" = 2 ] && [ "$CHANGE_LEFT" = 1 ] || fail "G8: 다른 계획의 승인으로 적용이 통과했거나 플래그가 소모됨(rc $RC)"
GAP_A="fa:ev-1:$PID64"; GAP_B="fb:ev-2:$PID64"
change_guard "$PID64" "bash run.sh --feature fa --supersede-doc-gap $GAP_A"
[ "$RC" = 2 ] && [ "$CHANGE_LEFT" = 1 ] || fail "G8: 계획 승인이 DOC_GAP 닫기에 쓰임(rc $RC)"
change_guard "supersede-doc-gap" "bash run.sh --feature fa --supersede-doc-gap $GAP_A"
[ "$RC" = 2 ] && [ "$CHANGE_LEFT" = 1 ] || fail "G8: 고정 문자열 승인이 특정 체크포인트 닫기에 쓰임(rc $RC)"
change_guard "$GAP_A" "bash run.sh --feature fb --supersede-doc-gap $GAP_B"
[ "$RC" = 2 ] && [ "$CHANGE_LEFT" = 1 ] || fail "G8: 다른 피처 체크포인트의 승인으로 닫기가 통과(rc $RC)"
change_guard "$GAP_A" "bash run.sh --feature fa --supersede-doc-gap"
[ "$RC" = 2 ] && [ "$CHANGE_LEFT" = 1 ] || fail "G8: 대상 없는 닫기가 통과(rc $RC)"
change_guard "$PID64" "bash run.sh --feature f --contract-change-apply $PID64"
[ "$RC" = 0 ] && [ "$CHANGE_LEFT" = 0 ] || fail "G8: 맞는 승인으로 통과·소모되지 않음(rc $RC, 남음 $CHANGE_LEFT)"
change_guard "$PID64" "bash run.sh --feature f --runner-approval --contract-change-apply $PID64"
[ "$RC" = 0 ] && [ "$CHANGE_LEFT" = 1 ] || fail "G8: 새 러너에 넘길 정확한 승인 표식이 소모됨(rc $RC)"
change_guard "$PID64" "bash run.sh --runner-approval --feature f --contract-change-apply $PID64"
[ "$RC" = 0 ] && [ "$CHANGE_LEFT" = 1 ] || fail "G8: 옵션을 앞에 둔 새 러너 승인 표식이 소모됨 (rc $RC)"
change_guard "$OTHER64" "bash run.sh --feature f --runner-approval --contract-change-apply $PID64"
[ "$RC" = 2 ] && [ "$CHANGE_LEFT" = 1 ] || fail "G8: 새 러너 옵션이 승인 대조를 우회함(rc $RC)"

change_guard "$GAP_A" "bash run.sh --feature fa --supersede-doc-gap $GAP_A"
[ "$RC" = 0 ] && [ "$CHANGE_LEFT" = 0 ] || fail "G8: DOC_GAP 닫기 승인으로 통과·소모되지 않음(rc $RC)"
change_guard "$GAP_A" "bash run.sh --feature fa --supersede-doc-gap $GAP_A; bash run.sh --feature fb --supersede-doc-gap $GAP_A"
[ "$RC" = 2 ] && [ "$CHANGE_LEFT" = 1 ] || fail "G8: 같은 대상의 두 실행이 하나의 승인으로 통과(rc $RC)"
change_guard "$PID64" "bash run.sh --contract-change-apply $PID64 && bash run.sh --contract-change-apply $OTHER64"
[ "$RC" = 2 ] && [ "$CHANGE_LEFT" = 1 ] || fail "G8: 한 명령의 두 대상이 하나의 승인으로 통과(rc $RC)"
change_guard "" "bash run.sh --feature f --contract-impact --json"
[ "$RC" = 0 ] || fail "G8: 읽기 전용 미리 보기가 막힘(rc $RC)"
pass "G8. 계약 변경 적용·DOC_GAP 닫기 — 대상(계획 ID / 피처:gap 이벤트:체크포인트 sha)이 같은 1회용 ALLOW_CONTRACT_CHANGE 가 있을 때만 통과(다른 계획·다른 피처·고정 문자열·두 실행은 차단, 미리 보기는 영향 없음)"
# ---------- G9 ---------- 편집 도구(Edit·Write·MultiEdit·NotebookEdit)로 러너 권위 파일 직접 변경 차단(AC-10)
edit_guard() { # 도구 경로 → RC·ERR
  RC=0
  jq -n --arg t "$1" --arg p "$2" --arg d "$GCWD" '{cwd:$d, tool_name:$t, tool_input:(if $t == "NotebookEdit" then {notebook_path:$p} else {file_path:$p, content:"x"} end)}' \
    | CLAUDE_PROJECT_DIR="$TMP/p" "$G" 2> "$TMP/err" || RC=$?
  ERR="$(cat "$TMP/err")"
}
W="$TMP/p/../p-feature-f1/.agent-work"
for f in feature-contract.json contract-state.json consensus-impl.json doc-gap-resume.json implementation-units.lock.json run-state.json units/01-core/done.json native-agent/pending.json contract-change/plans/x.json contract-change/txn.json; do
  for t in Edit Write MultiEdit; do
    edit_guard "$t" "$W/$f"; [ "$RC" = 2 ] && printf '%s' "$ERR" | grep -q '권위 파일' || fail "G9: $t 로 $f 직접 변경이 통과(rc $RC)"
  done
done
edit_guard NotebookEdit "$TMP/p/.agent-work/units/01-core/n.ipynb"; [ "$RC" = 2 ] || fail "G9: NotebookEdit 로 unit 기록 변경이 통과"
for f in contract-draft.toon decisions.jsonl notes.md request.txt record-decision.json reviews/designer-candidate-impl-round-02.toon reviews/designer-dispositions-impl-round-02.jsonl; do
  edit_guard Write "$W/$f"; [ "$RC" = 0 ] || fail "G9: 오케스트레이터·디자이너가 쓰는 파일 $f 쓰기가 막힘(rc $RC: $ERR)"
done
edit_guard Edit "$TMP/p/src/feature-contract.json"; [ "$RC" = 0 ] || fail "G9: .agent-work 밖의 같은 이름 파일이 막힘"
for rel in .agent-work/run-state.json ./.agent-work/run-state.json .agent-work/units/01-core/done.json ../p-feature-f1/.agent-work/feature-contract.json; do
  edit_guard Write "$rel"; [ "$RC" = 2 ] || fail "G9: 상대 경로 $rel 직접 변경이 통과(rc $RC)"
done
for rel in .agent-work/contract-draft.toon ./.agent-work/decisions.jsonl; do
  edit_guard Write "$rel"; [ "$RC" = 0 ] || fail "G9: 상대 경로 $rel 의 오케스트레이터 입력 쓰기가 막힘"
done
pass "G9. 편집 도구로 러너 권위 파일(정본·상태·체크포인트·lock·unit 기록·요청·계약 변경 기록) 직접 변경 차단 — 초안·원장·메모·답 입력은 통과"
# G10. Only an active native worker can duplicate its own queued first test.
wt="$(cd "$TMP/p-wt" && pwd -P)"; root="$(cd "$TMP/p" && pwd -P)"
nd="$wt/.agent-work/native-agent"; req="$nd/requests/native-1.json"
mkdir -p "$nd/requests"
jq -n --arg req "$req" '{role:"WORKER",request_id:"native-1",request_path:$req,slot:"WORKER|01-unit|worker"}' > "$nd/pending.json"
jq --arg wt "$wt" --arg root "$root" '.+{worktree_root:$wt,origin_root:$root,owner_session_id:"main",
  state:"DISPATCHED",agent_definition:"feature-worker",session_intent:"RESUME",resume_agent_id:"worker1",
  dispatch_attempt:{session_id:"main",tool_use_id:"dispatch1"},pre_state:{runner_targeted_argv:"[\"python3\",\"-B\",\"test.py\",\"Report\"]"}}' "$nd/pending.json" > "$req"
scheduled_test() { # expected-rc agent command
  local rc=0
  jq -n --arg c "cd $wt && $3" --arg a "$2" --arg d "$root" '{tool_name:"Bash", hook_event_name:"PreToolUse",
    cwd:$d, agent_type:"feature-worker",agent_id:$a,session_id:"main",tool_input:{command:$c}}' |
    CLAUDE_CONFIG_DIR="$TMP/claude" CLAUDE_PROJECT_DIR="$root" "$G" 2> "$TMP/err" || rc=$?
  [ "$rc" = "$1" ] && { [ "$rc" = 0 ] || grep -q '^NOT_RUN:' "$TMP/err"; } || fail "G10: $3 rc $rc, expected $1"
}
scheduled_test 2 worker1 "python3 -B test.py Report 2>&1 | tail -3"
scheduled_test 0 worker2 "python3 -B test.py Report"
scheduled_test 0 worker1 "python3 -B test.py Report.test_error"
scheduled_test 0 worker1 "echo python3 -B test.py Report"
FEATURE_WORKER_TARGETED_GUARD=0 scheduled_test 0 worker1 "python3 -B test.py Report"
jq '.state="DISPATCHING" | .session_intent="NEW" | del(.resume_agent_id)' "$req" > "$TMP/first"
cp "$TMP/first" "$req"
scheduled_test 0 worker1 "python3 -B test.py Report"
meta="$TMP/claude/projects/p/main/subagents"; mkdir -p "$meta"
echo '{"toolUseId":"dispatch1"}' > "$meta/agent-worker1.meta.json"
scheduled_test 2 worker1 "python3 -B test.py Report"
jq '.state="CONSUMED"' "$TMP/first" > "$req"
scheduled_test 0 worker1 "python3 -B test.py Report"
pass "G10. 정상 첫 구현의 동일 검사만 러너가 실행하며 진단·별도 세션·완료 요청에는 관여하지 않음"
echo "[SMOKE OK] bash guard"
