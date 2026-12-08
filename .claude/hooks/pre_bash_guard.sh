#!/bin/bash
# PreToolUse 훅 (matcher: Bash)
# "명시적 지시 전 커밋/푸시 금지"를 플래그 파일 방식으로 강제.
# 사용자가 커밋을 지시하면 Claude가 먼저 touch .claude/ALLOW_COMMIT 후 커밋.
# 플래그는 1회용 — 커밋 지시 없이 Claude가 임의 커밋하는 경로를 차단.

INPUT=$(cat)
CMD=$(echo "$INPUT" | jq -r '.tool_input.command // empty')
FLAG="$CLAUDE_PROJECT_DIR/.claude/ALLOW_COMMIT"
# git 전역 옵션(-C 경로, -c 키=값, --no-pager 등) 뒤의 하위 명령도 같은 규칙으로 본다.
GIT='git([[:space:]]+(-[Cc][[:space:]]+[^[:space:]]+|--[a-z-]+(=[^[:space:]]+)?))*[[:space:]]+'
# 플래그는 모든 규칙을 통과한 뒤에만 소모한다 — 뒤 규칙이 막은 명령이 앞 규칙의 플래그를 써 버리지 않는다.
CONSUME=()

if echo "$CMD" | grep -qE "${GIT}(commit|push)"; then
  # force push는 플래그와 무관하게 항상 차단 (운영 안전성)
  if echo "$CMD" | grep -qE 'push\s+.*(--force|-f\b)'; then
    echo "차단: force push는 허용되지 않습니다." >&2
    exit 2
  fi
  if [ ! -f "$FLAG" ]; then
    echo "차단: 사용자의 명시적 커밋/푸시 지시가 필요합니다. 지시를 받았다면 'touch .claude/ALLOW_COMMIT' 후 재시도하세요." >&2
    exit 2
  fi
  CONSUME+=("$FLAG")
fi

# 파일 삭제 가드: rm/unlink/git rm/find -delete 차단 (.agent-work·임시 경로 제외).
# 파이프라인 워커(리뷰·수정 세션)는 지시 여부와 무관하게 삭제 금지 — 대상·사유를 보고만 한다.
# 사용자에게 직접 삭제 지시를 받은 세션만 touch .claude/ALLOW_DELETE (1회용) 후 실행.
# 면제는 명령 조각(; & && || | ( ) { } ` $( 줄바꿈)마다 rm/unlink 의 모든 대상이 면제 경로 아래이고 '..' 이 없을 때만이다.
# 리다이렉션(2>/dev/null, >&2, > 파일)은 대상이 아니다. 탐지는 됐는데 rm/unlink 단어를 못 찾으면 면제하지 않는다.
rm_exempt() {
  local seg w found operand seen="" skip_next=""
  local -a words
  while IFS= read -r seg; do
    set -f; read -ra words <<< "$seg"; set +f
    found=""; skip_next=""
    for w in ${words[@]+"${words[@]}"}; do
      if [ -n "$skip_next" ]; then skip_next=""; continue; fi
      if [ -z "$found" ]; then
        case "$w" in rm|unlink) found=1; seen=1;; esac
        continue
      fi
      case "$w" in
        '>'|'>>'|'<'|[0-9]'>'|[0-9]'>>'|'&>'|'&>>') skip_next=1; continue;;
        '>'*|'<'*|[0-9]'>'*|[0-9]'<'*|'&>'*) continue;;
        -*) continue;;
      esac
      operand="${w#[\"\']}"; operand="${operand%[\"\']}"
      case "$operand" in *..*) return 1;; esac
      case "$operand" in .agent-work/*|/tmp/*|/private/tmp/*) found=2;; *) return 1;; esac
    done
    [ "$found" != 1 ] || return 1   # rm 뒤에 대상이 없다(xargs rm 등) — 무엇을 지우는지 알 수 없다
  done < <(printf '%s\n' "$CMD" | awk '{ gsub(/\$\(|\|\||&&|[;&|(){}`]/, "\n"); print }')
  [ -n "$seen" ] || return 1
  ! echo "$CMD" | grep -qE "${GIT}rm[[:space:]]|-delete([[:space:]]|\$)"
}
DELETE_FLAG="$CLAUDE_PROJECT_DIR/.claude/ALLOW_DELETE"
if echo "$CMD" | grep -qE "(^|[;&|({\`[:space:]])(rm|unlink)[[:space:]]|${GIT}rm[[:space:]]|-delete([[:space:]]|\$)"; then
  if ! rm_exempt; then
    if [ ! -f "$DELETE_FLAG" ]; then
      echo "차단: 파일 삭제는 사용자의 명시적 지시가 필요합니다. 파이프라인 워커는 지시 여부와 무관하게 삭제 금지 — 삭제가 필요하면 대상과 사유를 결과 보고에 남기고 계속하세요. 사용자에게 직접 지시받은 오케스트레이터 세션만 'touch .claude/ALLOW_DELETE' 후 재시도(1회용, .agent-work·/tmp 하위는 플래그 불필요 — 같은 명령에 다른 대상이나 '..' 이 섞이면 면제되지 않는다)." >&2
      exit 2
    fi
    CONSUME+=("$DELETE_FLAG")
  fi
fi

# 원복 가드: 작업 트리 파일을 다른 시점의 내용으로 되돌리는 명령 차단.
# 같은 working tree 에서 다른 세션이 작업 중일 수 있고 git 은 변경 소유자를 기록하지 않는다 —
# 파이프라인 수정자·리뷰어는 지시 여부와 무관하게 원복 금지(범위 밖 변경은 보존 후 보고).
# 사용자에게 직접 지시받은 세션만 touch .claude/ALLOW_RESTORE (1회용) 후 실행.
RESTORE_FLAG="$CLAUDE_PROJECT_DIR/.claude/ALLOW_RESTORE"
if echo "$CMD" | grep -qE "${GIT}"'(restore[[:space:]]|checkout[[:space:]]+[^[:space:]]*[[:space:]]+--[[:space:]]|checkout[[:space:]]+--[[:space:]]|reset[[:space:]]+--(hard|merge)|stash[[:space:]]+(pop|apply|drop))'; then
  if [ ! -f "$RESTORE_FLAG" ]; then
    echo "차단: 작업 트리 원복(git restore/checkout -- /reset --hard/stash pop)은 사용자의 명시적 지시가 필요합니다. 파이프라인 수정자·리뷰어는 지시 여부와 무관하게 원복 금지 — 범위 밖 변경은 되돌리지 말고 대상·사유를 결과 보고(수정자는 disposition reason, 워커는 결과 JSON)에 남기세요(다른 세션의 작업일 수 있습니다). 사용자에게 직접 지시받은 세션만 'touch .claude/ALLOW_RESTORE' 후 재시도(1회용)." >&2
    exit 2
  fi
  CONSUME+=("$RESTORE_FLAG")
fi

if echo "$CMD" | grep -qE '(^|[;&|({!`[:space:]])(pgrep|pkill)[^;&|]*[[:space:]](-[a-zA-Z]*f[a-zA-Z]*|--full)([[:space:]]|$)'; then
  echo "차단: 이 명령 안의 pgrep -f / pkill -f 는 명령을 실행하는 셸 자신의 명령줄(같은 패턴 문자열이 들어 있다)과도 일치합니다. 그래서 pgrep 대기 루프는 끝나지 않고(백그라운드로 넘어가면 그 Agent 의 보고까지 막힙니다), pkill 은 자기 셸을 종료합니다. 오래 걸리는 명령은 run_in_background 로 띄우고 완료 알림을 기다리세요. 프로세스를 확인해야 하면 PID 로 확인하세요(kill -0 <PID>, ps -p <PID>)." >&2
  exit 2
fi

[ ${#CONSUME[@]} -eq 0 ] || rm -f "${CONSUME[@]}"   # 1회용 소모
exit 0
