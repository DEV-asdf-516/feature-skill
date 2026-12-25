#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/native-agent-definitions.sh
# native Agent 정의 파일 — 렌더링·등록 이름·보장, 사전 준비와 등록 증거 판정, 환경 사전 검사
# native-agent-bridge.sh 가 source 한다(함수 정의와 결과 전역의 초기값만). 직접 실행하지 않는다.
# =============================================================

# ---------- agent 정의 ----------
# 정의 파일은 메인 Claude Code 세션이 실제로 읽는 프로젝트(원본 저장소)의 .claude/agents/ 에 둔다 — 피처 worktree 가 아니다.
# 원본 저장소 = 이 스킬이 설치된 프로젝트(실행 엔진 위치). 피처 worktree 로 PROJECT_ROOT 가 바뀌어도 이 값은 그대로다.
# 공용 런타임은 어느 프로젝트에도 설치돼 있지 않다 — 런타임 위치에서 올라가지 않고 lib/paths.sh 가 확정한 원본만 쓴다.
native_origin_root() {
  if [ "${FEATURE_LAYOUT:-embedded}" = shared ]; then printf '%s' "$FEATURE_ORIGIN_ROOT"
  else printf '%s' "${FEATURE_ORIGIN_ROOT:-$(cd "$FEATURE_SKILL_DIR/../../.." && pwd)}"; fi
}
native_agents_dir() { printf '%s' "${FEATURE_NATIVE_AGENTS_DIR:-$(native_origin_root)/.claude/agents}"; }
native_definition_render() { # ROLE model effort → stdout
  local tmpl; tmpl="$(native_skill_dir)/agents/$(native_agent_name "$1").md"
  [ -f "$tmpl" ] || { echo "[FAIL] native agent 템플릿 없음: $tmpl — $(runtime_repair_hint)" >&2; return 1; }
  NATIVE_MODEL="$2" NATIVE_EFFORT="$3" NATIVE_MANAGED_MARKER="$NATIVE_MANAGED_MARKER" envsubst '${NATIVE_MODEL} ${NATIVE_EFFORT} ${NATIVE_MANAGED_MARKER}' < "$tmpl"
}
native_definition_name() { # ROLE model effort → 등록 이름(파일 이름이자 정의의 name 필드). 요청·훅·수용은 이 이름을 쓰고, 템플릿은 역할 이름(native_agent_name)으로 찾는다
  # 공용 배치는 내용마다 이름이 다르다 — 역할 이름 그대로 렌더링한 내용의 해시 앞 12자리. 한 프로젝트의 여러 버전·설정이 서로의 정의를 고쳐 쓰지 않는다.
  local name rendered
  name="$(native_agent_name "$1")" || return 1
  if [ "${FEATURE_LAYOUT:-embedded}" = shared ]; then
    rendered="$(native_definition_render "$1" "$2" "$3")" || return 1
    name="$name-$(printf '%s\n' "$rendered" | sha256_stdin | cut -c1-12)"
  fi
  printf '%s' "$name"
}
# 매 요청 직전: 설치된 정의가 지금의 모델·effort 로 렌더링한 것과 같은지 대조한다. 없거나(또는 이 스킬이 관리하는 파일이 낡았으면) 다시 쓴다.
# 공용 배치의 정의는 이름이 내용을 가리키므로 없을 때만 만든다 — 있는 파일의 내용이 다르면 관리 표식이 있어도 고쳐 쓰지 않고 중단한다.
# 사용자가 만든 같은 이름의 파일(관리 표식 없음)은 덮어쓰지 않고 중단한다. 다시 쓴 정의가 실제로 적용됐는지는 여기서 주장하지 않는다 —
# 수용 단계가 전사에서 관측한 모델·effort 를 요청과 대조한다(다르면 불수용).
NATIVE_DEF_PATH=""; NATIVE_DEF_SHA=""; NATIVE_DEF_WRITTEN=""   # NATIVE_DEF_WRITTEN: 이번 실행이 정의 파일을 새로 만들었으면 created, 고쳐 썼으면 updated
NATIVE_DEF_WANT=""; NATIVE_DEF_CURRENT=0; NATIVE_DEF_EXPECTED_SHA=""
# 읽기 전용(파일 쓰기 없음): 정의 경로(NATIVE_DEF_PATH)·지금 모델·effort 로 렌더링한 내용(NATIVE_DEF_WANT)·설치된 파일이 그것과 같은지(NATIVE_DEF_CURRENT 1/0)와,
# native_definition_ensure 가 끝난 뒤 그 파일이 가질 sha256(NATIVE_DEF_EXPECTED_SHA — 같으면 지금 파일의 해시, 아니면 다시 쓸 내용의 해시).
# native_definition_ensure 와 Feature Worker 원장 게이트(worker_native_ledger_gate)가 같은 판정을 쓴다.
native_definition_expected() { # ROLE model effort
  local name; name="$(native_definition_name "$1" "$2" "$3")" || return 1
  NATIVE_DEF_PATH="$(native_agents_dir)/$name.md"
  NATIVE_DEF_WANT="$(native_definition_render "$1" "$2" "$3" | sed "s/^name: $(native_agent_name "$1")\$/name: $name/")"
  [ -n "$NATIVE_DEF_WANT" ] || return 1
  if [ -f "$NATIVE_DEF_PATH" ] && [ "$(cat "$NATIVE_DEF_PATH")" = "$NATIVE_DEF_WANT" ]; then
    NATIVE_DEF_CURRENT=1; NATIVE_DEF_EXPECTED_SHA="$(native_sha256_file "$NATIVE_DEF_PATH")" || return 1
  else
    NATIVE_DEF_CURRENT=0; NATIVE_DEF_EXPECTED_SHA="$(printf '%s\n' "$NATIVE_DEF_WANT" | sha256_stdin)" || return 1
  fi
}
native_definition_ensure() { # ROLE model effort
  NATIVE_DEF_WRITTEN=""
  native_definition_expected "$1" "$2" "$3" || return 1
  if [ "$NATIVE_DEF_CURRENT" != 1 ]; then
    if [ -f "$NATIVE_DEF_PATH" ] && [ "${FEATURE_LAYOUT:-embedded}" = shared ]; then
      # 위의 대조 뒤에 다른 실행이 같은 정의를 먼저 게시했을 수 있다 — 지금 있는 내용으로 다시 본다(같으면 그대로 쓴다)
      [ "$(cat "$NATIVE_DEF_PATH")" = "$NATIVE_DEF_WANT" ] \
        || { echo "[FAIL] NATIVE_AGENT_DEFINITION_CONFLICT: $NATIVE_DEF_PATH 의 내용이 이름이 가리키는 정의와 다르다 — 덮어쓰지 않는다. 그 파일을 다른 이름으로 옮기거나 지운 뒤 재실행" >&2; return 1; }
    elif [ -f "$NATIVE_DEF_PATH" ]; then
      grep -Fq "$NATIVE_MANAGED_PREFIX" "$NATIVE_DEF_PATH" \
        || { echo "[FAIL] NATIVE_AGENT_DEFINITION_CONFLICT: $NATIVE_DEF_PATH 는 이 스킬이 관리하는 파일이 아니다(관리 표식 없음) — 덮어쓰지 않는다. 그 파일을 다른 이름으로 옮기거나 지운 뒤 재실행" >&2; return 1; }
      printf '%s\n' "$NATIVE_DEF_WANT" > "$NATIVE_DEF_PATH.tmp" && mv "$NATIVE_DEF_PATH.tmp" "$NATIVE_DEF_PATH" || return 1
      NATIVE_DEF_WRITTEN=updated
      echo "[native] agent 정의 갱신: $NATIVE_DEF_PATH (model $2, effort $3) — 실제 적용 여부는 결과 수용 때 관측값으로 대조한다" >&2
    else
      # 같은 프로젝트의 다른 피처가 같은 정의를 동시에 만들 수 있다 — 임시 파일을 나눠 쓰지 않는다
      mkdir -p "$(native_agents_dir)" && printf '%s\n' "$NATIVE_DEF_WANT" > "$NATIVE_DEF_PATH.tmp.$$" || return 1
      if [ "${FEATURE_LAYOUT:-embedded}" = shared ]; then
        # 공용 배치의 정의는 없을 때만 게시한다 — 하드 링크는 대상이 있으면 실패하므로 동시에 만든 다른 실행의 파일을 덮어쓰지 않는다
        if ln "$NATIVE_DEF_PATH.tmp.$$" "$NATIVE_DEF_PATH" 2>/dev/null; then
          NATIVE_DEF_WRITTEN=created
          echo "[native] agent 정의 생성: $NATIVE_DEF_PATH (model $2, effort $3)" >&2
        elif [ -f "$NATIVE_DEF_PATH" ] && [ "$(cat "$NATIVE_DEF_PATH")" = "$NATIVE_DEF_WANT" ]; then
          :   # 다른 실행이 같은 정의를 먼저 만들었다 — 쓰지 않고 그대로 쓴다
        else
          rm -f "$NATIVE_DEF_PATH.tmp.$$"
          echo "[FAIL] NATIVE_AGENT_DEFINITION_CONFLICT: $NATIVE_DEF_PATH 를 게시하지 못했거나 내용이 이름이 가리키는 정의와 다르다 — 덮어쓰지 않는다. 그 파일을 다른 이름으로 옮기거나 지운 뒤 재실행" >&2; return 1
        fi
        rm -f "$NATIVE_DEF_PATH.tmp.$$"
      else
        mv "$NATIVE_DEF_PATH.tmp.$$" "$NATIVE_DEF_PATH" || return 1
        NATIVE_DEF_WRITTEN=created
        echo "[native] agent 정의 생성: $NATIVE_DEF_PATH (model $2, effort $3)" >&2
      fi
    fi
  fi
  NATIVE_DEF_SHA="$(native_sha256_file "$NATIVE_DEF_PATH")"
}

# ---------- agent 정의 사전 준비 · 등록 증거 ----------
# Claude Code 는 세션(프로세스)을 시작할 때 .claude/agents/ 의 정의를 읽는다. 세션 도중에 만들거나 고친 정의는 그 세션이 등록했다는 보장이 없다
# (실측: 세션 시작 때 .claude/agents/ 가 없던 프로젝트에서 러너가 정의를 처음 쓴 11초 뒤의 dispatch 가 "Agent type '…' not found" 로 돌아왔다. 그 호출은
#  PreToolUse 훅이 이미 DISPATCHING 으로 기록한 뒤라 실행 여부 불명으로 남고 discard 로만 정리된다. 디렉터리가 있던 세션에서 새 정의를 감지하는지는 미검증).
# Shell 은 메인 세션의 Agent 등록 목록을 볼 수 없다. 그래서 대리 증거만 쓴다: 정의 파일의 수정 시각이 메인 Claude Code 프로세스(CLAUDE_PID — Claude Code 가
# Bash 도구 환경에 넣는다)의 시작보다 확실히 앞서면 "그 프로세스가 시작할 때 이미 있었다" = 등록 증거로 본다. 그 밖(이번 실행이 썼음·시작 후 수정·시각 불명·정밀도 부족)은 증거 없음이다.
# 이 판정은 요청을 발행하기 '전'에만 쓴다 — 증거가 없으면 요청을 만들지 않고 멈춘다. dispatch 뒤의 판정(DISPATCHING 의 실행 여부 불명·중복 dispatch 차단)은 그대로다.
# CLAUDE_PID 가 없거나 그 프로세스를 볼 수 없으면(터미널 단독 실행 등) 판정하지 않고 종전대로 진행한다 — 그 요청은 나중에 어느 세션이 dispatch 할지 모른다.
# 수집(native_claude_start·native_file_time)과 판정(native_order_verdict)을 나눈다 — 판정은 수집한 값만 본다. 정밀 시각은 검증된 런타임(feature-contract times)이 읽고,
# 런타임이 답하지 못하면 종전의 초 단위 값(ps 경과 시간·stat)으로 판정한다. 그 경로는 [FAIL] 을 내지 않는다(feature_contract 래퍼를 쓰지 않는 이유).
native_epoch_fmt() { date -d "@$1" '+%F %T' 2>/dev/null || date -r "$1" '+%F %T' 2>/dev/null || printf '%s' "$1"; }
native_start_fmt() { # 'precise <epoch_us>' | 'coarse <epoch_s>' → 사람이 읽는 시각
  local v="${1##* }"
  case "$1" in
    precise\ *) printf '%s.%06d' "$(native_epoch_fmt "$((10#$v / 1000000))")" "$((10#$v % 1000000))";;
    *) printf '%s(ps 추정 ±1초)' "$(native_epoch_fmt "$((10#$v))")";;
  esac
}
native_claude_start() { # → 'precise <epoch_us>' | 'coarse <epoch_s>'. CLAUDE_PID 가 없거나 형식이 틀리거나 그 프로세스를 볼 수 없으면 1(판정 없음)
  local pid="${CLAUDE_PID:-}" et d=0 h=0 m="" s="" a b c
  case "$pid" in ''|*[!0-9]*) return 1;; esac
  # etime 은 BSD·procps 모두 [[dd-]hh:]mm:ss 다(etimes 는 BSD 에 없다)
  et="$(ps -o etime= -p "$pid" 2>/dev/null | tr -d ' ')" || et=""
  case "$et" in ''|*[!0-9:-]*) return 1;; esac
  case "$et" in *-*) d="${et%%-*}"; et="${et#*-}";; esac
  IFS=: read -r a b c <<< "$et"
  if [ -n "${c:-}" ]; then h="$a"; m="$b"; s="$c"; else m="${a:-}"; s="${b:-}"; fi
  [ -n "$m" ] && [ -n "$s" ] || return 1
  case "$d$h$m$s" in *[!0-9]*) return 1;; esac
  native_claude_start_collect "$pid" "$(( $(date +%s) - (10#$d * 86400 + 10#$h * 3600 + 10#$m * 60 + 10#$s) ))"
}
native_claude_start_collect() { # pid coarse-epoch-s → 'precise <epoch_us>'(커널 기록) | 'coarse <epoch_s>'
  local out="" tag="" sec="" usec="" rest=""
  if runtime_artifact_verify "$FEATURE_SKILL_DIR/bin" > /dev/null 2>&1; then
    out="$("$(runtime_bin feature-contract)" times --pid "$1" 2>/dev/null)" || out=""
    IFS=$'\t' read -r tag sec usec rest <<< "${out%%$'\n'*}"
  fi
  if [ "$tag" = start ] && [[ "$sec" =~ ^[0-9]+$ ]] && [[ "$usec" =~ ^[0-9]+$ ]] && [ $((10#$usec)) -lt 1000000 ]; then
    printf 'precise %s' "$((10#$sec * 1000000 + 10#$usec))"
  else
    printf 'coarse %s' "$2"
  fi
}
native_file_time() { # path → '<sec> <nsec>'(런타임이 못 읽으면 stat 의 초 단위 '<sec> 0'). 둘 다 못 읽으면 1
  local out="" tag="" sec="" nsec="" rest=""
  if runtime_artifact_verify "$FEATURE_SKILL_DIR/bin" > /dev/null 2>&1; then
    out="$("$(runtime_bin feature-contract)" times "$1" 2>/dev/null)" || out=""
    IFS=$'\t' read -r tag sec nsec rest <<< "${out%%$'\n'*}"
  fi
  if [ "$tag" = mtime ] && [[ "$sec" =~ ^[0-9]+$ ]] && [[ "$nsec" =~ ^[0-9]+$ ]]; then
    printf '%s %s' "$((10#$sec))" "$((10#$nsec))"; return 0
  fi
  sec="$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null)" || sec=""
  [[ "$sec" =~ ^[0-9]+$ ]] || return 1
  printf '%s 0' "$((10#$sec))"
}
NATIVE_REG_DETAIL=""
# 순수 판정: 정수 나노초 구간 비교. 소수부가 0 이면 초 단위만 아는 값으로 보고 그 초 전체를 구간으로 둔다(0 으로 채워 같은 초의 선후를 정하지 않는다).
# ps 추정 시작은 (s-1, s+1) 이라 초 단위 파일과는 종전의 mtime + 2 <= started 규칙이 된다.
native_order_verdict() { # name written(created|updated|빈 값) file-time('<sec> <nsec>'|빈 값) start → 0 등록 증거 있음 / 1 없음(사유는 NATIVE_REG_DETAIL)
  local name="$1" fs fn fb fe sv sb se ftext label
  NATIVE_REG_DETAIL=""
  if [ -n "$2" ]; then
    NATIVE_REG_DETAIL="$name(이번 실행이 $([ "$2" = created ] && printf '새로 만듦' || printf '고쳐 씀'))"; return 1
  fi
  if [ -z "$3" ]; then NATIVE_REG_DETAIL="$name(수정 시각을 읽지 못함)"; return 1; fi
  fs="$((10#${3%% *}))"; fn="$((10#${3##* }))"; sv="$((10#${4##* }))"
  if [ "$fn" -ne 0 ]; then fb=$((fs * 1000000000 + fn)); fe=$((fb + 1)); else fb=$((fs * 1000000000)); fe=$((fb + 1000000000)); fi
  case "$4" in
    precise\ *) sb=$((sv * 1000)); se=$((sb + 1000));;
    *) sb=$(((sv - 1) * 1000000000)); se=$(((sv + 1) * 1000000000));;
  esac
  [ "$fe" -le "$sb" ] && return 0
  if [ "$fn" -ne 0 ]; then ftext="$(native_epoch_fmt "$fs").$(printf '%09d' "$fn")"; else ftext="$(native_epoch_fmt "$fs")(초 단위)"; fi
  if [ "$fb" -ge "$se" ]; then label='시작 후 수정'; else label='정밀도 부족: 선후 불명'; fi
  NATIVE_REG_DETAIL="$name(수정 $ftext, 시작 $(native_start_fmt "$4") — $label)"; return 1
}
native_definition_registered() { # def-path written start → native_order_verdict(파일 시각은 지금 읽는다), 그다음 세션 폴더
  local ft
  ft="$(native_file_time "$1")" || ft=""
  native_order_verdict "$(basename "$1")" "$2" "$ft" "$3" && native_definition_in_session "$1"
}
# Claude Code 는 세션 폴더와 그 상위의 .claude/agents 만 읽는다. 상위 폴더에서 연 세션은 하위 저장소의 정의를 아무리 오래됐어도 모른다 —
# 시각만 보면 통과하고, 유료 검증자 뒤 첫 dispatch 에서야 'Agent type … not found' 로 돌아온다. 폴더를 읽지 못하면 판정하지 않는다.
native_session_dir() { # → stdout: CLAUDE_PID 프로세스의 작업 폴더(물리 경로)
  local dir
  dir="$(readlink "/proc/$CLAUDE_PID/cwd" 2>/dev/null)" || dir="$(lsof -a -p "$CLAUDE_PID" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')"
  [ -n "$dir" ] && (cd "$dir" 2>/dev/null && pwd -P)
}
native_definition_in_session() { # def-path → 0 세션이 읽는 위치에 같은 정의가 있음(또는 알 수 없음) / 1 없음(NATIVE_REG_DETAIL)
  local name start dir
  name="$(basename "$1")"
  start="$(native_session_dir)" || return 0
  dir="$start"
  while :; do
    ! cmp -s "$dir/.claude/agents/$name" "$1" || return 0
    [ "$dir" != / ] && [ -n "$dir" ] || break
    dir="$(dirname "$dir")"
  done
  ! cmp -s "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/agents/$name" "$1" || return 0
  NATIVE_REG_DETAIL="$name(세션 폴더 $start 에서는 $(cd "$(dirname "$1")" && pwd -P) 를 읽지 않는다)"
  return 1
}
# 증거가 없을 때의 중단. 요청 state 는 건드리지 않는다(요청이 없거나 PREPARED 그대로다). 하위 루프에서도 같은 43 경로로 최상위 러너까지 올라가
# 러너가 NEED_USER NATIVE_AGENT_RESTART_REQUIRED 로 바꿔 돌려준다(feature-run.sh 의 native_on_rejected).
native_restart_required() { # entries start [request-note]
  local note="${3:-native 요청은 발행하지 않았다(모델 호출 0회 — dispatch 할 것이 없다)}" detail project
  case "$1" in *"(세션 폴더 "*)
    project="$(cd "$(native_agents_dir)/../.." && pwd -P)" || project="정의가 있는 저장소"
    native_restart_stop "이 Claude Code 세션이 다른 폴더에서 열려 다음 native Agent 정의를 모른다: $1. $note. 같은 폴더에서 다시 시작하거나 셸에서 cd 해도 풀리지 않는다 — 세션 폴더를 $project 로 바꾸거나 그 폴더에서 새 세션을 연 뒤 같은 feature-run 명령을 실행한다(피처 기록은 그대로 이어진다)";;
  esac
  detail="이 Claude Code 세션(CLAUDE_PID ${CLAUDE_PID:-?}, 시작 $(native_start_fmt "$2"))이 다음 native Agent 정의를 등록했다는 근거가 부족하다: $1 — 이 세션이 그 정의를 등록했다는 증거가 없다(세션 도중 생긴 정의로 dispatch 하면 'Agent type … not found' 로 돌아올 수 있고, 그 호출은 실행 여부 불명으로 남아 discard 로만 정리된다). $note. Claude Code 세션을 다시 시작(같은 대화 재개 — CLI 는 claude --continue 또는 --resume)한 뒤 같은 feature-run 명령을 재실행한다. 정의는 이미 디스크에 있다 — 설정을 바꾸지 않았다면 다시 쓰지 않고 통과한다"
  native_restart_stop "$detail"
}
native_restart_stop() { # detail — NATIVE_AGENT_RESTART_REQUIRED 중단의 공통 출구(요청 state 불변, exit 43)
  local detail="$1"
  echo "[STOP] NATIVE_AGENT_RESTART_REQUIRED: $detail" >&2
  { mkdir -p "$(native_dir)" && printf '%s\n' "NATIVE_AGENT_RESTART_REQUIRED: $detail" > "$(native_dir)/last-rejection.txt"; } 2>/dev/null || true
  ! declare -F native_on_rejected >/dev/null || native_on_rejected NATIVE_AGENT_RESTART_REQUIRED "$detail"
  exit "$NATIVE_EXIT_REJECTED"
}
# 요청 발행 직전(native_prepare): 이번 요청이 쓸 정의 하나를 본다.
native_definition_gate() { # def-path written
  local started
  if ! started="$(native_claude_start)"; then
    [ -z "$2" ] || echo "[native] CLAUDE_PID 가 없어(또는 그 프로세스를 볼 수 없어) 방금 쓴 agent 정의($1)의 등록 여부를 확인하지 않았다 — 이 요청을 dispatch 할 Claude Code 세션은 이 정의가 쓰인 뒤에 시작해야 한다" >&2
    return 0
  fi
  native_definition_registered "$1" "$2" "$started" || native_restart_required "$NATIVE_REG_DETAIL" "$started"
}
# native 로 라우팅되는 역할 전부의 정의를 지금의 config.sh 값으로 맞춰 쓴다(이미 같으면 그대로). native 가 아닌 역할의 예전 정의 파일은 지우지 않는다 —
# 남아 있어도 feature 요청 없이는 dispatch 되지 않는다(PreToolUse 훅이 막는다). 결과: NATIVE_PREP_REPORT(사람이 읽는 줄), NATIVE_PREP_DEFS(정의 경로<TAB>written 줄),
# NATIVE_PREP_NATIVE(native 역할 수), NATIVE_PREP_WROTE(이번에 쓴 수). 하나가 실패해도 나머지 역할은 계속 처리하고 1 을 돌려준다.
NATIVE_PREP_REPORT=""; NATIVE_PREP_DEFS=""; NATIVE_PREP_NATIVE=0; NATIVE_PREP_WROTE=0
native_definitions_ensure_all() {
  local r be model effort rc=0
  NATIVE_PREP_REPORT=""; NATIVE_PREP_DEFS=""; NATIVE_PREP_NATIVE=0; NATIVE_PREP_WROTE=0
  for r in DESIGNER VALIDATOR WORKER REVIEWER FIXER; do
    model="$(role_model "$r")"; effort="$(role_effort "$r")"
    if ! be="$(role_backend "$r")"; then
      NATIVE_PREP_REPORT="$NATIVE_PREP_REPORT  $r $model: 실패 — backend 를 정하지 못함(위 [FAIL])"$'\n'; rc=1; continue
    fi
    if [ "$be" != claude_native ]; then
      NATIVE_PREP_REPORT="$NATIVE_PREP_REPORT  $r $model → $be: native 가 아니다 — 정의를 쓰지 않는다"$'\n'; continue
    fi
    NATIVE_PREP_NATIVE=$((NATIVE_PREP_NATIVE + 1))
    if ! native_definition_ensure "$r" "$model" "$effort"; then
      NATIVE_PREP_REPORT="$NATIVE_PREP_REPORT  $r $model / effort $effort: 실패(위 [FAIL])"$'\n'; rc=1; continue
    fi
    [ -z "$NATIVE_DEF_WRITTEN" ] || NATIVE_PREP_WROTE=$((NATIVE_PREP_WROTE + 1))
    NATIVE_PREP_REPORT="$NATIVE_PREP_REPORT  $r $model / effort $effort → $NATIVE_DEF_PATH: ${NATIVE_DEF_WRITTEN:-unchanged}"$'\n'
    NATIVE_PREP_DEFS="$NATIVE_PREP_DEFS$NATIVE_DEF_PATH"$'\t'"$NATIVE_DEF_WRITTEN"$'\n'
  done
  return "$rc"
}
native_definitions_unregistered() { # start → NATIVE_PREP_DEFS 가운데 등록 증거가 없는 정의(쉼표로 이은 사유) 를 stdout
  local path written out=""
  while IFS=$'\t' read -r path written; do
    [ -n "$path" ] || continue
    native_definition_registered "$path" "$written" "$1" || out="$out${out:+, }$NATIVE_REG_DETAIL"
  done <<< "$NATIVE_PREP_DEFS"
  printf '%s' "$out"
}
# 처리되지 않은 요청이 PREPARED 일 때: 정의를 쓰지 않고 그 요청이 가리키는 정의만 본다(요청과 정의를 어긋나게 만들지 않는다).
# 증거가 없으면 요청을 PREPARED 그대로 두고 43 으로 멈춘다. PREPARED 가 아니면(DISPATCHING 이후) 아무것도 하지 않는다 — 이미 dispatch 를 시도했거나
# Agent 가 돌고 있을 수 있어 재시작을 요구하지 않는다(기존 판정 그대로).
# 부르는 곳: 러너의 피처 시작 확인(native_definitions_preflight)과, 같은 호출 지점의 재실행이 PREPARED 요청의 dispatch 를 다시 안내하기 직전(native_role_call).
# 뒤쪽은 합의·리뷰 루프를 단독으로 실행할 때(feature-run.sh 를 거치지 않아 preflight 가 없다)도 지난다 — 그 경로의 PREPARED 요청도 같은 게이트를 받는다.
# 정의 파일이 없거나 내용이 요청 발행 때(agent_definition_sha256)와 다르면 CLAUDE_PID 와 무관하게 멈춘다. 없는 정의로 dispatch 하면 'Agent type … not found' →
# DISPATCHING(실행 여부 불명)에 갇히고, 다른 정의로 dispatch 하면 Agent 가 다 돈 뒤 수용 단계(NATIVE_STALE_REQUEST)에서야 거부된다. 정의는 여기서 쓰지 않는다 —
# 복구는 사용자가 요청 발행 때의 설정으로 prepare-agents 를 실행하는 것이다(같은 설정이면 같은 내용이 나온다). 복구한 정의는 새로 쓰인 것이라 재시작도 필요하다.
native_prepared_request_gate() {
  local started path want have rid prole how
  [ "$(native_request_field '.state')" = PREPARED ] || return 0
  path="$(native_request_field '.agent_definition_path')"; want="$(native_request_field '.agent_definition_sha256')"
  rid="$(native_pending_field '.request_id')"; prole="$(native_pending_field '.role')"
  how=""
  if [ -z "$path" ] || [ -z "$want" ]; then how="요청에 agent 정의 경로·해시가 없다(손상된 요청)"
  elif [ ! -f "$path" ]; then how="요청이 가리키는 agent 정의 파일이 없다: $path"
  else
    have="$(native_sha256_file "$path")"
    [ "$have" = "$want" ] || how="agent 정의 파일($path)의 내용이 요청 발행 때와 다르다(요청 ${want:0:12}…, 지금 ${have:0:12}…) — 요청 발행 뒤 모델·effort·템플릿이 바뀌었다"
  fi
  if [ -n "$how" ]; then
    native_restart_stop "처리되지 않은 native 요청 $rid($prole, $(native_request_field '.model') / effort $(native_request_field '.effort'))을 dispatch 할 수 없다 — $how. 그대로 dispatch 하면 없는 정의는 'Agent type … not found' 로 실행 여부 불명(DISPATCHING)에 갇히고, 다른 정의는 Agent 가 다 돈 뒤 수용 단계에서 거부된다. 요청은 PREPARED 그대로 두었다(모델 호출 0회). 복구(사용자 결정 뒤): config.sh 의 모델·effort 를 요청 발행 때 값으로 둔 채 'bash $(native_skill_dir)/scripts/native-agent-bridge.sh prepare-agents' 로 정의를 다시 쓰고, Claude Code 세션을 다시 시작(같은 대화 재개)한 뒤 같은 명령을 재실행한다 — 정의가 요청 발행 때와 같아야 통과한다. 설정 변경이 의도라면 $(native_recovery_cmd discard "$rid") 로 요청을 치운다(작업 트리가 호출 전 상태일 때만). 정의 파일을 손으로 고치거나 복사해 넣지 않는다"
  fi
  started="$(native_claude_start)" || return 0
  native_definition_registered "$path" "" "$started" \
    || native_restart_required "$NATIVE_REG_DETAIL" "$started" "처리되지 않은 native 요청 $(native_pending_field '.request_id')($(native_pending_field '.role'))은 PREPARED 그대로 둔다(dispatch 하지 않았다 — 재시작한 세션에서 그 dispatch 를 한 번 보낸다)"
}
# 러너: 피처 실행의 첫 모델 호출 전(재개 stage 를 정한 뒤). 정의를 일괄로 맞춰 쓰고, 하나라도 등록 증거가 없으면 유료 호출(Codex 검증자 포함) 전에 멈춘다.
#   처리되지 않은 요청이 있으면 일괄로 쓰지 않고 native_prepared_request_gate 만 거친다.
native_definitions_preflight() {
  local started unreg
  if native_pending_present; then
    native_prepared_request_gate
    return 0
  fi
  native_definitions_ensure_all || return 1
  [ "$NATIVE_PREP_NATIVE" -gt 0 ] || return 0
  if ! started="$(native_claude_start)"; then
    [ "$NATIVE_PREP_WROTE" = 0 ] || echo "[native] agent 정의 ${NATIVE_PREP_WROTE}개를 썼지만 CLAUDE_PID 가 없어(또는 그 프로세스를 볼 수 없어) 등록 여부를 확인하지 않았다 — native 요청을 dispatch 할 Claude Code 세션은 지금 이후에 시작해야 한다" >&2
    return 0
  fi
  unreg="$(native_definitions_unregistered "$started")"
  [ -z "$unreg" ] || native_restart_required "$unreg" "$started"
}

# 런타임 모델·effort 를 바꾸는 전역 설정은 요청을 만들기 전에 막는다(관측 대조는 수용 단계에서 한 번 더).
native_env_precheck() { # model effort
  if [ -n "${CLAUDE_CODE_SUBAGENT_MODEL_FORCE:-}" ] && [ "${CLAUDE_CODE_SUBAGENT_MODEL_FORCE}" != 0 ]; then
    echo "[FAIL] NATIVE_MODEL_OVERRIDE: CLAUDE_CODE_SUBAGENT_MODEL_FORCE 가 켜져 있다 — agent 정의의 model($1)이 무시된다. 끄고 메인 세션을 다시 시작한 뒤 재실행" >&2; return 1
  fi
  if [ -n "${CLAUDE_CODE_EFFORT_LEVEL:-}" ] && [ "${CLAUDE_CODE_EFFORT_LEVEL}" != "$2" ]; then
    echo "[FAIL] NATIVE_EFFORT_OVERRIDE: CLAUDE_CODE_EFFORT_LEVEL=${CLAUDE_CODE_EFFORT_LEVEL} 가 agent 정의의 effort($2)보다 우선한다 — 해제하고 메인 세션을 다시 시작한 뒤 재실행" >&2; return 1
  fi
}
