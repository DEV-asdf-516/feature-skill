#!/usr/bin/env bash
# =============================================================
# native continuation supervisor — native 요청의 결과 준비(RESULT_READY) 뒤 러너 재개를 런타임이 소유한다 (모델 호출 0회)
# 파일 경로: .claude/skills/feature/scripts/native-continuation.sh
#
# 러너(feature-run.sh)가 exit 42 로 나가기 직전, dispatch 안내를 출력하기 전에 'start' 로 요청마다 감시자 하나를 띄우고 시작 확인(handshake)을 받는다.
# 감시자는 요청 파일의 영속 state 만 근거로 움직인다(완료 알림·hand-back 텍스트는 근거가 아니다):
#   PREPARED / DISPATCHING / DISPATCHED  대기. 오래 머물면 진단을 기록한다(자동 재전송 없음).
#   RESULT_READY                         같은 피처의 일반 재개 명령(feature-run.sh [--feature <id>])을 한 번 실행한다 — --new·--finalize 등 의미 변경 옵션은 붙이지 않는다.
#   CONSUMED / REJECTED / pending 교체   다른 실행이 처리했다 — 재개하지 않고 끝낸다.
# 재개한 러너의 종료 코드·run-state·다음 pending 을 기록하고 끝낸다. 재개한 러너가 다시 exit 42 면 그 러너가 다음 요청의 감시자를 띄운다.
# 기록: <native-agent>/continuation/<request_id>.json (상태 — 감시자만 쓴다, 시작 실패 기록만 start 가 쓴다), .events.jsonl (전이), .runner.log (재개 러너 출력), .supervisor.log.
#   훅의 전달 흔적은 감시 기록과 분리한다: .wake.json (깨우기 시도, feature_native_wake.sh), .notice.json (다음 입력 알림, feature_continuation_notice.sh) — 둘 다 {generation, kind, at}.
# 부모 세션 전달은 이 스크립트가 아니라 훅이 한다(.claude/hooks/feature_native_wake.sh — asyncRewake, feature_continuation_notice.sh — 다음 입력·세션 시작).
#
# 사용:
#   start --dir <native-agent 디렉터리> --request <요청 파일> --launch-root <러너를 띄운 저장소 루트> --runner <feature-run.sh> [--feature <id>] [--origin <원본 루트>]
#         [--launch-env <JSON {이름: 처음 실행이 받은 값|null}> — 재개 러너의 환경을 이 값으로 되돌린다]
#         [--launch-env-names <JSON 문자열 배열> — 처음 실행이 받은 환경 변수 이름. 재개 러너에서는 이 밖의 이름을 지운다]
#         [--runtime-id <공용 버전 id> — 이 기록을 만든 버전. 프로젝트 사본의 러너는 빈 값을 준다(기록에 싣지 않는다)]
#         [--resume-argv <JSON 문자열 배열> — 재개 러너 인자(처음 실행의 --feature·--branch·--worktree). 없으면 --feature 만]
#   status --dir <native-agent 디렉터리> [request_id] [--holder-pid <pid> — 그 pid 를 재개 러너로 띄운 RESUMING 기록의 request_id 를 출력하고 0, 없으면 1]
#   cancel --dir <native-agent 디렉터리> <request_id>
#   run <기록 파일> <generation>                    (start 가 부른다 — 직접 쓰지 않는다)
# 종료 코드: 0 성공 / 1 시작 실패·기록 실패 / 2 사용법 오류.
# 시간 설정(환경 변수, 단위 초, 모두 유한 양수): FEATURE_CONTINUATION_POLL_SEC(기본 2, 최대 5) FEATURE_CONTINUATION_START_TIMEOUT_SEC(10)
#   FEATURE_CONTINUATION_DISPATCH_DIAG_SEC(60) FEATURE_CONTINUATION_CAPTURE_DIAG_SEC(30) FEATURE_CONTINUATION_LOCK_WAIT_SEC(300) FEATURE_NATIVE_WAIT_MAX_SEC(3600)
#   FEATURE_CONTINUATION_RESUME_WAIT_SEC(7200 — 재개한 러너의 결과를 깨우기 훅이 기다려 주는 시간. 러너의 실행 시간 제한이 아니다)
# 깨우기 예산: 위 세 대기 + 여유를 기록의 limits 에 확정하고(scripts/native-wake-budget.sh), 훅 등록의 timeout 이 그보다 짧으면 dispatch 전에 시작을 거부한다. 재사용하는 감시자는 그 세대의 기록 값으로 본다.
# 감시자는 어떤 Agent 도 부르지 않고, 요청 파일을 쓰지 않으며, 신호로 다른 프로세스를 정리하지 않는다(시작 실패 시 자신이 띄운 감시자 하나만 예외).
# =============================================================
set -u
SELF="${BASH_SOURCE[0]}"
source "$(dirname "$SELF")/native-wake-budget.sh" || { echo "[CONTINUATION] scripts/native-wake-budget.sh 를 읽지 못했다 — scripts/ 가 서로 다른 버전이다(혼합 설치). 공용 런타임은 feature-skill update 를, 프로젝트 사본은 feature-skill init 으로 공용 런타임으로 옮긴다" >&2; exit 1; }

usage_error() { echo "[CONTINUATION] 사용법 오류: $1" >&2; exit 2; }
now_epoch() { date +%s; }
now_iso() { date '+%FT%T%z'; }
num_ok() { case "$1" in ''|*[!0-9.]*|.*|*.*.*) return 1;; esac; awk -v x="$1" 'BEGIN{exit !(x > 0)}'; }

POLL="${FEATURE_CONTINUATION_POLL_SEC:-2}"
START_TIMEOUT="${FEATURE_CONTINUATION_START_TIMEOUT_SEC:-10}"
DISPATCH_DIAG="${FEATURE_CONTINUATION_DISPATCH_DIAG_SEC:-60}"
CAPTURE_DIAG="${FEATURE_CONTINUATION_CAPTURE_DIAG_SEC:-30}"
LOCK_WAIT="${FEATURE_CONTINUATION_LOCK_WAIT_SEC:-300}"
WAIT_MAX="${FEATURE_NATIVE_WAIT_MAX_SEC:-3600}"
RESUME_WAIT="${FEATURE_CONTINUATION_RESUME_WAIT_SEC:-$WAKE_RESUME_WAIT_DEFAULT}"
limits_check() {
  num_ok "$POLL" && awk -v x="$POLL" 'BEGIN{exit !(x <= 5)}' || usage_error "FEATURE_CONTINUATION_POLL_SEC 는 0 초과 5 이하의 수: '$POLL'"
  local v
  for v in START_TIMEOUT DISPATCH_DIAG CAPTURE_DIAG LOCK_WAIT WAIT_MAX RESUME_WAIT; do
    wake_int_ok "${!v}" || usage_error "$v 는 1 이상 $WAKE_TIMEOUT_MAX 이하의 정수(초, 앞자리 0 없음)여야 한다: '${!v}'"
  done
  wake_budget_sum "$WAIT_MAX" "$LOCK_WAIT" "$RESUME_WAIT" >/dev/null \
    || usage_error "대기 예산의 합(워커 $WAIT_MAX + 락 $LOCK_WAIT + 재개 결과 $RESUME_WAIT + 여유 $WAKE_MARGIN_SEC)이 지원 범위($WAKE_TIMEOUT_MAX)를 넘는다"
}

# 프로세스 정체성: pid 만으로는 재사용을 구별하지 못한다 — 시작 시각(ps lstart)을 함께 본다.
proc_start() { ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//'; }
proc_alive() { # pid lstart
  [ -n "$1" ] && [ "$1" != null ] && kill -0 "$1" 2>/dev/null || return 1
  [ -z "${2:-}" ] || [ "$2" = null ] || [ "$(proc_start "$1")" = "$2" ]
}

rec_get() { jq -r "$2" "$1" 2>/dev/null; } # rec filter
rec_set() { # rec filter [jq args...] — 원자 쓰기. 실패는 숨기지 않는다(stderr + 1)
  local f="$1" filter="$2"; shift 2
  jq "$@" "$filter" "$f" > "$f.tmp.$$" 2>/dev/null && mv "$f.tmp.$$" "$f" && return 0
  rm -f "$f.tmp.$$" 2>/dev/null
  echo "[CONTINUATION] 기록 쓰기 실패: $f ($filter)" >&2
  return 1
}
event() { # rec type [detail-json]
  printf '%s\n' "$(jq -cn --arg t "$2" --arg at "$(now_iso)" --argjson e "$(now_epoch)" --argjson d "${3:-null}" '{at:$at, epoch:$e, type:$t, detail:$d}')" >> "${1%.json}.events.jsonl" 2>/dev/null \
    || echo "[CONTINUATION] 이벤트 기록 실패: ${1%.json}.events.jsonl ($2)" >&2
}

# 런타임 소유: 기록·요청·결속이 다른 런타임의 것이면 그 상태를 쓰기 전에 거부한다 — 이전 버전의 대기 요청을 새 버전의 코드가 취소하거나 감시하지 않는다.
own_runtime_id() { local d; d="$(cd "$(dirname "$SELF")/.." && pwd -P)"; [ ! -f "$d/release-manifest.json" ] || basename "$d"; }
runtime_owner_check() { # <묶인 런타임 id|빈 값> <무엇> — 빈 값(프로젝트 사본이 만든 것)은 판정하지 않는다
  [ -n "$1" ] && [ "$1" != "$(own_runtime_id)" ] || return 0
  echo "[FAIL] RUNTIME_BINDING_MISMATCH: $2 는 런타임 $1 의 것이다 — 지금 실행한 것은 '$(own_runtime_id)' 이고 그 상태를 쓰지 않는다. 결속 버전으로 같은 인자를 실행한다: feature-skill exec native-continuation.sh ..." >&2
  return 1
}

# 결과 전달 경로: 재개는 감시자가 하지만 부모 세션에 알리는 것은 훅이다. 등록이 없거나 그 timeout 이 예산보다 짧으면 재개 결과가 무음으로 사라진다 — 감시를 시작하지 않는다.
HOOK_TIMEOUTS=null   # 통과하면 {Agent, SendMessage} 의 외부 timeout
delivery_hooks_check() { # origin 예산 예산-설명 runtime-id(프로젝트 사본이면 빈 값)
  local origin="$1" need=$(( $2 + WAKE_SAFETY_SEC )) missing="" inspect problem setup
  if [ -n "${4:-}" ]; then setup="feature-skill init 을 다시 실행하면 고칠 등록 항목을 출력한다"
  else setup="$(source "$(dirname "$SELF")/lib/paths.sh" && feature_paths_runtime "$(dirname "$SELF")/.." && runtime_repair_hint) — 두 명령 모두 고칠 등록 항목을 출력한다"; fi
  inspect="$(wake_hooks_inspect "$origin")" && [ -n "$inspect" ] || { echo "[CONTINUATION] DELIVERY_HOOKS_MISSING: 훅 등록을 검사하지 못했다($origin)" >&2; return 1; }
  [ -x "$origin/.claude/hooks/feature_continuation_notice.sh" ] || missing=" .claude/hooks/feature_continuation_notice.sh(실행 파일) 없음;"
  jq -e '.files | length > 0' <<< "$inspect" >/dev/null || missing="$missing Claude Code 설정 파일(.claude/settings.json) 없음;"
  problem="$(wake_hooks_problem "$inspect" "$need")"
  if [ -z "$missing$problem" ]; then HOOK_TIMEOUTS="$(jq -c '.tools | map_values(.timeout)' <<< "$inspect")"; return 0; fi
  if [ -z "$missing" ] && jq -e '.blocked == null and .notice.ok and all(.tools[]; .timeout != null)' <<< "$inspect" >/dev/null; then
    echo "[CONTINUATION] WAKE_BUDGET_CONFLICT: 깨우기 훅이 결과보다 먼저 끝난다($origin). 예산: $3 + 안전 여유 $WAKE_SAFETY_SEC = 필요 timeout $need." >&2
  else
    echo "[CONTINUATION] DELIVERY_HOOKS_MISSING: 자동 재개 결과를 메인 세션에 전달할 훅이 없거나 유효하지 않다($origin):$missing 필요 timeout $need($3 + 안전 여유 $WAKE_SAFETY_SEC)." >&2
  fi
  [ -z "$problem" ] || printf '%s\n' "$problem" | sed 's/^/  - /' >&2
  echo "  조치: $origin/.claude/settings.json 의 PostToolUse 에서 matcher Agent·SendMessage 두 항목의 feature_native_wake.sh 를 \"async\": true, \"asyncRewake\": true, \"timeout\": $need 이상(배포 값 43200)으로 고친다. 알림 훅(feature_continuation_notice.sh)은 UserPromptSubmit 에 async·if·args 없이 등록한다. $setup(기존 settings.json 은 고치지 않는다). 예산을 줄이려면 FEATURE_NATIVE_WAIT_MAX_SEC·FEATURE_CONTINUATION_LOCK_WAIT_SEC·FEATURE_CONTINUATION_RESUME_WAIT_SEC 를 낮춘다" >&2
  return 1
}
# FEATURE_WAKE_MAX_SEC 는 훅의 대기를 줄이기만 한다. 러너에서도 보이면 예산보다 짧은 값을 dispatch 전에 거른다(훅에만 준 값은 훅이 대기를 끝낼 때 알린다).
wake_override_check() { # 예산
  local v="${FEATURE_WAKE_MAX_SEC:-}"
  [ -n "$v" ] || return 0
  wake_int_ok "$v" && [ "$v" -ge "$1" ] && return 0
  echo "[CONTINUATION] WAKE_BUDGET_CONFLICT: FEATURE_WAKE_MAX_SEC='$v' 가 정수가 아니거나 이 요청의 깨우기 예산 ${1}s 보다 짧다 — 이 변수를 지우거나 예산 이상으로 올린다" >&2
  return 1
}
# 후속 대기: dispatch 의 PostToolUse 가 띄운 깨우기가 이미 끝난 요청(새 세대 감시·대기 상한 뒤)은 메인 세션이 이 명령을 Bash run_in_background 로 띄워야 유휴 중에 알림을 받는다
waiter_alive() { # rec
  local d="${1%.json}.waiter.lock"
  proc_alive "$(cat "$d/pid" 2>/dev/null)" "$(cat "$d/lstart" 2>/dev/null)"
}
wait_hint() { # rec request-state origin generation
  local LC_ALL=C  # Bash 3.2 %q must escape non-ASCII paths byte-for-byte.
  case "$2" in DISPATCHING|DISPATCHED|RESULT_READY) ;; *) return 0;; esac
  [ -n "$3" ] && ! waiter_alive "$1" || return 0
  # 공용 런타임 프로젝트의 훅 파일은 인자를 넘기지 않는 위임 파일이다 — 후속 대기는 관리 명령이 결속 버전을 검증한 뒤 그 버전의 훅으로 기다린다
  local runtime
  if [ -n "$(own_runtime_id)" ]; then
    runtime="$(cd "$(dirname "$SELF")/.." && pwd -P)"
    printf '[CONTINUATION] WAKE_UNREGISTERED wait-command: %q wait %q %q\n' "$(dirname "$(dirname "$runtime")")/bin/feature-skill" "$1" "$4"
    return 0
  fi
  printf '[CONTINUATION] WAKE_UNREGISTERED wait-command: bash %q --wait %q %q\n' "$3/.claude/hooks/feature_native_wake.sh" "$1" "$4"
}

# ---------- start ----------
cmd_start() {
  local dir="" req="" launch_root="" runner="" feature="" origin="" launch_env="{}" launch_env_names="" resume_argv="" runtime_id=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --dir) dir="${2:-}"; shift;; --request) req="${2:-}"; shift;; --launch-root) launch_root="${2:-}"; shift;;
      --runner) runner="${2:-}"; shift;; --feature) feature="${2:-}"; shift;; --origin) origin="${2:-}"; shift;; --launch-env) launch_env="${2:-}"; shift;;
      --resume-argv) resume_argv="${2:-}"; shift;; --launch-env-names) launch_env_names="${2:-}"; shift;;
      --runtime-id) runtime_id="${2:-}"; shift;;
      *) usage_error "알 수 없는 인자 '$1'";;
    esac
    shift
  done
  [ -d "$dir" ] && [ -f "$req" ] && [ -d "$launch_root" ] && [ -f "$runner" ] || usage_error "start: --dir·--request·--launch-root·--runner 가 실제 경로여야 한다"
  # 소유는 요청이 속한 피처의 상태로 판정한다 — 러너를 띄운 위치(--launch-root)는 다른 피처의 worktree 일 수 있다. 기록에 실을 --runtime-id 도 이 런타임의 것이어야 한다
  [ "$runtime_id" = "$(own_runtime_id)" ] || { echo "[FAIL] RUNTIME_BINDING_MISMATCH: --runtime-id '$runtime_id' 는 지금 실행한 런타임 '$(own_runtime_id)' 의 id 가 아니다 — 다른 런타임의 이름으로 기록하지 않는다" >&2; return 1; }
  runtime_owner_check "$(jq -r '.runtime_id // empty' "$req" 2>/dev/null)" "요청 $req" \
    || return 1
  if [ -n "$(own_runtime_id)" ]; then   # 공용 런타임은 요청이 속한 피처의 결속이 온전하고 이 런타임의 것이어야 한다 — 없거나 형식·manifest 가 맞지 않으면 감시 상태를 쓰지 않는다
    local wt req_origin
    wt="$(jq -r '.worktree_root // empty' "$req" 2>/dev/null)"; req_origin="$(jq -r '.origin_root // empty' "$req" 2>/dev/null)"
    [ -n "$wt" ] && [ -e "$wt/.git" ] && [ -f "$wt/.agent-work/runtime.json" ] \
      || { echo "[FAIL] RUNTIME_BINDING_MISSING: 요청이 속한 피처의 결속(${wt:-?}/.agent-work/runtime.json)을 읽지 못했다 — 어느 버전의 요청인지 추측하지 않고 감시를 시작하지 않는다" >&2; return 1; }
    ( source "$(dirname "$SELF")/lib/paths.sh" && feature_paths_runtime "$(dirname "$SELF")/.." \
      && source "$(dirname "$SELF")/lib/runtime-artifact.sh" && source "$(dirname "$SELF")/lib/binding.sh" \
      && { wt_top="$(_feature_paths_explicit_root "요청의 worktree_root" "$wt" 2>&1)" || feature_paths_fail "$wt_top"; } \
      && binding_require "$wt_top" \
      && { bound_origin="$(_feature_paths_explicit_root "결속의 origin_root" "$(jq -r .origin_root <<< "$BINDING_JSON")" 2>&1)" || feature_paths_fail "$bound_origin"; } \
      && { [ "$(cd "${req_origin:-/nonexistent}" 2>/dev/null && pwd -P)" = "$bound_origin" ] \
           || feature_paths_fail "요청의 origin_root($req_origin)가 피처 결속($wt_top/.agent-work/runtime.json)의 원본($bound_origin)과 다르다 — 감시를 시작하지 않는다"; } \
      && { [ "$(_feature_paths_common_dir "$wt_top")" = "$(_feature_paths_common_dir "$bound_origin")" ] \
           || feature_paths_fail "요청의 worktree_root($wt)가 피처 결속의 원본($bound_origin)과 같은 저장소가 아니다 — 감시를 시작하지 않는다"; } ) || return 1
  fi
  limits_check
  jq -e 'type == "object" and all(.[]; . == null or type == "string")' <<< "$launch_env" >/dev/null 2>&1 || usage_error "--launch-env 는 {이름: 문자열|null} JSON 이어야 한다"
  [ -z "$resume_argv" ] || jq -e 'type == "array" and all(.[]; type == "string")' <<< "$resume_argv" >/dev/null 2>&1 || usage_error "--resume-argv 는 문자열 JSON 배열이어야 한다"
  [ -z "$launch_env_names" ] || jq -e 'type == "array" and all(.[]; type == "string")' <<< "$launch_env_names" >/dev/null 2>&1 || usage_error "--launch-env-names 는 문자열 JSON 배열이어야 한다"
  local rid cdir rec gen state argv pid lstart deadline
  rid="$(jq -r '.request_id // empty' "$req" 2>/dev/null)"; [ -n "$rid" ] || { echo "[CONTINUATION] 요청 id 를 읽지 못했다: $req" >&2; return 1; }
  state="$(jq -r '.state // empty' "$req" 2>/dev/null)"
  case "$state" in PREPARED|DISPATCHING|DISPATCHED|RESULT_READY) ;; *) echo "[CONTINUATION] 감시 대상이 아닌 요청 state: ${state:-?}" >&2; return 1;; esac
  cdir="$dir/continuation"; rec="$cdir/$rid.json"
  # 같은 요청의 살아 있는 감시자가 있으면 그것을 쓴다(결과 없는 재실행이 감시자를 겹쳐 띄우지 않는다) — 예산도 이번 환경이 아니라 그 세대의 기록으로 본다
  local reuse="" budget budget_text contract r_gen r_budget r_wait r_lock r_resume reuse_note="" skip
  if [ -f "$rec" ] && proc_alive "$(rec_get "$rec" '.supervisor.pid // empty')" "$(rec_get "$rec" '.supervisor.lstart // empty')" \
     && case "$(rec_get "$rec" '.phase')" in WAIT_NATIVE|RESUMING) true;; *) false;; esac; then reuse=1; fi
  if [ -n "$reuse" ]; then
    IFS=$'\x1f' read -r skip r_gen skip skip skip contract skip r_budget r_wait r_lock r_resume skip <<< "$(wake_record_read "$rec")"
    local recover
    recover="요청·감시자는 그대로다. 새 예산으로 다시 감시하려면 bash $(LC_ALL=C; printf '%q' "$SELF") cancel --dir $(LC_ALL=C; printf '%q' "$dir") $rid 로 이 세대를 멈춘 뒤(재개 러너가 떠 있지 않을 때) 같은 feature-run 명령을 실행한다"
    case "$contract" in
      v2) budget="$r_budget"; budget_text="세대 $r_gen 의 기록: 워커 $r_wait + 락 $r_lock + 재개 결과 $r_resume + 여유 $WAKE_MARGIN_SEC = $budget"
        [ "$r_wait/$r_lock/$r_resume" = "$WAIT_MAX/$LOCK_WAIT/$RESUME_WAIT" ] \
          || reuse_note="[CONTINUATION] 이번 환경의 대기 설정(워커 $WAIT_MAX, 락 $LOCK_WAIT, 재개 결과 $RESUME_WAIT)은 적용되지 않는다 — 살아 있는 세대의 예산($r_wait, $r_lock, $r_resume)을 쓴다. $recover";;
      legacy) budget="$WAKE_LEGACY_SEC"; budget_text="이전 버전 기록(세대 $r_gen, 워커 $r_wait + 락 $r_lock)의 고정 대기 $budget"
        [ $(( r_wait + r_lock )) -lt "$WAKE_LEGACY_SEC" ] \
          || { echo "[CONTINUATION] WAKE_BUDGET_CONFLICT: $budget_text 보다 워커·락 대기가 길다 — 깨우기가 결과보다 먼저 끝난다. $recover" >&2; return 1; };;
      *) echo "[CONTINUATION] WAKE_RECORD_INVALID: 살아 있는 감시자의 기록에서 예산을 읽지 못했다($rec: ${contract:-JSON 아님}). $recover" >&2; return 1;;
    esac
  else
    budget="$(wake_budget_sum "$WAIT_MAX" "$LOCK_WAIT" "$RESUME_WAIT")"
    budget_text="워커 $WAIT_MAX + 락 $LOCK_WAIT + 재개 결과 $RESUME_WAIT + 여유 $WAKE_MARGIN_SEC = $budget"
  fi
  if [ -n "$origin" ]; then
    wake_override_check "$budget" && delivery_hooks_check "$origin" "$budget" "$budget_text" "$runtime_id" \
      || { [ -z "$reuse" ] || echo "  $recover" >&2; return 1; }
  fi
  mkdir -p "$cdir" || { echo "[CONTINUATION] 디렉터리를 만들지 못했다: $cdir" >&2; return 1; }
  # 원본 저장소의 색인: 부모 세션 쪽 훅(다음 입력·세션 시작)이 피처 worktree 의 기록을 찾는다. 색인 실패는 시작 실패다(전달 경로가 없다).
  # 감시자를 띄우기 전에, 기존 감시자를 재사용할 때도 쓴다 — 색인 없이 살아 있는 감시자가 남지 않는다.
  if [ -n "$origin" ]; then
    mkdir -p "$origin/.agent-work/native-continuations" && printf '%s\n' "$rec" > "$origin/.agent-work/native-continuations/$rid.path" \
      || { echo "[CONTINUATION] 원본 색인을 쓰지 못했다: $origin/.agent-work/native-continuations" >&2; return 1; }
  fi
  if [ -n "$reuse" ]; then
    echo "[CONTINUATION] REUSED request=$rid generation=$r_gen pid=$(rec_get "$rec" '.supervisor.pid')"
    [ -z "$reuse_note" ] || echo "$reuse_note"
    wait_hint "$rec" "$state" "$origin" "$r_gen"
    return 0
  fi
  gen="$(date +%s)-$$-$RANDOM"
  if [ -n "$resume_argv" ]; then argv="$(jq -c . <<< "$resume_argv")"
  elif [ -n "$feature" ]; then argv="$(jq -cn --arg f "$feature" '["--feature", $f]')"; else argv='[]'; fi
  # 이전 세대 기록은 events 로 남기고 새로 쓴다(이전 세대의 결과를 이번 세대의 결과로 읽지 않는다)
  [ ! -f "$rec" ] || event "$rec" SUPERSEDED_GENERATION "$(jq -c '{generation, phase, outcome}' "$rec" 2>/dev/null || echo null)"
  jq -n --argjson v "$WAKE_RECORD_VERSION" --arg rid "$rid" --arg req "$req" --arg dir "$dir" --arg lr "$launch_root" --arg runner "$runner" --arg feature "$feature" \
     --argjson argv "$argv" --argjson lenv "$launch_env" --argjson lnames "${launch_env_names:-null}" --arg gen "$gen" --arg sid "${CLAUDE_CODE_SESSION_ID:-}" --arg cpid "${CLAUDE_PID:-}" \
     --arg clstart "$( [ -z "${CLAUDE_PID:-}" ] || proc_start "$CLAUDE_PID")" --arg now "$(now_iso)" --argjson e "$(now_epoch)" \
     --argjson poll "$POLL" --argjson dd "$DISPATCH_DIAG" --argjson cd "$CAPTURE_DIAG" --argjson lw "$LOCK_WAIT" --argjson wm "$WAIT_MAX" \
     --argjson rw "$RESUME_WAIT" --argjson mg "$WAKE_MARGIN_SEC" --argjson wb "$budget" --argjson ht "$HOOK_TIMEOUTS" --arg rtid "$runtime_id" \
    '{version:$v, request_id:$rid, request_path:$req, native_dir:$dir, launch_root:$lr, runner:$runner, feature:(if $feature=="" then null else $feature end),
      argv:$argv, launch_env:$lenv, launch_env_names:$lnames, generation:$gen, phase:"STARTING",
      owner:{session_id:(if $sid=="" then null else $sid end), claude_pid:(if $cpid=="" then null else $cpid end), claude_lstart:(if $clstart=="" then null else $clstart end)},
      limits:{poll_sec:$poll, dispatch_diag_sec:$dd, capture_diag_sec:$cd, lock_wait_sec:$lw, wait_max_sec:$wm,
              resume_wait_sec:$rw, wake_margin_sec:$mg, wake_budget_sec:$wb, wake_deadline_epoch:($e + $wb), hook_timeout_sec:$ht},
      started_at:$now, started_epoch:$e, supervisor:null, observed:null, diagnostics:[], resume:null, outcome:null}
     + (if $rtid == "" then {} else {runtime_id:$rtid} end)' \
    > "$rec.tmp.$$" && mv "$rec.tmp.$$" "$rec" || { echo "[CONTINUATION] 기록을 쓰지 못했다: $rec" >&2; return 1; }
  event "$rec" START_REQUESTED "$(jq -cn --arg g "$gen" --arg s "$state" '{generation:$g, request_state:$s}')"
  nohup bash "$SELF" run "$rec" "$gen" </dev/null >> "$cdir/$rid.supervisor.log" 2>&1 &
  pid=$!
  disown "$pid" 2>/dev/null || true
  deadline=$(( $(now_epoch) + START_TIMEOUT ))
  while :; do
    if [ "$(rec_get "$rec" '.generation')" = "$gen" ] && [ "$(rec_get "$rec" '.supervisor.pid // empty')" = "$pid" ] \
       && case "$(rec_get "$rec" '.phase')" in WAIT_NATIVE|RESUMING|TERMINAL|STOPPED) true;; *) false;; esac; then break; fi
    if ! kill -0 "$pid" 2>/dev/null; then
      rec_set "$rec" '.phase="STOPPED" | .outcome={code:"START_FAILED", detail:$d, at:$now}' --arg d "감시자 프로세스(pid $pid)가 시작 확인 전에 끝났다 — $cdir/$rid.supervisor.log" --arg now "$(now_iso)" || true
      echo "[CONTINUATION] START_FAILED: 감시자가 시작 확인 전에 끝났다(pid $pid). 로그: $cdir/$rid.supervisor.log" >&2
      return 1
    fi
    if [ "$(now_epoch)" -ge "$deadline" ]; then
      lstart="$(proc_start "$pid")"
      kill "$pid" 2>/dev/null || true   # 이 호출이 방금 띄운 감시자만 — 다른 프로세스는 건드리지 않는다
      rec_set "$rec" '.phase="STOPPED" | .outcome={code:"START_TIMEOUT", detail:$d, at:$now}' --arg d "감시자(pid $pid, $lstart)가 ${START_TIMEOUT}s 안에 시작을 확인하지 않았다" --arg now "$(now_iso)" || true
      echo "[CONTINUATION] START_TIMEOUT: 감시자가 ${START_TIMEOUT}s 안에 시작을 확인하지 않았다. 로그: $cdir/$rid.supervisor.log" >&2
      return 1
    fi
    sleep 0.1
  done
  echo "[CONTINUATION] STARTED request=$rid generation=$gen pid=$pid"
  wait_hint "$rec" "$state" "$origin" "$gen"
}

# ---------- run (감시자 본체) ----------
REC=""; GEN=""; SUP_LOCK=""
stop_with() { # phase code detail [extra-json]
  local extra="${4:-}"; [ -n "$extra" ] || extra='{}'
  rec_set "$REC" '.phase=$p | .outcome=({code:$c, detail:$d, at:$now} + $x)' --arg p "$1" --arg c "$2" --arg d "$3" --arg now "$(now_iso)" --argjson x "$extra" \
    || echo "[CONTINUATION] $1 $2 — 기록 실패, 상태: $3" >&2
  event "$REC" "$1" "$(jq -cn --arg c "$2" --arg d "$3" '{code:$c, detail:$d}')"
  echo "[CONTINUATION] $1 $2: $3"
  exit 0
}
diag_once() { # code detail — 같은 진단은 한 번만
  jq -e --arg c "$1" 'any(.diagnostics[]?; .code == $c)' "$REC" >/dev/null 2>&1 && return 0
  rec_set "$REC" '.diagnostics += [{code:$c, detail:$d, at:$now}]' --arg c "$1" --arg d "$2" --arg now "$(now_iso)" || true
  event "$REC" DIAGNOSTIC "$(jq -cn --arg c "$1" --arg d "$2" '{code:$c, detail:$d}')"
}
heartbeat() { rec_set "$REC" '.supervisor.heartbeat_at=$now | .supervisor.heartbeat_epoch=$e | .observed=$o' --arg now "$(now_iso)" --argjson e "$(now_epoch)" --argjson o "$1" || true; }
owner_gone() {
  local cpid clstart
  cpid="$(rec_get "$REC" '.owner.claude_pid // empty')"; clstart="$(rec_get "$REC" '.owner.claude_lstart // empty')"
  [ -n "$cpid" ] || return 1
  ! proc_alive "$cpid" "$clstart"
}
# 취소·세션 종료 — 대기 중에도, 락을 기다리는 동안에도, 재개 러너를 띄우기 직전에도 본다. 이미 띄운 러너는 멈추지 않는다(cancel 이 안내한다).
abort_check() {
  [ "$(cat "${REC%.json}.cancel" 2>/dev/null)" != "$GEN" ] || stop_with STOPPED CANCELLED "사용자 취소(cancel) — 재개하지 않는다. 요청·결과는 그대로 남는다"
  if owner_gone; then stop_with STOPPED OWNER_SESSION_GONE "요청을 발행한 메인 Claude Code 프로세스(pid $(rec_get "$REC" '.owner.claude_pid'))가 끝났다 — 세션 종료를 진행 의사로 보지 않는다. 요청은 그대로 남는다"; fi
}

do_resume() { # req ndir
  local req="$1" ndir="$2" rid lock_dir lock_pid lock_seen="" deadline runlog child rc tries=0 st pend_path next_rid next_state rs_status rs_reason launch runner
  rid="$(rec_get "$REC" '.request_id')"; launch="$(rec_get "$REC" '.launch_root')"; runner="$(rec_get "$REC" '.runner')"
  lock_dir="$(dirname "$ndir")/.runner.lock"; runlog="${REC%.json}.runner.log"
  rec_set "$REC" '.phase="RESUMING" | .resume={observed_ready_at:$now, observed_ready_epoch:$e}' --arg now "$(now_iso)" --argjson e "$(now_epoch)" || stop_with STOPPED STATE_WRITE_FAILED "RESUMING 기록 실패 — 재개하지 않는다"
  event "$REC" RESULT_READY_OBSERVED null
  deadline=$(( $(now_epoch) + LOCK_WAIT ))
  while :; do
    # 다른 러너(수동 재실행·종료 중인 직전 러너)가 락을 쥐고 있으면 끝나기를 기다린 뒤 state 를 다시 본다.
    # 재개한 러너가 락 경합(75)으로 돌아와도 여기로 돌아온다 — 횟수가 아니라 락 대기 상한(LOCK_WAIT)이 끝을 정한다.
    while [ -d "$lock_dir" ]; do
      abort_check
      lock_pid="$(cat "$lock_dir/pid" 2>/dev/null || true)"
      if [ -z "$lock_pid" ]; then
        [ -n "$lock_seen" ] || lock_seen="$(now_epoch)"
        # pid 없는 락: 생성 직후일 수 있다. 오래 남으면 죽은 러너의 흔적일 수 있지만 지우지 않는다(러너의 락 규약은 러너가 판단한다).
        [ $(( $(now_epoch) - lock_seen )) -lt 10 ] || stop_with STOPPED RUNNER_LOCK_STUCK "러너 락($lock_dir)이 pid 없이 10s 넘게 남아 있다 — 재개하지 않는다. 러너가 확실히 없으면 사용자 확인 뒤 그 디렉터리를 정리하고 같은 feature-run 명령을 실행한다" '{"retryable":false}'
        heartbeat '{"waiting":"runner_lock_no_pid"}'
      elif kill -0 "$lock_pid" 2>/dev/null; then
        lock_seen=""
        heartbeat "$(jq -cn --arg p "$lock_pid" '{waiting:"runner_lock", pid:$p}')"
      else
        lock_seen=""
        break   # 죽은 pid 의 락은 러너의 claim 이 치운다
      fi
      [ "$(now_epoch)" -lt "$deadline" ] || stop_with STOPPED RUNNER_LOCK_TIMEOUT "다른 러너가 ${LOCK_WAIT}s 넘게 락을 쥐고 있다(pid ${lock_pid:-기록 중}) — 재개하지 않는다"
      sleep "$POLL"
    done
    # 락을 기다리는 동안 다른 실행이 소비했을 수 있다 — 재개 직전에 다시 확인한다.
    st="$(jq -r '.state // empty' "$req" 2>/dev/null)"; pend_path="$(jq -r '.request_path // empty' "$ndir/pending.json" 2>/dev/null)"
    [ "$st" = RESULT_READY ] && [ "$pend_path" = "$req" ] \
      || stop_with TERMINAL CONSUMED_ELSEWHERE "재개 직전 확인: 요청 state ${st:-없음}, pending ${pend_path:-없음} — 다른 실행이 이미 처리했다(재개하지 않음)"
    abort_check
    tries=$((tries + 1))
    rec_set "$REC" '.resume.started_at=$now | .resume.started_epoch=$e | .resume.attempt=$n | .resume.argv=.argv' --arg now "$(now_iso)" --argjson e "$(now_epoch)" --argjson n "$tries" \
      || stop_with STOPPED STATE_WRITE_FAILED "재개 시작 기록 실패 — 재개하지 않는다"
    event "$REC" RESUME_START "$(jq -cn --argjson n "$tries" '{attempt:$n}')"
    printf '===== resume attempt %s %s =====\n' "$tries" "$(now_iso)" >> "$runlog"
    # 인자는 기록의 JSON 배열에서 그대로 꺼낸다(eval 없음).
    local -a argv=()
    while IFS= read -r -d '' a; do argv+=("$a"); done < <(jq -j '.argv[] | . + "\u0000"' "$REC")
    # 환경은 처음 실행이 받은 값으로 되돌린다(러너가 export 로 바꾼 FEATURE_PROJECT_ROOT 등 — 수동 재실행과 같은 조건). 없던 변수는 지운다(이름 목록 밖 — 감시자가 물려받은 호출 스택의 임시 대입 RUN_TAG 등).
    local -a envargs=() unsetargs=()
    while IFS= read -r -d '' a; do envargs+=("$a"); done < <(jq -j '(.launch_env // {}) | to_entries | ([.[] | select(.value == null) | "-u\u0000" + .key + "\u0000"] + [.[] | select(.value != null) | .key + "=" + .value + "\u0000"]) | join("")' "$REC")   # env 는 -u 를 대입보다 앞에 받는다
    while IFS= read -r a; do unsetargs+=(-u "$a"); done < <(compgen -e | jq -Rr --slurpfile r "$REC" '. as $n | $r[0] | select((.launch_env_names | type) == "array" and (.launch_env_names | any(. == $n) | not) and ((.launch_env // {}) | has($n) | not)) | $n')
    # abort_check 와 실행 사이에 기록·인자 조립이 있다 — exec 직전에 취소를 다시 본다(76 = 실행 전 취소, 러너가 쓰지 않는 코드).
    ( cd "$launch" && { [ "$(cat "${REC%.json}.cancel" 2>/dev/null)" != "$GEN" ] || exit 76; } \
      && exec env ${unsetargs[@]+"${unsetargs[@]}"} ${envargs[@]+"${envargs[@]}"} FEATURE_CONTINUATION_PARENT="$rid" FEATURE_CONTINUATION_GENERATION="$GEN" bash "$runner" ${argv[@]+"${argv[@]}"} ) >> "$runlog" 2>&1 &
    child=$!
    rec_set "$REC" '.resume.runner_pid=$p' --arg p "$child" || true
    while kill -0 "$child" 2>/dev/null; do heartbeat "$(jq -cn --arg p "$child" '{waiting:"resumed_runner", pid:$p}')"; wake_pause "$POLL" runner "$child"; done
    wait "$child"; rc=$?
    if [ "$rc" = 76 ] && [ "$(cat "${REC%.json}.cancel" 2>/dev/null)" = "$GEN" ]; then
      stop_with STOPPED CANCELLED "사용자 취소(cancel) — 재개 러너 실행 직전 확인에서 멈췄다(러너 미실행). 요청·결과는 그대로 남는다"
    fi
    # 75 = 락 경합 또는 락을 잡은 뒤 재개 대상(pending·RESULT_READY)이 이 요청이 아님(FEATURE_CONTINUATION_PARENT 가 있을 때 러너가 쓰는 코드)
    #      — 러너는 아무것도 하지 않았다. 락 대기로 돌아가 state 를 다시 본다(다른 실행이 처리했으면 CONSUMED_ELSEWHERE).
    if [ "$rc" = 75 ] && [ "$(now_epoch)" -lt "$deadline" ]; then event "$REC" RESUME_LOCK_CONFLICT null; sleep "$POLL"; continue; fi
    break
  done
  rs_status="$(jq -r '.status // empty' "$(dirname "$ndir")/run-state.json" 2>/dev/null)"; rs_reason="$(jq -r '.reason // empty' "$(dirname "$ndir")/run-state.json" 2>/dev/null)"
  next_rid="$(jq -r '.request_id // empty' "$ndir/pending.json" 2>/dev/null)"; next_state=""
  [ -z "$next_rid" ] || next_state="$(jq -r '.state // empty' "$(jq -r '.request_path' "$ndir/pending.json")" 2>/dev/null)"
  local x; x="$(jq -cn --argjson rc "$rc" --arg s "$rs_status" --arg r "$rs_reason" --arg n "$next_rid" --arg ns "$next_state" --arg log "$runlog" --arg now "$(now_iso)" --argjson e "$(now_epoch)" \
    '{runner_rc:$rc, run_status:(if $s=="" then null else $s end), run_reason:(if $r=="" then null else $r end),
      next_request_id:(if $n=="" then null else $n end), next_request_state:(if $ns=="" then null else $ns end), runner_log:$log, finished_at:$now, finished_epoch:$e}')"
  rec_set "$REC" '.resume += $x' --argjson x "$x" || true
  case "$rc" in
    42)
      if [ -n "$next_rid" ] && [ "$next_rid" != "$rid" ]; then
        stop_with TERMINAL NEXT_NATIVE "재개한 러너가 다음 native 요청 $next_rid($next_state)을 발행했다 — 부모 세션이 그 dispatch 한 줄을 한 번 보낸다" "$x"
      fi
      stop_with STOPPED RESUME_NO_PROGRESS "재개한 러너가 같은 요청($rid, state ${next_state:-?})으로 exit 42 — 다시 재개하지 않는다(반복 재개 금지). 러너 로그: $runlog" "$x";;
    0) stop_with TERMINAL RUNNER_EXIT_0 "재개한 러너 종료: exit 0 (${rs_status:-?})" "$x";;
    2) stop_with TERMINAL NEED_USER "재개한 러너 종료: NEED_USER (${rs_reason:-?})" "$x";;
    3) stop_with TERMINAL NEED_DOCS "재개한 러너 종료: NEED_DOCS (${rs_reason:-?})" "$x";;
    75) stop_with STOPPED RUNNER_LOCK_CONFLICT "락 대기 상한(${LOCK_WAIT}s) 안에 재개하지 못했다 — 다른 러너가 계속 락을 잡았다(시도 ${tries}회)" "$x";;
    *) stop_with TERMINAL RUNNER_ERROR "재개한 러너 종료: exit $rc (${rs_status:-?} ${rs_reason:-})" "$x";;
  esac
}

cmd_run() {
  REC="${1:-}"; GEN="${2:-}"
  [ -f "$REC" ] && [ -n "$GEN" ] || usage_error "run <기록 파일> <generation>"
  [ "$(rec_get "$REC" '.generation')" = "$GEN" ] || { echo "[CONTINUATION] 세대 불일치 — 이 감시자는 시작하지 않는다" >&2; exit 1; }
  runtime_owner_check "$(rec_get "$REC" '.runtime_id // empty')" "감시 기록 $REC" || exit 1
  POLL="$(rec_get "$REC" '.limits.poll_sec')"; DISPATCH_DIAG="$(rec_get "$REC" '.limits.dispatch_diag_sec')"; CAPTURE_DIAG="$(rec_get "$REC" '.limits.capture_diag_sec')"
  LOCK_WAIT="$(rec_get "$REC" '.limits.lock_wait_sec')"; WAIT_MAX="$(rec_get "$REC" '.limits.wait_max_sec')"
  # 요청 단위 감시자 잠금 — 같은 기록에 두 감시자가 돌지 않는다
  SUP_LOCK="${REC%.json}.supervisor.lock"
  if ! mkdir "$SUP_LOCK" 2>/dev/null; then
    local opid olstart; opid="$(cat "$SUP_LOCK/pid" 2>/dev/null)"; olstart="$(cat "$SUP_LOCK/lstart" 2>/dev/null)"
    if proc_alive "$opid" "$olstart"; then echo "[CONTINUATION] 같은 요청의 감시자(pid $opid)가 이미 돈다 — 시작하지 않는다" >&2; exit 1; fi
    rm -rf "$SUP_LOCK" && mkdir "$SUP_LOCK" || { echo "[CONTINUATION] 감시자 잠금 실패: $SUP_LOCK" >&2; exit 1; }
  fi
  printf '%s\n' "$$" > "$SUP_LOCK/pid"; proc_start "$$" > "$SUP_LOCK/lstart"
  trap 'rm -rf "$SUP_LOCK" 2>/dev/null' EXIT
  trap 'stop_with STOPPED SUPERVISOR_SIGNALED "감시자가 신호를 받았다 — 요청과 결과는 그대로 남는다"' TERM INT HUP
  local req ndir started st pend_path seen_disp="" cap first_cap="" now
  req="$(rec_get "$REC" '.request_path')"; ndir="$(rec_get "$REC" '.native_dir')"; started="$(rec_get "$REC" '.started_epoch')"
  rec_set "$REC" '.phase="WAIT_NATIVE" | .supervisor={pid:$p, lstart:$l, generation:$g, started_at:$now, heartbeat_at:$now, heartbeat_epoch:$e}' \
    --arg p "$$" --arg l "$(proc_start "$$")" --arg g "$GEN" --arg now "$(now_iso)" --argjson e "$(now_epoch)" || exit 1
  event "$REC" WAIT_NATIVE "$(jq -cn --arg p "$$" '{pid:$p}')"
  cap="$ndir/results/$(rec_get "$REC" '.request_id').capture.json"
  while :; do
    abort_check
    [ -f "$req" ] || stop_with STOPPED REQUEST_MISSING "요청 파일이 없다: $req"
    st="$(jq -r '.state // empty' "$req" 2>/dev/null)" || st=""
    [ -n "$st" ] || stop_with STOPPED REQUEST_UNREADABLE "요청 파일을 읽을 수 없다: $req"
    pend_path="$(jq -r '.request_path // empty' "$ndir/pending.json" 2>/dev/null)"
    heartbeat "$(jq -cn --arg s "$st" --argjson e "$(now_epoch)" '{request_state:$s, epoch:$e}')"
    case "$st" in
      RESULT_READY)
        [ "$pend_path" = "$req" ] || stop_with TERMINAL SUPERSEDED "pending 이 다른 요청(${pend_path:-없음})을 가리킨다 — 재개하지 않는다"
        do_resume "$req" "$ndir";;
      CONSUMED) stop_with TERMINAL CONSUMED_ELSEWHERE "다른 실행이 결과를 이미 소비했다";;
      REJECTED) stop_with TERMINAL REJECTED "요청이 불수용(REJECTED)됐다: $(jq -r '.rejection.code // "?"' "$req")";;
      PREPARED|DISPATCHING|DISPATCHED)
        [ "$pend_path" = "$req" ] || stop_with TERMINAL SUPERSEDED "pending 이 다른 요청(${pend_path:-없음})을 가리킨다 — 이 요청은 더 감시하지 않는다"
        case "$st" in
          PREPARED) [ $(( $(now_epoch) - started )) -lt "$DISPATCH_DIAG" ] || diag_once DISPATCH_NOT_STARTED "요청이 ${DISPATCH_DIAG}s 넘게 PREPARED 다 — 부모 세션이 dispatch 한 줄을 보내지 않았다";;
          DISPATCHING)
            [ -n "$seen_disp" ] || seen_disp="$(now_epoch)"
            [ $(( $(now_epoch) - seen_disp )) -lt "$DISPATCH_DIAG" ] || diag_once DISPATCH_UNCONFIRMED "dispatch 시도 뒤 ${DISPATCH_DIAG}s 동안 실행 확인·결과가 없다 — 실행 여부 불명(재전송하지 않는다)";;
        esac
        # 캡처 파일은 있는데 state 가 RESULT_READY 로 오르지 않았다 — 훅의 상태 쓰기 실패·중단. 감시자는 RESULT_READY 를 대신 쓰지 않는다.
        if [ -f "$cap" ]; then
          [ -n "$first_cap" ] || first_cap="$(now_epoch)"
          [ $(( $(now_epoch) - first_cap )) -lt "$CAPTURE_DIAG" ] \
            || stop_with STOPPED CAPTURE_STATE_INCONSISTENT "결과 캡처($cap)는 있는데 요청 state 가 ${CAPTURE_DIAG}s 넘게 $st 다 — 훅의 상태 기록이 실패했다. 자동 수용하지 않는다(요청·캡처 보존). 훅 흔적: $ndir/hook-trace.jsonl"
        fi;;
      *) stop_with STOPPED REQUEST_STATE_UNKNOWN "알 수 없는 요청 state: $st";;
    esac
    # 상한 확인과 결과 기록이 겹치면 결과가 이긴다 — state 를 읽은 뒤 바뀌었으면 한 번 더 본다
    now="$(now_epoch)"
    if [ $(( now - started )) -ge "$WAIT_MAX" ]; then
      [ "$(jq -r '.state // empty' "$req" 2>/dev/null)" = "$st" ] || continue
      stop_with STOPPED NATIVE_WAIT_TIMEOUT "native 대기 상한(${WAIT_MAX}s) 초과 — 요청 state $st 그대로 보존. Agent 실패로 보지 않으며 재전송·정리하지 않는다. 같은 feature-run 명령을 다시 실행하면 새 감시자가 이어서 본다"
    fi
    wake_pause "$POLL" capture "$cap"
  done
}

# ---------- status / cancel ----------
cmd_status() {
  local dir="" rid="" holder=""
  while [ $# -gt 0 ]; do case "$1" in --dir) dir="${2:-}"; shift;; --holder-pid) holder="${2:-}"; shift;; *) rid="$1";; esac; shift; done
  local f
  # --holder-pid: 그 pid 가 재개 중(RESUMING)인 감시 기록이 띄운 러너인가 — 요청 id 를 출력하고 0, 아니면 1(읽기 전용)
  if [ -n "$holder" ]; then
    for f in "$dir"/continuation/*.json; do
      [ -f "$f" ] || continue
      jq -e --arg p "$holder" '.phase == "RESUMING" and ((.resume.runner_pid // "") | tostring) == $p' "$f" >/dev/null 2>&1 || continue
      jq -r '.request_id' "$f"; return 0
    done
    return 1
  fi
  [ -d "$dir/continuation" ] || { echo "[CONTINUATION] 기록 없음: $dir/continuation"; return 0; }
  for f in "$dir"/continuation/*.json; do
    [ -f "$f" ] || continue
    [ -z "$rid" ] || [ "$(basename "$f" .json)" = "$rid" ] || continue
    runtime_owner_check "$(rec_get "$f" '.runtime_id // empty')" "감시 기록 $f" || return 1
    jq -r '"\(.request_id) phase=\(.phase) outcome=\(.outcome.code // "-") generation=\(.generation) supervisor=\(.supervisor.pid // "-") heartbeat=\(.supervisor.heartbeat_at // "-")"' "$f" 2>/dev/null
  done
}
cmd_cancel() {
  local dir="" rid=""
  while [ $# -gt 0 ]; do case "$1" in --dir) dir="${2:-}"; shift;; *) rid="$1";; esac; shift; done
  [ -n "$rid" ] && [ -f "$dir/continuation/$rid.json" ] || usage_error "cancel --dir <native-agent> <request_id> — 기록이 없다"
  runtime_owner_check "$(rec_get "$dir/continuation/$rid.json" '.runtime_id // empty')" "감시 기록 $dir/continuation/$rid.json" || return 1
  # 취소는 지금 세대에만 결속한다 — 나중에 같은 요청을 다시 감시하는 새 세대를 멈추지 않는다
  local f="$dir/continuation/$rid.json" gen; gen="$(jq -r '.generation // empty' "$f")"
  printf '%s\n' "$gen" > "${f%.json}.cancel" || return 1
  echo "[CONTINUATION] 취소 요청 기록: $rid generation $gen (감시자가 다음 확인에서 멈춘다 — 락 대기 중이면 재개하지 않는다)"
  # 재개 러너가 이미 떠 있으면 취소는 그 러너를 멈추지 않는다 — 감시자는 신호로 러너를 정리하지 않는다
  local rpid started
  rpid="$(jq -r 'if .phase == "RESUMING" then (.resume.runner_pid // empty) else empty end' "$f" 2>/dev/null)"
  started="$(jq -r 'if .phase == "RESUMING" then (.resume.started_at // empty) else empty end' "$f" 2>/dev/null)"
  if [ -n "$rpid" ] && kill -0 "$rpid" 2>/dev/null; then
    echo "[CONTINUATION] 주의: 재개 러너(pid $rpid)가 이미 실행 중이다 — 취소로 멈추지 않는다. 멈추려면 사용자 확인 뒤 그 프로세스를 직접 종료한다(러너 출력: ${f%.json}.runner.log)"
  elif [ -z "$rpid" ] && [ -n "$started" ]; then
    echo "[CONTINUATION] 주의: 재개가 시작됐다($started) — 실행 직전 확인에 걸리면 러너를 띄우지 않지만, 이미 떴으면 취소가 보장되지 않는다. 결과는 status 와 러너 출력(${f%.json}.runner.log)으로 확인한다"
  fi
  return 0
}

command -v jq >/dev/null 2>&1 || { echo "[CONTINUATION] jq 가 없다" >&2; exit 1; }
sub="${1:-}"; [ $# -eq 0 ] || shift
case "$sub" in
  start) cmd_start "$@";;
  run) cmd_run "$@";;
  status) cmd_status "$@";;
  cancel) cmd_cancel "$@";;
  *) usage_error "하위 명령은 start|run|status|cancel";;
esac
