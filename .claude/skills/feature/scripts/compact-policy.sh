#!/usr/bin/env bash
# =============================================================
# 부모 오케스트레이터 조기 압축 설정 조회·후보 검사 — 읽기 전용 (모델 호출 0회)
# 파일 경로: .claude/skills/feature/scripts/compact-policy.sh
# 사용:
#   compact-policy.sh status                        claude 버전과 보이는 압축 입력(환경 변수·settings 파일)·문서화된 우선순위
#   compact-policy.sh plan [<tokens>|default] [--model <id>]
#       후보(default·100000·150000·200000·300000, 또는 config.sh 의 ORCHESTRATOR_AUTO_COMPACT_WINDOW)를 검사하고 공식 적용 경로를 출력한다.
#       인자가 없으면 설정된 후보, 그것도 없으면 비교 후보 전부를 검사한다. 모델 = --model, 없으면 CLAUDE_CODE_SESSION_ID 전사의 마지막 부모 요청 모델.
# 읽는 것: 환경 변수, settings 파일(프로젝트 .claude/settings.json·settings.local.json, 사용자 ${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json),
#   프로젝트 설정(lib/paths.sh 가 정한 config.sh)의 후보 값, ${CLAUDE_BIN:-claude} --version(실패하면 unknown), 세션 전사(모델 확인 — scripts/lib/parent-usage.sh 로).
# 쓰지 않는 것: 어떤 설정 파일도 쓰지 않고, 실행 중인 CLI 에 export 하지 않으며, 모델·effort 를 바꾸지 않는다.
# 종료 코드: 0 / 1 거부된 후보가 있음 / 2 사용법 오류.
# =============================================================
set -u
command -v jq >/dev/null 2>&1 || { echo "[COMPACT-POLICY] jq 없음" >&2; exit 1; }
SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPTS_DIR/lib/paths.sh"
feature_paths_establish
PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$PWD}"
USER_SETTINGS="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json"
MIN_WINDOW=100000
CANDIDATES="default 100000 150000 200000 300000"
COMPACT_ENV_VARS="CLAUDE_CODE_AUTO_COMPACT_WINDOW CLAUDE_AUTOCOMPACT_PCT_OVERRIDE DISABLE_AUTO_COMPACT DISABLE_COMPACT"

usage_error() { echo "[COMPACT-POLICY] 사용법 오류: $1" >&2; exit 2; }

model_window() { # model → 창 크기(토큰), 모르면 무출력
  case "$1" in
    claude-opus-5-5|claude-opus-5-6|claude-sonnet-5-5|claude-sonnet-5-6|claude-fable-5-2) echo 1000000;;
  esac
}

claude_version() {
  local v
  v="$("${CLAUDE_BIN:-claude}" --version 2>/dev/null | head -1)" || v=""
  printf '%s' "${v:-unknown}"
}

configured_candidate() { # config.sh 의 ORCHESTRATOR_AUTO_COMPACT_WINDOW (환경 값이 우선 — 템플릿 줄이 ${VAR:-} 다). config.sh 는 실행하지 않고 대입 줄만 읽는다
  local line v
  [ -z "${ORCHESTRATOR_AUTO_COMPACT_WINDOW:-}" ] || { printf '%s' "$ORCHESTRATOR_AUTO_COMPACT_WINDOW"; return 0; }
  [ -f "$FEATURE_CONFIG_FILE" ] || return 0
  line="$(grep -E '^[[:space:]]*(export[[:space:]]+)?ORCHESTRATOR_AUTO_COMPACT_WINDOW=' "$FEATURE_CONFIG_FILE" 2>/dev/null | tail -1)"
  v="${line#*ORCHESTRATOR_AUTO_COMPACT_WINDOW=}"
  v="$(sed -E 's/[[:space:]]+#.*$//; s/^"(.*)"$/\1/; s/^'"'"'(.*)'"'"'$/\1/; s/^\$\{ORCHESTRATOR_AUTO_COMPACT_WINDOW:-(.*)\}$/\1/' <<< "$v")"
  case "$v" in *[!A-Za-z0-9._-]*) v="";; esac
  printf '%s' "$v"
}

session_model() { # CLAUDE_CODE_SESSION_ID 전사의 마지막 부모 API 요청 모델(없으면 무출력)
  local sid="${CLAUDE_CODE_SESSION_ID:-}" m matches=()
  case "$sid" in ''|*[!A-Za-z0-9._-]*) return 0;; esac
  for m in "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/projects/*/"$sid".jsonl; do [ -f "$m" ] && matches+=("$m"); done
  [ "${#matches[@]}" -eq 1 ] || return 0
  export WORK_DIR=".agent-work"
  source "$SCRIPTS_DIR/lib/telemetry.sh" && source "$SCRIPTS_DIR/lib/parent-usage.sh" || return 0
  parent_usage_rows "${matches[0]}" "$sid" <(echo '{"features":[],"dispatch":{}}') 2>/dev/null \
    | jq -rs 'sort_by([(.request_at // ""), (.request_index // 0)]) | map(.model | strings | select(. != "")) | last // empty' 2>/dev/null
}

settings_view() { # label path
  if [ ! -f "$2" ]; then echo "  $1 $2: 없음"; return 0; fi
  jq -r --arg l "$1" --arg p "$2" --arg vars "$COMPACT_ENV_VARS" '
    def show: if . == null then "미설정" else tostring end;
    "  \($l) \($p): autoCompactWindow=\(.autoCompactWindow | show) autoCompactEnabled=\(.autoCompactEnabled | show)"
    + ([($vars | split(" "))[] as $k | select(.env[$k]? != null) | " env.\($k)=\(.env[$k] | show)"] | join(""))' "$2" 2>/dev/null \
    || echo "  $1 $2: JSON 으로 읽지 못함"
}

cmd_status() {
  local v
  echo "[COMPACT-POLICY] status — 읽기 전용(설정을 쓰지 않는다)"
  echo "claude 버전: $(claude_version)"
  echo "환경 변수(이 명령을 띄운 프로세스의 값 — 실행 중인 Claude Code 세션의 값이라는 증거가 아니다):"
  for v in $COMPACT_ENV_VARS; do
    if [ -n "${!v+x}" ]; then echo "  $v=${!v}"; else echo "  $v: 미설정"; fi
  done
  echo "별도 워커 교체 설정(셸에서 상속된 값만 표시, 프로젝트 설정 우선):"
  for v in WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS WORKER_SESSION_ROTATE_INPUT_TOKENS; do
    if [ -n "${!v+x}" ]; then echo "  $v=${!v}"; else echo "  $v: 미설정"; fi
  done
  echo "settings 파일:"
  settings_view project "$PROJECT_DIR/.claude/settings.json"
  settings_view local "$PROJECT_DIR/.claude/settings.local.json"
  settings_view user "$USER_SETTINGS"
  v="$(configured_candidate)"
  echo "ORCHESTRATOR_AUTO_COMPACT_WINDOW(config.sh 후보 — 적용하지 않는다): ${v:-미설정(기본 동작)}"
  echo "우선순위(문서화된 순서): CLAUDE_CODE_AUTO_COMPACT_WINDOW 환경 변수 > /autocompact(세션) > --autocompact(실행 인자) > autoCompactWindow(설정). settings 파일 env 블록의 값은 세션 시작 때 환경 변수로 들어간다(local > project > user)."
  echo "범위: 이 window 는 하위 에이전트에도 적용된다(부모 전용 제어가 아니다). 실제 압축 시점이나 엄격한 토큰 상한과 같지 않다. 실행 중인 세션이 어떤 값을 쓰는지는 그 세션에서 /autocompact 로 확인한다."
}

check_candidate() { # candidate model → 0 수용 / 1 거부 (사유 출력)
  local c="$1" model="$2" win
  if [ "$c" = default ]; then
    echo "- default: 수용 — 설정 없음(현행 기본 동작). 적용: 설정한 CLAUDE_CODE_AUTO_COMPACT_WINDOW·autoCompactWindow 를 지운다"
    return 0
  fi
  case "$c" in ''|*[!0-9]*) echo "- $c: 거부 — 정수 토큰 수가 아니다"; return 1;; esac
  [ "${#c}" -le 18 ] || { echo "- $c: 거부 — 셸 정수 범위 초과"; return 1; }
  if [ "$c" -lt "$MIN_WINDOW" ]; then echo "- $c: 거부 — $MIN_WINDOW 미만이다"; return 1; fi
  win="$(model_window "$model")"
  if [ -n "$win" ] && [ "$c" -gt "$win" ]; then echo "- $c: 거부 — 모델 $model 의 컨텍스트 창($win)보다 크다"; return 1; fi
  echo "- $c: 수용 — $( [ -n "$win" ] && echo "모델 $model 창 $win 이하" || echo "상한 미확인(모델 ${model:-미상}의 창 크기를 모른다)")"
  echo "    다음 Claude Code 세션에만 적용(설정 파일 불변): CLAUDE_CODE_AUTO_COMPACT_WINDOW=$c claude"
  echo "    적용(공식 경로 중 하나, 사람이 직접): 프로젝트 $PROJECT_DIR/.claude/settings.local.json 의 env 블록 {\"env\": {\"CLAUDE_CODE_AUTO_COMPACT_WINDOW\": \"$c\"}}"
  echo "      또는 세션에서 /autocompact $c — 사용자 모델별 설정에 저장된다(전역 변경, 다른 프로젝트에도 적용)."
  return 0
}

cmd_plan() {
  local tok="" model="" c rc=0 list
  while [ $# -gt 0 ]; do
    case "$1" in
      --model) model="${2:-}"; [ -n "$model" ] || usage_error "--model 에 값이 없다"; shift;;
      *) [ -z "$tok" ] || usage_error "후보는 하나만: '$1'"; tok="$1";;
    esac
    shift
  done
  [ -n "$model" ] || model="$(session_model)"
  if [ -n "$tok" ]; then list="$tok"
  else list="$(configured_candidate)"; [ -n "$list" ] || list="$CANDIDATES"; fi
  echo "[COMPACT-POLICY] plan — 읽기 전용(설정을 쓰지 않고, 실행 중인 CLI 에 export 하지 않으며, 모델·effort 를 바꾸지 않는다)"
  echo "모델: ${model:-미상}"
  for c in $list; do check_candidate "$c" "$model" || rc=1; done
  echo "주의: window 는 하위 에이전트에도 적용된다(부모 전용 아님). 실제 압축 시점·토큰 상한이 아니다. 실행 중인 세션이 새 값을 쓰는지는 /autocompact 로 확인한다 — 환경 변수를 지금 셸에 export 해도 이미 떠 있는 세션에는 적용되지 않는다."
  return "$rc"
}

case "${1:-}" in
  status) [ $# -eq 1 ] || usage_error "status 는 인자가 없다"; cmd_status;;
  plan) shift; cmd_plan "$@";;
  *) usage_error "status | plan [<tokens>|default] [--model <id>]";;
esac
