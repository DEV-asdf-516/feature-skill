#!/usr/bin/env bash
# 단일 스모크 작업을 파일의 남은 시간 한도 내에서 실행한다.

# 소유 기록 = $LOGS/pgids/ 아래 프로세스별 파일(<작업>.group = 스모크 그룹 ID, <작업>.dog = 감시자 pid). 기록은 그 프로세스가 시작 즉시 스스로 쓴다 —
# run_one 이 대신 쓰면 게시 전에 run_one 이 죽을 때 최상위 정리가 그 그룹·감시자를 알 수 없다. 임시 파일에 쓴 뒤 mv 로 바꾸므로 읽는 쪽은 잘린 값을 보지 않는다.
publish_self() { # rec — 호출한 서브셸 자신의 pid 를 기록에 쓴다(bash 3.2 에는 BASHPID 가 없어 sh 의 PPID 로 얻는다)
  sh -c 'echo $PPID > "$1"' _ "${1%/*}/.${1##*/}.tmp" && mv -f "${1%/*}/.${1##*/}.tmp" "$1"
}
pid_alive() { # pid — 없거나 좀비면 1
  local st; st="$(ps -o stat= -p "$1" 2>/dev/null)"
  case "$st" in ''|Z*) return 1;; esac
}
secs_of_times() { # "XmY.YYYs" → 초
  awk -v v="$1" 'BEGIN { split(v, a, "m"); sub(/s$/, "", a[2]); printf "%.2f", a[1] * 60 + a[2] }'
}
lock_dir() { # dir — mkdir 잠금(SMOKE_LOCK_WAIT_TICKS × 0.1초, 기본 300 = 30초까지 기다린다. 잠금 실패 경로를 시험하는 스모크가 줄인다)
  local n=0 max="${SMOKE_LOCK_WAIT_TICKS:-300}"
  case "$max" in ''|*[!0-9]*) max=300;; esac
  [ "${#max}" -le 6 ] || max=300; max=$((10#$max))
  until mkdir "$1" 2>/dev/null; do n=$((n + 1)); [ "$n" -lt "$max" ] || return 1; sleep 0.1; done
}
# 결과 줄 하나를 기록한다: 작업 줄은 jobs.txt, 결과 단위(파일 전체·일부 선택한 묶음)의 줄은 stdout 과 summary.txt
emit_result() { # logs-dir job-id file is-shard status-line(PASS|FAIL|SKIP) secs extra
  local logs="$1" id="$2" file="$3" shard="$4" st="$5" secs="$6" extra="$7" line fname n want worst
  line="$st $id ${secs}s${extra:+ $extra}"
  printf '%s\n' "$line" >> "$logs/jobs.txt"
  if [ "$st" = FAIL ]; then : > "$logs/failed"; fi
  if [ "$shard" = 0 ] || ! grep -qxF "$file" "$logs/complete-files"; then
    printf '%s\n' "$line" | tee -a "$logs/summary.txt"
    return 0
  fi
  printf '  · %s\n' "$line"
  fname="$(basename "$file")"
  lock_dir "$logs/shards/$fname.lock" || { echo "[run-smokes] $file: 묶음 집계 잠금을 얻지 못했다(결과 줄 없음 → MISSING)" >&2; return 0; }
  printf '%s\t%s\n' "$line" "$(mono)" >> "$logs/shards/$fname.results"
  n="$(grep -c . "$logs/shards/$fname.results")"; want="$(cat "$logs/shards/$fname.expected")"
  if [ "$n" = "$want" ]; then
    # 묶음이 모두 끝났다 — 가장 나쁜 결과(TIMEOUT > INCONCLUSIVE > 실패 > 통과)를 파일 결과로, 시간은 첫 묶음 시작부터
    # 집계를 읽지 못하면 파일 결과 줄을 쓰지 않는다(MISSING) — 일부만 읽은 결과로 통과를 쓰지 않게
    if ! worst="$(awk -F'\t' '{ m = split($1, w, " "); r = 0; x = ""; for (i = 4; i <= m; i++) x = x (x == "" ? "" : " ") w[i]
        if (w[1] == "SKIP") r = 1; if (w[1] == "FAIL") r = 2; if (x ~ /^INCONCLUSIVE/) r = 3; if (x ~ /^TIMEOUT/) r = 4
        if (r > best || NR == 1) { best = r; bx = x } } END { print best "\t" bx }' "$logs/shards/$fname.results")"; then
      echo "[run-smokes] $file: 묶음 결과를 읽지 못했다(파일 결과 줄 없음 → MISSING)" >&2; rmdir "$logs/shards/$fname.lock"; return 0
    fi
    secs=0
    if [ -f "$logs/shards/$fname.start" ]; then secs=$(( $(date +%s) - $(cat "$logs/shards/$fname.start") )); fi
    case "${worst%%$'\t'*}" in
      0) line="PASS $file ${secs}s";;
      1) line="SKIP $file ${secs}s (fail-fast)";;
      2) line="FAIL $file ${secs}s";;
      *) line="FAIL $file ${secs}s ${worst#*$'\t'}";;
    esac
    printf '%s\n' "$line" | tee -a "$logs/summary.txt"
  fi
  rmdir "$logs/shards/$fname.lock"
}
run_one() { # job-line logs-dir timeout-sec grace-ticks fail-fast
  local job="$1" t id name interp=bash log rec marker unowned s rc cmd_pid dog_pid dog_rc=0 dog_stops=0 tries=0 monitor_was_on=0 child_grace
  local cases="" shard=0 limit ivdir ivs ivls ive ivrec ivf iv_fail="" ivp="" m0 m1 tm user sys status extra want got ivsorted ivnames
  local m0_ms m1_ms now_ms used_ms=0 limit_ms deadline_ms a b timed_out=0
  local ivre='^(-|[0-9]+\.[0-9]+( [0-9]+\.[0-9]+)?)$'
  t="${job%%|*}"; cases="${job#*|}"
  if [ -n "$cases" ]; then shard=1; id="$t@$cases"; ivp="묶음 구간 "; else id="$t"; fi
  if [ "${5:-0}" = 1 ] && [ -f "$2/failed" ]; then
    emit_result "$2" "$id" "$t" "$shard" SKIP 0 "(fail-fast)" >/dev/null
    return 0
  fi
  name="$(basename "$id")"; log="$2/$name.log"; rec="$2/pgids/$name"; marker="$2/$name.timeout"; unowned="$2/$name.unowned"
  s="$(date +%s)"; m0="$(mono)"; child_grace=$(( $4 / 2 )); [ "$child_grace" -ge 1 ] || child_grace=1
  case "$t" in *.py) interp=python3;; esac
  # 파일 한도는 묶음마다 새로 주지 않는다: 한도는 그 파일의 묶음이 하나라도 도는 시간(묶음 구간의 합집합 — 나누지 않은 파일이 도는 벽시계와 같은 뜻)에 건다.
  # 묶음은 시작할 때 끝난 묶음과 도는 묶음의 구간 합집합을 뺀 나머지를 받는다 — 대기열 시간은 들어가지 않고, 동시에 도는 묶음이 한도를 겹쳐 쓰지도 않는다
  # (나머지만큼 돌아도 합집합은 그만큼만 늘어난다). 첫 묶음의 시작 시각은 파일 결과 줄의 경과에 쓴다
  limit="$3"
  if [ "$shard" = 1 ]; then
    ( set -C; echo "$s" > "$2/shards/$(basename "$t").start" ) 2>/dev/null
    # 구간은 단조 시계(mono)로 적는다. 시작 시각 취득·읽기·계산·자기 시작 기록은 모두 파일별 잠금 안에서 한다 — 동시에 시작한 묶음이 서로의 구간을 못 본 채
    # 한도를 받지 않게, 그리고 잠금을 기다리기 전에 잰 시각이 그동안 먼저 잠금을 얻은 묶음의 시작보다 과거가 되어 그 구간을 음수로 세지 않게.
    # 한도는 실패 쪽으로 닫는다: 잠금·시각·기록 읽기(디렉터리 목록·일반 파일·cat)·해석·계산·기록 중 하나라도 실패하면
    # 쓴 시간을 셀 수 없으니 실행하지 않고 INCONCLUSIVE 로 적는다 — 읽지 못한 구간을 0 으로 세어 한도를 늘리지 않게.
    # 장부 불변조건: 기록 이름은 계획 때 적은 이름 목록과 같고, 기록 하나는 정확히 한 줄 '-'(시작 전)·'<시작>'(도는 중)·'<시작> <끝>'(끝남)이며 시작 ≤ 끝, 시작 ≤ 지금이다.
    # 기록은 임시 파일(.<이름>.tmp — 목록에서 빠지는 점 파일)에 쓴 뒤 mv 로 바꾼다 — 읽는 쪽이 덮어쓰는 중인 빈 파일을 보고 그 구간을 빼먹지 않는다
    ivdir="$2/shards/$(basename "$t").iv"
    if ! lock_dir "$ivdir.lock"; then
      iv_fail="묶음 구간 잠금 실패"
    else
      ivs=""
      if ! { m0="$(mono)" && to_ms m0_ms "$m0"; }; then
        iv_fail="묶음 구간 시계 실패"
      elif [ ! -d "$ivdir" ] || [ -L "$ivdir" ]; then
        iv_fail="묶음 구간 읽기 실패(구간 디렉터리 없음)"
      elif [ ! -r "$ivdir" ] || [ ! -x "$ivdir" ] || ! ivls="$(ls "$ivdir" 2>/dev/null)"; then
        # 권한은 ls 와 따로 본다 — GNU ls 는 검색 권한 없는 디렉터리(0600)에서도 이름 목록을 내고 성공한다
        iv_fail="묶음 구간 읽기 실패(목록)"
      else
        while IFS= read -r ive; do
          [ -n "$ive" ] || continue
          ivf="$ivdir/$ive"
          if ! { [ -f "$ivf" ] && [ ! -L "$ivf" ] && ivrec="$(cat "$ivf")"; }; then iv_fail="묶음 구간 읽기 실패($ive)"; break; fi
          [[ "$ivrec" =~ $ivre ]] || { iv_fail="묶음 구간 해석 실패"; break; }
          [ "$ivrec" != - ] || continue
          # 도는 묶음(시작만)은 지금(m0)까지 센다. 끝난 묶음도 끝을 지금에서 자른다 — 지금 뒤는 이 묶음의 구간(m0 부터)이 합집합에 넣으므로,
          # 잠금 안에서 m0 를 잰 뒤 끝을 적은 묶음의 지금 뒤 시간까지 빼면 같은 시간을 두 번 센다. 검사(시작 ≤ 끝, 시작 ≤ 지금)는 자르기 전 기록 그대로 한다
          to_ms a "${ivrec%% *}"; b="$m0_ms"; [ "$ivrec" = "${ivrec%% *}" ] || to_ms b "${ivrec#* }"
          [ "$a" -le "$b" ] && [ "$a" -le "$m0_ms" ] || { iv_fail="묶음 구간 해석 실패"; break; }
          [ "$b" -le "$m0_ms" ] || b="$m0_ms"
          ivs+="$a $b"$'\n'
        done <<< "$ivls"
      fi
      if [ -z "$iv_fail" ]; then
        used_ms="$(set -o pipefail; printf '%s' "$ivs" | sort -n \
          | awk '{ if (NR == 1 || $1 > ce) { tot += ce - cs; cs = $1; ce = $2 } else if ($2 > ce) ce = $2 } END { if (NR) tot += ce - cs; printf "%.0f\n", tot }')" \
          && [[ "$used_ms" =~ ^[0-9]+$ ]] || iv_fail="묶음 구간 계산 실패"
      fi
      # 이름 대조는 기록 내용 검사 뒤에 한다 — 깨진 기록은 이름과 무관하게 읽기·해석 실패로 적힌다. 두 목록을 모두 읽은 뒤에만 비교한다
      if [ -n "$iv_fail" ]; then :
      elif ! ivsorted="$(set -o pipefail; printf '%s\n' "$ivls" | LC_ALL=C sort)" || ! ivnames="$(cat "$ivdir.names" 2>/dev/null)"; then iv_fail="묶음 구간 읽기 실패(이름 목록)"
      elif [ "$ivsorted" != "$ivnames" ]; then iv_fail="묶음 구간 기록 목록 불일치"; fi
      if [ -z "$iv_fail" ]; then
        { echo "$m0" > "$ivdir/.$name.tmp" && mv -f "$ivdir/.$name.tmp" "$ivdir/$name"; } 2>/dev/null || iv_fail="묶음 구간 기록 실패"
      fi
      rmdir "$ivdir.lock"
    fi
  elif ! to_ms m0_ms "$m0"; then
    iv_fail="시계 실패"
  fi
  # 한도는 마감 시각(시작 시각 + 남은 한도, 단조 시계)으로 건다 — 쓴 시간을 반올림해 덜 빼거나, 감시자가 늦게 떠서 마감을 넘기지 않게
  if [ -z "$iv_fail" ]; then
    limit_ms=$(( $3 * 1000 - used_ms )); deadline_ms=$(( m0_ms + limit_ms )); limit="$(ms_secs "$limit_ms")"
  else
    limit=""
  fi
  printf '%s\t%s\t%s\n' "$s" "$id" "$log" > "$2/running/$name"
  # 스모크가 물려받으면 실제 외부 호출·판정 오염이 되는 호출 쪽 변수를 지운다: 알림(NTFY_* 전부 — 주제·서버·토큰·curl 경로),
  # 메인 Claude Code 세션(CLAUDE_PID·CLAUDE_CODE_SESSION_ID — 실제 세션 전사를 결속하거나 읽지 않게), 모델·effort 강제. 필요한 스모크는 자기 값을 명시한다.
  # native 자동 재개가 띄운 러너의 표식(FEATURE_CONTINUATION_PARENT·_GENERATION)과 러너 내부 변수(FEATURE_NATIVE_DEFER_PRINT·RUN_TAG 등)도 지운다 — 러너의 targeted test·verify 로 돈 스모크 안의 러너가 재개 실행 오인(75)·dispatch 미출력·태그 오염으로 끝나지 않게.
  # 호출 쪽이 준 사례 선택(SMOKE_CASES·SMOKE_CASE_LOG)도 지운다 — 묶음 작업만 자기 값을 받는다.
  # (run_one 은 xargs 가 띄운 새 셸에서 돈다 — 여기서 계산한다)
  local v unset_args=() case_env=()
  for v in $(compgen -v NTFY_) CLAUDE_PID CLAUDE_CODE_SESSION_ID CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_EFFORT_LEVEL \
      FEATURE_CONTINUATION_PARENT FEATURE_CONTINUATION_GENERATION FEATURE_PROJECT_ROOT FEATURE_LIVE_TEE FEATURE_NATIVE_DEFER_PRINT FEATURE_ORIGIN_ROOT \
      CONTRACT_FEATURE_ID RUN_TAG NATIVE_WORKER_SITE TEST_LOG WORKER_CALL_REASON SMOKE_CASES SMOKE_CASE_LOG; do unset_args+=(-u "$v"); done
  # 하네스 설정(config.sh 템플릿의 설정 이름 전부, NTFY_*·CODEX_APP_SERVER_* 는 접두어)도 지운다 — 런타임은 환경 값을 config.sh 보다 우선하므로(줄이 없는 설정도),
  # 사용자 셸 프로필이 export 한 값이 스모크 픽스처의 설정을 덮지 않게. 설정 파일을 읽지 않는 고정 집합이라 PATH·격리 HOME 은 건드리지 않는다.
  # 템플릿에 설정이 늘면 이 목록도 늘린다 — tests/smoke-run-smokes.sh 사례 15 가 템플릿과 이 목록의 어긋남을 잡는다.
  local harness_settings="DESIGN_REVISION_MODEL DESIGNER_EFFORT VALIDATOR_MODEL VALIDATOR_EFFORT VALIDATOR_PROFILE WORKER_MODEL WORKER_EFFORT REVIEWER_MODEL REVIEWER_EFFORT FIXER_MODEL FIXER_EFFORT \
      CLAUDE_BIN CODEX_BIN DESIGNER_CLI VALIDATOR_CLI WORKER_CLI REVIEWER_CLI FIXER_CLI CLAUDE_BACKEND CODEX_BACKEND CODEX_APP_GUARD_REVIEWED_SHA256 \
      DESIGNER_SERVICE_TIER VALIDATOR_SERVICE_TIER WORKER_SERVICE_TIER REVIEWER_SERVICE_TIER FIXER_SERVICE_TIER \
      MAX_SPEC_ROUNDS MAX_SPEC_TECHNICAL_REPAIR_ROUNDS MAX_IMPL_ROUNDS MAX_TEST_RETRIES WORKER_SESSION_ROTATE_INPUT_TOKENS WORKER_SESSION_ROTATE_CONTEXT_RATIO WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS \
      WORKER_SESSION_ROTATE_POLICY WORKER_SESSION_ROTATE_COST_MARGIN WORKER_SESSION_ROTATE_MIN_CALLS WORK_DIR TEST_CMD LINT_CMD TARGETED_TEST_TIMEOUT_SEC VERIFY_TIMEOUT_SEC TEST_ENV_FAILURE_PATTERN \
      BASELINE_CHECK FAST_CHECK_CMD FAST_CHECK_TIMEOUT_SEC UNIT_CHECK_CMD UNIT_CHECK_TIMEOUT_SEC UNIT_CHECK_POLICY_PATHS CHECK_GUIDE_FILE RISK_VERIFY_CMD RISK_VERIFY_TIMEOUT_SEC \
      CONTRACT_PREFLIGHT_CMD CONTRACT_PREFLIGHT_TIMEOUT_SEC TEST_POLICY_PATHS LINT_POLICY_PATHS FAST_CHECK_POLICY_PATHS RISK_VERIFY_POLICY_PATHS REQUIRED_CHECKS \
      ORCHESTRATOR_AUTO_COMPACT_WINDOW FEATURE_MAX_COST_USD FEATURE_WARN_COST_USD ROLE_MAX_COST_USD ROLE_WARN_COST_USD COST_BUDGET_UNOBSERVED_POLICY \
      CORE_RULES_FILE CONVENTIONS_FILE WORKER_SKILLS FEATURE_TEST_RUN FEATURE_WORKER_TARGETED_GUARD FEATURE_TOOL_OUTPUT_COMPACT"
  for v in $harness_settings $(compgen -v CODEX_APP_SERVER_); do unset_args+=(-u "$v"); done
  [ "$shard" = 0 ] || { : > "$2/cases/$name"; case_env=(SMOKE_CASES="$(printf '%s' "$cases" | tr '+' ' ')" SMOKE_CASE_LOG="$2/cases/$name"); }
  if [ -n "$iv_fail" ]; then
    echo "[run-smokes] $id: $iv_fail — 한도를 정할 수 없어 실행하지 않는다(INCONCLUSIVE)" >&2; rc=125
  elif [ "$limit_ms" -le 0 ]; then
    # 앞 묶음들이 이 파일의 한도를 다 썼다 — 시작하지 않고 한도 초과로 적는다
    timed_out=1; rc=124
    { : > "$marker"; } 2>/dev/null || echo "[run-smokes] $id: 시간 초과 표식을 쓰지 못했다 — 결과 줄로 센다" >&2
  else
  # 스모크를 자기 프로세스 그룹(pgid = 스모크 pid)에서 띄운다 — 스모크가 남긴 자식까지 그룹 단위로 끝내기 위해서다(fast-check.sh 와 같은 방식).
  # 서브셸이 자기 pid 를 먼저 게시하고 정지 표식을 확인한 뒤에만 스모크로 exec 한다 — 표식이 있으면 아무것도 하지 않고 끝난다.
  # 게시에 실패하면 스모크를 실행하지 않고 게시 실패 표식만 남긴다(아래에서 결과 줄 없이 MISSING 으로 집계된다). 표식도 못 쓰면 exit 125 가 INCONCLUSIVE 로 남는다.
  case "$-" in *m*) monitor_was_on=1;; esac
  set -m
  ( publish_self "$rec.group" || { : > "$unowned"; exit 125; }; [ ! -e "$2/stop" ] || exit 0
    exec env "${unset_args[@]}" ${case_env[@]+"${case_env[@]}"} CLEANUP_GRACE_TICKS="$child_grace" "$interp" "$t" ) > "$log" 2>&1 < /dev/null &
  cmd_pid=$!
  [ "$monitor_was_on" = 1 ] || set +m
  # 감시자: 자기 pid 를 게시하고 표식을 확인한 뒤 마감까지 남은 시간을 잔다. 다 자면 마감 도달(exit 2)이고 시간 초과 표식도 남긴다. sleep 이 실패하면 마감까지 잤는지 모르니
  # 감시 실패(exit 3)다 — 어느 쪽이든 그룹에 TERM, 그룹이 빠지기를 유예(grace-ticks × 0.1초)만큼 기다린 뒤 KILL 한다. 유예 중 sleep 이 실패하면 기다리지 않고 KILL 한다.
  # 표준 입출력을 끊어 xargs·tee 파이프를 붙잡지 않는다. 시계를 못 읽으면 시작 시각부터 남은 한도 전체를 자고, 넘친 만큼은 아래 끝 시각 판정이 잡는다.
  # TERM 을 받으면(스모크가 끝나 run_one 이 감시를 거둔다) 자기 sleep 까지 끝내고 그때까지의 결과 코드로 끝난다 — 결과 코드는 그룹에 TERM 을 보내기 전에 정하므로
  # 마감 도달·감시 실패 뒤 유예 중에 거둬도 2·3 이 남는다. 표식 파일은 run_one 이 죽었을 때 최상위 집계용이고, 판정은 이 종료 코드로 한다(표식 쓰기가 실패해도 TIMEOUT).
  # 게시에 실패하면(exit 1) 감시 없이 스모크가 남지 않게 게시 실패 표식을 남기고 그룹에 TERM, 3초 뒤(sleep 이 실패해도) KILL 한 다음 끝난다 — 표식을 못 써도 run_one 이 이 코드로 MISSING 처리한다.
  ( set +e; wrc=0
    # 자기 sleep 은 KILL 로 끝낸다 — 갓 갈라져 아직 exec 하지 않은 자식은 부모의 trap 을 물려받은 상태라 TERM 을 잃고 고아 sleep 으로 남는다
    trap 'kill -KILL $(jobs -p) 2>/dev/null; exit $wrc' TERM
    if ! publish_self "$rec.dog"; then
      wrc=1
      : > "$unowned"
      kill -TERM -- "-$cmd_pid" 2>/dev/null; kill -TERM "$cmd_pid" 2>/dev/null
      sleep 3 & wait "$!"
      kill -KILL -- "-$cmd_pid" 2>/dev/null; kill -KILL "$cmd_pid" 2>/dev/null
      exit 1
    fi
    [ ! -e "$2/stop" ] || exit 0
    now="$(mono)" && to_ms now_ms "$now" || now_ms="$m0_ms"
    rem=$(( deadline_ms - now_ms )); [ "$rem" -gt 0 ] || rem=0
    sleep "$(ms_secs "$rem")" &
    if wait "$!"; then wrc=2; : > "$marker"; else wrc=3; fi
    kill -TERM -- "-$cmd_pid" 2>/dev/null; kill -TERM "$cmd_pid" 2>/dev/null
    n=0; while kill -0 -- "-$cmd_pid" 2>/dev/null && [ "$n" -lt "$4" ]; do sleep 0.1 & wait "$!" || break; n=$((n + 1)); done
    kill -KILL -- "-$cmd_pid" 2>/dev/null; kill -KILL "$cmd_pid" 2>/dev/null
    exit "$wrc"
  ) > /dev/null 2>&1 < /dev/null &
  dog_pid=$!
  wait "$cmd_pid" 2>/dev/null; rc=$?
  while kill -TERM "$dog_pid" 2>/dev/null; do dog_stops=$((dog_stops + 1)); [ "$dog_stops" -lt 200 ] || sleep 0.02; done
  wait "$dog_pid" 2>/dev/null; dog_rc=$?
  [ "$dog_rc" != 2 ] || timed_out=1
  # 종료 코드는 이미 받았다 — 정상 완료여도 스모크가 남긴 자식이 있을 수 있으니 그룹 전체를 끝내고, 사라진 것을 확인했을 때만 소유 기록을 지운다.
  # 한도 초과·감시 실패·정지(실행기가 신호로 끝나는 중)면 리더가 먼저 끝났어도(셸 래퍼) 같은 그룹의 중첩 실행기가 자기 스모크 그룹을 정리하도록 그룹이 빠지기를 유예만큼 기다린 뒤 끝낸다.
  if [ "$timed_out" = 1 ] || [ -f "$marker" ] || [ "$dog_rc" = 3 ] || [ -e "$2/stop" ]; then
    while kill -0 -- "-$cmd_pid" 2>/dev/null && [ "$tries" -lt "$4" ]; do sleep 0.1; tries=$((tries + 1)); done
    tries=0
  fi
  kill -KILL -- "-$cmd_pid" 2>/dev/null
  while kill -0 -- "-$cmd_pid" 2>/dev/null && [ "$tries" -lt 50 ]; do sleep 0.1; tries=$((tries + 1)); done
  kill -0 -- "-$cmd_pid" 2>/dev/null || rm -f "$rec.group" "$rec.dog"
  fi
  rm -f "$2/running/$name"
  # 정지 표식을 보고 스스로 끝난 스모크는 실행되지 않았으니 결과 줄이 없다
  [ ! -e "$2/stop" ] || return 0
  # 소유 기록을 게시하지 못한 스모크는 결과를 확정하지 않는다 — 결과 줄 없이 끝나 MISSING(exit 125)으로 집계된다.
  # 감시자의 게시 실패는 표식 파일 없이도 그 종료 코드(1)로 안다 — 감시자가 끝낸 스모크가 TERM 에 0 으로 끝나도 통과로 세지 않게
  if [ -e "$unowned" ] || [ "$dog_rc" = 1 ]; then
    echo "[run-smokes] $id: 소유 기록 게시 실패 — 결과를 확정하지 않았다(MISSING 으로 집계)" >&2
    return 0
  fi
  m1="$(mono)" && to_ms m1_ms "$m1" || m1=""
  # 끝 기록은 잠금 없이 원자적 교체(mv)로 한다 — 읽는 쪽은 옛 기록(도는 중: 읽는 시각까지)이나 새 기록 중 하나를 보고, 어느 쪽이든 쓴 시간을 덜 세지 않는다.
  # 옛 기록을 본 쪽은 끝 시각을 잰 뒤 기록을 바꾸기까지(셸 비교 두 번과 echo·mv)만큼 더 센다 — 그만큼 한도가 짧아지는 쪽으로만 어긋난다.
  # 기록에 실패하면 뒤 묶음의 한도가 어긋날 수 있으니 결과를 INCONCLUSIVE 로 적는다(시간 초과가 함께 나면 TIMEOUT 이 앞선다 — 아래 판정 순서).
  # 끝 시각이 시작 시각보다 앞서면(시계 역행) 끝을 적지 않는다 — 시작만 남은 기록은 읽는 쪽이 지금까지 쓴 것으로 센다
  # 끝 시각이 마감을 넘었으면 감시자가 깨기 전에 스스로 끝났어도 한도 초과다(판정은 이 셸의 변수로, 표식은 최상위 집계용으로 함께 남긴다)
  if [ -z "$iv_fail" ]; then
    if [ -z "$m1" ] || [ "$m1_ms" -lt "$m0_ms" ]; then
      iv_fail="${ivp}끝 시계 실패"
    else
      if [ "$m1_ms" -gt "$deadline_ms" ]; then
        timed_out=1
        { : > "$marker"; } 2>/dev/null || echo "[run-smokes] $id: 시간 초과 표식을 쓰지 못했다 — 결과 줄로 센다" >&2
      fi
      if [ "$shard" = 1 ]; then
        { echo "$m0 $m1" > "$ivdir/.$name.tmp" && mv -f "$ivdir/.$name.tmp" "$ivdir/$name"; } 2>/dev/null || iv_fail="묶음 구간 끝 기록 실패"
      fi
    fi
    [ -z "$iv_fail" ] || echo "[run-smokes] $id: $iv_fail" >&2
  fi
  # 감시자가 sleep 에 실패해 그룹을 끝냈다 — 한도를 지켰는지 모르니 스모크의 종료 코드와 무관하게 결과 불명이다(끝 기록은 위에서 그대로 남긴다)
  if [ -z "$iv_fail" ] && [ "$dog_rc" = 3 ]; then iv_fail="감시 실패"; echo "[run-smokes] $id: 감시자의 sleep 실패 — 그룹을 끝냈다" >&2; fi
  # times 는 현재 셸에서 불러야 자식(스모크 그룹)의 누적 CPU 가 보인다 — 파이프·치환은 새 프로세스라 0 이 된다
  times > "$2/times/$name"; tm="$(tail -1 "$2/times/$name")"
  user="$(secs_of_times "${tm%% *}")"; sys="$(secs_of_times "${tm##* }")"
  status=PASS; extra=""
  # 판정 순서가 곧 우선순위다: TIMEOUT(감시자의 마감 도달·끝 시각 초과·한도 소진·표식·스모크 exit 124) > INCONCLUSIVE(구간 실패·사례 기록 불일치·exit 125·신호) > 일반 실패
  if [ "$timed_out" = 1 ] || [ -f "$marker" ]; then status=FAIL; extra="TIMEOUT(${3}s)"
  elif [ "$rc" = 124 ]; then status=FAIL; extra="TIMEOUT(exit 124)"
  elif [ -n "$iv_fail" ]; then status=FAIL; extra="INCONCLUSIVE($iv_fail)"
  elif [ "$rc" = 0 ]; then
    if [ "$shard" = 1 ]; then
      # 묶음은 맡은 사례를 정확히 한 번씩 끝냈다고 기록해야 통과다(누락·중복·남의 사례 → 결과 불명). 기대 목록과 기록을 모두 읽은 뒤에만 비교한다
      if ! want="$(set -o pipefail; printf '%s' "$cases" | tr '+' '\n' | sort)" || ! got="$(sort "$2/cases/$name" 2>/dev/null)"; then
        status=FAIL; extra="INCONCLUSIVE(cases: 기록을 읽지 못했다)"
      elif [ "$want" != "$got" ]; then
        status=FAIL; extra="INCONCLUSIVE(cases: 기대 $(echo $want) / 기록 $(echo $got))"
      fi
    fi
  elif [ "$rc" = 125 ] || [ "$rc" -ge 129 ]; then status=FAIL; extra="INCONCLUSIVE(exit $rc)"
  else status=FAIL; fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$t" "$cases" "$m0" "$m1" "$rc" "$status${extra:+ $extra}" "$user" "$sys" "$log" "$limit" >> "$2/jobs.detail.tsv"
  emit_result "$2" "$id" "$t" "$shard" "$status" "$(( $(date +%s) - s ))" "$extra"
}
