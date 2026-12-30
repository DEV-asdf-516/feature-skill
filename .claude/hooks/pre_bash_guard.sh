#!/bin/bash
# PreToolUse 훅 (matcher: Bash · Edit · Write · MultiEdit · NotebookEdit — 편집 도구는 러너 권위 파일만 본다)
# "명시적 지시 전 커밋/푸시 금지"를 플래그 파일 방식으로 강제.
# 사용자가 커밋을 지시하면 touch .claude/ALLOW_COMMIT, 푸시를 지시하면 touch .claude/ALLOW_PUSH 후 실행.
# 플래그는 1회용이고 이 프로젝트 저장소(같은 저장소의 다른 worktree 포함)의 커밋·푸시에만 쓰인다.
# 능력 표식(feature-skill status·init 이 프로젝트의 이 파일에 있는지 본다 — 없으면 이 가드를 쓰는 기능이 승인 경계 없이 열린다):
# feature-skill-capability: contract-change-approval-v1
# feature-skill-capability: runner-contract-approval-v2

INPUT=$(cat)
# 파일 편집 도구(matcher Edit·Write·MultiEdit·NotebookEdit): 러너가 소유한 권위 파일(.agent-work 의 정본·상태·체크포인트·lock·unit 기록·요청·계약 변경 기록)은
# 도구로 직접 고치지 않는다 — 계약은 초안(contract-draft.toon), 사용자 답은 --record-decision·원장 append, 승인된 변경은 --contract-change-apply 로만 바뀐다.
# 같은 OS 계정의 다른 프로그램(셸 리디렉션 포함)은 이 훅이 막지 못한다. 그 경우는 러너가 수용 때 정본·ledger·체크포인트 지문으로 다시 검사해 멈춘다.
# (reviews/ 는 막지 않는다 — 디자이너가 그 아래 candidate·disposition 파일을 고치는 역할이다. 경로는 .agent-work 이름으로만 본다 — WORK_DIR 을 바꾼 프로젝트는 이 목록 밖이다)
case "$(echo "$INPUT" | jq -r '.tool_name // empty')" in
  Edit|Write|MultiEdit|NotebookEdit)
    FP="$(echo "$INPUT" | jq -r '.tool_input.file_path // .tool_input.notebook_path // empty')"
    REL="/$FP"; case "$REL" in */.agent-work/*) REL="${REL##*/.agent-work/}";; *) exit 0;; esac   # 절대·상대(.agent-work/…, ./.agent-work/…) 경로를 같은 값으로
    case "$REL" in
      parent-decision/draft.toon) exit 0;;
      decisions.jsonl)
        # Initial intake without a canonical contract is not a late answer.
        [ ! -f "$(dirname "$FP")/feature-contract.json" ] || {
          echo "차단: 확정 계약 뒤의 사용자 결정 원장은 --record-decision의 전용 경로를 사용한다." >&2; exit 2; }
        exit 0;;
      parent-decision/*|parent-decision-history/*|feature-contract.json|contract-state.json|consensus-*.json|user-escalation-resume-*.json|doc-gap-resume.json|review-impl.json|approved.fingerprint|\
      implementation-units.json|implementation-units.lock.json|feature-scope.json|feature-scope.lock.json|worker-baseline.tree|feature.json|run-state.json|\
      units/*|native-agent/*|contract-change/*|recovery/*)
        echo "차단: $FP 는 러너가 소유한 권위 파일입니다. Edit/Write 로 직접 고치지 않습니다 — 계약은 초안(.agent-work/contract-draft.toon)을 쓰고 일반 실행으로 수용하고, 사용자 답은 --record-decision 으로 기록하며, 워커 진입 뒤 계약 변경은 사용자가 승인한 계획을 --contract-change-apply 로 적용합니다(references/exit-states-resume.md). 상태가 이상하면 고치지 말고 그대로 사용자에게 보고하세요." >&2
        exit 2;;
    esac
    exit 0;;
esac
CMD=$(echo "$INPUT" | jq -r '.tool_input.command // empty')
CWD=$(echo "$INPUT" | jq -r '.cwd // empty')
[ -n "$CWD" ] || CWD="$PWD"
# git 전역 옵션(-C 경로, -c 키=값, --no-pager 등) 뒤의 하위 명령도 같은 규칙으로 본다. 옵션 값은 따옴표 안 공백을 포함할 수 있다.
ARG_RE='([^[:space:]"'"'"']|"[^"]*"|'"'"'[^'"'"']*'"'"')+'
GIT='git([[:space:]]+(-[Cc][[:space:]]+'"$ARG_RE"'|--[a-z-]+(='"$ARG_RE"')?))*[[:space:]]+'
# 플래그는 모든 규칙을 통과한 뒤에만 소모한다 — 뒤 규칙이 막은 명령이 앞 규칙의 플래그를 써 버리지 않는다.
CONSUME=()
# 명령 조각 경계: ; & && || | ( ) { } ` $( 줄바꿈
split_segments() { printf '%s\n' "$CMD" | awk '{ gsub(/\$\(|\|\||&&|[;&|(){}`]/, "\n"); print }'; }

# 같은 저장소의 worktree 는 git common dir 이 같다.
repo_of() {
  local d
  d=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && [ -n "$d" ] && (cd "$d" 2>/dev/null && pwd -P)
}
resolve_dir() { # 기준 디렉터리(빈 값 = 모름), 인자 → 절대 경로. 셸 확장이 필요한 인자는 확정할 수 없다.
  local a="$2"
  case "$a" in \"*\"|\'*\') a="${a:1:${#a}-2}";; esac
  case "$a" in ''|-|*[\"\'\$\`*?]*) return 1;; '~') a="$HOME";; '~/'*) a="$HOME/${a#\~/}";; '~'*) return 1;; esac
  case "$a" in /*) printf '%s' "$a";; *) [ -n "$1" ] || return 1; printf '%s/%s' "$1" "$a";; esac
}
# 커밋·푸시가 든 명령이 지원하는 형태는 '[cd 경로 &&] git … [&& git …]' 뿐이다.
# heredoc 본문과 따옴표 문자열(커밋 메시지)은 Q 로 바꾼 뒤 형태를 본다. 그 밖의 셸 문법은 해석하지 않고 거부한다.
SHAPE_TOK='[^[:space:];&|()<>`$\\]+'
SHAPE_RE='^[[:space:]]*(cd[[:blank:]]+'"$SHAPE_TOK"'[[:blank:]]*&&[[:space:]]*)?git([[:blank:]]+'"$SHAPE_TOK"')*([[:blank:]]*&&[[:space:]]*git([[:blank:]]+'"$SHAPE_TOK"')*)*[[:space:]]*$'
plain_shape() {
  printf '%s\n' "$CMD" | awk '
    skip { t = $0; sub(/^[ \t]+/, "", t); if (t == delim) skip = 0; next }
    { print
      if (match($0, /<<-?[ \t]*["\047]?[A-Za-z_][A-Za-z0-9_]*["\047]?/)) {
        delim = substr($0, RSTART, RLENGTH); sub(/^<<-?[ \t]*/, "", delim); gsub(/["\047]/, "", delim); skip = 1
      } }' | awk 'BEGIN { RS = "\001" } { gsub(/"[^"]*"|\047[^\047]*\047/, "Q"); printf "%s", $0 }'
}
commit_target_repos() { # 커밋·푸시하는 git 의 저장소를 한 줄씩 낸다. 지원 형태가 아니거나 확정할 수 없으면 실패.
  local seg dir="$CWD" gdir w i j n dq sq found="" plain
  local -a words
  ! echo "$CMD" | grep -qE 'GIT_DIR=|GIT_WORK_TREE=|--git-dir|--work-tree' || return 1
  plain=$(plain_shape)
  [[ "$plain" =~ $SHAPE_RE ]] || return 1
  local lead_re='^[[:space:]]*cd[[:space:]]+(([^[:space:]"'"'"'&;|()]|"[^"]*"|'"'"'[^'"'"']*'"'"')+)[[:space:]]*&&'
  if [[ "$CMD" =~ $lead_re ]]; then
    dir=$(resolve_dir "$CWD" "${BASH_REMATCH[1]}") || return 1
  fi
  while IFS= read -r seg; do
    set -f; read -ra words <<< "$seg"; set +f
    [ "${words[0]:-}" = git ] || continue
    n=${#words[@]}
    echo "$seg" | grep -qE "${GIT}(commit|push)" || continue
    found=1; gdir="$dir"; i=1
    while [ "$i" -lt "$n" ]; do
      w="${words[$i]}"
      case "$w" in
        -C|-c) # 값의 따옴표가 닫힐 때까지 다음 단어를 이어 붙인다
          j=$((i + 1)); w="${words[$j]:-}"
          while dq="${w//[^\"]/}"; sq="${w//[^\']/}"; [ $(( ${#dq} % 2 + ${#sq} % 2 )) -gt 0 ]; do
            j=$((j + 1)); [ "$j" -lt "$n" ] || return 1; w="$w ${words[$j]}"
          done
          [ "${words[$i]}" = -c ] || gdir=$(resolve_dir "$gdir" "$w") || return 1
          i=$((j + 1));;
        -*) i=$((i + 1));;
        *) break;;
      esac
    done
    [ -n "$gdir" ] && repo_of "$gdir" || return 1
  done < <(split_segments)
  [ -n "$found" ]
}

NEED_COMMIT=""; NEED_PUSH=""
! echo "$CMD" | grep -qE "${GIT}commit" || NEED_COMMIT=1
! echo "$CMD" | grep -qE "${GIT}push" || NEED_PUSH=1
if [ -n "$NEED_COMMIT$NEED_PUSH" ]; then
  # force push는 플래그와 무관하게 항상 차단 (운영 안전성)
  if echo "$CMD" | grep -qE 'push\s+.*(--force|-f\b)'; then
    echo "차단: force push는 허용되지 않습니다." >&2
    exit 2
  fi
  PROJECT_REPO=$(repo_of "$CLAUDE_PROJECT_DIR")
  if [ -z "$PROJECT_REPO" ] || ! TARGETS=$(commit_target_repos); then
    echo "차단: 이 명령이 커밋·푸시하는 저장소를 확정할 수 없습니다. 커밋·푸시가 든 명령은 '[cd 경로 &&] git … [&& git …]' 형태만 받습니다(경로는 그대로 적고 변수·명령 치환·--git-dir·GIT_DIR 없이, 메시지는 따옴표나 \"\$(cat <<'EOF' … EOF)\"). 승인 플래그는 이 프로젝트 저장소($CLAUDE_PROJECT_DIR)의 커밋·푸시에만 쓰입니다. 이 저장소가 대상이면 그 형태의 단독 명령으로 다시 실행하고, 다른 저장소면 사용자에게 그 저장소에서 직접 실행할 명령을 안내하세요." >&2
    exit 2
  fi
  while IFS= read -r target; do
    [ "$target" = "$PROJECT_REPO" ] && continue
    echo "차단: 커밋·푸시 대상 저장소($target)가 승인 플래그의 저장소($PROJECT_REPO)와 다릅니다. 다른 저장소의 커밋·푸시에는 이 저장소의 승인을 쓰지 않습니다 — 사용자에게 그 저장소에서 직접 실행할 명령을 안내하세요." >&2
    exit 2
  done <<< "$TARGETS"
  if [ -n "$NEED_COMMIT" ]; then
    if [ ! -f "$CLAUDE_PROJECT_DIR/.claude/ALLOW_COMMIT" ]; then
      echo "차단: 사용자의 명시적 커밋 지시가 필요합니다. 지시를 받았다면 'touch .claude/ALLOW_COMMIT' 후 재시도하세요(푸시는 별도 지시와 ALLOW_PUSH)." >&2
      exit 2
    fi
    CONSUME+=("$CLAUDE_PROJECT_DIR/.claude/ALLOW_COMMIT")
  fi
  if [ -n "$NEED_PUSH" ]; then
    if [ ! -f "$CLAUDE_PROJECT_DIR/.claude/ALLOW_PUSH" ]; then
      echo "차단: 사용자의 명시적 푸시 지시가 필요합니다. 지시를 받았다면 'touch .claude/ALLOW_PUSH' 후 재시도하세요(커밋 승인은 푸시를 허용하지 않습니다)." >&2
      exit 2
    fi
    CONSUME+=("$CLAUDE_PROJECT_DIR/.claude/ALLOW_PUSH")
  fi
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

# 계약 변경 승인 가드: 승인된 계약 변경 적용(--contract-change-apply <계획 ID>)과 pending DOC_GAP 닫기(--supersede-doc-gap <피처:gap 이벤트:체크포인트 sha>)는 사용자의 승인이 있어야 한다.
# 사용자에게 계획(또는 닫을 체크포인트)을 보이고 승인받은 오케스트레이터만 .claude/ALLOW_CONTRACT_CHANGE 에 그 대상 문자열 하나를 한 줄로 쓴 뒤 실행한다(1회용).
# 플래그 내용이 명령의 대상과 다르면 막는다 — 다른 계획·다른 피처·다른 gap 이벤트에 승인을 옮기지 않는다. 한 명령에 그 옵션이 둘 이상이면(같은 대상이라도) 막는다.
# 러너는 명령의 대상이 지금 계획·체크포인트와 같은지를 따로 본다. 같은 UID 의 직접 파일 쓰기는 이 훅이 막지 못한다(보안 경계가 아니라 정상 도구 경로의 승인 결속이다).
CHANGE_FLAG="$CLAUDE_PROJECT_DIR/.claude/ALLOW_CONTRACT_CHANGE"
if echo "$CMD" | grep -qE -- '--contract-change-apply|--supersede-doc-gap'; then
  change_targets="$( { echo "$CMD" | grep -oE -- '--contract-change-apply([[:space:]]+[^[:space:];&|]*)?' | awk '{print ($2 == "" ? "?" : $2)}'
                       echo "$CMD" | grep -oE -- '--supersede-doc-gap([[:space:]]+[^[:space:];&|]*)?' | awk '{print ($2 == "" ? "?" : $2)}'; } )"
  if [ "$(printf '%s\n' "$change_targets" | grep -c .)" != 1 ] || ! printf '%s' "$change_targets" | grep -qE '^([0-9a-f]{64}|[^:[:space:]]+:[^:[:space:]]+:[0-9a-f]{64})$'; then
    echo "차단: 계약 변경 적용·DOC_GAP 닫기는 한 명령에 대상 하나만 받습니다(--contract-change-apply <계획 ID 전체 64자> 또는 --supersede-doc-gap <피처 id>:<gap event_id>:<체크포인트 sha256>, 한 번만). 대상: $(printf '%s' "$change_targets" | paste -sd, -)" >&2
    exit 2
  fi
  if [ -L "$CHANGE_FLAG" ] || [ ! -f "$CHANGE_FLAG" ] || ! cmp -s "$CHANGE_FLAG" <(printf '%s\n' "$change_targets"); then
    echo "차단: 계약 변경 적용·DOC_GAP 닫기는 사용자의 명시적 승인이 필요합니다. 계획(또는 닫을 체크포인트)을 사용자에게 그대로 보이고 승인을 받았다면 'printf \"%s\\n\" $change_targets > .claude/ALLOW_CONTRACT_CHANGE' 후 재시도하세요(1회용, 이 대상에만 쓰인다). 파이프라인 워커·검증자·리뷰어·수정자는 승인과 무관하게 실행하지 않습니다." >&2
    exit 2
  fi
  # Older bound runners still require the original hook-owned one-time
  # consume. The new invocation owns consumption inside the locked runner.
  if ! printf '%s\n' "$CMD" | grep -qE -- '(^|[[:space:]])--runner-approval([[:space:]]|$)'; then
    CONSUME+=("$CHANGE_FLAG")
  fi
fi

if echo "$CMD" | grep -qE '(^|[;&|({!`[:space:]])(pgrep|pkill)[^;&|]*[[:space:]](-[a-zA-Z]*f[a-zA-Z]*|--full)([[:space:]]|$)'; then
  echo "차단: 이 명령 안의 pgrep -f / pkill -f 는 명령을 실행하는 셸 자신의 명령줄(같은 패턴 문자열이 들어 있다)과도 일치합니다. 그래서 pgrep 대기 루프는 끝나지 않고(백그라운드로 넘어가면 그 Agent 의 보고까지 막힙니다), pkill 은 자기 셸을 종료합니다. 오래 걸리는 명령은 run_in_background 로 띄우고 완료 알림을 기다리세요. 프로세스를 확인해야 하면 PID 로 확인하세요(kill -0 <PID>, ps -p <PID>)." >&2
  exit 2
fi

# An implementation worker may ask to repeat the exact check already scheduled at
# handoff. Match only literal argv with an optional worktree cd and output tail.
# Unrecognized shell syntax, other agents, stale requests and diagnostics pass
# through the existing permissions. Never evaluate text from the request or tool.
worker_repeats_targeted() {
  local line="$CMD" wt="$CWD" origin dir rid req who sid aid meta="" key=""
  [[ "$INPUT" == *feature-worker* ]] && [ "${FEATURE_WORKER_TARGETED_GUARD:-1}" != 0 ] || return 1
  [[ "$line" != *$'\n'* ]] || return 1
  if [[ "$line" == 'cd '*' && '* ]]; then
    wt="${line%% && *}"; wt="$(resolve_dir "$CWD" "${wt#cd }")" || return 1
    line="${line#* && }"
  fi
  [ -f "$wt/.agent-work/native-agent/pending.json" ] && [ -n "${CLAUDE_PROJECT_DIR:-}" ] || return 1
  wt="$(cd "$wt" && pwd -P)" && origin="$(cd "$CLAUDE_PROJECT_DIR" && pwd -P)" || return 1
  dir="$wt/.agent-work/native-agent"
  [ ! -L "$dir/pending.json" ] || return 1
  rid="$(jq -er 'select(.role=="WORKER") | .request_id' "$dir/pending.json")" || return 1
  [[ "$rid" =~ ^native-[A-Za-z0-9-]+$ ]] || return 1
  req="$dir/requests/$rid.json"
  [ -f "$req" ] && [ ! -L "$req" ] || return 1
  who="$(jq -er 'select(.tool_name=="Bash" and .hook_event_name=="PreToolUse") |
    [.session_id,.agent_id] | select(all(.[]; type=="string" and test("^[a-zA-Z0-9_-]+$"))) | @tsv' <<< "$INPUT")" || return 1
  IFS=$'\t' read -r sid aid <<< "$who"
  # Before a foreground Agent returns, its id may only be bound by Claude's sidecar.
  for meta in "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/projects/*/"$sid/subagents/agent-$aid.meta.json"; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    [ -z "$key" ] || return 1
    key="$(jq -er '.toolUseId | strings | select(length>0)' "$meta")" || return 1
  done
  jq -e --arg wt "$wt" --arg origin "$origin" --arg rid "$rid" --arg req "$req" --arg key "$key" \
    --arg cmd "$line" --slurpfile pending "$dir/pending.json" --slurpfile request "$req" '
    . as $event | $pending[0] as $p | $request[0] |
    select(($pending|length)==1 and ($request|length)==1 and .role=="WORKER" and
      (.state=="DISPATCHING" or .state=="DISPATCHED")) |
    select(.worktree_root==$wt and .origin_root==$origin and .request_id==$rid and .request_path==$req and
      $p.request_id==$rid and $p.request_path==$req and .slot==$p.slot and (.slot|test("^WORKER[|][^|]+[|]worker$")) and
      .owner_session_id==$event.session_id and .dispatch_attempt.session_id==$event.session_id and
      .agent_definition==$event.agent_type and (.agent_definition|test("^feature-worker(-[a-f0-9]+)?$")) and
      ((.session_intent=="RESUME" and .resume_agent_id==$event.agent_id) or
       (.session_intent=="NEW" and (.dispatched_agent_id==$event.agent_id or
         ($key!="" and .dispatch_attempt.tool_use_id==$key))))) |
    (.pre_state.runner_targeted_argv | fromjson) as $a |
    select($a|type=="array" and length>0 and all(.[]; type=="string" and test("^[-a-zA-Z0-9_./+@=:,]+$"))) |
    ($cmd | sub("([ ]+2>&1)?([ ]+[|][ ]+tail[ ]+(-n[ ]+|-)[0-9]+)?[ ]*$";"") | [splits(" +")]) as $got |
    ($got==$a or ($a[0]=="gradlew" and $got==(["./gradlew"]+$a[1:])))' <<< "$INPUT" >/dev/null
}
if worker_repeats_targeted 2>/dev/null; then
  echo "NOT_RUN: the runner executes this exact test immediately after the unit handoff. Do not retry or wrap it. If implementation is complete, return the unit result and leave this check to the runner." >&2
  exit 2
fi

[ ${#CONSUME[@]} -eq 0 ] || rm -f "${CONSUME[@]}"   # 1회용 소모
exit 0
