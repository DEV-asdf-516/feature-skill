#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/baseline-check.sh
# 기준선 기록의 신원·고지·귀속과 기준선 사전 검사(baseline_check_run)
# feature-run.sh 가 source 한다(함수 정의와 전역의 초기값만). 직접 실행하지 않는다.
# =============================================================

# ---------- 기준선 기록 신원·고지·귀속(모델 0회) ----------
# 기준선 사전 검사(baseline_check_run, 아래 상태 기계 앞)가 쓰는 기록 버전·ignored 입력 digest 와, 최종 verify·사용자 수용 검사·사후 보고서가 읽는 고지·귀속.
# 최상위 흐름(이미 DONE 인 재실행·사용자 수용)이 상태 기계보다 먼저 부르므로 여기서 정의한다.
BASELINE_RECORD_VERSION=5
# 러너의 내부 웨이크 식별자는 프로젝트 검사 입력이 아니다. 해시와 검사 프로세스 양쪽에서 같은 변수를 제거한다.
BASELINE_ENV_UNSET_ARGS=(-u FEATURE_CONTINUATION_PARENT -u FEATURE_CONTINUATION_GENERATION)
baseline_env_fingerprint() {
  # jq reads the actual process environment (including entries that are not Bash identifiers).
  # Only the digest reaches stdout; never persist environment values.
  (set -o pipefail
   env "${BASELINE_ENV_UNSET_ARGS[@]}" jq -cnS 'env | del(._, .SHLVL)' | sha256_stdin)
}
BASELINE_NOTICE="$WORK_DIR/baseline-notice.json"
baseline_ignored_digest() { # stdout: worktree 의 ignored 입력(작업 디렉터리 제외) 종류·경로·내용 digest. 계산하지 못하면 사유를 stdout 에 내고 1
  local dir="$WORK_DIR/baseline-check" p h target n_files n_hashes
  git ls-files -z --others --ignored --exclude-standard > "$dir/ignored.z" || { echo "git ls-files 실패"; return 1; }
  { : > "$dir/ignored-files.txt" && : > "$dir/ignored-other.z"; } || { echo "목록 파일 준비 실패"; return 1; }
  while IFS= read -r -d '' p; do
    case "$p" in "$WORK_DIR"|"$WORK_DIR"/*) continue;; esac
    if [ -L "$p" ]; then
      target="$(readlink "$p")" || { echo "링크를 읽지 못함: $p"; return 1; }
      printf 'link\0%s\0%s\0' "$p" "$target" >> "$dir/ignored-other.z" || { echo "목록 기록 실패"; return 1; }
    elif [ -f "$p" ]; then
      case "$p" in *$'\n'*) echo "줄바꿈이 든 경로: $p"; return 1;; esac
      printf '%s\n' "$p" >> "$dir/ignored-files.txt" || { echo "목록 기록 실패"; return 1; }
      if [ -x "$p" ]; then printf 'exec\0%s\0' "$p" >> "$dir/ignored-other.z" || { echo "목록 기록 실패"; return 1; }; fi
    else
      printf 'other\0%s\0\0' "$p" >> "$dir/ignored-other.z" || { echo "목록 기록 실패"; return 1; }
    fi
  done < "$dir/ignored.z"
  git hash-object --no-filters --stdin-paths < "$dir/ignored-files.txt" > "$dir/ignored-hashes.txt" 2>/dev/null || { echo "git hash-object 실패"; return 1; }
  n_files="$(wc -l < "$dir/ignored-files.txt")" && n_hashes="$(wc -l < "$dir/ignored-hashes.txt")" && [ "$n_files" -eq "$n_hashes" ] \
    || { echo "내용 해시 수가 파일 수와 다름"; return 1; }
  { while IFS= read -r p <&3 && IFS= read -r h <&4; do printf 'file\0%s\0%s\0' "$p" "$h"; done 3< "$dir/ignored-files.txt" 4< "$dir/ignored-hashes.txt"
    cat "$dir/ignored-other.z"; } | sha256_stdin || { echo "digest 계산 실패"; return 1; }
}
# 기준선 상태를 한 곳에서 정한다 — [BASELINE] 줄·귀속·사후 보고서가 모두 이 파일을 읽는다(사후 보고서는 다시 판정하지 않는다).
# applicable = version 3 · WORKER_ENTRY · tree 가 worker-baseline.tree · 두 명령이 지금과 같음. unchecked_reason 은 귀속과 무관하게 기존 실패를 검사하지 않은 이유(없으면 null)
baseline_notice_write() {
  local record="$WORK_DIR/baseline-check.json" wb="" rec=null env_key configured=true
  [ "${BASELINE_CHECK:-1}" != 0 ] || configured=false
  [ ! -f "$WORK_DIR/worker-baseline.tree" ] || wb="$(cat "$WORK_DIR/worker-baseline.tree")" || return 1
  [ ! -f "$record" ] || rec="$(jq -cs 'if length == 1 and (.[0] | type) == "object" then .[0] else null end' "$record" 2>/dev/null)" || rec=null
  [ -n "$rec" ] || rec=null
  env_key="$(baseline_env_fingerprint)" || return 1
  jq -n --argjson c "$configured" --argjson r "$rec" --arg wb "$wb" --arg tc "$TEST_CMD" --arg lc "$LINT_CMD" --arg ek "$env_key" --argjson v "$BASELINE_RECORD_VERSION" '
    ($r != null and $r.version == $v and ($r.commands | type) == "object"
     and ($r.commands.test | type) == "object" and ($r.commands.lint | type) == "object"
     and ([$r.env_key, $r.phase, $r.tree, $r.status, $r.checked_at] | all(type == "string"))) as $readable
    | ($readable and $r.phase == "WORKER_ENTRY" and $wb != "" and $r.tree == $wb
       and $r.commands.test.command == $tc and $r.commands.lint.command == $lc) as $applicable
    | {configured: $c,
       status: (if $readable then $r.status else null end),
       phase: (if $readable then $r.phase else null end),
       checked_at: (if $readable then $r.checked_at else null end),
       commands: (if $readable then $r.commands else null end),
       applicable: $applicable,
       unchecked_reason:
         (if ($c | not) then "BASELINE_CHECK=0 — 기준선 사전 검사가 꺼져 있다"
          elif $r == null then "기준선 기록(baseline-check.json)이 없거나 읽을 수 없다"
          elif ($readable | not) then "기준선 기록의 형식(version \($r.version // "없음"))을 읽을 수 없다"
          elif $r.phase != "WORKER_ENTRY" then "기준선 기록이 워커 진입 실행이 아니다(단계 \($r.phase // "없음"))"
          elif $wb == "" or $r.tree != $wb then "기준선 기록의 tree 가 워커 기준선 tree(worker-baseline.tree)와 다르다"
          elif $r.commands.test.command != $tc or $r.commands.lint.command != $lc then "TEST_CMD·LINT_CMD 가 기준선 기록 때와 다르다"
          elif $r.env_key != $ek then "환경 키(명령에 상속된 환경 변수의 sha256)가 기준선 기록과 다르다(기록 \(($r.env_key // "없음")[0:12]), 현재 \($ek[0:12]))"
          else null end)}' > "$BASELINE_NOTICE.tmp" && mv "$BASELINE_NOTICE.tmp" "$BASELINE_NOTICE"
}
baseline_notice_line() { # stdout: baseline-notice.json 의 한 줄 요약
  jq -r 'if .unchecked_reason != null then
           "[BASELINE] 기존 실패(TEST_CMD·LINT_CMD)를 검사하지 않았다 — \(.unchecked_reason)" + (if .status != null then " (기준선 기록 \(.status), 단계 \(.phase))" else "" end)
         else "[BASELINE] 워커 진입 기준선 \(.status)(\(.phase), \(.checked_at)) — TEST_CMD \(.commands.test.status), LINT_CMD \(.commands.lint.status)" end' "$BASELINE_NOTICE"
}
# 소유 확인: 검증한 tree 가 worker-baseline.tree 에서 러너가 이미 남긴 편집 역할 호출의 전후 tree 쌍(<prefix>-before.tree → <prefix>-after.tree)만 따라 닿으면 0.
# ownership_established 로 기록된 앞선 verify 의 tree 도 닿은 것으로 센다. 수정자 라운드는 시작 tree 와 fixer-after-round-<NN>.tree 가 모두 기록돼 있을 때만 쌍이다 —
# 지금 러너는 수정자 시작 tree 를 라운드별로 남기지 않으므로 그 라운드 뒤의 tree 는 닿지 않는다. 피처 범위 안이라는 사실은 근거가 아니다.
baseline_role_trees_reach() { # tree
  local target="$1" reached edges="" f a b grown
  [ -f "$WORK_DIR/worker-baseline.tree" ] || return 1
  reached="$(cat "$WORK_DIR/worker-baseline.tree")" || return 1
  [ ! -f "$WORK_DIR/reviews/verify.history.jsonl" ] \
    || reached="$reached"$'\n'"$(jq -r 'select(.ownership_established == true) | .tree // empty' "$WORK_DIR/reviews/verify.history.jsonl" 2>/dev/null || true)"
  for f in "$WORK_DIR"/*-before.tree "$WORK_DIR"/units/*/*-before.tree; do
    [ -f "$f" ] && [ -f "${f%-before.tree}-after.tree" ] || continue
    edges="$edges$(cat "$f") $(cat "${f%-before.tree}-after.tree")"$'\n'
  done
  grown=1
  while [ "$grown" = 1 ]; do
    grown=0
    while read -r a b; do
      [ -n "$a" ] && [ -n "$b" ] || continue
      grep -qxF "$a" <<< "$reached" || continue
      grep -qxF "$b" <<< "$reached" && continue
      reached="$reached"$'\n'"$b"; grown=1
    done <<< "$edges"
  done
  grep -qxF "$target" <<< "$reached"
}
# 최종 검사 실패의 명령별 귀속(JSON 배열, 실패한 명령마다 하나). 근거는 baseline-notice.json·baseline-check.json 의 기록된 상태·신원, 명령별 종료 코드 기록,
# 역할 호출 tree 로 정한 소유 여부뿐이다 — 로그 본문·경로·메시지는 읽지 않는다. 결과는 진단에만 쓴다(결과·재시도 수·게이트를 바꾸지 않는다).
baseline_attribution() { # status-file ownership(true|false) ignored-digest|""
  local status_file="$1" owned="$2" digest="$3" record="$WORK_DIR/baseline-check.json" rec=null env_key failed=() name line st
  for name in test lint; do
    line="$(grep -m1 "^exit $name " "$status_file" 2>/dev/null)" || continue
    st="$(BOUNDED_TIMED_OUT=0 BOUNDED_GROUP_CLEANUP=not_applicable BOUNDED_EXIT_CODE="${line##* }" test_outcome_classify; echo "$TEST_OUTCOME")"
    [ "$st" != FAIL ] || failed+=("$name")
  done
  [ ! -f "$record" ] || rec="$(jq -cs 'if length == 1 and (.[0] | type) == "object" then .[0] else null end' "$record" 2>/dev/null)" || rec=null
  [ -n "$rec" ] || rec=null
  env_key="$(baseline_env_fingerprint)" || return 1
  jq -nc --slurpfile n "$BASELINE_NOTICE" --argjson r "$rec" --argjson owned "$owned" --arg d "$digest" --arg ek "$env_key" '$ARGS.positional as $failed | $n[0] as $n
    | [$failed[] as $k | ({test: "TEST_CMD", lint: "LINT_CMD"})[$k] as $var | ($n.commands[$k].status // null) as $bs
       | (if ($n.applicable | not) then
            {result: "UNKNOWN", why: "귀속 알 수 없음 — 적용할 워커 진입 기준선 기록이 없다(\($n.unchecked_reason // "기록이 워커 기준선 tree·지금 명령과 맞지 않는다"))"}
          elif $bs == "FAIL" then
            {result: "PRE_EXISTING", why: "워커 진입 기준선에서 이미 실패한 기존 실패다. 지금 실패가 같은지·악화됐는지·추가로 새로 생겼는지는 기록으로 확인할 수 없다(불확실). 면제하지 않는다 — 최종 검사는 그대로 통과해야 한다"}
          elif $bs != "PASS" then
            {result: "UNKNOWN", why: "귀속 알 수 없음 — 워커 진입 기준선 기록의 \($var) 결과가 \($bs // "없음")다(PASS·FAIL 아님)"}
          elif ($r.env_key != $ek) or ($owned | not) then
            {result: "EXTERNAL_UNCERTAIN", why: ("외부 변경 — " + ([(if $r.env_key != $ek then "환경 키(명령에 상속된 환경 변수의 sha256)가 기준선과 다르다(기준선 \(($r.env_key // "없음")[0:12]), 지금 \($ek[0:12]))" else empty end),
                (if ($owned | not) then "검증한 tree 가 워커 기준선 tree 에서 기록된 역할 호출(워커·수정 턴)의 전후 tree 만으로 이어지지 않는다(기록된 역할 호출이 덮지 않은 변경)" else empty end)] | join("; "))
                + ". 이 실패가 피처 때문인지 외부 변경 때문인지 불확실하다")}
          elif ($r.ignored_digest == null) or $d == "" or ($r.ignored_digest != $d) then
            {result: "IGNORED_CHANGED_UNCERTAIN", why: "ignored 입력(gitignore 된 파일)의 내용 digest 가 기준선과 다르거나 계산하지 못했다 — 귀속 불확실"}
          else
            {result: "NEW", why: "피처 변경 뒤 새로 관측한 실패 — 워커 진입 기준선에서 \($var) PASS, 같은 환경 키·ignored 입력, 검증한 tree 는 기록된 역할 호출만으로 이어진다. 기록 밖 환경·외부 입력은 확인하지 않았다"} end) as $a
       | {command: $var, verify_status: "FAIL", baseline_status: $bs, result: $a.result, line: "[ATTRIBUTION] \($var) FAIL → \($a.result): \($a.why)"}]' \
    --args ${failed[@]+"${failed[@]}"}
}

# ---------- 기준선 사전 검사(기본 켜짐 — config.sh BASELINE_CHECK=0 이면 끔) — 첫 유료 호출 전·워커 진입 때, 모델 0회 ----------
# 워커가 코드를 바꾸기 전의 tree 에서 TEST_CMD 와 LINT_CMD 를 한 한도 안에서 따로 돌리고(TEST_CMD 가 실패해도 LINT_CMD 를 돌린다) 명령마다 결과를 baseline-check.json 에 남긴다.
# 이미 실패하는 검사·도구 누락·검사가 만드는 부산물(작업 트리·index 변경)을 구현 실패와 섞이기 전에 드러내고, 유료 호출 전에 멈춘다. 작업 트리·index·설정을 고치거나 되돌리지 않는다.
# 워커 진입 전(EARLY)에는 tree·index·두 명령·환경 키·ignored 입력 digest 가 모두 같은 PASS 기록만 재사용한다. worktree 밖 입력(설치된 도구 등)은 확인할 수 없으므로
# 워커 진입(WORKER_ENTRY)에서는 재사용 없이 늘 다시 돌고, 그 기록이 워커 진입·귀속 판단의 근거다.
baseline_check_run() { # phase(EARLY|WORKER_ENTRY) tree — 그 tree 에서 기준선을 돌린다(EARLY 는 같은 신원의 PASS 기록이 있으면 건너뛴다). PASS 가 아니면 멈춘다
  local phase="$1" tree_before="$2" record="$WORK_DIR/baseline-check.json" env_key digest digest_note tree_after index_before index_after
  local bc_log status_file limit run_outcome run_cause last="" name var cmd line rc st cause test_json="" lint_json="" cmd_json status detail changed cmd_lines="" failed=""
  mkdir -p "$WORK_DIR/baseline-check" || env_error "기준선 사전 검사 로그 디렉터리 생성 실패"
  env_key="$(baseline_env_fingerprint)" || env_error "기준선 사전 검사 환경 키 계산 실패"
  if digest="$(baseline_ignored_digest)"; then
    digest_note="worktree 의 ignored 파일($WORK_DIR 제외) 종류·경로·내용 digest"
  else
    digest_note="ignored 입력 digest 를 계산하지 못했다($digest) — 이 기록은 재사용하지 않는다"; digest=""
  fi
  index_before="$(compute_index_fingerprint)" || env_error "기준선 사전 검사 전 index 지문 계산 실패"
  if [ "$phase" = EARLY ] && [ -n "$digest" ] && [ -f "$record" ] \
     && jq -e --argjson v "$BASELINE_RECORD_VERSION" --arg t "$tree_before" --arg tc "$TEST_CMD" --arg lc "$LINT_CMD" --arg ek "$env_key" --arg d "$digest" --arg ib "$index_before" \
          '.version == $v and .status == "PASS" and .tree == $t and .commands.test.command == $tc and .commands.lint.command == $lc and .env_key == $ek and .ignored_digest == $d and .index_before == $ib and .index_after == $ib' \
          "$record" >/dev/null 2>&1; then
    log "기준선 사전 검사 생략 — tree·index·TEST_CMD·LINT_CMD·환경 키·ignored 입력이 모두 같은 PASS 기록이 있다($record). 워커 진입 때 다시 돈다"
    return 0
  fi
  bc_log="$WORK_DIR/baseline-check/$(date '+%Y%m%d-%H%M%S').log"; [ ! -e "$bc_log" ] || bc_log="${bc_log%.log}-$$.log"
  status_file="${bc_log%.log}.status"
  : > "$status_file" || env_error "기준선 사전 검사 상태 파일 생성 실패: $status_file"
  limit="${VERIFY_TIMEOUT_SEC:-3600}"
  log "기준선 사전 검사($phase, 모델 0회): TEST_CMD=$TEST_CMD · LINT_CMD=$LINT_CMD (tree ${tree_before:0:12}, 합산 한도 ${limit}s, 로그 $bc_log)"
  # 두 명령은 위치 인자로 넘겨 다시 인용하지 않는다. 감싸는 셸은 TERM 을 미뤄 안쪽 명령이 정리를 마칠 때까지 그룹 리더로 남고, TERM 을 받았으면 LINT_CMD 를 시작하지 않는다
  set +e
  bounded_group_run baseline-check "$limit" 10 "${bc_log%.log}.timeout" "$bc_log" "$PWD" \
    env "${BASELINE_ENV_UNSET_ARGS[@]}" bash -c 'trap "stop=1" TERM; stop=0
      echo "start test" >> "$3"; bash -o pipefail -c "$1"; rc=$?; echo "exit test $rc" >> "$3"
      [ "$stop" = 0 ] || exit "$rc"
      echo "[$(date "+%F %T")] [feature-run] 린트: $2"; echo "start lint" >> "$3"; bash -o pipefail -c "$2"; lrc=$?; echo "exit lint $lrc" >> "$3"
      [ "$rc" = 0 ] || exit "$rc"; exit "$lrc"' baseline "$TEST_CMD" "$LINT_CMD" "$status_file"
  set -e
  test_outcome_classify; run_outcome="$TEST_OUTCOME"; run_cause="$TEST_OUTCOME_CAUSE"
  ! grep -qx 'start test' "$status_file" || last=test
  ! grep -qx 'start lint' "$status_file" || last=lint
  for name in test lint; do
    case "$name" in test) var=TEST_CMD; cmd="$TEST_CMD";; lint) var=LINT_CMD; cmd="$LINT_CMD";; esac
    if ! grep -qx "start $name" "$status_file"; then st=NOT_RUN; cause=not_started; rc=null
    elif line="$(grep -m1 "^exit $name " "$status_file")"; then
      rc="${line##* }"
      BOUNDED_TIMED_OUT=0 BOUNDED_GROUP_CLEANUP=not_applicable BOUNDED_EXIT_CODE="$rc" test_outcome_classify
      st="$TEST_OUTCOME"; cause="$TEST_OUTCOME_CAUSE"
    else st=TIMEOUT; cause=no_exit_recorded; rc=null
    fi
    # 한도 실행의 결과가 기록된 종료 코드보다 앞선다 — 감시자가 끝냈으면 마지막으로 시작한 명령은 무엇을 기록했든 TIMEOUT 이다
    if [ "$run_outcome" = TIMEOUT ] && [ "$run_cause" = watchdog ] && [ "$name" = "$last" ]; then st=TIMEOUT; cause=watchdog; fi
    cmd_json="$(jq -nc --arg command "$cmd" --arg status "$st" --arg cause "$cause" --argjson rc "$rc" \
      '{command:$command, status:$status, cause:(if $cause == "" then null else $cause end), exit_code:$rc}')" || env_error "기준선 사전 검사 명령 기록 생성 실패"
    case "$name" in test) test_json="$cmd_json";; lint) lint_json="$cmd_json";; esac
    cmd_lines="$cmd_lines${cmd_lines:+, }$var $st(exit $rc${cause:+, 원인 $cause})"
    [ "$st" != FAIL ] || failed="$failed $var"
  done
  tree_after="$(snapshot_worktree_tree)" || env_error "기준선 사전 검사 뒤 작업 트리 스냅샷 실패"
  index_after="$(compute_index_fingerprint)" || env_error "기준선 사전 검사 뒤 index 지문 계산 실패"
  if [ "$tree_after" != "$tree_before" ] || [ "$index_after" != "$index_before" ]; then status=BYPRODUCT
  elif [ "$run_cause" != watchdog ] && [ "$(jq -r .status <<< "$test_json")" = PASS ] && [ "$(jq -r .status <<< "$lint_json")" = PASS ]; then status=PASS
  elif [ "$run_cause" = watchdog ] || jq -e --argjson t "$test_json" --argjson l "$lint_json" -n '[$t.status, $l.status] | any(. == "TIMEOUT" or . == "INCONCLUSIVE" or . == "NOT_RUN")' >/dev/null; then status=INCONCLUSIVE
  else status=FAIL
  fi
  jq -n --argjson v "$BASELINE_RECORD_VERSION" --arg status "$status" --arg phase "$phase" --argjson pid "$$" --argjson test "$test_json" --argjson lint "$lint_json" \
     --argjson timed_out "$([ "$BOUNDED_TIMED_OUT" = 1 ] && echo true || echo false)" --arg gc "$BOUNDED_GROUP_CLEANUP" --arg tree "$tree_before" --arg after "$tree_after" \
     --arg ib "$index_before" --arg ia "$index_after" --arg ek "$env_key" --arg d "$digest" --arg dn "$digest_note" \
     --arg unverified "설치된 도구·시스템 상태 같은 worktree 밖 입력은 확인하지 않았다(상속된 환경 변수는 env_key 로 묶는다) — 워커 진입 때 다시 검사한다" \
     --arg log "$bc_log" --argjson limit "$limit" --arg now "$(date '+%FT%T%z')" \
    '{version:$v, status:$status, phase:$phase, runner_pid:$pid, commands:{test:$test, lint:$lint}, timed_out:$timed_out, group_cleanup:$gc,
      tree:$tree, tree_after:$after, index_before:$ib, index_after:$ia, env_key:$ek, ignored_digest:(if $d == "" then null else $d end), ignored_digest_note:$dn,
      unverified:$unverified, log:$log, timeout_sec:$limit, checked_at:$now}' \
    > "$record.tmp" && mv "$record.tmp" "$record" || env_error "기준선 사전 검사 기록 저장 실패"
  detail="명령별 결과: $cmd_lines. 로그 $bc_log, 기록 $record(단계 $phase), 합산 한도 ${limit}s. 모델은 아직 한 번도 부르지 않았다"
  if [ "$status" = BYPRODUCT ]; then
    changed=""
    [ "$tree_after" = "$tree_before" ] || changed="작업 트리 ${tree_before:0:12} → ${tree_after:0:12}: $(git diff-tree -r --name-status --no-renames "$tree_before" "$tree_after" | head -20 | paste -sd';' -)"
    [ "$index_after" = "$index_before" ] || changed="${changed:+$changed / }git index 변경(스테이지된 내용·모드 또는 인덱스 플래그가 검사 전과 다름)"
    stop_need_user BASELINE_CHECK_BYPRODUCT "기준선 사전 검사(TEST_CMD·LINT_CMD)가 작업 트리나 index 를 바꿨다($changed) — 검사 부산물이 gitignore 되지 않으면 워커 변경·범위 검사와 섞인다. 되돌리지 않았다. 부산물을 gitignore 하거나 검사가 쓰지 않게 고친 뒤 작업 트리·index 를 정리하고 재실행. $detail"
  fi
  case "$status" in
    PASS) log "기준선 사전 검사 PASS($phase) — $cmd_lines, 기록 $record"; return 0;;
    FAIL) stop_need_user BASELINE_CHECK_FAILED "워커가 코드를 바꾸기 전의 기준선에서 이미 실패하는 검사:$failed — 이 상태로 진행하면 기존 실패가 구현 실패·수정 턴으로 섞인다. $detail. 아무것도 바꾸지 않았다(범위 확장·원복·통과 처리 없음). 선택지: ① 워커 전에 피처 worktree 에서 실패를 고친다 — 다음 실행이 새 tree 를 다시 검사하고 그 수정은 피처 diff 에 들어간다 ② 그 수정을 합의 전에 정상 계약 절차로 계약 범위에 넣는다 ③ 최종 verify 는 그대로 통과해야 함을 알고 BASELINE_CHECK=0 으로 이 검사를 끈다";;
    *) stop_need_user BASELINE_CHECK_INCONCLUSIVE "기준선 사전 검사를 끝까지 돌리지 못했다(통과로 세지 않음) — 도구·의존성·설정 누락이나 시간 한도 같은 환경 문제로 보인다(피처 worktree 의 gitignore 입력은 복사되지 않는다). $detail. 환경을 고친 뒤 재실행";;
  esac
}
