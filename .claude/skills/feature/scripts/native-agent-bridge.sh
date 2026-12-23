#!/usr/bin/env bash
# =============================================================
# Native Agent bridge — Shell ↔ 대화형 메인 Claude Code 세션의 네이티브 Agent 인계
# 파일 경로: .claude/skills/feature/scripts/native-agent-bridge.sh   (source 전용 — 로더(scripts/lib/bootstrap.sh)가 읽는다. 단독 실행은 맨 아래 'prepare-agents'/'redispatch'/'discard' 뿐이고, 그 진입은 프로세스당 한 번만 돈다)
#
# agent 정의(.claude/agents/feature-<역할>.md)는 호출 직전이 아니라 미리 만든다: feature-skill init 이 부르는 'prepare-agents' 가 native 로 라우팅되는 역할 전부를 쓰고,
# 러너는 피처 실행의 첫 모델 호출 전(native_definitions_preflight)·요청 발행 직전(native_definition_gate)·남은 PREPARED 요청을 다시 안내하기 직전(native_prepared_request_gate —
# 합의·리뷰 루프 단독 실행 포함)에 다시 대조한다. 메인 Claude Code 프로세스가
# 그 정의를 등록했다는 증거(정의 수정 시각 < CLAUDE_PID 프로세스 시작)가 없으면 요청을 만들지 않고 NATIVE_AGENT_RESTART_REQUIRED 로 멈춘다(아래 "agent 정의 사전 준비").
#
# Shell 은 현재 대화형 세션의 Agent 도구를 직접 부를 수 없다. 그래서 claude_native 로 라우팅된 역할 호출은 두 번에 나뉜다:
#   1차 실행  PREPARE  : 요청(requests/<id>.json) + 완전히 렌더링한 payload(requests/<id>.prompt.txt) + pending.json 을 원자적으로 쓰고
#                        exit $NATIVE_EXIT_REQUIRED(42) 로 최상위 러너까지 나간다. 이 시점에 모델 결과가 있다고 보지 않는다.
#   (메인)    DISPATCH : 메인 Claude Code 가 pending.json 의 dispatch 한 줄을 Agent(신규) / SendMessage(재개) 에 그대로 넘긴다.
#                        PreToolUse 훅(.claude/hooks/feature_native_agent.sh)이 요청을 검증하고 payload 원문으로 입력을 바꿔 넣는다(메인은 프롬프트를 옮겨 적지 않는다).
#   (훅)      CAPTURE  : SubagentStop 훅이 그 Agent 의 전사(agent_transcript_path)에서 원문 보고·agent id·실제 모델/effort·usage 를 읽어 results/<id>.capture.json 에 남긴다.
#   2차 실행  ACCEPT   : 같은 러너 명령 재실행 → 같은 호출 지점이 pending 을 만나 결속(요청 id·payload 해시·부모 세션·모델·effort·정의 해시·worktree·지문)을 검사하고,
#                        통과한 결과만 기존 CLI 경로와 같은 산출물($out / $raw)로 물질화한 뒤 호출자의 기존 게이트로 돌려준다.
# 상태: PREPARED → DISPATCHING → DISPATCHED → RESULT_READY → CONSUMED,  결속 실패는 REJECTED(자동 복구·자동 재호출·자동 fresh 없음).
#   DISPATCHING = PreToolUse 훅이 dispatch 시도를 기록했다(tool_use_id·메인 세션·전사 경로). 실행의 증거가 아니다 — 다른 PreToolUse 훅·권한 규칙이
#                 같은 호출을 거부했을 수 있다. DISPATCHED 는 PostToolUse 가 같은 tool_use_id 의 실행 성공을 확인했을 때만 된다.
#   DISPATCHING 에서 재실행하면 러너가 메인 전사에서 그 tool_use_id 의 도구 결과를 읽어 판정한다(native_dispatch_evidence):
#     거부 확인(DENIED)  → exit 43 NATIVE_DISPATCH_DENIED(요청 state 불변). 사용자 결정 뒤 'redispatch'(같은 요청을 PREPARED 로) 또는 'discard'.
#     Agent 정의 미발견("Agent type … not found")은 거부 종류가 함께 있어도 DENIED 가 아니다 — 실행 전 거부가 증명되지 않으므로 UNKNOWN(대기·재전송 금지).
#     그 밖(UNKNOWN/EXECUTED) → exit 42 로 대기. 실행 여부 불명인 요청은 다시 보내지 않는다(훅이 두 번째 dispatch 를 거부한다).
#   SubagentStop 은 PostToolUse 보다 먼저 올 수 있다 — DISPATCHING 에서도 전사 결속을 거쳐 RESULT_READY 가 된다.
# 메인이 요약·재작성한 텍스트는 어디에서도 결과 원본으로 읽지 않는다 — 읽는 것은 Claude Code 가 쓴 전사와 훅 페이로드뿐이다.
#
# 종료 코드(기존 0/1/2/3/4/5/6/7 과 겹치지 않는다):
#   42 NATIVE_AGENT_REQUIRED   메인이 dispatch 하고(또는 완료를 기다리고) 같은 명령을 재실행한다. 실패도 사용자 질문도 아니다.
#   43 NATIVE_RESULT_REJECTED  캡처된 결과·pending 이 현재 요청과 결속되지 않는다. 러너가 NEED_USER 로 바꿔 돌려준다.
# =============================================================

NATIVE_EXIT_REQUIRED=42
NATIVE_EXIT_REJECTED=43
NATIVE_REQUEST_VERSION=1
NATIVE_SESSION_LEDGER_VERSION=1
NATIVE_MANAGED_MARKER='# managed-by: feature-skill native-agent — do not edit by hand (the runner rewrites it from the model and effort in config.sh)'
NATIVE_MANAGED_PREFIX='# managed-by: feature-skill native-agent'   # 관리 여부 판정 — 표식 문구가 바뀐 옛 설치본의 정의도 관리 파일로 본다

native_dir() { printf '%s' "$PROJECT_ROOT/$WORK_DIR/native-agent"; }
native_pending_file() { printf '%s' "$(native_dir)/pending.json"; }
native_sha256_file() { sha256_stdin < "$1"; }
native_bridge_file() { printf '%s' "${BASH_SOURCE[0]}"; }
native_skill_dir() { printf '%s' "$FEATURE_SKILL_DIR"; }

native_agent_name() { # ROLE → agent 정의 이름
  case "$1" in
    DESIGNER) printf 'feature-designer';; VALIDATOR) printf 'feature-validator';; WORKER) printf 'feature-worker';;
    REVIEWER) printf 'feature-reviewer';; FIXER) printf 'feature-fixer';; *) return 1;;
  esac
}

# 호출 지점 식별자(slot): 재실행이 같은 호출 지점에 돌아왔는지 판정한다. label 의 실행 시각(-YYYYMMDD-HHMMSS)과 검증자 key 의 invocation id 는
# 재실행마다 바뀌므로 넣지 않는다. 워커는 unit·태그가 같아도 label 이 같으므로 호출자가 NATIVE_SLOT_SCOPE(unit id)를 준다.
native_slot() { # ROLE label
  printf '%s|%s|%s' "$1" "${NATIVE_SLOT_SCOPE:-}" "$(printf '%s' "$2" | sed -E 's/-[0-9]{8}-[0-9]{6}$//')"
}

native_pending_field() { jq -r "$1" "$(native_pending_file)" 2>/dev/null; }
native_request_file() { native_pending_field '.request_path // empty'; }
native_request_field() { local f; f="$(native_request_file)"; [ -n "$f" ] && [ -f "$f" ] && jq -r "$1" "$f" 2>/dev/null; }
native_pending_present() { [ -f "$(native_pending_file)" ]; }
# 파일 하나의 여러 필드를 jq 한 번으로 읽는다(결과 대조처럼 필드마다 jq 를 띄우던 곳용). 각 값은 `$(jq -r <필터> 파일)` 과 같은 모양이다 — 줄바꿈·NUL 없는 문자열과
# 숫자·불리언·null 만 받는다. 그 밖(줄바꿈 문자열·배열·객체·값이 하나가 아닌 파일·읽기 실패)이면 1 — 부르는 쪽은 종전처럼 필드마다 읽는다. 결과는 NATIVE_FIELDS 배열
native_scalar_fields() { # file filter…
  local file="$1" prog="" f v; shift
  for f in "$@"; do prog="${prog:+$prog, }(($f) | flat)"; done
  NATIVE_FIELDS=()
  while IFS= read -r -d '' v; do NATIVE_FIELDS+=("$v"); done < <(jq -nj '
    def flat: if type == "string" then (if test("\n") or test("\u0000") then error("complex") else . end) elif type == "array" or type == "object" then error("complex") else tojson end;
    [inputs] | if length != 1 then error("count") else .[0] end | ['"$prog"'] | map(. + "\u0000") | add // ""' "$file" 2>/dev/null)
  [ "${#NATIVE_FIELDS[@]}" = "$#" ]
}
native_bind_fields() { # file prefix name=filter… — 이름마다 `$(jq -r <필터> 파일)` 과 같은 값을 <prefix><이름> 변수에 둔다(되면 jq 한 번, 아니면 필드마다)
  local file="$1" pre="$2" kv names=() filters=() i; shift 2
  for kv in "$@"; do names+=("${kv%%=*}"); filters+=("${kv#*=}"); done
  if native_scalar_fields "$file" "${filters[@]}"; then
    for i in "${!names[@]}"; do printf -v "$pre${names[$i]}" '%s' "${NATIVE_FIELDS[$i]}"; done
  else
    for i in "${!names[@]}"; do printf -v "$pre${names[$i]}" '%s' "$(jq -r "${filters[$i]}" "$file")"; done
  fi
}

# 이 호출 지점의 요청이 진행 중인가(재실행 pass) — 편집 역할 호출자가 호출 전 상태를 다시 계산하지 않고 요청에 저장된 값(native_pre_get)을 쓰게 한다.
native_resume_active() { # ROLE label
  native_pending_backend_guard   # 요청이 남아 있는데 그 역할이 더는 native 가 아니면 '호출 전' 구간을 다시 돌리기 전에 멈춘다(호출 전 기준 파일을 덮어쓰지 않는다)
  [ "$(role_backend "$1" 2>/dev/null)" = claude_native ] || return 1
  native_pending_present || return 1
  [ "$(native_pending_field '.slot')" = "$(native_slot "$1" "$2")" ]
}
# 워커 호출 지점 판정(러너의 재개 판정용): 진행 중인 native 요청이 WORKER 의 것이고 scope(unit id 또는 verify-fix/check-fix/review-gap)·tag 가 맞는가.
# slot = "WORKER|<scope>|<tag>" (native_slot). 인자를 생략하면 그 항목은 보지 않는다.
native_worker_pending() { # [scope] [tag]
  native_pending_present || return 1
  local role slot
  { IFS= read -r -d '' role && IFS= read -r -d '' slot; } < <(jq -nj "$JQ_SHELL_STR_DEF"'
    [inputs] | select(length == 1) | .[0] | (.role | shell_str) + "\u0000" + (.slot | shell_str) + "\u0000"' "$(native_pending_file)" 2>/dev/null) || return 1
  [ "$role" = WORKER ] || return 1
  [ -z "${1:-}" ] || [ "$(printf '%s' "$slot" | cut -d'|' -f2)" = "$1" ] || return 1
  [ -z "${2:-}" ] || [ "$(printf '%s' "$slot" | cut -d'|' -f3)" = "$2" ]
}
native_worker_pending_scope() { native_pending_field '.slot' | cut -d'|' -f2; }
native_worker_pending_tag() { native_pending_field '.slot' | cut -d'|' -f3; }
# 호출 전 상태 운반: 1차 실행에서 put(스테이징 파일) → PREPARE 가 요청의 pre_state 로 접는다. 재실행 pass 에서는 get.
# 다른 backend(codex / legacy claude CLI)에서는 put 이 스테이징 파일만 쓰고 아무도 읽지 않는다(동작 불변).
native_pre_put() { # KEY VALUE
  [ "${NATIVE_PRE_ENABLED:-0}" = 1 ] || return 0
  mkdir -p "$(native_dir)/pre.staging" && printf '%s' "$2" > "$(native_dir)/pre.staging/$1"
}
native_pre_begin() { # ROLE — 이 역할이 native 일 때만 운반을 켠다(이전 호출 지점의 스테이징은 비운다)
  NATIVE_PRE_ENABLED=0
  [ "$(role_backend "$1" 2>/dev/null)" = claude_native ] || return 0
  NATIVE_PRE_ENABLED=1
  mkdir -p "$(native_dir)/pre.staging" || return 1
  find "$(native_dir)/pre.staging" -type f -exec rm -f {} +
}
native_pre_get() { # KEY → 값(없으면 1)
  local f; f="$(native_request_file)"
  [ -n "$f" ] || return 1
  # 있음 판정(값마다 has — 마지막 값 기준)과 값 출력을 한 번에 한다
  jq -nr --arg k "$1" '[inputs] as $a
    | if ($a | length) > 0 and all($a[]; .pre_state | type == "object") and ($a[-1].pre_state | has($k)) then $a[].pre_state[$k]
      else error("absent") end' "$f" 2>/dev/null || return 1
}
native_pre_collect_json() {
  local d k out i=0 filter='{}' args=(); d="$(native_dir)/pre.staging"
  [ -d "$d" ] || { printf '{}'; return 0; }
  for k in "$d"/*; do
    [ -f "$k" ] || continue
    args+=(--arg "k$i" "${k##*/}" --rawfile "v$i" "$k"); filter="$filter + {(\$k$i): \$v$i}"; i=$((i + 1))
  done
  [ "$i" -gt 0 ] || { printf '{}'; return 0; }
  out="$(jq -nc "${args[@]}" "$filter")" || return 1
  printf '%s' "$out"
}

# 스킬 지문: 프롬프트 템플릿·스키마·agent 템플릿·이 브리지·계약 버전. 요청 발행 뒤 이것이 바뀌면 캡처된 결과는 낡은 계약의 것이다(불수용).
native_skill_fingerprint() {
  local sd; sd="$(native_skill_dir)"
  { find "$sd/prompts" "$sd/schemas" "$sd/agents" -type f 2>/dev/null | LC_ALL=C sort | while IFS= read -r f; do printf '%s %s\n' "$(native_sha256_file "$f")" "${f#$sd/}"; done
    printf 'bridge %s\n' "$(native_sha256_file "$(native_bridge_file)")"
    printf 'versions %s %s %s %s\n' "${FEATURE_RUNTIME_CONTRACT_VERSION:-}" "${VALIDATOR_CONTRACT_VERSION:-}" "${REVIEWER_CONTRACT_VERSION:-}" "${REVIEW_CHECKER_VERSION:-}"
  } | sha256_stdin
}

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

# ---------- 세션(backend 별 typed record — claude CLI 평문 파일·codex 원장과 섞지 않는다) ----------
native_session_ledger() { printf '%s' "$WORK_DIR/.session-$1.native.json"; }
NATIVE_SESSION_MODE=NEW; NATIVE_SESSION_AGENT_ID=""
native_session_begin() { # ROLE key model effort def_sha
  local role="$1" key="$2" ledger; ledger="$(native_session_ledger "$key")"
  NATIVE_SESSION_MODE=NEW; NATIVE_SESSION_AGENT_ID=""
  if [ -f "$WORK_DIR/.session-$key" ] || [ -f "$WORK_DIR/.session-$key.codex.json" ]; then
    echo "[FAIL] SESSION_CLI_MISMATCH: key '$key' 는 CLI 세션(claude -p 또는 codex)에 결속돼 있는데 지금은 native Agent 로 라우팅된다($role) — 묵시적 마이그레이션 없이 중단. 진행 중인 피처는 기존 backend 로 마치거나(config.sh CLAUDE_BACKEND 를 시작 시점 값으로) 새 attempt/단계(--new)로 시작" >&2
    return 1
  fi
  [ -f "$ledger" ] || return 0
  native_session_ledger_check "$role" "$key" "$3" "$4" "$5" || return 1
  NATIVE_SESSION_MODE=RESUME
  NATIVE_SESSION_AGENT_ID="$(jq -r '.agent_id' "$ledger")"
}
# native 세션 원장 검사(읽기 전용 — 파일 쓰기·전역 변경 없음). 원장이 있을 때만 부른다. 요청 발행(native_session_begin)과
# Feature Worker 세션 게이트(worker_native_ledger_gate — 세션 전제 확인·세션 교체로 원장을 은퇴시키기 전)가 이 함수 하나를 쓴다.
# 형식·key/role/backend·agent id·부모 세션 기록 → model/effort/계약 버전/project_root/agent 정의 해시 → 부모 세션(CLAUDE_CODE_SESSION_ID 가 있을 때) 순서로 보고,
# 어긋나면 사유를 stderr 에 쓰고 1. 조건식·|| 안에서 불려도 실패가 통과로 새지 않게 단계마다 상태를 직접 본다.
native_session_ledger_check() { # ROLE key model effort def_sha
  local role="$1" key="$2" ledger parent
  ledger="$(native_session_ledger "$key")"
  jq -e --argjson v "$NATIVE_SESSION_LEDGER_VERSION" --arg key "$key" --arg role "$role" \
    '.version==$v and .key==$key and .role==$role and .backend=="claude_native" and (.agent_id|type=="string" and length>0) and (.parent_session_id|type=="string" and length>0)' "$ledger" >/dev/null 2>&1 \
    || { echo "[FAIL] native 세션 원장이 깨졌거나 key/role 이 다름: $ledger — 자동 새 Agent 전환 없이 중단" >&2; return 1; }
  jq -e --arg model "$3" --arg effort "$4" --arg cv "$(role_contract_version "$role")" --arg root "$PROJECT_ROOT" --arg def "$5" \
    '.model==$model and .effort==$effort and ((.contract_version // "")|tostring)==$cv and .project_root==$root and .agent_definition_sha256==$def' "$ledger" >/dev/null 2>&1 \
    || { echo "[FAIL] SESSION_LEDGER_MISMATCH: $key native 원장(model/effort/contract/project_root/agent 정의)이 현재 설정과 다름 — 설정을 되돌리거나 새 attempt/단계로 시작한다(자동 재개·자동 fresh 없음)" >&2; return 1; }
  [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] || return 0
  parent="$(jq -r '.parent_session_id' "$ledger")" || { echo "[FAIL] native 세션 원장의 부모 세션을 읽지 못함: $ledger" >&2; return 1; }
  if [ "$parent" != "$CLAUDE_CODE_SESSION_ID" ]; then
    echo "[STOP] NATIVE_PARENT_SESSION_LOST: key '$key' 의 Agent($(jq -r '.agent_id' "$ledger"))는 메인 세션 $parent 에 결속돼 있는데 지금 메인 세션은 $CLAUDE_CODE_SESSION_ID 다 — 다른 세션에서는 그 Agent 를 재개할 수 없다. 묵시적 fresh Agent 를 만들지 않는다. 원래 세션을 재개(claude --resume)해 재실행하거나, 사용자가 재시작 방식(--new 등)을 명시하라" >&2
    return 1
  fi
}
native_session_stage() { # ROLE key model effort def_sha agent_id parent_session
  local ledger; ledger="$(native_session_ledger "$2")"
  jq -n --argjson v "$NATIVE_SESSION_LEDGER_VERSION" --arg key "$2" --arg role "$1" --arg model "$3" --arg effort "$4" --arg def "$5" \
    --arg aid "$6" --arg parent "$7" --arg cv "$(role_contract_version "$1")" --arg root "$PROJECT_ROOT" --arg now "$(date '+%FT%T%z')" \
    '{version:$v, key:$key, role:$role, backend:"claude_native", model:$model, effort:$effort, contract_version:$cv, project_root:$root,
      agent_definition_sha256:$def, agent_id:$aid, parent_session_id:$parent, created_at:$now, last_accepted_label:"", last_accepted_at:""}' \
    > "$ledger.new.tmp" && mv "$ledger.new.tmp" "$ledger.new"
}
native_session_accept() { # ROLE key label
  local ledger; ledger="$(native_session_ledger "$2")"
  if [ -f "$ledger.new" ]; then mv "$ledger.new" "$ledger"; fi
  [ -f "$ledger" ] || { echo "[FAIL] $2: 확정할 native Agent 세션이 없음 — 이번 호출의 캡처에서 agent id 를 얻지 못했다" >&2; return 1; }
  jq --arg label "$3" --arg now "$(date '+%FT%T%z')" '.last_accepted_label=$label | .last_accepted_at=$now' "$ledger" > "$ledger.tmp" && mv "$ledger.tmp" "$ledger" || return 1
  # 수용 표식: 이번에 수용한 호출의 요청(소비된 CONSUMED 요청)에 acceptance 를 남긴다 — 보고서가 accepted 와 consumed_not_accepted 를 가른다. 표식 실패는 수용을 막지 않는다.
  local req="" marked
  [ -z "${NATIVE_LAST_REQUEST_ID:-}" ] || req="$(native_dir)/requests/$NATIVE_LAST_REQUEST_ID.json"
  if [ -n "$req" ] && [ -f "$req" ] && jq -e --arg r "$1" '.role == $r and .state == "CONSUMED" and (has("acceptance") | not)' "$req" >/dev/null 2>&1; then
    marked="$(jq --arg l "$3" --arg now "$(date '+%FT%T%z')" '.acceptance = {label:$l, at:$now}' "$req")" && printf '%s\n' "$marked" | native_write_json "$req" \
      || echo "[WARN] native 수용 표식 기록 실패: $req" >&2
  fi
  return 0
}
# 소비됐지만 아직 수용 표식이 없는 이 호출 지점(slot)의 요청 중 가장 나중에 소비된 것의 request_id(없으면 빈 출력) — pending 포인터는 소비 때 옮겨져 남지 않는다.
native_consumed_request_id() { # SLOT
  local d; d="$(native_dir)/requests"
  ls "$d"/*.json >/dev/null 2>&1 || return 0
  jq -sr --arg s "$1" '[.[] | select(.state == "CONSUMED" and .slot == $s and (has("acceptance") | not))] | sort_by(.consumed_at) | last | .request_id // empty' "$d"/*.json 2>/dev/null || true
}

# 원본 저장소(메인 세션의 cwd 일 수 있다)의 작업 상태 스냅샷 — {"head":…,"tree":…}: tracked+untracked(gitignore 제외) 내용의 tree, .claude/agents(이 브리지가 쓰는 정의) 제외.
# worktree 와 같거나 git 저장소가 아니면 빈 출력(비교 대상 아님). 실패하면 1 — 호출자는 막지 않고 '비교 불가' 경고로 처리한다.
# 단계마다 상태를 직접 본다(호출자가 || 나 if 안에서 불러 errexit 가 꺼져도 실패가 '변경 없음'으로 새지 않는다). 임시 index 는 피처 worktree 의 native 디렉터리에 둔다(원본 작업 트리에 쓰지 않는다).
native_origin_snapshot() {
  local o idx head tree
  o="$(native_origin_root)"
  [ "$o" != "$PROJECT_ROOT" ] || return 0
  git -C "$o" rev-parse --show-toplevel >/dev/null 2>&1 || return 0
  mkdir -p "$(native_dir)" || return 1
  idx="$(native_dir)/.origin-snapshot-index.${BASHPID:-$$}"
  rm -f "$idx"
  if head="$(git -C "$o" rev-parse --verify -q HEAD 2>/dev/null)"; then
    GIT_INDEX_FILE="$idx" git -C "$o" read-tree HEAD 2>/dev/null || { rm -f "$idx"; return 1; }
  else
    head=""; GIT_INDEX_FILE="$idx" git -C "$o" read-tree --empty 2>/dev/null || { rm -f "$idx"; return 1; }
  fi
  GIT_INDEX_FILE="$idx" git -C "$o" add -A >/dev/null 2>&1 || { rm -f "$idx"; return 1; }
  GIT_INDEX_FILE="$idx" git -C "$o" rm -r -q --cached --ignore-unmatch -- .claude/agents >/dev/null 2>&1 || { rm -f "$idx"; return 1; }
  tree="$(GIT_INDEX_FILE="$idx" git -C "$o" write-tree 2>/dev/null)" || { rm -f "$idx"; return 1; }
  rm -f "$idx"
  [ -n "$tree" ] || return 1
  jq -nc --arg h "$head" --arg t "$tree" '{head:(if $h=="" then null else $h end), tree:$t}'
}
# 요청 발행 뒤 원본 저장소가 바뀌었으면 경고하고 기록한다 — 수용·redispatch 를 막지 않는다.
#   2026-11-30 사용자 결정: CLI 호출 시절처럼 다른 피처의 finalize·사용자 편집·커밋으로 정상 결과를 버리지 않는다(종전 NATIVE_WORKTREE_CONFUSION 불수용을 대체).
#   바뀐 경로가 Agent 의 원본 직접 수정인지 다른 변경인지는 구별하지 않는다 — 경로를 보여 주고 사용자가 확인한다(자동 원복 없음).
#   비교 기준은 언제나 요청 발행 시점이다(redispatch 가 기준을 다시 잡지 않는다 — 그 사이의 변경이 수용 때 경고에서 사라지지 않게).
#   기록: <native 디렉터리>/origin-changes.jsonl(append-only — DONE 사후 보고서가 NATIVE_ORIGIN_CHANGED 로 집계). 바뀌지 않았으면 출력·기록 없음. 항상 0 을 돌려준다.
native_origin_check() { # stage(accept|redispatch)
  local stage="$1" req o before now="" why="" paths='[]' total=0 shown hb ha
  req="$(native_request_file)"; o="$(native_origin_root)"
  before="$(jq -c 'if has("origin_snapshot") then .origin_snapshot
                   elif (.origin_state // "") != "" then {unavailable:"이 런타임 이전에 발행된 요청이라 원본 스냅샷이 없다"} else null end' "$req" 2>/dev/null)" \
    || before='{"unavailable":"요청 파일에서 원본 스냅샷을 읽지 못했다"}'
  [ -n "$before" ] && [ "$before" != null ] || return 0   # 발행 때 비교 대상이 아니었다(원본 = 작업 트리 또는 git 밖)
  if why="$(jq -r '.unavailable // empty' <<< "$before" 2>/dev/null)" && [ -n "$why" ]; then :
  elif ! now="$(native_origin_snapshot)"; then why="지금 원본 저장소 스냅샷을 만들지 못했다"
  elif [ -z "$now" ]; then why="지금 원본 저장소가 비교 대상이 아니다(작업 트리와 같거나 git 밖)"
  fi
  if [ -z "$why" ]; then
    [ "$(jq -c . <<< "$before")" != "$(jq -c . <<< "$now")" ] || return 0
    hb="$(jq -r '.head // ""' <<< "$before")"; ha="$(jq -r '.head // ""' <<< "$now")"
    if paths="$(git -C "$o" diff-tree -r --no-renames --name-status "$(jq -r .tree <<< "$before")" "$(jq -r .tree <<< "$now")" 2>/dev/null \
                | jq -R 'select(length > 0) | capture("^(?<status>[A-Z])[0-9]*\t(?<path>.*)$")' | jq -cs '.')"; then
      total="$(jq 'length' <<< "$paths")"
    else
      paths='[]'; total=null
    fi
  fi
  shown="$(jq -r 'map(.status + " " + .path) | .[0:20] | join(", ")' <<< "$paths" 2>/dev/null)"
  if [ -n "$why" ]; then
    echo "[WARN] NATIVE_ORIGIN_CHANGED($stage): 요청 $(jq -r '.request_id' "$req") — 원본 저장소($o)의 변경 여부를 비교할 수 없다: $why. 결과 처리는 막지 않는다 — Agent 가 worktree 대신 원본을 고치지 않았는지 직접 확인하라(자동 원복 없음)" >&2
  else
    echo "[WARN] NATIVE_ORIGIN_CHANGED($stage): 요청 $(jq -r '.request_id' "$req") 발행 뒤 원본 저장소($o)가 바뀌었다 — 결과 처리는 막지 않는다. 다른 피처의 finalize·사용자 편집일 수도, Agent 가 worktree 대신 원본을 고친 흔적일 수도 있다 — 확인하라(자동 원복 없음): HEAD ${hb:0:12}→${ha:0:12}, 경로 ${total}개${shown:+: $shown}" >&2
  fi
  jq -nc --arg now "$(date '+%FT%T%z')" --arg stage "$stage" --arg o "$o" --arg why "$why" --argjson b "$before" --argjson a "${now:-null}" --argjson p "$paths" --argjson n "$total" \
     --slurpfile r "$req" '{timestamp:$now, kind:"NATIVE_ORIGIN_CHANGED", stage:$stage, request_id:$r[0].request_id, role:$r[0].role, label:$r[0].label,
       worktree_root:$r[0].worktree_root, origin_root:$o, comparable:($why==""), reason:(if $why=="" then null else $why end),
       head_before:($b.head // null), head_after:($a.head // null), tree_before:($b.tree // null), tree_after:($a.tree // null), paths_total:$n, paths:($p | .[0:200])}' \
     >> "$(native_dir)/origin-changes.jsonl" 2>/dev/null \
     || echo "[WARN] 원본 변경 기록을 $(native_dir)/origin-changes.jsonl 에 남기지 못했다 — 위 경고 줄이 유일한 기록이다" >&2
  return 0
}

native_write_json() { # path  (stdin → 원자 쓰기)
  cat > "$1.tmp" && mv "$1.tmp" "$1"
}
# 요청 파일 잠금 — 훅(feature_native_agent.sh 의 req_lock)과 같은 규약: <요청 파일>.lock 디렉터리, 1분 넘은 잠금은 죽은 프로세스의 것으로 보고 치운다.
native_req_lock() { # request-file
  local l="$1.lock" i=0
  while ! mkdir "$l" 2>/dev/null; do
    if [ -n "$(find "$l" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then rmdir "$l" 2>/dev/null; continue; fi
    i=$((i + 1)); [ "$i" -lt 200 ] || return 1
    sleep 0.05
  done
}
native_req_unlock() { rmdir "$1.lock" 2>/dev/null || true; }
native_request_set() { # jq-filter [jq args...]  — 현재 pending 요청 갱신(원자, 훅과 직렬화)
  local f filter="$1" rc=0; shift; f="$(native_request_file)"
  native_req_lock "$f" || { echo "[FAIL] native 요청 파일 잠금 실패: $f.lock" >&2; return 1; }
  jq "$@" "$filter" "$f" > "$f.$$.tmp" && mv "$f.$$.tmp" "$f" || rc=1
  native_req_unlock "$f"
  return "$rc"
}

# ---------- dispatch 시도의 실행 여부 판정 ----------
# DISPATCHING 요청(PreToolUse 는 지났고 PostToolUse·SubagentStop 은 아직 없다)에 대해, 그 시도가 실행됐는지를 증거로만 가린다.
# 근거는 Claude Code 가 쓴 것뿐이다: 훅이 기록한 tool_use_id 와 메인 세션 전사(dispatch_attempt.transcript_path)의 그 도구 결과 레코드, subagent 전사.
#   DENIED   그 tool_use_id 의 tool_result 가 is_error 이고 toolDenialKind 가 알려진 '실행 전 거부' 종류다 → 도구(모델)는 실행되지 않았다.
#            (Claude Code 2.1.330 실측: 다른 PreToolUse 훅의 거부 = toolDenialKind "permission-rule", 내용 "PreToolUse:Agent hook error: …")
#   EXECUTED 실행된 흔적이 있다(캡처, PostToolUse 기록, 이 요청의 프롬프트를 받은 subagent 전사, 오류가 아닌 도구 결과).
#   UNKNOWN  그 밖 전부 — 전사 없음·결과 레코드 없음·모르는 형태의 오류. 불명은 거부가 아니다.
# 판정 순서: 실행 증거(EXECUTED) → Agent 정의 미발견 오류(UNKNOWN, NATIVE_EVID_REASON=AGENT_TYPE_NOT_FOUND) → 알려진 실행 전 거부(DENIED) → 그 밖(UNKNOWN).
#   "Agent type '<이름>' not found" 는 Agent 정의 로딩 실패다. 그 호출이 DISPATCHING 으로 기록된 뒤라면(PreToolUse 는 지났다) 다른 훅·도구 검증의 순서가 얽혀
#   메시지만으로 '실행 전 거부가 확정됐다'고 말할 수 없다 — 알려진 toolDenialKind 가 같은 레코드에 있어도 재전송 가능(DENIED)으로 올리지 않는다.
#   문구는 그 tool_use_id 의 tool_result 내용(잘라 내기 전 전체)에서만 찾는다. 레코드 단위 오류 필드(toolUseResult)는 그 레코드의 tool_result 가 하나뿐일 때만
#   같은 호출의 것으로 본다. 전사의 다른 도구 결과·다른 턴에 같은 문구가 있어도 영향이 없다. agent 이름·따옴표 모양은 가리지 않는다.
#   거부 정보(toolDenialKind · permissionDecision)도 레코드 단위 필드다 — 같은 규칙으로, 그 레코드의 tool_result 가 하나뿐일 때만 이 호출의 거부 증거로 쓴다.
#   tool_result 가 여럿인 레코드에서는 그 거부가 다른 도구 호출의 것일 수 있으므로 쓰지 않는다(DENIED 로 올리지 않는다 → UNKNOWN, 재전송 불가).
NATIVE_DENIAL_KINDS='["permission-rule","user-rejected","automode-blocked","automode-unavailable"]'
NATIVE_EVID=""; NATIVE_EVID_DETAIL=""; NATIVE_EVID_REASON=""
native_dispatch_evidence() {
  local req tu tp rec sub
  req="$(native_request_file)"; NATIVE_EVID=UNKNOWN; NATIVE_EVID_DETAIL=""; NATIVE_EVID_REASON=""
  tu="$(jq -r '.dispatch_attempt.tool_use_id // ""' "$req")"; tp="$(jq -r '.dispatch_attempt.transcript_path // ""' "$req")"
  if [ -f "$(native_capture_file)" ]; then NATIVE_EVID=EXECUTED; NATIVE_EVID_DETAIL="결과 캡처 파일이 있다"; return 0; fi
  if jq -e '.post_tool.launch_confirmed == true' "$req" >/dev/null 2>&1; then
    NATIVE_EVID=EXECUTED; NATIVE_EVID_DETAIL="PostToolUse 가 이 호출의 실행 성공을 기록했다"; return 0
  fi
  [ -n "$tu" ] || { NATIVE_EVID_DETAIL="dispatch 시도에 tool_use_id 가 기록되지 않았다"; return 0; }
  if [ -n "$tp" ] && [ -d "${tp%.jsonl}/subagents" ]; then
    sub="$(grep -lF "FEATURE-NATIVE-REQUEST $req" "${tp%.jsonl}/subagents"/*.jsonl 2>/dev/null | head -1 || true)"
    if [ -n "$sub" ]; then NATIVE_EVID=EXECUTED; NATIVE_EVID_DETAIL="이 요청의 프롬프트를 받은 subagent 전사가 있다: $sub"; return 0; fi
  fi
  [ -n "$tp" ] && [ -f "$tp" ] || { NATIVE_EVID_DETAIL="메인 세션 전사(${tp:-미기록})를 읽을 수 없다"; return 0; }
  # 그 tool_use_id 의 도구 결과 레코드(마지막 것). 큰 전사를 통째로 파싱하지 않도록 먼저 줄을 거른다.
  rec="$(grep -F "\"$tu\"" "$tp" 2>/dev/null | jq -c --arg tu "$tu" 'select(.type=="user" and (.message.content|type)=="array")
      | ([.message.content[] | select(.type=="tool_result")] | length) as $n
      | (.message.content[] | select(.type=="tool_result" and .tool_use_id==$tu)) as $r
      | ($r.content | if type=="string" then . else tostring end) as $full
      | (if $n == 1 and .toolUseResult != null then (.toolUseResult | if type=="string" then . else tostring end) else "" end) as $rec_err
      | {is_error:($r.is_error == true), results:$n,
         kind:(if $n == 1 then (.toolDenialKind // null) else null end), decision:(if $n == 1 then (.permissionDecision // null) else null end),
         agent_type_not_found:([$full, $rec_err] | any(test("agent type.{0,200}not found"; "i"))),
         text:($full | .[0:600])}' 2>/dev/null | tail -1 || true)"   # 단독 실행은 set -e·pipefail 이다 — 줄이 없어도 여기서 죽지 않는다
  [ -n "$rec" ] || { NATIVE_EVID_DETAIL="메인 세션 전사에 tool_use_id $tu 의 도구 결과가 아직 없다$(jq -r 'if .post_tool != null then " (PostToolUse 는 실행 확인으로 볼 수 없는 응답을 기록했다 — 형태 \(.post_tool.response_shape), 키 \(.post_tool.response_keys|tostring))" else "" end' "$req")"; return 0; }
  if printf '%s' "$rec" | jq -e '.is_error and .agent_type_not_found' >/dev/null 2>&1; then
    NATIVE_EVID_REASON=AGENT_TYPE_NOT_FOUND
    NATIVE_EVID_DETAIL="tool_use_id $tu 의 도구 결과가 Agent 정의 미발견 오류다(toolDenialKind $(printf '%s' "$rec" | jq -r '.kind // "없음"')) — 정의 로딩 실패이며 실행 전 거부가 증명되지 않는다. 거부 종류가 함께 있어도 재전송 가능한 거부로 보지 않는다(실행 여부 불명): $(printf '%s' "$rec" | jq -r '.text')"
  elif printf '%s' "$rec" | jq -e --argjson kinds "$NATIVE_DENIAL_KINDS" '.is_error and (.kind as $k | $kinds | index($k) != null)' >/dev/null 2>&1; then
    NATIVE_EVID=DENIED
    NATIVE_EVID_DETAIL="$(printf '%s' "$rec" | jq -r '"거부 종류 \(.kind)" + (if .decision != null then " / \(.decision.source // "?"):\(.decision.reasonCode // "?")" else "" end) + " — \(.text)"')"
  elif printf '%s' "$rec" | jq -e '.is_error' >/dev/null 2>&1; then
    NATIVE_EVID_DETAIL="tool_use_id $tu 의 도구 결과가 오류인데 알려진 '실행 전 거부' 종류가 아니다(toolDenialKind $(printf '%s' "$rec" | jq -r 'if .results > 1 then "판정 불가 — 같은 레코드에 도구 결과가 \(.results)개라 레코드 단위 거부 정보가 이 호출의 것인지 알 수 없다" else (.kind // "없음") end')) — 실행 여부 불명: $(printf '%s' "$rec" | jq -r '.text')"
  else
    NATIVE_EVID=EXECUTED; NATIVE_EVID_DETAIL="메인 세션 전사의 도구 결과가 성공이다 — 실행됐는데 PostToolUse 훅이 기록하지 못했다"
  fi
}
# 단독 복구 명령의 표기. 명령은 그 요청이 속한 프로젝트 루트(피처 worktree)에서 돌아야 한다 — 메인 세션의 cwd 는 보통 원본 저장소이므로 cd 를 함께 적는다.
native_recovery_cmd() { # redispatch|discard request-id
  printf 'cd %q && bash %q %s %s' "$PROJECT_ROOT" "$(native_bridge_file)" "$1" "$2"
}
# 요청 state 를 바꾸지 않는 중단(43): 낡은 것은 요청이 아니라 바깥 조건(설정·다른 훅의 거부)이다.
native_stop_keep_state() { # code detail recovery-line
  echo "[STOP] NATIVE_RESULT_REJECTED($1): $2" >&2
  echo "       요청: $(native_request_file) — 요청 state 는 바꾸지 않았다. 모델 호출 0회. 자동 재호출·자동 원복·자동 fresh 없음." >&2
  echo "       복구(사용자 결정 뒤): $3" >&2
  printf '%s\n' "$1: $2" > "$(native_dir)/last-rejection.txt" 2>/dev/null || true
  ! declare -F native_on_rejected >/dev/null || native_on_rejected "$1" "$2"
  exit "$NATIVE_EXIT_REJECTED"
}
# DISPATCHING 요청 위에서의 재실행: 거부가 확인되면 사용자에게 올리고(재시도·정리는 명시적 명령), 아니면 대기한다. 어느 쪽도 같은 요청을 스스로 다시 보내지 않는다.
native_dispatch_unconfirmed() {
  native_dispatch_evidence
  [ "$NATIVE_EVID" = DENIED ] || native_stop_required
  local id; id="$(native_request_field '.request_id')"
  native_stop_keep_state NATIVE_DISPATCH_DENIED \
    "native 요청 $id($(native_request_field '.role'), $(native_request_field '.model'))의 dispatch 가 실행 전에 거부됐다 — $(native_request_field '.dispatch_attempt.tool') tool_use_id $(native_request_field '.dispatch_attempt.tool_use_id'): $NATIVE_EVID_DETAIL. Agent 는 실행되지 않았다(모델 호출 아님). 같은 원인이면 다시 보내도 같은 거부가 난다 — 거부 원인을 사용자에게 그대로 보고한다. 다른 Agent 종류·다른 모델·claude -p 로 대체하지 않고, 거부한 훅을 끄지 않는다" \
    "거부 원인을 해소했으면 $(native_recovery_cmd redispatch "$id") — 같은 요청을 PREPARED 로 되돌린다(같은 dispatch 한 줄을 한 번 더 보낼 수 있다). 요청을 버리려면 $(native_recovery_cmd discard "$id")"
}

# ---------- 종료 ----------
# 결과 준비 뒤 다음 단계: 자동 재개 감시자가 있으면 메인은 재실행하지 않는다(완료 알림을 기다리는 것이 재개 조건이 아니다).
native_after_dispatch_text() {
  case "${NATIVE_CONTINUATION_STATUS:-}" in
    armed) printf '%s' "결과가 준비되면(RESULT_READY) 러너가 자동으로 재개한다(감시자: $(native_dir)/continuation/$(native_request_field '.request_id').json). 진행은 자동 재개가 소유한다 — 같은 명령을 다시 실행하지 않는다. 재개 결과(다음 dispatch·NEED_USER·DONE 등)는 [FEATURE-CONTINUATION] 알림 또는 [FEATURE-ENVELOPE v1] envelope 으로 온다. 상태 확인은 읽기 전용 명령으로 한다: $(printf 'bash %q status --dir %q' "$(native_skill_dir)/scripts/native-continuation.sh" "$(native_dir)"). 재실행은 알림이 수동 모드·감시자 시작 불가 또는 상실·dispatch 거부·소유 세션 종료·대기 상한 초과를 알릴 때만 한다."
      [ -z "${NATIVE_CONTINUATION_WAIT_CMD:-}" ] || printf '\n  [후속 대기 필요] 이 요청은 이미 dispatch 됐고 지금 감시 세대를 기다리는 깨우기가 없다 — 아래 명령을 Bash 도구로 run_in_background: true 로 한 번 실행한다(결과를 기다리기만 한다. 완료 알림이 오면 알림이 가리키는 출력 파일을 읽고 그 안내를 따른다. 실행하지 않으면 유휴 중에는 알림이 없고 다음 입력 때 알린다).\n    %s' "$NATIVE_CONTINUATION_WAIT_CMD";;
    no_progress) printf '%s' "[주의] 이 실행은 자동 재개였는데 같은 요청에서 다시 멈췄다 — 감시자를 다시 띄우지 않는다. 사용자에게 이 출력과 요청 상태를 보고한다.";;
    *) printf '%s' "자동 재개 감시가 없는 실행이다(${NATIVE_CONTINUATION_STATUS:-하위 루프·단독 실행}) — Agent 가 끝나면(완료 알림 또는 foreground 완료) 같은 명령을 재실행한다.";;
  esac
}
native_print_dispatch() {
  local f; f="$(native_request_file)"
  # 하위 루프가 42 로 끝나 상위 러너가 다시 출력하는 경우에도 판정 근거가 비지 않게 한다.
  [ "$(jq -r '.state' "$f" 2>/dev/null)" != DISPATCHING ] || [ -n "${NATIVE_EVID:-}" ] || native_dispatch_evidence
  # 요청을 발행한 실행이 CLAUDE_PID 를 보지 못해 [주의] 를 붙이는 PREPARED 요청: 지금 이 프로세스가 등록 증거를 확인할 수 있고 증거가 있으면 [주의] 를 뺀다
  # (재시작한 세션에서의 재실행 — 증거가 없으면 이 출력 전에 native_prepared_request_gate 가 멈췄다). 출력하는 프로세스가 직접 본다(하위 루프·상위 러너 어느 쪽이든).
  local def_checked="" def_path def_started
  if [ "$(jq -r '.state' "$f" 2>/dev/null)" = PREPARED ] && [ -n "$(jq -r '.agent_definition_written // ""' "$f" 2>/dev/null)" ]; then
    def_path="$(jq -r '.agent_definition_path // ""' "$f" 2>/dev/null)"
    if [ -n "$def_path" ] && [ -f "$def_path" ] && def_started="$(native_claude_start)" && native_definition_registered "$def_path" "" "$def_started"; then def_checked=1; fi
  fi
  # PREPARED 의 도구·인자·dispatch 한 줄·금지 줄은 자동 재개 envelope 과 같은 렌더러가 만든다(바이트 동일)
  local dispatch=""
  if [ "$(jq -r '.state' "$f" 2>/dev/null)" = PREPARED ]; then
    dispatch="$(bash "$(native_skill_dir)/scripts/native-envelope.sh" dispatch "$f")" || dispatch="  [ERROR] dispatch 안내를 만들지 못했다(scripts/native-envelope.sh) — dispatch 한 줄은 $f 의 dispatch_line 이다"
  fi
  jq -r '"[NATIVE_AGENT_REQUIRED] request \(.request_id) — \(.role) / \(.model) / effort \(.effort) / state \(.state)\n" +
    (if .state=="PREPARED" then
       $dispatch + "\n"
       + $after
       + "\n  결과를 직접 옮겨 적거나 요약해 넘기지 않는다."
       + "\n  도구 호출 자체가 오류·거부로 돌아오면(다른 훅의 거부 포함) 다시 보내지 않는다 — 바로 같은 feature-run 명령을 재실행해 러너의 판정(거부 확인 / 실행 여부 불명)을 받는다."
       + (if .agent_definition_written != null and $defchecked == "" then
            "\n  [주의] agent 정의 파일(\(.agent_definition_path))을 이번 실행이 \(if .agent_definition_written=="created" then "새로 만들었다" else "고쳐 썼다" end) — 러너가 메인 Claude Code 프로세스(CLAUDE_PID)를 확인하지 못해 그 정의의 등록 여부를 보지 않았다. "
            + "이 dispatch 를 보낼 세션이 이 정의가 쓰이기 전에 시작됐다면 보내지 말고 먼저 사용자에게 Claude Code 세션 재시작(같은 대화 재개)을 요청한다 — 요청은 PREPARED 그대로 남고, 재시작한 세션에서 이 dispatch 를 한 번 보낸다. "
            + "그대로 보내 \"Agent type \(.agent_definition) not found\" 로 돌아오면 PreToolUse 훅이 이미 시도를 기록해(DISPATCHING) 실행 여부 불명으로 남는다 — 세션을 재시작한 뒤에도 다시 보내지 않고 같은 feature-run 명령을 재실행해 러너가 낸 판정 근거를 사용자에게 보고한다. 다른 Agent 종류로 대체하지 않는다."
          else "" end)
     elif .state=="DISPATCHING" then
       "  dispatch 를 시도했지만(\(.dispatch_attempt.tool // "?") tool_use_id \(.dispatch_attempt.tool_use_id // "?"), \(.dispatch_attempt.at // "?")) 실행 확인(PostToolUse)도 결과 캡처도 없다 — 실행 여부 불명.\n" +
       "  판정 근거: \($evid) — \($evdetail)\n" +
       (if $evreason=="AGENT_TYPE_NOT_FOUND" then
          "  [Agent 정의 미발견] 도구가 \(.agent_definition) 정의를 찾지 못했다고 답했다(정의 파일 \(.agent_definition_path) — 세션 시작 뒤에 생겼거나 바뀐 정의는 Claude Code 세션을 재시작해야 읽힌다). " +
          "이 요청은 이미 DISPATCHING 이다: 세션을 재시작한 뒤에도 같은 dispatch 를 다시 보내지 않는다. 모델이 실행됐는지(진행 중인 Agent·작업 트리 변경)를 사용자와 확인하고, 사용자 결정 뒤 discard 로만 정리한다(작업 트리가 호출 전 tree 와 같아야 하고, 거부가 확인되지 않았다는 경고가 붙는다). redispatch 는 거부 증거가 없어 거절된다. " +
          "discard 뒤 재실행하기 전에 Claude Code 세션을 다시 시작한다 — 정의는 이미 디스크에 있으므로 새 세션이 시작할 때 읽고, 러너는 요청을 만들기 전에 그 등록 증거를 확인한다(native-agent-bridge.sh prepare-agents 로 미리 준비할 수도 있다).\n"
        else "" end) +
       "  다시 호출하지 않는다(훅이 같은 요청의 두 번째 dispatch 를 거부한다). " + $after + "\n" +
       "  도구 호출이 오류로 돌아왔거나 Agent 가 끝났는데도 이 상태면 그 사실과 위 근거를 사용자에게 보고한다(자동 재호출·자동 fresh 없음). 정리는 사용자 결정 뒤 discard 뿐이다."
     elif .state=="DISPATCHED" then
       "  실행이 확인됐고(\(.dispatched_at // "?"), agent \(.dispatched_agent_id // "?")) 결과가 아직 캡처되지 않았다 — 다시 호출하지 않는다. " + $after + "\n" +
       "  Agent 가 끝났는데도 이 상태면 SubagentStop 훅(.claude/hooks/feature_native_agent.sh)이 등록돼 있는지 확인하고 사용자에게 보고한다(자동 재호출·자동 fresh 없음)."
     else "  결과 캡처됨 — " + $after end) +
    "\n  요청: \(.request_path)"' --arg evid "${NATIVE_EVID:-}" --arg evdetail "${NATIVE_EVID_DETAIL:-}" --arg evreason "${NATIVE_EVID_REASON:-}" --arg defchecked "$def_checked" --arg dispatch "$dispatch" --arg after "$(native_after_dispatch_text)" "$f"
}
native_stop_required() {
  # 최상위 러너면 dispatch 안내 전에 자동 재개 감시자를 띄운다. 그 러너의 하위 루프면 안내를 상위 러너에 맡긴다(감시 준비 뒤 출력).
  ! declare -F native_continuation_arm >/dev/null || native_continuation_arm
  if declare -F native_on_required >/dev/null || [ -z "${FEATURE_NATIVE_DEFER_PRINT:-}" ]; then native_print_dispatch; fi
  ! declare -F native_on_required >/dev/null || native_on_required "$(native_request_field '.request_id')" "$(native_request_field '.state')"
  exit "$NATIVE_EXIT_REQUIRED"
}
native_reject() { # code detail
  local f; f="$(native_request_file)"
  # 출처가 결속된 실행(native_verify_binding 의 출처 검사 통과 뒤)의 거부: REJECTED 로 표시하기 전에 그 실행의 사용량 행(success=false, exit 43)을 남긴다.
  # 표시 뒤에 쓰면 중단 시 행을 잃는다(REJECTED 재실행은 재검증 없이 멈춘다). 모델은 관측 모델이 하나면 그 값, 아니면 요청 모델 + 비용 unknown.
  if [ "${NATIVE_SOURCE_BOUND:-0}" = 1 ] && [ -n "$f" ] && [ -f "$f" ] && [ "$(jq -r '.state' "$f")" = RESULT_READY ] && [ -f "$(native_capture_file)" ]; then
    local rej_model rej_cost=normal
    rej_model="$(jq -r 'if (.models_observed | type) == "array" and (.models_observed | length) == 1 then .models_observed[0] else empty end' "$(native_capture_file)" 2>/dev/null)"
    [ -n "$rej_model" ] || { rej_model="$(jq -r '.model' "$f")"; rej_cost=unknown; }
    native_log_usage "$(jq -r '.role' "$f")" "$rej_model" "$(jq -r '.label' "$f")" "$(jq -r '.request_id' "$f")" "$NATIVE_EXIT_REJECTED" "$1" "$rej_cost" \
      || echo "[WARN] 거부된 native 실행의 usage 기록 실패" >&2
  fi
  if [ -n "$f" ] && [ -f "$f" ]; then
    native_request_set '.state="REJECTED" | .rejection={code:$c, detail:$d, at:$now}' --arg c "$1" --arg d "$2" --arg now "$(date '+%FT%T%z')" || true
  fi
  echo "[STOP] NATIVE_RESULT_REJECTED($1): $2" >&2
  echo "       요청: ${f:-?} — 결과를 수용하지 않았고 자동 재호출·자동 원복·자동 fresh 도 하지 않는다. 그대로 재실행하면 모델 호출 0회로 같은 사유로 멈춘다." >&2
  echo "       복구(사용자 결정 뒤): $(native_recovery_cmd discard '<request_id>') — 작업 트리가 호출 전 상태일 때만 요청을 치운다(아니면 변경을 먼저 확인·정리)." >&2
  printf '%s\n' "$1: $2" > "$(native_dir)/last-rejection.txt" 2>/dev/null || true
  ! declare -F native_on_rejected >/dev/null || native_on_rejected "$1" "$2"
  exit "$NATIVE_EXIT_REJECTED"
}
# 처리되지 않은 native 요청이 남아 있는데 그 요청의 역할이 지금은 claude_native 로 라우팅되지 않는다(요청 발행 뒤 모델·CLAUDE_BACKEND·<ROLE>_CLI 변경).
# 호출 지점(slot)이 같아도 멈춘다 — 그대로 두면 dispatch 됐을 수 있는 Agent 와 별개로 CLI 가 같은 호출을 한 번 더 한다.
# 요청 state 는 건드리지 않는다: 낡은 것은 요청이 아니라 설정이므로, 설정을 되돌려 재실행하면 같은 요청이 그대로 이어진다(REJECTED 로 굳히지 않는다).
native_pending_backend_guard() {
  native_pending_present || return 0
  local prole be code=NATIVE_PENDING_BACKEND_CHANGED detail
  prole="$(native_pending_field '.role')"
  be="$(role_backend "$prole" 2>/dev/null)" || be=""
  [ "$be" != claude_native ] || return 0
  detail="처리되지 않은 native 요청($(native_pending_field '.request_id'), $prole, 호출 지점 '$(native_pending_field '.slot')', state $(native_request_field '.state'))이 있는데 지금 $prole 의 backend 는 '${be:-판정 불가}' 다(요청은 claude_native / $(native_request_field '.model')) — 요청 발행 뒤 모델·CLAUDE_BACKEND 가 바뀌었다. 남은 요청 위에서 다른 backend 를 호출하지 않는다. 설정을 요청 발행 시점으로 되돌려 재실행하면 같은 요청이 이어지고, backend 변경이 의도라면 사용자 결정 뒤 요청을 discard 한다"
  echo "[STOP] NATIVE_RESULT_REJECTED($code): $detail" >&2
  echo "       요청: $(native_request_file) — 요청 state 는 바꾸지 않았다. 모델 호출 0회. 자동 재호출·자동 원복·자동 fresh 없음." >&2
  echo "       복구(사용자 결정 뒤): 설정 원복 후 재실행, 또는 $(native_recovery_cmd discard '<request_id>') — 작업 트리가 호출 전 상태일 때만 요청을 치운다." >&2
  printf '%s\n' "$code: $detail" > "$(native_dir)/last-rejection.txt" 2>/dev/null || true
  ! declare -F native_on_rejected >/dev/null || native_on_rejected "$code" "$detail"
  exit "$NATIVE_EXIT_REJECTED"
}
# 모든 backend 의 역할 호출이 시작할 때 부른다: 다른 호출 지점의 native 요청이 남아 있으면 그 위에서 새 모델 호출을 하지 않는다.
# 같은 호출 지점이어도 그 요청의 역할이 더는 native 가 아니면 멈춘다(native_pending_backend_guard).
native_pending_guard() { # ROLE label
  native_pending_present || return 0
  native_pending_backend_guard
  [ "$(native_pending_field '.slot')" = "$(native_slot "$1" "$2")" ] && return 0
  native_reject NATIVE_PENDING_MISMATCH "처리되지 않은 native 요청($(native_pending_field '.request_id'), 호출 지점 '$(native_pending_field '.slot')', state $(native_request_field '.state'))이 있는데 러너가 다른 호출 지점('$(native_slot "$1" "$2")')에 도달했다 — 그 사이 문서·설정·체크포인트가 바뀌었다. 낡은 요청 위에서 새 호출을 하지 않는다"
}

# 역할 payload(= conventions + 역할 프롬프트 + 출력 계약). PREPARE 와 재실행 pass 의 대조가 같은 함수를 쓴다.
native_role_payload() { # prompt conv schema
  local p="$1" schema_json
  [ -z "$2" ] || p="$2"$'\n\n'"$1"
  if [ -n "$3" ]; then
    schema_json="$(jq -c . "$3")" || return 1
    p="$p
[OUTPUT CONTRACT]
Your final response MUST be exactly one JSON object that satisfies the JSON Schema below — only the object, with no explanation, preamble or code fence before or after it. The Shell validates it as is against this schema and the existing contract checks, and rejects a mismatching output without rewriting it.
$schema_json
[/OUTPUT CONTRACT]"
  fi
  printf '%s' "$p"
}

# ---------- PREPARE ----------
native_prepare() { # mode ROLE session label prompt conv schema
  local mode="$1" role="$2" session="$3" label="$4" prompt="$5" conv="$6" schema="$7"
  local model effort id dir req payload_file role_payload pre_tree origin_snap pre_state cost_budget
  model="$(role_model "$role")"; effort="$(role_effort "$role")"
  native_env_precheck "$model" "$effort" || return 1
  # 비용 예산을 설정했으면 그 예산을 요청에 싣는다 — PreToolUse 훅이 dispatch 직전에 같은 예산으로 다시 판정한다(없으면 요청 모양 그대로)
  cost_budget="$(cost_budget_request_json)" || return 1
  native_definition_ensure "$role" "$model" "$effort" || return 1
  # 이 세션이 그 정의를 등록했다는 증거가 없으면 요청을 만들지 않고 멈춘다(exit 43 → NEED_USER NATIVE_AGENT_RESTART_REQUIRED). 요청이 없으니 DISPATCHING 에 갇힐 호출도 없다.
  native_definition_gate "$NATIVE_DEF_PATH" "$NATIVE_DEF_WRITTEN"
  native_session_begin "$role" "$session" "$model" "$effort" "$NATIVE_DEF_SHA" || return 1
  dir="$(native_dir)"; mkdir -p "$dir/requests" "$dir/results" || return 1
  id="native-$(new_invocation_id)"; req="$dir/requests/$id.json"; payload_file="$dir/requests/$id.prompt.txt"
  pre_tree="$(snapshot_worktree_tree)" || { echo "[FAIL] native 요청: 호출 전 tree 스냅샷 실패" >&2; return 1; }
  # 원본 저장소 스냅샷 — 수용 때 원본 변경을 경고하는 기준(막지 않는다). 만들지 못해도 요청은 발행하고, 수용 때 '비교 불가'로 경고한다.
  if origin_snap="$(native_origin_snapshot)"; then [ -n "$origin_snap" ] || origin_snap='null'
  else
    origin_snap='{"unavailable":"요청 발행 때 원본 저장소 스냅샷을 만들지 못했다"}'
    echo "[WARN] native 요청: 원본 저장소($(native_origin_root)) 스냅샷을 만들지 못했다 — 이 요청은 수용 때 원본 변경을 비교하지 못한다(NATIVE_ORIGIN_CHANGED 비교 불가로 기록)" >&2
  fi
  pre_state="$(native_pre_collect_json)" || return 1
  role_payload="$(native_role_payload "$prompt" "$conv" "$schema")" || return 1
  { printf 'FEATURE-NATIVE-REQUEST %s\n' "$req"
    printf '[feature-skill handoff request — request_id %s / role %s / worktree_root %s]\n' "$id" "$role" "$PROJECT_ROOT"
    printf 'Perform only this one request. Every relative path in the role prompt below (including %s/…) is relative to worktree_root — use absolute paths prefixed with worktree_root for file tools, and start every Bash call with "cd %s && …". Do not create or edit files outside worktree_root (including the origin repository). No sub-Agents, background jobs or git commit/push.\n' "$WORK_DIR" "$PROJECT_ROOT"
    # 재개된 Agent 는 이전 턴의 파일 읽기 기록을 잃는다(2.1.330 실측: 재개 턴의 Edit 가 "File has not been read yet" 로 실패했는데도 완료를 보고) — 매 요청에 명시한다.
    printf 'Before editing a file, Read it again within this request (read records from earlier requests do not carry over). If a tool call ends in an error, fix the cause and retry, and do not report a change you could not apply as done.\n'
    printf '[/FEATURE-NATIVE-REQUEST]\n\n'
    printf '%s\n' "$role_payload"
  } > "$payload_file.tmp" && mv "$payload_file.tmp" "$payload_file" || return 1
  jq -n --argjson v "$NATIVE_REQUEST_VERSION" --arg id "$id" --arg feature "${FEATURE_ID:-}" --arg root "$PROJECT_ROOT" --arg origin "$(native_origin_root)" \
    --arg role "$role" --arg mode "$mode" --arg model "$model" --arg effort "$effort" --arg agent "$(basename "$NATIVE_DEF_PATH" .md)" \
    --arg defpath "$NATIVE_DEF_PATH" --arg defsha "$NATIVE_DEF_SHA" --arg defw "$NATIVE_DEF_WRITTEN" --arg session "$session" --arg intent "$NATIVE_SESSION_MODE" --arg resume "$NATIVE_SESSION_AGENT_ID" \
    --arg slot "$(native_slot "$role" "$label")" --arg label "$label" --arg ppath "$payload_file" --arg psha "$(printf '%s' "$role_payload" | sha256_stdin)" \
    --arg dsha "$(native_sha256_file "$payload_file")" --arg schema "$schema" --arg ssha "$([ -z "$schema" ] || native_sha256_file "$schema")" \
    --arg skill "$(native_skill_fingerprint)" --arg infp "${NATIVE_INPUT_FP:-}" --arg pre "$pre_tree" --argjson osnap "$origin_snap" \
    --arg owner "${CLAUDE_CODE_SESSION_ID:-}" --arg req "$req" --argjson prestate "$pre_state" --argjson cb "$cost_budget" --arg now "$(date '+%FT%T%z')" --arg rtid "$(binding_runtime_id)" \
    '{version:$v, request_id:$id, state:"PREPARED", feature_id:$feature, worktree_root:$root, origin_root:$origin, role:$role, mode:$mode,
      backend:"claude_native", model:$model, effort:$effort, agent_definition:$agent, agent_definition_path:$defpath, agent_definition_sha256:$defsha, agent_definition_written:(if $defw=="" then null else $defw end),
      session_key:$session, session_intent:$intent, resume_agent_id:(if $resume=="" then null else $resume end), slot:$slot, label:$label,
      request_path:$req, prompt_path:$ppath, prompt_sha256:$psha, dispatch_sha256:$dsha, dispatch_line:("FEATURE-NATIVE-DISPATCH " + $req),
      schema_path:(if $schema=="" then null else $schema end), schema_sha256:(if $ssha=="" then null else $ssha end),
      skill_fingerprint:$skill, input_fingerprint:$infp, pre_tree:$pre, origin_snapshot:$osnap,
      owner_session_id:(if $owner=="" then null else $owner end), pre_state:$prestate, created_at:$now}
     + (if $cb == null then {} else {cost_budget:$cb} end) + (if $rtid == "" then {} else {runtime_id:$rtid} end)' | native_write_json "$req" || return 1
  # 요청 파일이 먼저, pending 포인터가 나중 — 포인터가 가리키는 요청은 항상 완전하다.
  jq -n --arg id "$id" --arg req "$req" --arg slot "$(native_slot "$role" "$label")" --arg role "$role" --arg now "$(date '+%FT%T%z')" \
    '{version:1, request_id:$id, request_path:$req, slot:$slot, role:$role, created_at:$now}' | native_write_json "$(native_pending_file)" || return 1
}

# ---------- ACCEPT ----------
native_capture_file() { printf '%s' "$(native_dir)/results/$(native_request_field '.request_id').capture.json"; }
# 결속 검사: 하나라도 어긋나면 불수용(43). 보고 내용의 스키마·계약은 여기서 보지 않는다 — 호출자의 기존 게이트가 본다.
native_verify_binding() { # mode ROLE session label prompt conv schema
  local mode="$1" role="$2" session="$3" label="$4" prompt="$5" conv="$6" schema="$7" req cap v
  NATIVE_SOURCE_BOUND=0   # 출처 결속 검사를 모두 통과한 뒤에만 1 — native_reject 가 거부 실행의 사용량 행을 남길지 정한다
  req="$(native_request_file)"; cap="$(native_capture_file)"
  [ -f "$cap" ] || native_reject NATIVE_CAPTURE_MISSING "요청 state 는 RESULT_READY 인데 캡처 파일($cap)이 없다"
  jq -e '.version==1 and (.request_id|type=="string") and (.agent_id|type=="string" and length>0)' "$cap" >/dev/null 2>&1 \
    || native_reject NATIVE_CAPTURE_INVALID "캡처 파일 형식이 다르거나 agent id 가 없다: $cap"
  # 대조에 쓰는 요청·캡처 필드는 파일마다 jq 한 번으로 읽는다(native_bind_fields — 값은 같은 `jq -r` 출력). 실패 문구만 필요한 값은 그 자리에서 읽는다
  local r_request_id r_dispatch_sha256 r_prompt_path r_worktree_root r_role r_session_key r_agent_definition r_owner_session_id r_session_intent \
    r_resume_agent_id r_post_tool_agent_id r_model r_effort r_definition_path r_definition_sha256 r_skill_fingerprint r_input_fingerprint r_prompt_sha256 \
    c_request_id c_dispatch_observed c_agent_type c_session_id c_agent_id
  native_bind_fields "$req" r_ request_id=.request_id dispatch_sha256=.dispatch_sha256 prompt_path=.prompt_path worktree_root=.worktree_root role=.role \
    session_key=.session_key agent_definition=.agent_definition 'owner_session_id=.owner_session_id // ""' session_intent=.session_intent \
    resume_agent_id=.resume_agent_id 'post_tool_agent_id=.post_tool.agent_id // ""' model=.model effort=.effort definition_path=.agent_definition_path \
    definition_sha256=.agent_definition_sha256 skill_fingerprint=.skill_fingerprint input_fingerprint=.input_fingerprint prompt_sha256=.prompt_sha256
  native_bind_fields "$cap" c_ request_id=.request_id dispatch_observed=.dispatch_sha256_observed agent_type=.agent_type session_id=.session_id agent_id=.agent_id
  [ "$c_request_id" = "$r_request_id" ] || native_reject NATIVE_REQUEST_ID_MISMATCH "캡처의 request_id 가 pending 요청과 다르다"
  [ "$c_dispatch_observed" = "$r_dispatch_sha256" ] \
    || native_reject NATIVE_PROMPT_HASH_MISMATCH "Agent 가 실제로 받은 프롬프트의 해시($(jq -r '.dispatch_sha256_observed' "$cap"))가 요청의 payload 해시와 다르다 — 프롬프트가 바뀌거나 옮겨 적혔다"
  [ "$(native_sha256_file "$r_prompt_path")" = "$r_dispatch_sha256" ] \
    || native_reject NATIVE_PROMPT_HASH_MISMATCH "요청의 payload 파일이 발행 뒤 바뀌었다: $(jq -r '.prompt_path' "$req")"
  [ "$r_worktree_root" = "$PROJECT_ROOT" ] || native_reject NATIVE_WORKTREE_MISMATCH "요청의 worktree_root($(jq -r '.worktree_root' "$req"))가 지금 러너의 작업 트리($PROJECT_ROOT)와 다르다"
  [ "$r_role" = "$role" ] && [ "$r_session_key" = "$session" -o "$role" = VALIDATOR ] \
    || native_reject NATIVE_SESSION_MISMATCH "요청의 role/session key($(jq -r '.role + "/" + .session_key' "$req"))가 이 호출($role/$session)과 다르다"
  [ "$c_agent_type" = "$r_agent_definition" ] || native_reject NATIVE_AGENT_TYPE_MISMATCH "결과를 낸 Agent 종류($(jq -r '.agent_type' "$cap"))가 요청($(jq -r '.agent_definition' "$req"))과 다르다"
  v="$r_owner_session_id"
  [ -n "$v" ] && [ "$c_session_id" = "$v" ] || native_reject NATIVE_OWNER_SESSION_MISMATCH "결과를 낸 메인 세션($(jq -r '.session_id' "$cap"))이 요청을 소유한 세션(${v:-미기록})과 다르다"
  [ -z "${CLAUDE_CODE_SESSION_ID:-}" ] || [ "$CLAUDE_CODE_SESSION_ID" = "$v" ] || native_reject NATIVE_OWNER_SESSION_MISMATCH "지금 러너를 실행한 메인 세션($CLAUDE_CODE_SESSION_ID)이 요청을 소유한 세션($v)과 다르다 — 다른 세션의 결과를 가져오지 않는다"
  if [ "$r_session_intent" = RESUME ]; then
    [ "$c_agent_id" = "$r_resume_agent_id" ] || native_reject NATIVE_SESSION_MISMATCH "재개 요청인데 결과를 낸 agent id($(jq -r '.agent_id' "$cap"))가 결속된 Agent($(jq -r '.resume_agent_id' "$req"))와 다르다"
  fi
  v="$r_post_tool_agent_id"
  [ -z "$v" ] || [ "$v" = "$c_agent_id" ] || native_reject NATIVE_SESSION_MISMATCH "PostToolUse 가 보고한 agent id($v)와 전사의 agent id($(jq -r '.agent_id' "$cap"))가 다르다"
  NATIVE_SOURCE_BOUND=1
  # 실제 모델·effort: 전사에서 관측한 값이 요청과 정확히 같아야 한다. 관측하지 못했으면 정확성을 보장할 수 없으므로 수용하지 않는다.
  jq -e --arg m "$r_model" '(.models_observed|type=="array" and length==1) and .models_observed[0]==$m' "$cap" >/dev/null 2>&1 \
    || native_reject NATIVE_MODEL_MISMATCH "요청 모델 $(jq -r '.model' "$req") / 전사에서 관측한 모델 $(jq -c '.models_observed' "$cap") — fallback·전역 override·정의 미적용 가능성. 관측 불가도 불수용이다"
  jq -e --arg e "$r_effort" '(.efforts_observed|type=="array" and length==1) and .efforts_observed[0]==$e' "$cap" >/dev/null 2>&1 \
    || native_reject NATIVE_EFFORT_MISMATCH "요청 effort $(jq -r '.effort' "$req") / 전사에서 관측한 effort $(jq -c '.efforts_observed' "$cap")"
  [ "$r_model" = "$(role_model "$role")" ] && [ "$r_effort" = "$(role_effort "$role")" ] \
    || native_reject NATIVE_STALE_REQUEST "요청 발행 뒤 config.sh 의 $role 모델/effort 가 바뀌었다(요청 $(jq -r '.model + "/" + .effort' "$req") → 현재 $(role_model "$role")/$(role_effort "$role"))"
  [ -f "$r_definition_path" ] && [ "$(native_sha256_file "$r_definition_path")" = "$r_definition_sha256" ] \
    || native_reject NATIVE_STALE_REQUEST "요청 발행 뒤 agent 정의 파일($(jq -r '.agent_definition_path' "$req"))이 바뀌었다"
  [ "$(native_skill_fingerprint)" = "$r_skill_fingerprint" ] \
    || native_reject NATIVE_STALE_REQUEST "요청 발행 뒤 스킬(프롬프트·스키마·agent 템플릿·브리지·계약 버전)이 바뀌었다 — 낡은 계약의 결과다"
  [ "${NATIVE_INPUT_FP:-}" = "$r_input_fingerprint" ] \
    || native_reject NATIVE_STALE_REQUEST "요청 발행 뒤 이 호출의 입력 지문(문서·작업 트리)이 바뀌었다 — 낡은 입력에 대한 결과다${NATIVE_INPUT_FP_DETAIL:+ ($NATIVE_INPUT_FP_DETAIL)}"
  if [ -n "$prompt" ]; then
    local role_payload
    role_payload="$(native_role_payload "$prompt" "$conv" "$schema")" \
      || native_reject NATIVE_STALE_REQUEST "출력 계약 스키마를 읽을 수 없음: $schema — 지금 역할 프롬프트를 렌더링하지 못해 요청과 대조하지 않는다"
    [ "$(printf '%s' "$role_payload" | sha256_stdin)" = "$r_prompt_sha256" ] \
      || native_reject NATIVE_STALE_REQUEST "지금 렌더링한 역할 프롬프트가 요청에 실린 것과 다르다 — 요청 발행 뒤 프롬프트 입력(템플릿·문서 경로·라운드 문맥)이 바뀌었다"
  fi
  native_origin_check accept   # 원본 저장소 변경은 경고·기록만 한다(불수용 아님 — native_origin_check 주석)
  if [ "$mode" = readonly ]; then
    v="$(snapshot_worktree_tree)" || native_reject NATIVE_CAPTURE_INVALID "작업 트리 스냅샷 실패"
    [ "$v" = "$(jq -r '.pre_tree' "$req")" ] \
      || native_reject NATIVE_READONLY_VIOLATION "읽기 전용 역할($role) 호출 전후로 작업 트리가 다르다(전 $(jq -r '.pre_tree' "$req") / 후 $v) — 판정을 수용하지 않는다"
  fi
}
# 보고 원문 → JSON 객체. 메시지 전체가 객체이거나, 메시지 전체가 ```json 펜스 하나일 때만 인정한다(그 밖의 추출·수리 없음).
native_message_json() { # message-file out
  jq -Rs -e '
    (gsub("^\\s+|\\s+$"; "")) as $t
    | (if ($t|test("^```(json)?\\s*\\n")) and ($t|test("\\n```$")) then ($t | sub("^```(json)?\\s*\\n"; "") | sub("\\n```$"; "")) else $t end)
    | fromjson | select(type=="object")' "$1" > "$2.tmp" 2>/dev/null && mv "$2.tmp" "$2"
}
native_log_usage() { # role model label inv rc status [cost_mode: normal|unknown]
  local cap rates usage chk est='{"estimated_cost_usd":null,"assumptions":null}' basis=null row pb=null pf
  cap="$(native_capture_file)"
  usage="$(jq -c '(.usage // {}) | del(.requests)' "$cap")" || usage='{}'
  # 관측 판정(scripts/lib/telemetry.sh 의 claude_native_usage_check): 구형 집계 캡처의 불완전 사용량은 합산하지 않는다. 요청별 근거가 있는 캡처는 확인된 비용과 미확인 수를 분리한다.
  #   context_last_turn 은 이 판정과 따로 간다: 훅이 마지막 본 모델 호출의 usage 만으로 검증해 잰 값(capture.context_last_turn_source 가 있다)은
  #   비용 관측이 partial 이어도 그대로 남긴다 — 워커 세션 교체 판단의 실측값이라, 비용을 모른다고 같이 버리면 교체가 멈춘다. 출처는 context_source 에 적는다.
  #   출처 표식이 없는 캡처(옛 훅 — 누락 필드를 0 으로 읽어 계산했다)의 값은 판정이 transcript 일 때만 쓴다.
  #   context_peak·context_first_turn(첫 본 모델 호출 — 비용 기반 세션 교체의 F)·압축 관측(context_compacted·context_compactions·compaction_pre_tokens)도 판정과 무관하게 캡처 값을 옮긴다(타입이 맞지 않거나 없는 옛 캡처는 null).
  #   context_window·context_window_source 는 null — native 런타임은 창 크기를 노출하지 않는다.
  #   WORKER 행만: run_worker 가 run_edit_role 직전에 정하고 직후에 지우는 NATIVE_USAGE_UNIT_ID(unit 밖 호출은 빈 값 → null)·NATIVE_USAGE_WORKER_GENERATION(저널 세대)을
  #   unit_id·worker_generation 으로 적는다. 세대가 비었으면(저널을 읽지 못함) 두 키를 넣지 않는다. 다른 역할의 행에는 두 키가 없다.
  chk="$(claude_native_usage_check "$usage")" || chk='{"status":"unavailable","error":"USAGE_CHECK_FAILED","detail":"usage 판정 실패"}'
  # native subagent 는 비용을 보고하지 않는다 — 전사에서 읽은 토큰을 가격표(scripts/lib/telemetry.sh 의 claude_model_pricing)로 환산한다. 가격표에 없는 모델·환산할 수 없는 usage 는 unknown(0 달러 아님).
  if jq -e '(.usage.requests|type)=="array"' "$cap" >/dev/null 2>&1 && est="$(claude_native_detailed_cost "$cap")"; then
    chk="$(jq -c '.check' <<< "$est")"
    basis="\"$CLAUDE_PRICING_BASIS\""
  elif [ "${7:-normal}" = unknown ]; then
    est="$(jq -nc --arg m "$(jq -c '.models_observed' "$cap" 2>/dev/null)" '{estimated_cost_usd:null, assumptions:["observed_model=ambiguous(\($m)) — cost withheld"]}')"
  elif rates="$(claude_model_pricing "$2")"; then
    est="$(claude_native_estimate_cost "$usage" "$rates")" || est='{"estimated_cost_usd":null,"assumptions":null}'
    basis="\"$CLAUDE_PRICING_BASIS\""
  elif [ "$(printf '%s' "$chk" | jq -r '.status')" != transcript ]; then
    est="$(printf '%s' "$chk" | jq -c '{estimated_cost_usd:null, assumptions:.detail}')"
  fi
  # prompt_bytes: 재실행 pass 는 프롬프트를 다시 조립하지 않으므로 요청 payload 파일의 bytes 를 직접 쓴다
  pf="$(native_request_field '.prompt_path')"; [ -z "$pf" ] || [ ! -f "$pf" ] || pb="$(LC_ALL=C wc -c < "$pf" | tr -d ' ')"
  row="$(jq -nc --slurpfile c "$cap" --argjson est "$est" --argjson chk "$chk" --argjson basis "$basis" --arg label "$3" --arg role "$1" --arg model "$2" --arg inv "$4" --argjson rc "$5" --arg st "$6" \
    --argjson v "${USAGE_SCHEMA_VERSION:-1}" --arg now "$(date '+%FT%T%z')" --arg req "$(native_request_field '.request_id')" \
    --arg unit "${NATIVE_USAGE_UNIT_ID:-}" --arg gen "${NATIVE_USAGE_WORKER_GENERATION:-}" --argjson extra "${USAGE_ROW_EXTRA_JSON:-null}" --argjson pb "$pb" '
    $c[0] as $c | ($est.usage // (if $chk.status == "transcript" then ($c.usage // {}) else {} end)) as $u
    | (if ($c.context_last_turn | type) != "number" then {tokens:null, source:null}
       elif ($c.context_last_turn_source | type) == "string" then {tokens:$c.context_last_turn, source:$c.context_last_turn_source}
       elif $chk.status == "transcript" then {tokens:$c.context_last_turn, source:"last_request_usage"}
       else {tokens:null, source:null} end) as $ctx
    | ($extra // {}) + { schema_version: $v, invocation_id: $inv, label: $label, role: $role, cli: "claude_native", backend: "claude_native", model: $model,
        effort: ($c.efforts_observed[0] // null), session: $c.agent_id, request_id: $req, agent_id: $c.agent_id, parent_session_id: $c.session_id,
        cost_usd: null, cost_kind: (if $est.estimated_cost_usd == null then "unknown" else "estimated" end), estimated_cost_usd: $est.estimated_cost_usd,
        pricing_basis: (if $est.estimated_cost_usd == null then null else $basis end), pricing_assumptions: $est.assumptions, long_context_turns: null,
        input_uncached: ($u.input_tokens // null), cache_read: ($u.cache_read_input_tokens // null), cache_write: ($u.cache_creation_input_tokens // null),
        output: ($u.output_tokens // null), reasoning_output: null,
        input_effective: (if $u.input_tokens == null then null else ($u.input_tokens + $u.cache_read_input_tokens + $u.cache_creation_input_tokens) end),
        input_per_turn: null, context_last_turn: $ctx.tokens, context_source: $ctx.source, context_window: null, context_window_source: null, tokens_total: null,
        context_peak: (if ($c.context_peak | type) == "number" then $c.context_peak else null end),
        context_first_turn: (if ($c.context_first_turn | type) == "number" then $c.context_first_turn else null end),
        context_compacted: (if ($c.compaction_observed | type) == "boolean" then $c.compaction_observed else null end),
        context_compactions: (if ($c.compaction_count | type) == "number" then $c.compaction_count else null end),
        compaction_pre_tokens: (if ($c.compaction_pre_tokens | type) == "number" then $c.compaction_pre_tokens else null end),
        num_turns: ($u.api_requests // null), duration_ms: null, duration_api_ms: null,
        exit_code: $rc, success: ($rc == 0), usage_observation_status: $chk.status,
        usage_error: ([(if $st == "" then empty else $st end), ($chk.error // empty)] | if length == 0 then null else join("+") end),
        raw_log: $c.agent_transcript_path, source: "claude-native-transcript", prompt_bytes: $pb, recorded_at: $now }
      + (if $est.breakdown != null then {usage_breakdown:$est.breakdown} else {} end)
      + (if $role == "WORKER" and $gen != "" then {unit_id: (if $unit == "" then null else $unit end), worker_generation: ($gen | tonumber)} else {} end)')" || return 1
  # 쓰기 측 중복 방지: 같은 invocation_id·같은 success 이고 관측 등급이 같거나 높은 행이 이미 있으면 다시 쓰지 않는다(소비 기록 전 중단 뒤 재실행 등).
  # success 가 다른 행(거부 행 ↔ 정상 행)은 막지 않는다. 읽지 못하는 줄은 무시한다.
  if [ -f "$WORK_DIR/usage.jsonl" ] && jq -R 'fromjson? | objects' "$WORK_DIR/usage.jsonl" 2>/dev/null \
      | jq -se --argjson n "$row" "${USAGE_JQ_DEFS:-}"' ($n | usage_obs_rank) as $r | any(.[]; .invocation_id == $n.invocation_id and .success == $n.success and usage_obs_rank >= $r)' >/dev/null 2>&1; then
    return 0
  fi
  printf '%s\n' "$row" >> "$WORK_DIR/usage.jsonl"
}
native_consume() {
  local dir id; dir="$(native_dir)"; id="$(native_request_field '.request_id')"
  native_request_set '.state="CONSUMED" | .consumed_at=$now' --arg now "$(date '+%FT%T%z')" || return 1
  mkdir -p "$dir/consumed" && mv "$(native_pending_file)" "$dir/consumed/$id.pending.json"
}

# ---------- 공용 진입점: run_readonly_json_role / run_edit_role 이 claude_native 일 때 위임한다 ----------
#   mode=readonly : 결과 JSON → $out, 캡처 사본 → $out.raw.   mode=edit : 보고 원문 → $raw, 스키마가 있으면 결과 JSON → $out.
#   반환 0 = 이번 재실행에서 캡처된 결과를 물질화했다(호출자의 기존 게이트가 이어서 판정).  반환 1 = Agent 는 돌았지만 쓸 수 있는 보고가 없다(CLI 실패와 같은 의미).
#   요청이 없거나 결과가 아직 없으면 반환하지 않고 exit 42, 결속 실패는 exit 43.
NATIVE_LAST_REQUEST_ID=""
native_role_call() { # mode ROLE session label prompt conv schema out raw
  local mode="$1" role="$2" session="$3" label="$4" prompt="$5" conv="$6" schema="$7" out="$8" raw="$9"
  local state cap msg inv status cost_budget rc=0
  native_pending_guard "$role" "$label"
  if ! native_pending_present; then
    cost_budget_admit "$role" "$(role_model "$role")" "$(role_effort "$role")" "$label"   # 비용 예산(설정했을 때만): 넘으면 요청을 만들기 전에 멈춘다
    native_prepare "$mode" "$role" "$session" "$label" "$prompt" "$conv" "$schema" || return 1
    native_stop_required
  fi
  state="$(native_request_field '.state')"
  case "$state" in
    # PREPARED 를 다시 안내하기 전에 그 정의의 등록 증거를 본다(합의·리뷰 루프 단독 실행 포함 — 요청 state 는 바꾸지 않는다).
    # 다시 안내할 때 요청의 cost_budget 만 지금 config.sh 예산으로 바꾼다(예산이 없으면 필드를 지운다) — 게이트 호출이 아니고 다른 필드·state 는 그대로다.
    # 그래서 예산을 올리거나 지우고 재실행하면 PreToolUse 재검사가 새 예산을 쓴다.
    PREPARED) native_prepared_request_gate
      cost_budget_validate   # 금액이 없어도 틀린 정책 값이면 dispatch 전에 ENV_ERROR(설정 검증만 — admission 아님)
      cost_budget="$(cost_budget_request_json)" || return 1
      native_request_set 'if .state == "PREPARED" then (if $cb == null then del(.cost_budget) else .cost_budget = $cb end) else . end' --argjson cb "$cost_budget" || return 1
      native_stop_required;;
    DISPATCHED) native_stop_required;;
    DISPATCHING) native_dispatch_unconfirmed;;
    REJECTED) native_reject "$(native_request_field '.rejection.code')" "$(native_request_field '.rejection.detail') (이전 실행에서 이미 불수용 — 재검증하지 않는다)";;
    RESULT_READY) ;;
    *) native_reject NATIVE_REQUEST_INVALID "알 수 없는 요청 state '$state'";;
  esac
  native_verify_binding "$mode" "$role" "$session" "$label" "$prompt" "$conv" "$schema"
  cap="$(native_capture_file)"; msg="$(jq -r '.message_path // ""' "$cap")"
  inv="$(native_request_field '.request_id')"; NATIVE_LAST_REQUEST_ID="$inv"
  status="$(jq -r '.report_status' "$cap")"
  if [ "$mode" = readonly ]; then cp "$cap" "$out.raw"; else cp "$cap" "$raw.capture.json"; fi
  if [ "$status" != OK ] || [ ! -s "$msg" ]; then
    echo "[FAIL] native Agent($role, request $inv)가 쓸 수 있는 보고 없이 끝났다(report_status $status) — 부분 텍스트를 성공 보고로 받지 않는다" >&2
    rc=1; status="NATIVE_REPORT_$status"
  else
    [ "$mode" = readonly ] || cp "$msg" "$raw"
    if [ -n "$schema" ]; then
      if ! native_message_json "$msg" "$out"; then
        echo "[FAIL] native Agent($role, request $inv)의 보고가 JSON 객체가 아니다: $msg — 추출·수리하지 않는다" >&2
        rc=1; status=NATIVE_REPORT_NOT_JSON
      else status=""; fi
    else status=""; fi
  fi
  native_log_usage "$role" "$(role_model "$role")" "$label" "$inv" "$rc" "$status" || echo "[WARN] native usage 기록 실패" >&2
  # 세션 스테이징: 확정은 호출자의 role_session_accept 다(스키마·계약 게이트 뒤). 재개 요청은 원장이 이미 있다.
  if [ "$(native_request_field '.session_intent')" = NEW ]; then
    native_session_stage "$role" "$session" "$(role_model "$role")" "$(role_effort "$role")" "$(native_request_field '.agent_definition_sha256')" \
      "$(jq -r '.agent_id' "$cap")" "$(jq -r '.session_id' "$cap")" || { echo "[FAIL] native 세션 스테이징 실패" >&2; return 1; }
  fi
  native_consume || { echo "[FAIL] native 요청 소비 기록 실패" >&2; return 1; }
  return "$rc"
}

# ---------- 단독 실행: redispatch / discard (사용자 결정 뒤의 명시적 수리) ----------
# 사용:
#   bash native-agent-bridge.sh redispatch <request_id>   거부가 확인된 dispatch 시도를 이력으로 옮기고 같은 요청을 PREPARED 로 되돌린다.
#        조건: state DISPATCHING + 그 시도의 거부가 메인 전사에서 확인됨(native_dispatch_evidence == DENIED) + 작업 트리가 요청 발행 시점 그대로.
#        원본 저장소 변경은 막지 않고 경고·기록만 한다(native_origin_check — 2026-11-30 사용자 결정).
#        요청 id·session_intent·payload 는 그대로다 — 새 요청도 새 Agent(fresh)도 만들지 않는다. 불명·실행됨이면 거부한다.
#   bash native-agent-bridge.sh discard <request_id>      요청을 버린다(재실행하면 같은 호출 지점이 새 요청을 발행한다).
#        작업 트리가 요청의 호출 전 tree 와 같을 때만 pending 을 abandoned/ 로 옮긴다 — Agent 가 남긴 변경 위에서 조용히 새 요청을 만들지 않는다.
#
# 프로젝트 루트(= .agent-work 가 있는 곳) 선택 — native_standalone_project_root 한 곳에서 정한다:
#   ① FEATURE_PROJECT_ROOT 가 있으면 그 경로(명시가 우선). 상대 경로면 실행한 디렉터리 기준으로 풀어 절대 경로로 확정한 뒤에 쓴다.
#   ② 없으면 현재 디렉터리가 속한 git worktree 의 루트. 다만 그 worktree 가 이 스킬이 설치된 저장소와 **같은 저장소**(git common dir 일치)일 때만이다.
#      설치 저장소의 main working tree 자신이면 로더의 기본값을 그대로 쓴다(종전 동작).
#   ③ 다른 저장소·git 밖에서는 멈춘다 — 설치 위치(원본)의 .agent-work 로 조용히 넘어가지 않고, 무관한 저장소의 .agent-work 도 건드리지 않는다.
#   이 판정은 단독 복구 명령에만 쓴다. 로더를 source 하는 다른 사용처(러너·하위 루프·집계 도구)의 PROJECT_ROOT 기본값과 러너의 경로 재바인딩은 그대로다.
#   공용 배치(설치 저장소 없음)에서는 ①·② 대신 lib/paths.sh 의 feature_paths_establish 가 정한다.
#   agent 정의 위치와 원본 상태 검사(native_origin_root / FEATURE_ORIGIN_ROOT)는 프로젝트 루트와 별개이며 바뀌지 않는다. 다른 worktree 의 요청은 찾지 않는다.
# 진입은 프로세스당 한 번이다: 아래에서 로더를 source 하면 로더가 이 파일을 다시 source 한다(절대 경로 실행이면 그때도 BASH_SOURCE[0] == $0).
#   재진입은 함수 정의만 다시 읽고 명령 처리는 하지 않는다. NATIVE_BRIDGE_MAIN_PID 는 export 하지 않는다(부모 프로세스에서 물려받은 값은 pid 가 달라 무시된다).
_native_git_common_dir() { # dir → 그 저장소의 git common dir(물리 경로)
  ( cd "$1" 2>/dev/null && c="$(git rev-parse --git-common-dir 2>/dev/null)" && cd "$c" 2>/dev/null && pwd -P )
}
NATIVE_STANDALONE_ROOT=""; NATIVE_STANDALONE_ROOT_EXPLICIT=0
native_standalone_project_root() { # install-root → NATIVE_STANDALONE_ROOT (+ NATIVE_STANDALONE_ROOT_EXPLICIT). 실패하면 사유를 stderr 에 내고 1
  local install="$1" top c_top c_install
  NATIVE_STANDALONE_ROOT=""; NATIVE_STANDALONE_ROOT_EXPLICIT=0
  if [ "${FEATURE_LAYOUT:-embedded}" = shared ]; then   # 설치 저장소가 없다 — 프로젝트는 lib/paths.sh 가 git 과 피처 기록으로 정한다(실패하면 거기서 끝난다)
    feature_paths_establish
    NATIVE_STANDALONE_ROOT="$PROJECT_ROOT"; NATIVE_STANDALONE_ROOT_EXPLICIT=1; return 0
  fi
  if [ -n "${FEATURE_PROJECT_ROOT:-}" ]; then
    [ -d "$FEATURE_PROJECT_ROOT" ] || { echo "[FAIL] FEATURE_PROJECT_ROOT 가 디렉터리가 아니다: $FEATURE_PROJECT_ROOT" >&2; return 1; }
    top="$(git -C "$FEATURE_PROJECT_ROOT" rev-parse --show-toplevel 2>/dev/null)" && [ "$(cd "$top" && pwd -P)" = "$(cd "$FEATURE_PROJECT_ROOT" && pwd -P)" ] \
      || { echo "[FAIL] FEATURE_PROJECT_ROOT($FEATURE_PROJECT_ROOT)가 git working tree 의 루트가 아니다 — 프로젝트(피처 worktree) 루트를 지정하라" >&2; return 1; }
    # 적힌 문자열이 아니라 확정한 절대 경로(git toplevel — 러너의 재바인딩과 같은 형태)를 쓴다. 상대 경로를 그대로 두면 아래의 cd 뒤에 다른 디렉터리를 가리킨다.
    NATIVE_STANDALONE_ROOT="$top"; NATIVE_STANDALONE_ROOT_EXPLICIT=1; return 0
  fi
  top="$(git rev-parse --show-toplevel 2>/dev/null)" \
    || { echo "[FAIL] 현재 디렉터리($(pwd))가 git working tree 안이 아니다 — 어느 프로젝트의 요청인지 정할 수 없다. 요청이 속한 피처 worktree 루트에서 실행하거나 FEATURE_PROJECT_ROOT 로 지정하라(설치 위치 $install 의 요청으로 넘어가지 않는다)" >&2; return 1; }
  if [ "$(cd "$top" && pwd -P)" = "$(cd "$install" && pwd -P)" ]; then NATIVE_STANDALONE_ROOT="$install"; return 0; fi
  c_top="$(_native_git_common_dir "$top")"; c_install="$(_native_git_common_dir "$install")"
  if [ -z "$c_top" ] || [ -z "$c_install" ] || [ "$c_top" != "$c_install" ]; then
    echo "[FAIL] 현재 디렉터리의 저장소($top)는 이 스킬이 설치된 저장소($install)의 worktree 가 아니다(git common dir: ${c_top:-확인 불가} / ${c_install:-확인 불가}) — 무관한 저장소의 .agent-work 를 건드리지 않고, 설치 저장소의 요청으로 넘어가지도 않는다. 요청이 속한 worktree 루트에서 실행하거나 FEATURE_PROJECT_ROOT 로 명시하라" >&2
    return 1
  fi
  NATIVE_STANDALONE_ROOT="$top"
}
if [ "${BASH_SOURCE[0]}" = "$0" ] && [ "${NATIVE_BRIDGE_MAIN_PID:-}" != "$$" ]; then
  NATIVE_BRIDGE_MAIN_PID=$$
  set -euo pipefail
  NATIVE_BRIDGE_STANDALONE=1
  _usage="사용법: bash $0 prepare-agents   (agent 정의를 config.sh 값으로 미리 만든다 — Claude Code 세션을 시작하기 전에)
       bash $0 {redispatch|discard} <request_id>   (요청이 속한 프로젝트·피처 worktree 루트에서 실행하거나 FEATURE_PROJECT_ROOT 로 지정)"
  case "${1:-}" in redispatch|discard) [ -n "${2:-}" ] || { echo "$_usage" >&2; exit 1; };;
    prepare-agents) [ "$#" -eq 1 ] || { echo "$_usage" >&2; exit 1; };;
    *) echo "$_usage" >&2; exit 1;; esac
  _skill_dir="$(cd "$(dirname "$0")/.." && pwd)"
  _abs="$_skill_dir/scripts/native-agent-bridge.sh"
  if [ "$1" = prepare-agents ] && [ "$0" != "$_abs" ]; then exec "${BASH:-bash}" "$_abs" "$@"; fi
  # 공용 버전이면 로더가 모듈을 실행하기 전에 버전 전체를 manifest 와 대조한다. 그 검증을 하는 모듈 셋은 읽기 전에 해시부터 본다.
  if [ -e "$_skill_dir/release-manifest.json" ] || [ -L "$_skill_dir/release-manifest.json" ]; then
    for _entry_module in paths runtime-artifact release; do
      _entry_module="$_skill_dir/scripts/lib/$_entry_module.sh"
      jq -e --arg p "${_entry_module#"$_skill_dir"/}" --arg sha "$({ sha256sum "$_entry_module" || shasum -a 256 "$_entry_module"; } 2>/dev/null | cut -c1-64)" \
        'any(.files[]; .path == $p and .sha256 == $sha)' "$_skill_dir/release-manifest.json" >/dev/null 2>&1 \
        || { echo "[FAIL] RUNTIME_VERSION_INVALID: manifest: $_entry_module 이 없거나 release-manifest.json 의 해시와 다르다 (런타임 $_skill_dir) — 설치된 버전이 손상됐다. 아무것도 쓰지 않았고 다른 버전으로 대신하지 않는다" >&2; exit 1; }
      source "$_entry_module"
    done
    unset _entry_module
    release_entry_verify "$_skill_dir"
  elif [ -f "$_skill_dir/scripts/lib/paths.sh" ]; then
    source "$_skill_dir/scripts/lib/paths.sh"
    feature_paths_runtime "$_skill_dir"
  fi
  # prepare-agents: native 로 라우팅되는 역할 전부의 agent 정의를 config.sh 의 모델·effort 로 맞춰 쓴다(native_definitions_ensure_all — 러너가 쓰는 것과 같은 함수).
  #   요청·세션 원장·작업 트리를 보지도 바꾸지도 않는다(프로젝트 루트 판정·cd 없음). 정의 위치는 이 스킬이 설치된 프로젝트의 .claude/agents/ 다.
  #   프로젝트 명령을 실행하지 않으므로 설정 가드가 TEST_CMD/LINT_CMD 의 CHANGE_ME 를 넘어가게 자기 pid 를 적는다(feature-skill init 이 프로젝트를 준비하며 부른다).
  #   가드는 표식에 더해 실행 중인 스크립트가 이 파일(절대 경로)인지도 본다 — 상대 경로로 실행됐으면 같은 pid 로 한 번 절대 경로로 다시 실행한다.
  #   종료: 0 = 성공(재시작이 필요하면 [ACTION] 줄로 알린다), 1 = 실패(관리 표식 없는 같은 이름의 파일·템플릿 누락 등 — 다른 역할은 계속 처리했다).
  if [ "$1" = prepare-agents ]; then
    FEATURE_CONFIG_QUERY_ONLY_PID=$$
    source "$_skill_dir/scripts/lib/bootstrap.sh"
    FEATURE_CONFIG_QUERY_ONLY_PID=""
    binding_require "$PROJECT_ROOT" || exit 1
    # 로더가 config.sh 를 읽은 뒤의 값(따옴표·export·환경 변수 표현식을 평가한 결과). 진단용 줄이다
    # (CLAUDE_BACKEND 빈 값 = 미설정 → native, CODEX_BACKEND 빈 값 = 미설정 → app_server).
    printf '[native-agents] effective CLAUDE_BACKEND=%s\n' "${CLAUDE_BACKEND:-}"
    printf '[native-agents] effective CODEX_BACKEND=%s\n' "${CODEX_BACKEND:-}"
    _rc=0; native_definitions_ensure_all || _rc=1
    echo "[native-agents] agent 정의 디렉터리: $(native_agents_dir) (CLAUDE_BACKEND=${CLAUDE_BACKEND:-native})"
    printf '%s' "$NATIVE_PREP_REPORT"
    if [ "$NATIVE_PREP_NATIVE" = 0 ] && [ "$_rc" = 0 ]; then
      echo "[native-agents] native 로 라우팅되는 역할이 없다 — 아무것도 쓰지 않았다"
      exit 0
    fi
    echo "[native-agents] native 역할 ${NATIVE_PREP_NATIVE}개, 이번에 새로 쓰거나 고친 정의 ${NATIVE_PREP_WROTE}개"
    if _started="$(native_claude_start)"; then
      _unreg="$(native_definitions_unregistered "$_started")"
      if [ -n "$_unreg" ]; then
        echo "[ACTION] 이 명령을 실행한 Claude Code 세션(CLAUDE_PID $CLAUDE_PID, 시작 $(native_start_fmt "$_started"))은 다음 정의를 등록했다는 근거가 부족하다: $_unreg"
        echo "         feature 를 실행하기 전에 Claude Code 세션을 다시 시작(같은 대화 재개)한다 — 러너는 그 전까지 native 요청을 만들지 않고 NATIVE_AGENT_RESTART_REQUIRED 로 멈춘다."
      else
        echo "[native-agents] 이 Claude Code 세션(CLAUDE_PID $CLAUDE_PID)은 모든 정의가 있을 때 시작됐다 — 재시작이 필요 없다"
      fi
    elif [ "$NATIVE_PREP_WROTE" != 0 ]; then
      echo "[ACTION] 이 프로젝트에서 이미 열려 있는 Claude Code 세션은 방금 쓴 정의를 등록했다는 보장이 없다 — 그 세션은 다시 시작(같은 대화 재개)한 뒤 feature 를 실행한다. 아직 세션을 열지 않았다면 그대로 시작하면 된다."
    fi
    exit "$_rc"
  fi
  native_standalone_project_root "$(cd "$_skill_dir/../../.." && pwd)" || exit 1
  # 스냅샷·세션 원장·산출물 경로($WORK_DIR 상대)는 현재 디렉터리 기준이다 — 정한 루트로 옮겨 PROJECT_ROOT 기준 경로와 같은 트리를 보게 한다.
  cd "$NATIVE_STANDALONE_ROOT" || { echo "[FAIL] 프로젝트 루트로 이동 실패: $NATIVE_STANDALONE_ROOT" >&2; exit 1; }
  # 설치 저장소 자신이면 로더의 기본값(종전 문자열)을 그대로 둔다. worktree 면 러너의 재바인딩과 같은 값(git toplevel)을 넘긴다. export 하지 않는다.
  # 명시한 FEATURE_PROJECT_ROOT 는 확정한 절대 경로로 바꿔 넘긴다(상대 경로는 cd 뒤에 뜻이 달라진다).
  if [ "$NATIVE_STANDALONE_ROOT_EXPLICIT" = 1 ] || [ "$(pwd -P)" != "$(cd "$_skill_dir/../../.." && pwd -P)" ]; then FEATURE_PROJECT_ROOT="$NATIVE_STANDALONE_ROOT"; fi
  FEATURE_CONFIG_QUERY_ONLY_PID=""   # redispatch·discard 는 요청 상태를 바꾼다 — 설정 가드의 예외 대상이 아니다(환경·BASH_ENV 로 들어온 표식을 덮어쓴다)
  source "$_skill_dir/scripts/lib/bootstrap.sh"
  binding_require "$PROJECT_ROOT" || exit 1
  native_pending_present || { echo "[FAIL] pending native 요청이 없다: $(native_pending_file) (프로젝트 루트 $PROJECT_ROOT — 다른 worktree 의 요청이면 그 worktree 루트에서 실행하거나 FEATURE_PROJECT_ROOT 로 지정)" >&2; exit 1; }
  [ "$(native_pending_field '.request_id')" = "$2" ] || { echo "[FAIL] 요청 ID 불일치: 프로젝트 루트 $PROJECT_ROOT 의 pending 요청은 $(native_pending_field '.request_id') 다 — '$2' 가 아니다(다른 worktree 의 요청을 찾아 처리하지 않는다)" >&2; exit 1; }
  cur="$(snapshot_worktree_tree)"
  state="$(native_request_field '.state')"
  if [ "$1" = redispatch ]; then
    [ "$state" = DISPATCHING ] || { echo "[FAIL] 요청 state 가 $state 다 — redispatch 는 실행이 확인되지 않은 dispatch 시도(DISPATCHING)에만 쓴다. PREPARED 는 그대로 dispatch 하면 되고, 실행이 확인된 요청(DISPATCHED 이후)은 다시 보내지 않는다" >&2; exit 1; }
    native_dispatch_evidence
    [ "$NATIVE_EVID" = DENIED ] || { echo "[FAIL] 이 dispatch 시도의 거부가 확인되지 않았다($NATIVE_EVID: $NATIVE_EVID_DETAIL) — 실행됐을 수 있는 요청은 다시 보내지 않는다. 요청을 버리려면 사용자 결정 뒤 discard" >&2; exit 1; }
    [ "$cur" = "$(native_request_field '.pre_tree')" ] \
      || { echo "[FAIL] 작업 트리($cur)가 요청의 호출 전 tree($(native_request_field '.pre_tree'))와 다르다 — 거부된 호출인데 변경이 있다. 요청의 호출 전 상태가 더는 맞지 않으므로 다시 보내지 않는다(변경을 확인한 뒤 discard)" >&2; exit 1; }
    native_origin_check redispatch   # 원본 저장소 변경은 경고·기록만 한다(수용 단계도 막지 않는다 — native_origin_check 주석)
    native_request_set '.dispatch_history=((.dispatch_history // []) + [.dispatch_attempt + {outcome:"DENIED", denial:$d, released_at:$now}])
        | del(.dispatch_attempt) | del(.last_denial) | del(.post_tool) | .state="PREPARED"' --arg d "$NATIVE_EVID_DETAIL" --arg now "$(date '+%FT%T%z')"
    echo "[OK] native 요청 $2 의 거부된 dispatch 시도를 이력으로 옮기고 PREPARED 로 되돌렸다 — 같은 요청(같은 id·같은 payload·session_intent $(native_request_field '.session_intent'))이다."
    echo "     확인된 거부: $NATIVE_EVID_DETAIL"
    echo "     거부 원인이 해소됐을 때만 같은 dispatch 한 줄을 한 번 보낸다. 해소되지 않았으면 같은 거부가 다시 난다."
    exit 0
  fi
  [ "$cur" = "$(native_request_field '.pre_tree')" ] \
    || { echo "[FAIL] 작업 트리($cur)가 요청의 호출 전 tree($(native_request_field '.pre_tree'))와 다르다 — Agent 가 남긴 변경이 있다. git diff $(native_request_field '.pre_tree') $cur 로 확인하고 사용자가 정리한 뒤 다시 실행(자동 원복 없음)" >&2; exit 1; }
  case "$state" in
    DISPATCHING|DISPATCHED)
      native_dispatch_evidence
      [ "$NATIVE_EVID" = DENIED ] || echo "[WARN] 요청 state 가 $state 이고 거부가 확인되지 않았다($NATIVE_EVID: $NATIVE_EVID_DETAIL) — Agent 가 아직 돌고 있을 수 있다. 그 Agent 가 나중에 남기는 변경은 이 요청과 무관한 변경으로 잡힌다." >&2;;
  esac
  # 이전 state 는 요청 잠금 안에서 읽는다 — 위에서 읽은 뒤 dispatch 가 겹쳤는데 PREPARED 로 남으면 보낸 적 없는 요청으로 증명돼 버린다
  native_request_set '.abandoned_from_state=.state | .state="ABANDONED" | .abandoned_at=$now
      | if $v == "" then . else .abandoned_dispatch_evidence={verdict:$v, detail:$d} end' --arg now "$(date '+%FT%T%z')" --arg v "$NATIVE_EVID" --arg d "$NATIVE_EVID_DETAIL"
  mkdir -p "$(native_dir)/abandoned" && mv "$(native_pending_file)" "$(native_dir)/abandoned/$2.pending.json"
  echo "[OK] native 요청 $2 를 치웠다 — 재실행하면 같은 호출 지점이 새 요청을 발행한다."
fi
